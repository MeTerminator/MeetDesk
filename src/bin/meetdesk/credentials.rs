use std::path::Path;

use anyhow::Result;
use serde::{Deserialize, Serialize};

#[derive(Clone, Deserialize, Serialize, PartialEq)]
pub(super) struct LoginIdentity {
    pub server: String,
    pub username: String,
}

#[derive(Deserialize, Serialize, PartialEq)]
pub(super) struct SavedLogin {
    #[serde(flatten)]
    pub identity: LoginIdentity,
    #[serde(default)]
    pub device_id: String,
    #[serde(default)]
    pub refresh_token: String,
}

pub(super) struct Credentials {
    #[cfg(target_os = "macos")]
    path: std::path::PathBuf,
    #[cfg(any(windows, target_os = "linux", target_os = "freebsd", target_os = "openbsd"))]
    install: String,
}

impl Credentials {
    pub fn new(_data: &Path, _install: &str) -> Self {
        Self {
            #[cfg(target_os = "macos")]
            path: _data.join("saved-login.json"),
            #[cfg(any(windows, target_os = "linux", target_os = "freebsd", target_os = "openbsd"))]
            install: _install.to_owned(),
        }
    }
}

#[cfg(target_os = "macos")]
impl Credentials {
    pub fn load(&self) -> Result<Option<SavedLogin>> {
        use std::{fs::File, io::ErrorKind};

        match File::open(&self.path) {
            Ok(file) => Ok(Some(serde_json::from_reader(file)?)),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    pub fn save(&self, login: &SavedLogin) -> Result<()> {
        use anyhow::Context;

        let directory = self.path.parent().context("找不到登录凭据目录")?;
        // NamedTempFile creates a private (0600) file on Unix and persists it by rename.
        let mut file = tempfile::NamedTempFile::new_in(directory)?;
        serde_json::to_writer(file.as_file_mut(), login)?;
        file.as_file().sync_all()?;
        file.persist(&self.path)?;
        Ok(())
    }

    pub fn forget(&self) -> Result<()> {
        match std::fs::remove_file(&self.path) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error.into()),
        }
    }
}

#[cfg(any(
    windows,
    target_os = "linux",
    target_os = "freebsd",
    target_os = "openbsd"
))]
impl Credentials {
    fn entry(&self) -> Result<keyring::Entry> {
        use sha2::{Digest, Sha256};

        let profile = format!("{:x}", Sha256::digest(&self.install));
        Ok(keyring::Entry::new("com.meetdesk.client.login", &profile)?)
    }

    pub fn load(&self) -> Result<Option<SavedLogin>> {
        match self.entry()?.get_password() {
            Ok(value) => Ok(Some(serde_json::from_str(&value)?)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    pub fn save(&self, login: &SavedLogin) -> Result<()> {
        let value = serde_json::to_string(login)?;
        self.entry()?.set_password(&value).map_err(|error| {
            anyhow::anyhow!("系统凭据库写入失败（{error}）")
        })?;
        Ok(())
    }

    pub fn forget(&self) -> Result<()> {
        match self.entry()?.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(error) => Err(error.into()),
        }
    }
}

#[cfg(all(test, windows))]
#[test]
fn windows_login_round_trip() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let store = Credentials::new(dir.path(), &dir.path().to_string_lossy());
    let mut login = SavedLogin {
        identity: LoginIdentity { server: "https://example.invalid".into(), username: "测试".into() },
        device_id: "a".repeat(64), refresh_token: "first".into(),
    };
    assert!(store.load()?.is_none());
    store.save(&login)?;
    let result = (|| -> Result<bool> {
        let first = store.load()?.as_ref() == Some(&login);
        login.refresh_token = "更新密码".into();
        store.save(&login)?;
        Ok(first && store.load()?.as_ref() == Some(&login))
    })();
    store.forget()?;
    assert!(result? && store.load()?.is_none());
    Ok(())
}

#[cfg(not(any(
    target_os = "macos",
    windows,
    target_os = "linux",
    target_os = "freebsd",
    target_os = "openbsd"
)))]
impl Credentials {
    pub fn load(&self) -> Result<Option<SavedLogin>> {
        Ok(None)
    }

    pub fn save(&self, _: &SavedLogin) -> Result<()> {
        anyhow::bail!("当前平台没有可用的系统凭据库")
    }

    pub fn forget(&self) -> Result<()> {
        Ok(())
    }
}
