// RustDesk owns the connection. The Qt child exchanges JSON commands and receives
// length-prefixed events or packed BGRA frames over anonymous pipes.
use std::{
    collections::HashSet,
    io::{self, BufRead, BufReader, BufWriter, Write},
    path::PathBuf,
    process::{Command, Stdio},
    sync::{
        atomic::{AtomicI32, Ordering},
        mpsc, Arc, Mutex, OnceLock,
    },
    time::{Duration, Instant},
};

use base::{fs, message_proto::*};
use hbb_common::base64::{engine::general_purpose::STANDARD, Engine};
use hbb_common::{
    anyhow::{bail, Context},
    rendezvous_proto::ConnType,
    ResultType,
};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::{
    client::{FileManager, QualityStatus},
    meetdesk_moonlight as moonlight,
    meetdesk_protocol::Mode,
    ui_session_interface::{InvokeUiSession, Session},
};

const EXTRA_DISPLAY: u8 = 1;
const SUPER_SCREEN: u8 = 2;
const VIRTUAL_ONLY: u8 = 8;
use crate::meetdesk_session::DISPLAY_PENDING;
use crate::meetdesk_protocol::PowerOperation;

// Each viewer is a separate process. A power viewer never creates a Qt child.
static POWER: OnceLock<PowerOperation> = OnceLock::new();
static POWER_SENT: OnceLock<bool> = OnceLock::new();

pub(crate) fn run_power(target: String, relay: bool, operation: PowerOperation) -> ResultType<()> {
    POWER.set(operation).map_err(|_| hbb_common::anyhow::anyhow!("duplicate power request"))?;
    let session = Session::<QtUi>::default();
    session.lc.write().unwrap().initialize(
        target, ConnType::DEFAULT_CONN, None, relay, None, None, None, "",
    );
    session.reconnect(false);
    let worker = session.thread.lock().unwrap().take().context("missing power worker")?;
    worker.join().map_err(|_| hbb_common::anyhow::anyhow!("power worker stopped"))?;
    if POWER_SENT.get() != Some(&true) {
        bail!("power request not sent");
    }
    Ok(())
}

pub(crate) fn power_request() -> Option<PowerOperation> {
    POWER.get().copied()
}

pub(crate) fn power_sent(sent: bool) {
    let _ = POWER_SENT.set(sent);
}

const MAX_PACKET: usize = 128 * 1024 * 1024;
static VIDEO: OnceLock<Output> = OnceLock::new();

struct Frame {
    width: u32,
    height: u32,
    pixels: Vec<u8>,
}

enum Packet {
    Event(Vec<u8>),
    Portal(bool),
    Frame,
}

impl Frame {
    // Both decoders deliver packed BGRA. Ignore alpha and a few levels of
    // quantization noise. A dark corner or a letterbox alone is not blank.
    fn blank(&self) -> bool {
        let dark = |p: &[u8]| p[0] <= 4 && p[1] <= 4 && p[2] <= 4;
        self.pixels.chunks_exact(4).step_by(509).all(dark)
            && self.pixels.chunks_exact(4).all(dark)
    }
}

#[derive(Default)]
struct FrameQueue {
    pending: Option<Frame>,
    spare: Vec<u8>,
}

#[derive(Clone)]
struct Output {
    sender: mpsc::Sender<Packet>,
    frame: Arc<Mutex<FrameQueue>>,
}

impl Output {
    fn event(&self, event: Value) {
        if let Ok(encoded) = serde_json::to_vec(&event) {
            if encoded.len() < MAX_PACKET {
                let _ = self.sender.send(Packet::Event(encoded));
            }
        }
    }
}

pub(crate) fn activate(app: Option<&str>) {
    VIDEO.wait().event(json!({"event":"activate", "app":app}));
}

pub(crate) fn grant_event(event: &str) {
    VIDEO.wait().event(json!({"event":event}));
}

pub(crate) fn start_menu_reply(reply: &str) {
    if let Some(output) = VIDEO.get() {
        let result = serde_json::from_str::<Value>(reply).unwrap_or(Value::Null);
        output.event(json!({"event":"startMenu", "result":result}));
    }
}

pub(crate) fn present_frame(width: usize, height: usize, pixels: &mut Vec<u8>) -> bool {
    let Some(output) = VIDEO.get() else {
        return false;
    };
    let Some(length) = width
        .checked_mul(height)
        .and_then(|area| area.checked_mul(4))
    else {
        return false;
    };
    if width == 0 || height == 0 || length != pixels.len() || length >= MAX_PACKET - 9 {
        return false;
    }
    let Ok(mut latest) = output.frame.lock() else {
        return false;
    };
    let previous = latest.pending.replace(Frame {
        width: width as u32,
        height: height as u32,
        pixels: std::mem::take(pixels),
    });
    let queued = previous.is_some();
    *pixels = previous
        .map(|frame| frame.pixels)
        .unwrap_or_else(|| std::mem::take(&mut latest.spare));
    queued || output.sender.send(Packet::Frame).is_ok()
}

fn write_packets(
    stream: impl Write,
    receiver: mpsc::Receiver<Packet>,
    latest: Arc<Mutex<FrameQueue>>,
) -> io::Result<()> {
    let mut stream = BufWriter::new(stream);
    let mut portal = false;
    let mut last_blank = false;
    let mut held: Option<(Instant, Frame)> = None;
    loop {
        // During KWin scale changes the new surface can be cleared for a
        // compositor tick. Coalesce that frame with its replacement, without
        // blocking input, events, or either decoder. Never extend the deadline.
        let packet = if let Some((deadline, _)) = &held {
            let wait = deadline.saturating_duration_since(Instant::now());
            if wait.is_zero() {
                None
            } else {
                match receiver.recv_timeout(wait) {
                    Ok(packet) => Some(packet),
                    Err(mpsc::RecvTimeoutError::Timeout) => None,
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }
        } else {
            let Ok(packet) = receiver.recv() else { break };
            Some(packet)
        };
        let frame = match packet {
            Some(Packet::Portal(enabled)) => {
                portal = enabled;
                if !enabled {
                    held = None;
                    last_blank = false;
                }
                continue;
            }
            Some(Packet::Event(bytes)) => {
                stream.write_all(&((bytes.len() + 1) as u32).to_le_bytes())?;
                stream.write_all(&[b'J'])?;
                stream.write_all(&bytes)?;
                stream.flush()?;
                continue;
            }
            Some(Packet::Frame) => {
                let Some(frame) = latest
                    .lock()
                    .ok()
                    .and_then(|mut queue| queue.pending.take())
                else {
                    continue;
                };
                if portal && frame.blank() {
                    if !last_blank {
                        // Software AV1 may take several refresh intervals to
                        // deliver the next image even on a local connection.
                        held.get_or_insert_with(|| (Instant::now() + Duration::from_millis(150), frame));
                        continue;
                    }
                } else {
                    held = None;
                    last_blank = false;
                }
                frame
            }
            None => {
                let Some((_, frame)) = held.take() else { continue };
                last_blank = true;
                frame
            }
        };
        stream.write_all(&((frame.pixels.len() + 9) as u32).to_le_bytes())?;
        stream.write_all(&[b'V'])?;
        stream.write_all(&frame.width.to_le_bytes())?;
        stream.write_all(&frame.height.to_le_bytes())?;
        stream.write_all(&frame.pixels)?;
        if let Ok(mut queue) = latest.lock() {
            queue.spare = frame.pixels;
        }
        stream.flush()?;
    }
    Ok(())
}

#[derive(Clone, Default)]
struct QtUi {
    selected: Arc<AtomicI32>,
    output: Option<Output>,
    deletion_listings: Arc<Mutex<HashSet<i32>>>,
}

impl QtUi {
    fn event(&self, event: Value) {
        if let Some(output) = &self.output {
            output.event(event);
        }
    }

    fn folder(&self, path: String, entries: &[FileEntry], remote: bool) {
        let entries: Vec<_> = entries.iter().map(|entry| json!({
            "name": entry.name, "size": entry.size, "modified": entry.modified_time,
            "directory": matches!(entry.entry_type.enum_value(), Ok(FileType::Dir | FileType::DirLink | FileType::DirDrive)),
            "icon": entry.meetdesk_icon,
            "drive": entry.entry_type.enum_value() == Ok(FileType::DirDrive),
        })).collect();
        self.event(json!({"event":"folder", "remote":remote, "path":path, "entries":entries}));
    }

    fn resolutions(&self, resolutions: &[Resolution]) {
        let items: Vec<_> = resolutions
            .iter()
            .map(|size| json!({"width": size.width, "height": size.height}))
            .collect();
        self.event(json!({"event":"resolutions", "items":items}));
    }

    fn displays(&self, displays: &[DisplayInfo]) {
        if let Some(output) = &self.output {
            let portal = !displays.is_empty() && displays.iter().all(|d| d.name.starts_with("portal-"));
            let _ = output.sender.send(Packet::Portal(portal));
        }
        let displays: Vec<_> = displays.iter().map(|display| json!({
            "rate":display.meetdesk_refresh_rate, "fpsLimit":display.meetdesk_physical_fps_limit, "device":display.name, "name": if display.friendly_name.is_empty() { &display.name } else { &display.friendly_name },
            "x":display.x, "y":display.y, "width":display.width, "height":display.height,
            "scale":display.scale,
            "dpiScale":display.dpi_scale,
        })).collect();
        self.event(json!({"event":"displays", "items":displays}));
    }
}

impl InvokeUiSession for QtUi {
    fn set_cursor_data(&self, cd: CursorData) {
        let mut png = Vec::new();
        if repng::encode(&mut png, cd.width as u32, cd.height as u32, &cd.colors).is_ok() {
            self.event(
                json!({"event":"cursor", "id":cd.id.to_string(), "x":cd.hotx, "y":cd.hoty,
                "png": STANDARD.encode(&png)}),
            );
        }
    }
    fn set_cursor_id(&self, id: String) {
        self.event(json!({"event":"cursorId", "id":id}));
    }
    fn set_cursor_position(&self, _cp: CursorPosition) {}
    fn set_display(&self, x: i32, y: i32, w: i32, h: i32, cursor_embedded: bool, scale: f64) {
        self.event(json!({"event":"geometry", "x":x, "y":y, "width":w, "height":h, "scale":scale, "embedded":cursor_embedded}));
    }
    fn switch_display(&self, display: &SwitchDisplay) {
        self.set_current_display(display.display);
        self.resolutions(&display.resolutions.resolutions);
    }
    fn set_peer_info(&self, peer: &PeerInfo) {
        self.set_current_display(peer.current_display);
        self.displays(&peer.displays);
        self.resolutions(&peer.resolutions.resolutions);
        self.set_platform_additions(&peer.platform_additions);
        self.event(json!({"event":"peer", "startMenu":peer.meetdesk_start_menu_supported, "hostname":peer.hostname, "platform":peer.platform, "sas":peer.sas_enabled, "version":peer.version}));
    }
    fn set_displays(&self, displays: &Vec<DisplayInfo>) {
        self.displays(displays);
    }
    fn set_platform_additions(&self, data: &str) {
        let object = serde_json::from_str::<Value>(data).unwrap_or_default();
        if let Some(supported) = object["meetdesk_native_displays"].as_bool() {
            crate::meetdesk_session::DISPLAY_HANDOFF.store(object["meetdesk_display_handoff"] == true, Ordering::Release);
            let exclusive = object["meetdesk_super_active"] == true
                && (object["meetdesk_privacy_curtain"] == true || object["meetdesk_virtual_only"] != true);
            let extended = object["meetdesk_extra_active"] == true;
            let virtual_only = object["meetdesk_virtual_only_active"] == true;
            if exclusive || extended || virtual_only {
                crate::meetdesk_session::DISPLAY_LEASES.fetch_or(
                    u8::from(exclusive) * SUPER_SCREEN | u8::from(extended) * EXTRA_DISPLAY | u8::from(virtual_only) * VIRTUAL_ONLY, Ordering::AcqRel);
            }
            self.event(json!({"event":"nativeDisplays", "supported":supported, "curtain":object["meetdesk_privacy_curtain"], "exclusive":exclusive, "virtualOnlySupported":object["meetdesk_virtual_only"], "virtualOnly":virtual_only, "extended":extended, "owned":object["meetdesk_owned_displays"], "muted":object["meetdesk_host_mute"]}));
        }
        let additions = &object["rustdesk_virtual_displays"];
        let next_virtual = if object["idd_impl"] == "rustdesk_idd" {
            (1..=64).find(|index| {
                !additions
                    .as_array()
                    .is_some_and(|items| items.iter().any(|item| item.as_i64() == Some(*index)))
            })
        } else {
            Some(0)
        };
        let next_virtual =
            next_virtual.filter(|_| object["meetdesk_virtual_display"].as_bool() != Some(false));
        self.event(json!({"event":"virtualDisplay", "index":next_virtual}));
        let locations = object["meetdesk_file_locations"]
            .as_str()
            .and_then(crate::meetdesk_file_locations::sanitize_remote)
            .and_then(|encoded| serde_json::from_str::<Value>(&encoded).ok());
        if let Some(locations) = locations {
            self.event(json!({"event":"locations", "remote":true, "items":locations}));
        }
    }
    fn on_connected(&self, _conn_type: ConnType) {}
    fn update_privacy_mode(&self) {}
    fn set_permission(&self, name: &str, value: bool) {
        self.event(json!({"event":"permission", "name":name, "enabled":value}));
    }
    fn close_success(&self) {
        self.event(json!({"event":"closed"}));
    }
    fn update_quality_status(&self, qs: QualityStatus) {
        let (hdr, true_color, hardware_decode, hardware_encode) = match moonlight::video_mode() {
            Some((hdr, true_color, decode, encode)) => (hdr, Some(true_color), decode, encode),
            None => (
                false,
                qs.chroma.as_deref().and_then(|chroma| match chroma {
                    "4:4:4" => Some(true),
                    "4:2:0" => Some(false),
                    _ => None,
                }),
                None,
                None,
            ),
        };
        let fps = usize::try_from(self.selected.load(Ordering::Relaxed))
            .ok()
            .and_then(|display| qs.fps.get(&display));
        self.event(json!({"event":"quality", "fps":fps, "speed":qs.speed,
            "delay":qs.delay, "bitrate":qs.target_bitrate, "codec":qs.codec_format.map(|v| v.to_string()),
            "kernel":moonlight::status(), "stream":moonlight::detailed_stats(), "hdr":hdr, "trueColor":true_color, "hardwareDecode":hardware_decode, "hardwareEncode":hardware_encode}));
    }
    fn set_connection_type(&self, secured: bool, direct: bool, stream_type: &str) {
        crate::meetdesk_session::DISPLAY_LEASES.store(0, Ordering::Release);
        crate::meetdesk_session::DISPLAY_HANDOFF.store(false, Ordering::Release);
        self.event(json!({"event":"connection", "secured":secured, "direct":direct, "transport":stream_type}));
    }
    fn set_fingerprint(&self, fingerprint: String) {
        self.event(json!({"event":"fingerprint", "text":fingerprint}));
    }
    fn job_error(&self, id: i32, err: String, _file_num: i32) {
        if id == 0 {
            self.event(json!({"event":"fileError", "remote":true, "text":err}));
            return;
        }
        self.deletion_listings.lock().unwrap().remove(&id);
        self.event(json!({"event":"job", "id":id, "state":"error", "text":err}));
    }
    fn job_done(&self, id: i32, file_num: i32) {
        self.event(json!({"event":"job", "id":id, "file":file_num, "state":"done"}));
    }
    fn clear_all_jobs(&self) {}
    fn new_message(&self, msg: String) {
        self.event(json!({"event":"chat", "text":msg}));
    }
    fn update_transfer_list(&self) {}
    fn load_last_job(&self, id: i32, job_json: &str, _auto_start: bool) {
        if let Ok(job) = serde_json::from_str::<Value>(job_json) {
            self.event(json!({"event":"restoreJob", "id":id, "job":job}));
        }
    }
    fn update_folder_files(
        &self,
        id: i32,
        entries: &Vec<FileEntry>,
        path: String,
        is_local: bool,
        only_count: bool,
    ) {
        if id <= 0 && !only_count {
            self.folder(path, entries, !is_local);
        } else if id > 0 {
            if self.deletion_listings.lock().unwrap().remove(&id) {
                self.event(
                    json!({"event":"deleteListing", "id":id, "files":entries.len(),
                    "first":entries.first().map(|entry| &entry.name)}),
                );
                return;
            }
            let size = entries
                .iter()
                .fold(0_u64, |size, entry| size.saturating_add(entry.size));
            self.event(json!({"event":"jobSize", "id":id, "size":size, "files":entries.len()}));
        }
    }
    fn confirm_delete_files(&self, id: i32, file_num: i32, name: String) {
        self.event(json!({"event":"confirmDelete", "id":id, "file":file_num, "name":name}));
    }
    fn override_file_confirm(
        &self,
        id: i32,
        file_num: i32,
        to: String,
        is_upload: bool,
        is_identical: bool,
    ) {
        self.event(
            json!({"event":"overwrite", "id":id, "file":file_num, "path":to,
            "upload":is_upload, "identical":is_identical}),
        );
    }
    fn update_block_input_state(&self, on: bool) {
        self.event(json!({"event":"blocked", "enabled":on}));
    }
    fn job_progress(&self, id: i32, file_num: i32, speed: f64, bytes: f64) {
        self.event(
            json!({"event":"job", "id":id, "state":"running", "file":file_num, "speed":speed, "bytes":bytes}),
        );
    }
    fn adapt_size(&self) {}
    fn on_rgba(&self, display: usize, image: &mut scrap::ImageRgb) {
        let active = self.selected.load(Ordering::Acquire);
        if (active < 0 || active as usize == display) && !moonlight::presenting_video() {
            present_frame(image.w, image.h, &mut image.raw);
        }
    }
    fn msgbox(&self, kind: &str, title: &str, text: &str, _link: &str, retry: bool) {
        let leases = &crate::meetdesk_session::DISPLAY_LEASES;
        match kind {
            "meetdesk-super-on" | "meetdesk-display-updated" => {
                let bit = if kind == "meetdesk-super-on" {
                    SUPER_SCREEN
                } else {
                    EXTRA_DISPLAY
                };
                leases.fetch_or(bit, Ordering::AcqRel);
                leases.fetch_and(!DISPLAY_PENDING, Ordering::Release);
            }
            "meetdesk-virtual-only-on" => {
                leases.fetch_or(VIRTUAL_ONLY, Ordering::AcqRel);
                leases.fetch_and(!DISPLAY_PENDING, Ordering::Release);
            }
            "meetdesk-virtual-only-off" => {
                leases.fetch_and(!(VIRTUAL_ONLY | DISPLAY_PENDING), Ordering::Release);
            }
            "meetdesk-super-off" => {
                leases.fetch_and(!(SUPER_SCREEN | DISPLAY_PENDING), Ordering::Release);
            }
            "meetdesk-displays-removed" => {
                leases.fetch_and(!(EXTRA_DISPLAY | DISPLAY_PENDING), Ordering::Release);
            }
            "meetdesk-virtual-display-error" => {
                leases.fetch_and(!DISPLAY_PENDING, Ordering::Release);
            }
            _ => {}
        }
        if kind.starts_with("meetdesk-") {
            if let Ok(Value::Object(owned)) = serde_json::from_str(title) {
                self.event(json!({"event":"ownedDisplays", "owned":owned}));
            }
        }
        self.event(
            json!({"event":"message", "kind":kind, "title":title, "text":text, "retry":retry}),
        );
    }
    fn cancel_msgbox(&self, _tag: &str) {}
    fn switch_back(&self, _id: &str) {}
    fn portable_service_running(&self, _running: bool) {}
    fn on_voice_call_started(&self) {
        self.event(json!({"event":"voice", "active":true}));
    }
    fn on_voice_call_closed(&self, _reason: &str) {
        self.event(json!({"event":"voice", "active":false}));
    }
    fn on_voice_call_waiting(&self) {
        self.event(json!({"event":"voice", "active":true}));
    }
    fn on_voice_call_incoming(&self) {}
    fn get_rgba(&self, _display: usize) -> *const u8 {
        std::ptr::null()
    }
    fn next_rgba(&self, _display: usize) {}
    fn set_multiple_windows_session(&self, sessions: Vec<WindowsSession>) {
        let items: Vec<_> = sessions
            .iter()
            .map(|session| json!({"id":session.sid.to_string(), "name":session.name}))
            .collect();
        self.event(json!({"event":"windowsSessions", "items":items}));
    }
    fn set_current_display(&self, display: i32) {
        self.selected.store(display, Ordering::Release);
        self.event(json!({"event":"display", "index":display}));
    }
    fn update_record_status(&self, _recording: bool) {}
    fn printer_request(&self, _id: i32, _path: String) {}
    fn handle_screenshot_resp(&self, _id: String, _msg: String) {}
    fn handle_terminal_response(&self, response: TerminalResponse) {
        use terminal_response::Union;
        let event = match response.union {
            Some(Union::Opened(r)) => {
                json!({"event":"terminalOpened","id":r.terminal_id,"success":r.success,"text":r.message})
            }
            Some(Union::Closed(r)) => {
                json!({"event":"terminalClosed","id":r.terminal_id,"code":r.exit_code})
            }
            Some(Union::Error(r)) => {
                json!({"event":"terminalError","id":r.terminal_id,"text":r.message})
            }
            Some(Union::Data(r)) => {
                let data = if r.compressed {
                    hbb_common::compress::decompress(&r.data)
                } else {
                    r.data.to_vec()
                };
                json!({"event":"terminalData","id":r.terminal_id,"data":STANDARD.encode(data)})
            }
            _ => return,
        };
        self.event(event);
    }
}

#[derive(Default, Deserialize)]
struct Modifiers {
    #[serde(default)]
    alt: bool,
    #[serde(default)]
    ctrl: bool,
    #[serde(default)]
    shift: bool,
    #[serde(default)]
    meta: bool,
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "camelCase")]
enum Request {
    StartMenu { app: String },
    Mouse {
        mask: i32,
        x: i32,
        y: i32,
        mods: Modifiers,
    },
    Key {
        key: String,
        down: bool,
        mods: Modifiers,
    },
    #[cfg(windows)]
    PhysicalKey { scan: u32, down: bool },
    Text {
        text: String,
    },
    Display {
        index: i32,
    },
    SoftwareDecode { enabled: bool },
    DebugPaint { tenths: u32 },
    HostMute { enabled: bool },
    VirtualDisplay {
        index: i32,
        enabled: bool,
    },
    Resolution {
        index: i32,
        width: i32,
        height: i32,
    },
    DisplayScale {
        index: i32,
        percent: i32,
    },
    Kernel {
        moonlight: bool,
    },
    Hdr {
        enabled: bool,
    },
    Color {
        #[serde(rename = "trueColor")]
        true_color: bool,
    },
    Quality {
        quality: String,
    },
    Bitrate {
        mbps: u32,
        #[serde(default)]
        kbps: Option<u32>,
        #[serde(default)]
        custom: bool,
    },
    FrameRate {
        fps: u32,
    },
    Volume {
        percent: u32,
    },
    Toggle {
        option: String,
    },
    CtrlAltDel,
    Lock,
    OpenTool {
        tool: Mode,
    },
    Voice {
        enabled: bool,
    },
    WindowsSession {
        id: String,
    },
    Retry,
    UseRelay,
    Close,
    List {
        remote: bool,
        path: String,
    },
    CreateDir {
        remote: bool,
        id: i32,
        path: String,
    },
    Delete {
        remote: bool,
        id: i32,
        path: String,
        directory: bool,
    },
    DeleteContents {
        remote: bool,
        id: i32,
        first: String,
    },
    FinishDelete {
        remote: bool,
        id: i32,
        path: String,
    },
    Transfer {
        remote: bool,
        id: i32,
        path: String,
        to: String,
    },
    Restore {
        remote: bool,
        id: i32,
        path: String,
        to: String,
        file: i32,
    },
    Resume {
        remote: bool,
        id: i32,
    },
    Cancel {
        id: i32,
    },
    Overwrite {
        id: i32,
        file: i32,
        replace: bool,
        upload: bool,
    },
    TerminalOpen {
        id: i32,
    },
    TerminalInput {
        id: i32,
        data: String,
    },
    TerminalResize {
        id: i32,
        rows: u32,
        cols: u32,
    },
    TerminalClose {
        id: i32,
    },
    AddMapping {
        #[serde(default)]
        name: String,
        local: i32,
        host: String,
        port: i32,
    },
    RemoveMapping {
        local: i32,
    },
}

pub(crate) fn mapping_listener(port: i32, listening: bool) {
    if let Some(output) = VIDEO.get() {
        output.event(json!({"event":"mappingListener", "local":port, "listening":listening}));
    }
}

fn mapping_state(session: &Session<QtUi>) {
    let mappings = session.load_config().port_forwards;
    let names: serde_json::Map<_, _> = mappings
        .iter()
        .map(|(local, _, _)| {
            (
                local.to_string(),
                json!(session.get_option(format!("meetdesk-mapping-{local}"))),
            )
        })
        .collect();
    session.event(json!({"event":"mappings", "items":mappings, "names":names}));
}

fn sync_file_clipboard(session: &Session<QtUi>) -> bool {
    let enabled = !session.get_toggle_option("disable-clipboard".into());
    if session.get_toggle_option("enable-file-copy-paste".into()) != enabled {
        session.toggle_option("enable-file-copy-paste".into());
    }
    enabled
}

fn handle(session: &Session<QtUi>, tool: Mode, command: Request) -> bool {
    match command {
        Request::SoftwareDecode { enabled } if matches!(tool, Mode::Control | Mode::View) => {
            session.set_option("meetdesk-software-decode".into(), if enabled { "Y" } else { "N" }.into());
        }
        Request::DebugPaint { tenths } if matches!(tool, Mode::Control | Mode::View) => {
            crate::meetdesk_debug::PAINT_TENTHS.store(tenths, std::sync::atomic::Ordering::Relaxed);
        }
        Request::Close => return false,
        Request::Retry if tool != Mode::Tunnel => session.reconnect(false),
        Request::UseRelay if matches!(tool, Mode::Control | Mode::View) => {
            if let Ok(mut lc) = session.lc.write() {
                lc.force_relay = true;
                lc.policy_relay = true;
            }
            session.reconnect(false);
        }
        Request::Display { index } if matches!(tool, Mode::Control | Mode::View) && index >= 0 => {
            session.switch_display(index)
        }
        Request::Resolution {
            index,
            width,
            height,
        } if tool == Mode::Control => session.change_resolution(index, width, height),
        Request::DisplayScale { index, percent }
            if tool == Mode::Control && index >= 0 && (100..=500).contains(&percent) =>
        {
            session.change_display_scale(index, percent)
        }
        Request::StartMenu { app } if tool == Mode::Control => {
            use crate::client::{Data, Interface};
            let mut misc = Misc::new();
            misc.set_meetdesk_start_menu_request(app);
            let mut message = Message::new();
            message.set_misc(misc);
            session.send(Data::Message(message));
        }
        Request::HostMute { enabled } if tool == Mode::Control => {
            use crate::client::{Data, Interface};
            let mut misc = Misc::new();
            misc.set_meetdesk_host_mute(enabled);
            let mut message = Message::new();
            message.set_misc(misc);
            session.send(Data::Message(message));
        }
        Request::VirtualDisplay { index, enabled } if tool == Mode::Control => {
            crate::meetdesk_session::DISPLAY_LEASES.fetch_or(DISPLAY_PENDING, Ordering::AcqRel);
            session.toggle_virtual_display(index, enabled)
        }
        Request::Mouse { mask, x, y, mods } if tool == Mode::Control => {
            session.send_mouse(mask, x, y, mods.alt, mods.ctrl, mods.shift, mods.meta)
        }
        Request::Key { key, down, mods } if tool == Mode::Control => session.input_key(
            &key, down, false, mods.alt, mods.ctrl, mods.shift, mods.meta,
        ),
        #[cfg(windows)]
        Request::PhysicalKey { scan, down } if tool == Mode::Control => {
            // Qt tags extended set-1 scan codes with bit 8, rdev uses the E0 prefix.
            let scan = if (0x100..0x200).contains(&scan) { 0xe000 | (scan & 0xff) } else { scan };
            let code = if hbb_common::config::LocalConfig::get_kb_layout_type() == "ISO" {
                rdev::win_scancode_to_macos_iso_code(scan)
            } else {
                rdev::win_scancode_to_macos_code(scan)
            };
            if let Some(code) = code {
                let mut key = KeyEvent::new();
                key.mode = KeyboardMode::Map.into();
                key.down = down;
                key.set_chr(code);
                session.send_key_event(&key);
            }
        }
        Request::Text { text } if tool == Mode::Control => session.input_string(&text),
        Request::CtrlAltDel if tool == Mode::Control => session.ctrl_alt_del(),
        Request::Lock if tool == Mode::Control => session.lock_screen(),
        Request::OpenTool { tool: requested }
            if tool == Mode::Control
                && matches!(requested, Mode::Files | Mode::Tunnel | Mode::Terminal) =>
        {
            if let Err(error) = crate::meetdesk_session::spawn_viewer_tool(requested) {
                session.msgbox("error", "打开工具失败", &error.to_string(), "", false);
            }
        }
        Request::Kernel { moonlight } if tool.supports_desktop_video() => moonlight::select(moonlight),
        Request::Hdr { enabled } if tool == Mode::Control => {
            session.set_option("meetdesk-hdr".into(), if enabled { "Y" } else { "" }.into());
        }
        Request::Color { true_color } if matches!(tool, Mode::Control | Mode::View) => {
            session.set_option("i444".into(), if true_color { "Y" } else { "N" }.into());
            session.update_supported_decodings();
        }
        Request::Voice { enabled } if tool == Mode::Control => {
            if enabled {
                session.request_voice_call();
            } else {
                session.close_voice_call();
            }
        }
        Request::WindowsSession { id } => session.send_selected_session_id(id),
        Request::Quality { quality } if matches!(tool, Mode::Control | Mode::View) => {
            session.set_option("meetdesk-bitrate-preset".into(), "auto".into());
            session.save_image_quality(quality)
        }
        Request::Bitrate { mbps, kbps, custom } if matches!(tool, Mode::Control | Mode::View) => {
            let mbps = mbps.min(crate::meetdesk_video_profile::MAX_VIDEO_MBPS);
            let ultra_weak = !custom && kbps == Some(500);
            let fixed_kbps = if ultra_weak { 500 } else { mbps * 1000 };
            if ultra_weak {
                session.set_option("meetdesk-bitrate-preset".into(), "500kbps".into());
            } else if custom && mbps > 0 {
                session.set_option("meetdesk-bitrate-mbps".into(), mbps.to_string());
                session.set_option("meetdesk-bitrate-preset".into(), "custom".into());
            } else {
                session.set_option("meetdesk-bitrate-preset".into(), mbps.to_string());
            }
            if fixed_kbps == 0 {
                session.save_image_quality("low".into());
            } else {
                let (width, height) = session
                    .lc
                    .read()
                    .ok()
                    .and_then(|lc| {
                        let index =
                            usize::try_from(session.ui_handler.selected.load(Ordering::Relaxed))
                                .ok()?;
                        let display = lc.peer_info.as_ref()?.displays.get(index)?;
                        Some((display.width.max(1) as u32, display.height.max(1) as u32))
                    })
                    .unwrap_or((1920, 1080));
                session.save_custom_image_quality(crate::meetdesk_video_profile::VideoProfile::rustdesk_quality(
                    fixed_kbps, width, height,
                ));
            }
        }
        Request::FrameRate { fps } if matches!(tool, Mode::Control | Mode::View) => {
            if fps == 0 {
                use crate::client::{Data, Interface};
                session.set_option("custom-fps".into(), "host".into());
                let mut lc = session.lc.write().unwrap();
                let rate = crate::meetdesk_video_profile::VideoProfile::for_peer(&lc).fps;
                let msg = lc.set_custom_fps(rate as i32, false);
                drop(lc);
                session.send(Data::Message(msg));
            } else {
                session.set_custom_fps(fps.clamp(5, crate::meetdesk_video_profile::MAX_VIDEO_FPS) as i32);
            }
        }
        Request::Toggle { option }
            if tool == Mode::Control
                && matches!(
                    option.as_str(),
                    "lock-after-session-end" | "disable-audio" | "disable-clipboard" | "block-input" | "unblock-input" | "show-remote-cursor"
                ) =>
        {
            let is_clipboard = option == "disable-clipboard";
            session.toggle_option(option);
            if is_clipboard {
                session.event(json!({"event":"clipboard", "enabled":sync_file_clipboard(session)}));
            }
        }
        Request::Toggle { option } if tool == Mode::View && option == "disable-audio" => {
            session.toggle_option(option)
        }
        Request::Volume { percent } if matches!(tool, Mode::Control | Mode::View) => {
            crate::client::set_audio_volume_percent(percent.min(100));
            session.set_option("meetdesk-audio-volume".into(), percent.min(100).to_string());
        }
        Request::List { remote: true, path } if tool == Mode::Files => {
            session.read_remote_dir(path, false)
        }
        Request::List {
            remote: false,
            path,
        } if tool == Mode::Files => match fs::read_dir(&fs::get_path(&path), false) {
            Ok(folder) => session.folder(path, &folder.entries, false),
            Err(error) => session
                .event(json!({"event":"fileError", "remote":false, "text":error.to_string()})),
        },
        Request::CreateDir { remote, id, path } if tool == Mode::Files => {
            session.create_dir(id, path, remote)
        }
        Request::Delete {
            remote,
            id,
            path,
            directory,
        } if tool == Mode::Files => {
            if directory {
                session.deletion_listings.lock().unwrap().insert(id);
                session.remove_dir_all(id, path, remote, true);
            } else {
                session.remove_file(id, path, 0, remote);
            }
        }
        Request::DeleteContents { remote, id, first } if tool == Mode::Files => {
            session.set_no_confirm(id);
            session.remove_file(id, first, 0, remote);
        }
        Request::FinishDelete { remote, id, path } if tool == Mode::Files => {
            session.remove_dir(id, path, remote);
        }
        Request::Transfer {
            remote,
            id,
            path,
            to,
        } if tool == Mode::Files => session.send_files(id, 0, path, to, 0, false, remote),
        Request::Restore {
            remote,
            id,
            path,
            to,
            file,
        } if tool == Mode::Files => session.add_job(id, 0, path, to, file, false, remote),
        Request::Resume { remote, id } if tool == Mode::Files => session.resume_job(id, remote),
        Request::Cancel { id } if tool == Mode::Files => session.cancel_job(id),
        Request::Overwrite {
            id,
            file,
            replace,
            upload,
        } if tool == Mode::Files => {
            session.set_confirm_override_file(id, file, replace, false, upload);
        }
        Request::TerminalOpen { id } if tool == Mode::Terminal => session.open_terminal(id, 28, 96),
        Request::TerminalInput { id, data } if tool == Mode::Terminal => {
            session.send_terminal_input(id, data)
        }
        Request::TerminalResize { id, rows, cols } if tool == Mode::Terminal => {
            session.resize_terminal(id, rows.clamp(1, 500), cols.clamp(1, 1000))
        }
        Request::TerminalClose { id } if tool == Mode::Terminal => session.close_terminal(id),
        Request::AddMapping {
            name,
            local,
            host,
            port,
        } if tool == Mode::Tunnel => {
            if (1..=65535).contains(&local)
                && (1..=65535).contains(&port)
                && !host.trim().is_empty()
                && !host.chars().any(char::is_control)
            {
                session.add_port_forward(local, host, port);
                session.set_option(format!("meetdesk-mapping-{local}"), name);
                mapping_state(session);
            }
        }
        Request::RemoveMapping { local } if tool == Mode::Tunnel => {
            session.remove_port_forward(local);
            session.set_option(format!("meetdesk-mapping-{local}"), String::new());
            mapping_state(session);
        }
        _ => {}
    }
    true
}

pub(crate) fn run(
    controller: String,
    target: String,
    name: String,
    tool: Mode,
    force_relay: bool,
    start_menu: Option<String>,
) -> ResultType<()> {
    let program = std::env::var_os("MEETDESK_QT_FRONTEND")
        .map(PathBuf::from)
        .unwrap_or(std::env::current_exe()?.with_file_name(if cfg!(windows) {
            "MeetDesk.exe"
        } else if cfg!(target_os = "macos") {
            "MeetDesk"
        } else {
            "meetdesk"
        }));
    let (mode, conn) = match tool {
        Mode::Control => ("control", ConnType::DEFAULT_CONN),
        Mode::View => ("view", ConnType::DEFAULT_CONN),
        Mode::Files => ("files", ConnType::FILE_TRANSFER),
        Mode::Tunnel => ("tunnel", ConnType::PORT_FORWARD),
        Mode::Terminal => ("terminal", ConnType::TERMINAL),
    };
    let mut command = Command::new(program);
    command
        .args(["--meetdesk-session", mode])
        .arg(format!("device:{name}"));
    if tool == Mode::Control {
        command.arg(format!("control-window:{controller}_{target}"));
    }
    command.env_remove("MEETDESK_START_MENU");
    if let Some(app) = start_menu {
        command.env("MEETDESK_START_MENU", app);
    }
    let mut ui = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .context("启动 MeetDesk Qt 会话窗口失败")?;
    let commands = ui.stdout.take().context("Qt command pipe")?;
    let events = ui.stdin.take().context("Qt event pipe")?;
    let (sender, receiver) = mpsc::channel();
    let output = Output {
        sender,
        frame: Default::default(),
    };
    if VIDEO.set(output.clone()).is_err() {
        bail!("duplicate Qt viewer");
    }
    let latest = output.frame.clone();
    std::thread::spawn(move || {
        let _ = write_packets(events, receiver, latest);
    });

    let mut session = Session::<QtUi>::default();
    session.ui_handler = QtUi {
        selected: Arc::new(AtomicI32::new(-1)),
        output: Some(output),
        ..Default::default()
    };
    *session.server_keyboard_enabled.write().unwrap() = tool == Mode::Control;
    *session.server_file_transfer_enabled.write().unwrap() = tool != Mode::View;
    *session.server_clipboard_enabled.write().unwrap() = tool == Mode::Control;
    session
        .lc
        .write()
        .unwrap()
        .initialize(target, conn, None, force_relay, None, None, None, "");
    if tool == Mode::Control {
        sync_file_clipboard(&session);
    }
    let saved_volume = session
        .get_option("meetdesk-audio-volume".into())
        .parse::<u32>()
        .unwrap_or(100)
        .min(100);
    crate::client::set_audio_volume_percent(saved_volume);
    let profile = crate::meetdesk_video_profile::VideoProfile::from_options(&session.get_image_quality(), |key| {
        session.get_option(key.into())
    });
    let preset = session.get_option("meetdesk-bitrate-preset".into());
    let custom_bitrate = preset == "custom" || !matches!(profile.fixed_kbps, 0 | 500 | 1000 | 8000 | 14000 | 30000);
    let saved_custom_mbps = session
        .get_option("meetdesk-bitrate-mbps".into())
        .parse::<u32>()
        .ok()
        .filter(|&mbps| mbps > 0)
        .unwrap_or(if custom_bitrate && profile.fixed_kbps > 0 {
            profile.fixed_kbps / 1000
        } else {
            20
        })
        .min(crate::meetdesk_video_profile::MAX_VIDEO_MBPS);
    session.event(
        json!({"event":"options", "volume":saved_volume, "quality":session.get_image_quality(),
        "autoLock":session.get_toggle_option("lock-after-session-end".into()), "targetKbps":profile.fixed_kbps, "targetMbps":profile.fixed_kbps / 1000, "targetFps":session.get_option("custom-fps".into()).parse::<u32>().unwrap_or(0), "version":crate::VERSION,
        "customBitrate":custom_bitrate, "customMbps":saved_custom_mbps,
        "hdrRequested":session.get_option("meetdesk-hdr".into()) == "Y",
        "softwareDecode":session.get_option("meetdesk-software-decode".into()) == "Y",
        "trueColorRequested":session.get_option("i444".into()) == "Y",
        "clipboard":!session.get_toggle_option("disable-clipboard".into()),
        "local":hbb_common::whoami::fallible::devicename().unwrap_or_else(|_| crate::hostname())}),
    );
    session.reconnect(false);
    if tool == Mode::Files {
        let handler = session.ui_handler.clone();
        std::thread::spawn(move || {
            handler.event(json!({"event":"locations", "remote":false, "items":crate::meetdesk_file_locations::list()}));
        });
        let path = fs::get_home_as_string();
        handle(
            &session,
            tool,
            Request::List {
                remote: false,
                path,
            },
        );
    }
    if tool == Mode::Tunnel {
        let grant = hbb_common::tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?
            .block_on(crate::meetdesk_session::wait_for_viewer());
        if let Err(error) = grant {
            session.msgbox("error", "连接失败", &error.to_string(), "", false);
        } else {
            for _ in 0..100 {
                if session.sender.read().unwrap().is_some() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            mapping_state(&session);
        }
    }
    for line in BufReader::new(commands).lines().map_while(Result::ok) {
        if let Ok(request) = serde_json::from_str(&line) {
            if !handle(&session, tool, request) {
                break;
            }
        }
    }
    session.close();
    if let Some(worker) = session.thread.lock().unwrap().take() {
        // The tunnel runtime sends close reasons and transfer jobs flush their state.
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !worker.is_finished() && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
    }
    moonlight::shutdown();
    let _ = ui.wait();
    Ok(())
}
