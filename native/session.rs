use std::{
    io::{self, BufRead, Write},
    process::{Command, Stdio},
    sync::{OnceLock, RwLock},
    time::{Duration, Instant},
};

use hbb_common::{
    anyhow::{anyhow, bail, Context},
    config::{self, Config, LocalConfig},
    tokio, ResultType,
};
use serde::{de::DeserializeOwned, Deserialize};

use crate::meetdesk_protocol::{
    Grant, Mode, NativeHost, NativeProfile, NativeViewer, NativeViewerLaunch, Presence, Pulse,
};

#[cfg(windows)]
static DESKTOP_HELPER: OnceLock<()> = OnceLock::new();

#[cfg(windows)]
#[path = "helper_health.rs"]
pub(crate) mod helper_health;

#[cfg(windows)]
fn supervise_desktop_helper(profile: String) {
    use crate::portable_service::client;
    client::set_quick_support(true);
    let mut health = helper_health::HelperHealth::default();
    loop {
        let ready = client::running();
        let video = !ready && find_grant(|grant| grant.mode.supports_desktop_video()).is_some();
        if health.should_start(Instant::now(), ready, video) {
            if let Err(error) = client::start_portable_service(client::StartPara::MeetDesk(profile.clone())) {
                hbb_common::log::warn!("MeetDesk desktop helper startup failed: {error}");
            }
        }
        std::thread::sleep(Duration::from_secs(2));
    }
}

#[cfg(windows)]
pub(crate) fn desktop_helper() -> bool {
    DESKTOP_HELPER.get().is_some()
}

static ROLE: OnceLock<()> = OnceLock::new();
#[path = "grant_refresh.rs"]
mod grant_refresh;
static GRANT_REFRESH: grant_refresh::GrantRefresh = grant_refresh::GrantRefresh::new();
static GRANTS: RwLock<Option<(Instant, Vec<Grant>)>> = RwLock::new(None);
static VIEWER_NAME: OnceLock<String> = OnceLock::new();
static VIEWER: OnceLock<Result<NativeViewer, String>> = OnceLock::new();
static VIEWER_READY: tokio::sync::Notify = tokio::sync::Notify::const_new();
const PRESENCE_TTL: Duration = Duration::from_secs(4);

#[cfg(windows)]
#[path = "vb_cable.rs"]
pub(crate) mod vb_cable;

#[cfg(target_os = "macos")]
pub(crate) fn desktop_audio_host() -> bool {
    std::env::args_os().nth(1).is_some_and(|role| role == "host")
}

#[cfg(windows)]
pub(crate) fn virtual_audio_host() -> bool {
    vb_cable::mode().is_some()
}

pub(crate) fn send_wake_packet(bytes: &[u8]) -> bool {
    let Ok(mac) = <[u8; 6]>::try_from(bytes) else { return false };
    if mac == [0; 6] || mac[0] & 1 != 0 { return false; }
    let mut sent = false;
    for interface in default_net::get_interfaces() {
        for net in interface.ipv4 {
            if net.addr.is_loopback() || net.addr.is_unspecified() || net.prefix_len > 30 {
                continue;
            }
            let mask = u32::MAX.checked_shl((32 - net.prefix_len) as u32).unwrap_or(0);
            let broadcast = std::net::Ipv4Addr::from(u32::from(net.addr) | !mask);
            sent |= wol::send_wol(wol::MacAddr(mac), Some(broadcast.into()), Some(net.addr.into())).is_ok();
        }
    }
    sent
}

static HEADLESS: OnceLock<()> = OnceLock::new();

pub(crate) fn headless() -> bool {
    HEADLESS.get().is_some()
}

pub(crate) fn active() -> bool {
    ROLE.get().is_some()
}

// A terminal reader consumes PTY output. Allow just one attached connection per group.
static ATTACHED_TERMINALS: std::sync::Mutex<std::collections::BTreeSet<String>> =
    std::sync::Mutex::new(std::collections::BTreeSet::new());

pub(crate) struct TerminalAttachment(String);

impl TerminalAttachment {
    pub(crate) fn acquire(grant: &Grant) -> Option<Self> {
        if grant.mode != Mode::Terminal {
            return None;
        }
        let key = format!("mdterm1-{}-{}", grant.target, grant.controller);
        let acquired = ATTACHED_TERMINALS.lock().ok()?.insert(key.clone());
        acquired.then(|| Self(key))
    }

    pub(crate) fn service_id(&self) -> &str {
        &self.0
    }
}

impl Drop for TerminalAttachment {
    fn drop(&mut self) {
        if let Ok(mut attached) = ATTACHED_TERMINALS.lock() {
            attached.remove(&self.0);
        }
    }
}

pub(crate) fn grant_live(id: &str) -> bool {
    GRANTS.read().is_ok_and(|state| {
        state.as_ref().is_some_and(|(updated, grants)| {
            updated.elapsed() < PRESENCE_TTL && grants.iter().any(|grant| grant.id == id)
        })
    })
}

pub(crate) fn sharing_live() -> bool {
    GRANTS.read().is_ok_and(|state| {
        state
            .as_ref()
            .is_some_and(|(updated, _)| updated.elapsed() < PRESENCE_TTL)
    })
}

pub(crate) fn viewer() -> Option<&'static NativeViewer> {
    VIEWER.get()?.as_ref().ok()
}

pub(crate) async fn wait_for_viewer() -> ResultType<Option<&'static NativeViewer>> {
    if VIEWER_NAME.get().is_none() {
        return Ok(None);
    }
    loop {
        let ready = VIEWER_READY.notified();
        let mut ready = std::pin::pin!(ready);
        ready.as_mut().enable();
        if let Some(viewer) = VIEWER.get() {
            return viewer
                .as_ref()
                .map(Some)
                .map_err(|message| anyhow!("{message}"));
        }
        ready.await;
    }
}

pub(crate) async fn authorize(
    controller: &str,
    mode: Mode,
    response_len: usize,
    password_matches: impl Fn(&str) -> bool,
) -> Option<Grant> {
    if response_len != 32 || !valid_id(controller) {
        return None;
    }
    GRANT_REFRESH
        .resolve(|| {
            find_grant(|grant| {
                let scope_matches = mode == grant.mode
                    || (!grant.wireless_display && grant.mode == Mode::Control
                        && matches!(mode, Mode::Files | Mode::Tunnel | Mode::Terminal))
                    || (grant.mode == Mode::View && mode == Mode::Control);
                scope_matches && controller == grant.controller && password_matches(&grant.secret)
            })
        })
        .await
}

fn find_grant(predicate: impl Fn(&Grant) -> bool) -> Option<Grant> {
    let state = GRANTS.read().ok()?;
    let (updated, grants) = state.as_ref()?;
    if updated.elapsed() >= PRESENCE_TTL {
        return None;
    }
    grants.iter().find(|grant| predicate(grant)).cloned()
}

fn read_settings<T: DeserializeOwned>() -> ResultType<T> {
    let mut line = String::new();
    io::stdin().lock().read_line(&mut line)?;
    Ok(serde_json::from_str(&line)?)
}

fn valid_id(id: &str) -> bool {
    id.len() == 24 && id.starts_with('m') && id.bytes().all(|b| b.is_ascii_alphanumeric())
}

fn profile_namespace(id: &str, viewer: bool) -> ResultType<String> {
    if !valid_id(id) {
        bail!("invalid MeetDesk peer id");
    }
    let suffix = if viewer { "-Viewer" } else { "" };
    Ok(format!("MeetDeskTransport-{id}{suffix}"))
}

fn set_identity(id: &str, viewer: bool) -> ResultType<()> {
    let namespace = profile_namespace(id, viewer)?;
    ROLE.set(())
        .map_err(|_| anyhow!("MeetDesk profile already set"))?;
    *config::APP_NAME
        .write()
        .map_err(|_| anyhow!("profile lock poisoned"))? = namespace;
    #[cfg(windows)]
    if let Some(data) = std::env::var_os("MEETDESK_PORTABLE_DATA") {
        let path = std::path::PathBuf::from(data).join("RustDesk");
        if !path.is_absolute() {
            bail!("invalid MeetDesk portable path");
        }
        *config::APP_DIR
            .write()
            .map_err(|_| anyhow!("portable path lock poisoned"))? = path
            .to_str()
            .context("invalid MeetDesk portable path")?
            .to_owned();
    }
    if !crate::common::global_init() {
        bail!("RustDesk initialization failed");
    }
    Ok(())
}

fn configure(profile: &NativeProfile, viewer: bool, _account_server: Option<&str>) -> ResultType<()> {
    let network = &profile.network;
    let signaling = if network.websocket && !viewer {
        &network.registration
    } else {
        &network.rendezvous
    };
    if signaling.is_empty()
        || network.relay.is_empty()
        || crate::is_public(signaling)
        || crate::is_public(&network.relay)
        || crate::get_rs_pk(&network.key).is_none()
    {
        bail!("invalid self-hosted RustDesk configuration");
    }
    if let Some(ca) = &profile.ca {
        std::env::set_var("SSL_CERT_FILE", ca);
    }
    set_identity(&profile.id, viewer)?;
    hbb_common::webrtc::WebRTCStream::use_configured_ice_only();
    *config::EXE_RENDEZVOUS_SERVER
        .write()
        .map_err(|_| anyhow!("signaling configuration lock poisoned"))? = signaling.clone();
    #[cfg(target_os = "macos")]
    if let (Some(name), Some(ip), Some(prefix)) = (&profile.route.interface, profile.route.lan_address, profile.route.prefix) {
        let account_url = _account_server.map(reqwest::Url::parse).transpose()?;
        let host = account_url.as_ref().and_then(reqwest::Url::domain);
        hbb_common::tcp::configure_lan_interface(name, ip, prefix, host)?;
    }
    Config::set_socks(profile.route.proxy.as_ref().map(|proxy| config::Socks5Server {
        proxy: proxy.clone(), ..Default::default()
    }));
    Config::set_id(&profile.id);
    if !viewer {
        Config::set_key_confirmed(false);
        // The engine announces these capabilities before validating the MeetDesk grant.
        use base::config::keys::*;
        for key in [
            OPTION_ENABLE_KEYBOARD,
            OPTION_ENABLE_CLIPBOARD,
            OPTION_ENABLE_AUDIO,
            OPTION_ENABLE_REMOTE_RESTART,
            OPTION_ENABLE_RECORD_SESSION,
            OPTION_ENABLE_BLOCK_INPUT,
            OPTION_ENABLE_PRIVACY_MODE,
        ] {
            Config::set_option(key.into(), flag(!headless()));
        }
        for key in [OPTION_ENABLE_FILE_TRANSFER, OPTION_ENABLE_TUNNEL] {
            Config::set_option(key.into(), "Y".into());
        }
        if headless() {
            Config::set_option(OPTION_ENABLE_TERMINAL.into(), "Y".into());
        }
    }
    Config::set_option("custom-rendezvous-server".into(), signaling.clone());
    Config::set_option("relay-server".into(), network.relay.clone());
    Config::set_option("stop-service".into(), String::new());
    Config::set_option("key".into(), network.key.clone());
    LocalConfig::set_option("enable-port-forward-mux".into(), "Y".into());
    Config::set_option(
        config::keys::OPTION_ALLOW_WEBSOCKET.into(),
        flag(network.websocket && viewer),
    );
    Config::set_option(
        config::keys::OPTION_ICE_SERVERS.into(),
        network.ice_servers.clone(),
    );
    for (key, enabled) in [
        ("enable-tcp-punch", network.enable_tcp.unwrap_or(true)),
        ("enable-udp-punch", network.enable_udp),
        ("enable-ipv6-punch", network.enable_ipv6),
        ("enable-webrtc", network.enable_webrtc),
    ] {
        LocalConfig::set_option(key.into(), flag(enabled));
    }
    Ok(())
}

fn flag(enabled: bool) -> String {
    if enabled { "Y" } else { "N" }.to_owned()
}

#[cfg(windows)]
fn run_desktop_helper(as_system: bool) -> ResultType<()> {
    use crate::platform::windows;
    use crate::portable_service::{self, PORTABLE_PROFILE_ARG};

    let shmem = portable_service::portable_service_shmem_name_from_args()
        .context("missing desktop helper shared memory name")?;
    let profile = std::env::args()
        .find_map(|arg| arg.strip_prefix(PORTABLE_PROFILE_ARG).map(str::to_owned))
        .context("missing MeetDesk desktop helper profile")?;
    let namespace = profile_namespace(&profile, false)?;
    if as_system && windows::is_root() {
        // Shared memory and the named pipe must use the same namespace as the host.
        *config::APP_NAME
            .write()
            .map_err(|_| anyhow!("profile lock poisoned"))? = namespace;
        let _ = DESKTOP_HELPER.set(());
        portable_service::server::run_portable_service();
    } else if !as_system && windows::is_elevated(None)? && !windows::is_root() {
        windows::run_as_system(&format!(
            "--run-as-system {} {PORTABLE_PROFILE_ARG}{profile}",
            portable_service::portable_service_shmem_arg(&shmem)
        ))?;
    } else {
        bail!("invalid privileges for the MeetDesk desktop helper role");
    }
    Ok(())
}

#[derive(Deserialize)]
#[serde(untagged)]
enum ViewerInput {
    Launch(NativeViewerLaunch),
    Authorized(NativeViewer),
}

pub fn run() -> ResultType<()> {
    let role = std::env::args().nth(1);
    #[cfg(target_os = "linux")]
    if role.as_deref() == Some("host") && std::env::var_os("DISPLAY").is_some() {
        // ximagesrc and the desktop input service can use Xlib concurrently.
        // Initialize Xlib's locks before starting threads or opening displays.
        unsafe { hbb_common::x11::xlib::XInitThreads() };
    }
    // The file manager runs in its own process. Neither process may reach
    // AppKit or an interactive Windows desktop during initialization.
    if matches!(role.as_deref(), Some("headless" | "--headless-cm")) {
        let _ = HEADLESS.set(());
        #[cfg(windows)]
        if crate::platform::is_root() {
            bail!("Headless hosting must run as a user, outside LocalSystem");
        }
        #[cfg(unix)]
        std::env::set_var("TERM", "xterm-256color");
    }
    #[cfg(windows)]
    if role.as_deref() == Some("--virtual-audio-status") {
        println!("{}", vb_cable::status(&cpal::default_host()));
        return Ok(());
    }
    #[cfg(target_os = "macos")]
    if !headless() {
        use cocoa::{
            appkit::{
                NSApplication, NSApplicationActivationPolicy::NSApplicationActivationPolicyAccessory,
            },
            base::{nil, NO},
        };
        if objc::rc::autoreleasepool(|| unsafe {
            NSApplication::sharedApplication(nil)
                .setActivationPolicy_(NSApplicationActivationPolicyAccessory)
        }) == NO
        {
            eprintln!("Could not set the MeetDesk native engine activation policy");
        }
    }
    #[cfg(windows)]
    if !headless() {
        unsafe {
            winapi::um::shellscalingapi::SetProcessDpiAwareness(
                winapi::um::shellscalingapi::PROCESS_PER_MONITOR_DPI_AWARE,
            );
        }
    }
    let _ = hbb_common::env_logger::Builder::from_env(
        hbb_common::env_logger::Env::default().default_filter_or("warn"),
    )
    .try_init();
    match role.as_deref() {
        Some("host" | "headless") => {
            let settings: NativeHost = read_settings()?;
            configure(&settings.profile, false, Some(&settings.server))?;
            std::env::set_var("MEETDESK_CM_ID", &settings.profile.id);
            #[cfg(windows)]
            if !headless() && crate::platform::is_elevated(None).unwrap_or(false) && !crate::platform::is_root() {
                let profile = settings.profile.id.clone();
                std::thread::Builder::new()
                    .name("MeetDesk desktop helper health".into())
                    .spawn(move || supervise_desktop_helper(profile))?;
            }
            // Retain RustDesk's local connection manager and file-system IPC.
            std::thread::spawn(|| crate::ipc::start(""));
            exit_with_parent();
            let run_host = move || {
                tokio::runtime::Builder::new_multi_thread()
                    .enable_all()
                    .build()?
                    .block_on(async {
                        tokio::select! {
                            result = presence(settings) => result,
                            _ = crate::RendezvousMediator::start_all() => bail!("rendezvous stopped"),
                        }
                    })
            };
            #[cfg(target_os = "macos")]
            let result = if headless() { run_host() } else { run_with_main_queue(run_host, true) };
            #[cfg(not(target_os = "macos"))]
            let result = run_host();
            stop_helpers();
            result
        }
        Some("viewer") => run_viewer(read_settings()?),
        #[cfg(windows)]
        Some(role @ ("--portable-service" | "--run-as-system")) => {
            run_desktop_helper(role == "--run-as-system")
        }
        #[cfg(windows)]
        Some("--terminal-helper") => crate::server::terminal_helper::run_terminal_helper(
            &std::env::args().skip(2).collect::<Vec<_>>(),
        ),
        Some("--cm" | "--headless-cm") => {
            set_identity(
                &std::env::var("MEETDESK_CM_ID").context("missing connection manager profile")?,
                false,
            )?;
            #[cfg(target_os = "linux")]
            if !headless() {
                std::thread::spawn(crate::ipc::start_pa);
            }
            let cm = crate::ui_cm_interface::ConnectionManager {
                ui_handler: HeadlessCmHandler,
            };
            crate::ui_cm_interface::start_ipc(cm);
            Ok(())
        }
        _ => bail!("MeetDesk native engine requires a host or viewer role"),
    }
}

#[cfg(target_os = "macos")]
fn run_with_main_queue(work: impl FnOnce() -> ResultType<()> + Send + 'static, host: bool) -> ResultType<()> {
    use core_foundation::runloop::{kCFRunLoopDefaultMode, CFRunLoopRunInMode};
    // RustDesk posts remote input to the main queue. Finder also uses this
    // run loop for file transfers while the network session runs on a worker.
    let worker = std::thread::spawn(work);
    while !worker.is_finished() {
        if host {
            extern "C" { fn meetdesk_pump_display_events(); }
            unsafe { meetdesk_pump_display_events(); }
            continue;
        }
        unsafe { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, 0) };
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    worker.join().map_err(|_| anyhow!("MeetDesk session worker panicked"))?
}

fn run_viewer(input: ViewerInput) -> ResultType<()> {
    let (profile, target, name, tool, account_server) = match &input {
        ViewerInput::Launch(launch) => (
            &launch.profile,
            &launch.target,
            &launch.target_name,
            launch.tool,
            Some(launch.account.server.as_str()),
        ),
        ViewerInput::Authorized(viewer) => (
            &viewer.profile,
            &viewer.grant.target,
            &viewer.target_name,
            viewer.tool,
            viewer.account.as_ref().map(|account| account.server.as_str()),
        ),
    };
    if !valid_id(target) {
        bail!("invalid MeetDesk viewer target");
    }
    configure(profile, true, account_server)?;

    VIEWER_NAME
        .set(name.clone())
        .map_err(|_| anyhow!("duplicate viewer"))?;
    #[cfg(any(target_os = "macos", target_os = "linux", windows))]
    {
        let relay = profile.network.force_relay;
        let start_menu = match &input {
            ViewerInput::Launch(launch) => launch.start_menu.clone(),
            _ => None,
        };
        if let ViewerInput::Launch(launch) = &input {
            if let Some(operation) = launch.power {
                if tool != Mode::Control || start_menu.is_some() {
                    bail!("invalid power session");
                }
                let target = target.clone();
                std::thread::spawn(move || install_viewer(input));
                return crate::meetdesk_qt_session::run_power(target, relay, operation);
            }
        }
        let controller = profile.id.clone();
        let target = target.clone();
        let name = name.clone();
        std::thread::spawn(move || install_viewer(input));
        let run_session = move || crate::meetdesk_qt_session::run(controller, target, name, tool, relay, start_menu);
        #[cfg(target_os = "macos")]
        if tool == Mode::Control {
            return run_with_main_queue(run_session, false);
        }
        return run_session();
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
    {
        load_sciter()?;
        if tool == Mode::Files {
            crate::meetdesk_file_locations::prefetch_local();
        }
        let option = match tool {
            Mode::Files => "--file-transfer",
            Mode::Tunnel => "--port-forward",
            Mode::Terminal => bail!("远程终端需要 MeetDesk Qt 客户端"),
            Mode::Control | Mode::View => "--connect",
        };
        let mut arguments = vec![option.to_owned(), target.clone(), String::new()];
        if profile.network.force_relay {
            arguments.push("--relay".into());
        }
        std::thread::spawn(move || install_viewer(input));
        crate::ui::start(&mut arguments);
        crate::meetdesk_moonlight::shutdown();
        Ok(())
    }
}

fn install_viewer(input: ViewerInput) {
    #[cfg(any(target_os = "macos", target_os = "linux", windows))]
    let accepts_activation =
        matches!(&input, ViewerInput::Launch(launch) if launch.tool == Mode::Control && launch.power.is_none());
    let viewer = match input {
        ViewerInput::Launch(launch) => read_settings::<Result<Grant, String>>()
            .map_err(|error| error.to_string())
            .and_then(|result| result)
            .and_then(|grant| {
                if grant.target != launch.target || grant.mode != launch.tool {
                    return Err("invalid MeetDesk session grant".into());
                }
                Ok(NativeViewer {
                    profile: launch.profile,
                    grant,
                    tool: launch.tool,
                    target_name: launch.target_name,
                    account: Some(launch.account),
                })
            }),
        ViewerInput::Authorized(viewer) => Ok(viewer),
    }
    .and_then(|viewer| {
        if viewer.grant.controller != viewer.profile.id {
            return Err("invalid MeetDesk viewer grant".into());
        }
        Ok(viewer)
    });
    let _ = VIEWER.set(viewer);
    VIEWER_READY.notify_waiters();
    #[cfg(any(target_os = "macos", target_os = "linux", windows))]
    if accepts_activation {
        for line in io::stdin().lock().lines().map_while(Result::ok) {
            if line == "activate" {
                crate::meetdesk_qt_session::activate(None);
            } else if let Some(id) = line.strip_prefix("app:") {
                crate::meetdesk_qt_session::activate(Some(id));
            }
        }
        shutdown_after_parent_exit();
        return;
    }
    quit_on_parent_exit();
}

#[derive(Clone, Default)]
struct HeadlessCmHandler;

impl crate::ui_cm_interface::InvokeUiCM for HeadlessCmHandler {
    fn add_connection(&self, _client: &crate::ui_cm_interface::Client) {}
    fn remove_connection(&self, _id: i32, _close: bool) {}
    fn new_message(&self, _id: i32, _text: String) {}
    fn change_theme(&self, _dark: String) {}
    fn change_language(&self) {}
    fn show_elevation(&self, _show: bool) {}
    fn update_voice_call_state(&self, _client: &crate::ui_cm_interface::Client) {}
    fn file_transfer_log(&self, _action: &str, _log: &str) {}
}

fn exit_with_parent() {
    #[cfg(target_os = "linux")]
    if !headless() {
        use std::os::{fd::AsFd, unix::fs::FileTypeExt};
        // Only the desktop core supplies a duplex socket. Plain stdin pipes
        // (including older launchers) still use the EOF watcher below.
        if let Ok(fd) = io::stdin().as_fd().try_clone_to_owned() {
            let mut reply = std::fs::File::from(fd);
            if reply.metadata().is_ok_and(|m| m.file_type().is_socket()) {
                std::thread::spawn(move || {
                    // Keep reading the same buffered stdin as read_settings().
                    for line in io::stdin().lock().lines().map_while(Result::ok) {
                        let Ok((id, direction)) =
                            serde_json::from_str::<(u64, Option<crate::server::Direction>)>(&line)
                        else { break };
                        let result = crate::server::display_direction_request(direction);
                        if serde_json::to_writer(&mut reply, &(id, result)).is_err()
                            || reply.write_all(b"\n").is_err()
                        {
                            break;
                        }
                    }
                    shutdown_after_parent_exit();
                });
                return;
            }
        }
    }
    std::thread::spawn(quit_on_parent_exit);
}

fn quit_on_parent_exit() {
    let mut unused = String::new();
    let _ = io::stdin().lock().read_line(&mut unused);
    shutdown_after_parent_exit();
}

fn shutdown_after_parent_exit() {
    crate::meetdesk_moonlight::shutdown();
    stop_helpers();
    std::process::exit(0);
}

pub(crate) fn viewer_target_name() -> &'static str {
    VIEWER_NAME.get().map_or("", String::as_str)
}

pub(crate) fn can_use_moonlight() -> bool {
    viewer()
        .is_some_and(|viewer| viewer.grant.mode == viewer.tool && viewer.tool.supports_desktop_video())
}

fn stop_helpers() {
    #[cfg(target_os = "linux")]
    crate::server::shutdown_wireless_output();
    if let Ok(mut children) = crate::CHILD_PROCESS.lock() {
        for mut child in children.drain(..) {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

pub(crate) fn quiet_sciter_debug_output() {
    // The pinned Sciter binding treats the console callback's sized UTF-16 buffer
    // as NUL-terminated. Handle the explicit UTF-16 length safely and log errors.
    extern "system" fn log_sciter<P, S, L: std::fmt::Debug>(
        _param: P,
        _subsystem: S,
        severity: L,
        text: *const u16,
        length: u32,
    ) {
        if text.is_null() || length == 0 {
            return;
        }
        let sev = format!("{severity:?}");
        if sev.contains("ERROR") || sev.contains("WARNING") {
            let slice = unsafe { std::slice::from_raw_parts(text, length as usize) };
            let msg = String::from_utf16_lossy(slice);
            eprintln!("[sciter {sev}] {}", msg.trim_end());
        }
    }
    (sciter::SciterAPI().SciterSetupDebugOutput)(0 as _, 0 as _, log_sciter);
}

#[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
fn load_sciter() -> ResultType<()> {
    use std::path::PathBuf;
    let filename = if cfg!(windows) {
        "sciter.dll"
    } else if cfg!(target_os = "macos") {
        "libsciter.dylib"
    } else {
        "libsciter-gtk.so"
    };
    let executable = std::env::current_exe()?;
    let path = std::env::var_os("MEETDESK_SCITER")
        .map(PathBuf::from)
        .or_else(|| executable.parent().map(|p| p.join(filename)))
        .context("missing Sciter runtime path")?;
    let name = path.to_str().context("invalid Sciter runtime path")?;
    sciter::set_library(name).map_err(|err| anyhow!("Sciter runtime {name}: {err:?}"))?;
    Ok(())
}

pub(crate) fn spawn_viewer_tool(tool: Mode) -> ResultType<bool> {
    let Some(viewer) = viewer() else {
        return Ok(false);
    };
    if viewer.grant.mode != Mode::Control {
        return Ok(true);
    }
    let mut child_settings = serde_json::to_value(viewer)?;
    child_settings["tool"] = serde_json::to_value(tool)?;
    let mut child = Command::new(std::env::current_exe()?)
        .arg("viewer")
        .stdin(Stdio::piped())
        .spawn()?;
    let mut input = child.stdin.take().context("missing native viewer pipe")?;
    serde_json::to_writer(&mut input, &child_settings)?;
    input.write_all(b"\n")?;
    std::thread::spawn(move || {
        let _keep_parent_pipe = input;
        let _ = child.wait();
    });
    Ok(true)
}

pub(crate) fn account_client(profile: &NativeProfile, server: &str) -> ResultType<reqwest::Client> {
    crate::account_http::build(server, profile.route.proxy.as_deref(), profile.route.interface.as_deref(),
        profile.route.lan_address, profile.ca.as_deref(), Duration::from_secs(3))
}

async fn presence(settings: NativeHost) -> ResultType<()> {
    let client = account_client(&settings.profile, &settings.server)?;
    let mut paths = crate::meetdesk_paths::HostPaths::default();
    let mut timer = tokio::time::interval(Duration::from_secs(1));
    let mut earliest = tokio::time::Instant::now();
    loop {
        GRANT_REFRESH.next_pulse(&mut timer, &mut earliest).await;
        let signaling_online = Config::get_id() == settings.profile.id
            && Config::get_key_confirmed()
            && config::get_online_state() > 0;
        let result = client
            .post(format!("{}/v1/pulse", settings.server))
            .bearer_auth(&settings.token)
            .json(&Pulse {
                signaling_online,
                direct: (!settings.profile.network.force_relay)
                    .then(|| paths.offer(settings.profile.network.enable_ipv6))
                    .flatten(),
            })
            .send()
            .await;
        let available = match result {
            Ok(response) if response.status() == reqwest::StatusCode::UNAUTHORIZED => return Ok(()),
            Ok(response) if response.status().is_success() => {
                response.json::<Presence>().await.ok()
            }
            _ => None,
        };
        // The broker only accepts sharing after an online pulse. A later
        // heartbeat must confirm it before we accept any session grants.
        if headless() && signaling_online && available.as_ref().is_some_and(|p| !p.sharing) {
            client.put(format!("{}/v1/sharing", settings.server))
                .bearer_auth(&settings.token)
                .json(&serde_json::json!({"enabled": true}))
                .send().await?.error_for_status()?;
        }
        if let Ok(mut state) = GRANTS.write() {
            *state = available.as_ref().filter(|p| p.sharing).map(|presence| {
                let grants = presence
                    .grants
                    .iter()
                    .filter(|grant| grant.target == settings.profile.id
                        && (!headless() || grant.mode.supports_headless()))
                    .cloned()
                    .collect();
                (Instant::now(), grants)
            });
        }
        GRANT_REFRESH.published();
        let network = &settings.profile.network;
        paths.update(available.as_ref().filter(|_| !network.force_relay), network.enable_ipv6);
        paths.update_ice(&client, &settings, available.as_ref());
    }
}

pub(crate) const DISPLAY_PENDING: u8 = 4;
pub(crate) static DISPLAY_HANDOFF: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
pub(crate) static DISPLAY_LEASES: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0);

pub(crate) fn can_upgrade_display() -> bool {
    use std::sync::atomic::Ordering::Acquire;
    let flags = DISPLAY_LEASES.load(Acquire);
    flags == 0 || (flags & DISPLAY_PENDING == 0 && DISPLAY_HANDOFF.load(Acquire))
}

#[cfg(windows)]
pub(crate) async fn start_menu(request: String) -> String {
    let executable = std::path::PathBuf::from(std::env::var_os("SystemRoot").unwrap_or_default())
        .join(r"System32\WindowsPowerShell\v1.0\powershell.exe");
    let mut command = tokio::process::Command::new(executable);
    command.args(["-NoLogo", "-NoProfile", "-NonInteractive", "-Command",
            include_str!("meetdesk_start_menu.ps1")])
        .creation_flags(0x08000000)
        .env("MEETDESK_START_MENU", request)
        .kill_on_drop(true);
    if let Ok(Ok(result)) = tokio::time::timeout(Duration::from_secs(15), command.output()).await {
        if result.status.success() && result.stdout.len() <= 2 * 1024 * 1024 {
            if let Ok(reply) = String::from_utf8(result.stdout) {
                return reply;
            }
        }
    }
    r#"{"error":"无法读取或启动该 Windows 应用"}"#.into()
}
