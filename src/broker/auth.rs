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
            sharing_preference: None,
            wireless_display: None,
        };
        state.devices.insert(
            id.clone(),
            Registered {
                owner: input.username.clone(),
                device,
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
    state.revoke_device(&user.device);
    Ok(StatusCode::NO_CONTENT)
}
