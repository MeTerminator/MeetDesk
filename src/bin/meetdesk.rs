#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]

use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::Arc,
    time::Duration,
};

#[cfg(any(windows, test))]
#[path = "meetdesk/elevation.rs"]
mod elevation;

#[path = "meetdesk/credentials.rs"]
mod credentials;

#[path = "../account_http.rs"]
mod account_http;

use anyhow::{anyhow, bail, Context, Result};
use credentials::{Credentials, LoginIdentity, SavedLogin};
use meetdesk::{protocol::*, random_key};
use reqwest::{Client, Method, Url};
use tokio::{
    process::{Child, ChildStdin},
    sync::Mutex,
};

#[cfg(any(target_os = "macos", target_os = "linux", windows))]
use {std::collections::HashMap, tokio::sync::mpsc};

#[cfg(any(target_os = "macos", target_os = "linux", windows))]
type ControlWindows = HashMap<(String, String), mpsc::Sender<String>>;

#[derive(Clone)]
struct SignedIn {
    username: String,
    server: String,
    welcome: Welcome,
    client: Client,
    route: ConnectionRoute,
}

#[derive(Clone, Copy, Default, PartialEq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
enum SharingIntent {
    #[default]
    FollowServer,
    Restore,
    Disabling,
}

struct Host {
    login: Login,
    account: SignedIn,
    engine: Option<(Child, ChildStdin)>,
    sharing_intent: SharingIntent,
}

impl Host {
    async fn stop_engine(&mut self) {
        // Closing the private pipe also shuts down the capture helpers.
        let Some((mut child, input)) = self.engine.take() else { return };
        drop(input);
        if tokio::time::timeout(Duration::from_secs(2), child.wait()).await.is_err() {
            let _ = child.kill().await;
        }
    }
}

struct Panel {
    data_dir: PathBuf,
    install: String,
    hostname: String,
    engine: PathBuf,
    ca: Option<String>,
    host: Mutex<Option<Host>>,
    credentials: Credentials,
    saved_login: Mutex<Option<SavedLogin>>,
    #[cfg(any(target_os = "macos", target_os = "linux", windows))]
    control_windows: Mutex<ControlWindows>,
    #[cfg(windows)]
    portable_data: Option<PathBuf>,
}

fn main() -> Result<()> {
    #[cfg(windows)]
    unsafe {
        use windows_sys::Win32::System::Threading::{
            GetCurrentProcess, SetPriorityClass, SetProcessShutdownParameters,
            ABOVE_NORMAL_PRIORITY_CLASS,
        };
        SetPriorityClass(GetCurrentProcess(), ABOVE_NORMAL_PRIORITY_CLASS);
        SetProcessShutdownParameters(0x100, 0);
    }
    let mut flags = std::env::args_os().skip(1);
    #[cfg(windows)]
    let mut portable = std::env::current_exe()?
        .with_file_name("portable.dat")
        .is_file();
    #[cfg(windows)]
    let mut previous_process = None;
    let mut data = None;
    let mut engine = None;
    let mut ca = None;

    while let Some(flag) = flags.next() {
        match flag.to_str() {
            Some("--data-dir") => data = Some(PathBuf::from(flags.next().context("缺少数据目录")?)),
            Some("--engine") => {
                engine = Some(PathBuf::from(flags.next().context("缺少原生引擎路径")?))
            }
            Some("--ca") => ca = Some(PathBuf::from(flags.next().context("缺少 CA 文件")?)),
            Some("--moonlight" | "--sunshine") => bail!("请从 MeetDesk 的设备列表发起远程连接"),
            #[cfg(windows)]
            Some("--portable") => portable = true,
            #[cfg(windows)]
            Some("--wait-for-process") => {
                previous_process = Some(
                    flags
                        .next()
                        .context("缺少旧进程 ID")?
                        .to_str()
                        .context("无效的旧进程 ID")?
                        .parse()?,
                );
            }
            _ => bail!("用法：meetdesk [--data-dir DIR] [--engine PATH] [--ca PEM]"),
        }
    }
    #[cfg(windows)]
    if let Some(pid) = previous_process {
        elevation::wait_for_previous(pid)?;
    }
    let data = match data {
        Some(path) => std::path::absolute(path)?,
        None => default_data_dir(
            #[cfg(windows)]
            portable,
        )?,
    };
    let ca = ca.map(|path| -> Result<String> {
        Ok(path.canonicalize()?.to_str().context("无法读取 CA 路径")?.to_owned())
    }).transpose()?;
    let current = std::env::current_exe()?;
    let engine = engine.unwrap_or_else(|| {
        #[cfg(windows)]
        {
            let packaged = current.with_file_name("meetdesk-rustdesk.exe");
            let staged = current.with_file_name("meetdesk-native.exe");
            if !packaged.is_file() && staged.is_file() {
                return staged;
            }
            packaged
        }
        #[cfg(not(windows))]
        current.with_file_name("meetdesk-native")
    });
    let install = install_key(&data)?;
    let credentials = Credentials::new(&data, &install);
    let saved_login = credentials.load().ok().flatten();
    let panel = Arc::new(Panel {
        data_dir: data.clone(),
        install,
        hostname: hostname(),
        engine,
        ca,
        host: Mutex::new(None),
        credentials,
        saved_login: Mutex::new(saved_login),
        #[cfg(any(target_os = "macos", target_os = "linux", windows))]
        control_windows: Mutex::default(),
        #[cfg(windows)]
        portable_data: portable.then(|| data.clone()),
    });
    let runtime = tokio::runtime::Runtime::new()?;
    #[cfg(any(target_os = "macos", target_os = "linux", windows))]
    let result = runtime.block_on(bridge::run(&panel, &data));
    #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
    let result = ui::run(panel.clone(), runtime.handle().clone(), data);
    runtime.block_on(panel.logout());
    result
}

fn default_data_dir(#[cfg(windows)] portable: bool) -> Result<PathBuf> {
    #[cfg(windows)]
    if portable {
        return Ok(std::env::current_exe()?.with_file_name("data"));
    }
    Ok(directories_next::BaseDirs::new()
        .context("找不到本机配置目录")?
        .config_dir()
        .join("MeetDesk"))
}

fn install_key(dir: &Path) -> Result<String> {
    fs::create_dir_all(dir)?;
    let path = dir.join("device-key");
    match fs::read_to_string(&path) {
        Ok(value) => Ok(value),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            let id = random_key()?;
            let mut file = tempfile::NamedTempFile::new_in(dir)?;
            file.write_all(id.as_bytes())?;
            file.as_file().sync_all()?;
            match file.persist_noclobber(&path) {
                Ok(_) => Ok(id),
                Err(error) if error.error.kind() == std::io::ErrorKind::AlreadyExists => {
                    Ok(fs::read_to_string(path)?)
                }
                Err(error) => Err(error.into()),
            }
        }
        Err(err) => Err(err.into()),
    }
}

fn hostname() -> String {
    let mut command = Command::new("hostname");
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;
        command.creation_flags(CREATE_NO_WINDOW);
    }
    command
        .output()
        .ok()
        .filter(|result| result.status.success())
        .map(|r| {
            String::from_utf8_lossy(&r.stdout)
                .trim()
                .chars()
                .filter(|c| !c.is_control())
                .take(64)
                .collect::<String>()
        })
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| std::env::consts::OS.to_owned())
}

fn url(input: &str) -> Result<String> {
    let input = input.trim();
    let address = if input.contains("://") {
        input.to_owned()
    } else {
        format!("https://{input}")
    };
    let parsed = Url::parse(&address)?;
    if !matches!(parsed.scheme(), "http" | "https")
        || parsed.host().is_none()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.query().is_some()
        || parsed.fragment().is_some()
        || parsed.path() != "/"
    {
        bail!("请输入自托管服务的 HTTP 或 HTTPS 地址");
    }
    Ok(parsed.as_str().trim_end_matches('/').into())
}

fn temporarily_unavailable(status: reqwest::StatusCode) -> bool {
    status.is_server_error()
        || matches!(status, reqwest::StatusCode::TOO_MANY_REQUESTS | reqwest::StatusCode::REQUEST_TIMEOUT)
}

impl Panel {
    async fn account(&self) -> Option<SignedIn> {
        self.host.lock().await.as_ref().map(|h| h.account.clone())
    }

    fn profile(&self, welcome: &Welcome, route: &ConnectionRoute) -> NativeProfile {
        let mut network = welcome.transport.clone();
        network.force_relay |= route.proxy.is_some();
        NativeProfile {
            id: peer_id(&welcome.device_id),
            network,
            route: route.clone(),
            ca: self.ca.clone(),
        }
    }

    async fn login(
        &self,
        server: &str,
        username: String,
        password: String,
        remember: bool,
        route: ConnectionRoute,
    ) -> Result<()> {
        let server = url(server)?;
        let mut active = self.host.lock().await;
        if active.is_some() {
            bail!("设备已登录");
        }
        if !self.engine.is_file() {
            bail!("找不到 RustDesk 会话引擎：{}", self.engine.display());
        }
        let mut saved = self.saved_login.lock().await;
        let password = if password.is_empty() {
            saved
                .as_ref()
                .filter(|login| {
                    login.identity.server == server && login.identity.username == username
                })
                .context("请输入密码")?
                .password
                .clone()
        } else {
            password
        };
        let client = self.account_client(&server, &route)?;
        let login = Login {
            username: username.clone(),
            password: password.clone(),
            install_key: self.install.clone(),
            name: self.hostname.clone(),
            platform: std::env::consts::OS.into(),
            arch: std::env::consts::ARCH.into(),
        };
        let response = send_login(&client, &server, &login, &route).await?;
        if temporarily_unavailable(response.status()) {
            response.error_for_status_ref().context("账号服务暂时不可用")?;
        }
        let welcome = read_welcome(response).await?;
        let account = SignedIn {
            username: username.clone(),
            server: server.clone(),
            welcome,
            client,
            route,
        };
        // The first Windows pulse can restore a saved server preference.
        // Never send that pulse ahead of an outstanding local revocation.
        let pending = self.revocation_path(&account).try_exists()
            .context("无法检查本机待确认的关闭访问请求")?;
        let (engine, sharing_intent) = if pending {
            (None, SharingIntent::Disabling)
        } else {
            (Some(self.spawn_host(&account).await?), SharingIntent::FollowServer)
        };
        *active = Some(Host {
            login,
            account,
            engine,
            sharing_intent,
        });
        if remember {
            let login = SavedLogin {
                identity: LoginIdentity { server, username },
                password,
            };
            // Automatic login reuses the credential we already loaded from the vault.
            if saved.as_ref() != Some(&login) {
                self.credentials.save(&login)
                    .map_err(|error| anyhow::anyhow!("已登录，但无法保存登录凭据：{error}"))?;
                *saved = Some(login);
            }
        } else if cfg!(target_os = "macos") || saved.is_some() {
            self.credentials.forget().context("无法移除已保存的登录凭据")?;
            *saved = None;
        }
        Ok(())
    }

    fn account_client(&self, server: &str, route: &ConnectionRoute) -> Result<Client> {
        account_http::build(
            server,
            route.proxy.as_deref(),
            route.interface.as_deref(),
            route.lan_address,
            self.ca.as_deref(),
            Duration::from_secs(5),
        )
    }

    async fn spawn_host(&self, account: &SignedIn) -> Result<(Child, ChildStdin)> {
        self.spawn(
            "host",
            &NativeHost {
                profile: self.profile(&account.welcome, &account.route),
                server: account.server.clone(),
                token: account.welcome.token.clone(),
            },
        ).await
    }

    async fn spawn(
        &self,
        role: &str,
        value: &impl serde::Serialize,
    ) -> Result<(Child, ChildStdin)> {
        use tokio::io::AsyncWriteExt;
        let mut command = tokio::process::Command::new(&self.engine);
        #[cfg(windows)]
        {
            if let Some(data) = &self.portable_data {
                command
                    .env("MEETDESK_PORTABLE_DATA", data)
                    .env("MEETDESK_MOONLIGHT_DATA", data.join("Moonlight"));
            }
        }
        #[cfg(any(target_os = "macos", target_os = "linux", windows))]
        {
            let executable = std::env::current_exe()?.with_file_name(if cfg!(windows) {
                "MeetDesk.exe"
            } else if cfg!(target_os = "macos") {
                "MeetDesk"
            } else {
                "meetdesk"
            });
            command.env("MEETDESK_QT_FRONTEND", executable);
            // Keep the desktop protocol pipes private to the core. RustDesk can
            // start helper processes whose lifetime extends beyond its own.
            command.stdout(Stdio::null()).stderr(Stdio::null());
        }
        let mut child = command
            .arg(role)
            .stdin(Stdio::piped())
            // Viewers close their Moonlight child when this process drops the pipe.
            .kill_on_drop(role != "viewer")
            .spawn()?;
        let mut input = child.stdin.take().context("启动通道不可用")?;
        let mut encoded = serde_json::to_vec(value)?;
        encoded.push(b'\n');
        input.write_all(&encoded).await?;
        Ok((child, input))
    }

    fn api(&self, user: &SignedIn, method: Method, path: &str) -> reqwest::RequestBuilder {
        user.client
            .request(method, format!("{}/v1/{path}", user.server))
            .bearer_auth(&user.welcome.token)
    }

    async fn logout(&self) {
        if let Some(mut host) = self.host.lock().await.take() {
            let logout = self.api(&host.account, Method::POST, "logout");
            let _ = tokio::join!(
                logout.send(),
                host.stop_engine(),
            );
        }
    }

    async fn launch(
        self: &Arc<Self>,
        user: SignedIn,
        target: String,
        target_name: String,
        mode: Mode,
        start_menu: Option<String>,
    ) -> Result<()> {
        #[cfg(any(target_os = "macos", target_os = "linux", windows))]
        if mode == Mode::Control && !start_menu.as_deref().is_some_and(|app| app.starts_with("list:")) {
            let key = (user.welcome.device_id.clone(), target.clone());
            let mut windows = self.control_windows.lock().await;
            windows.retain(|_, sender| !sender.is_closed());
            if let Some(sender) = windows.get(&key) {
                let command = start_menu.as_ref().map(|id| format!("app:{id}")).unwrap_or_else(|| "activate".into());
                if sender.send(command).await.is_ok() {
                    return Ok(());
                }
            }
            let (sender, receiver) = mpsc::channel(1);
            self.start_viewer(user, target, target_name, mode, None, start_menu, Some(receiver))
                .await?;
            windows.insert(key, sender);
            return Ok(());
        }
        self.start_viewer(
            user,
            target,
            target_name,
            mode,
            None,
            start_menu,
            #[cfg(any(target_os = "macos", target_os = "linux", windows))]
            None,
        )
        .await
    }

    // Only called after a broker interruption followed by a missing lease.
    // None means the network or device presence is not ready for a new grant yet.
    async fn recover_desktop(&self, user: &SignedIn, request: &Start) -> Result<Option<Grant>> {
        if !self.account().await.is_some_and(|a| a.welcome.token == user.welcome.token) {
            bail!("登录状态已改变");
        }
        let Ok(response) = self.api(user, Method::POST, "sessions").json(request).send().await else {
            return Ok(None);
        };
        if temporarily_unavailable(response.status()) {
            return Ok(None);
        }
        if response.status() != reqwest::StatusCode::CONFLICT {
            return Ok(Some(response.error_for_status()?.json().await?));
        }
        if controller_offline(&response) {
            return Ok(None);
        }

        // A conflict can also mean disabled sharing or an existing session.
        // Wait for missing presence only, never take over another session.
        let Ok(response) = self.api(user, Method::GET, "devices").send().await else {
            return Ok(None);
        };
        if temporarily_unavailable(response.status()) {
            return Ok(None);
        }
        let devices = response.error_for_status()?.json::<Vec<Device>>().await?;
        let peer = devices.iter().find(|d| d.id == request.target).context("设备已移除")?;
        let local = devices.iter().find(|d| d.id == user.welcome.device_id).context("本机已移除")?;
        if !peer.online || (peer.sharing && !local.online) {
            return Ok(None);
        }
        bail!("未开启访问或已有会话")
    }

    // Login can expose remote devices before the controller's first signaling
    // pulse. Wait only for that transition, never for a busy or unshared peer.
    async fn controller_came_online(
        &self, user: &SignedIn, target: &str, rejected_offline: bool,
    ) -> Result<bool> {
        // A cold host may need a seven-second registration cooldown and
        // another pulse. Keep legacy, unclassified conflicts on the short path.
        let checks = if rejected_offline { 8 } else { 2 };
        for delay in [0, 200, 400, 800].into_iter().chain(std::iter::repeat(1000).take(checks)) {
            if delay != 0 {
                tokio::time::sleep(Duration::from_millis(delay)).await;
            }
            let devices = self.api(user, Method::GET, "devices").send().await?
                .error_for_status()?.json::<Vec<Device>>().await?;
            if !devices.iter().any(|d| d.id == target && d.online && d.sharing) {
                return Ok(false);
            }
            let local = devices.iter().find(|d| d.id == user.welcome.device_id)
                .context("本机已移除")?;
            if local.online {
                // Older brokers do not identify the cause of a conflict. For
                // those, require an offline observation in a previous poll.
                return Ok(rejected_offline || delay != 0);
            }
        }
        Ok(false)
    }

    async fn start_viewer(
        self: &Arc<Self>,
        user: SignedIn,
        target: String,
        target_name: String,
        mode: Mode,
        power: Option<PowerOperation>,
        start_menu: Option<String>,
        #[cfg(any(target_os = "macos", target_os = "linux", windows))] mut focus: Option<mpsc::Receiver<String>>,
    ) -> Result<()> {
        use tokio::io::AsyncWriteExt;

        let target_peer = target.get(..23).context("无效的设备编号")?;
        let launch = NativeViewerLaunch {
            power,
            start_menu,
            profile: self.profile(&user.welcome, &user.route),
            target: format!("m{target_peer}"),
            target_name,
            tool: mode,
            account: NativeAccount {
                server: user.server.clone(),
                token: user.welcome.token.clone(),
            },
        };
        let (mut child, mut input) = self.spawn("viewer", &launch).await?;
        let request = Start { target, mode };
        let desktop = mode.supports_desktop_video() && power.is_none()
            && !launch.start_menu.as_deref().is_some_and(|s| s.starts_with("list:"));
        let grant: Result<Grant> = async {
            let start = || self.api(&user, Method::POST, "sessions").json(&request).send();
            let mut response = start().await?;
            if desktop && response.status() == reqwest::StatusCode::CONFLICT {
                let offline = controller_offline(&response);
                let deadline = Duration::from_secs(if offline { 10 } else { 5 });
                let online = tokio::select! {
                    _ = child.wait() => bail!("远控窗口已关闭"),
                    result = tokio::time::timeout(deadline,
                        self.controller_came_online(&user, &request.target, offline)
                    ) => matches!(result, Ok(Ok(true))),
                };
                if online && matches!(child.try_wait(), Ok(None)) {
                    response = start().await?;
                }
            }
            Ok(checked(response).await?.json().await?)
        }
        .await;
        let mut path = grant
            .as_ref()
            .ok()
            .map(|grant| format!("sessions/{}", grant.id));
        if (mode == Mode::Tunnel || power.is_some()) && grant.is_err() {
            return grant.map(|_| ());
        }
        let reply = grant.map_err(|error| error.to_string());
        let mut encoded = serde_json::to_vec(&reply)?;
        encoded.push(b'\n');
        if let Err(error) = input.write_all(&encoded).await {
            if let Some(path) = &path {
                let _ = self.api(&user, Method::DELETE, path).send().await;
            }
            return Err(error.into());
        }
        if power.is_some() {
            // The viewer exits successfully only after the encrypted send completes.
            let result = tokio::time::timeout(Duration::from_secs(15), child.wait()).await;
            if result.is_err() {
                let _ = child.kill().await;
            }
            drop(input);
            if let Some(path) = path {
                let _ = self.api(&user, Method::DELETE, &path).send().await;
            }
            let status = result.context("等待发送结果超时，请检查设备状态")??;
            if !status.success() {
                bail!("发送失败，请检查远端连接及电源操作权限");
            }
            return Ok(());
        }
        let panel = self.clone();
        tokio::spawn(async move {
            let mut timer = tokio::time::interval(Duration::from_secs(2));
            timer.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            let mut interrupted = false;
            let mut host_interrupted = false;
            loop {
                tokio::select! {
                    _ = child.wait() => break,
                    Some(command) = async {
                        #[cfg(any(target_os = "macos", target_os = "linux", windows))]
                        if let Some(receiver) = &mut focus {
                            return receiver.recv().await;
                        }
                        std::future::pending::<Option<String>>().await
                    } => {
                        if input.write_all(format!("{command}\n").as_bytes()).await.is_err() {
                            break;
                        }
                    }
                    Some(current) = async { timer.tick().await; path.as_deref() }, if path.is_some() => {
                        match panel.api(&user, Method::GET, current).send().await {
                            Ok(r) if r.status().is_success() => {
                                if interrupted && input.write_all(b"grantResumed\n").await.is_err() {
                                    break;
                                }
                                interrupted = false;
                                continue;
                            }
                            result if desktop && result.as_ref().map_or(true, |r| temporarily_unavailable(r.status())) => {
                                if !interrupted && input.write_all(b"grantPending\n").await.is_err() {
                                    break;
                                }
                                interrupted = true;
                                continue;
                            }
                            Ok(r) if desktop && r.status() == reqwest::StatusCode::NOT_FOUND => {
                                match r.headers().get(HOST_INTERRUPTED_HEADER).map(|v| v.as_bytes()) {
                                    Some(reason @ (b"waiting" | b"ready")) => {
                                        if !interrupted && input.write_all(b"grantPending\n").await.is_err() {
                                            break;
                                        }
                                        interrupted = true;
                                        host_interrupted = true;
                                        if reason == b"waiting" { continue; }
                                    }
                                    // Once the broker identified an interrupted host, a
                                    // subsequent plain 404 means that recovery was revoked.
                                    None if interrupted && !host_interrupted => {}
                                    _ => break,
                                }
                            }
                            _ => break,
                        }
                        // A long outage can expire both presence and the session.
                        // Require a fresh broker grant, including its sharing checks.
                        if !matches!(child.try_wait(), Ok(None)) {
                            break;
                        }
                        let grant = match panel.recover_desktop(&user, &request).await {
                            Ok(Some(grant)) => grant,
                            Ok(None) => continue,
                            Err(_) => break,
                        };
                        path = Some(format!("sessions/{}", grant.id));
                        // Keep the viewer, its Qt window and the selected video engine.
                        // Credentials travel only on the original private launch pipe.
                        let Ok(encoded) = serde_json::to_string(&grant) else { break };
                        if input.write_all(format!("grant:{encoded}\n").as_bytes()).await.is_err() {
                            break;
                        }
                        interrupted = false;
                        host_interrupted = false;
                    }
                }
            }
            drop(input);
            if tokio::time::timeout(Duration::from_secs(2), child.wait())
                .await
                .is_err()
            {
                let _ = child.kill().await;
            }
            if let Some(path) = path {
                let _ = panel.api(&user, Method::DELETE, &path).send().await;
            }
            #[cfg(any(target_os = "macos", target_os = "linux", windows))]
            drop(focus);
        });
        Ok(())
    }
}

async fn send_login(
    client: &Client,
    server: &str,
    login: &Login,
    route: &ConnectionRoute,
) -> Result<reqwest::Response> {
    let endpoint = format!("{server}/v1/login");
    let macos_lan = cfg!(target_os = "macos") && route.proxy.is_none() && route.interface.is_some();
    let mut retry_delays = [250, 750, 1500].into_iter();
    loop {
        match client.post(&endpoint).json(login).send().await {
            Ok(response) => return Ok(response),
            Err(error) if macos_lan && error.is_connect() && is_host_unreachable(&error) => {
                // macOS can reject the first SYN while applying Local Network permission.
                // Retry only if the connection failed before the login request could be sent.
                let Some(delay) = retry_delays.next() else {
                    return Err(error).context(
                        "无法直连局域网服务器。请在「系统设置 → 隐私与安全性 → 本地网络」中确认已允许 MeetDesk，然后重试。",
                    );
                };
                tokio::time::sleep(Duration::from_millis(delay)).await;
            }
            Err(error) => return Err(error.into()),
        }
    }
}

fn is_host_unreachable(error: &(dyn std::error::Error + 'static)) -> bool {
    std::iter::successors(Some(error), |error| error.source()).any(|cause| {
        cause
            .downcast_ref::<std::io::Error>()
            .is_some_and(|error| error.kind() == std::io::ErrorKind::HostUnreachable)
    })
}

#[cfg(all(test, target_os = "macos"))]
#[test]
fn recognizes_macos_host_unreachable_inside_connection_error() {
    let blocked = anyhow::Error::new(std::io::Error::from_raw_os_error(65)).context("connect");
    assert!(is_host_unreachable(blocked.as_ref()));
    let refused = std::io::Error::from(std::io::ErrorKind::ConnectionRefused);
    assert!(!is_host_unreachable(&refused));
}

async fn read_welcome(response: reqwest::Response) -> Result<Welcome> {
    let welcome: Welcome = checked(response).await?.json().await?;
    if welcome.device_id.len() != 64
        || !welcome
            .device_id
            .bytes()
            .all(|byte| byte.is_ascii_hexdigit())
    {
        bail!("服务器返回无效设备身份");
    }
    Ok(welcome)
}

fn controller_offline(response: &reqwest::Response) -> bool {
    response.headers().get(CONTROLLER_OFFLINE_HEADER).is_some_and(|value| value == "1")
}

async fn checked(response: reqwest::Response) -> Result<reqwest::Response> {
    if response.status().is_success() {
        return Ok(response);
    }
    let status = response.status();
    let detail = response
        .text()
        .await
        .unwrap_or_default()
        .chars()
        .take(180)
        .collect::<String>();
    if detail.is_empty() {
        bail!("服务器请求失败 {status}");
    }
    Err(anyhow!(detail))
}

struct Snapshot {
    sharing_intent: SharingIntent,
    account: Option<SignedIn>,
    saved_login: Option<LoginIdentity>,
    devices: Result<Vec<Device>>,
    expired: bool,
}

enum Action {
    Login {
        route: ConnectionRoute,
        server: String,
        username: String,
        password: String,
        remember: bool,
    },
    Logout,
    Refresh,
    SetSharing(bool),
    Rename {
        device: String,
        name: String,
    },
    Remove(String),
    Launch {
        device: String,
        name: String,
        mode: Mode,
    },
}

impl Panel {
    async fn saved_identity(&self) -> Option<LoginIdentity> {
        self.saved_login
            .lock()
            .await
            .as_ref()
            .map(|login| login.identity.clone())
    }

    async fn snapshot(&self) -> Snapshot {
        self.connection_snapshot(None).await
    }

    async fn connection_snapshot(&self, reconnect: Option<(ConnectionRoute, bool)>) -> Snapshot {
        let mut active = self.host.lock().await;
        let Some(host) = active.as_mut() else {
            return Snapshot {
                sharing_intent: SharingIntent::FollowServer,
                account: None,
                saved_login: self.saved_identity().await,
                devices: Ok(Vec::new()),
                expired: false,
            };
        };
        let mut account = host.account.clone();
        if let Some((route, _)) = &reconnect {
            if let Ok(client) = self.account_client(&account.server, route) {
                account.client = client;
                account.route = route.clone();
            }
        }
        let mut credentials_rejected = false;
        let devices = async {
            let mut response = self.api(&account, Method::GET, "devices").send().await?;
            if response.status() == reqwest::StatusCode::UNAUTHORIZED {
                let login = send_login(&account.client, &account.server, &host.login, &account.route).await?;
                credentials_rejected = login.status() == reqwest::StatusCode::UNAUTHORIZED;
                let welcome = read_welcome(login).await?;
                if welcome.device_id != account.welcome.device_id {
                    bail!("服务器返回的设备身份已改变");
                }
                account.welcome = welcome;
                // Keep the renewed token even if the follow-up device request fails.
                host.account = account.clone();
                host.stop_engine().await;
                response = self.api(&account, Method::GET, "devices").send().await?;
            }
            let mut devices = checked(response).await?.json::<Vec<Device>>().await?;
            devices.retain(|d| d.id.len() == 64 && d.id.bytes().all(|b| b.is_ascii_hexdigit()));
            devices
                .sort_by_cached_key(|d| (d.id != account.welcome.device_id, d.name.to_lowercase()));
            if let Some(local) = devices.iter_mut().find(|d| d.id == account.welcome.device_id) {
                if host.sharing_intent == SharingIntent::Disabling {
                    // Even an offline device may have a saved sharing preference.
                    // Wait for the explicit revoke before restarting its engine.
                    self.revoke_sharing(&account).await?;
                    host.sharing_intent = SharingIntent::FollowServer;
                    local.sharing = false;
                }
                let restart = host.engine.as_mut().is_none_or(|(child, _)| !matches!(child.try_wait(), Ok(None)))
                    || account.route != host.account.route
                    || (reconnect.as_ref().is_some_and(|(_, wake)| *wake) && !local.online);
                if restart {
                    host.stop_engine().await;
                    host.engine = Some(self.spawn_host(&account).await?);
                }
                if local.online && !local.sharing && host.sharing_intent == SharingIntent::Restore {
                    let response = self
                        .api(&account, Method::PUT, "sharing")
                        .json(&serde_json::json!({ "enabled": true }))
                        .send()
                        .await;
                    local.sharing = response.is_ok_and(|reply| reply.status().is_success());
                }
            }
            host.account = account.clone();
            Ok(devices)
        }
        .await;
        if credentials_rejected {
            active.take();
            return Snapshot {
                sharing_intent: SharingIntent::FollowServer,
                account: None,
                saved_login: self.saved_identity().await,
                devices: Ok(Vec::new()),
                expired: true,
            };
        }
        Snapshot {
            sharing_intent: host.sharing_intent,
            account: Some(host.account.clone()),
            saved_login: None,
            devices,
            expired: false,
        }
    }

    fn revocation_path(&self, account: &SignedIn) -> PathBuf {
        use sha2::{Digest, Sha256};
        let key = Sha256::new()
            .chain_update(account.server.as_bytes())
            .chain_update([0])
            .chain_update(account.username.as_bytes())
            .chain_update([0])
            .chain_update(account.welcome.device_id.as_bytes())
            .finalize();
        self.data_dir.join(format!("pending-disable-{key:x}"))
    }

    async fn revoke_sharing(&self, account: &SignedIn) -> Result<()> {
        let response = self.api(account, Method::PUT, "sharing")
            .json(&serde_json::json!({ "enabled": false })).send().await?;
        checked(response).await?;
        match fs::remove_file(self.revocation_path(account)) {
            Ok(()) => (),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
            Err(e) => return Err(e).context("无法清除待确认的关闭访问请求"),
        }
        Ok(())
    }

    async fn set_sharing(&self, enabled: bool) -> Result<()> {
        // Serialize with logout and host replacement so a pending enable
        // cannot be applied to another login or overtake a later disable.
        let mut active = self.host.lock().await;
        let host = active.as_mut().context("请先登录")?;
        if !enabled {
            host.sharing_intent = SharingIntent::Disabling;
            // Persist before network I/O so even an interrupted PUT is retried.
            let recorded = fs::File::create_new(self.revocation_path(&host.account))
                .map(|_| ())
                .or_else(|e| match e.kind() {
                    std::io::ErrorKind::AlreadyExists => Ok(()),
                    _ => Err(e),
                });
            if self.revoke_sharing(&host.account).await.is_ok() {
                host.sharing_intent = SharingIntent::FollowServer;
            } else {
                host.stop_engine().await;
                recorded.context("无法保存关闭请求，请在确认关闭前保持登录")?;
            }
            return Ok(());
        }
        if host.sharing_intent == SharingIntent::Disabling {
            bail!("正在等待服务器确认关闭访问");
        }
        let mut delays = [200, 400, 800, 1000, 1000].into_iter();
        loop {
            let response = self.api(&host.account, Method::PUT, "sharing")
                .json(&serde_json::json!({ "enabled": enabled }))
                .send().await?;
            // Login can finish before the native host's first online pulse.
            // Only an explicit offline rejection is safe to retry.
            if response.status() == reqwest::StatusCode::CONFLICT {
                if let Some(ms) = delays.next() {
                    drop(response);
                    tokio::time::sleep(Duration::from_millis(ms)).await;
                    continue;
                }
                bail!("本机尚未连接到信令服务器，请在上线后重新开启访问");
            }
            checked(response).await?;
            host.sharing_intent = SharingIntent::Restore;
            return Ok(());
        }
    }

    async fn perform(self: &Arc<Self>, action: Action) -> Result<()> {
        let action = match action {
            Action::Refresh => return Ok(()),
            Action::SetSharing(enabled) => return self.set_sharing(enabled).await,
            Action::Login {
                server,
                username,
                password,
                remember, route,
            } => return self.login(&server, username, password, remember, route).await,
            Action::Logout => {
                self.logout().await;
                return Ok(());
            }
            action => action,
        };
        let account = self.account().await.context("请先登录")?;
        let request = match action {
            Action::Rename { device, name } => self
                .api(&account, Method::PUT, &format!("devices/{device}"))
                .json(&serde_json::json!({ "name": name })),
            Action::Remove(device) => {
                self.api(&account, Method::DELETE, &format!("devices/{device}"))
            }
            Action::Launch { device, name, mode } => {
                return self.launch(account, device, name, mode, None).await
            }
            _ => unreachable!("account actions are handled before fetching the account"),
        };
        checked(request.send().await?).await?;
        Ok(())
    }
}

#[cfg(any(target_os = "macos", target_os = "linux", windows))]
#[path = "meetdesk/bridge.rs"]
mod bridge;

#[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
#[path = "meetdesk/ui.rs"]
mod ui;
