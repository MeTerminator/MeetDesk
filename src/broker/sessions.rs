use std::{sync::Arc, time::Instant};

use axum::{
    extract::{Path as Route, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use base64::Engine;

use super::{
    is_online, key, ApiError, Broker, IceExchange, Lease, CONFLICT, GRANT_FOR, ICE_FOR, NOT_FOUND,
};
use crate::protocol::{
    global_ipv6_candidate, peer_id, public_candidate, DirectHost, DirectRequest, Grant, IceAnswer,
    IceSignal, Start, CONTROLLER_OFFLINE_HEADER, HOST_INTERRUPTED_HEADER,
};

pub(super) async fn start(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Json(input): Json<Start>,
) -> axum::response::Result<Json<Grant>> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    let target = state
        .devices
        .get(&input.target)
        .filter(|d| d.owner == user.owner && user.device != input.target)
        .ok_or(NOT_FOUND)?;
    if !target.device.sharing
        || !is_online(target)
        || state
            .leases
            .values()
            .any(|l| l.from == user.device && l.to == input.target && l.grant.mode == input.mode)
    {
        return Err(CONFLICT.into());
    }
    // Preserve the 409 and its body for older clients. A subsequent devices
    // query may already reflect the first pulse, so report the cause here.
    if !state.devices.get(&user.device).is_some_and(is_online) {
        return Err((CONFLICT.0, [(CONTROLLER_OFFLINE_HEADER, "1")], CONFLICT.1).into());
    }
    let grant = Grant {
        id: key()?,
        controller: peer_id(&user.device),
        target: peer_id(&input.target),
        secret: key()?,
        mode: input.mode,
    };
    state.interrupted.retain(|_, item| {
        item.from != user.device || item.to != input.target || item.mode != input.mode
    });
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

pub(super) async fn direct(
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

pub(super) async fn ice_offer(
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

pub(super) async fn ice_answer(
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

pub(super) async fn publish_ice_answer(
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

pub(super) async fn renew(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
) -> axum::response::Result<StatusCode> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    if let Some(item) = state.interrupted.get(&id).filter(|item| item.from == user.device) {
        // A host can register before its desktop client restores sharing.
        let ready = state.devices.get(&item.to).is_some_and(|d| is_online(d) && d.device.sharing);
        let reason = if ready { "ready" } else { "waiting" };
        return Err((NOT_FOUND.0, [(HOST_INTERRUPTED_HEADER, reason)], NOT_FOUND.1).into());
    }
    let lease = state
        .leases
        .get_mut(&id)
        .filter(|l| l.from == user.device)
        .ok_or(NOT_FOUND)?;
    lease.expires = Instant::now() + GRANT_FOR;
    Ok(StatusCode::NO_CONTENT)
}

pub(super) async fn stop(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Route(id): Route<String>,
) -> Result<Response, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    if state.interrupted.get(&id).is_some_and(|item| {
        item.from == user.device || item.to == user.device
    }) {
        state.interrupted.remove(&id);
    }
    if state
        .leases
        .get(&id)
        .is_some_and(|l| l.from == user.device || l.to == user.device)
    {
        state.leases.remove(&id);
    }
    Ok(StatusCode::NO_CONTENT.into_response())
}
