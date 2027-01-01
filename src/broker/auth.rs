use std::{
    sync::Arc,
    time::{Duration, Instant},
};

use axum::{
    extract::State,
    http::{HeaderMap, StatusCode},
    Json,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

use super::{
    key, valid_id, valid_name, ApiError, Broker, Member, Registered, STORAGE_ERROR, TOKEN_FOR,
};
use crate::protocol::{Device, Login, Welcome};

pub(super) async fn login(
    State(b): State<Arc<Broker>>,
    Json(input): Json<Login>,
) -> Result<Json<Welcome>, ApiError> {
    let install = validate(&input)?;
    let mut state = b.registry()?;
    let supplied: [u8; 32] = Sha256::digest(&input.password).into();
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
    let id = device_id(&input.username, install);
    register(&b, &mut state, input, id)
}

pub(super) fn validate(input: &Login) -> Result<Vec<u8>, ApiError> {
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
    Ok(install)
}

pub(super) fn device_id(username: &str, install: Vec<u8>) -> String {
    let digest = Sha256::new()
        .chain_update(username.as_bytes())
        .chain_update([0])
        .chain_update(install);
    format!("{:x}", digest.finalize())
}

pub(super) fn register(
    b: &Broker,
    state: &mut super::Registry,
    input: Login,
    id: String,
) -> Result<Json<Welcome>, ApiError> {
    let expected = b.accounts.get(&input.username);
    let refresh_token = key()?;
    let hash = refresh_hash(&refresh_token, expected.ok_or(super::UNAUTHORIZED)?);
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
            sharing_preference: None,
            wireless_display: None,
        };
        state.devices.insert(
            id.clone(),
            Registered {
                owner: input.username.clone(),
                device,
                refresh_hash: Some(hash),
                wallpaper: String::new(),
                desktop_sharing: None,
                share_options: None,
                client_lock: None,
                lock_attempts: Vec::new(),
                last_seen: None,
                signaling_online: false,
                display_ready: None,
                direct: None,
            },
        );
        if b.persist(state).is_err() {
            state.devices.remove(&id);
            return Err(STORAGE_ERROR);
        }
    } else {
        set_refresh(b, state, &id, Some(hash))?;
    }
    issue(b, state, id, refresh_token)
}

fn refresh_hash(secret: &str, password_hash: &[u8; 32]) -> [u8; 32] {
    Sha256::new()
        .chain_update(secret)
        .chain_update(password_hash)
        .finalize()
        .into()
}

fn set_refresh(
    b: &Broker,
    state: &mut super::Registry,
    id: &str,
    hash: Option<[u8; 32]>,
) -> Result<(), ApiError> {
    let device = state.devices.get_mut(id).ok_or(super::UNAUTHORIZED)?;
    let old = std::mem::replace(&mut device.refresh_hash, hash);
    if b.persist(state).is_err() {
        state.devices.get_mut(id).ok_or(STORAGE_ERROR)?.refresh_hash = old;
        return Err(STORAGE_ERROR);
    }
    Ok(())
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Refresh {
    device_id: String,
    refresh_token: String,
}

pub(super) async fn refresh(
    State(b): State<Arc<Broker>>,
    Json(input): Json<Refresh>,
) -> Result<Json<Welcome>, ApiError> {
    let mut state = b.registry()?;
    let device = state
        .devices
        .get(&input.device_id)
        .ok_or(super::UNAUTHORIZED)?;
    let password = b.accounts.get(&device.owner).ok_or(super::UNAUTHORIZED)?;
    let hash = refresh_hash(&input.refresh_token, password);
    if device
        .refresh_hash
        .is_none_or(|v| !bool::from(v.ct_eq(&hash)))
    {
        return Err(super::UNAUTHORIZED);
    }
    issue(&b, &mut state, input.device_id, input.refresh_token)
}

fn issue(
    b: &Broker,
    state: &mut super::Registry,
    id: String,
    refresh_token: String,
) -> Result<Json<Welcome>, ApiError> {
    let token = key()?;
    let owner = state.devices.get(&id).ok_or(STORAGE_ERROR)?.owner.clone();
    state.revoke_device(&id);
    state.members.insert(
        token.clone(),
        Member {
            owner,
            device: id.clone(),
            expires: Instant::now() + TOKEN_FOR,
        },
    );
    Ok(Json(Welcome {
        refresh_token,
        token,
        client_lock: Some(state.devices.get(&id).ok_or(STORAGE_ERROR)?.lock_status()),
        share_options: state.devices.get(&id).and_then(|d| d.share_options),
        device_id: id,
        transport: b.network.clone(),
    }))
}

pub(super) async fn logout(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
) -> Result<StatusCode, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    set_refresh(&b, &mut state, &user.device, None)?;
    state.revoke_device(&user.device);
    Ok(StatusCode::NO_CONTENT)
}

pub(super) async fn disconnect(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
) -> Result<StatusCode, ApiError> {
    let mut state = b.registry()?;
    let user = state.authenticated(&headers)?;
    state.revoke_device(&user.device);
    Ok(StatusCode::NO_CONTENT)
}
