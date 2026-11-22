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

#[cfg(any(windows, test))]
#[path = "meetdesk/firewall.rs"]
mod firewall;

use anyhow::{anyhow, bail, Context, Result};
use meetdesk::{protocol::*, random_key};
use reqwest::{Client, Method, Url};
use tokio::{
    process::{Child, ChildStdin},
    sync::Mutex,
};

#[derive(Clone)]
struct SignedIn {
    username: String,
    server: String,
    welcome: Welcome,
}

struct Host {
    account: SignedIn,
    child: Child,
    _input: ChildStdin,
}

struct Panel {
    install: String,
    hostname: String,
    client: Client,
    engine: PathBuf,
    ca: Option<String>,
    host: Mutex<Option<Host>>,
    #[cfg(windows)]
    sunshine: Mutex<Option<Child>>,
    #[cfg(windows)]
    portable_data: Option<PathBuf>,
}

#[cfg(windows)]
fn main() -> std::process::ExitCode {
    match run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            elevation::show_startup_error(&error);
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(not(windows))]
fn main() -> Result<()> {
    run()
}

fn run() -> Result<()> {
    let mut flags = std::env::args_os().skip(1).peekable();
    #[cfg(windows)]
    let mut portable = std::env::current_exe()?
        .with_file_name("portable.dat")
        .is_file();
    #[cfg(windows)]
    let mut previous_process = None;
    #[cfg(windows)]
    if flags.peek().is_some_and(|flag| flag == "--portable") {
        flags.next();
        portable = true;
    }
    match flags.peek().and_then(|flag| flag.to_str()) {
        Some("--moonlight") | Some("--sunshine") => {
            let sunshine = flags.next().is_some_and(|flag| flag == "--sunshine");
            let data = default_data_dir(
                #[cfg(windows)]
                portable,
            )?;
            return run_streaming_component(
                sunshine,
                flags,
                &data,
                #[cfg(windows)]
                portable,
            );
        }
        _ => {}
    }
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
            Some("--no-browser") => {}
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
    let mut client = Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(5))
        .redirect(reqwest::redirect::Policy::none());
    let ca = if let Some(path) = ca {
        let path = path.canonicalize()?;
        for cert in reqwest::Certificate::from_pem_bundle(&fs::read(&path)?)? {
            client = client.add_root_certificate(cert);
        }
        Some(path.to_str().context("无法读取 CA 路径")?.to_owned())
    } else {
        None
    };
    let current = std::env::current_exe()?;
    let engine = engine.unwrap_or_else(|| {
        current.with_file_name(if cfg!(windows) {
            "meetdesk-native.exe"
        } else {
            "meetdesk-native"
        })
    });
    let panel = Arc::new(Panel {
        install: install_key(&data)?,
        hostname: hostname(),
        client: client.build()?,
        engine,
        ca,
        host: Mutex::new(None),
        #[cfg(windows)]
        sunshine: Mutex::new(None),
        #[cfg(windows)]
        portable_data: portable.then(|| data.clone()),
    });
    let runtime = tokio::runtime::Runtime::new()?;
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

fn run_streaming_component(
    sunshine: bool,
    arguments: impl IntoIterator<Item = std::ffi::OsString>,
    data: &Path,
    #[cfg(windows)] portable: bool,
) -> Result<()> {
    use meetdesk::streaming_paths;
    let path = if sunshine {
        streaming_paths::sunshine()
    } else {
        streaming_paths::moonlight()
    }
    .context("找不到内置串流组件，请先运行 tools/build-streaming.sh")?;
    let arguments: Vec<_> = arguments.into_iter().collect();
    let (mut command, warning) = if sunshine {
        sunshine_command(&path, &arguments, data)?
    } else {
        let mut command = Command::new(&path);
        if let Some(directory) = path.parent() {
            command.current_dir(directory);
        }
        command.env("MEETDESK_BUNDLED_STREAMING", "1");
        #[cfg(windows)]
        if portable {
            command.env("MEETDESK_MOONLIGHT_DATA", data.join("Moonlight"));
        }
        (command, None)
    };
    if let Some(warning) = warning {
        eprintln!("{warning}");
    }
    let status = command.args(arguments).status()?;
    anyhow::ensure!(status.success(), "串流组件退出，状态 {status}");
    Ok(())
}

fn sunshine_command(
    path: &Path,
    arguments: &[std::ffi::OsString],
    data: &Path,
) -> Result<(Command, Option<String>)> {
    let config = data.join("Sunshine");
    #[cfg(windows)]
    let warning = match firewall::allow_lan(path, &config, arguments) {
        Ok(true) => {
            let _ = fs::remove_file(config.join("meetdesk-firewall.log"));
            None
        }
        Ok(false) => None,
        Err(error) => {
            let message = format!("无法设置 Sunshine 局域网防火墙规则：{error}");
            if fs::create_dir_all(&config).is_ok() {
                let _ = fs::write(config.join("meetdesk-firewall.log"), &message);
            }
            Some(message)
        }
    };
    #[cfg(not(windows))]
    let warning = {
        let _ = arguments;
        None
    };

    let mut command = Command::new(path);
    if let Some(directory) = path.parent() {
        command.current_dir(directory);
    }
    command.env("MEETDESK_SUNSHINE_DATA", config);
    command.args([
        "lan_encryption_mode=2",
        "wan_encryption_mode=2",
        "origin_web_ui_allowed=pc",
        "upnp=disabled",
    ]);
    Ok((command, warning))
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
    Command::new("hostname")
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

impl Panel {
    async fn account(&self) -> Option<SignedIn> {
        let mut active = self.host.lock().await;
        if active
            .as_mut()
            .is_some_and(|h| !matches!(h.child.try_wait(), Ok(None)))
        {
            *active = None;
        }
        active.as_ref().map(|h| h.account.clone())
    }

    fn profile(&self, welcome: &Welcome) -> NativeProfile {
        NativeProfile {
            id: peer_id(&welcome.device_id),
            network: welcome.transport.clone(),
            ca: self.ca.clone(),
        }
    }

    async fn login(&self, server: &str, username: String, password: String) -> Result<()> {
        let server = url(server)?;
        let mut active = self.host.lock().await;
        if active.is_some() {
            bail!("设备已登录");
        }
        if !self.engine.is_file() {
            bail!("找不到 meetdesk-native，请检查客户端构建");
        }
        let welcome: Welcome = checked(
            self.client
                .post(format!("{server}/v1/login"))
                .json(&Login {
                    username: username.clone(),
                    password,
                    install_key: self.install.clone(),
                    name: self.hostname.clone(),
                    platform: std::env::consts::OS.into(),
                    arch: std::env::consts::ARCH.into(),
                })
                .send()
                .await?,
        )
        .await?
        .json()
        .await?;
        if welcome.device_id.len() != 64
            || !welcome
                .device_id
                .bytes()
                .all(|byte| byte.is_ascii_hexdigit())
        {
            bail!("服务器返回无效设备身份");
        }
        let settings = NativeHost {
            profile: self.profile(&welcome),
            server: server.clone(),
            token: welcome.token.clone(),
        };
        let (child, input) = self.spawn("host", &settings).await?;
        *active = Some(Host {
            account: SignedIn {
                username,
                server,
                welcome,
            },
            child,
            _input: input,
        });
        Ok(())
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
        self.client
            .request(method, format!("{}/v1/{path}", user.server))
            .bearer_auth(&user.welcome.token)
    }

    #[cfg(windows)]
    async fn sunshine_running(&self) -> bool {
        let mut sunshine = self.sunshine.lock().await;
        if sunshine
            .as_mut()
            .is_some_and(|child| !matches!(child.try_wait(), Ok(None)))
        {
            *sunshine = None;
        }
        sunshine.is_some()
    }

    #[cfg(windows)]
    async fn stop_sunshine(&self) {
        if let Some(mut child) = self.sunshine.lock().await.take() {
            let _ = child.kill().await;
        }
    }

    #[cfg(windows)]
    async fn start_sunshine(&self) -> Result<()> {
        if self.sunshine_running().await {
            return Ok(());
        }
        let path = meetdesk::streaming_paths::sunshine().context("被控端缺少内置 Sunshine 组件")?;
        let data = match &self.portable_data {
            Some(data) => data.clone(),
            None => default_data_dir(false)?,
        };
        let (command, warning) =
            tokio::task::spawn_blocking(move || sunshine_command(&path, &[], &data)).await??;
        if self.account().await.is_none() {
            bail!("请先登录");
        }
        let mut sunshine = self.sunshine.lock().await;
        if sunshine.is_none() {
            *sunshine = Some(
                tokio::process::Command::from(command)
                    .kill_on_drop(true)
                    .spawn()
                    .context("无法启动内置 Sunshine")?,
            );
        }
        if let Some(warning) = warning {
            bail!("已启动 Sunshine。{warning}");
        }
        Ok(())
    }

    async fn logout(&self) {
        #[cfg(windows)]
        self.stop_sunshine().await;
        if let Some(mut host) = self.host.lock().await.take() {
            let _ = self.api(&host.account, Method::POST, "logout").send().await;
            drop(host._input);
            let _ = tokio::time::timeout(Duration::from_secs(2), host.child.wait()).await;
        }
    }

    async fn launch(self: &Arc<Self>, user: SignedIn, target: String, mode: Mode) -> Result<()> {
        let grant: Grant = checked(
            self.api(&user, Method::POST, "sessions")
                .json(&Start { target, mode })
                .send()
                .await?,
        )
        .await?
        .json()
        .await?;
        let path = format!("sessions/{}", grant.id);
        let output = self
            .spawn(
                "viewer",
                &NativeViewer {
                    profile: self.profile(&user.welcome),
                    grant,
                    tool: mode,
                },
            )
            .await;
        let (mut child, input) = match output {
            Ok(value) => value,
            Err(error) => {
                let _ = self.api(&user, Method::DELETE, &path).send().await;
                return Err(error);
            }
        };
        let panel = self.clone();
        tokio::spawn(async move {
            let mut input = Some(input);
            let mut timer = tokio::time::interval(Duration::from_secs(2));
            loop {
                tokio::select! {
                    _ = child.wait() => break,
                    _ = timer.tick() => {
                        if !panel.api(&user, Method::GET, &path).send().await.is_ok_and(|r| r.status().is_success()) {
                            drop(input.take());
                            if tokio::time::timeout(Duration::from_secs(2), child.wait()).await.is_err() {
                                let _ = child.kill().await;
                            }
                            break;
                        }
                    }
                }
            }
            let _ = panel.api(&user, Method::DELETE, &path).send().await;
        });
        Ok(())
    }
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
    account: Option<SignedIn>,
    devices: Result<Vec<Device>>,
    expired: bool,
    #[cfg(windows)]
    sunshine_running: bool,
}

enum Action {
    Login {
        server: String,
        username: String,
        password: String,
    },
    Logout,
    Refresh,
    SetSharing(bool),
    #[cfg(windows)]
    SetSunshine(bool),
    Rename {
        device: String,
        name: String,
    },
    Remove(String),
    Launch {
        device: String,
        mode: Mode,
    },
}

impl Panel {
    async fn snapshot(&self) -> Snapshot {
        let Some(account) = self.account().await else {
            return Snapshot {
                account: None,
                devices: Ok(Vec::new()),
                expired: false,
                #[cfg(windows)]
                sunshine_running: false,
            };
        };
        let result = self.api(&account, Method::GET, "devices").send().await;
        if result
            .as_ref()
            .is_ok_and(|response| response.status() == reqwest::StatusCode::UNAUTHORIZED)
        {
            self.logout().await;
            return Snapshot {
                account: None,
                devices: Ok(Vec::new()),
                expired: true,
                #[cfg(windows)]
                sunshine_running: false,
            };
        }
        let devices = async {
            let mut devices = checked(result?).await?.json::<Vec<Device>>().await?;
            devices.retain(|d| d.id.len() == 64 && d.id.bytes().all(|b| b.is_ascii_hexdigit()));
            devices
                .sort_by_cached_key(|d| (d.id != account.welcome.device_id, d.name.to_lowercase()));
            Ok(devices)
        }
        .await;
        Snapshot {
            account: Some(account),
            devices,
            expired: false,
            #[cfg(windows)]
            sunshine_running: self.sunshine_running().await,
        }
    }

    async fn perform(self: &Arc<Self>, action: Action) -> Result<()> {
        let action = match action {
            Action::Refresh => return Ok(()),
            Action::Login {
                server,
                username,
                password,
            } => return self.login(&server, username, password).await,
            Action::Logout => {
                self.logout().await;
                return Ok(());
            }
            action => action,
        };
        let account = self.account().await.context("请先登录")?;
        let request = match action {
            #[cfg(windows)]
            Action::SetSunshine(true) => return self.start_sunshine().await,
            #[cfg(windows)]
            Action::SetSunshine(false) => {
                self.stop_sunshine().await;
                return Ok(());
            }
            Action::SetSharing(enabled) => self
                .api(&account, Method::PUT, "sharing")
                .json(&serde_json::json!({ "enabled": enabled })),
            Action::Rename { device, name } => self
                .api(&account, Method::PUT, &format!("devices/{device}"))
                .json(&serde_json::json!({ "name": name })),
            Action::Remove(device) => {
                self.api(&account, Method::DELETE, &format!("devices/{device}"))
            }
            Action::Launch { device, mode } => return self.launch(account, device, mode).await,
            _ => unreachable!("account actions are handled before fetching the account"),
        };
        checked(request.send().await?).await?;
        Ok(())
    }
}

#[path = "meetdesk/ui.rs"]
mod ui;
