use meetdesk::{broker::Broker, protocol::Network};
use reqwest::{Client, StatusCode};
use serde_json::{json, Value};
use std::{collections::HashMap, sync::Arc};

#[tokio::test]
async fn qr_requires_mobile_approval_and_private_one_time_redemption() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let network: Network = serde_json::from_value(json!({
        "rendezvous":"127.0.0.1:21116","relay":"127.0.0.1:21117",
        "key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    }))?;
    let router = Arc::new(Broker::new(
        HashMap::from([("owner".into(), "pw".into())]),
        network,
        dir.path().join("db.json"),
    )?)
    .routes();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let base = format!("http://{}/v1", listener.local_addr()?);
    let server = tokio::spawn(async move { axum::serve(listener, router).await });
    let client = Client::new();
    let login = |platform: &str, key: u8| {
        client.post(format!("{base}/login")).json(&json!({
        "username":"owner","password":"pw","installKey":format!("{key:064x}"),"platform":platform,"name":"test","arch":"arm64"
    }))
    };
    let phone: Value = login("android", 1)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    let desktop: Value = login("macos", 2)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    let token = phone["token"].as_str().unwrap();
    for mode in ["cancel", "reject", "redeem", "logout"] {
        let ticket: Value = client
            .post(format!("{base}/qr/start"))
            .json(&json!({
                "installKey":format!("{:064x}",2),"name":"Mac","arch":"arm64","platform":"macos"
            }))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        assert_ne!(ticket["code"], ticket["secret"]);
        assert!(ticket["rows"].as_array().unwrap().len() >= 21);
        let scan = |action: &str| {
            client
                .post(format!("{base}/qr/scan"))
                .json(&json!({"code":ticket["code"],"action":action}))
        };
        let poll = |action: &str, secret: &Value| {
            client
                .post(format!("{base}/qr/poll"))
                .json(&json!({"code":ticket["code"],"secret":secret,"action":action}))
        };
        let secret = &ticket["secret"];
        assert_eq!(
            scan("approve").send().await?.status(),
            StatusCode::UNAUTHORIZED
        );
        if mode == "cancel" {
            assert_eq!(
                scan("approve")
                    .bearer_auth(desktop["token"].as_str().unwrap())
                    .send()
                    .await?
                    .status(),
                StatusCode::FORBIDDEN
            );
            poll("cancel", secret).send().await?.error_for_status()?;
        } else if mode == "reject" {
            scan("reject")
                .bearer_auth(token)
                .send()
                .await?
                .error_for_status()?;
        } else {
            let preview: Value = scan("preview")
                .bearer_auth(token)
                .send()
                .await?
                .error_for_status()?
                .json()
                .await?;
            assert_eq!(preview, json!({"name":"Mac","platform":"macos"}));
            assert_eq!(
                poll("redeem", secret).send().await?.status(),
                StatusCode::CONFLICT
            );
            scan("approve")
                .bearer_auth(token)
                .send()
                .await?
                .error_for_status()?;
            assert_eq!(
                poll("redeem", &ticket["code"]).send().await?.status(),
                StatusCode::GONE
            );
            assert_eq!(
                scan("approve").bearer_auth(token).send().await?.status(),
                StatusCode::GONE
            );
            let status: Value = poll("status", secret)
                .send()
                .await?
                .error_for_status()?
                .json()
                .await?;
            assert_eq!(status, json!({"username":"owner"}));
            if mode == "logout" {
                client
                    .post(format!("{base}/logout"))
                    .bearer_auth(token)
                    .send()
                    .await?
                    .error_for_status()?;
            } else {
                let signed: Value = poll("redeem", secret)
                    .send()
                    .await?
                    .error_for_status()?
                    .json()
                    .await?;
                assert_eq!(signed["deviceId"], desktop["deviceId"]);
                assert_ne!(signed["token"], desktop["token"]);
                assert_ne!(signed["refreshToken"], desktop["refreshToken"]);
            }
        }
        assert_eq!(
            poll("redeem", secret).send().await?.status(),
            StatusCode::GONE
        );
    }
    server.abort();
    Ok(())
}
