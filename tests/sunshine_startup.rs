use std::{io, time::Duration};
use tokio::{
    self,
    net::{TcpListener, TcpStream},
    time::{sleep, timeout, Instant},
};

#[path = "../native/sunshine_startup.rs"]
mod startup;

const CERT: &str = "-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----\n";

#[tokio::test]
async fn stale_connect_does_not_delay_a_ready_host() {
    let cert = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(cert.path(), CERT).unwrap();
    let rtsp = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let https = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let rtsp = rtsp.local_addr().unwrap();
    let https = https.local_addr().unwrap();
    for stalled in [rtsp, https] {
        let mut delayed = false;
        let start = Instant::now();
        let launch = startup::wait(
            cert.path(),
            rtsp,
            https,
            || Ok(false),
            |addr| {
                let first = addr == stalled && !delayed;
                delayed |= first;
                async move {
                    if first {
                        sleep(Duration::from_secs(2)).await;
                    }
                    TcpStream::connect(addr).await
                }
            },
        );
        let pem = timeout(Duration::from_secs(1), launch)
            .await
            .unwrap()
            .unwrap();
        assert!(delayed);
        assert_eq!(pem, CERT);
        println!("simulated 2s pending connect: {:?}", start.elapsed());
    }
}

#[tokio::test]
async fn waits_for_complete_certificate_and_both_ports() {
    let cert = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(cert.path(), "-----BEGIN CERTIFICATE-----\n").unwrap();
    let rtsp = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let https = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let a = rtsp.local_addr().unwrap();
    let b = https.local_addr().unwrap();
    let stage = std::cell::Cell::new(0);
    let mut probes = Vec::new();
    let refused = tokio::sync::Notify::new();
    let launch = startup::wait(
        cert.path(),
        a,
        b,
        || Ok(false),
        |addr| {
            probes.push((stage.get(), addr));
            let available = stage.get() == 2 || addr == a;
            let refused = &refused;
            async move {
                if !available {
                    refused.notify_one();
                    return Err(io::ErrorKind::ConnectionRefused.into());
                }
                TcpStream::connect(addr).await
            }
        },
    );
    let mut launch = Box::pin(launch);
    assert!(timeout(Duration::from_millis(65), &mut launch)
        .await
        .is_err());
    stage.set(1);
    std::fs::write(cert.path(), CERT).unwrap();
    tokio::select! {
        _ = &mut launch => panic!("host published without HTTPS"),
        result = timeout(Duration::from_secs(2), refused.notified()) => result.unwrap(),
    }
    stage.set(2);
    assert_eq!(
        timeout(Duration::from_secs(1), &mut launch)
            .await
            .unwrap()
            .unwrap(),
        CERT
    );
    drop(launch);
    assert!(!probes.iter().any(|(stage, _)| *stage == 0));
    assert!(probes.contains(&(1, b)));
    assert!(probes.ends_with(&[(2, a), (2, b)]));
}

#[tokio::test]
async fn exits_before_certificate_is_created() {
    let address = "127.0.0.1:1".parse().unwrap();
    let result = startup::wait(
        std::path::Path::new("absent.pem"),
        address,
        address,
        || Ok(true),
        TcpStream::connect,
    )
    .await;
    assert_eq!(result.unwrap_err().kind(), io::ErrorKind::Other);
}

#[tokio::test]
async fn cancelling_startup_drops_the_pending_connect() {
    let cert = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(cert.path(), CERT).unwrap();
    let address = "127.0.0.1:1".parse().unwrap();
    let (sender, receiver) = tokio::sync::oneshot::channel::<()>();
    let mut receiver = Some(receiver);
    let started = tokio::sync::Notify::new();
    let mut launch = Box::pin(startup::wait(
        cert.path(),
        address,
        address,
        || Ok(false),
        |_| {
            let pending = receiver.take().unwrap();
            let started = &started;
            async move {
                started.notify_one();
                let _ = pending.await;
                Err(io::ErrorKind::Interrupted.into())
            }
        },
    ));
    tokio::select! {
        _ = &mut launch => panic!("host published while connect was pending"),
        result = timeout(Duration::from_secs(2), started.notified()) => result.unwrap(),
    }
    drop(launch);
    assert!(sender.is_closed());
}
