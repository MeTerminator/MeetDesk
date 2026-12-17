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
    let register = |user: &'static str, install: u8| {
        let request = client.post(format!("{base}/login")).json(&Login {
            username: user.into(),
            password: format!("{}-password", if user == "me" { "owner" } else { user }),
            install_key: format!("{install:064x}"),
            name: format!("{user}-{install}"),
            platform: "macos".into(),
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
    let a = register("me", 1).await?;
    let b = register("me", 2).await?;
    let foreign = register("other", 2).await?;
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
    assert!(!renewal.headers().contains_key(HOST_INTERRUPTED_HEADER));
    assert_eq!(
        client
            .get(&direct_url)
            .bearer_auth(&a.token)
            .send()
            .await?
            .status(),
        StatusCode::NOT_FOUND
    );
    // Losing signaling must not keep an old grant usable. Only its controller
    // may see the reason, and explicit actions must cancel pending recovery.
    for cancel in ["stop", "disable", "logout"] {
        let pulse = |online| client.post(format!("{base}/pulse"))
            .bearer_auth(&b.token).json(&json!({"signaling_online":online}));
        let sharing = |enabled| client.put(format!("{base}/sharing"))
            .bearer_auth(&b.token).json(&json!({"enabled":enabled}));
        pulse(true).send().await?.error_for_status()?;
        sharing(true).send().await?.error_for_status()?;
        let interrupted: Grant = client.post(format!("{base}/sessions"))
            .bearer_auth(&a.token).json(&start).send().await?.error_for_status()?.json().await?;
        let url = format!("{base}/sessions/{}", interrupted.id);
        pulse(false).send().await?.error_for_status()?;
        for user in [&a, &b, &foreign] {
            let response = client.get(&url).bearer_auth(&user.token).send().await?;
            assert_eq!(response.status(), StatusCode::NOT_FOUND);
            let hint = response.headers().get(HOST_INTERRUPTED_HEADER);
            if user.device_id == a.device_id {
                assert_eq!(hint.unwrap(), "waiting");
            } else {
                assert!(hint.is_none());
            }
        }
        assert_eq!(client.get(format!("{url}/direct")).bearer_auth(&a.token)
            .send().await?.status(), StatusCode::NOT_FOUND);
        match cancel {
            "stop" => client.delete(&url).bearer_auth(&b.token),
            "disable" => sharing(false),
            _ => client.post(format!("{base}/logout")).bearer_auth(&b.token),
        }.send().await?.error_for_status()?;
        let response = client.get(&url).bearer_auth(&a.token).send().await?;
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
        assert!(!response.headers().contains_key(HOST_INTERRUPTED_HEADER));
    }
    let b = register("me", 2).await?;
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
    Broker::new(users, network, db)?;
    server.abort();
    Ok(())
}
