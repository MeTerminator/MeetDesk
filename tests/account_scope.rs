use std::collections::HashMap;
use std::sync::Arc;

use meetdesk::{broker::Broker, protocol::*};
use reqwest::{Client, StatusCode};
use serde_json::json;
use tokio::{
    self,
    time::{self, Duration, Instant},
};

#[path = "../native/grant_refresh.rs"]
mod grant_refresh;

#[test]
fn ipv6_is_enabled_by_default_and_respects_both_config_spellings() -> anyhow::Result<()> {
    let config = json!({"rendezvous": "test", "relay": "test", "key": "test"});
    assert!(serde_json::from_value::<Network>(config.clone())?.enable_ipv6);
    for key in ["enableIPv6", "enableIpv6"] {
        for enabled in [false, true] {
            let mut value = config.clone();
            value[key] = json!(enabled);
            assert_eq!(
                serde_json::from_value::<Network>(value)?.enable_ipv6,
                enabled
            );
        }
    }
    Ok(())
}

#[tokio::test]
async fn grants_and_registration_are_bound_to_authenticated_accounts() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let network = Network {
        rendezvous: "127.0.0.1:21116".into(),
        relay: "127.0.0.1:21117".into(),
        key: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".into(),
        registration: String::new(),
        websocket: false,
        force_relay: false,
        enable_tcp: None,
        enable_udp: false,
        enable_ipv6: true,
        enable_webrtc: true,
        ice_servers: String::new(),
    };
    let users = HashMap::from([
        ("me".into(), "owner-password".into()),
        ("other".into(), "other-password".into()),
    ]);
    let db = dir.path().join("devices.json");
    let router = Arc::new(Broker::new(users.clone(), network.clone(), db.clone())?).routes();
    let listen = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let base = format!("http://{}/v1", listen.local_addr()?);
    let server = tokio::spawn(async move { axum::serve(listen, router).await });
    let client = Client::new();
    let register = |user: &'static str, install: u8, platform: &str| {
        let request = client.post(format!("{base}/login")).json(&Login {
            username: user.into(),
            password: format!("{}-password", if user == "me" { "owner" } else { user }),
            install_key: format!("{install:064x}"),
            name: format!("{user}-{install}"),
            platform: platform.into(),
            arch: "aarch64".into(),
        });
        async move {
            request
                .send()
                .await?
                .error_for_status()?
                .json::<Welcome>()
                .await
        }
    };
    let a = register("me", 1, "macos").await?;
    let b = register("me", 2, "macos").await?;
    let foreign = register("other", 2, "macos").await?;
    assert_ne!(b.device_id, foreign.device_id);
    for device in [&a, &b, &foreign] {
        let presence: Presence = client
            .post(format!("{base}/pulse"))
            .json(&Pulse {
                signaling_online: true,
                direct: None,
            })
            .bearer_auth(&device.token)
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        assert!(!presence.sharing);
    }
    client
        .put(format!("{base}/sharing"))
        .bearer_auth(&b.token)
        .json(&json!({"enabled":true}))
        .send()
        .await?
        .error_for_status()?;

    let list: Vec<Device> = client
        .get(format!("{base}/devices"))
        .bearer_auth(&a.token)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    assert_eq!(list.len(), 2);
    assert!(list.iter().all(|device| device.id != foreign.device_id));
    // Only the host can publish its cover, and only its account can retrieve it.
    let cover = format!("{base}/devices/{}/wallpaper", b.device_id);
    let preview = "/9j/2Q==";
    assert_eq!(
        client
            .put(&cover)
            .bearer_auth(&a.token)
            .body(preview)
            .send()
            .await?
            .status(),
        StatusCode::NOT_FOUND
    );
    client
        .put(&cover)
        .bearer_auth(&b.token)
        .body(preview)
        .send()
        .await?
        .error_for_status()?;
    assert_eq!(
        client
            .get(&cover)
            .bearer_auth(&a.token)
            .send()
            .await?
            .text()
            .await?,
        preview
    );
    assert_eq!(
        client
            .get(&cover)
            .bearer_auth(&foreign.token)
            .send()
            .await?
            .status(),
        StatusCode::NOT_FOUND
    );
    let devices: Vec<Device> = client
        .get(format!("{base}/devices"))
        .bearer_auth(&a.token)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    assert!(devices
        .iter()
        .any(|d| d.id == b.device_id && d.wallpaper_version.len() == 64));
    assert!(devices
        .iter()
        .any(|d| d.id == a.device_id && d.wallpaper_version.is_empty()));
    let start = Start {
        target: b.device_id.clone(),
        mode: Mode::View,
    };
    let bad = client
        .post(format!("{base}/sessions"))
        .bearer_auth(&foreign.token)
        .json(&start)
        .send()
        .await?;
    assert_eq!(bad.status(), StatusCode::NOT_FOUND);
    let grant: Grant = client
        .post(format!("{base}/sessions"))
        .bearer_auth(&a.token)
        .json(&start)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    let direct_url = format!("{base}/sessions/{}/direct", grant.id);
    let host_offer = DirectHost {
        key: network.key.clone(),
        lan: vec![
            "192.168.20.4:21120".parse()?,
            "[2001:db8::4]:21120".parse()?,
        ],
        mapped: Some("203.0.114.3:21120".parse()?),
    };
    client
        .post(format!("{base}/pulse"))
        .bearer_auth(&b.token)
        .json(&Pulse {
            signaling_online: true,
            direct: Some(host_offer.clone()),
        })
        .send()
        .await?
        .error_for_status()?;
    assert_eq!(
        client
            .get(&direct_url)
            .bearer_auth(&foreign.token)
            .send()
            .await?
            .status(),
        StatusCode::NOT_FOUND
    );
    let lan: DirectHost = client
        .get(&direct_url)
        .bearer_auth(&a.token)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    assert_eq!(lan.lan, host_offer.lan);
    assert_eq!(lan.key, host_offer.key);
    assert!(lan.mapped.is_none());
    let reverse = DirectRequest {
        p2p: true,
        ipv6: Some("[2001:db8::2]:21120".parse()?),
        mapped: Some("204.0.114.2:21120".parse()?),
    };
    let p2p: DirectHost = client
        .put(&direct_url)
        .bearer_auth(&a.token)
        .json(&reverse)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    assert_eq!(p2p.mapped, host_offer.mapped);
    let get_grants = |token: &str| {
        let request = client
            .post(format!("{base}/pulse"))
            .json(&Pulse {
                signaling_online: true,
                direct: None,
            })
            .bearer_auth(token);
        async move {
            request
                .send()
                .await?
                .error_for_status()?
                .json::<Presence>()
                .await
        }
    };
    assert!(get_grants(&foreign.token).await?.grants.is_empty());
    assert!(get_grants(&a.token).await?.grants.is_empty());
    // A new viewer is waiting just after a periodic pulse. The existing worker
    // must fetch a fresh grant before its next tick and wake all pending logins.
    let refresh = grant_refresh::GrantRefresh::new();
    let cache = std::cell::RefCell::new(Vec::<Grant>::new());
    let lookup = || cache.borrow().iter().find(|g| g.id == grant.id).cloned();
    let mut timer = time::interval(Duration::from_secs(1));
    timer.tick().await;
    let mut earliest = Instant::now();
    let started = Instant::now();
    let worker = async {
        refresh.next_pulse(&mut timer, &mut earliest).await;
        let reply = get_grants(&b.token).await?;
        cache.replace(reply.grants.clone());
        refresh.published();
        Ok::<_, reqwest::Error>(reply)
    };
    let (first, second, reply) =
        tokio::join!(refresh.resolve(lookup), refresh.resolve(lookup), worker);
    let for_target = reply?;
    assert_eq!(first.unwrap().id, grant.id);
    assert_eq!(second.unwrap().id, grant.id);
    eprintln!("Two local waiters resumed in {:?}", started.elapsed());
    assert!(
        earliest > started,
        "expected an early pulse, not the periodic tick"
    );
    assert_eq!(for_target.grants[0].secret, grant.secret);
    assert!(for_target.grants[0].mode == Mode::View);
    assert_eq!(for_target.grants[0].controller, peer_id(&a.device_id));
    assert_eq!(for_target.direct_requests[0].0, grant.id);
    assert_eq!(for_target.direct_requests[0].1.ipv6, reverse.ipv6);
    assert_eq!(for_target.direct_requests[0].1.mapped, reverse.mapped);
    assert!(get_grants(&foreign.token).await?.direct_requests.is_empty());

    let ice_url = format!("{base}/sessions/{}/ice", grant.id);
    let offer = IceSignal {
        attempt: "01".repeat(16),
        endpoint: "webrtc://offer".into(),
    };
    assert_eq!(
        client
            .put(&ice_url)
            .bearer_auth(&b.token)
            .json(&offer)
            .send()
            .await?
            .status(),
        StatusCode::NOT_FOUND
    );
    client
        .put(&ice_url)
        .bearer_auth(&a.token)
        .json(&offer)
        .send()
        .await?
        .error_for_status()?;
    assert!(get_grants(&foreign.token).await?.ice_offers.is_empty());
    assert!(get_grants(&a.token).await?.ice_offers.is_empty());
    let pending = get_grants(&b.token).await?.ice_offers;
    assert_eq!(pending[0].0, grant.id);
    assert_eq!(pending[0].1.endpoint, offer.endpoint);
    let mut answer = IceAnswer {
        signal: IceSignal {
            attempt: "02".repeat(16),
            endpoint: "webrtc://answer".into(),
        },
        key: network.key.clone(),
    };
    assert_eq!(
        client
            .post(&ice_url)
            .bearer_auth(&b.token)
            .json(&answer)
            .send()
            .await?
            .status(),
        StatusCode::NOT_FOUND
    );
    answer.signal.attempt = offer.attempt;
    assert_eq!(
        client
            .post(&ice_url)
            .bearer_auth(&a.token)
            .json(&answer)
            .send()
            .await?
            .status(),
        StatusCode::NOT_FOUND
    );
    client
        .post(&ice_url)
        .bearer_auth(&b.token)
        .json(&answer)
        .send()
        .await?
        .error_for_status()?;
    assert!(get_grants(&b.token).await?.ice_offers.is_empty());
    assert_eq!(
        client
            .get(&ice_url)
            .bearer_auth(&foreign.token)
            .send()
            .await?
            .status(),
        StatusCode::NOT_FOUND
    );
    let delivered: IceAnswer = client
        .get(&ice_url)
        .bearer_auth(&a.token)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    assert_eq!(delivered.signal.endpoint, answer.signal.endpoint);
    assert_eq!(delivered.key, network.key);

    client
        .put(format!("{base}/sharing"))
        .bearer_auth(&b.token)
        .json(&json!({"enabled":false}))
        .send()
        .await?
        .error_for_status()?;
    assert!(get_grants(&b.token).await?.grants.is_empty());
    assert_eq!(
        client
            .get(&ice_url)
            .bearer_auth(&a.token)
            .send()
            .await?
            .status(),
        StatusCode::NOT_FOUND
    );
    let renewal = client
        .get(format!("{base}/sessions/{}", grant.id))
        .bearer_auth(&a.token)
        .send()
        .await?;
    assert_eq!(renewal.status(), StatusCode::NOT_FOUND);
    assert_eq!(
        client
            .get(&direct_url)
            .bearer_auth(&a.token)
            .send()
            .await?
            .status(),
        StatusCode::NOT_FOUND
    );
    client
        .delete(format!("{base}/devices/{}", b.device_id))
        .bearer_auth(&a.token)
        .send()
        .await?
        .error_for_status()?;
    let revoked = client
        .post(format!("{base}/pulse"))
        .json(&Pulse {
            signaling_online: true,
            direct: None,
        })
        .bearer_auth(&b.token)
        .send()
        .await?;
    assert_eq!(revoked.status(), StatusCode::UNAUTHORIZED);
    // A headless Windows device, like the Unix hosts, explicitly opts into
    // sharing. Desktop grants must never be issued to any of them.
    for (id, platform) in [
        (3, "linux-headless"),
        (4, "macos-headless"),
        (5, "windows-headless"),
    ] {
        let host = register("me", id, platform).await?;
        assert!(!get_grants(&host.token).await?.sharing);
        client
            .put(format!("{base}/sharing"))
            .bearer_auth(&host.token)
            .json(&json!({"enabled": true}))
            .send()
            .await?
            .error_for_status()?;
        for mode in [
            Mode::View,
            Mode::Control,
            Mode::Files,
            Mode::Terminal,
            Mode::Tunnel,
        ] {
            let reply = client
                .post(format!("{base}/sessions"))
                .bearer_auth(&a.token)
                .json(&Start {
                    target: host.device_id.clone(),
                    mode,
                })
                .send()
                .await?;
            if matches!(mode, Mode::View | Mode::Control) {
                assert_eq!(reply.status(), StatusCode::CONFLICT);
            } else {
                assert!(reply.error_for_status()?.json::<Grant>().await?.mode == mode);
            }
        }
        assert_eq!(get_grants(&host.token).await?.grants.len(), 3);
    }
    Broker::new(users, network, db)?;
    server.abort();
    Ok(())
}

#[tokio::test]
async fn sharing_preferences_survive_broker_restart_per_account_and_device() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let db = dir.path().join("devices.json");
    let network: Network = serde_json::from_value(json!({
        "rendezvous": "127.0.0.1:21116", "relay": "127.0.0.1:21117",
        "key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    }))?;
    let client = Client::new();
    let options = ShareOptions { root: false, audio: true, input: false, tools: true };
    for round in 0..3 {
        let users = HashMap::from([
            ("owner".into(), "password".into()),
            ("other".into(), "password".into()),
        ]);
        let router = Arc::new(Broker::new(users, network.clone(), db.clone())?).routes();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let base = format!("http://{}/v1", listener.local_addr()?);
        let server = tokio::spawn(async move { axum::serve(listener, router).await });
        for (user, key, platform) in [
            ("owner", 1, "windows"), ("owner", 2, "windows"), ("other", 1, "windows"),
            ("owner", 3, "macos"), ("owner", 4, "linux"), ("owner", 5, "android"),
            ("owner", 6, "android"), ("owner", 7, "linux-headless"),
        ] {
            let login: Welcome = client.post(format!("{base}/login")).json(&json!({
                "username": user, "password": "password", "installKey": format!("{key:064x}"),
                "name": "test", "platform": platform, "arch": "x86_64"
            })).send().await?.error_for_status()?.json().await?;
            let expected = if user == "owner" && key == 1 { round != 1 }
                else if key == 3 || key == 4 { round == 1 }
                else { platform == "windows" };
            assert_eq!(login.share_options, (key == 5 && round > 0).then_some(options));
            let devices: Vec<Device> = client.get(format!("{base}/devices"))
                .bearer_auth(&login.token).send().await?.error_for_status()?.json().await?;
            for item in devices {
                let own_desktop = item.id == login.device_id
                    && matches!(platform, "linux" | "macos" | "windows");
                assert_eq!(item.sharing_preference, own_desktop.then_some(expected));
                if item.id == login.device_id {
                    assert!(!item.sharing);
                }
            }
            let presence: Presence = client.post(format!("{base}/pulse"))
                .bearer_auth(&login.token).json(&json!({"signaling_online": true}))
                .send().await?.error_for_status()?.json().await?;
            assert_eq!(presence.sharing, expected);
            if user == "owner" && matches!(key, 1 | 3 | 4 | 5 | 7) {
                client.put(format!("{base}/sharing")).bearer_auth(&login.token)
                    .json(&json!({"enabled": !expected, "shareOptions": options}))
                    .send().await?.error_for_status()?;
            }
        }
        server.abort();
        if round == 0 {
            // Exercise migration from the original Windows-only database field.
            let old = std::fs::read_to_string(&db)?.replace("desktop_sharing", "windows_sharing");
            std::fs::write(&db, old)?;
        }
    }
    Ok(())
}

#[tokio::test]
async fn refresh_survives_restart_but_not_removal_or_re_registration() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let db = dir.path().join("devices.json");
    let network: Network = serde_json::from_value(json!({
        "rendezvous": "127.0.0.1:21116", "relay": "127.0.0.1:21117",
        "key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    }))?;
    let client = Client::new();
    let mut saved = None;
    for round in 0..3 {
        let users = HashMap::from([("user".into(), "password".into())]);
        let router = Arc::new(Broker::new(users, network.clone(), db.clone())?).routes();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let base = format!("http://{}/v1", listener.local_addr()?);
        let server = tokio::spawn(async move { axum::serve(listener, router).await });
        let login = |key| client.post(format!("{base}/login")).json(&json!({
            "username":"user","password":"password","installKey":format!("{key:064x}"),
            "name":"test","platform":"macos","arch":"arm64"
        }));
        let refresh = |session: &Welcome| client.post(format!("{base}/refresh")).json(&json!({
            "deviceId":session.device_id, "refreshToken":session.refresh_token
        }));
        if round == 0 {
            let first: Welcome = login(1).send().await?.error_for_status()?.json().await?;
            assert_ne!(first.token, first.refresh_token);
            assert!(!std::fs::read_to_string(&db)?.contains(&first.refresh_token));
            saved = Some(first);
        } else {
            let first = saved.as_ref().unwrap();
            if round == 1 {
                let renewed: Welcome = refresh(first).send().await?.error_for_status()?.json().await?;
                assert_ne!(renewed.token, first.token);
                let other: Welcome = login(2).send().await?.error_for_status()?.json().await?;
                client.delete(format!("{base}/devices/{}", first.device_id))
                    .bearer_auth(&other.token).send().await?.error_for_status()?;
                assert_eq!(client.get(format!("{base}/devices")).bearer_auth(renewed.token)
                    .send().await?.status(), StatusCode::UNAUTHORIZED);
            } else {
                login(1).send().await?.error_for_status()?;
            }
            assert_eq!(refresh(first).send().await?.status(), StatusCode::UNAUTHORIZED);
        }
        server.abort();
    }
    Ok(())
}
