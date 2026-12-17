//! Run with MEETDESK_TEST_HBBR pointing at a built hbbr and MEETDESK_TEST_RELAY_IP
//! set to an isolated local interface. hbbr reserves loopback for its console.
use hbb_common::{rendezvous_proto::*, socket_client::connect_relay, ResultType, Stream};
use std::{net::Ipv4Addr, process::Stdio, time::Duration};
use tokio::{
    net::TcpSocket,
    process::Command,
    time::{sleep, timeout, Instant},
};
use uuid::Uuid;

async fn join_relay(target: String, id: String, key: String) -> ResultType<Stream> {
    let mut stream = connect_relay(target, 18_000).await?;
    let mut request = RendezvousMessage::new();
    request.set_request_relay(RequestRelay {
        uuid: id,
        licence_key: key,
        ..Default::default()
    });
    stream.send(&request).await?;
    Ok(stream)
}

#[tokio::test]
#[ignore = "requires the local relay binary and an isolated test interface"]
async fn restart_between_the_two_relay_dials() -> ResultType<()> {
    let binary = std::env::var("MEETDESK_TEST_HBBR")?;
    let host = std::env::var("MEETDESK_TEST_RELAY_IP")?.parse::<Ipv4Addr>()?;
    assert!(host.is_private());
    for delay in [100, 550, 1300, 7000] {
        let socket = TcpSocket::new_v4()?;
        socket.bind((host, 0).into())?;
        let addr = socket.local_addr()?;
        let id = Uuid::new_v4().to_string();
        let key = Uuid::new_v4().to_string();
        let start = Instant::now();
        let first = join_relay(addr.to_string(), id.clone(), key.clone());
        let restart = async {
            sleep(Duration::from_millis(delay)).await;
            drop(socket);
            let mut relay = Command::new(&binary)
                .args([
                    "-b",
                    &host.to_string(),
                    "-p",
                    &addr.port().to_string(),
                    "-k",
                    &key,
                ])
                .stdout(Stdio::null())
                .kill_on_drop(true)
                .spawn()?;
            sleep(Duration::from_millis(100)).await;
            assert!(relay.try_wait()?.is_none());
            let peer = join_relay(addr.to_string(), id, key).await?;
            Ok::<_, anyhow::Error>((relay, peer))
        };
        timeout(Duration::from_millis(delay + 3000), async {
            let (mut a, (mut relay, mut b)) = tokio::try_join!(first, restart)?;
            a.send_raw(b"ready".to_vec()).await?;
            assert_eq!(&b.next().await.expect("relay closed")?[..], b"ready");
            b.send_raw(b"ack".to_vec()).await?;
            assert_eq!(&a.next().await.expect("relay closed")?[..], b"ack");
            println!("relay start {delay}ms, round trip {:?}", start.elapsed());
            relay.kill().await?;
            Ok::<_, anyhow::Error>(())
        })
        .await??;
    }
    Ok(())
}
