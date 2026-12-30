use std::{sync::Arc, time::Instant};

use axum::{
    extract::{Path as Route, State},
    http::{HeaderMap, StatusCode},
    Json,
};
use base64::Engine;
use serde::Deserialize;
use sha2::{Digest, Sha256};

use super::{
    is_online, token, valid_name, ApiError, Broker, CONFLICT, NOT_FOUND, STORAGE_ERROR, TOKEN_FOR,
};
use crate::protocol::{lan_candidate, public_candidate, Device, Presence, Pulse};

pub(super) async fn list(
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
                view.sharing_preference = if user.device == view.id {
                    d.sharing_preference()
                } else {
                    None
                };
                view.wireless_display = state.display_status(&user.device, d);
                view
            })
            .collect(),
    ))
}

pub(super) async fn wallpaper(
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

pub(super) async fn set_wallpaper(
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
pub(super) struct Name {
    name: String,
}

pub(super) async fn rename(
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
    if device.lock_status().locked {
        return Err((StatusCode::CONFLICT, "请先在该客户端解锁"));
    }
    let old = std::mem::replace(&mut device.device.name, input.name.trim().to_owned());
    if b.persist(&state).is_err() {
        if let Some(device) = state.devices.get_mut(&id) {
            device.device.name = old;
        }
        return Err(STORAGE_ERROR);
    }
    Ok(StatusCode::NO_CONTENT)
}

pub(super) async fn remove(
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
    if state
        .devices
        .get(&id)
        .is_some_and(|d| d.lock_status().locked)
    {
        return Err((StatusCode::CONFLICT, "请先在该客户端解锁"));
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
pub(super) struct Sharing {
    enabled: bool,
    #[serde(default, rename = "shareOptions")]
    options: Option<crate::protocol::ShareOptions>,
}

pub(super) async fn sharing(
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
    let previous = (device.desktop_sharing, device.share_options);
    if device.sharing_preference().is_some() {
        device.desktop_sharing = Some(input.enabled);
    } else if device.device.platform == "android" && input.enabled && input.options.is_some() {
        device.share_options = input.options;
    }
    if previous != (device.desktop_sharing, device.share_options) && b.persist(&state).is_err() {
        let device = state.devices.get_mut(&user.device).ok_or(NOT_FOUND)?;
        (device.desktop_sharing, device.share_options) = previous;
        return Err(STORAGE_ERROR);
    }
    let device = state.devices.get_mut(&user.device).ok_or(NOT_FOUND)?;
    device.device.sharing = is_online(device) && input.enabled;
    if !input.enabled {
        state.leases.retain(|_, l| l.to != user.device);
    }
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
pub(super) struct Heartbeat {
    #[serde(flatten)]
    input: Pulse,
    #[serde(default)]
    wireless_display: bool,
}

pub(super) async fn pulse(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Json(Heartbeat {
        input,
        wireless_display,
    }): Json<Heartbeat>,
) -> Result<Json<Presence>, ApiError> {
    let mut state = b.registry()?;
    let user = state.authenticated(&headers)?;
    if let Some(member) = token(&headers).and_then(|token| state.members.get_mut(token)) {
        member.expires = Instant::now() + TOKEN_FOR;
    }
    let device = state.devices.get_mut(&user.device).ok_or(NOT_FOUND)?;
    device.last_seen = Some(Instant::now());
    device.signaling_online = input.signaling_online;
    let client_lock = device.lock_status();
    if !input.signaling_online || client_lock.locked {
        device.display_ready = None;
    } else if wireless_display && device.is_mobile() {
        device.display_ready = Some(Instant::now());
    }
    if let Some(lock) = device.client_lock.as_ref().filter(|l| l.locked) {
        device.device.sharing = device.signaling_online && lock.sharing;
    } else if let Some(enabled) = device.sharing_preference() {
        device.device.sharing = device.signaling_online && enabled;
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
    state.expire_displays(Instant::now());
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
        wireless_display: wireless_display
            .then(|| state.pending_display(&user.device))
            .flatten(),
        client_lock: Some(client_lock),
        grants,
        direct_requests,
        ice_offers,
    }))
}
