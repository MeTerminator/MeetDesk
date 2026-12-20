// One process per Qt viewer. The GUI only gets a connection number and a
// non-secret saved flag. Only the authenticated transport that requested
// a saved password decrypts it. The GUI never sees that plaintext.
use crate::{meetdesk_protocol::Mode, meetdesk_session::viewer};
use aes_gcm::{
    aead::{rand_core::RngCore, Aead, OsRng, Payload},
    Aes256Gcm, KeyInit, Nonce,
};
use base::message_proto::{Message, Misc, OSLogin, PeerInfo};
use hbb_common::{config::Config, tokio::sync::mpsc, Stream};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{
    sync::{
        atomic::{AtomicU32, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};
use zeroize::{Zeroize, Zeroizing};

const SERVICE: &str = "com.meetdesk.host-password.v1";
static NEXT: AtomicU32 = AtomicU32::new(1);
static ACTIVE: Mutex<Option<Access>> = Mutex::new(None);

#[derive(Clone)]
struct Access {
    id: u32,
    scope: String,
    terminal: bool,
    started: Instant,
    sender: mpsc::Sender<Submission>,
}

fn scope(parts: &[&[u8]]) -> String {
    let mut hash = Sha256::new();
    for part in parts {
        hash.update((part.len() as u64).to_be_bytes());
        hash.update(part);
    }
    format!("{:x}", hash.finalize())
}

fn platform(name: &str) -> Option<&'static str> {
    match name.to_ascii_lowercase().as_str() {
        "windows" => Some("Windows"),
        "macos" | "mac os" => Some("macOS"),
        _ => None,
    }
}

fn valid(value: &[u8]) -> bool {
    (1..=1024).contains(&value.len())
        && std::str::from_utf8(value).is_ok_and(|s| !s.chars().any(char::is_control))
}

fn event(value: serde_json::Value) {
    if let Some(output) = super::VIDEO.get() {
        output.event(value);
    }
}

// The keychain holds a random per-scope key. Updating or forgetting the
// encrypted file never requires opening its previous contents.
pub(crate) struct Record {
    scope: String,
    encrypted: Vec<u8>,
}

impl Record {
    fn seal(scope: &str, key: &[u8], password: &[u8]) -> Result<Self, &'static str> {
        let mut encrypted = vec![0; 12];
        OsRng
            .try_fill_bytes(&mut encrypted)
            .map_err(|_| "无法生成随机数")?;
        let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| "密钥无效")?;
        let sealed = cipher
            .encrypt(
                Nonce::from_slice(&encrypted),
                Payload {
                    msg: password,
                    aad: scope.as_bytes(),
                },
            )
            .map_err(|_| "无法加密密码")?;
        encrypted.extend(sealed);
        Ok(Self {
            scope: scope.to_owned(),
            encrypted,
        })
    }

    fn open(&self, key: &[u8]) -> Option<Zeroizing<Vec<u8>>> {
        if !(29..=1052).contains(&self.encrypted.len()) {
            return None;
        }
        let (nonce, sealed) = self.encrypted.split_at(12);
        let password = Zeroizing::new(
            Aes256Gcm::new_from_slice(key)
                .ok()?
                .decrypt(
                    Nonce::from_slice(nonce),
                    Payload {
                        msg: sealed,
                        aad: self.scope.as_bytes(),
                    },
                )
                .ok()?,
        );
        valid(&password).then_some(password)
    }

    fn persist(self) -> Result<(), &'static str> {
        use std::io::Write;
        let path = record_path(&self.scope);
        let dir = path.parent().ok_or("配置目录无效")?;
        std::fs::create_dir_all(dir).map_err(|_| "无法创建本机配置目录")?;
        let mut file = tempfile::NamedTempFile::new_in(dir).map_err(|_| "无法创建密码文件")?;
        file.write_all(&self.encrypted)
            .map_err(|_| "写入密码失败")?;
        file.persist(path).map_err(|_| "无法保存密码文件")?;
        Ok(())
    }
}

fn record_path(scope: &str) -> std::path::PathBuf {
    Config::path(format!("host-password-{scope}"))
}

pub(crate) enum Submission {
    Manual(Zeroizing<Vec<u8>>, Option<Record>),
    Saved(Zeroizing<Vec<u8>>, Record),
}

#[derive(Default)]
pub(crate) struct Channel {
    pending_save: Option<Record>,
    peer_key: Vec<u8>,
    id: u32,
    terminal: bool,
    challenge: Option<(&'static str, Instant)>,
    answered: bool,
    receiver: Option<mpsc::Receiver<Submission>>,
}

impl Channel {
    pub(crate) fn bind(&mut self, key: Option<&[u8]>) {
        if let Some(key) = key.filter(|key| key.len() == 32) {
            self.peer_key = key.to_vec();
        }
    }

    pub(crate) fn connected(&mut self, info: &PeerInfo) -> bool {
        if self.terminal {
            if !self.answered
                || !self.challenge.is_some_and(|(os, started)| {
                    platform(&info.platform) == Some(os)
                        && started.elapsed() < Duration::from_secs(60)
                })
            {
                return false;
            }
            if let Some(record) = self.pending_save.take() {
                if let Err(error) = record.persist() {
                    event(json!({"event":"hostPasswordResult","id":self.id,"error":error}));
                }
            }
            self.close();
        } else if self.id == 0
            && hbb_common::get_version_number(&info.version)
                >= hbb_common::get_version_number("1.5.1")
        {
            self.enable(&info.platform, false, info.meetdesk_logon_screen);
        }
        true
    }

    pub(crate) fn challenge(&mut self, name: &str) -> bool {
        self.id == 0 && self.enable(name, true, true)
    }

    fn enable(&mut self, name: &str, terminal: bool, locked: bool) -> bool {
        let (Some(v), Some(os)) = (viewer(), platform(name)) else {
            return false;
        };
        let Some(account) = &v.account else {
            return false;
        };
        let tool = if terminal {
            Mode::Terminal
        } else {
            Mode::Control
        };
        if v.tool != tool
            || !matches!(v.grant.mode, Mode::Terminal | Mode::Control)
            || (v.grant.mode != tool && v.grant.mode != Mode::Control)
            || self.peer_key.is_empty()
            || super::VIDEO.get().is_none()
        {
            return false;
        }
        let ca = match v.profile.ca.as_ref().map(std::fs::read).transpose() {
            Ok(data) => data.unwrap_or_default(),
            Err(_) => return false,
        };
        let scope = scope(&[
            account.server.as_bytes(),
            &ca,
            v.profile.network.key.as_bytes(),
            v.profile.id.as_bytes(),
            v.grant.target.as_bytes(),
            &self.peer_key,
            os.as_bytes(),
        ]);
        let (sender, receiver) = mpsc::channel(1);
        self.id = NEXT.fetch_add(1, Ordering::Relaxed);
        self.receiver = Some(receiver);
        self.terminal = terminal;
        let access = Access {
            id: self.id,
            scope,
            terminal,
            started: Instant::now(),
            sender,
        };
        self.challenge = terminal.then_some((os, access.started));
        let saved = record_path(&access.scope).is_file();
        *ACTIVE.lock().unwrap() = Some(access);
        event(json!({"event":"hostPassword", "id":self.id, "platform":os,
            "terminal":terminal, "locked":locked, "saved":saved}));
        true
    }

    pub(crate) async fn next(&mut self) -> Submission {
        if let Some(receiver) = self.receiver.as_mut() {
            if let Some(value) = receiver.recv().await {
                return value;
            }
        }
        std::future::pending().await
    }

    pub(crate) async fn send(
        &mut self,
        submission: Submission,
        peer: &mut Stream,
        connected: bool,
    ) -> bool {
        if !peer.is_secured() || self.terminal == connected || self.answered || self.id == 0 {
            return false;
        }
        if self.terminal
            && !self
                .challenge
                .is_some_and(|(_, started)| started.elapsed() < Duration::from_secs(60))
        {
            return false;
        }
        let mut password = match submission {
            Submission::Manual(password, save) => {
                self.pending_save = save;
                password
            }
            Submission::Saved(key, record) => match record.open(&key) {
                Some(password) => password,
                None => {
                    event(
                        json!({"event":"hostPasswordResult","id":self.id,"saved":true,
                        "error":"密码文件无效，请清除后重新保存"}),
                    );
                    return true;
                }
            },
        };
        let mut msg = Message::new();
        if self.terminal {
            self.answered = !password.is_empty();
            self.receiver.take();
            let mut misc = Misc::new();
            misc.set_meetdesk_terminal_password(std::mem::take(&mut *password).into());
            msg.set_misc(misc);
        } else {
            let Ok(value) = String::from_utf8(std::mem::take(&mut *password)) else {
                return false;
            };
            msg.set_os_login(OSLogin {
                password: value,
                ..Default::default()
            });
        }
        let ok = peer.send(&msg).await.is_ok();
        if self.terminal {
            Vec::from(msg.mut_misc().take_meetdesk_terminal_password()).zeroize();
        } else {
            msg.mut_os_login().password.zeroize();
        }
        if ok {
            event(json!({"event":"hostPasswordResult","id":self.id,"op":"sent"}));
        }
        ok
    }

    fn close(&mut self) {
        self.receiver.take();
        let mut active = ACTIVE.lock().unwrap();
        if active.as_ref().is_some_and(|a| a.id == self.id) {
            active.take();
            event(json!({"event":"hostPasswordClosed","id":self.id}));
        }
    }
}

impl Drop for Channel {
    fn drop(&mut self) {
        self.close();
    }
}

impl Access {
    fn key(&self, create: bool) -> Result<Zeroizing<Vec<u8>>, &'static str> {
        let entry = keyring::Entry::new(SERVICE, &self.scope).map_err(|_| "无法访问系统凭据库")?;
        match entry.get_secret() {
            Ok(key) => Ok(Zeroizing::new(key)),
            Err(keyring::Error::NoEntry) if create => {
                let mut key = Zeroizing::new(vec![0; 32]);
                OsRng
                    .try_fill_bytes(&mut key)
                    .map_err(|_| "无法生成本机密钥")?;
                entry
                    .set_secret(&key)
                    .map_err(|_| "无法将密钥写入系统凭据库")?;
                Ok(key)
            }
            _ => Err("无法从系统凭据库读取密钥，请检查权限或重新保存"),
        }
    }

    fn usable(&self) -> bool {
        !self.sender.is_closed()
            && (!self.terminal || self.started.elapsed() < Duration::from_secs(60))
    }

    fn apply(&self, op: &str, mut password: Zeroizing<Vec<u8>>) -> Result<(), &'static str> {
        if !self.usable() {
            return Err("会话已过期，请重新连接");
        }
        let submission = match op {
            "forget" => {
                match keyring::Entry::new(SERVICE, &self.scope)
                    .map_err(|_| "无法访问系统凭据库")?
                    .delete_credential()
                {
                    Ok(()) | Err(keyring::Error::NoEntry) => (),
                    Err(_) => return Err("系统凭据库未能清除密码"),
                }
                if let Err(e) = std::fs::remove_file(record_path(&self.scope)) {
                    if e.kind() != std::io::ErrorKind::NotFound {
                        return Err("密码已清除，但无法清除保存标记");
                    }
                }
                return Ok(());
            }
            "save" if valid(&password) && !self.terminal => {
                return Record::seal(&self.scope, &self.key(true)?, &password)?.persist();
            }
            "saved" => {
                use std::io::Read;
                let mut encrypted = Vec::new();
                std::fs::File::open(record_path(&self.scope))
                    .and_then(|file| file.take(1053).read_to_end(&mut encrypted))
                    .map_err(|_| "未找到保存的密码")?;
                Submission::Saved(
                    self.key(false)?,
                    Record {
                        scope: self.scope.clone(),
                        encrypted,
                    },
                )
            }
            "manual" if valid(&password) => Submission::Manual(password, None),
            "manualSave" if self.terminal && valid(&password) => {
                let record = Record::seal(&self.scope, &self.key(true)?, &password)?;
                Submission::Manual(password, Some(record))
            }
            "cancel" if self.terminal => {
                password.zeroize();
                Submission::Manual(password, None)
            }
            _ => return Err("请输入有效的系统登录密码"),
        };
        if !self.usable() {
            return Err("会话已过期，请重新连接");
        }
        self.sender
            .try_send(submission)
            .map_err(|_| "当前连接不可用")
    }
}

pub(super) fn command(id: u32, op: &str, password: String) {
    let password = Zeroizing::new(password.into_bytes());
    let Some(access) = ACTIVE.lock().unwrap().clone().filter(|a| a.id == id) else {
        return;
    };
    let error = access.apply(op, password).err();
    if error.is_none() && !matches!(op, "save" | "forget") {
        return;
    }
    event(
        json!({"event":"hostPasswordResult", "id":id, "op":op, "error":error,
        "saved":record_path(&access.scope).is_file()}),
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_original_host_and_key_open_a_record() {
        let key = [10; 32];
        let secret = " Secret 密码 ".as_bytes();
        let mut record = Record::seal("device", &key, secret).unwrap();
        assert_eq!(record.open(&key).unwrap().as_slice(), secret);
        assert_ne!(
            record.encrypted,
            Record::seal("device", &key, secret).unwrap().encrypted
        );
        assert!(record.open(&[11; 32]).is_none());
        record.scope = "other".to_owned();
        assert!(record.open(&key).is_none());
        record.scope = "device".to_owned();
        record.encrypted[15] ^= 1;
        assert!(record.open(&key).is_none());
        record.encrypted.truncate(5);
        assert!(record.open(&key).is_none());
    }

    #[test]
    fn independent_host_passwords() {
        let ids: &[&[u8]] = &[
            b"ab",
            b"c",
            b"service",
            b"controller",
            b"target",
            b"key",
            b"windows",
        ];
        for index in 0..ids.len() {
            let mut modified = ids.to_owned();
            modified[index] = b"other";
            assert_ne!(scope(ids), scope(&modified));
        }
        assert_ne!(scope(&[b"a", b"bc"]), scope(&[b"ab", b"c"]));
        assert!(valid(" 测试 ".as_bytes()));
        assert!(!valid(b"x\ny"));
        assert!(!valid(&[b'a'; 1025]));
        assert_eq!(platform("Mac OS"), Some("macOS"));
        assert_eq!(platform("linux"), None);
    }

    #[test]
    fn a_terminal_reply_requires_a_live_answer_for_the_same_platform() {
        let mut channel = Channel::default();
        channel.terminal = true;
        channel.challenge = Some(("Windows", Instant::now()));
        let mut info = PeerInfo::new();
        info.platform = "Windows".into();
        assert!(!channel.connected(&info));
        channel.answered = true;
        info.platform = "macOS".into();
        assert!(!channel.connected(&info));
        info.platform = "Windows".into();
        channel.challenge = Some(("Windows", Instant::now() - Duration::from_secs(61)));
        assert!(!channel.connected(&info));
        channel.challenge = Some(("Windows", Instant::now()));
        assert!(channel.connected(&info));
    }

    #[test]
    fn expired_challenges_and_closed_connections_never_read_the_vault() {
        let (sender, receiver) = mpsc::channel(1);
        let mut access = Access {
            sender,
            id: 1,
            terminal: true,
            scope: String::new(),
            started: Instant::now() - Duration::from_secs(61),
        };
        assert!(!access.usable());
        access.started = Instant::now();
        assert!(access.usable());
        drop(receiver);
        assert!(!access.usable());
    }
}
