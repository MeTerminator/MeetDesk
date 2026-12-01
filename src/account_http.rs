use anyhow::Result;
use reqwest::Client;
use std::time::Duration;

pub fn build(
    server: &str,
    proxy: Option<&str>,
    interface: Option<&str>,
    lan_address: Option<std::net::IpAddr>,
    ca: Option<&str>,
    timeout: Duration,
) -> Result<Client> {
    let mut builder = Client::builder().no_proxy().timeout(timeout)
        .redirect(reqwest::redirect::Policy::none());
    if let Some(proxy) = proxy {
        builder = builder.proxy(reqwest::Proxy::all(proxy)?);
    }
    #[cfg(target_os = "macos")]
    if let Some(interface) = interface {
        builder = builder.interface(interface);
        if let (Some(host), Some(address)) = (reqwest::Url::parse(server)?.domain(), lan_address) {
            builder = builder.resolve(host, (address, 0).into());
        }
    }
    #[cfg(not(target_os = "macos"))]
    let _ = (server, interface, lan_address);
    if let Some(path) = ca {
        for cert in reqwest::Certificate::from_pem_bundle(&std::fs::read(path)?)? {
            builder = builder.add_root_certificate(cert);
        }
    }
    Ok(builder.build()?)
}
