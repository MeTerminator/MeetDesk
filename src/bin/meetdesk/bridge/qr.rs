use super::super::{checked, read_welcome, url, Panel, SignedIn};
use anyhow::{ensure, Result};
use meetdesk::protocol::ConnectionRoute;
use serde::{Deserialize, Serialize};
use serde_json::json;

#[derive(Deserialize)]
struct Ticket {
    code: String,
    secret: String,
    rows: Vec<String>,
}

#[derive(Serialize)]
pub(super) struct DesktopQr {
    rows: Vec<String>,
    check: String,
    username: String,
    #[serde(skip)]
    server: String,
    #[serde(skip)]
    route: ConnectionRoute,
    #[serde(skip)]
    client: reqwest::Client,
    #[serde(skip)]
    code: String,
    #[serde(skip)]
    secret: String,
}

impl DesktopQr {
    pub async fn start(panel: &Panel, address: String, route: ConnectionRoute) -> Result<Self> {
        ensure!(
            panel.marker()?.is_none() && panel.account().await.is_none(),
            "请先退出当前账号并解除锁定"
        );
        let server = url(&address)?;
        let parsed = reqwest::Url::parse(&server)?;
        ensure!(
            parsed.scheme() == "https"
                || matches!(parsed.host_str(), Some("127.0.0.1" | "localhost" | "[::1]")),
            "扫码登录需要 HTTPS 地址"
        );
        let client = panel.account_client(&server, &route)?;
        let response=client.post(format!("{server}/v1/qr/start")).json(&json!({
            "installKey":panel.install,"name":panel.hostname,"platform":std::env::consts::OS,"arch":std::env::consts::ARCH
        })).send().await?;
        let Ticket { rows, code, secret } = checked(response).await?.json().await?;
        ensure!(
            code.is_ascii()
                && code.len() == 43
                && secret.len() == 43
                && (21..=65).contains(&rows.len())
                && rows
                    .iter()
                    .all(|r| r.len() == rows.len() && r.bytes().all(|b| matches!(b, b'0' | b'1'))),
            "服务器返回无效二维码"
        );
        Ok(Self {
            rows,
            check: code[..6].into(),
            username: String::new(),
            server,
            route,
            client,
            code,
            secret,
        })
    }

    pub async fn post(&self, action: &str) -> Result<reqwest::Response> {
        let response = self
            .client
            .post(format!("{}/v1/qr/poll", self.server))
            .json(&json!({"code":self.code,"secret":self.secret,"action":action}))
            .send()
            .await?;
        checked(response).await
    }

    pub async fn status(&mut self) -> Result<()> {
        #[derive(Deserialize)]
        struct Status {
            username: String,
        }
        self.username = self.post("status").await?.json::<Status>().await?.username;
        Ok(())
    }

    pub async fn redeem(self, panel: &Panel) -> Result<()> {
        let mut active = panel.host.lock().await;
        ensure!(
            active.is_none() && panel.marker()?.is_none() && !self.username.is_empty(),
            "请先在手机上确认"
        );
        ensure!(panel.engine.is_file(), "未找到会话引擎");
        let welcome = read_welcome(self.post("redeem").await?).await?;
        let mut saved = panel.saved_login.lock().await;
        panel
            .finish_login(
                &mut active,
                &mut saved,
                SignedIn {
                    username: self.username,
                    server: self.server,
                    welcome,
                    client: self.client,
                    route: self.route,
                },
            )
            .await
    }
}
