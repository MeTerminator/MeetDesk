use super::tokio;
use std::{future::Future, io, net::SocketAddr, path::Path, time::Duration};
use tokio::{net::TcpStream, time};

// A loopback SYN sent just before bind can be stuck in OS retry even after
// the listener is ready. Retry only that port once, keeping the first attempt
// alive in case the system is just busy. The caller bounds the whole pair.
async fn probe<F>(addr: SocketAddr, connect: &mut impl FnMut(SocketAddr) -> F) -> io::Result<()>
where
    F: Future<Output = io::Result<TcpStream>>,
{
    let first = connect(addr);
    tokio::pin!(first);
    tokio::select! {
        biased;
        result = &mut first => return result.map(drop),
        _ = time::sleep(Duration::from_millis(12)) => {}
    }
    let retry = connect(addr);
    tokio::pin!(retry);
    tokio::select! {
        result = &mut first => match result {
            Ok(_) => Ok(()),
            Err(_) => retry.await.map(drop),
        },
        result = &mut retry => match result {
            Ok(_) => Ok(()),
            Err(_) => first.await.map(drop),
        },
    }
}

// These are always the two loopback listeners of our own child process.
pub(super) async fn wait<F>(
    certificate: &Path,
    rtsp: SocketAddr,
    https: SocketAddr,
    mut exited: impl FnMut() -> io::Result<bool>,
    mut connect: impl FnMut(SocketAddr) -> F,
) -> io::Result<String>
where
    F: Future<Output = io::Result<TcpStream>>,
{
    let start = time::Instant::now();
    let mut pem = None;
    loop {
        if exited()? {
            return Err(io::Error::other(
                "Sunshine exited before opening the stream",
            ));
        }
        if pem.is_none() {
            // Never publish a certificate observed halfway through its write.
            pem = tokio::fs::read_to_string(certificate)
                .await
                .ok()
                .filter(|text| text.contains("-----END CERTIFICATE-----"));
        }
        if let Some(cert) = pem.take() {
            // Check RTSP first to avoid repeatedly opening empty TLS connections.
            let listeners = async {
                probe(rtsp, &mut connect).await?;
                probe(https, &mut connect).await
            };
            if let Ok(Ok(())) = time::timeout(Duration::from_millis(60), listeners).await {
                return Ok(cert);
            }
            pem = Some(cert);
        }
        // Catch fast restarts promptly without polling slowly initializing GPUs at 100 Hz.
        let interval = match start.elapsed().as_millis() {
            0..=250 => 10,
            251..=3000 => 20,
            _ => 100,
        };
        time::sleep(Duration::from_millis(interval)).await;
    }
}
