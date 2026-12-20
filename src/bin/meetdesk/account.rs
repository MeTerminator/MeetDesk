use std::{fs, io::Write, path::Path};

use anyhow::{anyhow, bail, Result};
use meetdesk::{protocol::Welcome, random_key};
use reqwest::Url;

pub fn hostname() -> String {
    let mut command = std::process::Command::new("hostname");
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;
        command.creation_flags(CREATE_NO_WINDOW);
    }
    command
        .output()
        .ok()
        .filter(|result| result.status.success())
        .map(|r| {
            String::from_utf8_lossy(&r.stdout)
                .trim()
                .chars()
                .filter(|c| !c.is_control())
                .take(64)
                .collect::<String>()
        })
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| std::env::consts::OS.to_owned())
}

pub fn install_key(dir: &Path) -> Result<String> {
    fs::create_dir_all(dir)?;
    let path = dir.join("device-key");
    match fs::read_to_string(&path) {
        Ok(value) => Ok(value),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            let id = random_key()?;
            let mut file = tempfile::NamedTempFile::new_in(dir)?;
            file.write_all(id.as_bytes())?;
            file.as_file().sync_all()?;
            match file.persist_noclobber(&path) {
                Ok(_) => Ok(id),
                Err(error) if error.error.kind() == std::io::ErrorKind::AlreadyExists => {
                    Ok(fs::read_to_string(path)?)
                }
                Err(error) => Err(error.into()),
            }
        }
        Err(err) => Err(err.into()),
    }
}

pub fn url(input: &str) -> Result<String> {
    let input = input.trim();
    let address = if input.contains("://") {
        input.to_owned()
    } else {
        format!("https://{input}")
    };
    let parsed = Url::parse(&address)?;
    if !matches!(parsed.scheme(), "http" | "https")
        || parsed.host().is_none()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.query().is_some()
        || parsed.fragment().is_some()
        || parsed.path() != "/"
    {
        bail!("请输入自托管服务的 HTTP 或 HTTPS 地址");
    }
    Ok(parsed.as_str().trim_end_matches('/').into())
}

pub async fn read_welcome(response: reqwest::Response) -> Result<Welcome> {
    let welcome: Welcome = checked(response).await?.json().await?;
    if welcome.device_id.len() != 64
        || !welcome
            .device_id
            .bytes()
            .all(|byte| byte.is_ascii_hexdigit())
    {
        bail!("服务器返回无效设备身份");
    }
    Ok(welcome)
}

pub async fn checked(response: reqwest::Response) -> Result<reqwest::Response> {
    if response.status().is_success() {
        return Ok(response);
    }
    let status = response.status();
    let detail = response
        .text()
        .await
        .unwrap_or_default()
        .chars()
        .take(180)
        .collect::<String>();
    if detail.is_empty() {
        bail!("服务器请求失败 {status}");
    }
    Err(anyhow!(detail))
}
