use std::{collections::HashMap, fs::File, io::BufReader, path::PathBuf, sync::Arc};

use anyhow::{Context, Result};
use axum::{
    body::Bytes,
    http::{header::CONTENT_TYPE, StatusCode},
    response::IntoResponse,
    routing::get,
};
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
    #[serde(default)]
    index_html: Option<String>,
}

const DEFAULT_INDEX: &str = r#"<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>MeetDesk</title>
  <style>
    :root { color-scheme: light dark; font-family: system-ui, sans-serif; }
    body { min-height: 100vh; margin: 0; display: grid; place-items: center; }
    main { max-width: 34rem; padding: 2rem; }
    h1 { font-size: clamp(2.5rem, 8vw, 4rem); margin: 0; }
    p { line-height: 1.7; margin-block: 1rem 1.5rem; }
    a { color: LinkText; text-underline-offset: .2em; }
  </style>
</head>
<body>
  <main>
    <h1>MeetDesk</h1>
    <p>欢迎！MeetDesk 账号服务正在运行。请在 MeetDesk 客户端中填写此服务器地址并登录。</p>
    <a href="https://github.com/MeTerminator/MeetDesk">在 GitHub 上查看 MeetDesk</a>
  </main>
</body>
</html>"#;

async fn index(path: PathBuf, fallback: Bytes) -> impl IntoResponse {
    let content = match tokio::fs::metadata(&path).await {
        Ok(metadata) if metadata.is_file() => tokio::fs::read(&path).await.map(Bytes::from),
        Ok(_) => Ok(fallback.clone()),
        Err(error) => Err(error),
    };
    let content = match content {
        Ok(content) => content,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => fallback,
        Err(error) => {
            eprintln!("无法读取 {}：{error}", path.display());
            return (StatusCode::INTERNAL_SERVER_ERROR, "无法读取首页").into_response();
        }
    };
    ([(CONTENT_TYPE, "text/html; charset=utf-8")], content).into_response()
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
    let index_path = std::env::current_dir()?.join("index.html");
    let fallback = settings
        .index_html
        .map_or_else(|| Bytes::from_static(DEFAULT_INDEX.as_bytes()), Bytes::from);
    let router = Arc::new(Broker::new(
        settings.accounts,
        settings.transport,
        settings.devices_file,
    )?)
    .routes()
    .route(
        "/",
        get(move || index(index_path.clone(), fallback.clone())),
    );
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
                if let Ok(Ok(stream)) =
                    timeout(Duration::from_secs(5), acceptor.accept(socket)).await
                {
                    serve_http(stream, router).await;
                }
            } else {
                serve_http(socket, router).await;
            }
        });
    }
}
