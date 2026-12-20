use std::{collections::HashMap, path::Path, sync::Arc};

use anyhow::Result;
use meetdesk::{broker::Broker, protocol::Network};
use reqwest::{Client, Method, StatusCode};
use serde_json::{json, Value};

async fn server(path: &Path) -> Result<(String, tokio::task::JoinHandle<()>)> {
    let network: Network = serde_json::from_value(json!({
        "rendezvous":"127.0.0.1:21116", "relay":"127.0.0.1:21117",
        "key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    }))?;
    let broker = Broker::new(
        HashMap::from([("u".into(), "test".into())]),
        network,
        path.into(),
    )?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("http://{}/v1", listener.local_addr()?);
    Ok((
        url,
        tokio::spawn(async move {
            axum::serve(listener, Arc::new(broker).routes())
                .await
                .unwrap()
        }),
    ))
}

struct Device {
    client: Client,
    base: String,
    token: String,
    id: String,
    status: Value,
}
impl Device {
    async fn login(base: &str, install: u8) -> Result<Self> {
        let client = Client::new();
        let login: Value = client
            .post(format!("{base}/login"))
            .json(&json!({
                "username":"u","password":"test","installKey":format!("{install:064x}"),
                "name":"测试","platform":"macos","arch":"arm64"
            }))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        Ok(Self {
            client,
            base: base.to_owned(),
            token: login["token"].as_str().unwrap().into(),
            id: login["deviceId"].as_str().unwrap().into(),
            status: login["clientLock"].clone(),
        })
    }
    fn req(&self, method: Method, path: &str) -> reqwest::RequestBuilder {
        self.client
            .request(method, format!("{}/{path}", self.base))
            .bearer_auth(&self.token)
    }
    async fn pulse(&self) -> Result<Value> {
        Ok(self
            .req(Method::POST, "pulse")
            .json(&json!({"signaling_online":true}))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?)
    }
    async fn share(&self) -> Result<()> {
        self.pulse().await?;
        self.req(Method::PUT, "sharing")
            .json(&json!({"enabled":true}))
            .send()
            .await?
            .error_for_status()?;
        Ok(())
    }
    async fn change(&self, data: Value, status: StatusCode) -> Result<()> {
        let reply = self
            .req(Method::POST, "client-lock")
            .json(&data)
            .send()
            .await?;
        assert_eq!(reply.status(), status);
        if status == StatusCode::OK {
            let body: Value = reply.json().await?;
            assert_eq!(
                body,
                json!({"configured":true,"locked":data["action"]=="lock"})
            );
        }
        Ok(())
    }
    async fn start(&self, target: &Device, mode: &str) -> Result<String> {
        let grant: Value = self
            .req(Method::POST, "sessions")
            .json(&json!({"target":target.id,"mode":mode}))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        Ok(grant["id"].as_str().unwrap().into())
    }
}

#[tokio::test]
async fn locked_device_is_host_only_across_logins_and_restarts() -> Result<()> {
    let folder = tempfile::tempdir()?;
    let db = folder.path().join("devices.json");
    let (base, task) = server(&db).await?;
    let a = Device::login(&base, 1).await?;
    let b = Device::login(&base, 2).await?;
    assert_eq!(a.status, json!({"locked":false,"configured":false}));
    a.share().await?;
    b.share().await?;
    let outgoing = a.start(&b, "control").await?;
    let incoming = b.start(&a, "terminal").await?;
    a.change(json!({"action":"lock"}), StatusCode::BAD_REQUEST)
        .await?;
    a.change(
        json!({"action":"lock","password":"12345678","deviceId":b.id}),
        StatusCode::UNPROCESSABLE_ENTITY,
    )
    .await?;
    a.change(
        json!({"action":"lock","password":"test-only-锁定"}),
        StatusCode::OK,
    )
    .await?;
    let stored = std::fs::read_to_string(&db)?;
    assert!(stored.contains("$argon2id$") && !stored.contains("test-only-"));
    let pulse = a.pulse().await?;
    assert_eq!(pulse["clientLock"]["locked"], true);
    assert_eq!(pulse["grants"][0]["id"], incoming);
    assert!(b.pulse().await?["grants"].as_array().unwrap().is_empty());
    b.req(Method::GET, &format!("sessions/{incoming}"))
        .send()
        .await?
        .error_for_status()?;
    let ice = format!("sessions/{incoming}/ice");
    let offer = json!({"attempt":"a".repeat(32),"endpoint":"webrtc://example"});
    b.req(Method::PUT, &ice)
        .json(&offer)
        .send()
        .await?
        .error_for_status()?;
    let mut answer = offer.clone();
    answer["key"] = json!("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=");
    a.req(Method::POST, &ice)
        .json(&answer)
        .send()
        .await?
        .error_for_status()?;
    assert_eq!(
        b.req(Method::GET, &ice)
            .send()
            .await?
            .json::<Value>()
            .await?,
        answer
    );
    for (method, path, data) in [
        (Method::GET, "devices".into(), None),
        (Method::POST, "logout".into(), None),
        (
            Method::PUT,
            "sharing".into(),
            Some(json!({"enabled":false})),
        ),
        (Method::GET, format!("devices/{}/wallpaper", b.id), None),
        (Method::PUT, format!("devices/{}/wallpaper", a.id), None),
        (
            Method::PUT,
            format!("devices/{}", b.id),
            Some(json!({"name":"改名"})),
        ),
        (Method::DELETE, format!("devices/{}", b.id), None),
        (Method::GET, format!("sessions/{outgoing}"), None),
        (Method::GET, format!("sessions/{outgoing}/direct"), None),
        (
            Method::PUT,
            format!("sessions/{outgoing}/direct"),
            Some(json!({"p2p":true})),
        ),
        (Method::PUT, format!("sessions/{outgoing}/ice"), Some(offer)),
        (Method::GET, format!("sessions/{outgoing}/ice"), None),
        (Method::DELETE, format!("sessions/{incoming}"), None),
    ] {
        let mut req = a.req(method, &path);
        if let Some(data) = data {
            req = req.json(&data);
        }
        assert_eq!(req.send().await?.status(), StatusCode::LOCKED, "{path}");
    }
    for mode in ["view", "control", "terminal", "files", "tunnel"] {
        let res = a
            .req(Method::POST, "sessions")
            .json(&json!({"target":b.id,"mode":mode}))
            .send()
            .await?;
        assert_eq!(res.status(), StatusCode::LOCKED);
    }
    b.start(&a, "control").await?;
    let list = b.req(Method::GET, "devices").send().await?.text().await?;
    assert!(!list.contains("clientLock") && !list.contains("argon2"));
    assert_eq!(
        b.req(Method::DELETE, &format!("devices/{}", a.id))
            .send()
            .await?
            .status(),
        StatusCode::CONFLICT
    );
    a.change(
        json!({"action":"setPassword","password":"override123"}),
        StatusCode::LOCKED,
    )
    .await?;
    b.change(
        json!({"action":"lock","password":"other-password"}),
        StatusCode::OK,
    )
    .await?;
    let a2 = Device::login(&base, 1).await?;
    assert_eq!(a2.status["locked"], true);
    assert_eq!(
        a2.req(Method::GET, "devices").send().await?.status(),
        StatusCode::LOCKED
    );
    assert_eq!(
        a.req(Method::GET, "client-lock").send().await?.status(),
        StatusCode::UNAUTHORIZED
    );
    task.abort();
    let (base, task) = server(&db).await?;
    let a = Device::login(&base, 1).await?;
    let b = Device::login(&base, 2).await?;
    assert_eq!(a.pulse().await?["sharing"], true);
    a.change(
        json!({"action":"unlock","password":"other-password"}),
        StatusCode::FORBIDDEN,
    )
    .await?;
    a.change(
        json!({"action":"unlock","password":"test-only-锁定"}),
        StatusCode::OK,
    )
    .await?;
    a.req(Method::GET, "devices")
        .send()
        .await?
        .error_for_status()?;
    assert_eq!(
        b.req(Method::GET, "devices").send().await?.status(),
        StatusCode::LOCKED
    );
    a.change(json!({"action":"lock"}), StatusCode::OK).await?;
    task.abort();
    Ok(())
}

#[tokio::test]
async fn password_changes_are_verified_and_attempt_limit_survives_relogin() -> Result<()> {
    let folder = tempfile::tempdir()?;
    let (base, task) = server(&folder.path().join("devices.json")).await?;
    let a = Device::login(&base, 1).await?;
    for password in ["short", "         ", "abc\t12345678", &"密".repeat(129)] {
        a.change(
            json!({"action":"setPassword","password":password}),
            StatusCode::BAD_REQUEST,
        )
        .await?;
    }
    a.change(
        json!({"action":"setPassword","password":"first123"}),
        StatusCode::OK,
    )
    .await?;
    a.change(
        json!({"action":"setPassword","password":"second123"}),
        StatusCode::FORBIDDEN,
    )
    .await?;
    a.change(
        json!({"action":"setPassword","password":"second123","currentPassword":"first123"}),
        StatusCode::OK,
    )
    .await?;
    a.change(
        json!({"action":"lock","password":"first123"}),
        StatusCode::CONFLICT,
    )
    .await?;
    a.change(json!({"action":"lock"}), StatusCode::OK).await?;
    assert_eq!(a.pulse().await?["sharing"], false);
    a.change(
        json!({"action":"unlock","password":"first123"}),
        StatusCode::FORBIDDEN,
    )
    .await?;
    a.change(
        json!({"action":"unlock","password":"second123"}),
        StatusCode::OK,
    )
    .await?;
    a.change(json!({"action":"lock"}), StatusCode::OK).await?;
    for _ in 0..5 {
        a.change(
            json!({"action":"unlock","password":"wrong"}),
            StatusCode::FORBIDDEN,
        )
        .await?;
    }
    let a = Device::login(&base, 1).await?;
    a.change(
        json!({"action":"unlock","password":"wrong"}),
        StatusCode::TOO_MANY_REQUESTS,
    )
    .await?;
    task.abort();
    Ok(())
}

#[tokio::test]
async fn failed_persistence_never_releases_a_locked_device() -> Result<()> {
    let folder = tempfile::tempdir()?;
    let db = folder.path().join("devices.json");
    let (base, task) = server(&db).await?;
    let a = Device::login(&base, 1).await?;
    a.change(
        json!({"action":"lock","password":"only-fixture"}),
        StatusCode::OK,
    )
    .await?;
    // A directory at the persistence destination makes the atomic replace fail.
    let backup = folder.path().join("copy.json");
    std::fs::rename(&db, &backup)?;
    std::fs::create_dir(&db)?;
    let unlock = json!({"action":"unlock","password":"only-fixture"});
    a.change(unlock.clone(), StatusCode::INTERNAL_SERVER_ERROR)
        .await?;
    assert_eq!(
        a.req(Method::GET, "devices").send().await?.status(),
        StatusCode::LOCKED
    );
    assert_eq!(a.pulse().await?["clientLock"]["locked"], true);
    std::fs::remove_dir(&db)?;
    std::fs::rename(backup, db)?;
    a.change(unlock, StatusCode::OK).await?;
    task.abort();
    Ok(())
}
