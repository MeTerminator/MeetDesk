// One JSON request and one JSON response per line over private child process pipes.
// The native window serializes requests. Closing its write pipe ends the account session.
use std::{collections::BTreeMap, fs, path::Path, sync::Arc};

use anyhow::{bail, Result};
use meetdesk::protocol::{ConnectionRoute, Device, Mode};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

use super::{Action, LoginIdentity, Panel, SharingIntent};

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
        #[serde(default)]
        remember: bool,
    },
    Logout,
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

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct State {
    account: Option<Account>,
    sharing_intent: SharingIntent,
    saved_login: Option<LoginIdentity>,
    devices: Vec<Device>,
    shortcuts: BTreeMap<String, Vec<Mode>>,
    notice: Option<String>,
    connection_notice: Option<String>,
    devices_stale: bool,
    login_retryable: bool,
    can_elevate: bool,
    close_window: bool,
}

pub(super) async fn run(panel: &Arc<Panel>, data: &Path) -> Result<()> {
    let path = data.join("desktop-shortcuts.json");
    let mut state = State {
        shortcuts: fs::read(&path)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default(),
        #[cfg(windows)]
        can_elevate: !super::elevation::is_elevated(),
        ..State::default()
    };
    let mut input = BufReader::new(tokio::io::stdin()).lines();
    let mut output = tokio::io::stdout();
    while let Some(line) = input.next_line().await? {
        let response = match serde_json::from_str(&line) {
            Ok(Request::Shutdown) => break,
            Ok(request @ Request::Power { .. }) => {
                let error = state.perform(panel, request).await.err().map(|e| e.to_string());
                serde_json::to_vec(&serde_json::json!({"powerError":error}))?
            }
            Ok(Request::Wallpaper { device, data }) => {
                let result = wallpaper(panel, &device, data).await.unwrap_or_default();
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
    async fn update(&mut self, panel: &Arc<Panel>, path: &Path, request: Request) {
        match request {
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
        self.sharing_intent = snapshot.sharing_intent;
        if snapshot.expired {
            self.notice = Some("服务器拒绝了登录凭据，请检查账号和密码后重新登录。".into());
        }

        let recorded = self.sharing_intent == SharingIntent::Disabling
            && snapshot.account.as_ref().is_some_and(|user| panel.revocation_path(user).is_file());
        let account = snapshot.account.map(|user| Account {
            username: user.username,
            server: user.server,
            device_id: user.welcome.device_id,
            rendezvous: user.welcome.transport.rendezvous,
            relay: user.welcome.transport.relay,
        });
        self.connection_notice = None;
        self.devices_stale = snapshot.devices.is_err();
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
        if self.sharing_intent == SharingIntent::Disabling {
            self.connection_notice = Some(if recorded {
                "本机被控服务已暂停，正在等待服务器确认关闭访问。重新登录后会继续重试。"
            } else {
                "本机被控服务已暂停，无法保存关闭请求。请在服务器确认前保持登录。"
            }.into());
        }
        self.account = account;
    }

    async fn perform(&self, panel: &Arc<Panel>, request: Request) -> Result<()> {
        let action = match request {
            Request::Refresh => Action::Refresh,
            Request::Login {
                server,
                username,
                password,
                remember, route,
            } => Action::Login {
                route,
                server,
                username: username.trim().into(),
                password,
                remember,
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
