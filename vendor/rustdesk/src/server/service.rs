mod restart;
pub(super) use restart::VideoRefresh;

use super::*;
use std::{
    collections::HashSet,
    ops::{Deref, DerefMut},
    thread::{self, JoinHandle},
    time,
};

pub trait Service: Send + Sync {
    fn name(&self) -> String;
    fn on_subscribe(&self, sub: ConnInner);
    fn on_unsubscribe(&self, id: i32);
    fn is_subed(&self, id: i32) -> bool;
    fn join(&self);
    fn get_option(&self, opt: &str) -> Option<String>;
    fn set_option(&self, opt: &str, val: &str) -> Option<String>;
    fn ok(&self) -> bool;
}

pub trait Subscriber: Default + Send + Sync + 'static {
    fn id(&self) -> i32;
    fn send(&mut self, msg: Arc<Message>);
}

#[derive(Default)]
pub struct ServiceInner<T: Subscriber + From<ConnInner>> {
    name: String,
    handle: Option<JoinHandle<()>>,
    idle_wake: Option<std::sync::mpsc::Sender<()>>,
    subscribes: HashMap<i32, T>,
    new_subscribes: HashMap<i32, T>,
    active: bool,
    need_snapshot: bool,
    options: HashMap<String, String>,
}

pub trait Reset {
    fn reset(&mut self);
    fn init(&mut self) {}
}

pub struct ServiceTmpl<T: Subscriber + From<ConnInner>>(Arc<RwLock<ServiceInner<T>>>);
pub struct ServiceSwap<T: Subscriber + From<ConnInner>>(ServiceTmpl<T>);
pub type GenericService = ServiceTmpl<ConnInner>;
impl ServiceTmpl<ConnInner> {
    pub fn all_using_moonlight(&self) -> bool {
        let service = self.0.read().unwrap();
        service.subscribes.values().chain(service.new_subscribes.values())
            .all(|conn| conn.moonlight_active.load(std::sync::atomic::Ordering::Relaxed))
    }
}

pub const HIBERNATE_TIMEOUT: u64 = 30;
pub const MAX_ERROR_TIMEOUT: u64 = 1_000;
pub const SERVICE_OPTION_VALUE_TRUE: &str = "1";
pub const SERVICE_OPTION_VALUE_FALSE: &str = "0";

#[derive(Clone)]
pub struct EmptyExtraFieldService {
    pub sp: GenericService,
}

impl Deref for EmptyExtraFieldService {
    type Target = ServiceTmpl<ConnInner>;

    fn deref(&self) -> &Self::Target {
        &self.sp
    }
}

impl DerefMut for EmptyExtraFieldService {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.sp
    }
}

impl EmptyExtraFieldService {
    pub fn new(name: String, need_snapshot: bool) -> Self {
        Self {
            sp: GenericService::new(name, need_snapshot),
        }
    }
}

impl<T: Subscriber + From<ConnInner>> ServiceInner<T> {
    fn send_new_subscribes(&mut self, msg: Arc<Message>) {
        for s in self.new_subscribes.values_mut() {
            s.send(msg.clone());
        }
    }

    fn swap_new_subscribes(&mut self) {
        for (_, s) in self.new_subscribes.drain() {
            self.subscribes.insert(s.id(), s);
        }
        debug_assert!(self.new_subscribes.is_empty());
    }

    #[inline]
    fn has_subscribes(&self) -> bool {
        self.subscribes.len() > 0 || self.new_subscribes.len() > 0
    }
}

impl<T: Subscriber + From<ConnInner>> Service for ServiceTmpl<T> {
    #[inline]
    fn name(&self) -> String {
        self.0.read().unwrap().name.clone()
    }

    fn is_subed(&self, id: i32) -> bool {
        self.0.read().unwrap().subscribes.get(&id).is_some()
            || self.0.read().unwrap().new_subscribes.get(&id).is_some()
    }

    fn on_subscribe(&self, sub: ConnInner) {
        let mut lock = self.0.write().unwrap();
        if lock.subscribes.get(&sub.id()).is_some() {
            return;
        }
        if lock.need_snapshot {
            lock.new_subscribes.insert(sub.id(), sub.into());
        } else {
            lock.subscribes.insert(sub.id(), sub.into());
        }
        lock.idle_wake = None;
    }

    fn on_unsubscribe(&self, id: i32) {
        let mut lock = self.0.write().unwrap();
        if let None = lock.subscribes.remove(&id) {
            lock.new_subscribes.remove(&id);
        }
    }

    fn join(&self) {
        let handle = {
            let mut lock = self.0.write().unwrap();
            lock.active = false;
            lock.idle_wake = None;
            lock.handle.take()
        };
        if let Some(handle) = handle {
            if let Err(e) = handle.join() {
                log::error!("Failed to join thread for service {}, {:?}", self.name(), e);
            }
        }
    }

    fn get_option(&self, opt: &str) -> Option<String> {
        self.0.read().unwrap().options.get(opt).cloned()
    }

    fn set_option(&self, opt: &str, val: &str) -> Option<String> {
        self.0
            .write()
            .unwrap()
            .options
            .insert(opt.to_string(), val.to_string())
    }

    #[inline]
    fn ok(&self) -> bool {
        let lock = self.0.read().unwrap();
        lock.active && lock.has_subscribes()
    }
}

impl<T: Subscriber + From<ConnInner>> Clone for ServiceTmpl<T> {
    fn clone(&self) -> Self {
        Self(self.0.clone())
    }
}

impl<T: Subscriber + From<ConnInner>> ServiceTmpl<T> {
    pub fn new(name: String, need_snapshot: bool) -> Self {
        Self(Arc::new(RwLock::new(ServiceInner::<T> {
            name,
            active: true,
            need_snapshot,
            ..Default::default()
        })))
    }

    #[inline]
    pub fn is_option_true(&self, opt: &str) -> bool {
        self.get_option(opt)
            .map_or(false, |v| v == SERVICE_OPTION_VALUE_TRUE)
    }

    #[inline]
    pub fn set_option_bool(&self, opt: &str, val: bool) {
        if val {
            self.set_option(opt, SERVICE_OPTION_VALUE_TRUE);
        } else {
            self.set_option(opt, SERVICE_OPTION_VALUE_FALSE);
        }
    }

    #[inline]
    pub fn has_subscribes(&self) -> bool {
        self.0.read().unwrap().has_subscribes()
    }

    pub fn snapshot<F>(&self, callback: F) -> ResultType<()>
    where
        F: FnMut(ServiceSwap<T>) -> ResultType<()>,
    {
        if self.0.read().unwrap().new_subscribes.len() > 0 {
            log::info!("Call snapshot of {} service", self.name());
            let mut callback = callback;
            callback(ServiceSwap::<T>(self.clone()))?;
        }
        Ok(())
    }

    #[inline]
    pub fn send(&self, msg: Message) {
        self.send_shared(Arc::new(msg));
    }

    pub fn send_to(&self, msg: Message, id: i32) {
        if let Some(s) = self.0.write().unwrap().subscribes.get_mut(&id) {
            s.send(Arc::new(msg));
        }
    }

    pub fn send_to_others(&self, msg: Message, id: i32) {
        let msg = Arc::new(msg);
        let mut lock = self.0.write().unwrap();
        for (sid, s) in lock.subscribes.iter_mut() {
            if *sid != id {
                s.send(msg.clone());
            }
        }
    }

    pub fn send_shared(&self, msg: Arc<Message>) {
        let mut lock = self.0.write().unwrap();
        for s in lock.subscribes.values_mut() {
            s.send(msg.clone());
        }
    }

    pub fn send_video_frame(&self, msg: Message) -> HashSet<i32> {
        self.send_video_frame_shared(Arc::new(msg))
    }

    pub fn send_video_frame_shared(&self, msg: Arc<Message>) -> HashSet<i32> {
        let mut conn_ids = HashSet::new();
        let mut lock = self.0.write().unwrap();
        for s in lock.subscribes.values_mut() {
            s.send(msg.clone());
            conn_ids.insert(s.id());
        }
        conn_ids
    }

    pub fn send_without(&self, msg: Message, sub: i32) {
        let mut lock = self.0.write().unwrap();
        let msg = Arc::new(msg);
        for s in lock.subscribes.values_mut() {
            if sub != s.id() {
                s.send(msg.clone());
            }
        }
    }

    // One worker per service. Register under the subscription lock so a viewer
    // arriving between the empty check and recv cannot miss the wakeup. The
    // first subscription or shutdown drops the only sender, even before recv.
    fn wait_while_idle(&self) {
        let wake = {
            let mut lock = self.0.write().unwrap();
            if !lock.active || lock.has_subscribes() {
                return;
            }
            let (tx, rx) = std::sync::mpsc::channel();
            lock.idle_wake = Some(tx);
            rx
        };
        let _ = wake.recv();
    }

    pub fn repeat<S, F, Svc>(svc: &Svc, interval_ms: u64, callback: F)
    where
        F: 'static + FnMut(Svc, &mut S) -> ResultType<()> + Send,
        S: 'static + Default + Reset,
        Svc: 'static + Clone + Send + DerefMut<Target = ServiceTmpl<T>>,
    {
        let interval = time::Duration::from_millis(interval_ms);
        let mut callback = callback;
        let sp = svc.clone();
        let thread = thread::spawn(move || {
            let mut state = S::default();
            let mut may_reset = false;
            while sp.active() {
                let now = time::Instant::now();
                if sp.has_subscribes() {
                    if !may_reset {
                        may_reset = true;
                        state.init();
                    }
                    if let Err(err) = callback(sp.clone(), &mut state) {
                        log::error!("Error of {} service: {}", sp.name(), err);
                        thread::sleep(time::Duration::from_millis(MAX_ERROR_TIMEOUT));
                        #[cfg(windows)]
                        crate::platform::windows::try_change_desktop();
                    }
                } else {
                    if may_reset {
                        state.reset();
                        may_reset = false;
                    }
                    sp.wait_while_idle();
                    continue;
                }
                let elapsed = now.elapsed();
                if elapsed < interval {
                    thread::sleep(interval - elapsed);
                }
            }
            log::info!("Service {} exit", sp.name());
        });
        svc.0.write().unwrap().handle = Some(thread);
    }

    pub fn run<F, Svc>(svc: &Svc, callback: F)
    where
        F: 'static + FnMut(Svc) -> ResultType<()> + Send,
        Svc: 'static + Clone + Send + DerefMut<Target = ServiceTmpl<T>>,
    {
        let sp = svc.clone();
        let mut callback = callback;
        let thread = thread::spawn(move || {
            let mut error_timeout = HIBERNATE_TIMEOUT;
            let mut refresh = restart::RefreshLimiter::default();
            while sp.active() {
                if sp.has_subscribes() {
                    log::debug!("Enter {} service inner loop", sp.name());
                    let tm = time::Instant::now();
                    if let Err(err) = callback(sp.clone()) {
                        if err.is::<VideoRefresh>() && refresh.immediate(tm.elapsed()) {
                            // A normal switch should not wait for either the error
                            // backoff or the idle poll before delivering its keyframe.
                            error_timeout = HIBERNATE_TIMEOUT;
                            #[cfg(windows)]
                            crate::platform::windows::try_change_desktop();
                            continue;
                        }
                        log::error!("Error of {} service: {}", sp.name(), err);
                        if tm.elapsed() > time::Duration::from_millis(MAX_ERROR_TIMEOUT) {
                            error_timeout = HIBERNATE_TIMEOUT;
                        } else {
                            error_timeout *= 2;
                        }
                        if error_timeout > MAX_ERROR_TIMEOUT {
                            error_timeout = MAX_ERROR_TIMEOUT;
                        }
                        thread::sleep(time::Duration::from_millis(error_timeout));
                        #[cfg(windows)]
                        crate::platform::windows::try_change_desktop();
                    } else {
                        log::debug!("Exit {} service inner loop", sp.name());
                        refresh = restart::RefreshLimiter::default();
                    }
                } else {
                    refresh = restart::RefreshLimiter::default();
                    sp.wait_while_idle();
                    continue;
                }
                if sp.ok() {
                    thread::sleep(time::Duration::from_millis(HIBERNATE_TIMEOUT));
                }
            }
            log::info!("Service {} exit", sp.name());
        });
        svc.0.write().unwrap().handle = Some(thread);
    }

    #[inline]
    pub fn active(&self) -> bool {
        self.0.read().unwrap().active
    }
}

impl<T: Subscriber + From<ConnInner>> ServiceSwap<T> {
    #[inline]
    pub fn send(&self, msg: Message) {
        self.send_shared(Arc::new(msg));
    }

    #[inline]
    pub fn send_shared(&self, msg: Arc<Message>) {
        (self.0).0.write().unwrap().send_new_subscribes(msg);
    }

    #[inline]
    pub fn has_subscribes(&self) -> bool {
        (self.0).0.read().unwrap().subscribes.len() > 0
    }
}

impl<T: Subscriber + From<ConnInner>> Drop for ServiceSwap<T> {
    fn drop(&mut self) {
        (self.0).0.write().unwrap().swap_new_subscribes();
    }
}

#[cfg(test)]
mod idle_tests {
    use super::*;
    use std::sync::mpsc;

    const LIMIT: time::Duration = time::Duration::from_secs(3);

    fn wait_for_worker(service: &GenericService) {
        let start = time::Instant::now();
        while service.0.read().unwrap().idle_wake.is_none() {
            assert!(start.elapsed() < LIMIT, "worker never went idle");
            thread::sleep(time::Duration::from_millis(1));
        }
    }

    fn stop(service: EmptyExtraFieldService) {
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            service.join();
            tx.send(()).unwrap();
        });
        rx.recv_timeout(LIMIT).expect("idle join stalled");
    }

    #[test]
    fn subscriptions_wake_each_idle_run_and_shutdown() {
        for snapshot in [true, false] {
            let service = EmptyExtraFieldService::new("test".into(), snapshot);
            let (tx, rx) = mpsc::channel();
            GenericService::run(&service, move |sp| {
                if snapshot {
                    sp.snapshot(|_| Ok(()))?;
                }
                sp.on_unsubscribe(1);
                tx.send(time::Instant::now()).unwrap();
                Ok(())
            });
            let mut delays = Vec::new();
            for _ in 0..20 {
                wait_for_worker(&service);
                let viewer = ConnInner::new(1, None, None);
                let start = time::Instant::now();
                service.on_subscribe(viewer);
                delays.push(rx.recv_timeout(LIMIT).unwrap() - start);
            }
            delays.sort();
            println!("snapshot={snapshot} wake median {:?}, max {:?}", delays[10], delays[19]);
            stop(service);
        }
    }

    #[derive(Default)]
    struct State(bool);

    impl Reset for State {
        fn init(&mut self) {
            assert!(!self.0);
            self.0 = true;
        }
        fn reset(&mut self) {
            assert!(self.0);
            self.0 = false;
        }
    }

    #[test]
    fn repeat_resets_and_reinitializes_after_idle() {
        let service = EmptyExtraFieldService::new("repeat".into(), false);
        let (tx, rx) = mpsc::channel();
        service.on_subscribe(ConnInner::new(1, None, None));
        GenericService::repeat::<State, _, _>(&service, 5, move |sp, state| {
            assert!(state.0);
            sp.on_unsubscribe(1);
            tx.send(()).unwrap();
            Ok(())
        });
        rx.recv_timeout(LIMIT).unwrap();
        wait_for_worker(&service);
        service.on_subscribe(ConnInner::new(1, None, None));
        rx.recv_timeout(LIMIT).unwrap();
        wait_for_worker(&service);
        stop(service);
    }

    #[test]
    fn already_subscribed_or_stopped_workers_skip_wait() {
        let service = GenericService::new("test".into(), true);
        service.on_subscribe(ConnInner::new(1, None, None));
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            service.wait_while_idle();
            service.on_unsubscribe(1);
            service.join();
            service.wait_while_idle();
            tx.send(()).unwrap();
        });
        rx.recv_timeout(LIMIT).unwrap();
    }
}

#[cfg(test)]
mod moonlight_tests {
    use super::*;
    use std::sync::atomic::Ordering;

    #[test]
    fn fallback_tracks_active_and_pending_viewers() {
        let service = GenericService::new("monitor".into(), true);
        let first = ConnInner::new(1, None, None);
        service.on_subscribe(first.clone());
        assert!(!service.all_using_moonlight());
        service.snapshot(|_| Ok(())).unwrap();
        first.moonlight_active.store(true, Ordering::Relaxed);
        assert!(service.all_using_moonlight());

        service.on_subscribe(ConnInner::new(2, None, None));
        assert!(!service.all_using_moonlight());
        service.on_unsubscribe(2);
        assert!(service.all_using_moonlight());
        first.moonlight_active.store(false, Ordering::Relaxed);
        assert!(!service.all_using_moonlight());
    }
}
