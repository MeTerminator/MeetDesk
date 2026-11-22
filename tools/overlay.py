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
write("src/meetdesk_moonlight.rs", (root / "native/moonlight.rs").read_text(encoding="utf-8"))
write("src/meetdesk_moonlight_relay.rs", (root / "native/moonlight_relay.rs").read_text(encoding="utf-8"))
write("src/meetdesk_streaming_paths.rs", '#![allow(dead_code)]\n' + (root / "src/streaming_paths.rs").read_text(encoding="utf-8"))
write("src/meetdesk_protocol.rs", '#![allow(dead_code)]\n' + (root / "src/protocol.rs").read_text(encoding="utf-8"))
(source / "src/bin").mkdir(exist_ok=True)
write("src/bin/meetdesk-native.rs", "fn main() -> hbb_common::ResultType<()> { librustdesk::meetdesk_session::run() }\n")
replace("src/lib.rs", "mod kcp_stream;\n", "mod kcp_stream;\nmod meetdesk_moonlight;\nmod meetdesk_moonlight_relay;\nmod meetdesk_streaming_paths;\nmod meetdesk_protocol;\n#[doc(hidden)]\npub mod meetdesk_session;\n")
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
    "  WindowsSessions windows_sessions = 13;\n  string meetdesk_moonlight_address = 50001;\n  bool meetdesk_moonlight_relay = 50002;",
)
replace(
    message_proto,
    "    DisplayScale change_display_scale = 40;",
    "    DisplayScale change_display_scale = 40;\n    bool meetdesk_moonlight_active = 50001;\n    bytes meetdesk_moonlight_relay = 50002;",
)
replace(
    connection,
    "    meetdesk_grant: Option<crate::meetdesk_protocol::Grant>,",
    "    meetdesk_grant: Option<crate::meetdesk_protocol::Grant>,\n    meetdesk_moonlight_active: bool,\n    meetdesk_moonlight_address: Option<std::net::SocketAddr>,",
)
replace(
    connection,
    "            meetdesk_grant: None,",
    "            meetdesk_grant: None,\n            meetdesk_moonlight_active: false,\n            meetdesk_moonlight_address: None,",
)
replace(
    connection,
    '        #[cfg(not(target_os = "android"))]\n        {\n            pi.hostname',
    '''        if self.is_remote() && self.stream.is_secured() {
            if let Some(grant) = self.meetdesk_grant.as_ref() {
                if let Some(address) =
                    crate::meetdesk_moonlight::host_address(grant.mode, self.stream.local_addr()).await
                {
                    pi.meetdesk_moonlight_address = address.to_string();
                    pi.meetdesk_moonlight_relay = true;
                    self.meetdesk_moonlight_address = Some(address);
                }
            }
        }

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
    "                    if latency > 1000 {",
    '''                    if conn.meetdesk_moonlight_active
                        && matches!(&msg.union, Some(message::Union::AudioFrame(_)))
                    {
                        continue;
                    }
                    if latency > 1000 {''',
)
replace(
    connection,
    "        // After handling CloseReason messages, proceed to process other message types",
    '''        if let Some(message::Union::Misc(misc)) = msg.union.as_ref() {
            if let Some(misc::Union::MeetdeskMoonlightActive(active)) = misc.union.as_ref() {
                if self.authorized && self.meetdesk_moonlight_address.is_some() {
                    let resumed = self.meetdesk_moonlight_active && !*active;
                    self.meetdesk_moonlight_active = *active;
                    if resumed {
                        self.refresh_video_display(None);
                    }
                }
                return true;
            }
        }
        // After handling CloseReason messages, proceed to process other message types''',
)
replace(
    connection,
    "        let (tx_input, _rx_input) = std_mpsc::channel();",
    '''        let (moonlight_tx, mut moonlight_rx) = mpsc::channel::<Message>(128);
        let mut moonlight_relay: Option<crate::meetdesk_moonlight_relay::Relay> = None;
        let (tx_input, _rx_input) = std_mpsc::channel();''',
)
replace(
    connection,
    "                                    if !conn.on_message(msg_in).await {",
    '''                                    if let Some(payload) = crate::meetdesk_moonlight_relay::payload(&msg_in) {
                                        if conn.authorized && conn.meetdesk_grant.as_ref()
                                            .is_some_and(|grant| crate::meetdesk_session::grant_live(&grant.id))
                                        {
                                            if let Some(address) = conn.meetdesk_moonlight_address {
                                                if moonlight_relay.is_none() {
                                                    moonlight_relay = crate::meetdesk_moonlight_relay::Relay::host(
                                                        address, moonlight_tx.clone(),
                                                    ).await.ok();
                                                }
                                                if let Some(relay) = &moonlight_relay {
                                                    relay.receive(payload);
                                                }
                                            }
                                        }
                                        continue;
                                    }
                                    if !conn.on_message(msg_in).await {''',
)
replace(
    connection,
    "                Some((instant, value)) = rx_video.recv() => {",
    '''                Some(msg) = moonlight_rx.recv(), if moonlight_relay.is_some() => {
                    if let Err(err) = conn.stream.send(&msg).await {
                        conn.on_close(&err.to_string(), false).await;
                        break;
                    }
                },
                Some((instant, value)) = rx_video.recv() => {''',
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
                    let relayed = !direct || (stream_type.starts_with("WebRTC")
                        && peer.webrtc_relayed().await != Some(false));
                    crate::meetdesk_moonlight::Round::begin(round, relayed)
                } else {
                    None
                };
                let (moonlight_tx, mut moonlight_rx) = mpsc::channel::<Message>(128);
                let mut moonlight_active = false;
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
    "                                if !self.handle_msg_from_ui(d, &mut peer).await {",
    '''                                if moonlight_active && matches!(
                                    &d, Data::Message(msg) if crate::meetdesk_moonlight::suppress_rustdesk_input(msg)
                                ) {
                                    continue;
                                }
                                if !self.handle_msg_from_ui(d, &mut peer).await {''',
)
replace(
    io_loop,
    "                        _ = status_timer.tick() => {",
    '''                        Some(msg) = moonlight_rx.recv(), if kernel_round.is_some() => {
                            if peer.send(&msg).await.is_err() {
                                break;
                            }
                        }
                        _ = kernel_timer.tick(), if kernel_round.is_some() || moonlight_active => {
                            let active = kernel_round.as_ref().is_some_and(|round| round.poll());
                            if active != moonlight_active {
                                moonlight_active = active;
                                let mut misc = Misc::new();
                                misc.set_meetdesk_moonlight_active(active);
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
            match msg_in.union {''',
)
replace(
    io_loop,
    "                        self.handler.handle_peer_info(pi);",
    '''                        if !self.is_connected {
                            if let Some(round) = kernel_round.as_mut() {
                                round.negotiate(
                                    &pi.meetdesk_moonlight_address,
                                    pi.meetdesk_moonlight_relay,
                                    moonlight_tx.clone(),
                                ).await;
                            }
                        }
                        self.handler.handle_peer_info(pi);''',
)

remote_ui = "src/ui/remote.rs"
replace(
    remote_ui,
    "        fn get_image_quality();",
    "        fn get_image_quality();\n        fn meetdesk_kernel_status();\n        fn meetdesk_moonlight_stats();\n        fn meetdesk_select_moonlight(bool);",
)
replace(
    remote_ui,
    "    fn get_audio_volume(&self) -> i32 {",
    '''    fn meetdesk_kernel_status(&self) -> String {
        crate::meetdesk_moonlight::status().into()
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
            : kernel_status == "host-unavailable" ? "被控端未提供 Sunshine 地址，请检查内置 Sunshine 是否在运行"
            : kernel_status == "failed" ? "Moonlight 连接失败，已回退至 RustDesk。请检查配对和被控端防火墙"
            : kernel_status == "relay-unavailable" ? "被控端暂不支持 Moonlight 中继"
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
                        {using_moonlight ? <div .control-heading>已在 Moonlight 窗口显示桌面</div> : ""}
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
