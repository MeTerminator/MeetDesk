use anyhow::Result;
use serde::{Deserialize, Serialize};

#[derive(Clone, Deserialize, Serialize)]
pub(super) struct LoginIdentity {
    pub server: String,
    pub username: String,
}

#[derive(Deserialize, Serialize)]
pub(super) struct SavedLogin {
    #[serde(flatten)]
    pub identity: LoginIdentity,
    pub password: String,
}

pub(super) struct Credentials;

#[cfg(any(
    target_os = "macos",
    windows,
    target_os = "linux",
    target_os = "freebsd",
    target_os = "openbsd"
))]
impl Credentials {
    fn entry(install: &str) -> Result<keyring::Entry> {
        use sha2::{Digest, Sha256};

        let profile = format!("{:x}", Sha256::digest(install));
        Ok(keyring::Entry::new("com.meetdesk.client.login", &profile)?)
    }

    pub fn load(install: &str) -> Result<Option<SavedLogin>> {
        match Self::entry(install)?.get_password() {
            Ok(value) => Ok(Some(serde_json::from_str(&value)?)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    pub fn save(install: &str, login: &SavedLogin) -> Result<()> {
        Self::entry(install)?.set_password(&serde_json::to_string(login)?)?;
        Ok(())
    }

    pub fn forget(install: &str) -> Result<()> {
        match Self::entry(install)?.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(error) => Err(error.into()),
        }
    }
}

#[cfg(not(any(
    target_os = "macos",
    windows,
    target_os = "linux",
    target_os = "freebsd",
    target_os = "openbsd"
)))]
impl Credentials {
    pub fn load(_: &str) -> Result<Option<SavedLogin>> {
        Ok(None)
    }

    pub fn save(_: &str, _: &SavedLogin) -> Result<()> {
        anyhow::bail!("当前平台没有可用的系统凭据库")
    }

    pub fn forget(_: &str) -> Result<()> {
        Ok(())
    }
}
