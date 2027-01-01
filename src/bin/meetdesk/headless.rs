use std::{
    env, fs,
    io::{self, IsTerminal, Write},
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};

#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};

#[cfg(windows)]
#[path = "dpapi.rs"]
mod dpapi;

use anyhow::{bail, ensure, Context, Result};
use meetdesk::protocol::*;
use reqwest::Client;
use serde::{Deserialize, Serialize};
use tokio::{io::AsyncWriteExt, process::Command};

#[path = "account.rs"]
mod account;
#[path = "../../account_http.rs"]
mod account_http;

#[cfg(windows)]
const LOGIN_FILE: &str = "login.dat";
#[cfg(unix)]
const LOGIN_FILE: &str = "login.json";

const USAGE: &str = "meetdesk-headless login SERVER USER [--ca PEM]
meetdesk-headless run
meetdesk-headless logout";

#[derive(Serialize, Deserialize)]
struct Config {
    server: String,
    username: String,
    device_id: String,
    refresh_token: String,
    ca: Option<String>,
}

fn password() -> Result<String> {
    let mut input = String::new();
    if io::stdin().is_terminal() {
        input = rpassword::prompt_password("MeetDesk 密码: ")?;
    } else {
        io::stdin().read_line(&mut input)?;
    }
    let value = input.trim_end_matches(['\r', '\n']);
    ensure!(!value.is_empty(), "密码不能为空");
    Ok(value.to_owned())
}

fn config_dir() -> Result<PathBuf> {
    #[cfg(unix)]
    let dir =
        PathBuf::from(env::var_os("HOME").context("缺少 HOME")?).join(".config/meetdesk-headless");
    #[cfg(windows)]
    let dir = PathBuf::from(env::var_os("LOCALAPPDATA").context("缺少 LOCALAPPDATA")?)
        .join("MeetDeskHeadless");
    ensure!(dir.is_absolute(), "配置目录需要绝对路径");
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    builder.mode(0o700);
    builder.recursive(true).create(&dir)?;
    let meta = dir.symlink_metadata()?;
    ensure!(meta.is_dir(), "配置目录无效");
    #[cfg(unix)]
    ensure!(
        meta.permissions().mode() & 0o077 == 0,
        "配置目录需要 0700 权限"
    );
    Ok(dir)
}

fn lock_dir(dir: &Path) -> Result<fs::File> {
    #[cfg(unix)]
    let lock = fs::File::open(dir)?;
    #[cfg(windows)]
    let lock = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(dir.join("host.lock"))?;
    lock.try_lock()
        .context("请先停止正在运行的 MeetDesk Headless 服务")?;
    Ok(lock)
}

#[cfg(unix)]
async fn shutdown_signal() -> io::Result<()> {
    use tokio::signal::unix::{signal, SignalKind};
    let mut stop = signal(SignalKind::terminate())?;
    tokio::select! {
        _ = stop.recv() => Ok(()),
        result = tokio::signal::ctrl_c() => result,
    }
}

#[cfg(windows)]
async fn shutdown_signal() -> io::Result<()> {
    use tokio::signal::windows::{ctrl_break, ctrl_c};
    // A boot task may have no console. Its termination closes the engine pipe.
    let (Ok(mut stop), Ok(mut interrupt)) = (ctrl_break(), ctrl_c()) else {
        return std::future::pending().await;
    };
    tokio::select! {
        _ = stop.recv() => Ok(()),
        _ = interrupt.recv() => Ok(()),
    }
}

impl Config {
    fn load(dir: &Path) -> Result<Self> {
        use io::Read;

        let mut file =
            fs::File::open(dir.join(LOGIN_FILE)).context("请先执行 meetdesk-headless login")?;
        #[cfg(unix)]
        ensure!(
            file.metadata()?.permissions().mode() & 0o077 == 0,
            "凭据文件需要 0600 权限"
        );
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes)?;
        #[cfg(windows)]
        let bytes = dpapi::unprotect(&bytes).context("请使用保存凭据时的 Windows 用户运行服务")?;
        Ok(serde_json::from_slice(&bytes)?)
    }

    fn save(&self, dir: &Path) -> Result<()> {
        let bytes = serde_json::to_vec(self)?;
        #[cfg(windows)]
        let bytes = dpapi::protect(&bytes).context("Windows 无法保护登录凭据")?;
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        tmp.write_all(&bytes)?;
        tmp.as_file().sync_all()?;
        tmp.persist(dir.join(LOGIN_FILE))?;
        Ok(())
    }

    async fn login(&self, dir: &Path, password: Option<String>) -> Result<(Client, Welcome)> {
        let client = account_http::build(
            &self.server,
            None,
            None,
            None,
            self.ca.as_deref(),
            Duration::from_secs(15),
        )?;
        let request = if let Some(password) = password {
            client
                .post(format!("{}/v1/login", self.server))
                .json(&Login {
                    username: self.username.clone(),
                    password,
                    install_key: account::install_key(dir)?,
                    name: account::hostname(),
                    platform: format!("{}-headless", env::consts::OS),
                    arch: env::consts::ARCH.into(),
                })
        } else {
            client
                .post(format!("{}/v1/refresh", self.server))
                .json(&serde_json::json!({
                    "deviceId": self.device_id,
                    "refreshToken": self.refresh_token,
                }))
        };
        let response = request.send().await?;
        Ok((client, account::read_welcome(response).await?))
    }

    async fn disconnect(&self, client: &Client, token: &str, logout: bool) {
        let _ = client
            .post(format!(
                "{}/v1/{}",
                self.server,
                if logout { "logout" } else { "disconnect" }
            ))
            .timeout(Duration::from_secs(3))
            .bearer_auth(token)
            .send()
            .await;
    }

    async fn serve(&self, welcome: &Welcome) -> Result<()> {
        let settings = NativeHost {
            server: self.server.clone(),
            token: welcome.token.clone(),
            profile: NativeProfile {
                id: peer_id(&welcome.device_id),
                network: welcome.transport.clone(),
                route: ConnectionRoute::default(),
                ca: self.ca.clone(),
            },
        };
        let engine = env::current_exe()?
            .with_file_name(format!("meetdesk-native{}", env::consts::EXE_SUFFIX));
        let mut child = Command::new(engine)
            .arg("headless")
            .env_remove("DISPLAY")
            .env_remove("WAYLAND_DISPLAY")
            .stdin(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .context("无法启动 meetdesk-native")?;
        let mut pipe = child.stdin.take().context("无法连接原生引擎")?;
        let mut line = serde_json::to_vec(&settings)?;
        line.push(b'\n');
        pipe.write_all(&line).await?;
        eprintln!("已登录，正在连接信令服务。设备 {}", settings.profile.id);
        tokio::select! {
            status = child.wait() => bail!("原生引擎已退出 {}", status?),
            result = shutdown_signal() => result?,
        }
        drop(pipe);
        if tokio::time::timeout(Duration::from_secs(3), child.wait())
            .await
            .is_err()
        {
            child.kill().await?;
        }
        Ok(())
    }
}

pub async fn run() -> Result<()> {
    let args: Vec<_> = env::args().skip(1).collect();
    let args: Vec<_> = args.iter().map(String::as_str).collect();
    if matches!(args.as_slice(), [] | ["--help"] | ["-h"]) {
        println!("{USAGE}");
        return Ok(());
    }
    let dir = config_dir()?;
    let _lock = lock_dir(&dir)?;
    match args.as_slice() {
        ["login", server, username, rest @ ..] => {
            let ca = match rest {
                [] => None,
                ["--ca", file] => Some(
                    fs::canonicalize(file)?
                        .into_os_string()
                        .into_string()
                        .map_err(|_| anyhow::anyhow!("CA 路径需要 UTF-8"))?,
                ),
                _ => bail!(USAGE),
            };
            let server = account::url(server)?;
            let endpoint = reqwest::Url::parse(&server)?;
            ensure!(
                endpoint.scheme() == "https"
                    || endpoint
                        .host_str()
                        .is_some_and(|h| matches!(h, "localhost" | "127.0.0.1" | "[::1]")),
                "远程账号服务必须使用 HTTPS"
            );
            let mut cfg = Config {
                server,
                username: username.trim().to_owned(),
                device_id: String::new(),
                refresh_token: String::new(),
                ca,
            };
            let (client, welcome) = cfg.login(&dir, Some(password()?)).await?;
            ensure!(!welcome.refresh_token.is_empty(), "请先升级账号服务");
            cfg.device_id = welcome.device_id;
            cfg.refresh_token = welcome.refresh_token;
            cfg.save(&dir)?;
            cfg.disconnect(&client, &welcome.token, false).await;
            println!(
                "登录成功，凭据已保存在 {}。启动服务后将共享文件、终端和端口映射。",
                dir.display()
            );
        }
        ["logout"] => {
            let path = dir.join(LOGIN_FILE);
            if path.try_exists()? {
                if let Ok(cfg) = Config::load(&dir) {
                    if let Ok((client, welcome)) = cfg.login(&dir, None).await {
                        cfg.disconnect(&client, &welcome.token, true).await;
                    }
                }
                fs::remove_file(path)?;
            }
            println!("已移除本地登录凭据");
        }
        ["run"] => {
            let cfg = Config::load(&dir).context("请重新执行 meetdesk-headless login")?;
            let (client, welcome) = cfg.login(&dir, None).await?;
            let result = cfg.serve(&welcome).await;
            cfg.disconnect(&client, &welcome.token, false).await;
            result?;
        }
        _ => bail!(USAGE),
    }
    Ok(())
}
