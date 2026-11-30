use std::{
    collections::HashMap,
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant},
};

use axum::{
    extract::{DefaultBodyLimit, Path as Route, State},
    http::{header::AUTHORIZATION, HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{delete, get, post, put},
    Json, Router,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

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
}

#[derive(Default)]
struct Registry {
    devices: HashMap<String, Registered>,
    members: HashMap<String, Member>,
    leases: HashMap<String, Lease>,
    failures: Vec<Instant>,
}

#[derive(Serialize, Deserialize)]
struct Registered {
    #[serde(alias = "Owner")]
    owner: String,
    #[serde(flatten)]
    device: Device,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    wallpaper: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    windows_sharing: Option<bool>,
    #[serde(skip)]
    last_seen: Option<Instant>,
    #[serde(skip)]
    signaling_online: bool,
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
            state: Mutex::new(Registry {
                devices,
                ..Default::default()
            }),
        })
    }

    pub fn routes(self: Arc<Self>) -> Router {
        Router::new()
            .route("/v1/login", post(login))
            .route("/v1/logout", post(logout))
            .route("/v1/devices", get(devices))
            .route("/v1/devices/{id}", put(rename).delete(remove))
            .route("/v1/sharing", put(sharing))
            .route("/v1/pulse", post(pulse))
            .route("/v1/sessions", post(start))
            .route("/v1/sessions/{id}", get(renew).merge(delete(stop)))
            .route("/v1/sessions/{id}/direct", get(direct).put(direct))
            .route(
                "/v1/sessions/{id}/ice",
                get(ice_answer).put(ice_offer).post(publish_ice_answer),
            )
            .layer(DefaultBodyLimit::max(16 * 1024))
            .route(
                "/v1/devices/{id}/wallpaper",
                get(wallpaper)
                    .put(set_wallpaper)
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

impl Registry {
    fn expire(&mut self) {
        let now = Instant::now();
        self.members.retain(|_, member| member.expires > now);
        for d in self.devices.values_mut() {
            if !recent_heartbeat(d) {
                d.device.sharing = false;
            }
        }
        self.leases.retain(|_, l| {
            l.expires > now
                && self.devices.get(&l.from).is_some_and(is_online)
                && self
                    .devices
                    .get(&l.to)
                    .is_some_and(|d| is_online(d) && d.device.sharing)
        });
    }

    fn member(&self, headers: &HeaderMap) -> Result<Member, ApiError> {
        let token = token(headers).ok_or(UNAUTHORIZED)?;
        self.members.get(token).cloned().ok_or(UNAUTHORIZED)
    }

    fn revoke_device(&mut self, device: &str) {
        self.members.retain(|_, item| item.device != device);
        self.leases
            .retain(|_, l| l.to != device && l.from != device);
        if let Some(item) = self.devices.get_mut(device) {
            item.last_seen = None;
            item.device.sharing = false;
        }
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

async fn login(
    State(b): State<Arc<Broker>>,
    Json(input): Json<Login>,
) -> Result<Json<Welcome>, ApiError> {
    let install = if valid_id(&input.install_key) {
        input
            .install_key
            .as_bytes()
            .chunks_exact(2)
            .filter_map(|pair| {
                std::str::from_utf8(pair)
                    .ok()
                    .and_then(|hex| u8::from_str_radix(hex, 16).ok())
            })
            .collect()
    } else {
        URL_SAFE_NO_PAD
            .decode(input.install_key.as_bytes())
            .map_err(|_| (StatusCode::BAD_REQUEST, "设备身份无效"))?
    };
    if install.len() != 32
        || !valid_name(&input.name)
        || input.platform.len() > 24
        || input.arch.len() > 24
    {
        return Err((StatusCode::BAD_REQUEST, "设备信息无效"));
    }
    let mut state = b.registry()?;
    let supplied: [u8; 32] = Sha256::digest(input.password).into();
    let expected = b.accounts.get(&input.username);
    if expected.is_none_or(|v| !bool::from(v.ct_eq(&supplied))) {
        state
            .failures
            .retain(|last| last.elapsed() < Duration::from_secs(60));
        if state.failures.len() >= 240 {
            return Err((StatusCode::TOO_MANY_REQUESTS, "登录尝试过多"));
        }
        state.failures.push(Instant::now());
        return Err((StatusCode::UNAUTHORIZED, "账号或密码有误"));
    }
    let digest = Sha256::new()
        .chain_update(input.username.as_bytes())
        .chain_update([0])
        .chain_update(install);
    let id = format!("{:x}", digest.finalize());
    if !state.devices.contains_key(&id) {
        if state
            .devices
            .values()
            .filter(|d| d.owner == input.username)
            .count()
            >= 64
        {
            return Err((StatusCode::CONFLICT, "已达到账号设备上限"));
        }
        let device = Device {
            id: id.clone(),
            name: input.name,
            platform: input.platform,
            arch: input.arch,
            wallpaper_version: String::new(),
            online: false,
            sharing: false,
        };
        state.devices.insert(
            id.clone(),
            Registered {
                owner: input.username.clone(),
                device,
                wallpaper: String::new(),
                windows_sharing: None,
                last_seen: None,
                signaling_online: false,
                direct: None,
            },
        );
        if b.persist(&state).is_err() {
            state.devices.remove(&id);
            return Err(STORAGE_ERROR);
        }
    }
    let token = key()?;
    state.revoke_device(&id);
    state.members.insert(
        token.clone(),
        Member {
            owner: input.username,
            device: id.clone(),
            expires: Instant::now() + TOKEN_FOR,
        },
    );
    Ok(Json(Welcome {
        token,
        device_id: id,
        transport: b.network.clone(),
    }))
}

async fn logout(State(b): State<Arc<Broker>>, headers: HeaderMap) -> Result<StatusCode, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    state.revoke_device(&user.device);
    Ok(StatusCode::NO_CONTENT)
}

async fn devices(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
) -> Result<Json<Vec<Device>>, ApiError> {
    let state = b.registry()?;
    let user = state.member(&headers)?;
    Ok(Json(
        state
            .devices
            .values()
            .filter(|d| d.owner == user.owner)
            .map(|d| {
                let mut view = d.device.clone();
                view.online = is_online(d);
                view
            })
            .collect(),
    ))
}

async fn wallpaper(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
) -> Result<String, ApiError> {
    let state = b.registry()?;
    let user = state.member(&headers)?;
    let device = state
        .devices
        .get(&id)
        .filter(|d| d.owner == user.owner && !d.wallpaper.is_empty())
        .ok_or(NOT_FOUND)?;
    Ok(device.wallpaper.clone())
}

async fn set_wallpaper(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
    data: String,
) -> Result<StatusCode, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    if user.device != id {
        return Err(NOT_FOUND);
    }
    let jpeg = base64::engine::general_purpose::STANDARD
        .decode(&data)
        .map_err(|_| (StatusCode::BAD_REQUEST, "无效壁纸"))?;
    if !jpeg.starts_with(&[0xff, 0xd8, 0xff]) || !jpeg.ends_with(&[0xff, 0xd9]) {
        return Err((StatusCode::BAD_REQUEST, "无效壁纸"));
    }
    let device = state.devices.get_mut(&id).ok_or(NOT_FOUND)?;
    let version = format!("{:x}", Sha256::digest(&jpeg));
    if version != device.device.wallpaper_version {
        let old_version = std::mem::replace(&mut device.device.wallpaper_version, version);
        let old_data = std::mem::replace(&mut device.wallpaper, data);
        if b.persist(&state).is_err() {
            let device = state.devices.get_mut(&id).ok_or(NOT_FOUND)?;
            device.device.wallpaper_version = old_version;
            device.wallpaper = old_data;
            return Err(STORAGE_ERROR);
        }
    }
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct Name {
    name: String,
}

async fn rename(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
    Json(input): Json<Name>,
) -> Result<StatusCode, ApiError> {
    if !valid_name(&input.name) {
        return Err((StatusCode::BAD_REQUEST, "设备名须为 1–64 个字符"));
    }
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    let device = state
        .devices
        .get_mut(&id)
        .filter(|d| d.owner == user.owner)
        .ok_or(NOT_FOUND)?;
    let old = std::mem::replace(&mut device.device.name, input.name.trim().to_owned());
    if b.persist(&state).is_err() {
        if let Some(device) = state.devices.get_mut(&id) {
            device.device.name = old;
        }
        return Err(STORAGE_ERROR);
    }
    Ok(StatusCode::NO_CONTENT)
}

async fn remove(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
) -> Result<StatusCode, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    if state
        .devices
        .get(&id)
        .is_none_or(|item| item.owner != user.owner || id == user.device)
    {
        return Err(NOT_FOUND);
    }
    let device = state.devices.remove(&id).ok_or(NOT_FOUND)?;
    if b.persist(&state).is_err() {
        state.devices.insert(id, device);
        return Err(STORAGE_ERROR);
    }
    state.revoke_device(&id);
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct Sharing {
    enabled: bool,
}

async fn sharing(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Json(input): Json<Sharing>,
) -> Result<StatusCode, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    let device = state.devices.get_mut(&user.device).ok_or(NOT_FOUND)?;
    if input.enabled && !is_online(device) {
        return Err(CONFLICT);
    }
    if device.device.platform == "windows" && device.windows_sharing != Some(input.enabled) {
        let previous = device.windows_sharing.replace(input.enabled);
        if b.persist(&state).is_err() {
            if let Some(device) = state.devices.get_mut(&user.device) {
                device.windows_sharing = previous;
            }
            return Err(STORAGE_ERROR);
        }
    }
    let device = state.devices.get_mut(&user.device).ok_or(NOT_FOUND)?;
    device.device.sharing = is_online(device) && input.enabled;
    if !input.enabled {
        state.leases.retain(|_, l| l.to != user.device);
    }
    Ok(StatusCode::NO_CONTENT)
}

async fn pulse(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Json(input): Json<Pulse>,
) -> Result<Json<Presence>, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    if let Some(member) = token(&headers).and_then(|token| state.members.get_mut(token)) {
        member.expires = Instant::now() + TOKEN_FOR;
    }
    let device = state.devices.get_mut(&user.device).ok_or(NOT_FOUND)?;
    device.last_seen = Some(Instant::now());
    device.signaling_online = input.signaling_online;
    if device.device.platform == "windows" {
        device.device.sharing = device.signaling_online && device.windows_sharing.unwrap_or(true);
    }
    let sharing = device.device.sharing && device.signaling_online;
    device.direct = input
        .direct
        .filter(|offer| {
            use base64::engine::general_purpose::STANDARD;
            offer.key.len() == 44
                && STANDARD.decode(&offer.key).is_ok_and(|key| key.len() == 32)
                && offer.lan.len() <= 16
                && offer.lan.iter().copied().all(lan_candidate)
                && offer.mapped.is_none_or(public_candidate)
        })
        .filter(|_| sharing && !b.network.force_relay);
    let grants = state
        .leases
        .values()
        .filter(|l| sharing && l.to == user.device)
        .map(|l| l.grant.clone())
        .collect();
    let direct_requests = state
        .leases
        .values()
        .filter(|l| sharing && !b.network.force_relay && l.to == user.device && l.direct.p2p)
        .map(|l| (l.grant.id.clone(), l.direct.clone()))
        .collect();
    let ice_offers = state
        .leases
        .values()
        .filter(|l| sharing && l.to == user.device)
        .filter_map(|l| {
            let ice = l.ice.as_ref()?;
            (ice.expires > Instant::now() && ice.answer.is_none())
                .then(|| (l.grant.id.clone(), ice.offer.clone()))
        })
        .collect();
    Ok(Json(Presence {
        sharing,
        grants,
        direct_requests,
        ice_offers,
    }))
}

async fn start(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Json(input): Json<Start>,
) -> Result<Json<Grant>, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    let target = state
        .devices
        .get(&input.target)
        .filter(|d| d.owner == user.owner && user.device != input.target)
        .ok_or(NOT_FOUND)?;
    if !target.device.sharing
        || !is_online(target)
        || !state.devices.get(&user.device).is_some_and(is_online)
        || state
            .leases
            .values()
            .any(|l| l.from == user.device && l.to == input.target && l.grant.mode == input.mode)
    {
        return Err(CONFLICT);
    }
    let grant = Grant {
        id: key()?,
        controller: peer_id(&user.device),
        target: peer_id(&input.target),
        secret: key()?,
        mode: input.mode,
    };
    state.leases.insert(
        grant.id.clone(),
        Lease {
            grant: grant.clone(),
            from: user.device,
            to: input.target,
            expires: Instant::now() + GRANT_FOR,
            direct: DirectRequest::default(),
            ice: None,
        },
    );
    Ok(Json(grant))
}

async fn direct(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
    input: Option<Json<DirectRequest>>,
) -> Result<Json<Option<DirectHost>>, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    let lease = state
        .leases
        .get_mut(&id)
        .filter(|lease| lease.from == user.device)
        .ok_or(NOT_FOUND)?;
    if b.network.force_relay {
        return Ok(Json(None));
    }
    let p2p = input.is_some_and(|Json(mut request)| {
        request.ipv6 = request
            .ipv6
            .filter(|addr| request.p2p && b.network.enable_ipv6 && global_ipv6_candidate(*addr));
        request.mapped = request
            .mapped
            .filter(|addr| request.p2p && public_candidate(*addr));
        let p2p = request.p2p;
        lease.direct = request;
        p2p
    });
    let target = lease.to.clone();
    let mut offer = state
        .devices
        .get(&target)
        .filter(|device| device.device.sharing && is_online(device))
        .and_then(|device| device.direct.clone());
    if !p2p {
        if let Some(offer) = &mut offer {
            offer.mapped = None;
        }
    }
    Ok(Json(offer))
}

fn valid_ice(signal: &IceSignal) -> bool {
    signal.attempt.len() == 32
        && signal.attempt.bytes().all(|c| c.is_ascii_hexdigit())
        && signal
            .endpoint
            .strip_prefix("webrtc://")
            .is_some_and(|s| !s.is_empty())
        && signal.endpoint.len() <= 15 * 1024
}

async fn ice_offer(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
    Json(offer): Json<IceSignal>,
) -> Result<StatusCode, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    let lease = state
        .leases
        .get_mut(&id)
        .filter(|l| l.from == user.device && b.network.enable_webrtc && !b.network.force_relay)
        .ok_or(NOT_FOUND)?;
    if !valid_ice(&offer) {
        return Err((StatusCode::BAD_REQUEST, "无效的直连信令"));
    }
    if lease
        .ice
        .as_ref()
        .is_none_or(|ice| ice.offer.attempt != offer.attempt)
    {
        lease.ice = Some(IceExchange {
            expires: Instant::now() + ICE_FOR,
            offer,
            answer: None,
        });
    }
    Ok(StatusCode::NO_CONTENT)
}

async fn ice_answer(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<Option<IceAnswer>>, ApiError> {
    let state = b.registry()?;
    let user = state.member(&headers)?;
    let lease = state
        .leases
        .get(&id)
        .filter(|l| l.from == user.device)
        .ok_or(NOT_FOUND)?;
    Ok(Json(
        lease
            .ice
            .as_ref()
            .filter(|ice| ice.expires > Instant::now())
            .and_then(|ice| ice.answer.clone()),
    ))
}

async fn publish_ice_answer(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
    Json(answer): Json<IceAnswer>,
) -> Result<StatusCode, ApiError> {
    use base64::engine::general_purpose::STANDARD;
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    let ice = state
        .leases
        .get_mut(&id)
        .filter(|l| l.to == user.device)
        .and_then(|l| l.ice.as_mut())
        .filter(|ice| ice.expires > Instant::now() && ice.offer.attempt == answer.signal.attempt)
        .ok_or(NOT_FOUND)?;
    if !valid_ice(&answer.signal)
        || answer.key.len() != 44
        || !STANDARD
            .decode(&answer.key)
            .is_ok_and(|key| key.len() == 32)
    {
        return Err((StatusCode::BAD_REQUEST, "无效的直连信令"));
    }
    ice.answer.get_or_insert(answer);
    Ok(StatusCode::NO_CONTENT)
}

async fn renew(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
) -> Result<StatusCode, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    let lease = state
        .leases
        .get_mut(&id)
        .filter(|l| l.from == user.device)
        .ok_or(NOT_FOUND)?;
    lease.expires = Instant::now() + GRANT_FOR;
    Ok(StatusCode::NO_CONTENT)
}

async fn stop(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
) -> Result<Response, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    if state
        .leases
        .get(&id)
        .is_some_and(|l| l.from == user.device || l.to == user.device)
    {
        state.leases.remove(&id);
    }
    Ok(StatusCode::NO_CONTENT.into_response())
}
