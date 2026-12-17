use crate::meetdesk_video_profile::{VideoProfile, MAX_VIDEO_FPS, MAX_VIDEO_MBPS};
use std::{
    io::{BufRead, BufReader, Read},
    net::{Ipv4Addr, SocketAddr},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicBool, AtomicU8, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

use base::message_proto::{
    MeetdeskStreamOffer, MeetdeskStreamProfile, MeetdeskStreamRequest, Message, Misc,
};

const START_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_FRAME_EDGE: u32 = 4096;
const MAX_FRAME_PIXELS: u32 = 3840 * 2160;
const WAITING: u8 = 0;
const STREAMING: u8 = 1;
const ENDED: u8 = 2;

static STATE: Mutex<State> = Mutex::new(State {
    round: None,
    offer: None,
    stream: None,
    failed: false,
    unavailable: "",
    prefer_rustdesk: false,
    stopped: false,
});

struct Offer {
    executable: PathBuf,
    address: SocketAddr,
    certificate: String,
    token: String,
    size: (u32, u32),
    profile: VideoProfile,
}

struct State {
    round: Option<u32>,
    offer: Option<Offer>,
    stream: Option<Stream>,
    failed: bool,
    unavailable: &'static str,
    prefer_rustdesk: bool,
    stopped: bool,
}

#[derive(Default)]
struct StreamStats {
    sequence: u64,
    sample: String,
    updated: Option<Instant>,
}

impl StreamStats {
    fn record(&mut self, sample: &str) {
        self.sequence = self.sequence.wrapping_add(1);
        self.sample.clear();
        self.sample.push_str(sample);
        self.updated = Some(Instant::now());
    }

    fn current_at(&self, now: Instant) -> Option<&str> {
        // Moonlight normally reports once per second, but stops reporting without decoded frames.
        self.updated.filter(|time| now.duration_since(*time) < Duration::from_secs(3))
            .map(|_| self.sample.as_str())
    }
}

struct Stream {
    child: Child,
    live_500: Arc<AtomicBool>,
    started: Instant,
    event: Arc<AtomicU8>,
    video_mode: Arc<AtomicU8>,
    stats: Arc<Mutex<StreamStats>>,
}

impl Stream {
    fn start(offer: &Offer) -> std::io::Result<Self> {
        let mut command = Command::new(&offer.executable);
        if let Some(directory) = offer.executable.parent() {
            command.current_dir(directory);
        }
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(winapi::um::winbase::CREATE_NO_WINDOW);
        }
        let mut child = command
            .env("MEETDESK_REPORT_LIVE_500", "1")
            .arg("--meetdesk-embedded")
            .arg(offer.size.0.to_string())
            .arg(offer.size.1.to_string())
            .env("MEETDESK_SOFTWARE_DECODE", if offer.profile.software_decode { "1" } else { "0" })
            .env("MEETDESK_VIDEO_FPS", offer.profile.fps.to_string())
            .env(
                "MEETDESK_VIDEO_HDR",
                if offer.profile.hdr { "1" } else { "0" },
            )
            .env(
                "MEETDESK_VIDEO_444",
                if offer.profile.true_color { "1" } else { "0" },
            )
            .env(
                "MEETDESK_VIDEO_BITRATE_KBPS",
                offer.profile.bitrate_kbps(offer.size).to_string(),
            )
            .stdin(Stdio::null())
            .env("MEETDESK_MOONLIGHT_RELAY", offer.address.to_string())
            .env("MEETDESK_MOONLIGHT_CERT", &offer.certificate)
            .env("MEETDESK_MOONLIGHT_SESSION", &offer.token)
            .env("MEETDESK_BUNDLED_STREAMING", "1")
            .stdout(Stdio::piped())
            .spawn()?;
        let live_500 = Arc::new(AtomicBool::new(false));
        let event = Arc::new(AtomicU8::new(WAITING));
        let video_mode = Arc::new(AtomicU8::new(0));
        let stats = Arc::new(Mutex::new(StreamStats::default()));
        if let Some(stdout) = child.stdout.take() {
            let live_500 = live_500.clone();
            let event = event.clone();
            let stats = stats.clone();
            let video_mode = video_mode.clone();
            std::thread::spawn(move || {
                read_output(stdout, &event, &stats, &video_mode, &live_500, present_frame);
                event.store(ENDED, Ordering::Release);
            });
        }
        Ok(Self {
            child,
            live_500,
            started: Instant::now(),
            event,
            video_mode,
            stats,
        })
    }

    fn ready(&self) -> bool {
        self.event.load(Ordering::Acquire) == STREAMING
    }

    fn ended(&mut self) -> bool {
        !matches!(self.child.try_wait(), Ok(None))
            || self.event.load(Ordering::Acquire) == ENDED
            || (!self.ready() && self.started.elapsed() >= START_TIMEOUT)
    }
}

impl Drop for Stream {
    fn drop(&mut self) {
        if matches!(self.child.try_wait(), Ok(None)) {
            if let Err(error) = self.child.kill().and_then(|_| self.child.wait()) {
                hbb_common::log::warn!("Could not stop Moonlight: {error}");
            }
        }
    }
}

fn read_output(
    stdout: impl Read,
    event: &AtomicU8,
    stats: &Mutex<StreamStats>,
    video_mode: &AtomicU8,
    live_500: &AtomicBool,
    mut present: impl FnMut(u32, u32, &mut Vec<u8>) -> bool,
) {
    let mut input = BufReader::new(stdout);
    let mut header = String::new();
    let mut pixels = Vec::new();
    while event.load(Ordering::Acquire) != ENDED {
        header.clear();
        if (&mut input)
            .take(128)
            .read_line(&mut header)
            .ok()
            .unwrap_or(0)
            == 0
            || !header.ends_with('\n')
        {
            return;
        }
        let header = header.trim_end();
        if let Some(size) = header.strip_prefix("MEETDESK_FRAME ") {
            let Some((width, height, len)) = frame_size(size) else {
                return;
            };
            pixels.resize(len, 0);
            if input.read_exact(&mut pixels).is_err() {
                return;
            }
            if event.load(Ordering::Acquire) != ENDED && present(width, height, &mut pixels) {
                let _ =
                    event.compare_exchange(WAITING, STREAMING, Ordering::AcqRel, Ordering::Acquire);
            }
        } else if header == "MEETDESK_LIVE_500" {
            live_500.store(true, Ordering::Release);
        } else if let Some(mode) = header.strip_prefix("MEETDESK_VIDEO_MODE ") {
            if let Some(mode) = mode.parse::<u8>().ok().filter(|mode| *mode < 64 && mode & 12 != 8 && mode & 48 != 32) {
                video_mode.store(mode, Ordering::Release);
            }
        } else if let Some(sample) = header.strip_prefix("MEETDESK_MOONLIGHT_STATS ") {
            let fields: Vec<_> = sample.split_ascii_whitespace().collect();
            if matches!(fields.len(), 5 | 8)
                && fields
                    .iter()
                    .all(|field| field.parse::<f64>().is_ok_and(f64::is_finite))
            {
                if let Ok(mut stats) = stats.lock() {
                    stats.record(sample);
                }
            }
        } else {
            return;
        }
    }
}

fn frame_size(size: &str) -> Option<(u32, u32, usize)> {
    let (width, height) = size.split_once(' ')?;
    let width: u32 = width.parse().ok()?;
    let height: u32 = height.parse().ok()?;
    if !(1..=MAX_FRAME_EDGE).contains(&width)
        || !(1..=MAX_FRAME_EDGE).contains(&height)
        || width * height > MAX_FRAME_PIXELS
    {
        return None;
    }
    Some((width, height, (width * height * 4) as usize))
}

#[cfg(all(any(target_os = "macos", target_os = "linux", windows), not(feature = "flutter")))]
fn present_frame(width: u32, height: u32, pixels: &mut Vec<u8>) -> bool {
    crate::meetdesk_qt_session::present_frame(width as usize, height as usize, pixels)
}

#[cfg(not(any(
    target_os = "macos",
    target_os = "linux",
    windows,
    target_os = "android",
    target_os = "ios",
    feature = "flutter"
)))]
fn present_frame(width: u32, height: u32, pixels: &mut Vec<u8>) -> bool {
    crate::ui::remote::render_meetdesk_video(width as i32, height as i32, pixels)
}

#[cfg(any(target_os = "android", target_os = "ios", feature = "flutter"))]
fn present_frame(_: u32, _: u32, _: &mut Vec<u8>) -> bool {
    false
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Display {
    index: i32,
    width: i32,
    height: i32,
}

impl Display {
    fn stream_size(self) -> (u32, u32) {
        // Preserve the monitor's aspect ratio and bound the cost of transferring BGRA frames.
        let pixels = f64::from(self.width) * f64::from(self.height);
        let scale = 1.0_f64
            .min(f64::from(MAX_FRAME_EDGE) / f64::from(self.width.max(self.height)))
            .min((f64::from(MAX_FRAME_PIXELS) / pixels).sqrt());
        let even = |dimension: i32| ((dimension as f64 * scale) as u32 & !1).max(2);
        (even(self.width), even(self.height))
    }
}

fn valid_token(token: &str) -> bool {
    token.len() == 64 && token.bytes().all(|byte| byte.is_ascii_hexdigit())
}

struct LatencyControl {
    level: usize,
    healthy: u8,
    congested: u8,
    minimum_rtt: f64,
    fps_ready: u8,
    requested_kbps: u32,
    delivery_cap_kbps: u32,
    sample: u64,
}

impl Default for LatencyControl {
    fn default() -> Self {
        Self { level: 4, healthy: 0, congested: 0, minimum_rtt: f64::INFINITY, fps_ready: 0, requested_kbps: 0,
               delivery_cap_kbps: MAX_VIDEO_MBPS * 1000, sample: 0 }
    }
}

impl LatencyControl {
    fn observe(&mut self, sequence: u64, stats: &str, fps: u32) {
        if sequence == self.sample { return; }
        self.sample = sequence;
        let mut values = stats.split_ascii_whitespace();
        let Some(presented) = values.next().and_then(|v| v.parse::<f64>().ok()) else { return };
        let mut fields = values.map(|v| v.parse::<f64>().ok());
        let (Some(Some(_mbps)), Some(Some(rtt)), Some(Some(loss)), Some(Some(decode))) =
            (fields.next(), fields.next(), fields.next(), fields.next()) else { return };

        if rtt > 0.0 {
            self.minimum_rtt = (self.minimum_rtt + 0.5).min(rtt);
        }
        let frame_ms = 1000.0 / f64::from(fps);
        let queue_ms = if rtt > 0.0 { rtt - self.minimum_rtt } else { 0.0 };
        if queue_ms > 15.0 || loss >= 1.0 || decode >= frame_ms {
            self.fps_ready = 0;
            self.congested += 1;
            if self.congested >= 3 {
                // A quiet desktop is application-limited. Only use measured
                // delivery to constrain the encoder when the network backs up.
                if queue_ms > 15.0 || loss >= 1.0 {
                    // Payload throughput depends on screen motion, even on a fast LAN.
                    // Reduce the active encoder budget gradually on sustained congestion.
                    if self.requested_kbps > 0 {
                        self.delivery_cap_kbps = (self.requested_kbps.min(self.delivery_cap_kbps) * 85 / 100).max(1000);
                    }
                }
                self.level = self.level.saturating_sub(1);
                self.congested = 0;
            }
            self.healthy = 0;
        } else if queue_ms < 6.0 && loss < 0.2 && decode < 0.7 * frame_ms {
            self.congested = 0;
            if presented >= f64::from(fps) * 0.94 && decode < frame_ms * 0.4 {
                self.fps_ready += 1;
                if self.fps_ready >= 30 {
                    self.level = (self.level + 1).min(4);
                    self.fps_ready = 0;
                }
            } else {
                self.fps_ready = 0;
            }
            self.healthy += 1;
            if self.healthy >= 8 {
                self.delivery_cap_kbps = (self.delivery_cap_kbps + (self.delivery_cap_kbps / 4).max(500))
                    .min(MAX_VIDEO_MBPS * 1000);

                self.healthy = 0;
            }
        } else {
            self.fps_ready = 0;
            self.congested = 0;
            self.healthy = 0;
        }
    }

    fn apply(&self, mut profile: VideoProfile) -> VideoProfile {
        if profile.fixed_kbps == 0 {
            profile.delivery_cap_kbps = self.delivery_cap_kbps;
        }
        if profile.automatic_fps {
            // Leave more bits for each frame on constrained links. A manual FPS
            // choice takes precedence over both the bandwidth and latency limits.
            let budget_kbps = if profile.fixed_kbps == 0 {
                self.delivery_cap_kbps
            } else {
                profile.fixed_kbps
            };
            let bandwidth_fps = if budget_kbps == 500 { 15 } else { (budget_kbps / 50).max(20) };
            profile.fps = profile.fps.min(bandwidth_fps)
                .min([30, 45, 60, 120, MAX_VIDEO_FPS][self.level]);
        }
        profile
    }
}

#[derive(Default)]
struct StreamRecovery {
    attempts: u8,
    retry_at: Option<Instant>,
    streaming_since: Option<Instant>,
}

impl StreamRecovery {
    fn failed(&mut self, now: Instant) {
        self.streaming_since = None;
        if self.attempts < 3 && self.retry_at.is_none() {
            self.retry_at = Some(now + Duration::from_secs(1 << self.attempts));
            self.attempts += 1;
        }
    }

    fn observe(&mut self, streaming: bool, now: Instant) {
        if !streaming {
            self.streaming_since = None;
            return;
        }
        // A few frames from a flapping stream must not fund endless restarts.
        self.retry_at = None;
        if now.duration_since(*self.streaming_since.get_or_insert(now)) >= Duration::from_secs(30) {
            self.attempts = 0;
        }
    }

    fn due(&mut self, now: Instant) -> bool {
        self.retry_at.take_if(|at| *at <= now).is_some()
    }
}

pub(crate) struct Round {
    pub(crate) diagnostics: crate::meetdesk_debug::Endpoint,
    latency: LatencyControl,
    id: u32,
    relay: Option<crate::meetdesk_moonlight_relay::Relay>,
    display: Option<Display>,
    request_id: u32,
    awaiting_offer: bool,
    offer_deadline: Option<Instant>,
    supported: bool,
    live_display: bool,
    pending_switch: bool,
    recovery: StreamRecovery,
    secure_desktop: bool,
    profile: VideoProfile,
}

impl Round {
    pub(crate) fn begin(round: u32, profile: VideoProfile) -> Option<Self> {
        if !crate::meetdesk_session::can_use_moonlight() {
            return None;
        }
        let mut state = STATE.lock().ok()?;
        if state.stopped {
            return None;
        }
        state.reset();
        state.round = Some(round);
        Some(Self {
            diagnostics: Default::default(),
            id: round,
            relay: None,
            display: None,
            request_id: 0,
            awaiting_offer: false,
            offer_deadline: None,
            supported: false,
            live_display: false,
            pending_switch: false,
            recovery: StreamRecovery::default(),
            secure_desktop: false,
            latency: LatencyControl::default(),
            profile: LatencyControl::default().apply(profile),
        })
    }

    pub(crate) fn debug_poll(&mut self) -> Option<Message> {
        if !self.supported { return None; }
        self.diagnostics.poll(self.relay.as_ref().map(|relay| relay.video_queue_bytes()))
    }

    pub(crate) fn set_capabilities(&mut self, supported: bool, live_display: bool) {
        if supported && !self.supported {
            self.display = None;
        }
        self.supported = supported;
        self.live_display = live_display;
    }

    pub(crate) fn pending_display_message(&mut self) -> Option<Message> {
        if !self.awaiting_offer && self.live_display {
            let switch = std::mem::take(&mut self.pending_switch);
            return self.profile_message(self.display?, switch);
        }
        None
    }

    pub(crate) fn restart_capture(&mut self) -> Option<Message> {
        self.display.and_then(|display| self.start_display(display))
    }

    pub(crate) fn invalidate_display(&mut self) {
        self.display = None;
    }

    // Sunshine inherits a socket tied to the old portal session. A profile
    // update alone cannot redirect that socket to a replacement grant.
    pub(crate) fn reopen_portal(&mut self, index: i32, width: i32, height: i32) -> Option<Message> {
        if index < 0 || width <= 0 || height <= 0 {
            return None;
        }
        self.start_display(Display { index, width, height })
    }

    pub(crate) fn switch_display(
        &mut self,
        index: i32,
        width: i32,
        height: i32,
    ) -> Option<Message> {
        if index < 0 || width <= 0 || height <= 0 {
            return None;
        }
        let display = Display {
            index,
            width,
            height,
        };
        if self.display == Some(display) {
            return None;
        }
        if self.live_display && self.awaiting_offer {
            self.pending_switch = true;
            self.display = Some(display);
            return None;
        }
        if self.live_display && self.relay.is_some() && !self.secure_desktop {
            self.display = Some(display);
            return self.profile_message(display, true);
        }
        self.start_display(display)
    }

    pub(crate) fn update_profile(&mut self, profile: VideoProfile) -> Option<Message> {
        // Host::start allows 40 seconds for cold startup before returning an offer.
        if self.awaiting_offer && self.offer_deadline.is_some_and(|at| Instant::now() >= at) {
            self.awaiting_offer = false;
            self.offer_deadline = None;
            self.recovery.failed(Instant::now());
            self.unavailable("host-unavailable");
        }
        if self.recovery.due(Instant::now()) {
            if !self.secure_desktop && STATE.lock().is_ok_and(|state| {
                state.round == Some(self.id) && !state.prefer_rustdesk && state.stream.is_none()
            }) {
                return self.display.and_then(|display| self.start_display(display));
            }
        }
        if self.live_display && !self.secure_desktop && !self.awaiting_offer {
            if let Ok(state) = STATE.lock() {
                if let Some(stream) = state.stream.as_ref().filter(|s| state.round == Some(self.id) && s.ready()) {
                    if let Ok(stats) = stream.stats.lock() {
                        if let Some(display) = self.display {
                            self.latency.requested_kbps = self.profile.bitrate_kbps(self.profile.size(display.stream_size()));
                        }
                        if let Some(sample) = stats.current_at(Instant::now()) {
                            self.latency.observe(stats.sequence, sample, self.profile.fps);
                        }
                    }
                }
            }
        }
        let profile = self.latency.apply(profile);
        if profile == self.profile {
            return None;
        }
        let restart =
            self.profile.hdr != profile.hdr || self.profile.true_color != profile.true_color
                || self.profile.software_decode != profile.software_decode;
        self.profile = profile;
        if restart {
            return self.display.and_then(|display| self.start_display(display));
        }
        if self.awaiting_offer || self.secure_desktop {
            return None;
        }
        self.profile_message(self.display?, false)
    }

    fn profile_message(&mut self, display: Display, switch: bool) -> Option<Message> {
        let profile = self.profile;
        let mut state = STATE.lock().ok()?;
        if state.round != Some(self.id) {
            return None;
        }
        if profile.fixed_kbps == 500
            && !state.prefer_rustdesk
            && state.stream.as_ref().is_some_and(|stream| !stream.live_500.load(Ordering::Acquire))
        {
            // A new offer already starts Moonlight with the requested size and bitrate.
            if !switch && state.offer.as_ref().is_some_and(|offer| {
                offer.profile == profile && offer.size == profile.size(display.stream_size())
            }) {
                return None;
            }
            drop(state);
            return self.start_display(display);
        }
        let offer = state.offer.as_mut()?;
        offer.size = profile.size(display.stream_size());
        offer.profile = profile;
        let (width, height) = offer.size;
        let bitrate_kbps = profile.bitrate_kbps(offer.size);
        let mut misc = Misc::new();
        misc.set_meetdesk_stream_profile(MeetdeskStreamProfile {
            id: self.request_id,
            fps: profile.fps,
            bitrate_kbps,
            width,
            height,
            true_color: profile.true_color,
            hdr: profile.hdr,
            selected_display: if switch { display.index as u32 + 1 } else { 0 },
            ..Default::default()
        });
        let mut message = Message::new();
        message.set_misc(misc);
        Some(message)
    }

    fn start_display(&mut self, display: Display) -> Option<Message> {
        let mut state = STATE.lock().ok()?;
        if state.round != Some(self.id) {
            return None;
        }
        self.recovery.retry_at = None;
        self.recovery.streaming_since = None;
        self.display = Some(display);
        if self.secure_desktop {
            return None;
        }
        if crate::meetdesk_streaming_paths::moonlight().is_none() {
            state.unavailable = "client-missing";
            return None;
        }
        if !self.supported {
            state.unavailable = "host-unavailable";
            return None;
        }
        state.stop_stream();
        state.offer = None;
        state.failed = false;
        state.unavailable = if state.prefer_rustdesk {
            ""
        } else {
            "starting"
        };
        self.relay.take();
        self.pending_switch = false;
        self.request_id = self.request_id.checked_add(1)?;
        self.awaiting_offer = true;
        self.offer_deadline = Some(Instant::now() + Duration::from_secs(45));
        let mut misc = Misc::new();
        misc.set_meetdesk_embedded_request(MeetdeskStreamRequest {
            id: self.request_id,
            display: display.index as u32,
            hdr: self.profile.hdr,
            batch_video: true,
            ..Default::default()
        });
        let mut message = Message::new();
        message.set_misc(misc);
        Some(message)
    }

    pub(crate) fn set_secure_desktop(&mut self, secure: bool) -> Option<Message> {
        if self.secure_desktop == secure {
            return None;
        }
        self.secure_desktop = secure;
        if !secure {
            return self.display.and_then(|display| self.start_display(display));
        }
        let mut state = STATE.lock().ok()?;
        if state.round == Some(self.id) {
            state.stop_stream();
            state.offer = None;
            state.failed = false;
            state.unavailable = "secure-desktop";
            self.relay.take();
            self.awaiting_offer = false;
        }
        None
    }

    pub(crate) async fn negotiate(
        &mut self,
        offer: MeetdeskStreamOffer,
        relay_output: crate::meetdesk_moonlight_relay::Sender,
    ) {
        if offer.id != self.request_id || !std::mem::take(&mut self.awaiting_offer) {
            return;
        }
        let Some(display) = self.display else { return };
        let executable = crate::meetdesk_streaming_paths::moonlight();
        let valid_port = u16::try_from(offer.port)
            .ok()
            .filter(|port| (35000..55000).contains(port));
        let Some(port) = valid_port.filter(|_| {
            valid_token(&offer.token)
                && !offer.certificate.is_empty()
                && offer.certificate.len() <= 4096
        }) else {
            self.recovery.failed(Instant::now());
            self.unavailable("host-unavailable");
            return;
        };
        let Some(executable) = executable else {
            self.unavailable("client-missing");
            return;
        };
        let relay = match crate::meetdesk_moonlight_relay::Relay::viewer(
            port,
            self.request_id,
            relay_output,
        )
        .await
        {
            Ok(relay) => relay,
            Err(error) => {
                hbb_common::log::warn!("Could not bind Moonlight tunnel ports: {error}");
                self.recovery.failed(Instant::now());
                self.unavailable("relay-ports-busy");
                return;
            }
        };
        if let Ok(mut state) = STATE.lock() {
            if state.round != Some(self.id) || state.offer.is_some() {
                return;
            }
            self.live_display = offer.live_display;
            self.relay = Some(relay);
            state.unavailable = "";
            state.offer = Some(Offer {
                executable,
                address: SocketAddr::from((Ipv4Addr::LOCALHOST, port)),
                certificate: offer.certificate,
                token: offer.token,
                size: self.profile.size(display.stream_size()),
                profile: self.profile,
            });
            if !state.prefer_rustdesk {
                state.select(true);
            }
        }
    }

    fn unavailable(&self, reason: &'static str) {
        if let Ok(mut state) = STATE.lock() {
            if state.round == Some(self.id) {
                state.unavailable = reason;
            }
        }
    }

    pub(crate) fn receive_relay(&self, payload: &hbb_common::bytes::Bytes) {
        if let Some(relay) = &self.relay {
            relay.receive(payload);
        }
    }

    pub(crate) fn poll(&mut self) -> u32 {
        let Ok(mut state) = STATE.lock() else {
            return 0;
        };
        if state.round != Some(self.id) {
            return 0;
        }
        if state.stream.as_mut().is_some_and(Stream::ended) {
            // try_wait can see process exit before the reader publishes ENDED.
            // Explicit switches already removed the child via stop_stream().
            state.failed = true;
            state.stop_stream();
            if !state.prefer_rustdesk {
                self.recovery.failed(Instant::now());
            }
        }
        let streaming = state.stream.as_ref().is_some_and(Stream::ready);
        self.recovery.observe(streaming, Instant::now());
        if streaming {
            self.request_id
        } else {
            0
        }
    }
}

impl Drop for Round {
    fn drop(&mut self) {
        if let Ok(mut state) = STATE.lock() {
            if state.round == Some(self.id) {
                state.reset();
            }
        }
    }
}

impl State {
    fn reset(&mut self) {
        self.stop_stream();
        self.round = None;
        self.offer = None;
        self.failed = false;
        self.unavailable = "";
    }

    fn stop_stream(&mut self) {
        if let Some(stream) = self.stream.take() {
            stream.event.store(ENDED, Ordering::Release);
            drop(stream);
        }
    }

    fn select(&mut self, moonlight: bool) {
        if moonlight {
            if let Some(offer) = self.offer.as_ref().filter(|_| self.stream.is_none()) {
                match Stream::start(offer) {
                    Ok(stream) => {
                        self.stream = Some(stream);
                        self.failed = false;
                    }
                    Err(error) => {
                        hbb_common::log::warn!("Could not start Moonlight: {error}");
                        self.failed = true;
                    }
                }
            }
        } else {
            self.stop_stream();
            self.failed = false;
        }
    }
}

pub(crate) fn select(moonlight: bool) {
    if let Ok(mut state) = STATE.lock() {
        state.prefer_rustdesk = !moonlight;
        state.select(moonlight);
    }
}

pub(crate) fn presenting_video() -> bool {
    STATE
        .lock()
        .ok()
        .is_some_and(|state| state.stream.as_ref().is_some_and(Stream::ready))
}

pub(crate) fn status() -> &'static str {
    let Ok(state) = STATE.lock() else { return "" };
    match state.stream.as_ref() {
        Some(stream) if stream.ready() => "moonlight",
        Some(_) => "starting",
        None if state.failed => "failed",
        None if state.offer.is_some() => "available",
        None => state.unavailable,
    }
}

pub(crate) fn stats() -> String {
    detailed_stats()
        .split_ascii_whitespace()
        .take(5)
        .collect::<Vec<_>>()
        .join(" ")
}

pub(crate) fn detailed_stats() -> String {
    STATE
        .lock()
        .ok()
        .and_then(|state| {
            state
                .stream
                .as_ref()?
                .stats
                .lock()
                .ok()
                .and_then(|stats| stats.current_at(Instant::now()).map(str::to_owned))
        })
        .unwrap_or_default()
}

pub(crate) fn video_mode() -> Option<(bool, bool, Option<bool>, Option<bool>)> {
    let state = STATE.lock().ok()?;
    let stream = state.stream.as_ref().filter(|stream| stream.ready())?;
    let mode = stream.video_mode.load(Ordering::Acquire);
    Some((mode & 1 != 0, mode & 2 != 0, (mode & 4 != 0).then_some(mode & 8 != 0),
          (mode & 16 != 0).then_some(mode & 32 != 0)))
}

pub(crate) fn shutdown() {
    if let Ok(mut state) = STATE.lock() {
        state.stopped = true;
        state.reset();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stream_retry_budget_recovers_only_after_stable_video() {
        let mut recovery = StreamRecovery::default();
        let mut now = Instant::now();
        for seconds in [1, 2, 4] {
            recovery.failed(now);
            recovery.failed(now); // duplicate failure cannot consume another attempt
            now += Duration::from_secs(seconds);
            assert!(!recovery.due(now - Duration::from_millis(1)));
            assert!(recovery.due(now));
            assert!(!recovery.due(now));
            recovery.observe(true, now);
            now += Duration::from_secs(29);
            recovery.observe(true, now);
        }
        recovery.failed(now);
        assert!(!recovery.due(now + Duration::from_secs(60)));
        recovery.observe(true, now);
        now += Duration::from_secs(30);
        recovery.observe(true, now);
        recovery.failed(now);
        assert!(recovery.due(now + Duration::from_secs(1)));
    }

    #[test]
    fn manually_recovered_stream_cancels_a_pending_retry() {
        let mut recovery = StreamRecovery::default();
        let now = Instant::now();
        recovery.failed(now);
        recovery.observe(true, now + Duration::from_millis(500));
        assert!(!recovery.due(now + Duration::from_secs(1)));
    }

    #[test]
    fn stalled_statistics_expire_until_the_next_report() {
        let mut stats = StreamStats::default();
        assert_eq!(stats.current_at(Instant::now()), None);
        stats.record("60.0 392.0");
        let reported = stats.updated.unwrap();
        assert_eq!(stats.current_at(reported + Duration::from_secs(2)), Some("60.0 392.0"));
        assert_eq!(stats.current_at(reported + Duration::from_secs(3)), None);
        stats.record("19.9 380.0");
        assert_eq!(stats.current_at(Instant::now()), Some("19.9 380.0"));
        assert_eq!(stats.sequence, 2);
    }

    #[test]
    fn isolated_loss_and_duplicate_samples_do_not_lower_quality() {
        let mut control = LatencyControl { level: 2, ..Default::default() };
        let bad = "55 8.5 20 2 3";
        let good = "60 8.5 20 0 3";
        control.observe(1, bad, 60);
        control.observe(1, bad, 60);
        control.observe(2, good, 60);
        control.observe(3, bad, 60);
        control.observe(4, bad, 60);
        assert_eq!(control.level, 2);
        control.observe(5, bad, 60);
        assert_eq!(control.level, 1);
        for sequence in 6..36 {
            control.observe(sequence, good, 60);
        }
        assert_eq!(control.level, 2);
    }

    #[test]
    fn delivery_cap_requires_congestion_and_recovers() {
        let mut control = LatencyControl::default();
        for sequence in 1..=12 {
            control.observe(sequence, "10 0.2 5 0 2", 60);
        }
        assert_eq!(control.delivery_cap_kbps, MAX_VIDEO_MBPS * 1000);
        control.requested_kbps = 20_000;
        for sequence in 13..=15 {
            control.observe(sequence, "50 8 40 0 2", 60);
        }
        assert_eq!(control.delivery_cap_kbps, 17_000);
        for sequence in 16..=23 {
            control.observe(sequence, "60 6 5 0 2", 60);
        }
        assert_eq!(control.delivery_cap_kbps, 21_250);
    }

    #[test]
    fn slow_presentation_does_not_probe_higher_fps() {
        let mut control = LatencyControl { level: 2, ..Default::default() };
        for sequence in 1..=120 {
            control.observe(sequence, "48 3.8 1 0 5", 60);
        }
        assert_eq!(control.level, 2);
    }

    #[test]
    fn low_bandwidth_preserves_frame_detail_unless_fps_is_explicit() {
        let control = LatencyControl::default();
        let mut profile = VideoProfile::from_options("custom", |_| String::new());
        profile.fps = 144;
        profile.fixed_kbps = 1000;
        let weak = control.apply(profile);
        assert_eq!((weak.fps, weak.bitrate_kbps((1920, 1080))), (20, 1000));
        assert_eq!(weak.size((1920, 1080)), (1920, 1080));
        let ultra = VideoProfile::from_options("custom", |key| match key {
            "meetdesk-bitrate-preset" => "500kbps".into(),
            _ => String::new(),
        });
        assert_eq!(control.apply(ultra).fps, 15);
        assert_eq!(ultra.size((2560, 1440)), (640, 360));
        assert_eq!(ultra.bitrate_kbps((640, 360)), 500);
        profile.automatic_fps = false;
        assert_eq!(control.apply(profile).fps, 144);

        profile.fixed_kbps = 0;
        profile.automatic_fps = true;
        let constrained = LatencyControl { delivery_cap_kbps: 2000, ..Default::default() };
        assert_eq!(constrained.apply(profile).fps, 40);
        assert_eq!(control.apply(profile).fps, 144);
    }

    #[test]
    fn starts_at_display_refresh_on_a_new_connection() {
        let mut profile = VideoProfile::from_options("", |_| String::new());
        profile.fps = 165;
        assert_eq!(LatencyControl::default().apply(profile).fps, 165);
    }

    #[test]
    fn accepts_only_fixed_length_session_tokens() {
        assert!(valid_token(&"a0".repeat(32)));
        assert!(!valid_token(&"a0".repeat(31)));
        assert!(!valid_token(&"z0".repeat(32)));
    }

    #[test]
    fn moonlight_activates_only_after_the_shared_view_presents_a_complete_frame() {
        let event = AtomicU8::new(WAITING);
        let video_mode = AtomicU8::new(0);
        let live_500 = AtomicBool::new(false);
        let stats = Mutex::new(StreamStats::default());
        let header = b"MEETDESK_FRAME 1 1\n";
        let incomplete = [header.as_slice(), &[1, 2]].concat();
        read_output(
            incomplete.as_slice(),
            &event,
            &stats,
            &video_mode,
            &live_500,
            |_, _, _| panic!("truncated frame"),
        );
        assert_eq!(event.load(Ordering::Acquire), WAITING);
        let complete = [
            b"MEETDESK_LIVE_500\nMEETDESK_VIDEO_MODE 63\n".as_slice(),
            header.as_slice(),
            &[1, 2, 3, 255],
            b"MEETDESK_MOONLIGHT_STATS 240.0 499.75 20 1.5 3.0 4.1 8.2 265\n",
        ]
        .concat();
        read_output(
            complete.as_slice(),
            &event,
            &stats,
            &video_mode,
            &live_500,
            |_, _, _| false,
        );
        assert_eq!(event.load(Ordering::Acquire), WAITING);
        read_output(
            complete.as_slice(),
            &event,
            &stats,
            &video_mode,
            &live_500,
            |width, height, pixels| {
                assert_eq!(
                    (width, height, pixels.as_slice()),
                    (1, 1, &[1, 2, 3, 255][..])
                );
                true
            },
        );
        assert_eq!(event.load(Ordering::Acquire), STREAMING);
        assert!(live_500.load(Ordering::Acquire));
        assert_eq!(video_mode.load(Ordering::Acquire), 63);
        assert_eq!(
            stats.lock().unwrap().sample,
            "240.0 499.75 20 1.5 3.0 4.1 8.2 265"
        );
    }

    #[test]
    fn embedded_frames_preserve_landscape_portrait_and_ultrawide_aspect_ratios() {
        let display = Display {
            index: 1,
            width: 3840,
            height: 2160,
        };
        assert_eq!(display.stream_size(), (3840, 2160));
        assert_eq!(
            Display {
                width: display.height,
                height: display.width,
                ..display
            }
            .stream_size(),
            (2160, 3840)
        );
        assert_eq!(
            Display {
                width: 5120,
                height: 1440,
                ..display
            }
            .stream_size(),
            (4096, 1152),
        );
        assert!(frame_size("4096 2160").is_none());
    }

    #[cfg(unix)]
    #[test]
    fn selecting_rustdesk_closes_the_moonlight_process() {
        let child = Command::new("/bin/sleep").arg("30").spawn().unwrap();
        let pid = child.id() as hbb_common::libc::pid_t;
        let event = Arc::new(AtomicU8::new(STREAMING));
        let mut state = State {
            round: Some(1),
            offer: None,
            stream: Some(Stream {
                child,
                live_500: Arc::new(AtomicBool::new(false)),
                started: Instant::now(),
                event: event.clone(),
                video_mode: Arc::new(AtomicU8::new(0)),
                stats: Arc::new(Mutex::new(StreamStats::default())),
            }),
            failed: false,
            unavailable: "",
            prefer_rustdesk: false,
            stopped: false,
        };
        state.select(false);
        assert_eq!(event.load(Ordering::Acquire), ENDED);
        assert!(state.stream.is_none());
        // Signal 0 checks for a live PID without signalling the process.
        assert_eq!(unsafe { hbb_common::libc::kill(pid, 0) }, -1);
    }
}
