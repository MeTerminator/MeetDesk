use std::{
    sync::Arc,
    time::{Duration, Instant},
};

use argon2::{
    password_hash::{PasswordHash, PasswordHasher, PasswordVerifier, SaltString},
    Argon2,
};
use axum::{
    extract::State,
    http::{HeaderMap, StatusCode},
    Json,
};
use serde::{Deserialize, Serialize};
use zeroize::Zeroize;

use super::{ApiError, Broker, Registered, LOCKED, STORAGE_ERROR, UNAUTHORIZED};
use crate::protocol::ClientLock;

const CHANGED: ApiError = (StatusCode::CONFLICT, "客户端锁定状态已变化，请刷新后重试");
const THROTTLED: ApiError = (StatusCode::TOO_MANY_REQUESTS, "尝试次数过多，请稍后再试");
const INVALID: ApiError = (
    StatusCode::BAD_REQUEST,
    "请设置 8–128 个字符的锁定密码，不能全为空格或包含控制字符",
);

// Part of the private device registry, never flattened into a public Device.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct Record {
    hash: String,
    pub(super) locked: bool,
    pub(super) sharing: bool,
}

impl Registered {
    pub(super) fn lock_status(&self) -> ClientLock {
        ClientLock {
            configured: self.client_lock.is_some(),
            locked: self.client_lock.as_ref().is_some_and(|lock| lock.locked),
        }
    }
}

pub(super) async fn status(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
) -> Result<Json<ClientLock>, ApiError> {
    let state = b.registry()?;
    let member = state.authenticated(&headers)?;
    Ok(Json(
        state
            .devices
            .get(&member.device)
            .ok_or(UNAUTHORIZED)?
            .lock_status(),
    ))
}

#[derive(Clone, Copy, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
enum Action {
    Lock,
    Unlock,
    SetPassword,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Change {
    action: Action,
    #[serde(default)]
    password: String,
    #[serde(default)]
    current_password: String,
}

impl Drop for Change {
    fn drop(&mut self) {
        self.password.zeroize();
        self.current_password.zeroize();
    }
}

impl Change {
    fn validate(&self, state: ClientLock) -> Result<(), ApiError> {
        if state.locked && self.action != Action::Unlock {
            return Err(LOCKED);
        }
        match self.action {
            Action::Unlock if !state.locked => Err(CHANGED),
            Action::Unlock => Ok(()),
            Action::Lock if state.configured => {
                if self.password.is_empty() {
                    Ok(())
                } else {
                    Err(CHANGED)
                }
            }
            _ if self.password.trim().is_empty()
                || !(8..=128).contains(&self.password.chars().count())
                || self.password.chars().any(char::is_control) =>
            {
                Err(INVALID)
            }
            _ => Ok(()),
        }
    }

    fn apply(&self, previous: Option<&Record>) -> Result<Record, ApiError> {
        let argon = Argon2::default();
        if let Some(lock) = previous {
            if self.action == Action::Lock {
                return Ok(Record {
                    locked: true,
                    ..lock.clone()
                });
            }
            let password = if self.action == Action::Unlock {
                &self.password
            } else {
                &self.current_password
            };
            let hash = PasswordHash::new(&lock.hash).map_err(|_| STORAGE_ERROR)?;
            argon
                .verify_password(password.as_bytes(), &hash)
                .map_err(|_| (StatusCode::FORBIDDEN, "锁定密码错误"))?;
            if self.action == Action::Unlock {
                return Ok(Record {
                    locked: false,
                    sharing: false,
                    ..lock.clone()
                });
            }
        }
        let mut bytes = [0; 16];
        getrandom::fill(&mut bytes).map_err(|_| STORAGE_ERROR)?;
        let salt = SaltString::encode_b64(&bytes).map_err(|_| STORAGE_ERROR)?;
        let hash = argon
            .hash_password(self.password.as_bytes(), &salt)
            .map_err(|_| STORAGE_ERROR)?
            .to_string();
        Ok(Record {
            hash,
            locked: self.action == Action::Lock,
            sharing: false,
        })
    }
}

pub(super) async fn update(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Json(change): Json<Change>,
) -> Result<Json<ClientLock>, ApiError> {
    // The bearer determines the only device this request may change.
    let (id, previous, permit) = {
        let mut state = b.registry()?;
        let id = state.authenticated(&headers)?.device;
        let device = state.devices.get_mut(&id).ok_or(UNAUTHORIZED)?;
        change.validate(device.lock_status())?;
        let permit = b
            .password_workers
            .clone()
            .try_acquire_owned()
            .map_err(|_| THROTTLED)?;
        if device.client_lock.is_some() && change.action != Action::Lock {
            // Charge before verification, including requests cancelled by the peer.
            device
                .lock_attempts
                .retain(|t| t.elapsed() < Duration::from_secs(60));
            if device.lock_attempts.len() >= 5 {
                return Err(THROTTLED);
            }
            device.lock_attempts.push(Instant::now());
        }
        (id, device.client_lock.clone(), permit)
    };
    // Avoid holding the registry mutex, or blocking unrelated host heartbeats,
    // during password hashing. The permit follows even a cancelled worker.
    let (previous, mut next) = tokio::task::spawn_blocking(move || {
        let _permit = permit;
        change.apply(previous.as_ref()).map(|next| (previous, next))
    })
    .await
    .map_err(|_| STORAGE_ERROR)??;
    let mut state = b.registry()?;
    if state.authenticated(&headers)?.device != id {
        return Err(UNAUTHORIZED);
    }
    let device = state.devices.get_mut(&id).ok_or(UNAUTHORIZED)?;
    if device.client_lock != previous {
        return Err(CHANGED);
    }
    if next.locked {
        next.sharing = if device.device.platform == "windows" {
            device.windows_sharing.unwrap_or(true)
        } else {
            device.device.sharing
        };
    }
    device.client_lock = Some(next);
    let result = device.lock_status();
    if b.persist(&state).is_err() {
        state.devices.get_mut(&id).ok_or(STORAGE_ERROR)?.client_lock = previous;
        return Err(STORAGE_ERROR);
    }
    state
        .devices
        .get_mut(&id)
        .ok_or(STORAGE_ERROR)?
        .lock_attempts
        .clear();
    if result.locked {
        state.leases.retain(|_, lease| lease.from != id);
        state
            .devices
            .get_mut(&id)
            .ok_or(STORAGE_ERROR)?
            .display_ready = None;
        state.expire_displays(Instant::now());
    }
    Ok(Json(result))
}
