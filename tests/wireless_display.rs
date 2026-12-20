use std::{collections::HashMap, sync::Arc};

use anyhow::Result;
use meetdesk::{broker::Broker, protocol::peer_id};
use reqwest::{Client, StatusCode};
use serde_json::{json, Value};

struct Device {
    base: String,
    client: Client,
    id: String,
    token: String,
}

impl Device {
    async fn login(base: &str, platform: &str, index: u32, account: &str) -> Result<Self> {
        let client = Client::new();
        let login: Value = client.post(format!("{base}/login"))
            .json(&json!({"username": account, "password":"test", "name":platform,
                          "installKey":format!("{index:064x}"), "platform":platform, "arch":"test"}))
            .send().await?.error_for_status()?.json().await?;
        Ok(Self {
            base: base.to_string(),
            client,
            token: login["token"].as_str().unwrap().into(),
            id: login["deviceId"].as_str().unwrap().into(),
        })
    }

    async fn post(&self, api: &str, data: Value, expected: StatusCode) -> Result<Value> {
        let response = self
            .client
            .post(format!("{}/{api}", self.base))
            .bearer_auth(&self.token)
            .json(&data)
            .send()
            .await?;
        assert_eq!(response.status(), expected, "{api} {}", data["action"]);
        Ok(if expected == StatusCode::OK {
            response.json().await?
        } else {
            Value::Null
        })
    }

    async fn action(&self, action: &str, id: &Value, expected: StatusCode) -> Result<Value> {
        self.post(
            "wireless-display",
            json!({"action":action, "id":id}),
            expected,
        )
        .await
    }

    async fn invite(&self, mobile: &Self, expected: StatusCode) -> Result<()> {
        self.post(
            "wireless-display",
            json!({"action":"invite","device":mobile.id}),
            expected,
        )
        .await?;
        Ok(())
    }

    async fn pulse(&self, ready: bool) -> Result<Value> {
        self.post(
            "pulse",
            json!({"signaling_online":true,"wireless_display":ready}),
            StatusCode::OK,
        )
        .await
    }

    async fn share(&self) -> Result<()> {
        self.pulse(false).await?;
        self.client
            .put(format!("{}/sharing", self.base))
            .bearer_auth(&self.token)
            .json(&json!({"enabled":true}))
            .send()
            .await?
            .error_for_status()?;
        Ok(())
    }

    async fn status(&self, target: &Self) -> Result<Value> {
        let devices: Vec<Value> = self
            .client
            .get(format!("{}/devices", self.base))
            .bearer_auth(&self.token)
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        Ok(devices.into_iter().find(|d| d["id"] == target.id).unwrap()["wirelessDisplay"].clone())
    }

    async fn renew(&self, grant: &Value) -> Result<StatusCode> {
        let id = grant["id"].as_str().unwrap();
        Ok(self
            .client
            .get(format!("{}/sessions/{id}", self.base))
            .bearer_auth(&self.token)
            .send()
            .await?
            .status())
    }
}

async fn server(folder: &tempfile::TempDir) -> Result<String> {
    let broker = Broker::new(
        HashMap::from([("u".into(), "test".into()), ("v".into(), "test".into())]),
        serde_json::from_value(json!({
            "rendezvous":"127.0.0.1:21116", "relay":"127.0.0.1:21117",
            "key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        }))?,
        folder.path().join("db.json"),
    )?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let base = format!("http://{}/v1", listener.local_addr()?);
    tokio::spawn(async move {
        axum::serve(listener, Arc::new(broker).routes())
            .await
            .unwrap()
    });
    Ok(base)
}

#[tokio::test]
async fn requires_both_devices_and_scopes_status_and_revocation() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let url = server(&dir).await?;
    let host = Device::login(&url, "macos", 1, "u").await?;
    let peer = Device::login(&url, "windows", 2, "u").await?;
    let tablet = Device::login(&url, "ios", 3, "u").await?;
    let phone = Device::login(&url, "android", 4, "u").await?;
    let foreign = Device::login(&url, "android", 4, "v").await?;
    let headless = Device::login(&url, "linux-headless", 5, "u").await?;
    for d in [&host, &peer, &headless] {
        d.share().await?;
    }
    tablet.pulse(false).await?;
    host.invite(&tablet, StatusCode::CONFLICT).await?;
    for d in [&tablet, &phone, &foreign] {
        d.pulse(true).await?;
    }
    host.invite(&foreign, StatusCode::NOT_FOUND).await?;
    host.invite(&peer, StatusCode::NOT_FOUND).await?;
    headless.invite(&tablet, StatusCode::NOT_FOUND).await?;
    assert_eq!(host.status(&tablet).await?["ready"], true);
    host.invite(&tablet, StatusCode::NO_CONTENT).await?;
    host.invite(&phone, StatusCode::CONFLICT).await?;
    peer.invite(&tablet, StatusCode::CONFLICT).await?;
    let offer = tablet.pulse(true).await?["wirelessDisplay"].clone();
    assert_eq!(offer["device"], host.id);
    assert_eq!(offer["platform"], "macos");
    assert!(tablet.pulse(false).await?.get("wirelessDisplay").is_none());
    assert!(host.pulse(false).await?["grants"]
        .as_array()
        .unwrap()
        .is_empty());
    let id = &offer["id"];
    assert_eq!(
        host.status(&tablet).await?,
        json!({"ready":false,"state":"pending","id":id})
    );
    assert_eq!(
        peer.status(&tablet).await?,
        json!({"ready":false,"state":"","id":""})
    );
    for d in [&phone, &foreign, &host] {
        d.action("accept", id, StatusCode::NOT_FOUND).await?;
    }
    tablet.action("connected", id, StatusCode::CONFLICT).await?;
    let grant = tablet.action("accept", id, StatusCode::OK).await?;
    tablet.action("accept", id, StatusCode::CONFLICT).await?;
    assert_eq!(grant["target"], peer_id(&host.id));
    assert_eq!(grant["controller"], peer_id(&tablet.id));
    assert_eq!(grant["wirelessDisplay"], true);
    assert_eq!(host.pulse(false).await?["grants"][0], grant);
    assert_eq!(host.status(&tablet).await?["state"], "connecting");
    tablet
        .action("connected", id, StatusCode::NO_CONTENT)
        .await?;
    assert_eq!(host.status(&tablet).await?["state"], "connected");
    peer.action("stop", id, StatusCode::NOT_FOUND).await?;
    assert_eq!(tablet.renew(&grant).await?, StatusCode::NO_CONTENT);
    host.action("stop", id, StatusCode::NO_CONTENT).await?;
    assert_eq!(tablet.renew(&grant).await?, StatusCode::NOT_FOUND);
    assert_eq!(host.status(&tablet).await?["state"], "");
    assert!(host.pulse(false).await?["grants"]
        .as_array()
        .unwrap()
        .is_empty());
    assert!(!std::fs::read_to_string(dir.path().join("db.json"))?.contains("wirelessDisplay"));
    Ok(())
}

#[tokio::test]
async fn cancellation_failure_and_client_lock_invalidate_the_invitation() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let url = server(&dir).await?;
    let host = Device::login(&url, "linux", 1, "u").await?;
    let phone = Device::login(&url, "android", 2, "u").await?;
    phone.pulse(true).await?;
    host.pulse(false).await?;
    host.invite(&phone, StatusCode::CONFLICT).await?;
    host.share().await?;
    for action in ["stop", "decline", "failed", "lock"] {
        host.invite(&phone, StatusCode::NO_CONTENT).await?;
        let id = phone.pulse(true).await?["wirelessDisplay"]["id"].clone();
        match action {
            "stop" => {
                host.action("stop", &id, StatusCode::NO_CONTENT).await?;
            }
            "decline" => {
                phone.action("decline", &id, StatusCode::NO_CONTENT).await?;
                assert_eq!(host.status(&phone).await?["state"], "declined");
            }
            _ => {
                let grant = phone.action("accept", &id, StatusCode::OK).await?;
                if action == "lock" {
                    host.post(
                        "client-lock",
                        json!({"action":"lock","password":"test-password"}),
                        StatusCode::OK,
                    )
                    .await?;
                    host.invite(&phone, StatusCode::LOCKED).await?;
                    host.action("stop", &id, StatusCode::LOCKED).await?;
                } else {
                    phone.action("failed", &id, StatusCode::NO_CONTENT).await?;
                    assert_eq!(host.status(&phone).await?["state"], "failed");
                }
                assert_eq!(phone.renew(&grant).await?, StatusCode::NOT_FOUND);
            }
        }
        assert!(phone.pulse(true).await?.get("wirelessDisplay").is_none());
        assert!(host.pulse(false).await?["grants"]
            .as_array()
            .unwrap()
            .is_empty());
    }
    Ok(())
}
