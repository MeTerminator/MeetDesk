#![cfg(any(target_os = "linux", target_os = "macos"))]

use std::{collections::HashMap, os::unix::fs::PermissionsExt, process::Stdio, sync::Arc};

use anyhow::{Context, Result};
use meetdesk::{broker::Broker, protocol::Network};
use reqwest::{Client, StatusCode};
use serde_json::{json, Value};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    process::{ChildStdin, ChildStdout, Command},
    time::{sleep, timeout, Duration},
};

async fn exchange(
    input: &mut ChildStdin,
    output: &mut Lines<BufReader<ChildStdout>>,
    request: Value,
) -> Result<Value> {
    let mut data = serde_json::to_vec(&request)?;
    data.push(b'\n');
    input.write_all(&data).await?;
    let response = timeout(Duration::from_secs(8), output.next_line())
        .await??
        .context("desktop core closed its response pipe")?;
    Ok(serde_json::from_str(&response)?)
}

async fn next_host_token(settings: &std::path::Path, previous: &str) -> Result<String> {
    Ok(timeout(Duration::from_secs(3), async {
        loop {
            let token = std::fs::read(settings).ok()
                .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
                .and_then(|value| value["token"].as_str().map(str::to_owned));
            if let Some(token) = token.filter(|token| token != previous) {
                break token;
            }
            sleep(Duration::from_millis(20)).await;
        }
    }).await?)
}

#[tokio::test]
async fn desktop_pipe_preserves_local_settings_and_revokes_session_on_close() -> Result<()> {
    let folder = tempfile::tempdir()?;
    let engine = folder.path().join("engine");
    let host_settings = folder.path().join("host-settings.json");
    let host_pid = folder.path().join("host-pid");
    std::fs::write(
        &engine,
        r#"#!/bin/sh
IFS= read -r config
if [ "$1" = host ]; then
    printf '%s\n' "$config" > "$(dirname "$0")/host-settings.json"
    printf '%s\n' "$$" > "$(dirname "$0")/host-pid"
else
    IFS= read -r grant
    case "$config" in
        *'"start_menu":"list:'*) printf '%s\n' "$config" > "$(dirname "$0")/app-catalog"; exit 0 ;;
    esac
    case "$config" in
        *'"power":"restart"'*) operation=restart ;;
        *'"power":"shutdown"'*) operation=shutdown ;;
        *) operation= ;;
    esac
    if [ -n "$operation" ]; then
        if [ -f "$(dirname "$0")/power-fail" ]; then exit 1; fi
        printf '%s\n' "$grant" > "$(dirname "$0")/power-$operation"
        exit 0
    fi
    while IFS= read -r command; do
        if [ "$command" = activate ]; then
            touch "$(dirname "$0")/viewer-activated"
        elif [ "${command#app:}" != "$command" ]; then
            printf '%s' "${command#app:}" > "$(dirname "$0")/launched-app"
        fi
    done
fi
cat >/dev/null
"#,
    )?;
    std::fs::set_permissions(&engine, std::fs::Permissions::from_mode(0o700))?;
    let shortcuts = folder.path().join("desktop-shortcuts.json");

    let network: Network = serde_json::from_value(json!({
        "rendezvous": "127.0.0.1:21116", "relay": "127.0.0.1:21117",
        "key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    }))?;
    let login_status = Arc::new(std::sync::atomic::AtomicU16::new(200));
    let status = login_status.clone();
    let router = Arc::new(Broker::new(
        HashMap::from([("owner".into(), "test-password".into())]),
        network,
        folder.path().join("devices.json"),
    )?)
    .routes()
    .layer(axum::middleware::from_fn(move |req: axum::extract::Request, next: axum::middleware::Next| {
        let code = status.load(std::sync::atomic::Ordering::Relaxed);
        async move {
            use axum::response::IntoResponse;
            if req.uri().path() == "/v1/refresh" && code != 200 {
                StatusCode::from_u16(code).unwrap().into_response()
            } else {
                next.run(req).await
            }
        }
    }));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let base = format!("http://{}", listener.local_addr()?);
    let server = tokio::spawn(async move { axum::serve(listener, router).await });

    let client = Client::new();
    let remote: Value = client
        .post(format!("{base}/v1/login"))
        .json(&json!({"username":"owner", "password":"test-password",
            "installKey":"1".repeat(64), "name":"远程设备", "platform":"windows", "arch":"x86_64"}))
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    let id = remote["deviceId"].as_str().context("missing remote ID")?;
    let remote_token = remote["token"].as_str().context("missing remote token")?;
    std::fs::write(&shortcuts, json!({id: ["files", "view"]}).to_string())?;

    let start_core = || {
        Command::new(env!("CARGO_BIN_EXE_meetdesk"))
            .arg("--data-dir")
            .arg(folder.path())
            .arg("--engine")
            .arg(&engine)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
    };
    let mut core = start_core()?;
    let mut input = core.stdin.take().unwrap();
    let mut output = BufReader::new(core.stdout.take().unwrap()).lines();
    let initial = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
    assert!(initial["account"].is_null());
    assert_eq!(initial["shortcuts"][id], json!(["files", "view"]));

    let signed_in = exchange(
        &mut input,
        &mut output,
        json!({
            "action":"login", "server":base, "username":"owner", "password":"test-password"
        }),
    )
    .await?;
    assert_eq!(signed_in["account"]["username"], "owner");
    assert!(signed_in["account"].get("token").is_none());
    assert_eq!(signed_in["devices"].as_array().unwrap().len(), 2);

    let renamed = exchange(
        &mut input,
        &mut output,
        json!({
            "action":"rename", "device":id, "name":" 客厅 💻 "
        }),
    )
    .await?;
    assert!(renamed["devices"]
        .as_array()
        .unwrap()
        .iter()
        .any(|device| { device["id"] == id && device["name"] == "客厅 💻" }));

    let updated = exchange(
        &mut input,
        &mut output,
        json!({
            "action":"saveShortcuts", "device":id, "modes":["control", "tunnel"]
        }),
    )
    .await?;
    let saved: Value = serde_json::from_slice(&std::fs::read(&shortcuts)?)?;
    assert_eq!(updated["shortcuts"], saved);
    assert_eq!(saved[id], json!(["control", "tunnel"]));

    let host: Value = timeout(Duration::from_secs(3), async {
        loop {
            if let Ok(contents) = std::fs::read(&host_settings) {
                if let Ok(value) = serde_json::from_slice(&contents) {
                    break value;
                }
            }
            sleep(Duration::from_millis(20)).await;
        }
    })
    .await?;
    let token = host["token"].as_str().context("missing local token")?;
    for token in [token, remote_token] {
        client
            .post(format!("{base}/v1/pulse"))
            .bearer_auth(token)
            .json(&json!({"signaling_online":true}))
            .send()
            .await?
            .error_for_status()?;
    }
    let remote_presence: Value = client
        .post(format!("{base}/v1/pulse"))
        .bearer_auth(remote_token)
        .json(&json!({"signaling_online":true}))
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    assert_eq!(remote_presence["sharing"], true);
    client
        .put(format!("{base}/v1/sharing"))
        .bearer_auth(remote_token)
        .json(&json!({"enabled":false}))
        .send()
        .await?
        .error_for_status()?;
    let remote_presence: Value = client
        .post(format!("{base}/v1/pulse"))
        .bearer_auth(remote_token)
        .json(&json!({"signaling_online":true}))
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    assert_eq!(remote_presence["sharing"], false);
    client
        .put(format!("{base}/v1/sharing"))
        .bearer_auth(remote_token)
        .json(&json!({"enabled":true}))
        .send()
        .await?
        .error_for_status()?;
    let sharing = exchange(
        &mut input,
        &mut output,
        json!({
            "action":"setSharing", "enabled":true
        }),
    )
    .await?;
    assert_eq!(sharing["devices"][0]["sharing"], true);
    assert_eq!(sharing["devices"][0]["sharingPreference"], true);
    let cache = std::fs::read_dir(folder.path().join("sharing"))?.next().unwrap()?.path();
    assert_eq!(std::fs::read(&cache)?, b"1");

    for operation in ["restart", "shutdown"] {
        let result = exchange(&mut input, &mut output, json!({
            "action":"power", "device":id, "operation":operation
        })).await?;
        assert_eq!(result.get("powerError"), Some(&Value::Null));
        let path = folder.path().join(format!("power-{operation}"));
        let reply: Value = timeout(Duration::from_secs(3), async {
            loop {
                if let Ok(bytes) = std::fs::read(&path) {
                    if let Ok(value) = serde_json::from_slice(&bytes) {
                        break value;
                    }
                }
                sleep(Duration::from_millis(20)).await;
            }
        }).await?;
        assert_eq!(reply["Ok"]["mode"], "control");
        assert_eq!(reply["Ok"]["target"], format!("m{}", &id[..23]));
        let grant_id = reply["Ok"]["id"].as_str().context("missing power grant")?;
        timeout(Duration::from_secs(3), async {
            loop {
                let pulse: Value = client.post(format!("{base}/v1/pulse"))
                    .bearer_auth(remote_token)
                    .json(&json!({"signaling_online":true})).send().await?
                    .error_for_status()?.json().await?;
                if pulse["grants"].as_array().context("missing grants")?.iter()
                    .all(|grant| grant["id"] != grant_id) {
                    return anyhow::Ok(());
                }
                sleep(Duration::from_millis(20)).await;
            }
        }).await??;
    }

    std::fs::write(folder.path().join("power-fail"), "")?;
    let failed = exchange(&mut input, &mut output, json!({
        "action":"power", "device":id, "operation":"restart"
    })).await?;
    assert!(failed["powerError"].as_str().is_some_and(|message| message.contains("发送失败")));

    // A long sleep expires device presence while the account token is still valid.
    let first_pid = std::fs::read_to_string(&host_pid)?;
    sleep(Duration::from_secs(12)).await;
    let waking = exchange(
        &mut input,
        &mut output,
        json!({"action":"reconnect", "route":{}, "wake":true}),
    ).await?;
    assert_eq!(waking["account"]["deviceId"], signed_in["account"]["deviceId"]);
    assert_eq!(waking["devices"][0]["online"], false);
    timeout(Duration::from_secs(3), async {
        loop {
            if std::fs::read_to_string(&host_pid).is_ok_and(|pid| !pid.is_empty() && pid != first_pid) {
                break;
            }
            sleep(Duration::from_millis(20)).await;
        }
    }).await?;
    assert_eq!(serde_json::from_slice::<Value>(&std::fs::read(&host_settings)?)?["token"], token);
    for token in [token, remote_token] {
        client
            .post(format!("{base}/v1/pulse"))
            .bearer_auth(token)
            .json(&json!({"signaling_online":true}))
            .send()
            .await?
            .error_for_status()?;
    }
    let recovered = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
    assert_eq!(recovered["devices"][0]["online"], true);
    assert_eq!(recovered["devices"][0]["sharing"], true);

    for mode in ["control", "view", "files", "tunnel", "terminal"] {
        let result = exchange(
            &mut input,
            &mut output,
            json!({
                "action":"launch", "device":id, "mode":mode
            }),
        )
        .await?;
        assert!(result["notice"].is_null());
    }
    let reused = exchange(
        &mut input,
        &mut output,
        json!({"action":"launch", "device":id, "mode":"control"}),
    )
    .await?;
    assert!(reused["notice"].is_null());
    let activated = folder.path().join("viewer-activated");
    timeout(Duration::from_secs(3), async {
        while !activated.is_file() {
            sleep(Duration::from_millis(20)).await;
        }
    })
    .await?;
    let app = "a".repeat(64);
    let launch = exchange(&mut input, &mut output,
        json!({"action":"startMenu", "device":id, "app":app})).await?;
    assert!(launch["notice"].is_null());
    timeout(Duration::from_secs(3), async {
        while std::fs::read_to_string(folder.path().join("launched-app")).ok().as_ref() != Some(&app) {
            sleep(Duration::from_millis(20)).await;
        }
    }).await?;
    let pulse: Value = client
        .post(format!("{base}/v1/pulse"))
        .bearer_auth(remote_token)
        .json(&json!({"signaling_online":true}))
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    assert_eq!(pulse["grants"].as_array().unwrap().len(), 5);

    let catalog = format!("list:{}", "b".repeat(32));
    let reply = exchange(&mut input, &mut output,
        json!({"action":"startMenu", "device":id, "app":catalog})).await?;
    assert!(reply["notice"].is_null());
    timeout(Duration::from_secs(3), async {
        loop {
            let config = std::fs::read(folder.path().join("app-catalog")).ok()
                .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
            if config.is_some_and(|c| c["start_menu"] == catalog) { break; }
            sleep(Duration::from_millis(20)).await;
        }
    }).await?;

    let signed_out = exchange(&mut input, &mut output, json!({"action":"logout"})).await?;
    assert!(signed_out["account"].is_null());
    assert!(signed_out["devices"].as_array().unwrap().is_empty());
    let revoked = client
        .get(format!("{base}/v1/devices"))
        .bearer_auth(token)
        .send()
        .await?;
    assert_eq!(revoked.status(), StatusCode::UNAUTHORIZED);

    #[cfg(target_os = "macos")]
    {
        let saved_login = folder.path().join("saved-login.json");
        assert!(!saved_login.exists());
    }
    drop(input);
    assert!(timeout(Duration::from_secs(9), core.wait()).await??.success());
    core = start_core()?;
    input = core.stdin.take().unwrap();
    output = BufReader::new(core.stdout.take().unwrap()).lines();
    let initial = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
    assert!(initial["account"].is_null());
    #[cfg(target_os = "macos")]
    assert!(initial["savedLogin"].is_null());
    // Simulate a stale local cache. The broker still has the saved opt-in.
    std::fs::write(&cache, b"0")?;
    let password = "test-password";
    let signed_in = exchange(
        &mut input,
        &mut output,
        json!({"action":"login", "server":base, "username":"owner", "password":password}),
    )
    .await?;
    #[cfg(target_os = "macos")]
    {
        let file = folder.path().join("saved-login.json");
        assert_eq!(file.metadata()?.permissions().mode() & 0o777, 0o600);
        let saved: Value = serde_json::from_slice(&std::fs::read(file)?)?;
        assert!(saved.get("password").is_none());
        assert!(saved["refresh_token"].as_str().is_some_and(|s| !s.is_empty()));
    }
    assert_eq!(signed_in["account"]["username"], "owner");
    assert_eq!(std::fs::read(&cache)?, b"1");
    let expired_token = next_host_token(&host_settings, token).await?;
    {
        client.post(format!("{base}/v1/pulse")).bearer_auth(&expired_token)
            .json(&json!({"signaling_online":true})).send().await?.error_for_status()?;
        let refreshed = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
        assert_eq!(refreshed["devices"][0]["online"], true);
        assert_eq!(refreshed["devices"][0]["sharing"], true);
        let off = exchange(&mut input, &mut output, json!({"action":"setSharing","enabled":false})).await?;
        assert_eq!(off["devices"][0]["sharing"], false);
        assert_eq!(std::fs::read(&cache)?, b"0");
    }
    client.post(format!("{base}/v1/disconnect")).bearer_auth(&expired_token)
        .send().await?.error_for_status()?;
    for code in [503, 408, 429] {
        login_status.store(code, std::sync::atomic::Ordering::Relaxed);
        let retry = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
        assert_eq!(retry["account"], signed_in["account"]);
        assert_eq!(retry["devicesStale"], true);
    }
    login_status.store(200, std::sync::atomic::Ordering::Relaxed);
    let renewed = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
    assert_eq!(renewed["account"], signed_in["account"]);
    assert_eq!(renewed["devicesStale"], false);
    let renewed_token = next_host_token(&host_settings, &expired_token).await?;
    client.post(format!("{base}/v1/logout")).bearer_auth(&renewed_token)
        .send().await?.error_for_status()?;

    let denied = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
    assert!(denied["account"].is_null());
    assert!(denied["notice"].as_str().unwrap().contains("登录已失效"));

    // A stale local opt-in must never re-enable access on the broker.
    std::fs::write(&cache, b"1")?;
    // Re-establish a session to verify shutdown still revokes its live token.
    login_status.store(200, std::sync::atomic::Ordering::Relaxed);
    let result = exchange(&mut input, &mut output, json!({"action":"login","server":base,
        "username":"owner","password":"test-password"})).await?;
    assert_eq!(result["account"], signed_in["account"]);
    assert_eq!(std::fs::read(&cache)?, b"0");
    let final_token = next_host_token(&host_settings, &renewed_token).await?;
    {
        client.post(format!("{base}/v1/pulse")).bearer_auth(&final_token)
            .json(&json!({"signaling_online":true})).send().await?.error_for_status()?;
        let refreshed = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
        assert_eq!(refreshed["devices"][0]["online"], true);
        assert_eq!(refreshed["devices"][0]["sharing"], false);
    }
    drop(input);
    assert!(timeout(Duration::from_secs(9), core.wait())
        .await??
        .success());
    let revoked = client
        .get(format!("{base}/v1/devices"))
        .bearer_auth(final_token)
        .send()
        .await?;
    assert_eq!(revoked.status(), StatusCode::UNAUTHORIZED);
    #[cfg(target_os = "macos")]
    {
        let mut core = start_core()?;
        let mut input = core.stdin.take().unwrap();
        let mut output = BufReader::new(core.stdout.take().unwrap()).lines();
        let resumed = exchange(&mut input, &mut output, json!({"action":"login","server":base,
            "username":"owner","password":""})).await?;
        assert_eq!(resumed["account"], signed_in["account"]);
        let local = resumed["account"]["deviceId"].as_str().unwrap();
        client.delete(format!("{base}/v1/devices/{local}")).bearer_auth(remote_token)
            .send().await?.error_for_status()?;
        let removed = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
        assert!(removed["account"].is_null() && removed["savedLogin"].is_null());
        assert!(!folder.path().join("saved-login.json").exists());
        drop(input);
        assert!(timeout(Duration::from_secs(9), core.wait()).await??.success());
    }
    server.abort();
    Ok(())
}

#[tokio::test]
async fn desktop_lock_hides_cached_data_and_closes_only_outgoing_sessions() -> Result<()> {
    let folder = tempfile::tempdir()?;
    let path = folder.path();
    let engine = path.join("engine");
    std::fs::write(
        &engine,
        r#"#!/bin/sh
IFS= read -r settings
if [ "$1" = host ]; then
    printf '%s\n' "$settings" > "$(dirname "$0")/host"
else
    IFS= read -r grant
    touch "$(dirname "$0")/viewer"
fi
cat >/dev/null
touch "$(dirname "$0")/$1-stopped"
"#,
    )?;
    std::fs::set_permissions(&engine, std::fs::Permissions::from_mode(0o700))?;
    let network = serde_json::from_value(json!({
        "rendezvous": "127.0.0.1:21116", "relay": "127.0.0.1:21117",
        "key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    }))?;
    let broker = Broker::new(
        HashMap::from([("owner".into(), "test-password".into())]),
        network,
        path.join("devices.json"),
    )?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let base = format!("http://{}", listener.local_addr()?);
    let offline = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let service_offline = offline.clone();
    let router = Arc::new(broker).routes().layer(axum::middleware::from_fn(
        move |req: axum::extract::Request, next: axum::middleware::Next| {
            let down = service_offline.load(std::sync::atomic::Ordering::Relaxed);
            async move {
                use axum::response::IntoResponse;
                if down {
                    StatusCode::SERVICE_UNAVAILABLE.into_response()
                } else {
                    next.run(req).await
                }
            }
        },
    ));
    let task = tokio::spawn(async move { axum::serve(listener, router).await });
    let client = Client::new();
    let remote: Value = client
        .post(format!("{base}/v1/login"))
        .json(&json!({
            "username":"owner","password":"test-password","installKey":"e".repeat(64),
            "name":"other-machine","platform":"windows","arch":"x86_64"
        }))
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    let id = remote["deviceId"].as_str().unwrap();
    let shortcuts = path.join("desktop-shortcuts.json");
    std::fs::write(&shortcuts, json!({id:["files"]}).to_string())?;
    let start = || {
        Command::new(env!("CARGO_BIN_EXE_meetdesk"))
            .arg("--data-dir")
            .arg(path)
            .arg("--engine")
            .arg(&engine)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
    };
    let mut core = start()?;
    let mut input = core.stdin.take().unwrap();
    let mut output = BufReader::new(core.stdout.take().unwrap()).lines();
    let login =
        json!({"action":"login","server":base,"username":"owner","password":"test-password"});
    let initial = exchange(&mut input, &mut output, login.clone()).await?;
    assert_eq!(initial["clientLock"]["configured"], false);
    let token = next_host_token(&path.join("host"), "").await?;
    for bearer in [&token, remote["token"].as_str().unwrap()] {
        client
            .post(format!("{base}/v1/pulse"))
            .bearer_auth(bearer)
            .json(&json!({"signaling_online":true}))
            .send()
            .await?
            .error_for_status()?;
    }
    let refresh = json!({"action":"refresh"});
    exchange(&mut input, &mut output, refresh.clone()).await?;
    let open = json!({"action":"launch","device":id,"mode":"control"});
    let res = exchange(&mut input, &mut output, open.clone()).await?;
    assert!(res["notice"].is_null());
    let password = "fixture-lock-秘密";
    let lock = json!({"action":"lockClient","password":password});
    let res = exchange(&mut input, &mut output, lock).await?;
    assert!(res["notice"].is_null());
    assert_eq!(res["clientLock"]["locked"], true);
    assert!(!res.to_string().contains(password));
    assert!(!std::fs::read_to_string(path.join("client-lock.json"))?.contains(password));
    timeout(Duration::from_secs(2), async {
        while !path.join("viewer-stopped").exists() {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await?;
    assert!(path.join("viewer").exists() && !path.join("host-stopped").exists());
    for command in [
        open,
        json!({"action":"logout"}),
        json!({"action":"saveShortcuts","device":id,"modes":[]}),
        json!({"action":"setLockPassword","password":"replacement"}),
        json!({"action":"unlockClient","password":"wrong"}),
    ] {
        let state = exchange(&mut input, &mut output, command).await?;
        assert_eq!(state["clientLock"]["locked"], true);
        assert_eq!(state["shortcuts"], json!({}));
        assert_eq!(state["devices"], json!([]));
        assert!(state["notice"].is_string());
        assert!(!state.to_string().contains(id));
    }
    let unlock = json!({"action":"unlockClient","password":password});
    offline.store(true, std::sync::atomic::Ordering::Relaxed);
    let res = exchange(&mut input, &mut output, unlock.clone()).await?;
    assert_eq!(res["clientLock"]["locked"], true);
    assert_eq!(res["devicesStale"], true);
    offline.store(false, std::sync::atomic::Ordering::Relaxed);
    drop(input);
    assert!(timeout(Duration::from_secs(6), core.wait())
        .await??
        .success());
    let mut core = start()?;
    let mut input = core.stdin.take().unwrap();
    let mut output = BufReader::new(core.stdout.take().unwrap()).lines();
    let restored = exchange(&mut input, &mut output, refresh).await?;
    assert_eq!(restored["clientLock"]["locked"], true);
    assert_eq!(restored["clientLock"]["canAutoLogin"], true);
    assert_eq!(restored["savedLogin"]["username"], "owner");
    assert_eq!(restored["shortcuts"], json!({}));
    let other =
        json!({"action":"login","username":"different","server":base,"password":"test-password"});
    let res = exchange(&mut input, &mut output, other).await?;
    assert_eq!(res["clientLock"]["locked"], true);
    assert!(res["notice"].as_str().unwrap().contains("原账号"));
    let res = exchange(&mut input, &mut output, login).await?;
    assert_eq!(res["clientLock"]["locked"], true);
    assert_eq!(res["devices"], json!([]));
    let res = exchange(&mut input, &mut output, unlock).await?;
    assert_eq!(res["clientLock"]["locked"], false);
    assert_eq!(res["shortcuts"][id], json!(["files"]));
    assert_eq!(res["devices"].as_array().unwrap().len(), 2);
    assert!(!path.join("client-lock.json").exists());
    let change =
        json!({"action":"setLockPassword","password":"new-secret","currentPassword":password});
    let res = exchange(&mut input, &mut output, change).await?;
    assert!(res["notice"].is_null());
    let res = exchange(&mut input, &mut output, json!({"action":"lockClient"})).await?;
    assert_eq!(res["clientLock"]["locked"], true);
    let res = exchange(
        &mut input,
        &mut output,
        json!({"action":"unlockClient","password":"new-secret"}),
    )
    .await?;
    assert_eq!(res["clientLock"]["locked"], false);
    drop(input);
    assert!(timeout(Duration::from_secs(6), core.wait())
        .await??
        .success());
    task.abort();
    Ok(())
}
