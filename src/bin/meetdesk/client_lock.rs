// A local marker keeps the UI closed across restarts, even without a saved
// login. Only the broker can verify the lock password or release the lock.
use super::{checked, ClientLock, LoginIdentity, Method, Panel, SignedIn};
use anyhow::{ensure, Context, Result};
use serde::{Deserialize, Serialize};
use std::fs;
use zeroize::Zeroize;

#[derive(Serialize, Deserialize)]
pub(super) struct Marker {
    pub identity: LoginIdentity,
    pub device: String,
}

#[derive(Serialize, Clone, Copy, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) enum Operation {
    Lock,
    SetPassword,
    Unlock,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Change {
    action: Operation,
    password: String,
    current_password: String,
}

impl Drop for Change {
    fn drop(&mut self) {
        self.password.zeroize();
        self.current_password.zeroize();
    }
}

impl SignedIn {
    pub(super) fn locked(&self) -> bool {
        self.welcome.client_lock.is_some_and(|lock| lock.locked)
    }
}

impl Panel {
    pub(super) fn marker(&self) -> Result<Option<Marker>> {
        match fs::File::open(&self.lock_path) {
            Ok(file) => Ok(Some(
                serde_json::from_reader(file).context("无法读取客户端锁定标记")?,
            )),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    pub(super) fn sync_marker(&self, account: &SignedIn) -> Result<()> {
        let existing = self.marker()?;
        if let Some(marker) = &existing {
            ensure!(
                marker.device == account.welcome.device_id
                    && marker.identity.server == account.server
                    && marker.identity.username == account.username,
                "锁定设备身份不匹配，请使用原账号"
            );
            ensure!(
                account.welcome.client_lock.is_some(),
                "服务端未返回锁定状态，请检查服务端版本"
            );
        }
        match (account.locked(), existing) {
            (false, Some(_)) => fs::remove_file(&self.lock_path)?,
            (true, None) => self.write_marker(account)?,
            _ => (),
        }
        Ok(())
    }

    fn write_marker(&self, account: &SignedIn) -> Result<()> {
        let marker = Marker {
            identity: LoginIdentity {
                server: account.server.clone(),
                username: account.username.clone(),
            },
            device: account.welcome.device_id.clone(),
        };
        let dir = self.lock_path.parent().context("锁定标记路径不可用")?;
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        serde_json::to_writer(tmp.as_file_mut(), &marker)?;
        tmp.as_file().sync_all()?;
        tmp.persist(&self.lock_path)?;
        Ok(())
    }

    pub(super) async fn stop_viewers(&self) {
        self.viewer_stop.send_replace(());
        #[cfg(any(target_os = "macos", target_os = "linux", windows))]
        self.control_windows.lock().await.clear();
    }

    pub(super) async fn change_lock(
        &self,
        action: Operation,
        password: String,
        current_password: String,
    ) -> Result<()> {
        let change = Change {
            action,
            password,
            current_password,
        };
        let mut host = self.host.lock().await;
        let account = &mut host.as_mut().context("请先登录原账号")?.account;
        let status = account
            .welcome
            .client_lock
            .context("请先升级 MeetDesk 账号服务")?;
        ensure!(
            status.locked == (action == Operation::Unlock),
            "请刷新客户端锁定状态"
        );
        let url = reqwest::Url::parse(&account.server)?;
        ensure!(
            url.scheme() == "https"
                || matches!(url.host(), Some(url::Host::Ipv4(ip)) if ip.is_loopback())
                || matches!(url.host(), Some(url::Host::Ipv6(ip)) if ip.is_loopback())
                || url.host_str() == Some("localhost"),
            "请先使用 HTTPS 连接账号服务"
        );
        let request = self.api(account, Method::POST, "client-lock").json(&change);
        drop(change);
        if action == Operation::Lock {
            // Persist before posting. If a reply is lost, require a fresh status
            // from the same server before rendering the directory again.
            self.write_marker(account)?;
            account.welcome.client_lock = Some(ClientLock {
                locked: true,
                configured: true,
            });
            self.stop_viewers().await;
        }
        let res = request
            .send()
            .await
            .context("无法确认客户端锁定状态，请检查网络")?;
        let status = checked(res).await?.json::<ClientLock>().await?;
        ensure!(
            status.configured && status.locked == (action == Operation::Lock),
            "服务端返回的锁定状态无效"
        );
        account.welcome.client_lock = Some(status);
        self.sync_marker(account)
    }

    pub(super) async fn fetch_directory(
        &self,
        account: &SignedIn,
    ) -> reqwest::Result<reqwest::Response> {
        let path = if account.locked() {
            "client-lock"
        } else {
            "devices"
        };
        self.api(account, Method::GET, path).send().await
    }
}
