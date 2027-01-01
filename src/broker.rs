mod auth;
mod qr;
mod client_lock;
mod devices;
mod sessions;
mod wireless;

use std::{
    collections::HashMap,
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant},
};

use axum::{
    extract::DefaultBodyLimit,
    http::{header::AUTHORIZATION, HeaderMap, StatusCode},
    routing::{delete, get, post, put},
    Router,
};
use base64::Engine;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::{protocol::*, random_key};

const ONLINE_FOR: Duration = Duration::from_secs(12);
const TOKEN_FOR: Duration = Duration::from_secs(86_400);
const GRANT_FOR: Duration = Duration::from_secs(15);
const ICE_FOR: Duration = Duration::from_secs(12);

pub struct Broker {
    accounts: HashMap<String, [u8; 32]>,
    network: Network,
    path: PathBuf,
    state: Mutex<Registry>,
    password_workers: Arc<tokio::sync::Semaphore>,
}

#[derive(Default)]
struct Registry {
    devices: HashMap<String, Registered>,
    members: HashMap<String, Member>,
    leases: HashMap<String, Lease>,
    displays: HashMap<String, wireless::Invitation>,
    failures: Vec<Instant>,
    qr: HashMap<String, qr::Challenge>,
}

#[derive(Serialize, Deserialize)]
struct Registered {
    #[serde(alias = "Owner")]
    owner: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    refresh_hash: Option<[u8; 32]>,
    #[serde(flatten)]
    device: Device,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    wallpaper: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(alias = "windows_sharing")]
    desktop_sharing: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    share_options: Option<ShareOptions>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    client_lock: Option<client_lock::Record>,
    #[serde(skip)]
    lock_attempts: Vec<Instant>,
    #[serde(skip)]
    last_seen: Option<Instant>,
    #[serde(skip)]
    signaling_online: bool,
    #[serde(skip)]
    display_ready: Option<Instant>,
    #[serde(skip)]
    direct: Option<DirectHost>,
}

#[derive(Clone)]
struct Member {
    owner: String,
    device: String,
    expires: Instant,
}

struct Lease {
    grant: Grant,
    from: String,
    to: String,
    expires: Instant,
    direct: DirectRequest,
    ice: Option<IceExchange>,
}

struct IceExchange {
    expires: Instant,
    offer: IceSignal,
    answer: Option<IceAnswer>,
}

type ApiError = (StatusCode, &'static str);
const UNAUTHORIZED: ApiError = (StatusCode::UNAUTHORIZED, "请先登录");
const LOCKED: ApiError = (StatusCode::LOCKED, "客户端已锁定，请先解锁");
const NOT_FOUND: ApiError = (StatusCode::NOT_FOUND, "设备或会话不存在");
const STORAGE_ERROR: ApiError = (StatusCode::INTERNAL_SERVER_ERROR, "服务端无法保存设备");
const CONFLICT: ApiError = (StatusCode::CONFLICT, "设备已离线、未开启访问或已有会话");

impl Broker {
    pub fn new(
        passwords: HashMap<String, String>,
        network: Network,
        path: PathBuf,
    ) -> anyhow::Result<Self> {
        use anyhow::ensure;
        use base64::engine::general_purpose::STANDARD;
        ensure!(!passwords.is_empty(), "至少需要配置一个账号");
        ensure!(
            passwords
                .iter()
                .all(|(name, pw)| !name.is_empty() && name.trim() == name && !pw.trim().is_empty()),
            "账号及密码不能为空"
        );
        ensure!(
            STANDARD.decode(&network.key)?.len() == 32,
            "transport.key 需要 hbbs 公钥"
        );
        for endpoint in [&network.rendezvous, &network.relay] {
            check_endpoint(endpoint, network.websocket)?;
        }
        if network.websocket {
            check_endpoint(&network.registration, false)?;
        }
        let mut devices: HashMap<String, Registered> = match fs::read(&path) {
            Ok(value) => serde_json::from_slice(&value)?,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => HashMap::new(),
            Err(err) => return Err(err.into()),
        };
        ensure!(
            devices
                .iter()
                .all(|(id, d)| valid_id(id) && &d.device.id == id),
            "设备记录无效"
        );
        for item in devices.values_mut() {
            item.device.online = false;
            item.device.sharing = false;
        }
        let accounts = passwords
            .into_iter()
            .map(|(id, pw)| (id, Sha256::digest(pw).into()))
            .collect();
        Ok(Self {
            accounts,
            network,
            path,
            password_workers: Arc::new(tokio::sync::Semaphore::new(2)),
            state: Mutex::new(Registry {
                devices,
                ..Default::default()
            }),
        })
    }

    pub fn routes(self: Arc<Self>) -> Router {
        Router::new()
            .route("/v1/qr/start", post(qr::start))
            .route("/v1/qr/scan", post(qr::scan))
            .route("/v1/qr/poll", post(qr::poll))
            .route("/v1/login", post(auth::login))
            .route("/v1/refresh", post(auth::refresh))
            .route("/v1/disconnect", post(auth::disconnect))
            .route(
                "/v1/client-lock",
                get(client_lock::status).post(client_lock::update),
            )
            .route("/v1/logout", post(auth::logout))
            .route("/v1/devices", get(devices::list))
            .route(
                "/v1/devices/{id}",
                put(devices::rename).delete(devices::remove),
            )
            .route("/v1/sharing", put(devices::sharing))
            .route("/v1/pulse", post(devices::pulse))
            .route("/v1/wireless-display", post(wireless::update))
            .route("/v1/sessions", post(sessions::start))
            .route(
                "/v1/sessions/{id}",
                get(sessions::renew).merge(delete(sessions::stop)),
            )
            .route(
                "/v1/sessions/{id}/direct",
                get(sessions::direct).put(sessions::direct),
            )
            .route(
                "/v1/sessions/{id}/ice",
                get(sessions::ice_answer)
                    .put(sessions::ice_offer)
                    .post(sessions::publish_ice_answer),
            )
            .layer(DefaultBodyLimit::max(16 * 1024))
            .route(
                "/v1/devices/{id}/wallpaper",
                get(devices::wallpaper)
                    .put(devices::set_wallpaper)
                    .layer(DefaultBodyLimit::max(96 * 1024)),
            )
            .with_state(self)
    }

    fn registry(&self) -> Result<MutexGuard<'_, Registry>, ApiError> {
        let mut state = self.state.lock().map_err(|_| STORAGE_ERROR)?;
        state.expire();
        Ok(state)
    }

    fn persist(&self, state: &Registry) -> anyhow::Result<()> {
        let dir = self
            .path
            .parent()
            .filter(|dir| !dir.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        fs::create_dir_all(dir)?;
        let mut data = tempfile::NamedTempFile::new_in(dir)?;
        serde_json::to_writer(data.as_file_mut(), &state.devices)?;
        data.flush()?;
        data.as_file().sync_all()?;
        data.persist(&self.path)?;
        Ok(())
    }
}

fn check_endpoint(endpoint: &str, websocket: bool) -> anyhow::Result<()> {
    use anyhow::ensure;
    let raw = if websocket {
        endpoint.to_owned()
    } else {
        format!("tcp://{endpoint}")
    };
    let url = url::Url::parse(&raw)?;
    let host = url
        .host_str()
        .unwrap_or_default()
        .trim_end_matches('.')
        .to_ascii_lowercase();
    ensure!(
        !host.is_empty()
            && host != "rustdesk.com"
            && !host.ends_with(".rustdesk.com")
            && !host.ends_with(".rustdesk.io")
            && host != "rustdesk.io"
            && url.username().is_empty()
            && url.password().is_none()
            && url.fragment().is_none(),
        "传输端点需要使用自托管服务器"
    );
    if websocket {
        ensure!(url.scheme() == "wss", "WebSocket 端点需要使用 wss://");
    } else {
        ensure!(
            url.port().is_some() && url.path().is_empty() && url.query().is_none(),
            "原生端点格式应为 host:port"
        );
    }
    Ok(())
}

impl Registered {
    fn sharing_preference(&self) -> Option<bool> {
        match self.device.platform.as_str() {
            "windows" => Some(self.desktop_sharing.unwrap_or(true)),
            "macos" | "darwin" | "linux" => Some(self.desktop_sharing.unwrap_or(false)),
            _ => None,
        }
    }
}

impl Registry {
    fn expire(&mut self) {
        let now = Instant::now();
        self.members.retain(|_, member| member.expires > now);
        self.qr.retain(|_, q| q.expires > now);
        for d in self.devices.values_mut() {
            if !recent_heartbeat(d) {
                d.device.sharing = false;
            }
        }
        self.leases.retain(|_, l| {
            l.expires > now
                && self
                    .devices
                    .get(&l.from)
                    .is_some_and(|d| !d.lock_status().locked && is_online(d))
                && self
                    .devices
                    .get(&l.to)
                    .is_some_and(|d| is_online(d) && d.device.sharing)
        });
        self.expire_displays(now);
    }

    fn member(&self, headers: &HeaderMap) -> Result<Member, ApiError> {
        let member = self.authenticated(headers)?;
        if self
            .devices
            .get(&member.device)
            .ok_or(UNAUTHORIZED)?
            .lock_status()
            .locked
        {
            return Err(LOCKED);
        }
        Ok(member)
    }

    // Reserved for checking/updating the lock and for inbound host traffic.
    // Other endpoints use member(), including all new controller APIs.
    fn authenticated(&self, headers: &HeaderMap) -> Result<Member, ApiError> {
        let token = token(headers).ok_or(UNAUTHORIZED)?;
        self.members.get(token).cloned().ok_or(UNAUTHORIZED)
    }

    fn revoke_device(&mut self, device: &str) {
        self.qr.retain(|_, q| !q.involves(device));
        self.members.retain(|_, item| item.device != device);
        self.leases
            .retain(|_, l| l.to != device && l.from != device);
        if let Some(item) = self.devices.get_mut(device) {
            item.last_seen = None;
            item.display_ready = None;
            item.device.sharing = false;
        }
        self.expire_displays(Instant::now());
    }
}

fn valid_id(id: &str) -> bool {
    id.len() == 64
        && id
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}
fn valid_name(name: &str) -> bool {
    !name.trim().is_empty() && name.chars().count() <= 64 && !name.chars().any(char::is_control)
}
fn recent_heartbeat(d: &Registered) -> bool {
    d.last_seen.is_some_and(|last| last.elapsed() < ONLINE_FOR)
}
fn is_online(d: &Registered) -> bool {
    d.signaling_online && recent_heartbeat(d)
}
fn token(headers: &HeaderMap) -> Option<&str> {
    headers
        .get(AUTHORIZATION)?
        .to_str()
        .ok()?
        .strip_prefix("Bearer ")
}
fn key() -> Result<String, ApiError> {
    random_key().map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "无法签发授权"))
}
