#![cfg(any(target_os = "linux", target_os = "macos"))]

use std::{collections::HashMap, os::unix::fs::PermissionsExt, process::Stdio, sync::Arc};

use anyhow::{Context, Result};
use meetdesk::{broker::Broker, protocol::{Network, CONTROLLER_OFFLINE_HEADER}};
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
    let seconds = if request["action"] == "launch" { 12 } else { 8 };
    let response = timeout(Duration::from_secs(seconds), output.next_line())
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
    case "$config" in
        *'"tool":"control"'*) echo "$$" >> "$(dirname "$0")/control-pids" ;;
    esac
    while IFS= read -r command; do
        if [ "$command" = activate ]; then
            touch "$(dirname "$0")/viewer-activated"
        elif [ "${command#app:}" != "$command" ]; then
            printf '%s' "${command#app:}" > "$(dirname "$0")/launched-app"
        elif [ "$command" = grantPending ] || [ "$command" = grantResumed ]; then
            printf '%s\n' "$command" >> "$(dirname "$0")/grant-events"
        elif [ "${command#grant:}" != "$command" ]; then
            echo updated >> "$(dirname "$0")/grant-events"
            printf '%s' "${command#grant:}" > "$(dirname "$0")/updated-grant"
        fi
    done
    case "$config" in
        *'"tool":"control"'*) touch "$(dirname "$0")/control-ended" ;;
    esac
fi
cat >/dev/null
touch "$(dirname "$0")/stopped-$$"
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
    let stall_renewal = Arc::new(std::sync::Mutex::new(String::new()));
    let stalled = stall_renewal.clone();
    let dropped = Arc::new(tokio::sync::Notify::new());
    let signal = dropped.clone();
    let offline = Arc::new(tokio::sync::Notify::new());
    let rejected = offline.clone();
    let legacy_conflict = Arc::new(std::sync::atomic::AtomicBool::new(true));
    let hold_conflict = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let hold = hold_conflict.clone();
    let session_rejected = Arc::new(tokio::sync::Notify::new());
    let session_signal = session_rejected.clone();
    let pulse_sent = Arc::new(tokio::sync::Notify::new());
    let resume = pulse_sent.clone();
    let first_stall = Arc::new(std::sync::atomic::AtomicBool::new(true));
    let throttle = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let throttle_request = throttle.clone();
    let sharing_unavailable = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let block_sharing = sharing_unavailable.clone();
    let router = Arc::new(Broker::new(
        HashMap::from([("owner".into(), "test-password".into())]),
        network,
        folder.path().join("devices.json"),
    )?)
    .routes()
    .layer(axum::middleware::from_fn(move |req: axum::extract::Request, next: axum::middleware::Next| {
        let code = status.load(std::sync::atomic::Ordering::Relaxed);
        let sharing_down = req.uri().path() == "/v1/sharing"
            && block_sharing.load(std::sync::atomic::Ordering::Relaxed);
        let stall = req.method() == "GET" && req.uri().path() == *stalled.lock().unwrap();
        let unavailable = stall && first_stall.swap(false, std::sync::atomic::Ordering::Relaxed);
        let limited = req.method() == "POST" && req.uri().path() == "/v1/sessions"
            && throttle_request.swap(false, std::sync::atomic::Ordering::Relaxed);
        let signal = signal.clone();
        let rejected = rejected.clone();
        let hold_response = req.method() == "POST" && req.uri().path() == "/v1/sessions"
            && hold.swap(false, std::sync::atomic::Ordering::Relaxed);
        let session_signal = session_signal.clone();
        let resume = resume.clone();
        let legacy_conflict = legacy_conflict.clone();
        async move {
            use axum::response::IntoResponse;
            if sharing_down {
                return StatusCode::SERVICE_UNAVAILABLE.into_response();
            }
            if limited {
                return StatusCode::TOO_MANY_REQUESTS.into_response();
            }
            if unavailable {
                return StatusCode::SERVICE_UNAVAILABLE.into_response();
            }
            if stall {
                signal.notify_one();
                sleep(Duration::from_secs(7)).await;
                return StatusCode::REQUEST_TIMEOUT.into_response();
            }
            if req.uri().path() == "/v1/login" && code != 200 {
                StatusCode::from_u16(code).unwrap().into_response()
            } else {
                let sharing = req.uri().path() == "/v1/sharing";
                let mut response = next.run(req).await;
                if hold_response && response.status() == StatusCode::CONFLICT {
                    session_signal.notify_one();
                    resume.notified().await;
                } else if response.headers().contains_key(CONTROLLER_OFFLINE_HEADER)
                    && legacy_conflict.swap(false, std::sync::atomic::Ordering::Relaxed)
                {
                    // Simulate a legacy broker for the delayed-pulse case.
                    response.headers_mut().remove(CONTROLLER_OFFLINE_HEADER);
                }
                if sharing && response.status() == StatusCode::CONFLICT {
                    rejected.notify_one();
                }
                response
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
            "action":"login", "server":base, "username":"owner", "password":"test-password",
            "remember":cfg!(target_os = "macos")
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
    // Start sharing before the first heartbeat. Wait for a real 409 from the
    // broker, then let the host come online without another UI action.
    let first_pulse = async {
        timeout(Duration::from_secs(3), offline.notified()).await?;
        client
            .post(format!("{base}/v1/pulse"))
            .bearer_auth(token)
            .json(&json!({"signaling_online":true}))
            .send()
            .await?
            .error_for_status()?;
        Ok::<_, anyhow::Error>(())
    };
    let (sharing, ()) = tokio::try_join!(
        exchange(&mut input, &mut output, json!({"action":"setSharing", "enabled":true})),
        first_pulse
    )?;
    assert_eq!(sharing["devices"][0]["sharing"], true);
    assert!(sharing["notice"].as_str().unwrap_or_default().is_empty());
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

    // The remote may already be visible while our own signaling host is starting.
    // First simulate a legacy broker without an offline hint. Then use the
    // explicit hint with a seven-second registration cooldown before the pulse.
    for delay_ms in [450, 7450] {
        client.post(format!("{base}/v1/pulse")).bearer_auth(token)
            .json(&json!({"signaling_online":false})).send().await?.error_for_status()?;
        let (launched, online) = tokio::join!(
            exchange(&mut input, &mut output, json!({"action":"launch", "device":id, "mode":"view"})),
            async {
                sleep(Duration::from_millis(delay_ms)).await;
                client.post(format!("{base}/v1/pulse")).bearer_auth(token)
                    .json(&json!({"signaling_online":true})).send().await?.error_for_status()
            }
        );
        online?;
        assert!(launched?["notice"].is_null());
        let pulse: Value = client.post(format!("{base}/v1/pulse")).bearer_auth(remote_token)
            .json(&json!({"signaling_online":true})).send().await?.error_for_status()?.json().await?;
        assert_eq!(pulse["grants"][0]["mode"], "view");
    }
    // Deliver the next rejection only after the online pulse. The viewer's
    // first devices query can no longer see the original offline state.
    client.post(format!("{base}/v1/pulse")).bearer_auth(token)
        .json(&json!({"signaling_online":false})).send().await?.error_for_status()?;
    hold_conflict.store(true, std::sync::atomic::Ordering::Relaxed);
    let (control, online) = tokio::join!(
        exchange(&mut input, &mut output, json!({"action":"launch", "device":id, "mode":"control"})),
        async {
            timeout(Duration::from_secs(3), session_rejected.notified()).await?;
            let result = client.post(format!("{base}/v1/pulse")).bearer_auth(token)
                .json(&json!({"signaling_online":true})).send().await;
            pulse_sent.notify_one();
            result?.error_for_status()?;
            Ok::<_, anyhow::Error>(())
        }
    );
    online?;
    assert!(control?["notice"].is_null());
    let pulse: Value = client.post(format!("{base}/v1/pulse")).bearer_auth(remote_token)
        .json(&json!({"signaling_online":true})).send().await?.error_for_status()?.json().await?;
    assert_eq!(pulse["grants"][0]["mode"], "control");
    let duplicate = client.post(format!("{base}/v1/sessions")).bearer_auth(token)
        .json(&json!({"target":id,"mode":"control"})).send().await?;
    assert_eq!(duplicate.status(), StatusCode::CONFLICT);
    assert!(!duplicate.headers().contains_key(CONTROLLER_OFFLINE_HEADER));
    // Going offline revoked the first view lease.
    for mode in ["view", "files", "tunnel", "terminal"] {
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

    // Simulate the controller going offline. Keep the host online while the
    // broker expires its grants, then restore controller presence.
    let pids = folder.path().join("control-pids");
    let original = std::fs::read_to_string(&pids)?;
    assert_eq!(original.lines().count(), 1);
    let old = pulse["grants"].as_array().unwrap().iter()
        .find(|g| g["mode"] == "control").unwrap()["id"].as_str().unwrap();
    *stall_renewal.lock().unwrap() = format!("/v1/sessions/{old}");
    timeout(Duration::from_secs(6), dropped.notified()).await?;
    let heartbeat = |token: &str| client.post(format!("{base}/v1/pulse"))
        .bearer_auth(token).json(&json!({"signaling_online":true}));
    for _ in 0..7 {
        heartbeat(remote_token).send().await?.error_for_status()?;
        sleep(Duration::from_secs(2)).await;
    }
    let expired: Value = heartbeat(remote_token).send().await?.error_for_status()?.json().await?;
    assert!(expired["grants"].as_array().unwrap().is_empty());
    heartbeat(token).send().await?.error_for_status()?;
    // The first replacement grant is rate limited after the outage.
    throttle.store(true, std::sync::atomic::Ordering::Relaxed);
    stall_renewal.lock().unwrap().clear();
    timeout(Duration::from_secs(10), async {
        loop {
            let pulse: Value = heartbeat(remote_token).send().await?.error_for_status()?.json().await?;
            let grants = pulse["grants"].as_array().unwrap();
            if !grants.is_empty() {
                assert_eq!(grants.len(), 1);
                assert_eq!(grants[0]["mode"], "control");
                assert_ne!(grants[0]["id"], old);
                let updated = std::fs::read(folder.path().join("updated-grant")).ok()
                    .and_then(|data| serde_json::from_slice::<Value>(&data).ok());
                if updated.is_none() {
                    sleep(Duration::from_millis(50)).await;
                    continue;
                }
                assert!(!throttle.load(std::sync::atomic::Ordering::Relaxed));
                assert_eq!(updated.unwrap()["id"], grants[0]["id"]);
                assert_eq!(std::fs::read_to_string(folder.path().join("grant-events"))?,
                           "grantPending\nupdated\n");
                assert_eq!(std::fs::read_to_string(&pids)?, original);
                return Ok::<_, anyhow::Error>(());
            }
            sleep(Duration::from_millis(250)).await;
        }
    }).await??;

    // Only the host loses signaling. The controller can still renew over HTTP,
    // so it must distinguish a host interruption from an explicit revocation.
    let updated: Value = serde_json::from_slice(&std::fs::read(folder.path().join("updated-grant"))?)?;
    client.post(format!("{base}/v1/pulse")).bearer_auth(remote_token)
        .json(&json!({"signaling_online":false})).send().await?.error_for_status()?;
    heartbeat(token).send().await?.error_for_status()?;
    timeout(Duration::from_secs(5), async {
        loop {
            assert!(!folder.path().join("control-ended").is_file(), "host outage closed viewer");
            if std::fs::read_to_string(folder.path().join("grant-events")).unwrap_or_default()
                == "grantPending\nupdated\ngrantPending\n" { break; }
            sleep(Duration::from_millis(50)).await;
        }
    }).await?;
    let before: Value = heartbeat(remote_token).send().await?.error_for_status()?.json().await?;
    assert!(before["grants"].as_array().unwrap().is_empty());
    let current = timeout(Duration::from_secs(6), async {
        loop {
            let data = std::fs::read(folder.path().join("updated-grant")).unwrap_or_default();
            if let Ok(next) = serde_json::from_slice::<Value>(&data) {
                if next["id"] != updated["id"] { break next; }
            }
            sleep(Duration::from_millis(50)).await;
        }
    }).await?;
    assert_eq!(current["mode"], "control");
    assert_eq!(std::fs::read_to_string(&pids)?, original);
    // A missing grant without a preceding outage must end the viewer.
    let current = current["id"].as_str().context("missing renewed grant ID")?;
    client.delete(format!("{base}/v1/sessions/{current}"))
        .bearer_auth(token).send().await?.error_for_status()?;
    timeout(Duration::from_secs(5), async {
        while !folder.path().join("control-ended").is_file() {
            sleep(Duration::from_millis(50)).await;
        }
    }).await?;
    assert_eq!(std::fs::read_to_string(folder.path().join("grant-events"))?,
               "grantPending\nupdated\ngrantPending\nupdated\n");

    // A live broker can still lose the sharing endpoint. A failed disable
    // must stop local hosting and be acknowledged before the host restarts.
    heartbeat(token).send().await?.error_for_status()?;
    let active = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
    assert_eq!(active["devices"][0]["sharing"], true);
    assert_eq!(active["sharingIntent"], "restore");
    let pid = std::fs::read_to_string(&host_pid)?;
    sharing_unavailable.store(true, std::sync::atomic::Ordering::Relaxed);
    let stopped = exchange(&mut input, &mut output, json!({"action":"setSharing","enabled":false})).await?;
    assert_eq!(stopped["devices"][0]["sharing"], false);
    assert_eq!(stopped["sharingIntent"], "disabling");
    assert!(folder.path().join(format!("stopped-{}", pid.trim())).exists());
    let blocked = exchange(&mut input, &mut output, json!({"action":"setSharing","enabled":true})).await?;
    assert_eq!(blocked["sharingIntent"], "disabling");
    let pending = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
    assert_eq!(pending["sharingIntent"], "disabling");
    assert_eq!(std::fs::read_to_string(&host_pid)?, pid);
    sharing_unavailable.store(false, std::sync::atomic::Ordering::Relaxed);
    let synced = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
    assert_eq!(synced["sharingIntent"], "followServer");
    assert_eq!(synced["devices"][0]["sharing"], false);
    timeout(Duration::from_secs(3), async {
        while !std::fs::read_to_string(&host_pid).is_ok_and(|cur| !cur.trim().is_empty() && cur != pid) {
            sleep(Duration::from_millis(20)).await;
        }
    }).await?;
    let presence: Value = heartbeat(token).send().await?.error_for_status()?.json().await?;
    assert_eq!(presence["sharing"], false);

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
        assert_eq!(saved_login.metadata()?.permissions().mode() & 0o777, 0o600);
        drop(input);
        assert!(timeout(Duration::from_secs(9), core.wait()).await??.success());
        core = start_core()?;
        input = core.stdin.take().unwrap();
        output = BufReader::new(core.stdout.take().unwrap()).lines();
        let initial = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
        assert_eq!(initial["savedLogin"], json!({"server":base, "username":"owner"}));
    }
    let password = if cfg!(target_os = "macos") { "" } else { "test-password" };
    let signed_in = exchange(
        &mut input,
        &mut output,
        json!({"action":"login", "server":base, "username":"owner", "password":password}),
    )
    .await?;
    #[cfg(target_os = "macos")]
    assert!(!folder.path().join("saved-login.json").exists());
    assert_eq!(signed_in["account"]["username"], "owner");
    let expired_token = next_host_token(&host_settings, token).await?;
    client.post(format!("{base}/v1/logout")).bearer_auth(&expired_token)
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
    login_status.store(401, std::sync::atomic::Ordering::Relaxed);
    let denied = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
    assert!(denied["account"].is_null());
    assert!(denied["notice"].as_str().unwrap().contains("登录凭据"));

    // Re-establish a session to verify shutdown still revokes its live token.
    login_status.store(200, std::sync::atomic::Ordering::Relaxed);
    let result = exchange(&mut input, &mut output, json!({"action":"login","server":base,
        "username":"owner","password":"test-password"})).await?;
    assert_eq!(result["account"], signed_in["account"]);
    let final_token = next_host_token(&host_settings, &renewed_token).await?;
    // A new process must not start the host until the broker acknowledges
    // a disable left pending by the previous login.
    sharing_unavailable.store(true, std::sync::atomic::Ordering::Relaxed);
    let pending = exchange(&mut input, &mut output, json!({"action":"setSharing","enabled":false})).await?;
    assert_eq!(pending["sharingIntent"], "disabling");
    let stopped_pid = std::fs::read_to_string(&host_pid)?;
    drop(input);
    assert!(timeout(Duration::from_secs(9), core.wait())
        .await??
        .success());
    let revoked = client
        .get(format!("{base}/v1/devices"))
        .bearer_auth(&final_token)
        .send()
        .await?;
    assert_eq!(revoked.status(), StatusCode::UNAUTHORIZED);
    let mut resumed = start_core()?;
    let mut input = resumed.stdin.take().unwrap();
    let mut output = BufReader::new(resumed.stdout.take().unwrap()).lines();
    let result = exchange(&mut input, &mut output, json!({"action":"login","server":base,
        "username":"owner","password":"test-password"})).await?;
    assert_eq!(result["account"], signed_in["account"]);
    assert_eq!(result["sharingIntent"], "disabling");
    assert!(result["connectionNotice"].as_str().unwrap().contains("重新登录"));
    assert_eq!(std::fs::read_to_string(&host_pid)?, stopped_pid);
    sharing_unavailable.store(false, std::sync::atomic::Ordering::Relaxed);
    let synced = exchange(&mut input, &mut output, json!({"action":"refresh"})).await?;
    assert_eq!(synced["sharingIntent"], "followServer");
    let resumed_token = next_host_token(&host_settings, &final_token).await?;
    assert!(!std::fs::read_dir(folder.path())?.any(|item| {
        item.unwrap().file_name().to_string_lossy().starts_with("pending-disable-")
    }));
    let presence: Value = heartbeat(&resumed_token).send().await?.error_for_status()?.json().await?;
    assert_eq!(presence["sharing"], false);
    drop(input);
    assert!(timeout(Duration::from_secs(9), resumed.wait()).await??.success());
    server.abort();
    Ok(())
}
