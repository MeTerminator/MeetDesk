use std::{collections::HashMap, fs::File, io::BufReader, path::PathBuf, sync::Arc};

use anyhow::{Context, Result};
use hyper_util::{
    rt::{TokioExecutor, TokioIo},
    server::conn::auto,
    service::TowerToHyperService,
};
use meetdesk::{broker::Broker, protocol::Network};
use serde::Deserialize;
use tokio::{
    net::TcpListener,
    sync::Semaphore,
    time::{timeout, Duration},
};
use tokio_rustls::{rustls, TlsAcceptor};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Settings {
    listen: String,
    #[serde(default)]
    tls_cert: Option<PathBuf>,
    #[serde(default)]
    tls_key: Option<PathBuf>,
    devices_file: PathBuf,
    accounts: HashMap<String, String>,
    transport: Network,
}

async fn serve_http<S>(stream: S, router: axum::Router)
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let service = TowerToHyperService::new(router);
    let mut builder = auto::Builder::new(TokioExecutor::new());
    builder
        .http1()
        .timer(hyper_util::rt::TokioTimer::new())
        .header_read_timeout(Duration::from_secs(10))
        .keep_alive(false);
    let _ = timeout(
        Duration::from_secs(20),
        builder.serve_connection(TokioIo::new(stream), service),
    )
    .await;
}

#[tokio::main]
async fn main() -> Result<()> {
    let mut args = std::env::args_os().skip(1);
    let path = match args.next() {
        Some(arg) if arg == "--config" || arg == "-config" => {
            args.next().context("缺少配置文件")?
        }
        Some(arg) => arg,
        None => "meetdesk-server.json".into(),
    };
    anyhow::ensure!(
        args.next().is_none(),
        "用法：meetdesk-server [--config] [配置文件]"
    );
    let settings: Settings = serde_json::from_reader(BufReader::new(File::open(path)?))?;
    let acceptor = match (
        settings.tls_cert.filter(|p| !p.as_os_str().is_empty()),
        settings.tls_key.filter(|p| !p.as_os_str().is_empty()),
    ) {
        (Some(cert_path), Some(key_path)) => {
            let certs = rustls_pemfile::certs(&mut BufReader::new(File::open(cert_path)?))
                .collect::<std::io::Result<Vec<_>>>()?;
            let key = rustls_pemfile::private_key(&mut BufReader::new(File::open(key_path)?))?
                .context("缺少 TLS 私钥")?;
            let tls = rustls::ServerConfig::builder()
                .with_no_client_auth()
                .with_single_cert(certs, key)?;
            Some(TlsAcceptor::from(Arc::new(tls)))
        }
        (None, None) => None,
        _ => anyhow::bail!("tlsCert 与 tlsKey 必须同时配置或同时留空"),
    };
    let router = Arc::new(Broker::new(
        settings.accounts,
        settings.transport,
        settings.devices_file,
    )?)
    .routes();
    let listener = TcpListener::bind(settings.listen).await?;
    let limit = Arc::new(Semaphore::new(256));
    if acceptor.is_some() {
        eprintln!("MeetDesk HTTPS {}", listener.local_addr()?);
    } else {
        eprintln!("MeetDesk HTTP {}", listener.local_addr()?);
    }
    loop {
        let (socket, _) = listener.accept().await?;
        let Ok(permit) = limit.clone().try_acquire_owned() else {
            continue;
        };
        let router = router.clone();
        let acceptor = acceptor.clone();
        tokio::spawn(async move {
            let _permit = permit;
            if let Some(acceptor) = acceptor {
                if let Ok(Ok(stream)) = timeout(Duration::from_secs(5), acceptor.accept(socket)).await {
                    serve_http(stream, router).await;
                }
            } else {
                serve_http(socket, router).await;
            }
        });
    }
}
