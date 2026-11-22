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
write("src/meetdesk_protocol.rs", '#![allow(dead_code)]\n' + (root / "src/protocol.rs").read_text(encoding="utf-8"))
(source / "src/bin").mkdir(exist_ok=True)
write("src/bin/meetdesk-native.rs", "fn main() -> hbb_common::ResultType<()> { librustdesk::meetdesk_session::run() }\n")
replace("src/lib.rs", "mod kcp_stream;\n", "mod kcp_stream;\nmod meetdesk_protocol;\n#[doc(hidden)]\npub mod meetdesk_session;\n")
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
