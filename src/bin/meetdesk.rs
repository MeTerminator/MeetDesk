use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::Arc,
    time::Duration,
};

use anyhow::{anyhow, bail, Context, Result};
use axum::{
    extract::{DefaultBodyLimit, Form, Path as Route, Query, State},
    http::{header, HeaderMap, StatusCode},
    response::{Html, IntoResponse, Redirect, Response},
    routing::get,
    Router,
};
use meetdesk::{protocol::*, random_key};
use reqwest::{Client, Method, Url};
use serde::Deserialize;
use tokio::{
    net::TcpListener,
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
    origin: String,
    key: String,
    install: String,
    hostname: String,
    client: Client,
    engine: PathBuf,
    ca: Option<String>,
    host: Mutex<Option<Host>>,
}

#[derive(Default, Deserialize)]
struct Page {
    tab: Option<String>,
    device: Option<String>,
    message: Option<String>,
}

#[derive(Deserialize)]
struct Action {
    action: String,
    server: Option<String>,
    username: Option<String>,
    password: Option<String>,
    device: Option<String>,
    name: Option<String>,
}

#[tokio::main]
async fn main() -> Result<()> {
    let mut flags = std::env::args_os().skip(1);
    let mut data = None;
    let mut engine = None;
    let mut ca = None;
    let mut browser = true;
    while let Some(flag) = flags.next() {
        match flag.to_str() {
            Some("--data-dir") => data = Some(PathBuf::from(flags.next().context("缺少数据目录")?)),
            Some("--engine") => {
                engine = Some(PathBuf::from(flags.next().context("缺少原生引擎路径")?))
            }
            Some("--ca") => ca = Some(PathBuf::from(flags.next().context("缺少 CA 文件")?)),
            Some("--no-browser") => browser = false,
            _ => bail!("用法：meetdesk [--data-dir DIR] [--engine PATH] [--ca PEM] [--no-browser]"),
        }
    }
    let data = match data {
        Some(path) => path,
        None => directories_next::BaseDirs::new()
            .context("找不到本机配置目录")?
            .config_dir()
            .join("MeetDesk"),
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
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let origin = format!("http://{}", listener.local_addr()?);
    let state = Arc::new(Panel {
        origin: origin.clone(),
        key: random_key()?,
        install: install_key(&data)?,
        hostname: hostname(),
        client: client.build()?,
        engine,
        ca,
        host: Mutex::new(None),
    });
    let start = format!("{origin}/{}", state.key);
    println!("MeetDesk · {start}");
    if browser {
        let result = if cfg!(windows) {
            Command::new("rundll32.exe")
                .args(["url.dll,FileProtocolHandler", &start])
                .spawn()
        } else {
            Command::new(if cfg!(target_os = "macos") {
                "open"
            } else {
                "xdg-open"
            })
            .arg(&start)
            .spawn()
        };
        if let Err(error) = result {
            eprintln!("MeetDesk browser: {error}");
        }
    }
    let app = Router::new()
        .route("/{key}", get(view).post(action))
        .route(
            "/panel.css",
            get(|| async {
                (
                    [(header::CONTENT_TYPE, "text/css; charset=utf-8")],
                    include_str!("../../assets/panel.css"),
                )
            }),
        )
        .layer(DefaultBodyLimit::max(16 * 1024))
        .with_state(state.clone());
    axum::serve(listener, app)
        .with_graceful_shutdown(async {
            let _ = tokio::signal::ctrl_c().await;
        })
        .await?;
    state.logout().await;
    Ok(())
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
    fn path(&self) -> String {
        format!("/{}", self.key)
    }

    fn secure(&self, key: &str, headers: &HeaderMap) -> bool {
        use subtle::ConstantTimeEq;
        let origin = self.origin.strip_prefix("http://").unwrap_or_default();
        bool::from(self.key.as_bytes().ct_eq(key.as_bytes()))
            && headers.get(header::HOST).and_then(|v| v.to_str().ok()) == Some(origin)
    }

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

    async fn login(&self, form: Action) -> Result<()> {
        let server = url(&form.server.unwrap_or_default())?;
        let username = form.username.unwrap_or_default().trim().to_owned();
        let password = form.password.unwrap_or_default();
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
        let mut child = tokio::process::Command::new(&self.engine)
            .arg(role)
            .stdin(Stdio::piped())
            .kill_on_drop(true)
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

    async fn logout(&self) {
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
            let _keep_parent_pipe = input;
            let mut timer = tokio::time::interval(Duration::from_secs(2));
            loop {
                tokio::select! {
                    _ = child.wait() => break,
                    _ = timer.tick() => {
                        if !panel.api(&user, Method::GET, &path).send().await.is_ok_and(|r| r.status().is_success()) {
                            let _ = child.kill().await;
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

fn guarded(response: impl IntoResponse) -> Response {
    let mut response = response.into_response();
    let headers = response.headers_mut();
    headers.insert(header::CONTENT_SECURITY_POLICY, "default-src 'none'; style-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'".parse().expect("static CSP"));
    headers.insert(
        header::CACHE_CONTROL,
        "no-store".parse().expect("static cache policy"),
    );
    headers.insert(
        header::REFERRER_POLICY,
        "same-origin".parse().expect("static referrer policy"),
    );
    response
}

async fn view(
    State(panel): State<Arc<Panel>>,
    Route(key): Route<String>,
    headers: HeaderMap,
    Query(page): Query<Page>,
) -> Response {
    if !panel.secure(&key, &headers) {
        return StatusCode::NOT_FOUND.into_response();
    }
    let mut devices = Vec::new();
    let mut note = page.message.clone().unwrap_or_default();
    let mut signed_in = panel.account().await;
    if let Some(user) = &signed_in {
        match panel.api(user, Method::GET, "devices").send().await {
            Ok(response) if response.status().is_success() => {
                devices = response.json::<Vec<Device>>().await.unwrap_or_default()
            }
            Ok(response) if response.status() == StatusCode::UNAUTHORIZED => {
                panel.logout().await;
                signed_in = None;
                note = "会话已过期，请重新登录。".into();
            }
            _ => note = "无法读取设备列表，请检查账号服务器。".into(),
        }
    }
    devices.retain(|d| d.id.len() == 64 && d.id.bytes().all(|b| b.is_ascii_hexdigit()));
    guarded(Html(render(
        &panel.path(),
        signed_in.as_ref(),
        devices,
        page,
        &note,
    )))
}

async fn action(
    State(panel): State<Arc<Panel>>,
    Route(key): Route<String>,
    headers: HeaderMap,
    Form(form): Form<Action>,
) -> Response {
    if !panel.secure(&key, &headers)
        || headers.get(header::ORIGIN).and_then(|v| v.to_str().ok()) != Some(panel.origin.as_str())
    {
        return StatusCode::FORBIDDEN.into_response();
    }
    let tab = match form.action.as_str() {
        "enable" | "disable" => Some("security"),
        _ => None,
    };
    let target = form
        .device
        .clone()
        .filter(|id| id.len() == 64 && id.bytes().all(|c| c.is_ascii_hexdigit()));
    let result = perform(&panel, form).await;
    let notice = match result {
        Ok(Some(msg)) => msg.to_owned(),
        Ok(None) => String::new(),
        Err(error) => error.to_string(),
    };
    let mut query = Url::parse("http://localhost/").expect("static URL");
    if !notice.is_empty() {
        query.query_pairs_mut().append_pair("message", &notice);
    }
    if let Some(tab) = tab {
        query.query_pairs_mut().append_pair("tab", tab);
    } else if let Some(device) = target {
        query.query_pairs_mut().append_pair("device", &device);
    }
    let suffix = query
        .query()
        .filter(|q| !q.is_empty())
        .map(|q| format!("?{q}"))
        .unwrap_or_default();
    guarded(Redirect::to(&format!("{}{suffix}", panel.path())))
}

async fn perform(panel: &Arc<Panel>, form: Action) -> Result<Option<&'static str>> {
    if form.action == "login" {
        panel.login(form).await?;
        return Ok(None);
    }
    if form.action == "logout" {
        panel.logout().await;
        return Ok(None);
    }
    let user = panel.account().await.context("请先登录")?;
    if matches!(form.action.as_str(), "enable" | "disable") {
        checked(
            panel
                .api(&user, Method::PUT, "sharing")
                .json(&serde_json::json!({"enabled": form.action == "enable"}))
                .send()
                .await?,
        )
        .await?;
        return Ok(None);
    }
    let target = form
        .device
        .filter(|s| s.len() == 64 && s.bytes().all(|ch| ch.is_ascii_hexdigit()))
        .context("设备无效")?;
    match form.action.as_str() {
        "rename" | "remove" => {
            let path = format!("devices/{target}");
            let request = if form.action == "rename" {
                panel
                    .api(&user, Method::PUT, &path)
                    .json(&serde_json::json!({"name": form.name.unwrap_or_default()}))
            } else {
                panel.api(&user, Method::DELETE, &path)
            };
            checked(request.send().await?).await?;
            Ok(Some("设备已更新"))
        }
        name => {
            let mode = match name {
                "control" => Mode::Control,
                "view" => Mode::View,
                "files" => Mode::Files,
                "tunnel" => Mode::Tunnel,
                _ => bail!("操作未知"),
            };
            panel.launch(user, target, mode).await?;
            Ok(Some("已请求打开 RustDesk 远控窗口"))
        }
    }
}

#[path = "meetdesk/ui.rs"]
mod ui;
use ui::render;
