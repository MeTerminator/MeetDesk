from pathlib import Path
import sys

source = Path(sys.argv[1])
root = Path(sys.argv[2])


def write(path, contents):
    target = source / path
    if not target.exists() or target.read_text(encoding="utf-8") != contents:
        target.write_text(contents, encoding="utf-8")


def replace(path, old, new):
    contents = (source / path).read_text(encoding="utf-8")
    if new in contents:
        return
    if contents.count(old) != 1:
        raise SystemExit(f"Unexpected reference layout in {path}")
    write(path, contents.replace(old, new, 1))


if sys.argv[3] == "server":
    replace("src/main.rs", "    crate::common::check_software_update();\n", "    // MeetDesk checks for updates through its deployment.\n")
    sys.exit()

replace("Cargo.toml", 'crate-type = ["cdylib", "staticlib", "rlib"]', 'crate-type = ["rlib"]')
write("src/meetdesk_session.rs", (root / "native/session.rs").read_text(encoding="utf-8"))
replace("Cargo.toml", '[dependencies]\n', '[dependencies]\ntempfile = "=3.10.1"\n')
replace("Cargo.lock", ' "termios 0.3.3",\n "tiny-skia",', ' "tempfile",\n "termios 0.3.3",\n "tiny-skia",')
write("src/meetdesk_sunshine.rs", (root / "native/sunshine.rs").read_text(encoding="utf-8"))
write("src/meetdesk_moonlight.rs", (root / "native/moonlight.rs").read_text(encoding="utf-8"))
write("src/meetdesk_moonlight_relay.rs", (root / "native/moonlight_relay.rs").read_text(encoding="utf-8"))
write("src/meetdesk_streaming_paths.rs", '#![allow(dead_code)]\n' + (root / "src/streaming_paths.rs").read_text(encoding="utf-8"))
write("src/meetdesk_protocol.rs", '#![allow(dead_code)]\n' + (root / "src/protocol.rs").read_text(encoding="utf-8"))
(source / "src/bin").mkdir(exist_ok=True)
write("src/bin/meetdesk-native.rs", "fn main() -> hbb_common::ResultType<()> { librustdesk::meetdesk_session::run() }\n")
replace("src/lib.rs", "mod kcp_stream;\n", "mod kcp_stream;\nmod meetdesk_moonlight;\nmod meetdesk_moonlight_relay;\nmod meetdesk_sunshine;\nmod meetdesk_streaming_paths;\nmod meetdesk_protocol;\n#[doc(hidden)]\npub mod meetdesk_session;\n")
replace(
    "libs/hbb_common/src/config.rs",
    "    pub fn path<P: AsRef<Path>>(p: P) -> PathBuf {",
    """    pub fn path<P: AsRef<Path>>(p: P) -> PathBuf {
        #[cfg(windows)]
        if let Ok(root) = APP_DIR.read() {
            if !root.is_empty() {
                return PathBuf::from(root.as_str())
                    .join(APP_NAME.read().unwrap().as_str())
                    .join("config")
                    .join(p);
            }
        }""",
)
replace(
    "src/server.rs",
    '    #[cfg(target_os = "macos")]\n    {\n        use std::process::Command;',
    '    if crate::meetdesk_session::active() && !stream.is_secured() {\n'
    '        bail!("MeetDesk requires an encrypted peer connection");\n    }\n\n'
    '    #[cfg(target_os = "macos")]\n    {\n        use std::process::Command;',
)
replace(
    "src/rendezvous_mediator.rs",
    "        crate::hbbs_http::sync::start();",
    "        if !crate::meetdesk_session::active() {\n            crate::hbbs_http::sync::start();\n        }",
)
replace(
    "src/common.rs",
    '    if Config::no_register_device() {\n        return "".to_owned();\n    }',
    '    if crate::meetdesk_session::active() || Config::no_register_device() {\n        return "".to_owned();\n    }',
)
replace(
    "src/common.rs",
    "        match hbb_common::timeout(STUN_IPV6_TIMEOUT_MS, select_ok(tests)).await {",
    "        if tests.is_empty() {\n            return;\n        }\n        match hbb_common::timeout(STUN_IPV6_TIMEOUT_MS, select_ok(tests)).await {",
)
replace(
    "src/client.rs",
    "        let relay_server = check_port(relay_server, RELAY_PORT);",
    '''        let relay_server = if crate::meetdesk_session::active() && use_ws() {
            Config::get_option("relay-server")
        } else {
            check_port(relay_server, RELAY_PORT)
        };''',
)
replace(
    "libs/hbb_common/src/webrtc.rs",
    "    pub fn default_stun_servers() -> Vec<String> {",
    '''    pub fn use_configured_ice_only() {
        CONFIGURED_ICE_ONLY.store(true, Ordering::Release);
    }

    pub fn default_stun_servers() -> Vec<String> {
        if CONFIGURED_ICE_ONLY.load(Ordering::Acquire) {
            return Self::get_ice_servers()
                .into_iter()
                .flat_map(|server| server.urls)
                .filter_map(|url| url.strip_prefix("stun:").map(str::to_owned))
                .collect();
        }''',
)
replace(
    "libs/hbb_common/src/webrtc.rs",
    "static DEFAULT_ICE_SERVERS:",
    "static CONFIGURED_ICE_ONLY: AtomicBool = AtomicBool::new(false);\nstatic DEFAULT_ICE_SERVERS:",
)
replace(
    "libs/hbb_common/src/webrtc.rs",
    "        if !has_stun {",
    "        if !has_stun && !CONFIGURED_ICE_ONLY.load(Ordering::Acquire) {",
)
replace(
    "src/client.rs",
    "            Ok(x) => {\n                // Set x.2",
    """            Ok(x) => {
                if crate::meetdesk_session::active() && !x.0.0.is_secured() {
                    x.0.0.close_webrtc();
                    bail!("MeetDesk requires an encrypted peer connection");
                }
                // Set x.2""",
)
connection = "src/server/connection.rs"
replace(connection, "    disable_keyboard: bool,", "    meetdesk_grant: Option<crate::meetdesk_protocol::Grant>,\n    disable_keyboard: bool,")
replace(connection, "            disable_keyboard: false,", "            meetdesk_grant: None,\n            disable_keyboard: false,")
replace(
    connection,
    "                _ = second_timer.tick() => {",
    '''                _ = second_timer.tick() => {
                    if conn.meetdesk_grant.as_ref().is_some_and(|grant| !crate::meetdesk_session::grant_live(&grant.id)) {
                        conn.send_close_reason_no_retry("MeetDesk session authorization expired").await;
                        conn.on_close("MeetDesk session authorization expired", true).await;
                        break;
                    }''',
)
replace(
    connection,
    "        // After handling CloseReason messages, proceed to process other message types",
    '''        if crate::meetdesk_session::active() {
            if matches!(msg.union.as_ref(), Some(message::Union::SwitchSidesResponse(_))) ||
                matches!(msg.union.as_ref(), Some(message::Union::Misc(misc)) if matches!(misc.union.as_ref(), Some(misc::Union::SwitchSidesRequest(_)))) {
                return false;
            }
            if matches!(msg.union.as_ref(), Some(message::Union::Misc(misc)) if matches!(misc.union.as_ref(), Some(misc::Union::ChatMessage(_)))) {
                return true;
            }
            if !self.authorized && !Self::is_connection_housekeeping_message(&msg) {
                return false;
            }
            if self.meetdesk_grant.as_ref().is_some_and(|grant| grant.mode == crate::meetdesk_protocol::Mode::View)
                && !Self::is_connection_housekeeping_message(&msg)
                && !Self::is_render_broadcast_noop_compat_message(&msg)
                && !matches!(msg.union.as_ref(), Some(message::Union::Misc(misc)) if matches!(misc.union.as_ref(),
                    Some(misc::Union::VideoReceived(_)) | Some(misc::Union::SwitchDisplay(_)) | Some(misc::Union::CaptureDisplays(_))))
            {
                return true;
            }
        }
        // After handling CloseReason messages, proceed to process other message types''',
)
replace(
    connection,
    "            self.handle_login_request_without_validation(&lr).await;\n            if self.authorized",
    '''            self.handle_login_request_without_validation(&lr).await;
            if crate::meetdesk_session::active() && !self.authorized {
                use crate::meetdesk_protocol::Mode;
                let mode = match lr.union.as_ref() {
                    None => Mode::Control,
                    Some(login_request::Union::FileTransfer(_)) => Mode::Files,
                    Some(login_request::Union::PortForward(pf)) if pf.multiplex => Mode::Tunnel,
                    _ => {
                        self.send_login_error("This session type is unavailable in MeetDesk").await;
                        return false;
                    }
                };
                let mut grant = crate::meetdesk_session::authorize(&lr.my_id, mode, |secret| self.validate_password_plain(secret));
                if !lr.password.is_empty() {
                    for _ in 0..12 {
                        if grant.is_some() {
                            break;
                        }
                        tokio::time::sleep(Duration::from_millis(100)).await;
                        grant = crate::meetdesk_session::authorize(&lr.my_id, mode, |secret| self.validate_password_plain(secret));
                    }
                }
                let Some(grant) = grant else {
                    log::trace!("MeetDesk rejected a peer without a matching session grant");
                    self.send_login_error("MeetDesk account authorization is required").await;
                    return false;
                };
                if grant.mode == Mode::View {
                    self.options_in_login = self.options_in_login.take().map(|options| OptionMessage {
                        supported_decoding: options.supported_decoding,
                        image_quality: options.image_quality,
                        custom_image_quality: options.custom_image_quality,
                        custom_fps: options.custom_fps,
                        ..Default::default()
                    });
                    self.lr.os_login = Default::default();
                    self.keyboard = false;
                    self.clipboard = false;
                    self.file = false;
                    self.restart = false;
                    self.block_input = false;
                    self.privacy_mode = false;
                    self.send_permission(Permission::Keyboard, false).await;
                    self.send_permission(Permission::Clipboard, false).await;
                    self.send_permission(Permission::File, false).await;
                } else {
                    self.keyboard = true;
                    self.clipboard = true;
                    self.audio = true;
                    self.file = true;
                    self.restart = true;
                    self.recording = true;
                    self.block_input = true;
                    self.privacy_mode = true;
                }
                log::info!("MeetDesk authorized a same-account native session");
                self.meetdesk_grant = Some(grant);
            }
            if self.authorized''',
)
replace(
    connection,
    "            if (password::approve_mode() == ApproveMode::Click",
    '''            if self.meetdesk_grant.is_some() {
                self.require_2fa = None;
                if !self.send_logon_response_and_keep_alive().await {
                    return false;
                }
                self.try_start_cm(lr.my_id.clone(), lr.my_name.clone(), self.authorized);
                return true;
            }

            if (password::approve_mode() == ApproveMode::Click''',
)
replace(
    "src/ui.rs",
    "    crate::platform::delegate::make_menubar(frame.get_host(), args.is_empty(), false);",
    """    crate::platform::delegate::make_menubar(
        frame.get_host(),
        args.is_empty(),
        crate::meetdesk_session::active(),
    );""",
)
replace(
    "src/ui.rs",
    '    #[cfg(feature = "inline")]\n    {\n        let html = if page == "index.html"',
    '    if crate::meetdesk_session::active() {\n        crate::meetdesk_session::quiet_sciter_debug_output();\n    }\n'
    '    #[cfg(feature = "inline")]\n    {\n        let html = if page == "index.html"',
)
for method, mode in [("transfer_file", "Files"), ("tunnel", "Tunnel")]:
    line = f"    fn {method}(&mut self) {{"
    replace(
        "src/ui/remote.rs",
        line,
        line + f"""
        match crate::meetdesk_session::spawn_viewer_tool(crate::meetdesk_protocol::Mode::{mode}) {{
            Ok(false) => {{}}
            Ok(true) => return,
            Err(err) => {{
                log::error!("MeetDesk could not open native tool: {{err}}");
                return;
            }}
        }}""",
    )

replace(
    "src/client/io_loop.rs",
    "        if custom_fps < 5 || custom_fps > 120 {",
    """        let max_fps = if crate::meetdesk_session::active() { 144 } else { 120 };
        if custom_fps < 5 || custom_fps > max_fps {""",
)

message_proto = "libs/base/protos/message.proto"
replace(
    message_proto,
    "  WindowsSessions windows_sessions = 13;",
    "  WindowsSessions windows_sessions = 13;\n  reserved 50001, 50002, 50003;\n  bool meetdesk_embedded_stream = 50004;",
)
replace(
    message_proto,
    "message Misc {",
    """message MeetdeskStreamOffer {
  uint32 port = 1;
  string certificate = 2;
  string token = 3;
  uint32 id = 4;
}

message MeetdeskStreamRequest {
  uint32 id = 1;
  uint32 display = 2;
}

message Misc {""",
)
replace(
    message_proto,
    "    DisplayScale change_display_scale = 40;",
    "    DisplayScale change_display_scale = 40;\n    uint32 meetdesk_embedded_active = 50007;\n    bytes meetdesk_moonlight_relay = 50002;\n    MeetdeskStreamRequest meetdesk_embedded_request = 50005;\n    MeetdeskStreamOffer meetdesk_stream_offer = 50006;",
)
replace(
    connection,
    "    meetdesk_grant: Option<crate::meetdesk_protocol::Grant>,",
    "    meetdesk_grant: Option<crate::meetdesk_protocol::Grant>,\n    meetdesk_moonlight_active: bool,\n    meetdesk_stream_supported: bool,",
)
replace(
    connection,
    "            meetdesk_grant: None,",
    "            meetdesk_grant: None,\n            meetdesk_moonlight_active: false,\n            meetdesk_stream_supported: false,",
)
replace(
    connection,
    '        #[cfg(not(target_os = "android"))]\n        {\n            pi.hostname',
    '''        self.meetdesk_stream_supported = self.is_remote() && self.stream.is_secured()
            && self.meetdesk_grant.as_ref().is_some_and(|grant| {
                grant.mode == crate::meetdesk_protocol::Mode::Control
                    && crate::meetdesk_session::grant_live(&grant.id)
            })
            && crate::meetdesk_streaming_paths::sunshine().is_some();
        pi.meetdesk_embedded_stream = self.meetdesk_stream_supported;

        #[cfg(not(target_os = "android"))]
        {
            pi.hostname''',
)
replace(
    connection,
    "                    if !conn.video_ack_required {",
    "                    if !conn.video_ack_required || conn.meetdesk_moonlight_active {",
)
replace(
    connection,
    "                    if let Err(err) = conn.stream.send(&value as &Message).await {",
    '''                    if conn.meetdesk_moonlight_active {
                        continue;
                    }
                    if let Err(err) = conn.stream.send(&value as &Message).await {''',
)
replace(
    connection,
    "        let (tx_input, _rx_input) = std_mpsc::channel();",
    """        let (moonlight_tx, mut moonlight_rx) = mpsc::channel::<Message>(128);
        let mut stream_start = hbb_common::tokio::task::JoinSet::new();
        let mut stream_host: Option<crate::meetdesk_sunshine::Host> = None;
        let mut stream_request_id = 0;
        let (tx_input, _rx_input) = std_mpsc::channel();""",
)
replace(
    connection,
    "                                    if !conn.on_message(msg_in).await {",
    """                                    if let Some(message::Union::Misc(misc)) = msg_in.union.as_ref() {
                                        let stream_authorized = || conn.authorized
                                            && conn.meetdesk_stream_supported
                                            && conn.meetdesk_grant.as_ref().is_some_and(|grant| {
                                                crate::meetdesk_session::grant_live(&grant.id)
                                            });
                                        match misc.union.as_ref() {
                                            Some(misc::Union::MeetdeskEmbeddedRequest(request)) => {
                                                if request.id > stream_request_id && stream_authorized() {
                                                    stream_request_id = request.id;
                                                    stream_start.abort_all();
                                                    stream_host.take();
                                                    if conn.meetdesk_moonlight_active {
                                                        conn.meetdesk_moonlight_active = false;
                                                        conn.refresh_video_display(None);
                                                    }
                                                    let output = moonlight_tx.clone();
                                                    let display = super::display_service::get_display_info(conn.display_idx)
                                                        .filter(|display| !display.name.is_empty() && request.display as usize == conn.display_idx)
                                                        .map(|display| display.name);
                                                    let id = request.id;
                                                    stream_start.spawn(async move {
                                                        let result = match display {
                                                            Some(display) => crate::meetdesk_sunshine::Host::start(id, display, output).await,
                                                            None => Err(std::io::Error::other("selected display is unavailable")),
                                                        };
                                                        (id, result)
                                                    });
                                                }
                                                continue;
                                            }
                                            Some(misc::Union::MeetdeskMoonlightRelay(payload)) => {
                                                if let Some(host) = stream_host.as_ref().filter(|_| stream_authorized()) {
                                                    host.receive(payload.as_ref());
                                                }
                                                continue;
                                            }
                                            Some(misc::Union::MeetdeskEmbeddedActive(active)) => {
                                                if (*active == 0 || *active == stream_request_id)
                                                    && stream_host.is_some() && stream_authorized()
                                                {
                                                    let resumed = conn.meetdesk_moonlight_active && *active == 0;
                                                    conn.meetdesk_moonlight_active = *active != 0;
                                                    if resumed {
                                                        conn.refresh_video_display(None);
                                                    }
                                                }
                                                continue;
                                            }
                                            _ => {}
                                        }
                                    }
                                    if !conn.on_message(msg_in).await {""",
)
replace(
    connection,
    "                Some((instant, value)) = rx_video.recv() => {",
    """                Some(started) = stream_start.join_next(), if !stream_start.is_empty() => {
                    if !conn.meetdesk_grant.as_ref().is_some_and(|grant| crate::meetdesk_session::grant_live(&grant.id)) {
                        break;
                    }
                    let Ok((id, started)) = started else { continue };
                    if id != stream_request_id {
                        continue;
                    }
                    match started {
                        Ok(host) => stream_host = Some(host),
                        Err(error) => log::warn!("Could not start managed Sunshine: {error}"),
                    }
                    let mut misc = Misc::new();
                    let offer = stream_host.as_ref().map(|host| host.offer()).unwrap_or_else(|| MeetdeskStreamOffer {
                        id,
                        ..Default::default()
                    });
                    misc.set_meetdesk_stream_offer(offer);
                    let mut msg = Message::new();
                    msg.set_misc(misc);
                    if let Err(err) = conn.stream.send(&msg).await {
                        conn.on_close(&err.to_string(), false).await;
                        break;
                    }
                },
                Some(msg) = moonlight_rx.recv(), if stream_host.is_some() => {
                    if !conn.meetdesk_grant.as_ref().is_some_and(|grant| crate::meetdesk_session::grant_live(&grant.id)) {
                        break;
                    }
                    if let Err(err) = conn.stream.send(&msg).await {
                        conn.on_close(&err.to_string(), false).await;
                        break;
                    }
                },
                Some((instant, value)) = rx_video.recv() => {""",
)

io_loop = "src/client/io_loop.rs"
replace(
    "src/client.rs",
    '''        self.peer_relay =
            config::option2bool("force-always-relay", &self.get_option("force-always-relay"))
                || force_relay;''',
    '''        // MeetDesk receives the current relay policy at login. Older clients saved that
        // policy as a peer preference, which kept forcing relay after the server changed it.
        self.peer_relay = force_relay || (!crate::meetdesk_session::active()
            && config::option2bool("force-always-relay", &self.get_option("force-always-relay")));''',
)
replace(
    "src/client.rs",
    '''        if self.peer_relay {
            config
                .options
                .insert("force-always-relay".to_owned(), "Y".to_owned());
        }''',
    '''        if crate::meetdesk_session::active() {
            config.options.remove("force-always-relay");
        } else if self.peer_relay {
            config
                .options
                .insert("force-always-relay".to_owned(), "Y".to_owned());
        }''',
)
replace(
    io_loop,
    "                let mut peer_gone = false;",
    '''                let mut peer_gone = false;
                let mut kernel_round = if self.handler.is_default() && is_secured {
                    crate::meetdesk_moonlight::Round::begin(round)
                } else {
                    None
                };
                let (moonlight_tx, mut moonlight_rx) = mpsc::channel::<Message>(128);
                let mut moonlight_active = 0;
                let mut kernel_timer = time::interval(Duration::from_millis(200));
                kernel_timer.set_missed_tick_behavior(time::MissedTickBehavior::Skip);''',
)
replace(
    io_loop,
    "                                        if !self.handle_msg_from_peer(bytes, &mut peer).await {",
    "                                        if !self.handle_msg_from_peer(bytes, &mut peer, kernel_round.as_mut(), &moonlight_tx).await {",
)
replace(
    io_loop,
    "                        _ = status_timer.tick() => {",
    '''                        Some(msg) = moonlight_rx.recv(), if kernel_round.is_some() => {
                            if peer.send(&msg).await.is_err() {
                                break;
                            }
                        }
                        _ = kernel_timer.tick(), if kernel_round.is_some() => {
                            let active = kernel_round.as_ref().map(|round| round.poll()).unwrap_or(0);
                            if active != moonlight_active {
                                moonlight_active = active;
                                let mut misc = Misc::new();
                                misc.set_meetdesk_embedded_active(active);
                                let mut message = Message::new();
                                message.set_misc(misc);
                                if peer.send(&message).await.is_err() {
                                    break;
                                }
                            }
                        }
                        _ = status_timer.tick() => {''',
)
replace(
    io_loop,
    "                log::debug!(\"Exit io_loop of id={}\", self.handler.get_id());",
    '''                drop(kernel_round);
                log::debug!("Exit io_loop of id={}", self.handler.get_id());''',
)
replace(
    io_loop,
    "    async fn handle_msg_from_peer(&mut self, data: &[u8], peer: &mut Stream) -> bool {",
    '''    async fn handle_msg_from_peer(
        &mut self,
        data: &[u8],
        peer: &mut Stream,
        mut kernel_round: Option<&mut crate::meetdesk_moonlight::Round>,
        moonlight_tx: &crate::meetdesk_moonlight_relay::Sender,
    ) -> bool {''',
)
replace(
    io_loop,
    "        if let Ok(msg_in) = Message::parse_from_bytes(&data) {\n            match msg_in.union {",
    '''        if let Ok(msg_in) = Message::parse_from_bytes(&data) {
            if let Some(payload) = crate::meetdesk_moonlight_relay::payload(&msg_in) {
                if let Some(round) = kernel_round.as_ref() {
                    round.receive_relay(payload);
                }
                return true;
            }
            if let Some(message::Union::Misc(misc)) = msg_in.union.as_ref() {
                if let Some(misc::Union::MeetdeskStreamOffer(offer)) = misc.union.as_ref() {
                    if let Some(round) = kernel_round.as_mut() {
                        round.negotiate(offer.clone(), moonlight_tx.clone()).await;
                    }
                    return true;
                }
            }
            match msg_in.union {''',
)
replace(
    io_loop,
    "                        self.handler.handle_peer_info(pi);",
    """                        if let Some(round) = kernel_round.as_mut() {
                            if let Some(display) = pi.displays.get(pi.current_display as usize) {
                                if let Some(request) = round.request(
                                    pi.meetdesk_embedded_stream, pi.current_display, display.width, display.height,
                                ) {
                                    if peer.send(&request).await.is_err() {
                                        return false;
                                    }
                                }
                            }
                        }
                        self.handler.handle_peer_info(pi);""",
)
replace(
    io_loop,
    "                        self.handler.handle_peer_switch_display(&s);",
    """                        let request = kernel_round.as_mut().and_then(|round| {
                            round.switch_display(s.display, s.width, s.height)
                        });
                        self.handler.handle_peer_switch_display(&s);
                        if let Some(request) = request {
                            if peer.send(&request).await.is_err() {
                                return false;
                            }
                        }""",
)

remote_ui = "src/ui/remote.rs"
replace(
    remote_ui,
    "    static ref VIDEO: Arc<Mutex<Option<Video>>> = Default::default();",
    """    static ref VIDEO: Arc<Mutex<Option<(Video, Option<(i32, i32)>)>>> = Default::default();
}

static ACTIVE_DISPLAY: AtomicUsize = AtomicUsize::new(usize::MAX);

pub(crate) fn render_meetdesk_video(w: i32, h: i32, pixels: &[u8]) -> bool {
    let Ok(mut state) = VIDEO.lock() else { return false };
    let Some((video, size)) = state.as_mut() else { return false };
    if *size != Some((w, h)) {
        video.stop_streaming().ok();
        if video.start_streaming((w, h), COLOR_SPACE::Rgb32, None).is_err() {
            *size = None;
            return false;
        }
        *size = Some((w, h));
    }
    video.render_frame(pixels).is_ok()""",
)
replace(
    remote_ui,
    """        VIDEO.lock().unwrap().as_mut().map(|v| {
            v.stop_streaming().ok();
            let ok = v.start_streaming((w, h), COLOR_SPACE::Rgb32, None);
            log::info!("[video] reinitialized: {:?}", ok);
        });""",
    """        if let Some((video, size)) = VIDEO.lock().unwrap().as_mut() {
            video.stop_streaming().ok();
            *size = None;
        }""",
)
replace(
    remote_ui,
    """    fn on_rgba(&self, _display: usize, rgba: &mut scrap::ImageRgb) {
        VIDEO
            .lock()
            .unwrap()
            .as_mut()
            .map(|v| v.render_frame(&rgba.raw).ok());
    }""",
    """    fn on_rgba(&self, display: usize, rgba: &mut scrap::ImageRgb) {
        let selected = ACTIVE_DISPLAY.load(std::sync::atomic::Ordering::Acquire);
        if (selected == usize::MAX || selected == display)
            && !crate::meetdesk_moonlight::presenting_video()
        {
            render_meetdesk_video(rgba.w as i32, rgba.h as i32, &rgba.raw);
        }
    }""",
)
replace(
    remote_ui,
    "                    *VIDEO.lock().unwrap() = Some(site);",
    "                    *VIDEO.lock().unwrap() = Some((site, None));",
)
replace(
    remote_ui,
    "    fn set_peer_info(&self, pi: &PeerInfo) {",
    """    fn set_peer_info(&self, pi: &PeerInfo) {
        ACTIVE_DISPLAY.store(pi.current_display as usize, std::sync::atomic::Ordering::Release);""",
)
replace(
    remote_ui,
    "    fn switch_display(&self, display: &SwitchDisplay) {",
    """    fn switch_display(&self, display: &SwitchDisplay) {
        ACTIVE_DISPLAY.store(display.display as usize, std::sync::atomic::Ordering::Release);""",
)

replace(
    remote_ui,
    "        fn get_image_quality();",
    "        fn get_image_quality();\n        fn meetdesk_kernel_status();\n        fn meetdesk_device_name();\n        fn meetdesk_moonlight_stats();\n        fn meetdesk_select_moonlight(bool);",
)
replace(
    remote_ui,
    "    fn get_audio_volume(&self) -> i32 {",
    '''    fn meetdesk_kernel_status(&self) -> String {
        crate::meetdesk_moonlight::status().into()
    }

    fn meetdesk_device_name(&self) -> String {
        crate::meetdesk_session::viewer_target_name().into()
    }

    fn meetdesk_moonlight_stats(&self) -> String {
        crate::meetdesk_moonlight::stats()
    }

    fn meetdesk_select_moonlight(&self, selected: bool) {
        crate::meetdesk_moonlight::select(selected);
    }

    fn get_audio_volume(&self) -> i32 {''',
)

quality_menu = "src/ui/header.tis"
replace(
    quality_menu,
    "class ControlCenter: Reactor.Component {",
    '''var kernel_status = "";
self.timer(250ms, function() {
    if (control_center_open && control_section == "quality") {
        var status = handler.meetdesk_kernel_status();
        if (status != kernel_status) refreshControlCenter();
    }
    return true;
});

class ControlCenter: Reactor.Component {''',
)
replace(
    quality_menu,
    "        var custom_mbps = getCustomBitrateMbps();",
    '''        kernel_status = handler.meetdesk_kernel_status();
        var using_moonlight = kernel_status == "moonlight";
        var starting_moonlight = kernel_status == "starting";
        var can_start_moonlight = kernel_status == "available" || kernel_status == "failed";
        var moonlight_reason = kernel_status == "client-missing" ? "本机缺少内置 Moonlight 组件"
            : kernel_status == "host-unavailable" ? "被控端无法启动 MeetDesk 内置串流，当前使用 RustDesk"
            : kernel_status == "failed" ? "Moonlight 连接失败，已回退至 RustDesk"
            : kernel_status == "relay-ports-busy" ? "本机串流端口不可用，已保留 RustDesk"
            : "";
        var custom_mbps = getCustomBitrateMbps();''',
)
replace(
    quality_menu,
    "                        <div .control-heading>码率</div>",
    '''                        <div .control-heading>远控内核</div>
                        <button #kernel-rustdesk class={!using_moonlight && !starting_moonlight ? "selected" : ""}>
                            <span .menu-check>{svg_checkmark}</span>RustDesk
                        </button>
                        <button #kernel-moonlight class={using_moonlight ? "selected" : ""}
                            disabled={!can_start_moonlight}>
                            <span .menu-check>{svg_checkmark}</span>{starting_moonlight ? "Moonlight 连接中…" : "Moonlight"}
                        </button>
                        {moonlight_reason ? <div .control-heading>{moonlight_reason}</div> : ""}
                        {using_moonlight ? <div .control-heading>正在使用 Moonlight 串流</div> : ""}
                        <div .control-heading>RustDesk 码率</div>''',
)
replace(
    quality_menu,
    "    event click $(button.bitrate-preset) (_, me) {",
    '''    event click $(#kernel-rustdesk) {
        handler.meetdesk_select_moonlight(false);
        this.update();
    }

    event click $(#kernel-moonlight) {
        handler.meetdesk_select_moonlight(true);
        this.update();
    }

    event click $(button.bitrate-preset) (_, me) {''',
)
