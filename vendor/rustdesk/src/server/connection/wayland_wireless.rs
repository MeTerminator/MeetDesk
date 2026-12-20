// A PipeWire node has no shared display index, and an X11 logical monitor
// can reuse a physical monitor's slot. Both own a private capture and pointer.
use super::{linux_display, wayland_portal::Portal, Connection};
use base::message_proto::*;
use hbb_common::tokio::{sync::mpsc, task};
use scrap::wayland::{VirtualFrame, VirtualVideo};
use std::{
    os::fd::AsRawFd,
    sync::{mpsc as channel, Mutex},
    time::{Duration, Instant},
};

#[derive(Clone, Copy)]
enum Backend {
    Wayland,
    LogicalX11,
}

pub(super) struct Session {
    pub(super) screen: Option<DisplayInfo>,
    backend: Backend,
    worker: Option<Worker>,
}

impl Session {
    pub(super) async fn for_host(wayland: bool) -> Option<Self> {
        let backend = if wayland {
            Backend::Wayland
        } else if task::spawn_blocking(linux_display::use_logical_monitor)
            .await
            .unwrap_or(true)
        {
            Backend::LogicalX11
        } else {
            // Only a driver-backed virtual output uses the shared display list.
            return None;
        };
        Some(Self {
            screen: None,
            backend,
            worker: None,
        })
    }
}

enum Panel {
    Wayland(Portal),
    LogicalX11(linux_display::Output),
}

impl Panel {
    fn poll(&mut self) -> Result<(), String> {
        match self {
            Self::Wayland(portal) => {
                portal.poll()?;
                portal.poll_layout()
            }
            Self::LogicalX11(output) => output.check(),
        }
    }

    fn pointer(&mut self, e: MouseEvent, width: i32, height: i32) -> Result<(), String> {
        match self {
            Self::Wayland(portal) => portal.pointer(e.mask, e.x, e.y, width, height),
            Self::LogicalX11(output) => output.pointer(e.mask, e.x, e.y),
        }
    }
}

struct Worker {
    commands: channel::SyncSender<Command>,
    events: mpsc::Receiver<Event>,
}

enum Command {
    Select,
    Pointer(MouseEvent),
}

pub(super) enum Event {
    Ready(DisplayInfo),
    Frame(VirtualFrame),
    Failed(String),
}

// No display setup, portal prompts or caps negotiation on the network task.
impl Worker {
    fn start(grant: String, backend: Backend) -> Result<Self, String> {
        let (commands, input) = channel::sync_channel(32);
        let (output, events) = mpsc::channel(2);
        std::thread::Builder::new()
            .name("wireless-panel".into())
            .spawn(move || {
                let cancelled =
                    || output.is_closed() || !crate::meetdesk_session::grant_live(&grant);
                if let Err(reason) = run(backend, &input, &output, cancelled) {
                    let _ = output.blocking_send(Event::Failed(reason));
                }
            })
            .map_err(|_| "无法启动无线副屏")?;
        Ok(Self { commands, events })
    }
}

fn open_wayland(
    portal: &mut Portal,
    deadline: Instant,
    cancelled: impl Fn() -> bool,
) -> Result<Option<VirtualVideo>, String> {
    // Some compositors advertise VIRTUAL but cannot create the requested
    // output. pipewiresrc may block inside set_state for 30 seconds. Keep
    // polling the bus and able to close the session during negotiation.
    let (started, startup) = channel::sync_channel(1);
    let (fd, node) = (portal.fd(), portal.node());
    std::thread::Builder::new()
        .name("wayland-negotiate".into())
        .spawn(move || {
            let _ = started.send(VirtualVideo::open(fd.as_raw_fd(), node));
        })
        .map_err(|_| "无法启动副屏视频")?;
    loop {
        if cancelled() {
            return Ok(None);
        }
        portal.poll()?;
        match startup.recv_timeout(Duration::from_millis(25)) {
            Ok(result) => return result.map(Some),
            Err(channel::RecvTimeoutError::Timeout) if Instant::now() < deadline => (),
            _ => return Err("Wayland 桌面未能创建虚拟显示器，请检查桌面后端和 PipeWire".into()),
        }
    }
}

fn start_x11(monitor: &linux_display::Output) -> Result<VirtualVideo, String> {
    monitor.check()?;
    let (x, y, width, height) = monitor.area()?;
    VirtualVideo::open_x11(x, y, width, height)
}

// The old ximagesrc must be stopped before moving a CRTC into its rectangle.
// A new encoder starts with a keyframe. The receiver keeps its display, size
// and timeline, and never sees a desktop-relative pointer coordinate.
fn relocate(
    monitor: &linux_display::Output,
    request: linux_display::LayoutRequest,
    old: VirtualVideo,
) -> Result<(VirtualVideo, VirtualFrame), String> {
    drop(old);
    let result = (|| {
        monitor.move_to(request.direction)?;
        let mut video = start_x11(monitor)?;
        let first = video
            .next_frame(1200)?
            .ok_or("副屏重新定位后没有返回画面")?;
        monitor.check()?;
        let (_, _, w, h) = monitor.area()?;
        if !first.key || (first.width, first.height) != (w, h) {
            return Err("无法确认新的副屏画面".into());
        }
        Ok((video, first))
    })();
    // A WM can reject or only partially apply the move. Never restart the
    // stream unless the new crop and layout have both been verified.
    request
        .reply
        .send(result.as_ref().map(|_| ()).map_err(Clone::clone))
        .map_err(|_| "本机已取消切换副屏布局")?;
    result
}

fn run(
    backend: Backend,
    input: &channel::Receiver<Command>,
    output: &mpsc::Sender<Event>,
    cancelled: impl Fn() -> bool,
) -> Result<(), String> {
    static ACTIVE: Mutex<()> = Mutex::new(());
    let _lease = ACTIVE.try_lock().map_err(|_| "本机正在使用无线副屏")?;
    if cancelled() {
        return Ok(());
    }
    // Drop the capture pipeline before removing its underlying surface.
    let mut panel = match backend {
        Backend::Wayland => Panel::Wayland(Portal::open(&cancelled)?),
        Backend::LogicalX11 => Panel::LogicalX11(linux_display::Output::create_logical()?),
    };
    if cancelled() {
        return Ok(());
    }
    let deadline = Instant::now() + Duration::from_secs(7);
    let mut video = match &mut panel {
        Panel::Wayland(portal) => match open_wayland(portal, deadline, &cancelled)? {
            Some(video) => video,
            None => return Ok(()),
        },
        Panel::LogicalX11(monitor) => start_x11(monitor)?,
    };
    let mut repaint =
        matches!(backend, Backend::Wayland).then(|| Instant::now() + Duration::from_millis(1500));
    let first = loop {
        if cancelled() {
            return Ok(());
        }
        panel.poll()?;
        if let Some(frame) = video.next_frame(25)? {
            break frame;
        }
        if Instant::now() >= deadline {
            return Err(match backend {
                Backend::Wayland => "虚拟显示器没有返回画面，请检查 PipeWire 和桌面门户",
                Backend::LogicalX11 => "X11 扩展屏没有返回画面",
            }
            .into());
        }
        if repaint.is_some_and(|t| Instant::now() >= t) {
            repaint = None;
            video.request_first_frame()?;
        }
    };
    let (width, height) = (first.width, first.height);
    if !first.key || width <= 0 || height <= 0 {
        return Err("无法获取虚拟显示器的首帧".into());
    }
    let name = match &mut panel {
        Panel::Wayland(portal) => {
            // Mutter creates the input region only after mode negotiation.
            while !portal.input_ready()? {
                if cancelled() {
                    return Ok(());
                }
                if Instant::now() >= deadline {
                    return Err("无法确认虚拟屏的触控区域，请检查桌面输入服务".into());
                }
                std::thread::sleep(Duration::from_millis(15));
                portal.poll()?;
            }
            portal.bind_layout((width, height))?;
            format!("MeetDesk-Wayland-{}", portal.node())
        }
        Panel::LogicalX11(monitor) => {
            monitor.check()?;
            let (_, _, expected_width, expected_height) = monitor.area()?;
            if (width, height) != (expected_width, expected_height) {
                return Err("X11 副屏采集范围不一致".into());
            }
            monitor.name().to_owned()
        }
    };
    // The receiver sees only a single display at (0, 0). Desktop offsets
    // belong to the capture and pointer implementations on this host.
    let screen = DisplayInfo {
        name,
        online: true,
        cursor_embedded: true,
        width,
        height,
        scale: 1.0,
        ..Default::default()
    };
    if output.blocking_send(Event::Ready(screen)).is_err() {
        return Ok(());
    }

    // Keep the first keyframe even if a static desktop never produces another
    // buffer. No frames leave this worker until the receiver selects the panel.
    let deadline = Instant::now() + Duration::from_secs(8);
    while !cancelled() {
        panel.poll()?;
        match input.recv_timeout(Duration::from_millis(25)) {
            Ok(Command::Select) => break,
            Err(channel::RecvTimeoutError::Timeout) if Instant::now() < deadline => (),
            _ => return Err("移动设备未确认副屏".into()),
        }
    }
    let mut last_pts = first.pts;
    let mut offset = 0;
    let mut pending = Some(Event::Frame(first));
    while !cancelled() {
        panel.poll()?;
        if let Panel::LogicalX11(monitor) = &panel {
            if let Some(request) = monitor.take_layout_request()? {
                let (new_video, mut key) = relocate(monitor, request, video)?;
                video = new_video;
                offset = last_pts + 1 - key.pts;
                key.pts += offset;
                last_pts = key.pts;
                pending = Some(Event::Frame(key));
                continue;
            }
        }
        for command in input.try_iter().take(16) {
            if cancelled() {
                return Ok(());
            }
            if let Command::Pointer(e) = command {
                panel.pointer(e, width, height)?;
            }
        }
        let next = match pending.take() {
            Some(frame) => frame,
            None => {
                let Some(mut frame) = video.next_frame(12)? else {
                    continue;
                };
                if let Panel::LogicalX11(monitor) = &mut panel {
                    monitor.check()?;
                    frame.pts += offset;
                    last_pts = frame.pts;
                }
                if (frame.width, frame.height) != (width, height) {
                    return Err("副屏分辨率已变化，请重新连接".into());
                }
                Event::Frame(frame)
            }
        };
        // Keep processing input, cancellation and Session.Closed even with a
        // slow network. Only unencoded frames may be dropped upstream.
        match output.try_send(next) {
            Ok(()) => (),
            Err(mpsc::error::TrySendError::Closed(_)) => break,
            Err(mpsc::error::TrySendError::Full(frame)) => {
                pending = Some(frame);
                std::thread::sleep(Duration::from_millis(5));
            }
        }
    }
    Ok(())
}

pub(super) async fn next_event(session: &mut Option<Session>) -> Event {
    let Some(worker) = session.as_mut().and_then(|s| s.worker.as_mut()) else {
        return std::future::pending().await;
    };
    worker
        .events
        .recv()
        .await
        .unwrap_or_else(|| Event::Failed("无线副屏已关闭".into()))
}

fn frame_message(frame: VirtualFrame) -> Message {
    let mut video = VideoFrame::new();
    video.set_vp8s(EncodedVideoFrames {
        frames: vec![EncodedVideoFrame {
            data: frame.data.into(),
            key: frame.key,
            pts: frame.pts,
            ..Default::default()
        }],
        ..Default::default()
    });
    let mut msg = Message::new();
    msg.set_video_frame(video);
    msg
}

impl Connection {
    pub(super) async fn handle_panel_message(&mut self, msg: Message) -> bool {
        if !self.accepts_display_message(&msg) {
            return true;
        }
        let Some(session) = self.private_panel.as_mut() else {
            return false;
        };
        match msg.union {
            Some(message::Union::Misc(m)) => match m.union {
                Some(misc::Union::ToggleVirtualDisplay(_)) if session.worker.is_none() => {
                    let Some(grant) = &self.meetdesk_grant else {
                        return false;
                    };
                    if self.lr.option.supported_decoding.ability_vp8 <= 0 {
                        self.send_output_result(Err("移动设备不支持 VP8 副屏解码".into()))
                            .await;
                        return false;
                    }
                    match Worker::start(grant.id.clone(), session.backend) {
                        Ok(worker) => session.worker = Some(worker),
                        Err(error) => {
                            self.send_output_result(Err(error)).await;
                            return false;
                        }
                    }
                }
                Some(misc::Union::SwitchDisplay(_)) if !self.wireless_selected => {
                    let Some(panel) = &session.screen else {
                        return false;
                    };
                    let mut misc = Misc::new();
                    misc.set_switch_display(SwitchDisplay {
                        width: panel.width,
                        height: panel.height,
                        cursor_embedded: panel.cursor_embedded,
                        ..Default::default()
                    });
                    let mut ack = Message::new();
                    ack.set_misc(misc);
                    if self.stream.send(&ack).await.is_err() {
                        return false;
                    }
                    self.display_idx = 0;
                    self.wireless_selected = true;
                    return session
                        .worker
                        .as_ref()
                        .is_some_and(|w| w.commands.try_send(Command::Select).is_ok());
                }
                _ => (),
            },
            Some(message::Union::MouseEvent(e)) => {
                let Some(worker) = &session.worker else {
                    return false;
                };
                match worker.commands.try_send(Command::Pointer(e)) {
                    Ok(()) => (),
                    Err(channel::TrySendError::Full(Command::Pointer(e))) if e.mask == 0 => (),
                    Err(_) => return false,
                }
            }
            _ => (),
        }
        true
    }

    pub(super) async fn forward_panel_event(&mut self, event: Event) -> bool {
        if !self.authorized
            || !self.stream.is_secured()
            || !self
                .meetdesk_grant
                .as_ref()
                .is_some_and(|g| g.wireless_display && crate::meetdesk_session::grant_live(&g.id))
        {
            return false;
        }
        let Some(session) = self.private_panel.as_mut() else {
            return false;
        };
        match event {
            Event::Ready(panel) => {
                let name = panel.name.clone();
                self.wireless_monitor = Some(name.clone());
                session.screen = Some(panel.clone());
                self.send(crate::display_service::displays_to_msg(vec![panel]))
                    .await;
                self.send_output_result(Ok(name)).await;
                true
            }
            Event::Frame(frame) => {
                self.wireless_selected && self.stream.send(&frame_message(frame)).await.is_ok()
            }
            Event::Failed(reason) => {
                self.send_output_result(Err(reason)).await;
                false
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_private_frame_to_the_only_mobile_display() {
        let msg = frame_message(VirtualFrame {
            width: 1920,
            height: 1080,
            key: true,
            data: vec![1, 2, 3],
            pts: 827,
        });
        let video = msg.video_frame();
        assert_eq!(video.display, 0);
        let frames = &video.vp8s().frames;
        assert_eq!(frames.len(), 1);
        assert!(frames[0].key);
        assert_eq!(frames[0].pts, 827);
        assert_eq!(&frames[0].data[..], &[1, 2, 3]);
    }

    #[test]
    #[ignore = "requires an isolated Wayland desktop and local portal approval"]
    fn virtual_panel_lifecycle() {
        exercise_panel(Backend::Wayland);
    }

    #[test]
    #[ignore = "requires an isolated Xorg desktop with a resizable framebuffer"]
    fn logical_x11_panel_lifecycle() {
        exercise_panel(Backend::LogicalX11);
    }

    fn exercise_panel(backend: Backend) {
        let (commands, input) = channel::sync_channel(8);
        let (output, mut events) = mpsc::channel(2);
        let worker =
            std::thread::spawn(move || run(backend, &input, &output, || output.is_closed()));
        let Some(Event::Ready(screen)) = events.blocking_recv() else {
            panic!("panel creation failed: {:?}", worker.join());
        };
        assert!(screen.online && !screen.name.is_empty());
        assert_eq!((screen.x, screen.y), (0, 0));
        assert!(screen.width > 0 && screen.height > 0);
        if matches!(backend, Backend::Wayland) {
            assert!(screen.name.starts_with("MeetDesk-Wayland-"));
            assert_eq!((screen.width, screen.height), (1920, 1080));
        }
        std::thread::sleep(Duration::from_millis(200));
        assert!(matches!(
            events.try_recv(),
            Err(mpsc::error::TryRecvError::Empty)
        ));
        commands.send(Command::Select).unwrap();
        let Some(Event::Frame(first)) = events.blocking_recv() else {
            panic!("missing video")
        };
        assert!(first.key && first.data[3..6] == [0x9d, 0x01, 0x2a]);
        assert_eq!((first.width, first.height), (screen.width, screen.height));
        if matches!(backend, Backend::Wayland) {
            if linux_display::display_direction_request(None).unwrap() == Some(true) {
                use linux_display::Direction::*;
                for direction in [Left, Above, Right, Below] {
                    linux_display::display_direction_request(Some(direction)).unwrap();
                }
            }
            for mask in [0, 9, 0, 10] {
                commands
                    .send(Command::Pointer(MouseEvent {
                        mask,
                        x: screen.width / 2,
                        y: screen.height / 2,
                        ..Default::default()
                    }))
                    .unwrap();
            }
            std::thread::sleep(Duration::from_millis(500));
        } else {
            use linux_display::Direction::*;
            let mut last = first.pts;
            for direction in [Left, Above, Right, Below] {
                linux_display::display_direction_request(Some(direction)).unwrap();
                // The channel can contain up to two queued frames from the
                // previous encoder, followed by the new layout's keyframe.
                let mut found_key = false;
                for _ in 0..3 {
                    let Some(Event::Frame(frame)) = events.blocking_recv() else {
                        panic!("lost the X11 stream while repositioning")
                    };
                    assert!(frame.pts > last);
                    last = frame.pts;
                    assert_eq!((frame.width, frame.height), (screen.width, screen.height));
                    if frame.key {
                        found_key = true;
                        break;
                    }
                }
                assert!(found_key);
            }
        }
        drop(events);
        worker.join().unwrap().unwrap();
    }
}
