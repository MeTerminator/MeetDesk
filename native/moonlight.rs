use std::{
    io::{BufRead, BufReader, Read},
    net::{IpAddr, SocketAddr},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicU8, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

use crate::meetdesk_protocol::Mode;
use base::message_proto::{key_event, message, Message};

const GAMESTREAM_PORT: u16 = 47989;
const START_TIMEOUT: Duration = Duration::from_secs(15);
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

struct Stream {
    child: Child,
    started: Instant,
    event: Arc<AtomicU8>,
}

impl Stream {
    fn start(offer: &Offer) -> std::io::Result<Self> {
        let mut command = Command::new(&offer.executable);
        if let Some(directory) = offer.executable.parent() {
            command.current_dir(directory);
        }
        let mut child = command
            .args([
                "stream",
                "--display-mode",
                "windowed",
                "--capture-system-keys",
                "never",
                "--absolute-mouse",
                "--no-background-gamepad",
                "--no-game-optimization",
                "--mute-on-focus-loss",
                "--no-quit-after",
                &offer.address.to_string(),
                "Desktop",
            ])
            .stdin(Stdio::null())
            .env("MEETDESK_MOONLIGHT_PIPE", "1")
            .env("MEETDESK_BUNDLED_STREAMING", "1")
            .stdout(Stdio::piped())
            .spawn()?;
        let event = Arc::new(AtomicU8::new(WAITING));
        if let Some(stdout) = child.stdout.take() {
            let event = event.clone();
            std::thread::spawn(move || monitor_output(stdout, event));
        }
        Ok(Self {
            child,
            started: Instant::now(),
            event,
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

fn monitor_output(stdout: impl Read, event: Arc<AtomicU8>) {
    for line in BufReader::new(stdout).lines().map_while(Result::ok) {
        if record_event(&line, &event) {
            return;
        }
    }
    event.store(ENDED, Ordering::Release);
}

fn record_event(line: &str, event: &AtomicU8) -> bool {
    match line {
        "MEETDESK_MOONLIGHT_ENDED" => {
            event.store(ENDED, Ordering::Release);
            true
        }
        "MEETDESK_MOONLIGHT_READY" => {
            let _ = event.compare_exchange(WAITING, STREAMING, Ordering::AcqRel, Ordering::Acquire);
            false
        }
        _ => false,
    }
}

fn parse_address(value: &str) -> Option<SocketAddr> {
    let address = value
        .parse::<SocketAddr>()
        .or_else(|_| {
            value
                .parse::<IpAddr>()
                .map(|ip| SocketAddr::new(ip, GAMESTREAM_PORT))
        })
        .ok()?;
    let ip = address.ip().to_canonical();
    (address.port() != 0 && !ip.is_unspecified() && !ip.is_multicast())
        .then(|| SocketAddr::new(ip, address.port()))
}

pub(crate) async fn host_address(mode: Mode, local: SocketAddr) -> Option<String> {
    if mode != Mode::Control {
        return None;
    }
    if let Ok(address) = std::env::var("MEETDESK_SUNSHINE_ADDRESS") {
        return parse_address(address.trim()).map(|address| address.to_string());
    }
    crate::meetdesk_streaming_paths::sunshine()?;
    let mut address = local;
    address.set_port(GAMESTREAM_PORT);
    let address = parse_address(&address.to_string())?;
    hbb_common::tokio::time::timeout(
        Duration::from_millis(250),
        hbb_common::tokio::net::TcpStream::connect(address),
    )
    .await
    .ok()?
    .ok()?;
    Some(address.to_string())
}

pub(crate) struct Round(u32);

impl Round {
    pub(crate) fn begin(round: u32) -> Option<Self> {
        if !crate::meetdesk_session::can_use_moonlight() {
            return None;
        }
        let mut state = STATE.lock().ok()?;
        if state.stopped {
            return None;
        }
        state.reset();
        state.round = Some(round);
        Some(Self(round))
    }

    pub(crate) fn negotiate(&self, address: &str) {
        if let Ok(mut state) = STATE.lock() {
            if state.round != Some(self.0) || state.offer.is_some() {
                return;
            }
            let Some(executable) = crate::meetdesk_streaming_paths::moonlight() else {
                state.unavailable = "client-missing";
                return;
            };
            let Some(address) = parse_address(address) else {
                state.unavailable = "host-unavailable";
                return;
            };
            state.unavailable = "";
            state.offer = Some(Offer {
                executable,
                address,
            });
            if !state.prefer_rustdesk {
                state.select(true);
            }
        }
    }

    pub(crate) fn poll(&self) -> bool {
        let Ok(mut state) = STATE.lock() else {
            return false;
        };
        if state.round != Some(self.0) {
            return false;
        }
        if state.stream.as_mut().is_some_and(Stream::ended) {
            state.failed = !state.stream.as_ref().is_some_and(Stream::ready);
            state.stop_stream();
        }
        state.stream.as_ref().is_some_and(Stream::ready)
    }
}

impl Drop for Round {
    fn drop(&mut self) {
        if let Ok(mut state) = STATE.lock() {
            if state.round == Some(self.0) {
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

pub(crate) fn suppress_rustdesk_input(msg: &Message) -> bool {
    use crate::common::input::{MOUSE_TYPE_MASK, MOUSE_TYPE_UP};
    // Keep forwarding releases for keys and buttons held during the switch.
    match msg.union.as_ref() {
        Some(message::Union::KeyEvent(event)) => {
            event.down
                || event.press
                || matches!(
                    event.union.as_ref(),
                    Some(key_event::Union::Seq(_) | key_event::Union::Unicode(_))
                )
        }
        Some(message::Union::MouseEvent(event)) => event.mask & MOUSE_TYPE_MASK != MOUSE_TYPE_UP,
        Some(message::Union::PointerDeviceEvent(_)) => true,
        _ => false,
    }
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
    fn gamestream_address_supports_default_port_and_ipv6() {
        assert_eq!(
            parse_address("192.168.1.10"),
            "192.168.1.10:47989".parse().ok()
        );
        assert_eq!(
            parse_address("[fd00::18]:48000"),
            "[fd00::18]:48000".parse().ok()
        );
        for invalid in ["-help", "0.0.0.0", "224.0.0.1", "192.168.1.10:0"] {
            assert!(parse_address(invalid).is_none());
        }
    }

    #[test]
    fn moonlight_waits_for_render_and_detects_termination() {
        let event = AtomicU8::new(WAITING);
        assert!(!record_event(
            "00:00:01 - SDL Info (0): Video stream is 1920x1080x60",
            &event
        ));
        assert_eq!(event.load(Ordering::Acquire), WAITING);
        assert!(!record_event("MEETDESK_MOONLIGHT_READY", &event));
        assert_eq!(event.load(Ordering::Acquire), STREAMING);
        assert!(record_event("MEETDESK_MOONLIGHT_ENDED", &event));
        assert_eq!(event.load(Ordering::Acquire), ENDED);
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
                started: Instant::now(),
                event: event.clone(),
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
