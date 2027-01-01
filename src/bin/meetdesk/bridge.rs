// One JSON request and one JSON response per line over private child process pipes.
// The native window serializes requests. Closing its write pipe ends the account session.
use std::{collections::BTreeMap, fs, path::Path, sync::Arc};

use anyhow::{bail, Result};
use meetdesk::protocol::{ClientLock, ConnectionRoute, Device, Mode};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

#[path = "bridge/qr.rs"]
mod qr;

use super::{client_lock::Operation, Action, LoginIdentity, Panel};

#[cfg(target_os = "linux")]
#[allow(dead_code)]
#[path = "../../../vendor/rustdesk/src/server/connection/linux_display.rs"]
mod linux_display;

#[cfg(target_os = "linux")]
#[path = "bridge/display_direction.rs"]
mod display_direction;
#[cfg(target_os = "linux")]
pub(super) use display_direction::HostInput;

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "camelCase")]
enum Request {
    Shutdown,
    Wallpaper {
        device: String,
        #[serde(default)]
        data: Option<String>,
    },
    Refresh,
    Reconnect {
        route: ConnectionRoute,
        #[serde(default)]
        wake: bool,
    },
    Login {
        #[serde(default)]
        route: ConnectionRoute,
        server: String,
        username: String,
        password: String,
    },
    QrStart { server: String, #[serde(default)] route: ConnectionRoute },
    QrStatus,
    QrCancel,
    QrRedeem,
    Logout,
    InviteDisplay { device: String },
    StopDisplay { id: String },
    #[cfg(target_os = "linux")]
    SetDisplayDirection { direction: linux_display::Direction },
    LockClient {
        #[serde(default)]
        password: String,
    },
    UnlockClient {
        password: String,
    },
    SetLockPassword {
        password: String,
        #[serde(default, rename = "currentPassword")]
        current_password: String,
    },
    SetSharing {
        enabled: bool,
    },
    Rename {
        device: String,
        name: String,
    },
    Remove {
        device: String,
    },
    Power {
        device: String,
        operation: super::PowerOperation,
    },
    StartMenu {
        device: String,
        app: String,
    },
    Launch {
        device: String,
        mode: Mode,
    },
    SaveShortcuts {
        device: String,
        modes: Vec<Mode>,
    },
    #[cfg(windows)]
    Elevate,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Account {
    username: String,
    server: String,
    device_id: String,
    rendezvous: String,
    relay: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct LockInfo {
    #[serde(flatten)]
    status: ClientLock,
    can_auto_login: bool,
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct State {
    account: Option<Account>,
    qr: Option<qr::DesktopQr>,
    client_lock: Option<LockInfo>,
    saved_login: Option<LoginIdentity>,
    devices: Vec<Device>,
    #[cfg(target_os = "linux")]
    #[serde(skip_serializing_if = "Option::is_none")]
    display_direction: Option<linux_display::Direction>,
    #[cfg(target_os = "linux")]
    #[serde(skip)]
    direction_checked: Option<std::time::Instant>,
    shortcuts: BTreeMap<String, Vec<Mode>>,
    notice: Option<String>,
    connection_notice: Option<String>,
    devices_stale: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    cached_sharing: Option<bool>,
    login_retryable: bool,
    can_elevate: bool,
    close_window: bool,
}

fn shortcuts(path: &Path) -> BTreeMap<String, Vec<Mode>> {
    fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

pub(super) async fn run(panel: &Arc<Panel>, data: &Path) -> Result<()> {
    let path = data.join("desktop-shortcuts.json");
    let mut state = State {
        shortcuts: shortcuts(&path),
        #[cfg(windows)]
        can_elevate: !super::elevation::is_elevated(),
        ..State::default()
    };
    if panel.marker()?.is_some() {
        state.update(panel, &path, Request::Refresh).await;
    }
    let mut input = BufReader::new(tokio::io::stdin()).lines();
    let mut output = tokio::io::stdout();
    while let Some(line) = input.next_line().await? {
        let line = zeroize::Zeroizing::new(line);
        let request = serde_json::from_str(&line);
        drop(line);
        let response = match request {
            Ok(Request::Shutdown) => break,
            Ok(request @ Request::Power { .. }) => {
                let error = state.perform(panel, request).await.err().map(|e| e.to_string());
                serde_json::to_vec(&serde_json::json!({"powerError":error}))?
            }
            Ok(Request::Wallpaper { device, data }) => {
                let result = if state.locked() { String::new() } else {
                    wallpaper(panel, &device, data).await.unwrap_or_default()
                };
                serde_json::to_vec(&serde_json::json!({"wallpaperDevice":device,"data":result}))?
            }
            request => {
                match request {
                    Ok(request) => state.update(panel, &path, request).await,
                    Err(_) => state.notice = Some("收到了无效的客户端请求。".into()),
                }
                serde_json::to_vec(&state)?
            }
        };
        let mut response = response;
        response.push(b'\n');
        output.write_all(&response).await?;
        output.flush().await?;
        if state.close_window {
            // Let the old account log out before the elevated core continues.
            break;
        }
    }
    Ok(())
}

async fn wallpaper(panel: &Panel, device: &str, data: Option<String>) -> Result<String> {
    anyhow::ensure!(
        device.len() == 64 && device.bytes().all(|b| b.is_ascii_hexdigit()),
        "设备身份无效"
    );
    let account = panel
        .account()
        .await
        .ok_or_else(|| anyhow::anyhow!("请先登录"))?;
    let path = format!("devices/{device}/wallpaper");
    if let Some(data) = data {
        anyhow::ensure!(device == account.welcome.device_id, "设备身份无效");
        panel
            .api(&account, reqwest::Method::PUT, &path)
            .body(data)
            .send()
            .await?
            .error_for_status()?;
        Ok(String::new())
    } else {
        let mut response = panel
            .api(&account, reqwest::Method::GET, &path)
            .send()
            .await?
            .error_for_status()?;
        let mut data = Vec::new();
        while let Some(bytes) = response.chunk().await? {
            anyhow::ensure!(data.len() + bytes.len() <= 96 * 1024, "壁纸过大");
            data.extend_from_slice(&bytes);
        }
        Ok(String::from_utf8(data)?)
    }
}

impl State {
    async fn wireless_display(&self, panel: &Panel, request: serde_json::Value) -> Result<()> {
        let account = panel.account().await.ok_or_else(|| anyhow::anyhow!("请先登录"))?;
        anyhow::ensure!(!account.locked(), "客户端已锁定，请先解锁");
        let response = panel.api(&account, reqwest::Method::POST, "wireless-display")
            .json(&request).send().await?;
        super::checked(response).await?;
        Ok(())
    }

    fn locked(&self) -> bool {
        self.client_lock.as_ref().is_some_and(|info| info.status.locked)
    }

    async fn update(&mut self, panel: &Arc<Panel>, path: &Path, request: Request) {
        let was_locked = self.locked();
        if was_locked && !(matches!(request, Request::Refresh | Request::Reconnect { .. }
            | Request::UnlockClient { .. })
            || (self.account.is_none() && matches!(request, Request::Login { .. }))) {
            self.notice = Some("客户端已锁定，请先解锁".into());
            return;
        }
        match request {
            #[cfg(target_os = "linux")]
            Request::SetDisplayDirection { direction } => {
                self.notice = self.set_display_direction(panel, direction).await.err()
                    .map(|error| error.to_string());
                return;
            }
            Request::SaveShortcuts { device, modes } => {
                self.notice = self
                    .save_shortcuts(path, device, modes)
                    .err()
                    .map(|error| format!("无法保存快捷入口：{error}"));
                return;
            }
            #[cfg(windows)]
            Request::Elevate => {
                self.notice = None;
                match tokio::task::spawn_blocking(super::elevation::relaunch).await {
                    Ok(Ok(launched)) => self.close_window = launched,
                    Ok(Err(error)) => self.notice = Some(format!("无法以管理员身份重启：{error}")),
                    Err(error) => self.notice = Some(format!("无法以管理员身份重启：{error}")),
                }
                return;
            }
            _ => {}
        }

        let login = matches!(request, Request::Login { .. });
        if login { self.qr = None; }
        let refreshing = matches!(request, Request::Refresh | Request::Reconnect { .. });
        let (error, snapshot) = match request {
            Request::Reconnect { route, wake } => {
                (None, panel.connection_snapshot(Some((route, wake))).await)
            }
            request => {
                let error = self.perform(panel, request).await.err();
                (error, panel.snapshot().await)
            }
        };
        self.login_retryable = login && error
            .as_ref()
            .and_then(|error| error.downcast_ref::<reqwest::Error>())
            .is_some_and(|error| {
                error.is_request() || error.is_body() || error.is_decode() || error.is_connect()
                    || error.is_timeout()
                    || error.status().is_some_and(|status| {
                        status.is_server_error() || matches!(status, reqwest::StatusCode::TOO_MANY_REQUESTS | reqwest::StatusCode::REQUEST_TIMEOUT)
                    })
            });
        if !refreshing || error.is_some() {
            self.notice = error.map(|error| error.to_string());
        }
        self.saved_login = snapshot.saved_login;
        if snapshot.expired {
            self.notice = Some("登录已失效，请重新登录。".into());
        }

        self.client_lock = snapshot.account.as_ref().and_then(|a| a.welcome.client_lock)
            .map(|status| LockInfo { status, can_auto_login: false });
        if snapshot.account.is_none() {
            match panel.marker() {
                Ok(None) => (),
                result => {
                    let identity = result.ok().flatten().map(|m| m.identity);
                    self.client_lock = Some(LockInfo {
                        status: ClientLock { locked: true, configured: true },
                        can_auto_login: identity.is_some() && self.saved_login == identity && !snapshot.expired,
                    });
                    self.saved_login = identity;
                }
            }
        }
        let locked = self.locked();
        self.cached_sharing = if !locked && snapshot.devices.is_err() {
            snapshot.account.as_ref().and_then(|user| panel.cached_sharing(user))
        } else {
            None
        };
        let account = snapshot.account.map(|user| Account {
            username: user.username,
            server: user.server,
            device_id: user.welcome.device_id,
            rendezvous: if locked { String::new() } else { user.welcome.transport.rendezvous },
            relay: if locked { String::new() } else { user.welcome.transport.relay },
        });
        self.connection_notice = None;
        self.devices_stale = snapshot.devices.is_err();
        if locked {
            #[cfg(target_os = "linux")]
            self.clear_display_direction();
            self.devices.clear();
            self.shortcuts.clear();
            self.can_elevate = false;
            self.account = account;
            if self.devices_stale {
                self.connection_notice = Some("无法确认锁定状态，正在重新连接账号服务".into());
            }
            return;
        }
        if was_locked {
            self.shortcuts = shortcuts(path);
            #[cfg(windows)]
            { self.can_elevate = !super::elevation::is_elevated(); }
        }
        match snapshot.devices {
            Ok(devices) => self.devices = devices,
            Err(error) => {
                if self.account.as_ref().map(|a| &a.device_id)
                    != account.as_ref().map(|a| &a.device_id)
                {
                    self.devices.clear();
                }
                for device in &mut self.devices {
                    device.online = false;
                    device.sharing = false;
                }
                self.connection_notice = Some(format!("无法刷新设备列表，正在重连：{error}"));
            }
        }
        self.account = account;
        #[cfg(target_os = "linux")]
        self.refresh_display_direction(panel).await;
    }

    async fn perform(&mut self, panel: &Arc<Panel>, request: Request) -> Result<()> {
        let action = match request {
            Request::Refresh => Action::Refresh,
            Request::QrStart { server, route } => {
                self.qr = None;
                self.qr = Some(qr::DesktopQr::start(panel, server, route).await?);
                return Ok(());
            }
            Request::QrCancel => {
                if let Some(qr) = self.qr.take() {
                    let _ = qr.post("cancel").await;
                }
                return Ok(());
            }
            Request::QrStatus => {
                let mut qr = self.qr.take().ok_or_else(|| anyhow::anyhow!("请重新获取二维码"))?;
                qr.status().await?;
                self.qr = Some(qr);
                return Ok(());
            }
            Request::QrRedeem => {
                let qr = self.qr.take().ok_or_else(|| anyhow::anyhow!("请重新获取二维码"))?;
                return qr.redeem(panel).await;
            }
            Request::InviteDisplay { device } => {
                let status = self.device(&device)?.wireless_display.as_ref()
                    .ok_or_else(|| anyhow::anyhow!("请先升级 MeetDesk 账号服务和移动客户端"))?;
                anyhow::ensure!(status.ready, "请在手机或平板上打开 MeetDesk 并保持在前台");
                #[cfg(target_os = "linux")]
                self.prepare_display(panel).await?;
                return self.wireless_display(panel, serde_json::json!({"action":"invite","device":device})).await;
            }
            Request::StopDisplay { id } => {
                return self.wireless_display(panel, serde_json::json!({"action":"stop","id":id})).await;
            }
            Request::LockClient { password } =>
                return panel.change_lock(Operation::Lock, password, String::new()).await,
            Request::UnlockClient { password } =>
                return panel.change_lock(Operation::Unlock, password, String::new()).await,
            Request::SetLockPassword { password, current_password } =>
                return panel.change_lock(Operation::SetPassword, password, current_password).await,
            Request::Login {
                server,
                username,
                password,
                route,
            } => Action::Login {
                route,
                server,
                username: username.trim().into(),
                password,
            },
            Request::Logout => Action::Logout,
            Request::SetSharing { enabled } => Action::SetSharing(enabled),
            Request::Rename { device, name } => {
                self.device(&device)?;
                Action::Rename {
                    device,
                    name: name.trim().into(),
                }
            }
            Request::Remove { device } => {
                self.device(&device)?;
                if self
                    .account
                    .as_ref()
                    .is_some_and(|account| account.device_id == device)
                {
                    bail!("请使用退出登录来结束本机访问。");
                }
                Action::Remove(device)
            }
            Request::Power { device, operation } => {
                anyhow::ensure!(!self.locked(), "客户端已锁定，请先解锁");
                let target = self.device(&device)?;
                let account = panel.account().await.ok_or_else(|| anyhow::anyhow!("请先登录"))?;
                if account.welcome.device_id == device || !target.online || !target.sharing {
                    bail!("请选择已开启同账号访问的在线远端设备。");
                }
                if !matches!(target.platform.as_str(), "windows" | "macos" | "darwin" | "linux") {
                    bail!("该设备不支持远程电源操作。");
                }
                return panel.start_viewer(account, device, target.name.clone(), Mode::Control,
                    Some(operation), None,
                    #[cfg(any(target_os = "macos", target_os = "linux", windows))]
                    None,
                ).await;
            }
            Request::StartMenu { device, app } => {
                let target = self.device(&device)?;
                if target.platform != "windows" || !target.online || !target.sharing {
                    bail!("请选择已开启同账号访问的在线 Windows 设备。");
                }
                let catalog = app.strip_prefix("list:").is_some_and(|token|
                    token.len() == 32 && token.bytes().all(|b| b.is_ascii_hexdigit()));
                if !catalog && !(app.len() == 64 && app.bytes().all(|b| b.is_ascii_hexdigit())) {
                    bail!("应用编号无效。");
                }
                let account = panel.account().await.ok_or_else(|| anyhow::anyhow!("请先登录"))?;
                return panel.launch(account, device, target.name.clone(), Mode::Control, Some(app)).await;
            }
            Request::Launch { device, mode } => {
                let target = self.device(&device)?;
                if !target.online || !target.sharing {
                    bail!("设备离线或尚未开启同账号访问。");
                }
                Action::Launch {
                    device,
                    name: target.name.clone(),
                    mode,
                }
            }
            _ => unreachable!("local requests are handled separately"),
        };
        panel.perform(action).await
    }

    fn device(&self, id: &str) -> Result<&Device> {
        self.devices
            .iter()
            .find(|device| device.id == id)
            .ok_or_else(|| anyhow::anyhow!("找不到该设备，请刷新设备列表。"))
    }

    fn save_shortcuts(&mut self, path: &Path, device: String, modes: Vec<Mode>) -> Result<()> {
        self.device(&device)?;
        let mut shortcuts = self.shortcuts.clone();
        shortcuts.insert(device, modes);
        let mut file =
            tempfile::NamedTempFile::new_in(path.parent().expect("shortcuts directory"))?;
        serde_json::to_writer(file.as_file_mut(), &shortcuts)?;
        file.persist(path)?;
        self.shortcuts = shortcuts;
        Ok(())
    }
}
