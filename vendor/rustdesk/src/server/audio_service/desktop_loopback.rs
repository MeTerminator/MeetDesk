use super::{audio_capture_error::CaptureErrorHandler, audio_capture_queue::CapturePcmSender};
use hbb_common::{anyhow::bail, ResultType};
use std::{
    ffi::c_void,
    sync::{atomic::{AtomicBool, Ordering}, mpsc, Arc},
    thread::{self, JoinHandle},
};

extern "C" {
    fn meetdesk_capture_desktop_audio(
        context: *mut c_void,
        ready: extern "C" fn(*mut c_void),
        packet: extern "C" fn(*mut c_void, *const f32),
        stopping: extern "C" fn(*mut c_void) -> bool,
    ) -> i32;
}

struct Capture {
    sender: CapturePcmSender,
    stop: Arc<AtomicBool>,
    ready: Option<mpsc::Sender<i32>>,
}

// All callbacks run synchronously on the capture thread. The context and sample
// buffer remain alive for the entire call; submit copies the 10 ms stereo frame.
extern "C" fn ready(context: *mut c_void) {
    let state = unsafe { &mut *context.cast::<Capture>() };
    if let Some(ready) = state.ready.take() {
        let _ = ready.send(0);
    }
}

extern "C" fn packet(context: *mut c_void, samples: *const f32) {
    let state = unsafe { &mut *context.cast::<Capture>() };
    state.sender.submit(unsafe { std::slice::from_raw_parts(samples, 960) });
}

extern "C" fn stopping(context: *mut c_void) -> bool {
    let state = unsafe { &*context.cast::<Capture>() };
    state.stop.load(Ordering::Relaxed)
}

pub(super) struct DesktopLoopback {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl DesktopLoopback {
    pub(super) fn start(sender: CapturePcmSender, errors: CaptureErrorHandler) -> ResultType<Self> {
        let (tx, rx) = mpsc::channel();
        let stop = Arc::new(AtomicBool::new(false));
        let mut state = Capture { sender, stop: stop.clone(), ready: Some(tx) };
        let worker = thread::Builder::new().name("desktop-loopback".into()).spawn(move || {
            let hr = unsafe {
                meetdesk_capture_desktop_audio((&mut state as *mut Capture).cast(), ready, packet, stopping)
            };
            if let Some(ready) = state.ready.take() {
                let _ = ready.send(hr);
            } else if hr < 0 && !state.stop.load(Ordering::Relaxed) {
                errors.process_frame(|| bail!("Desktop loopback stopped: {hr:#010x}"));
            }
        })?;
        let stream = Self { stop, thread: Some(worker) };
        let hr = rx.recv()?;
        if hr < 0 { bail!("Desktop loopback unavailable: {hr:#010x}"); }
        Ok(stream)
    }
}

impl Drop for DesktopLoopback {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(worker) = self.thread.take() {
            let _ = worker.join();
        }
    }
}
