use crate::meetdesk_moonlight_relay::VideoQueueBytes;
use std::{
    fs::{self, OpenOptions}, io::Write, path::PathBuf,
    sync::atomic::{AtomicU32, Ordering}, time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use base::message_proto::{Message, Misc};
use hbb_common::uuid::Uuid;
use serde::{Deserialize, Serialize};

pub(crate) static PAINT_TENTHS: AtomicU32 = AtomicU32::new(u32::MAX);

pub(crate) fn directory() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let beside = exe.parent()?;
    if beside.join("portable.dat").is_file() {
        return Some(beside.join("data/diagnostics"));
    }
    #[cfg(windows)]
    let base = std::env::var_os("LOCALAPPDATA").map(PathBuf::from)?;
    #[cfg(target_os = "macos")]
    let base = PathBuf::from(std::env::var_os("HOME")?).join("Library/Application Support");
    #[cfg(not(any(windows, target_os = "macos")))]
    let base = std::env::var_os("XDG_DATA_HOME").map(PathBuf::from)
        .or_else(|| Some(PathBuf::from(std::env::var_os("HOME")?).join(".local/share")))?;
    Some(base.join("MeetDesk/diagnostics"))
}

#[derive(Default, Serialize, Deserialize)]
struct Sample {
    output_fps: Option<f64>, mbps: Option<f64>, rtt_ms: Option<f64>, lost_frames_pct: Option<f64>,
    decode_ms: Option<f64>, assembly_ms: Option<f64>, host_processing_ms: Option<f64>,
    codec: Option<f64>, paint_fps: Option<f64>, yuv444: Option<bool>, hardware_decode: Option<bool>,
    hardware_encode: Option<bool>, target_fps: Option<f64>, capture_fps: Option<f64>, encode_fps: Option<f64>,
    relay_video_bytes: Option<u64>, relay_queue_drop_bytes: Option<u64>,
    relay_queue_reject_bytes: Option<u64>, relay_queue_expired_bytes: Option<u64>,
    width: Option<u32>, height: Option<u32>, requested_kbps: Option<u32>,
}

impl Sample {
    fn set_queue_bytes(&mut self, bytes: VideoQueueBytes) {
        self.relay_video_bytes = Some(bytes.received);
        self.relay_queue_drop_bytes = Some(bytes.rejected + bytes.expired);
        self.relay_queue_reject_bytes = Some(bytes.rejected);
        self.relay_queue_expired_bytes = Some(bytes.expired);
    }
}

#[derive(Serialize, Deserialize)]
struct Packet {
    session: [u8; 16], sequence: u64, enabled: bool, utc_ms: u64, sample: Option<Sample>,
}

impl Packet {
    fn message(&self) -> Option<Message> {
        let mut misc = Misc::new();
        misc.set_meetdesk_session_debug(serde_json::to_string(self).ok()?);
        let mut msg = Message::new();
        msg.set_misc(misc);
        Some(msg)
    }
    fn parse(input: &str) -> Option<Self> {
        if input.len() > 2048 { return None; }
        serde_json::from_str(input).ok()
    }
}

pub(crate) struct Endpoint {
    id: [u8; 16], sequence: u64, last: Option<Instant>, remote: bool, enabled: bool,
    acknowledged: u64, folder: Option<PathBuf>,
}

impl Default for Endpoint {
    fn default() -> Self {
        Self { id: *Uuid::new_v4().as_bytes(), sequence: 0, last: None, remote: false, enabled: false,
            acknowledged: 0, folder: directory() }
    }
}

impl Endpoint {
    fn due(&self, ms: u64) -> bool {
        self.last.is_none_or(|t| t.elapsed() >= Duration::from_millis(ms))
    }
    fn active_here(&self) -> bool {
        self.folder.as_ref().is_some_and(|p| p.join("enabled").is_file())
    }
    fn packet(&self, sample: Option<Sample>) -> Packet {
        Packet { session: self.id, sequence: self.sequence, enabled: self.enabled,
            utc_ms: SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64, sample }
    }
    fn record(&self, p: &Packet, source: &str) {
        let Some(sample) = p.sample.as_ref() else { return; };
        let Some(dir) = self.folder.as_ref() else { return; };
        let path = dir.join(format!("session-{}.jsonl", Uuid::from_bytes(self.id)));
        let result = (|| -> std::io::Result<()> {
            fs::create_dir_all(dir)?;
            if fs::metadata(&path).is_ok_and(|m| m.len() >= 8 * 1024 * 1024) {
                let previous = path.with_extension("previous.jsonl");
                if previous.exists() { fs::remove_file(&previous)?; }
                fs::rename(&path, previous)?;
            }
            let line = serde_json::json!({"source":source,"utc_ms":p.utc_ms,"sequence":p.sequence,"metrics":sample});
            writeln!(OpenOptions::new().create(true).append(true).open(path)?, "{line}")
        })();
        if let Err(e) = result { hbb_common::log::warn!("Session diagnostic write failed: {e}"); }
    }
    pub(crate) fn poll(&mut self, relay_bytes: Option<VideoQueueBytes>) -> Option<Message> {
        if !self.due(if self.enabled || self.remote { 1000 } else { 3000 }) { return None; }
        self.last = Some(Instant::now());
        self.enabled = self.active_here();
        self.sequence += 1;
        let sample = (self.enabled || self.remote).then(|| {
            let stats = crate::meetdesk_moonlight::detailed_stats();
            let mut fields = stats.split_ascii_whitespace();
            let mut next = || fields.next().and_then(|v| v.parse::<f64>().ok()).filter(|v| v.is_finite() && *v >= 0.0);
            let mode = crate::meetdesk_moonlight::video_mode();
            let paint = PAINT_TENTHS.load(Ordering::Relaxed);
            let mut sample = Sample { output_fps:next(), mbps:next(), rtt_ms:next(), lost_frames_pct:next(),
                decode_ms:next(), assembly_ms:next(), host_processing_ms:next(), codec:next(),
                yuv444:mode.map(|m| m.1), hardware_decode:mode.and_then(|m| m.2),
                hardware_encode:mode.and_then(|m| m.3), paint_fps:(paint != u32::MAX).then_some(paint as f64 / 10.0),
                ..Sample::default() };
            if let Some(bytes) = relay_bytes { sample.set_queue_bytes(bytes); }
            sample
        });
        let packet = self.packet(sample);
        self.record(&packet, "controller");
        packet.message()
    }
    pub(crate) fn respond(&mut self, input: &str, host: Option<&mut crate::meetdesk_sunshine::Host>) -> Option<Message> {
        if !self.due(500) { return None; }
        let peer = Packet::parse(input)?;
        if peer.sequence <= self.sequence || (self.sequence > 0 && self.id != peer.session) { return None; }
        self.last = Some(Instant::now());
        self.sequence = peer.sequence;
        self.id = peer.session;
        self.enabled = self.active_here();
        self.remote = peer.enabled;
        let sample = if self.enabled || self.remote {
            self.record(&peer, "controller");
            let mut sample = Sample::default();
            if let Some(host) = host {
                sample.set_queue_bytes(host.video_queue_bytes());
                if let Some([target, capture, encoded]) = host.debug_frames() {
                    sample.target_fps = Some(target);
                    sample.capture_fps = Some(capture);
                    sample.encode_fps = Some(encoded);
                }
                if let Some((width,height,kbps)) = host.debug_profile {
                    sample.width = Some(width); sample.height = Some(height); sample.requested_kbps = Some(kbps);
                }
            }
            Some(sample)
        } else { None };
        let packet = self.packet(sample);
        self.record(&packet, "host");
        packet.message()
    }
    pub(crate) fn receive(&mut self, input: &str) {
        if let Some(peer) = Packet::parse(input) {
            if peer.session == self.id && peer.sequence <= self.sequence && peer.sequence > self.acknowledged {
                self.acknowledged = peer.sequence;
                self.remote = peer.enabled;
                if self.enabled || self.remote { self.record(&peer, "host"); }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base::message_proto::{message, misc};
    use hbb_common::protobuf::Message as _;

    fn payload(msg: Message) -> String {
        let msg = Message::parse_from_bytes(&msg.write_to_bytes().unwrap()).unwrap();
        let Some(message::Union::Misc(m)) = msg.union else { panic!("missing misc"); };
        let Some(misc::Union::MeetdeskSessionDebug(s)) = m.union else { panic!("missing diagnostic"); };
        s
    }

    fn exchange(viewer: &mut Endpoint, host: &mut Endpoint) {
        viewer.last = None;
        host.last = None;
        let msg = payload(viewer.poll(Some(VideoQueueBytes { received: 8192, rejected: 96, expired: 32 })).unwrap());
        let reply = payload(host.respond(&msg, None).unwrap());
        viewer.receive(&reply);
        viewer.receive(&reply); // replay must not duplicate a sample
    }

    #[test]
    fn older_queue_totals_leave_drop_causes_unknown() {
        let sample: Sample = serde_json::from_str(
            r#"{"relay_video_bytes":8192,"relay_queue_drop_bytes":128}"#,
        ).unwrap();
        assert_eq!(sample.relay_queue_drop_bytes, Some(128));
        assert_eq!(sample.relay_queue_reject_bytes, None);
        assert_eq!(sample.relay_queue_expired_bytes, None);
    }

    #[test]
    fn either_endpoint_can_enable_and_stop_bilateral_logging() {
        for controller_starts in [true, false] {
            let viewer_dir = tempfile::tempdir().unwrap();
            let host_dir = tempfile::tempdir().unwrap();
            let mut viewer = Endpoint { folder: Some(viewer_dir.path().into()), ..Default::default() };
            let mut host = Endpoint { folder: Some(host_dir.path().into()), ..Default::default() };
            exchange(&mut viewer, &mut host);
            assert_eq!(fs::read_dir(host_dir.path()).unwrap().count(), 0);
            let flag = if controller_starts { viewer_dir.path() } else { host_dir.path() }.join("enabled");
            fs::write(&flag, "").unwrap();
            exchange(&mut viewer, &mut host);
            exchange(&mut viewer, &mut host);
            let name = format!("session-{}.jsonl", Uuid::from_bytes(viewer.id));
            let viewer_log = viewer_dir.path().join(&name);
            let host_log = host_dir.path().join(&name);
            let snapshot = fs::read_to_string(&viewer_log).unwrap();
            assert_eq!(snapshot, fs::read_to_string(&host_log).unwrap());
            assert!(snapshot.contains("\"source\":\"controller\""));
            assert!(snapshot.contains("\"source\":\"host\""));
            assert!(snapshot.contains("\"relay_video_bytes\":8192"));
            assert!(snapshot.contains("\"relay_queue_drop_bytes\":128"));
            assert!(snapshot.contains("\"relay_queue_reject_bytes\":96"));
            assert!(snapshot.contains("\"relay_queue_expired_bytes\":32"));
            fs::remove_file(flag).unwrap();
            exchange(&mut viewer, &mut host);
            let sizes = (fs::metadata(&viewer_log).unwrap().len(), fs::metadata(&host_log).unwrap().len());
            exchange(&mut viewer, &mut host);
            assert_eq!(sizes,(fs::metadata(viewer_log).unwrap().len(), fs::metadata(host_log).unwrap().len()));
        }
    }
}
