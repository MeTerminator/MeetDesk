use super::tokio;
use std::{future::Future, io, net::SocketAddr, path::Path, time::Duration};
use tokio::{net::TcpStream, time};

// These are always the two loopback listeners of our own child process.
// A connect initiated before bind can still be waiting for an OS retry after
// Sunshine is ready. Bound the attempt separately from the cold-start budget.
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
            let probe = async {
                drop(connect(rtsp).await?);
                drop(connect(https).await?);
                Ok::<_, io::Error>(())
            };
            if let Ok(Ok(())) = time::timeout(Duration::from_millis(60), probe).await {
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
