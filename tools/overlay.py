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
        raise SystemExit(f"Unexpected reference layout in {path}: {old[:120]!r}")
    write(path, contents.replace(old, new, 1))


if sys.argv[3] == "server":
    replace("src/main.rs", "    crate::common::check_software_update();\n", "    // MeetDesk checks for updates through its deployment.\n")
    sys.exit()

# Mutter maps portal keysyms to physical keys. Supply Shift for uppercase text sequences.
replace(
    "src/server/rdp_input.rs",
    """            for c in s.chars() {
                let keysym = char_to_keysym(c);""",
    """            for c in s.chars() {
                let needs_shift = c.is_ascii_uppercase()
                    && !(self.modifier_state.shift_left || self.modifier_state.shift_right);
                if needs_shift {
                    if let Err(err) = handle_key(true, Key::Shift, self.conn.clone(), &self.session) {
                        log::error!("Unable to press Shift for text input: {err}");
                        return;
                    }
                }
                let keysym = char_to_keysym(c.to_ascii_lowercase());""",
)
replace(
    "src/server/rdp_input.rs",
    """                }
            }
        }

        fn key_down(&mut self, key: Key) -> enigo::ResultType {""",
    """                }
                if needs_shift {
                    if let Err(err) = handle_key(false, Key::Shift, self.conn.clone(), &self.session) {
                        log::error!("Unable to release Shift after text input: {err}");
                        return;
                    }
                }
            }
        }

        fn key_down(&mut self, key: Key) -> enigo::ResultType {""",
)

replace("Cargo.toml", 'crate-type = ["cdylib", "staticlib", "rlib"]', 'crate-type = ["rlib"]')
write("src/meetdesk_qt_session.rs", (root / "native/qt_session.rs").read_text(encoding="utf-8"))
write("src/host_password.rs", (root / "native/host_password.rs").read_text(encoding="utf-8"))
for name in ("terminal_identity.rs", "terminal_auth.rs", "host_unlock.rs"):
    write("src/server/connection/" + name, (root / "native" / name).read_text(encoding="utf-8"))
write("src/meetdesk_start_menu.ps1", (root / "native/windows/start_menu.ps1").read_text(encoding="utf-8"))
write("src/grant_refresh.rs", (root / "native/grant_refresh.rs").read_text(encoding="utf-8"))
write("src/helper_health.rs", (root / "native/windows/helper_health.rs").read_text(encoding="utf-8"))
# Display enumeration can briefly fail while the desktop changes. Keep the
# authenticated helper alive for up to two seconds and never choose a substitute.
replace(
    "src/server/portable_service.rs",
    "    fn run_capture(shmem: Arc<SharedMemory>) {",
    """    fn run_capture(shmem: Arc<SharedMemory>) {
        let mut display_retries = 0;""",
)
replace(
    "src/server/portable_service.rs",
    """                    let Ok(mut displays) = display_service::try_get_displays() else {
                        log::error!("Failed to get displays");
                        *EXIT.lock().unwrap() = true;
                        return;
                    };
                    if displays.len() <= current_display {
                        log::error!("Invalid display index:{}", current_display);
                        *EXIT.lock().unwrap() = true;
                        return;
                    }
                    let display = displays.remove(current_display);""",
    """                    let display = display_service::try_get_displays().ok()
                        .and_then(|mut displays| (current_display < displays.len()).then(|| displays.remove(current_display)));
                    let Some(display) = display else {
                        if display_retries < 10 {
                            display_retries += 1;
                            std::thread::sleep(Duration::from_millis(200));
                            continue;
                        }
                        log::error!("MeetDesk display unavailable after retries: {}", current_display);
                        *EXIT.lock().unwrap() = true;
                        return;
                    };
                    display_retries = 0;""",
)
write("src/vb_cable.rs", (root / "native/vb_cable.rs").read_text(encoding="utf-8"))
write("src/meetdesk_session.rs", (root / "native/session.rs").read_text(encoding="utf-8"))
write("src/meetdesk_file_location_icons.rs", (root / "native/file_location_icons.rs").read_text(encoding="utf-8"))
write("src/meetdesk_file_locations.rs", (root / "native/file_locations.rs").read_text(encoding="utf-8"))
write("src/meetdesk_paths.rs", (root / "native/paths.rs").read_text(encoding="utf-8"))
replace("Cargo.toml", '[dependencies]\n', '[dependencies]\ntempfile = "=3.10.1"\n')
replace("Cargo.lock", ' "termios 0.3.3",\n "tiny-skia",', ' "tempfile",\n "termios 0.3.3",\n "tiny-skia",')
write("src/account_http.rs", "use hbb_common::anyhow;\n" + (root / "src/account_http.rs").read_text(encoding="utf-8"))
write("src/meetdesk_debug.rs", (root / "native/session_debug.rs").read_text(encoding="utf-8"))
write("src/sunshine_frames.rs", (root / "native/windows/sunshine_frames.rs").read_text(encoding="utf-8"))
write("src/sunshine_startup.rs", (root / "native/sunshine_startup.rs").read_text(encoding="utf-8"))
write("src/meetdesk_sunshine.rs", (root / "native/sunshine.rs").read_text(encoding="utf-8"))
write("src/meetdesk_video_profile.rs", (root / "native/video_profile.rs").read_text(encoding="utf-8"))
write("src/meetdesk_moonlight.rs", (root / "native/moonlight.rs").read_text(encoding="utf-8"))
write("src/meetdesk_moonlight_relay.rs", (root / "native/moonlight_relay.rs").read_text(encoding="utf-8"))
write("src/meetdesk_streaming_paths.rs", '#![allow(dead_code)]\n' + (root / "src/streaming_paths.rs").read_text(encoding="utf-8"))
write("src/meetdesk_protocol.rs", '#![allow(dead_code)]\n' + (root / "src/protocol.rs").read_text(encoding="utf-8"))
(source / "src/bin").mkdir(exist_ok=True)
write("src/bin/meetdesk-native.rs", "#![cfg_attr(windows, windows_subsystem = \"windows\")]\nfn main() -> hbb_common::ResultType<()> { librustdesk::meetdesk_session::run() }\n")
replace("src/lib.rs", "mod kcp_stream;\n", "mod kcp_stream;\nmod account_http;\nmod meetdesk_file_locations;\nmod meetdesk_paths;\nmod meetdesk_video_profile;\nmod meetdesk_moonlight;\nmod meetdesk_moonlight_relay;\nmod meetdesk_sunshine;\nmod meetdesk_debug;\nmod meetdesk_streaming_paths;\nmod meetdesk_protocol;\n#[cfg(any(target_os = \"macos\", target_os = \"linux\", windows))]\nmod meetdesk_qt_session;\n#[doc(hidden)]\npub mod meetdesk_session;\n")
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
    '    #[cfg(target_os = "macos")]\n    if !crate::meetdesk_session::headless() {\n        use std::process::Command;',
)
replace(
    "src/rendezvous_mediator.rs",
    "        crate::hbbs_http::sync::start();",
    "        if !crate::meetdesk_session::active() {\n            crate::hbbs_http::sync::start();\n        }",
)
replace(
    "src/rendezvous_mediator.rs",
    "        let server = new_server();",
    '''        let server = new_server();
        if crate::meetdesk_session::active() {
            let direct_server = server.clone();
            tokio::spawn(async move {
                if let Err(error) = crate::meetdesk_paths::listen(direct_server).await {
                    log::warn!("MeetDesk direct listener stopped: {error}");
                }
            });
        }''',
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
replace(connection, "mod trusted_devices;", """mod trusted_devices;
#[cfg(any(windows, target_os = "macos"))]
mod host_unlock;
#[cfg(any(windows, target_os = "macos"))]
mod terminal_auth;""")
replace(connection, "    terminal: bool,", """    terminal: bool,
    #[cfg(any(windows, target_os = "macos"))]
    meetdesk_pending: Option<terminal_auth::Pending>,""")
replace(connection, "            terminal: false,", """            terminal: false,
            #[cfg(any(windows, target_os = "macos"))]
            meetdesk_pending: None,""")
replace(connection, "        if self.require_2fa.is_some() && !self.is_recent_session(true) && !self.from_switch {",
        """        #[cfg(any(windows, target_os = "macos"))]
        if self.meetdesk_pending.is_some() {
            return false;
        }
        if self.require_2fa.is_some() && !self.is_recent_session(true) && !self.from_switch {""")
replace(connection, "    disable_keyboard: bool,", "    meetdesk_grant: Option<crate::meetdesk_protocol::Grant>,\n    disable_keyboard: bool,")
replace(connection, "            disable_keyboard: false,", "            meetdesk_grant: None,\n            disable_keyboard: false,")
replace(
    connection,
    "                _ = second_timer.tick() => {",
    '''                _ = second_timer.tick() => {
                    #[cfg(any(windows, target_os = "macos"))]
                    if matches!(conn.lr.my_platform.as_str(), "iOS" | "Android")
                        && lock_probe.is_empty() && conn.meetdesk_unlock_allowed() {
                        lock_probe.spawn_blocking(crate::platform::is_logon_screen);
                    }
                    #[cfg(any(windows, target_os = "macos"))]
                    if conn.meetdesk_pending.as_ref().is_some_and(terminal_auth::Pending::expired) {
                        conn.send_login_error("系统身份验证超时，请重新连接").await;
                        break;
                    }
                    if conn.meetdesk_grant.as_ref().is_some_and(|grant| !crate::meetdesk_session::grant_live(&grant.id)) {
                        conn.send_close_reason_no_retry("MeetDesk session authorization expired").await;
                        conn.on_close("MeetDesk session authorization expired", true).await;
                        break;
                    }''',
)
replace(
    connection,
    "    fn peer_keyboard_enabled(&self) -> bool {",
    '''    #[cfg(any(windows, target_os = "macos"))]
    fn meetdesk_unlock_allowed(&self) -> bool {
        self.authorized && self.is_remote() && self.peer_keyboard_enabled()
            && !crate::meetdesk_session::headless() && self.stream.is_secured()
            && self.meetdesk_grant.as_ref().is_some_and(|g|
                g.mode == crate::meetdesk_protocol::Mode::Control
                    && crate::meetdesk_session::grant_live(&g.id))
    }

    #[cfg(windows)]
    fn meetdesk_touch_allowed(&self) -> bool {
        self.is_remote() && self.stream.is_secured() && self.peer_keyboard_enabled()
            && self.meetdesk_grant.as_ref().is_some_and(|grant|
                grant.mode == crate::meetdesk_protocol::Mode::Control
                    && crate::meetdesk_session::grant_live(&grant.id))
    }

    fn peer_keyboard_enabled(&self) -> bool {''',
)
replace(
    connection,
    "                Some(message::Union::PointerDeviceEvent(pde)) => {",
    '''                Some(message::Union::PointerDeviceEvent(pde)) => {
                    #[cfg(windows)]
                    if pde.has_meetdesk_touch() && !(self.authorized && self.meetdesk_touch_allowed()) {
                        return true;
                    }''',
)
replace(
    connection,
    "        // After handling CloseReason messages, proceed to process other message types",
    '''        if crate::meetdesk_session::active() {
            #[cfg(any(windows, target_os = "macos"))]
            if self.meetdesk_pending.is_some() && !matches!(msg.union.as_ref(), Some(message::Union::TestDelay(_))) {
                return self.verify_locked_terminal(msg).await;
            }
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
                    Some(login_request::Union::Terminal(_)) => Mode::Terminal,
                    Some(login_request::Union::PortForward(pf)) if pf.multiplex => Mode::Tunnel,
                    _ => {
                        self.send_login_error("This session type is unavailable in MeetDesk").await;
                        return false;
                    }
                };
                let grant = crate::meetdesk_session::authorize(&lr.my_id, mode, lr.password.len(), |secret| {
                    self.validate_password_plain(secret)
                }).await;
                let Some(grant) = grant else {
                    log::trace!("MeetDesk rejected a peer without a matching session grant");
                    self.send_login_error("MeetDesk account authorization is required").await;
                    return false;
                };
                // MeetDesk never accepts a requested OS identity or an admin shell.
                if !lr.os_login.username.is_empty() || !lr.os_login.password.is_empty() {
                    self.send_login_error("Unsupported OS login request").await;
                    return false;
                }
                if crate::meetdesk_session::headless() {
                    // Headless sessions always run as the service user.
                    if !mode.supports_headless() || grant.mode != mode {
                        self.send_login_error("Unsupported headless login").await;
                        return false;
                    }
                } else if grant.mode == Mode::View || grant.wireless_display {
                    self.options_in_login = self.options_in_login.take().map(|options| OptionMessage {
                        supported_decoding: options.supported_decoding,
                        image_quality: options.image_quality,
                        custom_image_quality: options.custom_image_quality,
                        custom_fps: options.custom_fps,
                        ..Default::default()
                    });
                    self.lr.os_login = Default::default();
                    self.keyboard = grant.wireless_display;
                    if grant.wireless_display {
                        self.audio = false;
                        self.recording = false;
                    }
                    self.clipboard = false;
                    self.file = false;
                    self.restart = false;
                    self.block_input = false;
                    self.privacy_mode = false;
                    if !grant.wireless_display {
                        self.send_permission(Permission::Keyboard, false).await;
                    }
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
                #[cfg(any(windows, target_os = "macos"))]
                if let Some(keep_alive) = self.challenge_locked_terminal().await {
                    return keep_alive;
                }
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
    """        let max_fps = if crate::meetdesk_session::active() { crate::meetdesk_video_profile::MAX_VIDEO_FPS as usize } else { 120 };
        if custom_fps < 5 || custom_fps > max_fps {""",
)

replace(
    "src/server/video_qos.rs",
    "pub const MAX_FPS: u32 = 144;",
    "pub const MAX_FPS: u32 = crate::meetdesk_video_profile::MAX_VIDEO_FPS;",
)

replace("libs/hbb_common/src/config.rs",
        'self.get_string(key, "balanced", vec!["best", "low", "custom"])',
        'self.get_string(key, "low", vec!["balanced", "best", "custom"])')
replace("libs/hbb_common/src/config.rs", "mp.insert(key.to_owned(), UserDefaultConfig::read(key));",
        'mp.insert(key.to_owned(), if key == keys::OPTION_CUSTOM_FPS { "host".into() } else { UserDefaultConfig::read(key) });')
replace(
    connection,
    "    meetdesk_grant: Option<crate::meetdesk_protocol::Grant>,",
    "    meetdesk_grant: Option<crate::meetdesk_protocol::Grant>,\n    meetdesk_stream_supported: bool,",
)
replace(
    connection,
    "            meetdesk_grant: None,",
    "            meetdesk_grant: None,\n            meetdesk_stream_supported: false,",
)
replace(
    connection,
    '        #[cfg(not(target_os = "android"))]\n        {\n            pi.hostname',
    '''        self.meetdesk_stream_supported = self.is_remote() && self.stream.is_secured()
            && self.meetdesk_grant.as_ref().is_some_and(|grant| {
                !grant.wireless_display && grant.mode.supports_desktop_video()
                    && crate::meetdesk_session::grant_live(&grant.id)
            })
            && crate::meetdesk_streaming_paths::sunshine().is_some();
        #[cfg(windows)]
        {
            pi.meetdesk_touch_supported = self.meetdesk_touch_allowed() && supports_screen_touch();
        }
        pi.meetdesk_start_menu_supported = cfg!(windows) && self.peer_keyboard_enabled()
            && self.stream.is_secured() && self.meetdesk_grant.as_ref().is_some_and(|grant|
                grant.mode == crate::meetdesk_protocol::Mode::Control);
        #[cfg(target_os = "macos")]
        if self.is_remote() && self.stream.is_secured() && !crate::meetdesk_session::headless()
            && self.meetdesk_grant.as_ref().is_some_and(|grant|
                !grant.wireless_display && grant.mode.supports_desktop_video()
                    && crate::meetdesk_session::grant_live(&grant.id))
        {
            extern "C" {
                fn meetdesk_wake_display();
            }
            unsafe { meetdesk_wake_display() };
        }
        #[cfg(any(windows, target_os = "macos"))]
        if self.meetdesk_unlock_allowed() {
            pi.meetdesk_logon_screen = crate::platform::is_logon_screen();
        }
        pi.meetdesk_wake_supported = self.is_remote() && self.stream.is_secured()
            && self.meetdesk_grant.as_ref().is_some_and(|grant| grant.mode == crate::meetdesk_protocol::Mode::Control);
        pi.meetdesk_embedded_stream = self.meetdesk_stream_supported;
        pi.meetdesk_live_display = self.meetdesk_stream_supported;
        pi.meetdesk_shutdown_supported = cfg!(any(windows, target_os = "macos", target_os = "linux"))
            && self.restart && self.meetdesk_grant.as_ref().is_some_and(|grant|
                grant.mode == crate::meetdesk_protocol::Mode::Control);

        #[cfg(not(target_os = "android"))]
        {
            pi.hostname''',
)
replace(
    connection,
    "                    if !conn.video_ack_required {",
    "                    if !conn.video_ack_required || conn.inner.moonlight_active.load(std::sync::atomic::Ordering::Relaxed) {",
)
replace(
    connection,
    "                    if let Err(err) = conn.stream.send(&value as &Message).await {",
    '''                    // SwitchDisplay shares this queue with frames and still applies to Moonlight.
                    if conn.inner.moonlight_active.load(std::sync::atomic::Ordering::Relaxed)
                        && matches!(&value.union, Some(message::Union::VideoFrame(_)))
                    {
                        continue;
                    }
                    if let Err(err) = conn.stream.send(&value as &Message).await {''',
)
replace(
    connection,
    "        let (tx_input, _rx_input) = std_mpsc::channel();",
    """        let (moonlight_tx, mut moonlight_rx) = mpsc::channel::<crate::meetdesk_moonlight_relay::Queued>(128);
        let mut stream_start = hbb_common::tokio::task::JoinSet::new();
        let mut stream_host: Option<crate::meetdesk_sunshine::Host> = None;
        let mut diagnostics = crate::meetdesk_debug::Endpoint::default();
        let mut stream_request_id = 0;
        let mut wake_attempted = false;
        let mut lock_probe = hbb_common::tokio::task::JoinSet::<bool>::new();
        #[cfg(any(windows, target_os = "macos"))]
        let mut last_lock = None;
        let mut start_menu = hbb_common::tokio::task::JoinSet::<String>::new();
        #[cfg(windows)]
        let sunshine_runs_as_system = crate::platform::windows::is_root();
        #[cfg(windows)]
        let mut meetdesk_secure_desktop = false;
        #[cfg(windows)]
        let mut secure_capture = crate::meetdesk_session::helper_health::SecureCapture::default();
        let (tx_input, _rx_input) = std_mpsc::channel();""",
)
replace(
    connection,
    "                    #[cfg(windows)]\n                    conn.portable_check();",
    """                    #[cfg(windows)]
                    if !crate::meetdesk_session::headless() {
                        conn.portable_check();
                    }
                    #[cfg(windows)]
                    // The embedded Sunshine child inherits this host's process token.
                    // A LocalSystem DXGI capturer can follow desktop switches itself.
                    if conn.meetdesk_stream_supported && !sunshine_runs_as_system {
                        let desktop_changed = crate::platform::windows::desktop_changed() || crate::platform::windows::is_logon_screen();
                        let secure = secure_capture.fallback(
                            std::time::Instant::now(), desktop_changed,
                            crate::portable_service::client::running(),
                            stream_host.as_ref().map(|host| host.helper_delivered()),
                        );
                        if secure != meetdesk_secure_desktop {
                            meetdesk_secure_desktop = secure;
                            if secure {
                                stream_start.shutdown().await;
                                stream_host.take();
                                conn.inner.moonlight_active.store(false, std::sync::atomic::Ordering::Relaxed);
                                conn.refresh_video_display(None);
                            }
                            let mut misc = Misc::new();
                            misc.set_meetdesk_secure_desktop(secure);
                            let mut message = Message::new();
                            message.set_misc(misc);
                            if conn.stream.send(&message).await.is_err() {
                                break;
                            }
                        }
                    }""",
)
replace(
    connection,
    "                                    if !conn.on_message(msg_in).await {",
    """                                    if conn.is_wireless_display() && !conn.accepts_display_message(&msg_in) {
                                        continue;
                                    }
                                    if let Some(message::Union::Misc(misc)) = msg_in.union.as_ref() {
                                        let stream_authorized = || conn.authorized
                                            && conn.meetdesk_stream_supported
                                            && conn.meetdesk_grant.as_ref().is_some_and(|grant| {
                                                crate::meetdesk_session::grant_live(&grant.id)
                                            });
                                        match misc.union.as_ref() {
                                            Some(misc::Union::MeetdeskWakeMac(mac)) => {
                                                if !wake_attempted && conn.authorized && conn.is_remote() && conn.stream.is_secured()
                                                    && conn.meetdesk_grant.as_ref().is_some_and(|g| g.mode == crate::meetdesk_protocol::Mode::Control && crate::meetdesk_session::grant_live(&g.id)) {
                                                    wake_attempted = true;
                                                    let mut result = Misc::new();
                                                    result.set_meetdesk_wake_sent(crate::meetdesk_session::send_wake_packet(mac));
                                                    let mut reply = Message::new();
                                                    reply.set_misc(result);
                                                    if conn.stream.send(&reply).await.is_err() { break; }
                                                }
                                                continue;
                                            }
                                            Some(misc::Union::MeetdeskStartMenuRequest(request)) => {
                                                #[cfg(windows)]
                                                if conn.authorized && conn.peer_keyboard_enabled() && conn.stream.is_secured()
                                                    && start_menu.is_empty() && !crate::platform::windows::is_logon_screen()
                                                    && conn.meetdesk_grant.as_ref().is_some_and(|g|
                                                        g.mode == crate::meetdesk_protocol::Mode::Control && crate::meetdesk_session::grant_live(&g.id))
                                                    && (request == "list" || (request.len() == 64 && request.bytes().all(|b| b.is_ascii_hexdigit()))) {
                                                    start_menu.spawn(crate::meetdesk_session::start_menu(request.clone()));
                                                }
                                                continue;
                                            }
                                            Some(misc::Union::MeetdeskShutdown(on)) => {
                                                #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
                                                if *on && conn.authorized && conn.restart && conn.stream.is_secured()
                                                    && conn.meetdesk_grant.as_ref().is_some_and(|grant|
                                                        grant.mode == crate::meetdesk_protocol::Mode::Control
                                                        && crate::meetdesk_session::grant_live(&grant.id)) {
                                                    if let Err(error) = system_shutdown::shutdown() {
                                                        log::warn!("Could not shut down device: {error}");
                                                        let mut notice = MessageBox::new();
                                                        notice.text = format!("关机失败 · {error}");
                                                        let mut reply = Message::new();
                                                        reply.set_message_box(notice);
                                                        if conn.stream.send(&reply).await.is_err() { break; }
                                                    }
                                                }
                                                continue;
                                            }
                                            Some(misc::Union::MeetdeskSessionDebug(packet)) => {
                                                if stream_authorized() && conn.meetdesk_grant.as_ref().is_some_and(|grant| grant.mode == crate::meetdesk_protocol::Mode::Control) {
                                                    if let Some(reply) = diagnostics.respond(packet, stream_host.as_mut()) {
                                                        if conn.stream.send(&reply).await.is_err() { break; }
                                                    }
                                                }
                                                continue;
                                            }
                                            Some(misc::Union::MeetdeskEmbeddedRequest(request)) => {
                                                if request.id > stream_request_id && stream_authorized() {
                                                    stream_request_id = request.id;
                                                    #[cfg(windows)]
                                                    if meetdesk_secure_desktop {
                                                        continue;
                                                    }
                                                    stream_start.abort_all();
                                                    stream_host.take();
                                                    if conn.inner.moonlight_active.load(std::sync::atomic::Ordering::Relaxed) {
                                                        conn.inner.moonlight_active.store(false, std::sync::atomic::Ordering::Relaxed);
                                                        conn.refresh_video_display(None);
                                                    }
                                                    let output = moonlight_tx.clone();
                                                    let display = super::display_service::get_display_info(conn.display_idx)
                                                        .filter(|display| !display.name.is_empty() && request.display as usize == conn.display_idx)
                                                        .map(|display| display.name);
                                                    let id = request.id;
                                                    let hdr = request.hdr;
                                                    let batch_video = request.batch_video;
                                                    let h264_only_444 = request.h264_only_444;
                                                    let control = conn.meetdesk_grant.as_ref()
                                                        .is_some_and(|g| g.mode == crate::meetdesk_protocol::Mode::Control);
                                                    let grant_id = conn.meetdesk_grant.as_ref().unwrap().id.clone();
                                                    let gamepad = control && request.gamepad;
                                                    let touchscreen = control && request.touchscreen;
                                                    stream_start.spawn(async move {
                                                        let result = match display {
                                                            Some(display) => crate::meetdesk_sunshine::Host::start(id, display, grant_id, hdr, batch_video, gamepad, touchscreen, h264_only_444, output).await,
                                                            None => Err(std::io::Error::other("selected display is unavailable")),
                                                        };
                                                        (id, result)
                                                    });
                                                }
                                                continue;
                                            }
                                            Some(misc::Union::MeetdeskStreamProfile(profile)) => {
                                                if profile.id == stream_request_id && stream_authorized() {
                                                    if let Some(host) = stream_host.as_mut() {
                                                        let display = profile.selected_display.checked_sub(1)
                                                            .filter(|index| *index as usize == conn.display_idx)
                                                            .and_then(|_| super::display_service::get_display_info(conn.display_idx));
                                                        if let Err(error) = host.update_profile(profile, display.as_ref().map(|d| d.name.as_str())).await {
                                                            log::warn!("Could not update managed Sunshine: {error}");
                                                        }
                                                    }
                                                }
                                                continue;
                                            }
                                            Some(misc::Union::MeetdeskMoonlightRelay(payload)) => {
                                                if let Some(host) = stream_host.as_ref().filter(|_| stream_authorized()) {
                                                    host.receive(payload);
                                                }
                                                continue;
                                            }
                                            Some(misc::Union::MeetdeskEmbeddedActive(active)) => {
                                                if (*active == 0 || *active == stream_request_id)
                                                    && stream_host.is_some() && stream_authorized()
                                                {
                                                    let resumed = conn.inner.moonlight_active.load(std::sync::atomic::Ordering::Relaxed) && *active == 0;
                                                    conn.inner.moonlight_active.store(*active != 0, std::sync::atomic::Ordering::Relaxed);
                                                    if resumed {
                                                        conn.refresh_video_display(None);
                                                        if let Some(host) = stream_host.as_mut() {
                                                            if let Err(error) = host.pause().await {
                                                                log::warn!("Could not pause managed Sunshine: {error}");
                                                            }
                                                        }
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
    """                Some(probe) = lock_probe.join_next(), if !lock_probe.is_empty() => {
                    #[cfg(any(windows, target_os = "macos"))]
                    if let Ok(locked) = probe {
                        if last_lock != Some(locked) && conn.meetdesk_unlock_allowed() {
                            let mut misc = Misc::new();
                            misc.set_meetdesk_logon_screen(locked);
                            let mut message = Message::new();
                            message.set_misc(misc);
                            if conn.stream.send(&message).await.is_err() { break; }
                            last_lock = Some(locked);
                        }
                    }
                }
                Some(result) = start_menu.join_next(), if !start_menu.is_empty() => {
                    if !conn.meetdesk_grant.as_ref().is_some_and(|g| crate::meetdesk_session::grant_live(&g.id)) { break; }
                    if let Ok(reply) = result {
                        let mut misc = Misc::new();
                        misc.set_meetdesk_start_menu_reply(reply);
                        let mut message = Message::new();
                        message.set_misc(misc);
                        if conn.stream.send(&message).await.is_err() { break; }
                    }
                }
                Some(started) = stream_start.join_next(), if !stream_start.is_empty() => {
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
                    let Some(msg) = msg.into_live_message() else { continue };
                    if let Err(err) = conn.stream.send(&msg).await {
                        conn.on_close(&err.to_string(), false).await;
                        break;
                    }
                },
                Some((instant, value)) = rx_video.recv() => {""",
)

io_loop = "src/client/io_loop.rs"
# Use the same authenticated control messages as the mobile clients. End the
# one-shot connection before desktop video, clipboard or input are activated.
replace(
    io_loop,
    "                    Some(login_response::Union::PeerInfo(pi)) => {",
    """                    Some(login_response::Union::PeerInfo(pi)) => {
                        #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
                        if let Some(operation) = crate::meetdesk_qt_session::power_request() {
                            use crate::meetdesk_protocol::PowerOperation;
                            if !peer.is_secured() || !crate::meetdesk_session::viewer()
                                .is_some_and(|v| v.grant.mode == crate::meetdesk_protocol::Mode::Control) {
                                return false;
                            }
                            let mut misc = Misc::new();
                            match operation {
                                PowerOperation::Restart => misc.set_restart_remote_device(true),
                                PowerOperation::Shutdown if pi.meetdesk_shutdown_supported =>
                                    misc.set_meetdesk_shutdown(true),
                                PowerOperation::Shutdown => return false,
                            }
                            let mut request = Message::new();
                            request.set_misc(misc);
                            crate::meetdesk_qt_session::power_sent(peer.send(&request).await.is_ok());
                            return false;
                        }""",
)
replace(io_loop, "                    Some(misc::Union::ChatMessage(c)) => {",
    """                    Some(misc::Union::MeetdeskStartMenuReply(reply)) => {
                        #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
                        crate::meetdesk_qt_session::start_menu_reply(&reply);
                    }
                    Some(misc::Union::ChatMessage(c)) => {""")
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
                    let profile = self.handler.lc.read().ok().map(|lc| {
                        crate::meetdesk_video_profile::VideoProfile::for_peer(&lc)
                    });
                    profile.and_then(|profile| crate::meetdesk_moonlight::Round::begin(round, profile))
                } else {
                    None
                };
                let (moonlight_tx, mut moonlight_rx) = mpsc::channel::<crate::meetdesk_moonlight_relay::Queued>(128);
                let upgrade_handler = self.handler.clone();
                let background_direct = async move {
                    if !direct && conn_type == ConnType::DEFAULT_CONN && !upgrade_handler.is_policy_relay() {
                        if let Some(viewer) = crate::meetdesk_session::viewer() {
                            let id = upgrade_handler.get_id();
                            loop {
                                if let Ok(Ok(path)) = hbb_common::timeout(30000,
                                    Box::pin(Client::meetdesk_direct(viewer, &id, key, token, conn_type, upgrade_handler.clone()))
                                ).await {
                                    if crate::meetdesk_session::can_upgrade_display() {
                                        if let Ok(Some(upgrade)) = hbb_common::timeout(10000,
                                            meetdesk_upgrade::Upgrade::login(&upgrade_handler, path)
                                        ).await {
                                            if crate::meetdesk_session::can_upgrade_display() {
                                                return upgrade;
                                            }
                                        }
                                    }
                                }
                                time::sleep(Duration::from_secs(10)).await;
                            }
                        }
                    }
                    std::future::pending().await
                };
                tokio::pin!(background_direct);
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
    '''                        password = self.meetdesk_password.next() => {
                            if !self.meetdesk_password.send(password, &mut peer, self.is_connected).await {
                                break;
                            }
                        }
                        path = &mut background_direct, if self.is_connected => {
                            log::info!("MeetDesk promoting relay to {}", path.path.0.4);
                            self.meetdesk_upgrade = Some(path);
                            self.send_close_reason(&mut peer, "").await;
                            break;
                        }
                        Some(msg) = moonlight_rx.recv(), if kernel_round.is_some() => {
                            let Some(msg) = msg.into_live_message() else { continue };
                            if peer.send(&msg).await.is_err() {
                                break;
                            }
                        }
                        _ = kernel_timer.tick(), if kernel_round.is_some() => {
                            let profile = self.handler.lc.read().ok().map(|lc| {
                                crate::meetdesk_video_profile::VideoProfile::for_peer(&lc)
                            });
                            if let Some(request) = kernel_round.as_mut().and_then(|round| {
                                profile.and_then(|profile| round.update_profile(profile))
                            }) {
                                if peer.send(&request).await.is_err() {
                                    break;
                                }
                            }
                            if let Some(msg) = kernel_round.as_mut().and_then(|round| round.debug_poll()) {
                                if peer.send(&msg).await.is_err() { break; }
                            }
                            let active = kernel_round.as_mut().map(|round| round.poll()).unwrap_or(0);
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
                if let Some(misc::Union::MeetdeskTerminalChallenge(platform)) = misc.union.as_ref() {
                    return !self.is_connected && self.handler.is_terminal() && peer.is_secured()
                        && self.meetdesk_password.challenge(platform);
                }
                if let Some(misc::Union::MeetdeskSessionDebug(packet)) = misc.union.as_ref() {
                    if let Some(round) = kernel_round.as_mut() { round.diagnostics.receive(packet); }
                    return true;
                }
                if let Some(misc::Union::MeetdeskSecureDesktop(secure)) = misc.union.as_ref() {
                    if let Some(request) = kernel_round.as_mut().and_then(|round| round.set_secure_desktop(*secure)) {
                        if peer.send(&request).await.is_err() {
                            return false;
                        }
                    }
                    return true;
                }
                if let Some(misc::Union::MeetdeskStreamOffer(offer)) = misc.union.as_ref() {
                    if let Some(round) = kernel_round.as_mut() {
                        round.negotiate(offer.clone(), moonlight_tx.clone()).await;
                        if let Some(request) = round.pending_display_message() {
                            if peer.send(&request).await.is_err() { return false; }
                        }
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
                            round.set_capabilities(pi.meetdesk_embedded_stream, pi.meetdesk_live_display);
                            if let Some(display) = pi.displays.get(pi.current_display as usize) {
                                if let Some(request) = round.switch_display(
                                    pi.current_display, display.width, display.height,
                                ) {
                                    if peer.send(&request).await.is_err() {
                                        return false;
                                    }
                                }
                            }
                        }
                        self.handler.handle_peer_info(pi);
                        if crate::meetdesk_session::active() && self.handler.is_default() {
                            let fps_message = {
                                let mut lc = self.handler.lc.write().unwrap();
                                crate::meetdesk_video_profile::VideoProfile::host_fps_message(&mut lc)
                            };
                            if let Some(msg) = fps_message {
                                if peer.send(&msg).await.is_err() { return false; }
                            }
                        }""",
)
replace(
    io_loop,
    "                        self.handler.handle_peer_switch_display(&s);",
    """                        let request = kernel_round.as_mut().and_then(|round| {
                            round.switch_display(s.display, s.width, s.height)
                        });
                        if kernel_round.is_some() {
                            if let Some(pi) = self.handler.lc.write().unwrap().peer_info.as_mut() {
                                pi.current_display = s.display;
                            }
                        }
                        self.handler.handle_peer_switch_display(&s);
                        if crate::meetdesk_session::active() && self.handler.is_default() {
                            let fps_message = {
                                let mut lc = self.handler.lc.write().unwrap();
                                crate::meetdesk_video_profile::VideoProfile::host_fps_message(&mut lc)
                            };
                            if let Some(msg) = fps_message {
                                if peer.send(&msg).await.is_err() { return false; }
                            }
                        }
                        let profile = self.handler.lc.read().ok().map(|lc| {
                            crate::meetdesk_video_profile::VideoProfile::for_peer(&lc)
                        });
                        if let Some(profile) = profile.filter(|profile| profile.fixed_kbps != 0 && s.width > 0 && s.height > 0) {
                            self.handler.save_custom_image_quality(
                                crate::meetdesk_video_profile::VideoProfile::rustdesk_quality(
                                    profile.fixed_kbps, s.width as u32, s.height as u32,
                                ),
                            );
                        }
                        if let Some(request) = request {
                            if peer.send(&request).await.is_err() {
                                return false;
                            }
                        }""",
)

replace(
    io_loop,
    "                    self.handler.set_displays(&pi.displays);",
    """                    if let Some(round) = kernel_round.as_mut() {
                        let current = {
                            let mut lc = self.handler.lc.write().unwrap();
                            lc.peer_info.as_mut().map(|current| {
                                current.displays.clone_from(&pi.displays);
                                current.current_display
                            })
                        };
                        if let Some((index, display)) = current.and_then(|i| pi.displays.get(i as usize).map(|d| (i,d))) {
                            if let Some(request) = round.switch_display(index, display.width, display.height) {
                                if peer.send(&request).await.is_err() { return false; }
                            }
                        }
                    }
                    self.handler.set_displays(&pi.displays);""",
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
            : kernel_status == "secure-desktop" ? "安全桌面使用 RustDesk"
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
                        <div .control-heading>码率</div>''',
)
replace(
    quality_menu,
    '<button #hdr-placeholder disabled>HDR</button>',
    '<button #hdr-placeholder disabled>HDR（请在 Qt 控制会话使用 Moonlight）</button>',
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

# MeetDesk chooses transports in order and reports each stage to its session window.
client = "src/client.rs"
replace(
    client,
    "impl Client {\n    const CLIENT_CLIPBOARD_NAME",
    '''hbb_common::tokio::task_local! {
    static MEETDESK_DIRECT_ONLY: ();
    static MEETDESK_RELAY_ONLY: ();
}

impl Client {
    const CLIENT_CLIPBOARD_NAME''',
)
replace(
    client,
    "        match Self::_start(peer, key, token, conn_type, interface.clone()).await {",
    '''        let attempt = if let Some(viewer) = crate::meetdesk_session::wait_for_viewer().await? {
            if !interface.is_policy_relay() {
                interface.msgbox("meetdesk-connection-stage", "优化连接路径", "正在尝试直连", "");
                let direct_wait = if viewer.profile.network.enable_webrtc { 5000 } else { 1000 };
                if let Ok(Ok(result)) = timeout(direct_wait, Box::pin(Self::meetdesk_direct(
                    viewer, peer, key, token, conn_type, interface.clone(),
                ))).await {
                    log::info!("MeetDesk selected {}", result.0.4);
                    return Ok(result);
                }
            }
            interface.msgbox("meetdesk-connection-stage", "优化连接路径", "正在连接中继", "");
            MEETDESK_RELAY_ONLY.scope(
                (),
                Box::pin(Self::_start(peer, key, token, conn_type, interface.clone())),
            ).await
        } else {
            Box::pin(Self::_start(peer, key, token, conn_type, interface.clone())).await
        };
        match attempt {''',
)
replace(
    client,
    "    async fn _start(",
    '''    pub(super) async fn meetdesk_direct(
        viewer: &crate::meetdesk_protocol::NativeViewer,
        peer: &str, key: &str, token: &str, conn_type: ConnType, interface: impl Interface,
    ) -> ResultType<((Stream, bool, Option<Vec<u8>>, Option<KcpStream>, &'static str), (i32, String))> {
        let lan = async {
            let (stream, pk, transport) = crate::meetdesk_paths::advertised(viewer).await.context("No reachable advertised address")?;
            Ok(((stream, true, pk, None, transport), (0, String::new())))
        };
        let mapped = async {
            let (stream, pk, transport) = crate::meetdesk_paths::mapped(viewer).await
                .context("No reachable reverse or mapped path")?;
            Ok(((stream, true, pk, None, transport), (0, String::new())))
        };
        let punch = MEETDESK_DIRECT_ONLY.scope(
            (),
            Box::pin(Self::_start(peer, key, token, conn_type, interface.clone())),
        );
        let punch = async move {
            let (connection, feedback, _) = punch.await?;
            if connection.0.is_secured() && connection.1 {
                Ok((connection, feedback))
            } else {
                connection.0.close_webrtc();
                bail!("No secured direct transport available");
            }
        };
        let p2p = async {
            tokio::pin!(mapped, punch);
            tokio::select! {
                result = &mut mapped => match result {
                    Ok(path) => Ok(path),
                    Err(_) => punch.await,
                },
                result = &mut punch => match result {
                    Ok(path) => Ok(path),
                    Err(_) => mapped.await,
                },
            }
        };
        let ice = async {
            let (stream, pk, transport) = Box::pin(crate::meetdesk_paths::ice(viewer)).await?;
            Ok(((stream, true, pk, None, transport), (0, String::new())))
        };
        let p2p = async {
            tokio::pin!(p2p, ice);
            tokio::select! {
                result = &mut p2p => match result { Ok(_) => result, Err(_) => ice.await },
                result = &mut ice => match result { Ok(_) => result, Err(_) => p2p.await },
            }
        };
        tokio::pin!(lan, p2p);
        tokio::select! {
            result = &mut lan => match result { Ok(_) => result, Err(_) => p2p.await },
            result = &mut p2p => match result { Ok(_) => result, Err(_) => lan.await },
        }
    }

    async fn _start(''',
)
replace(
    client,
    "        self.get_lch().read().unwrap().force_relay\n",
    "        MEETDESK_RELAY_ONLY.try_with(|_| ()).is_ok() || self.get_lch().read().unwrap().force_relay\n",
)
replace(
    client,
    "        self.get_lch().read().unwrap().policy_relay\n",
    "        MEETDESK_RELAY_ONLY.try_with(|_| ()).is_ok() || self.get_lch().read().unwrap().policy_relay\n",
)
replace(
    client,
    "            webrtc_sdp_offer,\n            ..Default::default()\n        });",
    '''            webrtc_sdp_offer,
            meetdesk_path: if MEETDESK_DIRECT_ONLY.try_with(|_| ()).is_ok() {
                1
            } else if MEETDESK_RELAY_ONLY.try_with(|_| ()).is_ok() {
                2
            } else {
                0
            },
            ..Default::default()
        });''',
)
replace(
    client,
    '''                        let relay_server_rr = rr.relay_server.clone();
                        let fut = Self::create_relay(''',
    '''                        let direct_only = MEETDESK_DIRECT_ONLY.try_with(|_| ()).is_ok();
                        let relay_server_rr = rr.relay_server.clone();
                        if !direct_only {
                        let fut = Self::create_relay(''',
)
replace(
    client,
    '''                        // Keep the adopted offerer in a guard that stays armed across the race AND''',
    '''                        }
                        // Keep the adopted offerer in a guard that stays armed across the race AND''',
)
replace(
    client,
    '''                                Ok((Stream::WebRTC(raced), None, "WebRTC", !relayed))
                            }
                            .boxed();
                            if interface.is_policy_relay()''',
    '''                                if direct_only && relayed {
                                    bail!("WebRTC requires a relay");
                                }
                                Ok((Stream::WebRTC(raced), None, "WebRTC", !relayed))
                            }
                            .boxed();
                            if connect_futures.is_empty() {
                                webrtc_fut.await
                            } else if interface.is_policy_relay()''',
)
replace(
    client,
    '''                            // Run all connection attempts concurrently, take the first success.
                            select_ok(connect_futures).await.map(|r| r.0)''',
    '''                            // Run all connection attempts concurrently, take the first success.
                            if connect_futures.is_empty() {
                                Err(anyhow!("No direct transport available"))
                            } else {
                                select_ok(connect_futures).await.map(|r| r.0)
                            }''',
)
replace(
    client,
    '                            Err(e) if typ == "WebRTC" => {',
    '                            Err(e) if typ == "WebRTC" && !direct_only => {',
)
replace(
    client,
    '''        let mut webrtc_guard = webrtc_offerer.map(OffererGuard::new);
        let direct_failures''',
    '''        let mut webrtc_guard = webrtc_offerer.map(OffererGuard::new);
        let direct_only = MEETDESK_DIRECT_ONLY.try_with(|_| ()).is_ok();
        let direct_failures''',
)
replace(
    client,
    '''
                    Ok((Stream::WebRTC(raced), None, "WebRTC", !relayed))''',
    '''
                    if direct_only && relayed {
                        bail!("WebRTC requires a relay");
                    }
                    Ok((Stream::WebRTC(raced), None, "WebRTC", !relayed))''',
)
replace(
    client,
    '''        if (interface.is_force_relay() && typ != "WebRTC") || conn.is_err() {
            if !relay_server.is_empty()''',
    '''        if (interface.is_force_relay() && typ != "WebRTC") || conn.is_err() {
            if direct_only {
                bail!("No direct transport available");
            }
            if !relay_server.is_empty()''',
)
replace(
    client,
    '''            Err(e) if typ == "WebRTC" && !relay_server.is_empty() => {''',
    '''            Err(e) if typ == "WebRTC" && !direct_only && !relay_server.is_empty() => {''',
)
replace(
    client,
    """        let sign_pk = match sign_pk {""",
    """        Self::secure_peer(peer_id, sign_pk, option_pk, conn).await
    }

    pub(crate) async fn secure_direct_connection(
        peer_id: &str,
        key: &str,
        conn: &mut Stream,
    ) -> ResultType<Option<Vec<u8>>> {
        let pk = get_rs_pk(key).context("Invalid MeetDesk peer public key")?;
        let option_pk = Some(pk.0.to_vec());
        let verified = Self::secure_peer(peer_id, Some(pk), option_pk, conn).await?;
        if !conn.is_secured() {
            bail!("MeetDesk requires an authenticated peer connection");
        }
        Ok(verified)
    }

    async fn secure_peer(
        peer_id: &str,
        sign_pk: Option<sign::PublicKey>,
        option_pk: Option<Vec<u8>>,
        conn: &mut Stream,
    ) -> ResultType<Option<Vec<u8>>> {
        let is_webrtc = conn.is_webrtc();
        let sign_pk = match sign_pk {""",
)
replace(
    client,
    "        let is_webrtc = conn.is_webrtc();\n        let mut sign_pk = None;",
    "        let mut sign_pk = None;",
)

replace(
    "src/ui/common.tis",
    '''    if (!type) {
        closeMsgbox();
        return;
    }
    var remember''',
    '''    if (!type) {
        closeMsgbox();
        return;
    }
    if (type == "meetdesk-connection-stage") {
        meetdeskConnectionStage(title, content);
        return;
    }
    var remember''',
)
replace(
    "src/ui/remote.tis",
    '''    if (!is_port_forward) connecting();
    if (is_file_transfer) initializeFileTransfer();''',
    '''    if (!is_port_forward) meetdeskConnectionStage("初始化连接", "");
    if (is_file_transfer) initializeFileTransfer();''',
)
replace(
    "src/ui/remote.tis",
    "function self.ready() {",
    '''function meetdeskConnectionStage(title, detail) {
    var card = $(#meetdesk-connection-card);
    if (!card) {
        closeMsgbox();
        var status = $(#meetdesk-connection-status);
        status.content(<div #meetdesk-connection-card role="status">
            <svg #meetdesk-connection-spinner viewBox="0 0 24 24">
                <path d="M21 13A9 9 0 1 1 12 3" fill="none" stroke="#66758a" stroke-width="2.2" stroke-linecap="round" />
            </svg>
            <div #meetdesk-connection-title />
            <div #meetdesk-connection-detail />
        </div>);
        status.style["display"] = "block";
        var spinner = $(#meetdesk-connection-spinner);
        var arc = spinner.$(path);
        var angle = 0;
        spinner.timer(40ms, function() {
            angle = (angle + 16) % 360;
            arc.attributes["transform"] = "rotate(" + angle + " 12 12)";
            return true;
        });
    }
    $(#meetdesk-connection-title).text = title;
    var subtitle = $(#meetdesk-connection-detail);
    subtitle.text = detail;
    subtitle.style["display"] = detail ? "block" : "none";
}

function self.ready() {''',
)
remote_css = "src/ui/remote.css"
write(remote_css, (source / remote_css).read_text(encoding="utf-8") + """
#session-content {
    position: relative;
    size: *;
    min-height: 0;
}
#meetdesk-connection-status {
    display: none;
    position: absolute;
    z-index: 4;
    top: 0;
    left: 0;
    size: *;
    background: linear-gradient(top left, #e3e9f6, #d3dbee);
}
#meetdesk-connection-card {
    margin: *;
    width: max-content;
    min-width: 116dip;
    padding: 17dip 24dip;
    border-radius: 9dip;
    background: #fcfdff;
    text-align: center;
    color: #172436;
}
#meetdesk-connection-spinner {
    display: block;
    margin: 0 * 7dip;
    size: 22dip;
}
#meetdesk-connection-title {
    font-size: 14dip;
    font-weight: 600;
}
#meetdesk-connection-detail {
    margin-top: 4dip;
    color: #4c5a6d;
    font-size: 12dip;
}
""")

replace(
    client,
    "    lc.write().unwrap().hash = hash.clone();",
    """    let password_preset = crate::meetdesk_session::viewer()
        .map_or(password_preset, |viewer| viewer.grant.secret.as_str());
    lc.write().unwrap().hash = hash.clone();""",
)
replace(
    "src/ui_session_interface.rs",
    '''            self.msgbox(
                "success",
                "Successful",
                "Connected, waiting for image...",
                "",
            );''',
    '''            if crate::meetdesk_session::active() {
                self.msgbox("meetdesk-connection-stage", "正在等待远程画面", "", "");
            } else {
                self.msgbox(
                    "success",
                    "Successful",
                    "Connected, waiting for image...",
                    "",
                );
            }''',
)

replace(
    "src/rendezvous_mediator.rs",
    "        if relay_v4 {\n            let uuid = Uuid::new_v4().to_string();",
    "        if relay_v4 && !ph.meetdesk_direct_only {\n            let uuid = Uuid::new_v4().to_string();",
)
replace(
    "src/rendezvous_mediator.rs",
    '''        if ph.udp_port > 0 {
            peer_addr.set_port(ph.udp_port as u16);''',
    '''        if relay_v4 {
            let mut msg_out = Message::new();
            msg_out.set_punch_hole_sent(msg_punch);
            let mut socket = connect_tcp(&*self.host, CONNECT_TIMEOUT).await?;
            if !msg_out.punch_hole_sent().webrtc_sdp_answer.is_empty() {
                crate::secure_tcp_required(&mut socket, &crate::get_key(true).await).await?;
            }
            socket.send(&msg_out).await?;
            return Ok(());
        }
        if ph.udp_port > 0 {
            peer_addr.set_port(ph.udp_port as u16);''',
)

replace(
    "src/ui_session_interface.rs",
    '''        if self.is_file_transfer() {
            self.close_success();''',
    '''        if self.is_file_transfer() || (crate::meetdesk_session::active() && self.is_port_forward()) {
            self.close_success();''',
)

replace(
    "src/ui/remote.html",
    '''    <div #video-wrapper>
        <video #handler>
            <div style="position: relative">
                <img #cursor src="in-memory:cursor" />
            </div>
        </video>
    </div>
    <div #quality-monitor />
    <div #file-transfer-wrapper>
    </div>''',
    '''    <div #session-content>
        <div #video-wrapper>
            <video #handler>
                <div style="position: relative">
                    <img #cursor src="in-memory:cursor" />
                </div>
            </video>
        </div>
        <div #quality-monitor />
        <div #file-transfer-wrapper />
        <div #meetdesk-connection-status />
    </div>''',
)
replace(
    "src/ui/msgbox.tis",
    '    $(#msgbox).content(<span />);',
    '''    $(#msgbox).content(<span />);
    clearConnectionStage();
}

function clearConnectionStage() {
    var status = $(#meetdesk-connection-status);
    if (status && status.first) {
        status.style["display"] = "none";
        status.html = "";
    }''',
)
replace(
    "src/ui/common.tis",
    '''        meetdeskConnectionStage(title, content);
        return;
    }
    var remember''',
    '''        meetdeskConnectionStage(title, content);
        return;
    }
    clearConnectionStage();
    var remember''',
)
replace(
    quality_menu,
    '''        if (is_file_transfer || is_port_forward || (pi.displays || []).length == 0) {
            return <div .ellipsis role="window-caption" style="size:*;text-align:center;margin:* 0;">{title}</div>;''',
    '''        if (is_file_transfer || is_port_forward) {
            return <div .ellipsis role="window-caption" style="size:*;text-align:center;margin:* 0;">{title}</div>;''',
)
replace(
    quality_menu,
    '''        startSessionTimer();
        updateWindowToolbarPosition();

        var tabs = pi.displays.map(function(d, i) {''',
    '''        var displays = pi.displays || [];
        var ready = displays.length > 0;
        if (ready) startSessionTimer();
        updateWindowToolbarPosition();

        var tabs = displays.map(function(d, i) {''',
)
replace(
    quality_menu,
    'disabled={creating_virtual_display}>{creating_virtual_display ? "…" : "+"}',
    'disabled={!ready || creating_virtual_display}>{creating_virtual_display ? "…" : "+"}',
)
replace(
    quality_menu,
    '            <div .session-status role={is_osx ? "" : "window-caption"} title={title_conn}>',
    '            <div .session-status role={is_osx ? "" : "window-caption"} title={ready ? title_conn : ""} style={ready ? "" : "visibility:hidden"}>',
)
replace(
    quality_menu,
    '<button #control-center class={control_center_open ? "active" : ""}>',
    '<button #control-center class={control_center_open ? "active" : ""} style={ready ? "" : "opacity:0.45"}>',
)
replace(
    remote_ui,
    '''    #[inline]
    fn call(&self, func: &str, args: &[Value]) {
        if let Some(ref e) = self.element.lock().unwrap().as_ref() {
            allow_err!(e.call_method(func, args));
        }
    }

    #[inline]
    fn call2(&self, func: &str, args: &[Value]) {
        if let Some(ref e) = self.element.lock().unwrap().as_ref() {
            allow_err!(e.call_method(func, &super::value_crash_workaround(args)[..]));
        }
    }''',
    '''    fn call(&self, func: &str, args: &[Value]) {
        #[cfg(target_os = "macos")]
        {
            let handler = self.clone();
            let func = func.to_owned();
            let args = args.to_vec();
            dispatch::Queue::main().exec_async(move || handler.call_on_ui(&func, &args));
        }
        #[cfg(not(target_os = "macos"))]
        self.call_on_ui(func, args);
    }

    fn call_on_ui(&self, func: &str, args: &[Value]) {
        let element = self.element.lock().unwrap().clone();
        if let Some(element) = element {
            allow_err!(element.call_method(func, args));
        }
    }

    fn call2(&self, func: &str, args: &[Value]) {
        self.call(func, &super::value_crash_workaround(args));
    }''',
)

toolbar_position = '''function updateWindowToolbarPosition() {
    if (is_osx) return;
    self.timer(1ms, function() {
        var el = $(div.window-toolbar);
        if (el) el.style.set { display: "block" };
    });
}

'''
header_script = (source / quality_menu).read_text(encoding="utf-8")
if header_script.count(toolbar_position) != 1:
    raise SystemExit(f"Unexpected toolbar position function in {quality_menu}")
write(quality_menu, header_script.replace(toolbar_position, "", 1))
replace(
    quality_menu,
    "class Header: Reactor.Component {",
    toolbar_position + "class Header: Reactor.Component {",
)

replace(
    quality_menu,
    '''    event click $(#control-center) {
        showControlCenter(!control_center_open);
    }''',
    '''    event click $(#control-center) {
        if ((pi.displays || []).length) showControlCenter(!control_center_open);
    }''',
)

replace(
    connection,
    '''        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        if !platform_additions.is_empty() {''',
    '''        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        if self.file_transfer.is_some() && self.meetdesk_grant.is_some() {
            match tokio::task::spawn_blocking(crate::meetdesk_file_locations::list).await {
                Ok(locations) => {
                    platform_additions.insert(
                        "meetdesk_file_locations".into(),
                        json!(serde_json::to_string(&locations).unwrap_or_default()),
                    );
                }
                Err(error) => log::debug!("Could not enumerate file locations: {error}"),
            }
        }
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        if !platform_additions.is_empty() {''',
)
replace(
    remote_ui,
    '        fn get_home_dir();\n',
    '        fn get_home_dir();\n        fn meetdesk_local_file_locations();\n        fn meetdesk_local_computer_name();\n',
)
replace(
    remote_ui,
    '''    pub fn t(&self, name: String) -> String {
        crate::client::translate(name)
    }''',
    '''    fn meetdesk_local_file_locations(&self) -> String {
        crate::meetdesk_file_locations::local()
    }

    fn meetdesk_local_computer_name(&self) -> String {
        hbb_common::whoami::fallible::devicename().unwrap_or_else(|_| crate::hostname())
    }

    pub fn t(&self, name: String) -> String {
        if self.is_file_transfer() {
            crate::lang::translate_language(name, "zh-cn")
        } else {
            crate::client::translate(name)
        }
    }''',
)
replace(
    "src/lang.rs",
    '''        cjk_ui_unavailable(),
    );
    let m = match lang.as_str() {''',
    '''        cjk_ui_unavailable(),
    );
    translate_language(name, &lang)
}

pub(crate) fn translate_language(name: String, lang: &str) -> String {
    let m = match lang {''',
)

replace(
    quality_menu,
    '''        if (is_file_transfer || is_port_forward) {
            return <div .ellipsis role="window-caption" style="size:*;text-align:center;margin:* 0;">{title}</div>;''',
    '''        if (is_file_transfer || is_port_forward) {
            return <div class={is_file_transfer ? "ellipsis file-transfer-caption" : "ellipsis"} role="window-caption" style="size:*;text-align:center;margin:* 0;">{is_file_transfer ? "文件传输" : title}</div>;''',
)
replace(
    quality_menu,
    '''handler.updatePi = function(v) {
    pi = v;
    header.update();''',
    '''handler.updatePi = function(v) {
    pi = v;
    header.update();
    if (is_file_transfer && file_transfer && file_transfer.remote_folder_view) {
        file_transfer.remote_folder_view.update();
    }''',
)

replace(
    remote_ui,
    '''                match v {
                    serde_json::Value::String(s) => {''',
    '''                match v {
                    serde_json::Value::String(s) if k == "meetdesk_file_locations" => {
                        if let Some(locations) = crate::meetdesk_file_locations::sanitize_remote(&s) {
                            value.set_item(k, locations);
                        }
                    }
                    serde_json::Value::String(s) => {''',
)


replace(io_loop, "pub struct Remote<T: InvokeUiSession> {", "mod meetdesk_upgrade;\n\npub struct Remote<T: InvokeUiSession> {")
replace(io_loop, "    handler: Session<T>,\n    audio_sender:", "    meetdesk_upgrade: Option<meetdesk_upgrade::Upgrade>,\n    handler: Session<T>,\n    audio_sender:")
replace(io_loop, "            audio_sender: crate::client::start_audio_thread(),", "            meetdesk_upgrade: None,\n            audio_sender: crate::client::start_audio_thread(),")
replace(client, "impl Client {\n    const CLIENT_CLIPBOARD_NAME", "pub(super) type MeetDeskPath = ((Stream, bool, Option<Vec<u8>>, Option<KcpStream>, &'static str), (i32, String));\n\nimpl Client {\n    const CLIENT_CLIPBOARD_NAME")
replace(io_loop, "        match Client::start(", """        let mut startup = std::collections::VecDeque::new();
        let mut upgrade_trust = None;
        let path = if let Some(upgrade) = self.meetdesk_upgrade.take() {
            startup = upgrade.startup;
            upgrade_trust = Some(upgrade.trust);
            Ok(upgrade.path)
        } else { Client::start(""")
replace(io_loop, "                match trust {", "                let trust = upgrade_trust.map(Ok).unwrap_or(trust);\n                match trust {")
replace(io_loop, "                        res = peer.next() => {", """                        res = async {
                            if let Some(bytes) = startup.pop_front() { Some(Ok(bytes)) }
                            else { peer.next().await }
                        } => {""")
replace(io_loop, "        .await\n        {\n            Ok(((mut peer", "        .await };\n        match path {\n            Ok(((mut peer")
replace(io_loop, "        self.handle_disconnected(round);\n        #[cfg(target_os", "        if self.meetdesk_upgrade.is_some() { return; }\n        self.handle_disconnected(round);\n        #[cfg(target_os")
replace(io_loop, "    fn handle_disconnected(&self, round: u32) {", """    pub(crate) fn prepare_direct_upgrade(&mut self) -> bool {
        let Some(path) = self.meetdesk_upgrade.take() else { return false };
        let (_, empty) = mpsc::unbounded_channel();
        let receiver = std::mem::replace(&mut self.receiver, empty);
        *self = Self::new(self.handler.clone(), receiver, self.sender.clone());
        self.meetdesk_upgrade = Some(path);
        true
    }

    fn handle_disconnected(&self, round: u32) {""")
replace("src/ui_session_interface.rs", "    remote.io_loop(&key, &token, round).await;", """    loop {
        remote.io_loop(&key, &token, round).await;
        if !remote.prepare_direct_upgrade() { break; }
    }""")

replace(io_loop, "                    let mut link = msgbox.link;", """                    let windows_layout_changed = self.handler.peer_platform() == "Windows"
                        && matches!(msgbox.msgtype.as_str(), "meetdesk-virtual-only-on" | "meetdesk-virtual-only-off" | "meetdesk-displays-removed" | "meetdesk-display-updated");
                    if windows_layout_changed {
                        // Windows may keep the same display index and send no SwitchDisplay after hotplug.
                        if let Some(request) = kernel_round.as_mut().and_then(|round| round.restart_capture()) {
                            if peer.send(&request).await.is_err() { return false; }
                        }
                    } else if self.handler.peer_platform() != "Windows" && matches!(msgbox.msgtype.as_str(), "meetdesk-super-on" | "meetdesk-super-off" | "meetdesk-virtual-only-on" | "meetdesk-virtual-only-off" | "meetdesk-displays-removed" | "meetdesk-display-updated") {
                        if let Some(round) = kernel_round.as_mut() { round.invalidate_display(); }
                    }
                    let mut link = msgbox.link;""")

replace("src/ui_cm_interface.rs",
        "let result = spawn_blocking(move || fs::read_dir(&path, include_hidden)).await;",
        """let result = spawn_blocking(move || {
        let mut listing = fs::read_dir(&path, include_hidden)?;
        crate::meetdesk_file_locations::attach_entry_icons(&path, &mut listing.entries);
        Ok::<_, hbb_common::anyhow::Error>(listing)
    }).await;""")

# Keep legacy PTY lifetimes. An opt-in terminal grant owns one resumable group.
replace(connection, "    terminal_service_id: String,", "    terminal_service_id: String,\n    meetdesk_terminal_attachment: Option<crate::meetdesk_session::TerminalAttachment>,")
replace(connection, '            terminal_service_id: "".to_owned(),', '            terminal_service_id: "".to_owned(),\n            meetdesk_terminal_attachment: None,')
replace(connection, "                    self.terminal_service_id = terminal.service_id;",
        """                    if crate::meetdesk_session::active() {
                        self.terminal_service_id.clear();
                        self.terminal_persistent = false;
                        if terminal.meetdesk_resume && lr.os_login.username.is_empty() {
                            if let Some(grant) = self.meetdesk_grant.as_ref() {
                                if grant.mode == crate::meetdesk_protocol::Mode::Terminal {
                                    let Some(attachment) = crate::meetdesk_session::TerminalAttachment::acquire(grant) else {
                                        self.send_login_error("原终端仍在连接，请稍后重试").await;
                                        return false;
                                    };
                                    self.terminal_service_id = attachment.service_id().to_owned();
                                    self.terminal_persistent = true;
                                    self.meetdesk_terminal_attachment = Some(attachment);
                                }
                            }
                        }
                    } else {
                        self.terminal_service_id = terminal.service_id;
                    }""")
replace("src/port_forward.rs",
        '    let listener = tcp::new_listener(format!("127.0.0.1:{}", port), true).await?;',
        '''    let binding = tcp::new_listener(format!("127.0.0.1:{}", port), true).await;
    #[cfg(any(target_os = "macos", target_os = "linux", windows))]
    crate::meetdesk_qt_session::mapping_listener(port, binding.is_ok());
    let listener = binding?;''')

# A user-launched X11/Wayland session can exist without a logind seat (e.g. Xvfb).
replace("src/platform/linux.rs", "pub fn is_prelogin() -> bool {", """pub fn is_prelogin() -> bool {
    if crate::meetdesk_session::active() && !is_root() && get_active_username().is_empty()
        && ["DISPLAY", "WAYLAND_DISPLAY"].iter().any(|key| std::env::var_os(key).is_some_and(|v| !v.is_empty())) {
        return false;
    }""")

# The headless host and file manager run as the service user, without a seat.
replace("src/common.rs", "pub fn global_init() -> bool {\n    init_sodium();",
        """pub fn global_init() -> bool {
    init_sodium();
    if crate::meetdesk_session::headless() {
        return true;
    }""")
replace(connection, "        #[allow(unused_mut)]\n        let mut username = crate::platform::get_active_username();",
        """        let headless = crate::meetdesk_session::headless();
        #[allow(unused_mut)]
        let mut username = if headless { crate::username() } else { crate::platform::get_active_username() };""")
replace(connection, "        if self.file_transfer.is_some() {\n            if crate::platform::is_prelogin() {",
        "        if self.file_transfer.is_some() {\n            if !headless && crate::platform::is_prelogin() {")
replace(connection, "        if !crate::platform::is_prelogin() {\n            break;",
        "        if crate::meetdesk_session::headless() || !crate::platform::is_prelogin() {\n            break;")
# Windows ConPTY can use the current user directly. Do not look up an
# interactive session or open another user's token for the headless role.
replace(connection, "                && lr.os_login.username.trim().is_empty()\n                && crate::platform::is_prelogin()",
        """                && lr.os_login.username.trim().is_empty()
                && !crate::meetdesk_session::headless()
                && crate::platform::is_prelogin()""")
replace(connection, "        if crate::platform::is_prelogin() {\n            self.terminal_user_token = None;",
        """        if crate::meetdesk_session::headless() {
            self.terminal_user_token = Some(TerminalUserToken::SelfUser);
            return None;
        }
        if crate::platform::is_prelogin() {
            self.terminal_user_token = None;""")
replace(connection, "        if !self.terminal {\n            self.handle_windows_specific_session",
        "        if !headless && !self.terminal {\n            self.handle_windows_specific_session")
# Skip discovery of physical/virtual displays, privacy drivers and the
# clipboard. These probes can contact WindowServer or the Windows console.
replace(connection, '        #[cfg(any(windows, target_os = "macos"))]\n        if crate::meetdesk_session::active() {\n            let supported = unsafe { meetdesk_display_supported() };',
        '''        if !headless {
        #[cfg(any(windows, target_os = "macos"))]
        if crate::meetdesk_session::active() {
            let supported = unsafe { meetdesk_display_supported() };''')
replace(connection, '            platform_additions.insert("support_view_camera".into(), json!(true));\n        }',
        '            platform_additions.insert("support_view_camera".into(), json!(true));\n        }\n        }')
replace(connection, "        if crate::platform::is_root() || (crate::meetdesk_session::active() && crate::portable_service::client::running()) {",
        "        if !headless && (crate::platform::is_root() || (crate::meetdesk_session::active() && crate::portable_service::client::running())) {")
replace(connection, "            privacy_mode: privacy_mode::is_privacy_mode_supported(),",
        "            privacy_mode: !headless && privacy_mode::is_privacy_mode_supported(),")
replace("src/ui_cm_interface.rs", "        let enabled = crate::Connection::is_permission_enabled_locally(OPTION_ENABLE_FILE_TRANSFER);",
        """        let enabled = !crate::meetdesk_session::headless()
            && crate::Connection::is_permission_enabled_locally(OPTION_ENABLE_FILE_TRANSFER);""")
replace("src/ui_cm_interface.rs", "        if self.conn_id > 0 && is_authorized {",
        "        if !crate::meetdesk_session::headless() && self.conn_id > 0 && is_authorized {")
replace("src/ui_cm_interface.rs", "            crate::clipboard::try_empty_clipboard_files(ClipboardSide::Host, id);",
        """            if !crate::meetdesk_session::headless() {
                crate::clipboard::try_empty_clipboard_files(ClipboardSide::Host, id);
            }""")
replace(connection, "        if let Some(video_privacy_conn_id) = privacy_mode::get_privacy_mode_conn_id() {",
        """        if let Some(video_privacy_conn_id) = (!crate::meetdesk_session::headless())
            .then(privacy_mode::get_privacy_mode_conn_id).flatten() {""")
replace(connection, "        try_empty_clipboard_files(ClipboardSide::Host, self.inner.id());",
        """        if !crate::meetdesk_session::headless() {
            try_empty_clipboard_files(ClipboardSide::Host, self.inner.id());
        }""")
replace("src/server.rs", "    server.add_service(Box::new(audio_service::new()));",
        """    if crate::meetdesk_session::headless() {
        // Terminals are per-connection. Files and tunnels need no global services.
        return Arc::new(RwLock::new(server));
    }
    server.add_service(Box::new(audio_service::new()));""")
replace("src/rendezvous_mediator.rs", "        scrap::codec::test_av1();",
        """        if !crate::meetdesk_session::headless() {
            scrap::codec::test_av1();
        }""")
replace(connection, '        let args = vec!["--cm"];\n        let run_done;\n        if crate::platform::is_root() {',
        '''        let headless = crate::meetdesk_session::headless();
        let args = vec![if headless { "--headless-cm" } else { "--cm" }];
        let run_done;
        if !headless && crate::platform::is_root() {''')
replace(connection, "        std::thread::spawn(move || Self::handle_input(_rx_input, tx_cloned));",
        """        if !crate::meetdesk_session::headless() {
            std::thread::spawn(move || Self::handle_input(_rx_input, tx_cloned));
        }""")
replace(connection, "        fn check_wake_lock() {",
        """        fn check_wake_lock() {
            if crate::meetdesk_session::headless() {
                return;
            }""")
replace(connection, "            if remote_count == 0 {",
        "            if remote_count == 0 && !crate::meetdesk_session::headless() {")

# Build scripts run on the build machine. Select the Windows backend by
# target so the Windows host can also be type-checked from macOS or Linux.
replace("libs/scrap/build.rs", "    } else if cfg!(windows) {",
        '    } else if target_os == "windows" {\n        // Use the Cargo target for DXGI.')

# Saved system passwords are bound to one authenticated transport round.
# A retry or relay-to-direct handover always drops the old channel.
replace(client, "                lr.set_terminal(terminal);",
        """                terminal.meetdesk_verify = crate::meetdesk_session::active();
                lr.set_terminal(terminal);""")
replace(io_loop, "    is_connected: bool,", """    is_connected: bool,
    meetdesk_password: crate::meetdesk_qt_session::host_password::Channel,""")
replace(io_loop, "            is_connected: false,", """            is_connected: false,
            meetdesk_password: Default::default(),""")
replace(io_loop, "                let is_secured = peer.is_secured();",
        """                let is_secured = peer.is_secured();
                if is_secured {
                    self.meetdesk_password.bind(pk.as_deref());
                }""")
replace(io_loop, "                        self.set_peer_info(&pi);",
        """                        if peer.is_secured() && !self.meetdesk_password.connected(&pi) {
                            return false;
                        }
                        self.set_peer_info(&pi);""")
replace(connection, """                            Ok(bytes) => {
                                last_recv_time = Instant::now();""",
        """                            Ok(mut bytes) => {
                                last_recv_time = Instant::now();""")
replace(connection, "                                if let Ok(msg_in) = Message::parse_from_bytes(&bytes) {",
        """                                if let Ok(msg_in) = Message::parse_from_bytes(&bytes) {
                                    if msg_in.has_os_login() || msg_in.misc().has_meetdesk_terminal_password() {
                                        zeroize::Zeroize::zeroize(&mut bytes[..]);
                                    }""")
replace(connection, """                    if self.peer_keyboard_enabled() {
                        self.type_auto_login_password(login.password).await;""",
        """                    if self.meetdesk_unlock_allowed() && login.username.is_empty()
                        && (1..=1024).contains(&login.password.len())
                        && !login.password.chars().any(char::is_control) {
                        self.type_auto_login_password(login.password).await;""")
replace(connection, "        let at_logon_screen = tokio::task::spawn_blocking(crate::platform::is_logon_screen)",
        """        let created = Instant::now();
        let password = zeroize::Zeroizing::new(password);
        let at_logon_screen = tokio::task::spawn_blocking(crate::platform::is_logon_screen)""")
replace(connection, "        if !at_logon_screen {", "        if !at_logon_screen || !self.meetdesk_unlock_allowed() {")
replace(connection, "enum MessageInput {", """enum MessageInput {
    #[cfg(any(windows, target_os = "macos"))]
    MeetdeskUnlock(host_unlock::Unlock),""")
replace(connection, "                    MessageInput::Key((mut msg, press)) => {",
        """                    #[cfg(any(windows, target_os = "macos"))]
                    MessageInput::MeetdeskUnlock(request) => {
                        request.dispatch(tx.clone(), block_input_mode);
                    }
                    MessageInput::Key((mut msg, press)) => {""")
replace(connection, """        let mut key_event = KeyEvent::new();
        key_event.mode = KeyboardMode::Legacy.into();
        key_event.press = true;
        key_event.set_seq(password);
        self.input_key(key_event.clone(), false);
        key_event.set_control_key(ControlKey::Return);
        CLICK_TIME.store(get_time(), Ordering::SeqCst);
        MOUSE_MOVE_TIME.store(get_time(), Ordering::SeqCst);
        self.input_key(key_event, true);""",
        """        if let Some(grant) = self.meetdesk_grant.as_ref() {
            self.tx_input.send(MessageInput::MeetdeskUnlock(host_unlock::Unlock {
                password, grant: grant.id.clone(), created,
            })).ok();
        }""")
