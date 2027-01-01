#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]

use std::{path::PathBuf, process::Stdio, sync::Arc, time::Duration};

#[cfg(any(windows, test))]
#[path = "meetdesk/elevation.rs"]
mod elevation;

#[path = "meetdesk/credentials.rs"]
mod credentials;
#[path = "meetdesk/client_lock.rs"]
mod client_lock;

#[path = "../account_http.rs"]
mod account_http;

use anyhow::{bail, Context, Result};
use credentials::{Credentials, LoginIdentity, SavedLogin};
#[path = "meetdesk/account.rs"]
mod account;
use account::{checked, install_key, read_welcome, url};
use meetdesk::protocol::*;
use reqwest::{Client, Method};
use tokio::{
    process::{Child, ChildStdin},
    sync::Mutex,
};

#[cfg(any(target_os = "macos", target_os = "linux", windows))]
use {std::collections::HashMap, tokio::sync::mpsc};

#[cfg(any(target_os = "macos", target_os = "linux", windows))]
type ControlWindows = HashMap<(String, String), mpsc::Sender<String>>;

#[cfg(target_os = "linux")]
use bridge::HostInput;
#[cfg(not(target_os = "linux"))]
type HostInput = ChildStdin;

#[derive(Clone)]
struct SignedIn {
    username: String,
    server: String,
    welcome: Welcome,
    client: Client,
    route: ConnectionRoute,
}

struct Host {
    account: SignedIn,
    child: Child,
    input: Option<HostInput>,
    cached_sharing: Option<bool>,
}

struct Panel {
    install: String,
    hostname: String,
    engine: PathBuf,
    ca: Option<String>,
    host: Mutex<Option<Host>>,
    lock_path: PathBuf,
    sharing_dir: PathBuf,
    #[cfg(target_os = "linux")]
    direction_path: PathBuf,
    viewer_stop: tokio::sync::watch::Sender<()>,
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
    let saved_login = credentials.load().ok().flatten().filter(|saved| {
        if saved.refresh_token.is_empty() {
            // Never replay a legacy password after device removal.
            let _ = credentials.forget();
            return false;
        }
        true
    });
    let panel = Arc::new(Panel {
        install,
        hostname: account::hostname(),
        engine,
        ca,
        host: Mutex::new(None),
        lock_path: data.join("client-lock.json"),
        sharing_dir: data.join("sharing"),
        #[cfg(target_os = "linux")]
        direction_path: data.join("display-direction.json"),
        viewer_stop: tokio::sync::watch::channel(()).0,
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
    runtime.block_on(panel.disconnect(false));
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

impl Panel {
    fn sharing_marker(&self, account: &SignedIn) -> PathBuf {
        use sha2::{Digest, Sha256};
        let hash = Sha256::new()
            .chain_update(&account.server)
            .chain_update([0])
            .chain_update(&account.username)
            .chain_update([0])
            .chain_update(&account.welcome.device_id)
            .finalize();
        self.sharing_dir.join(format!("{hash:x}"))
    }

    fn cached_sharing(&self, account: &SignedIn) -> Option<bool> {
        let marker = self.sharing_marker(account);
        match std::fs::read(marker.with_extension("cache")).as_deref() {
            Ok(b"1") => Some(true),
            Ok(b"0") => Some(false),
            // Older Mac and Linux clients used an empty file as their opt-in marker.
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && marker.is_file() => Some(true),
            _ => None,
        }
    }

    fn cache_sharing(&self, account: &SignedIn, enabled: bool) -> Result<()> {
        use std::io::Write;
        std::fs::create_dir_all(&self.sharing_dir)?;
        let mut tmp = tempfile::NamedTempFile::new_in(&self.sharing_dir)?;
        tmp.write_all(if enabled { b"1" } else { b"0" })?;
        tmp.as_file().sync_all()?;
        let marker = self.sharing_marker(account);
        tmp.persist(marker.with_extension("cache"))?;
        if marker.is_file() {
            std::fs::remove_file(marker)?;
        }
        Ok(())
    }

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
        route: ConnectionRoute,
    ) -> Result<()> {
        let server = url(server)?;
        let mut active = self.host.lock().await;
        if active.is_some() {
            bail!("设备已登录");
        }
        let marker = self.marker()?;
        if let Some(marker) = &marker {
            anyhow::ensure!(marker.identity.server == server && marker.identity.username == username,
                "客户端已锁定，请使用原账号恢复登录");
        }
        if !self.engine.is_file() {
            bail!("找不到 RustDesk 会话引擎：{}", self.engine.display());
        }
        let mut saved = self.saved_login.lock().await;
        let client = self.account_client(&server, &route)?;
        let automatic = password.is_empty();
        let response = if automatic {
            let session = saved.as_ref().filter(|login| {
                login.identity.server == server && login.identity.username == username
            }).context("请输入密码")?;
            let response = refresh_session(&client, &server, &session.device_id, &session.refresh_token).await?;
            if response.status() == reqwest::StatusCode::UNAUTHORIZED {
                *saved = None;
                self.credentials.forget()?;
                bail!("登录已失效，请重新登录");
            }
            response
        } else {
            let login = Login {
                username: username.clone(),
                password,
                install_key: self.install.clone(),
                name: self.hostname.clone(),
                platform: std::env::consts::OS.into(),
                arch: std::env::consts::ARCH.into(),
            };
            send_login(&client, &server, &login, &route).await?
        };
        let unavailable = response.status().is_server_error()
            || matches!(response.status(), reqwest::StatusCode::TOO_MANY_REQUESTS | reqwest::StatusCode::REQUEST_TIMEOUT);
        if unavailable {
            response.error_for_status_ref().context("账号服务暂时不可用")?;
        }
        let welcome = read_welcome(response).await?;
        self.finish_login(&mut active, &mut saved, SignedIn { username, server, welcome, client, route }).await
    }

    async fn finish_login(&self, active: &mut Option<Host>, saved: &mut Option<SavedLogin>, account: SignedIn) -> Result<()> {
        self.sync_marker(&account)?;
        let session = SavedLogin {
            identity: LoginIdentity { server: account.server.clone(), username: account.username.clone() },
            device_id: account.welcome.device_id.clone(),
            refresh_token: account.welcome.refresh_token.clone(),
        };
        anyhow::ensure!(!session.refresh_token.is_empty(), "请升级账号服务后重新登录");
        if saved.as_ref() != Some(&session) {
            self.credentials.save(&session).context("无法保存登录令牌")?;
            *saved = Some(session);
        }
        let (child, input) = self.spawn_host(&account).await?;
        *active = Some(Host {
            cached_sharing: self.cached_sharing(&account),
            account,
            child,
            input: Some(input),
        });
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

    async fn spawn_host(&self, account: &SignedIn) -> Result<(Child, HostInput)> {
        let settings = NativeHost {
            profile: self.profile(&account.welcome, &account.route),
            server: account.server.clone(),
            token: account.welcome.token.clone(),
        };
        #[cfg(target_os = "linux")]
        return HostInput::spawn(self.engine_command("host")?, &settings).await;
        #[cfg(not(target_os = "linux"))]
        self.spawn("host", &settings).await
    }

    fn engine_command(&self, role: &str) -> Result<tokio::process::Command> {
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
        command
            .arg(role)
            // Viewers close their Moonlight child when this process drops the pipe.
            .kill_on_drop(role != "viewer");
        Ok(command)
    }

    async fn spawn(
        &self,
        role: &str,
        value: &impl serde::Serialize,
    ) -> Result<(Child, ChildStdin)> {
        use tokio::io::AsyncWriteExt;
        let mut child = self.engine_command(role)?
            .stdin(Stdio::piped())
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

    async fn disconnect(&self, logout: bool) {
        self.stop_viewers().await;
        if let Some(mut host) = self.host.lock().await.take() {
            if logout {
                *self.saved_login.lock().await = None;
                let _ = self.credentials.forget();
            }
            drop(host.input);
            let _ = tokio::join!(
                self.api(&host.account, Method::POST, if logout { "logout" } else { "disconnect" }).send(),
                tokio::time::timeout(Duration::from_secs(2), host.child.wait()),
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

        anyhow::ensure!(!user.locked(), "客户端已锁定");
        let mut stop = self.viewer_stop.subscribe();
        let target_peer = target.get(..23).context("无效的设备编号")?;
        let (mut child, mut input) = self
            .spawn(
                "viewer",
                &NativeViewerLaunch {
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
                },
            )
            .await?;
        let grant: Result<Grant> = async {
            Ok(checked(
                self.api(&user, Method::POST, "sessions")
                    .json(&Start { target, mode })
                    .send()
                    .await?,
            )
            .await?
            .json()
            .await?)
        }
        .await;
        let path = grant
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
            loop {
                tokio::select! {
                    _ = stop.changed() => break,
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
                    Some(path) = async { timer.tick().await; path.as_ref() }, if path.is_some() => {
                        let renew = panel.api(&user, Method::GET, path).send();
                        let renewed = tokio::select! {
                            _ = stop.changed() => break,
                            result = renew => result,
                        };
                        if !renewed.is_ok_and(|r| r.status().is_success()) {
                            break;
                        }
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

async fn refresh_session(client: &Client, server: &str, device: &str, secret: &str) -> Result<reqwest::Response> {
    Ok(client.post(format!("{server}/v1/refresh"))
        .json(&serde_json::json!({"deviceId": device, "refreshToken": secret}))
        .send().await?)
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

struct Snapshot {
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
            let mut response = self.fetch_directory(&account).await?;
            if response.status() == reqwest::StatusCode::UNAUTHORIZED {
                let login = refresh_session(&account.client, &account.server, &account.welcome.device_id, &account.welcome.refresh_token).await?;
                credentials_rejected = login.status() == reqwest::StatusCode::UNAUTHORIZED;
                let welcome = read_welcome(login).await?;
                if welcome.device_id != account.welcome.device_id {
                    bail!("服务器返回的设备身份已改变");
                }
                let was_locked = account.locked();
                account.welcome = welcome;
                self.sync_marker(&account)?;
                if !was_locked && account.locked() {
                    self.stop_viewers().await;
                }
                // Keep the renewed token even if the follow-up device request fails.
                host.account = account.clone();
                drop(host.input.take());
                response = self.fetch_directory(&account).await?;
            }
            let mut devices = if response.status() == reqwest::StatusCode::LOCKED {
                account.welcome.client_lock = Some(ClientLock { locked: true, configured: true });
                host.account.welcome.client_lock = account.welcome.client_lock;
                self.stop_viewers().await;
                self.sync_marker(&account)?;
                Vec::new()
            } else if account.locked() {
                let status = checked(response).await?.json::<ClientLock>().await?;
                account.welcome.client_lock = Some(status);
                self.sync_marker(&account)?;
                if status.locked {
                    Vec::new()
                } else {
                    checked(self.fetch_directory(&account).await?).await?.json::<Vec<Device>>().await?
                }
            } else {
                checked(response).await?.json::<Vec<Device>>().await?
            };
            devices.retain(|d| d.id.len() == 64 && d.id.bytes().all(|b| b.is_ascii_hexdigit()));
            devices
                .sort_by_cached_key(|d| (d.id != account.welcome.device_id, d.name.to_lowercase()));
            let local = devices.iter_mut().find(|d| d.id == account.welcome.device_id);
            if local.is_some() || account.locked() {
                let restart = host.input.is_none()
                    || account.route != host.account.route
                    || !matches!(host.child.try_wait(), Ok(None))
                    || (reconnect.as_ref().is_some_and(|(_, wake)| *wake)
                        && !local.as_ref().is_some_and(|d| d.online));
                if restart {
                    // Close the pipe first so the old engine can shut down its helpers.
                    drop(host.input.take());
                    if tokio::time::timeout(Duration::from_secs(2), host.child.wait()).await.is_err() {
                        let _ = host.child.kill().await;
                    }
                    let (child, input) = self.spawn_host(&account).await?;
                    host.child = child;
                    host.input = Some(input);
                }
                if let Some(local) = local {
                    // Only the broker grants access. A cached value is display-only.
                    if let Some(enabled) = local.sharing_preference {
                        if host.cached_sharing != Some(enabled)
                            && self.cache_sharing(&account, enabled).is_ok()
                        {
                            host.cached_sharing = Some(enabled);
                        }
                    } else if !local.online {
                        local.sharing_preference = host.cached_sharing;
                    }
                }
            }
            host.account = account.clone();
            Ok(devices)
        }
        .await;
        if credentials_rejected {
            self.stop_viewers().await;
            active.take();
            *self.saved_login.lock().await = None;
            let _ = self.credentials.forget();
            return Snapshot {
                account: None,
                saved_login: self.saved_identity().await,
                devices: Ok(Vec::new()),
                expired: true,
            };
        }
        Snapshot {
            account: Some(host.account.clone()),
            saved_login: None,
            devices,
            expired: false,
        }
    }

    async fn perform(self: &Arc<Self>, action: Action) -> Result<()> {
        let action = match action {
            Action::Refresh => return Ok(()),
            Action::Login {
                server,
                username,
                password,
                route,
            } => return self.login(&server, username, password, route).await,
            Action::Logout => {
                self.disconnect(true).await;
                return Ok(());
            }
            action => action,
        };
        let account = self.account().await.context("请先登录")?;
        let request = match action {
            Action::SetSharing(enabled) => {
                checked(self.api(&account, Method::PUT, "sharing")
                    .json(&serde_json::json!({ "enabled": enabled })).send().await?).await?;
                self.cache_sharing(&account, enabled).context("服务端已保存访问设置，本地缓存写入失败")?;
                if let Some(host) = self.host.lock().await.as_mut()
                    .filter(|h| h.account.welcome.token == account.welcome.token)
                {
                    host.cached_sharing = Some(enabled);
                }
                return Ok(());
            }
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
