// Invitations are short-lived capabilities, separate from normal session IDs.
// Both peers are bound to the same authenticated installations for their lifetime.
use std::{
    sync::Arc,
    time::{Duration, Instant},
};

use axum::{
    extract::State,
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use serde::Deserialize;

use super::{
    is_online, key, sessions, ApiError, Broker, Registered, Registry, CONFLICT, NOT_FOUND,
    ONLINE_FOR,
};
use crate::protocol::{DisplayInvitation, DisplayStatus, Mode, Start};

const ANSWER_FOR: Duration = Duration::from_secs(45);
const CONNECT_FOR: Duration = Duration::from_secs(60);
const NOTICE_FOR: Duration = Duration::from_secs(12);

#[derive(Clone, Copy, PartialEq)]
enum Phase {
    Pending,
    Connecting,
    Connected,
    Declined,
    Expired,
    Failed,
}

impl Phase {
    fn active(self) -> bool {
        matches!(self, Self::Pending | Self::Connecting | Self::Connected)
    }

    fn label(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Connecting => "connecting",
            Self::Connected => "connected",
            Self::Declined => "declined",
            Self::Expired => "expired",
            Self::Failed => "failed",
        }
    }
}

pub(super) struct Invitation {
    host: String,
    receiver: String,
    phase: Phase,
    deadline: Instant,
    session: Option<String>,
}

impl Registered {
    pub(super) fn is_mobile(&self) -> bool {
        matches!(self.device.platform.as_str(), "android" | "ios")
    }

    fn desktop(&self) -> bool {
        matches!(self.device.platform.as_str(), "windows" | "macos" | "linux")
    }

    fn ready(&self) -> bool {
        self.is_mobile()
            && !self.lock_status().locked
            && is_online(self)
            && self.display_ready.is_some_and(|t| t.elapsed() < ONLINE_FOR)
    }
}

impl Registry {
    pub(super) fn expire_displays(&mut self, now: Instant) {
        self.displays.retain(|_, invite| {
            let valid = self
                .devices
                .get(&invite.host)
                .is_some_and(|d| is_online(d) && d.device.sharing && !d.lock_status().locked)
                && self
                    .devices
                    .get(&invite.receiver)
                    .is_some_and(|d| is_online(d) && !d.lock_status().locked);
            if !valid {
                if let Some(session) = &invite.session {
                    self.leases.remove(session);
                }
                return false;
            }
            if !invite.phase.active() {
                return now < invite.deadline;
            }
            if let Some(session) = &invite.session {
                if !self.leases.contains_key(session) {
                    return false;
                }
            }
            // After the first frame the session lease is the only timer.
            if invite.phase != Phase::Connected && now >= invite.deadline {
                if let Some(session) = invite.session.take() {
                    self.leases.remove(&session);
                }
                invite.phase = Phase::Expired;
                invite.deadline = now + NOTICE_FOR;
            }
            true
        });
    }

    pub(super) fn display_status(&self, host: &str, device: &Registered) -> Option<DisplayStatus> {
        if !device.is_mobile() || !self.devices.get(host)?.desktop() {
            return None;
        }
        let entry = self
            .displays
            .iter()
            .find(|(_, i)| i.receiver == device.device.id);
        let own = entry.filter(|(_, i)| i.host == host);
        Some(DisplayStatus {
            ready: device.ready() && !entry.is_some_and(|(_, i)| i.phase.active()),
            id: own.map(|(id, _)| id.clone()).unwrap_or_default(),
            state: own
                .map(|(_, i)| i.phase.label().to_owned())
                .unwrap_or_default(),
        })
    }

    pub(super) fn pending_display(&self, receiver: &str) -> Option<DisplayInvitation> {
        let (id, invitation) = self
            .displays
            .iter()
            .find(|(_, i)| i.receiver == receiver && i.phase == Phase::Pending)?;
        let host = &self.devices.get(&invitation.host)?.device;
        Some(DisplayInvitation {
            id: id.clone(),
            device: host.id.clone(),
            name: host.name.clone(),
            platform: host.platform.clone(),
        })
    }
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "camelCase", deny_unknown_fields)]
pub(super) enum Request {
    Invite { device: String },
    Stop { id: String },
    Accept { id: String },
    Decline { id: String },
    Connected { id: String },
    Failed { id: String },
}

pub(super) async fn update(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Json(request): Json<Request>,
) -> Result<Response, ApiError> {
    use Request::*;
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    let now = Instant::now();
    match request {
        Invite { device } => {
            let host = state
                .devices
                .get(&user.device)
                .filter(|d| d.desktop())
                .ok_or(NOT_FOUND)?;
            let mobile = state
                .devices
                .get(&device)
                .filter(|d| d.owner == user.owner && d.is_mobile())
                .ok_or(NOT_FOUND)?;
            if !is_online(host) || !host.device.sharing {
                return Err((StatusCode::CONFLICT, "请先在本机开启同账号访问"));
            }
            if !mobile.ready() {
                return Err((
                    StatusCode::CONFLICT,
                    "请在手机或平板上打开 MeetDesk，并保持在前台",
                ));
            }
            if state
                .displays
                .values()
                .any(|i| i.phase.active() && (i.host == user.device || i.receiver == device))
                || state.leases.values().any(|l| {
                    l.from == device && l.to == user.device && l.grant.mode == Mode::Control
                })
            {
                return Err((StatusCode::CONFLICT, "已有连接或正在等待确认，请先断开"));
            }
            let id = key()?;
            state
                .displays
                .retain(|_, i| i.host != user.device && i.receiver != device);
            state.displays.insert(
                id,
                Invitation {
                    host: user.device,
                    receiver: device,
                    phase: Phase::Pending,
                    deadline: now + ANSWER_FOR,
                    session: None,
                },
            );
        }
        Stop { id } => {
            let invite = state
                .displays
                .get(&id)
                .filter(|i| i.host == user.device)
                .ok_or(NOT_FOUND)?;
            let session = invite.session.clone();
            state.displays.remove(&id);
            if let Some(session) = session {
                state.leases.remove(&session);
            }
        }
        Accept { id } => {
            let invite = state
                .displays
                .get(&id)
                .filter(|i| i.receiver == user.device)
                .ok_or(NOT_FOUND)?;
            if invite.phase != Phase::Pending {
                return Err(CONFLICT);
            }
            let start = Start {
                target: invite.host.clone(),
                mode: Mode::Control,
            };
            let grant = sessions::create(&mut state, user, start, true)?;
            let invite = state.displays.get_mut(&id).ok_or(NOT_FOUND)?;
            invite.phase = Phase::Connecting;
            invite.session = Some(grant.id.clone());
            invite.deadline = now + CONNECT_FOR;
            return Ok(Json(grant).into_response());
        }
        Decline { ref id } | Connected { ref id } | Failed { ref id } => {
            let invite = state
                .displays
                .get_mut(id)
                .filter(|i| i.receiver == user.device)
                .ok_or(NOT_FOUND)?;
            match (&request, invite.phase) {
                (Decline { .. }, Phase::Pending) => invite.phase = Phase::Declined,
                (Connected { .. }, Phase::Connecting | Phase::Connected) => {
                    invite.phase = Phase::Connected;
                    return Ok(StatusCode::NO_CONTENT.into_response());
                }
                (Failed { .. }, Phase::Connecting | Phase::Connected) => {
                    invite.phase = Phase::Failed
                }
                _ => return Err(CONFLICT),
            }
            invite.deadline = now + NOTICE_FOR;
            if let Some(session) = invite.session.take() {
                state.leases.remove(&session);
            }
        }
    }
    Ok(StatusCode::NO_CONTENT.into_response())
}
