use super::{auth, key, ApiError, Broker, UNAUTHORIZED};
use crate::protocol::Login;
use axum::{
    extract::State,
    http::{HeaderMap, StatusCode},
    Json,
};
use qrcodegen::{QrCode, QrCodeEcc};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    sync::Arc,
    time::{Duration, Instant},
};
use subtle::ConstantTimeEq;

const EXPIRED: ApiError = (StatusCode::GONE, "二维码已失效，请重新获取");

pub(super) struct Challenge {
    pub expires: Instant,
    secret: String,
    login: Login,
    // Approving mobile device and the desktop it authorized.
    approval: Option<(String, String)>,
}

impl Challenge {
    pub fn involves(&self, device: &str) -> bool {
        self.approval
            .as_ref()
            .is_some_and(|(from, to)| from == device || to == device)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Start {
    install_key: String,
    name: String,
    platform: String,
    arch: String,
}

pub(super) async fn start(
    State(b): State<Arc<Broker>>,
    Json(input): Json<Start>,
) -> Result<Json<Value>, ApiError> {
    if !matches!(input.platform.as_str(), "windows" | "linux" | "macos")
        || input.install_key.len() > 64
    {
        return Err((StatusCode::BAD_REQUEST, "需要桌面设备"));
    }
    let login = Login {
        username: String::new(),
        password: String::new(),
        install_key: input.install_key,
        name: input.name,
        platform: input.platform,
        arch: input.arch,
    };
    auth::validate(&login)?;
    let code = key()?;
    let secret = key()?;
    {
        let mut state = b.registry()?;
        if state.qr.len() >= 512 {
            return Err((StatusCode::TOO_MANY_REQUESTS, "二维码请求过多，请稍后重试"));
        }
        state.qr.insert(
            code.clone(),
            Challenge {
                expires: Instant::now() + Duration::from_secs(120),
                secret: secret.clone(),
                login,
                approval: None,
            },
        );
    }
    // The scanner only sees a public challenge, never the desktop's redemption secret.
    let qr = QrCode::encode_text(&format!("meetdesk:login:{code}"), QrCodeEcc::Medium)
        .map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "无法生成二维码"))?;
    let rows: Vec<String> = (0..qr.size())
        .map(|y| {
            (0..qr.size())
                .map(|x| if qr.get_module(x, y) { '1' } else { '0' })
                .collect()
        })
        .collect();
    Ok(Json(json!({"code":code,"secret":secret,"rows":rows})))
}

#[derive(Deserialize)]
pub(super) struct Scan {
    code: String,
    action: String,
}

pub(super) async fn scan(
    State(b): State<Arc<Broker>>,
    headers: HeaderMap,
    Json(input): Json<Scan>,
) -> Result<Json<Value>, ApiError> {
    let mut state = b.registry()?;
    let user = state.member(&headers)?;
    let mobile = state.devices.get(&user.device).ok_or(UNAUTHORIZED)?;
    if !matches!(mobile.device.platform.as_str(), "ios" | "android") {
        return Err((StatusCode::FORBIDDEN, "请使用已登录的手机扫码"));
    }
    let q = state
        .qr
        .get_mut(&input.code)
        .filter(|q| q.approval.is_none())
        .ok_or(EXPIRED)?;
    match input.action.as_str() {
        "preview" => {
            return Ok(Json(
                json!({"name":q.login.name,"platform":q.login.platform}),
            ))
        }
        "approve" => {
            let target = auth::device_id(&user.owner, auth::validate(&q.login)?);
            if target == user.device {
                return Err(UNAUTHORIZED);
            }
            q.login.username = user.owner;
            q.approval = Some((user.device, target));
        }
        "reject" => {
            state.qr.remove(&input.code);
        }
        _ => return Err((StatusCode::BAD_REQUEST, "未知扫码操作")),
    }
    Ok(Json(json!({})))
}

#[derive(Deserialize)]
pub(super) struct Poll {
    code: String,
    secret: String,
    action: String,
}

pub(super) async fn poll(
    State(b): State<Arc<Broker>>,
    Json(input): Json<Poll>,
) -> Result<Json<Value>, ApiError> {
    let mut state = b.registry()?;
    let q = state
        .qr
        .get(&input.code)
        .filter(|q| bool::from(q.secret.as_bytes().ct_eq(input.secret.as_bytes())))
        .ok_or(EXPIRED)?;
    match input.action.as_str() {
        "cancel" => {
            state.qr.remove(&input.code);
            return Ok(Json(json!({})));
        }
        "status" => return Ok(Json(json!({"username":q.login.username}))),
        "redeem" if q.approval.is_some() => (),
        _ => return Err((StatusCode::CONFLICT, "请先在手机上确认")),
    }
    let q = state.qr.remove(&input.code).ok_or(EXPIRED)?;
    let (from, target) = q.approval.ok_or(EXPIRED)?;
    let mobile = state.devices.get(&from).ok_or(EXPIRED)?;
    if mobile.owner != q.login.username || mobile.lock_status().locked {
        return Err(EXPIRED);
    }
    let welcome = auth::register(&b, &mut state, q.login, target)?.0;
    Ok(Json(json!(welcome)))
}
