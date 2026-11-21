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
    tls_cert: PathBuf,
    tls_key: PathBuf,
    devices_file: PathBuf,
    accounts: HashMap<String, String>,
    transport: Network,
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
    let certs = rustls_pemfile::certs(&mut BufReader::new(File::open(settings.tls_cert)?))
        .collect::<std::io::Result<Vec<_>>>()?;
    let key = rustls_pemfile::private_key(&mut BufReader::new(File::open(settings.tls_key)?))?
        .context("缺少 TLS 私钥")?;
    let tls = rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)?;
    let acceptor = TlsAcceptor::from(Arc::new(tls));
    let router = Arc::new(Broker::new(
        settings.accounts,
        settings.transport,
        settings.devices_file,
    )?)
    .routes();
    let listener = TcpListener::bind(settings.listen).await?;
    let limit = Arc::new(Semaphore::new(256));
    eprintln!("MeetDesk HTTPS {}", listener.local_addr()?);
    loop {
        let (socket, _) = listener.accept().await?;
        let Ok(permit) = limit.clone().try_acquire_owned() else {
            continue;
        };
        let service = TowerToHyperService::new(router.clone());
        let acceptor = acceptor.clone();
        tokio::spawn(async move {
            let _permit = permit;
            if let Ok(Ok(stream)) = timeout(Duration::from_secs(5), acceptor.accept(socket)).await {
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
        });
    }
}
