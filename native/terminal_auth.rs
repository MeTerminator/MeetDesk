// Runs inside server::connection. Only the authenticated desktop user can
// verify a locked terminal. The password never enters LoginRequest or PTY data.
use super::*;
use crate::meetdesk_protocol::Mode;

#[path = "terminal_identity.rs"]
mod identity;

pub(super) struct Pending {
    started: Instant,
    user: String,
}

impl Pending {
    pub(super) fn expired(&self) -> bool {
        self.started.elapsed() >= Duration::from_secs(60)
    }
}

impl Connection {
    fn live_terminal(&self) -> bool {
        self.terminal
            && !self.authorized
            && self.stream.is_secured()
            && !crate::meetdesk_session::headless()
            && self.meetdesk_grant.as_ref().is_some_and(|g| {
                matches!(g.mode, Mode::Terminal | Mode::Control)
                    && crate::meetdesk_session::grant_live(&g.id)
            })
    }

    // None continues ordinary login. Some(true) keeps only the handshake
    // alive while the controller asks the user, with no terminal user token.
    pub(super) async fn challenge_locked_terminal(&mut self) -> Option<bool> {
        if !self.terminal || crate::meetdesk_session::headless() {
            return None;
        }
        if !self.live_terminal() {
            return Some(false);
        }
        let user = crate::platform::get_active_username();
        if user.is_empty() || crate::platform::is_prelogin() {
            self.send_login_error("请先登录被控电脑的系统桌面，再连接终端")
                .await;
            return Some(false);
        }
        if !crate::platform::is_logon_screen() {
            return None;
        }
        if !self.lr.terminal().meetdesk_verify {
            self.send_login_error("被控电脑已锁屏，请先解锁或升级控制端后验证系统密码")
                .await;
            return Some(false);
        }
        if !self
            .check_failure_with_scope(0, FailureScope::TerminalOsLogin)
            .await
            .1
        {
            return Some(false);
        }
        let mut misc = Misc::new();
        misc.set_meetdesk_terminal_challenge(
            if cfg!(windows) { "Windows" } else { "macOS" }.into(),
        );
        let mut msg = Message::new();
        msg.set_misc(misc);
        self.meetdesk_pending = Some(Pending {
            started: Instant::now(),
            user,
        });
        Some(self.stream.send(&msg).await.is_ok())
    }

    pub(super) async fn verify_locked_terminal(&mut self, msg: Message) -> bool {
        let Some(pending) = self.meetdesk_pending.take() else {
            return false;
        };
        let Some(message::Union::Misc(misc)) = msg.union else {
            return false;
        };
        let Some(misc::Union::MeetdeskTerminalPassword(bytes)) = misc.union else {
            return false;
        };
        let password = zeroize::Zeroizing::new(Vec::from(bytes));
        if password.is_empty() {
            self.send_login_error("已取消系统身份验证").await;
            return false;
        }
        if !self.live_terminal()
            || pending.expired()
            || password.len() > 1024
            || pending.user != crate::platform::get_active_username()
            || !crate::platform::is_logon_screen()
        {
            self.send_login_error("锁屏或会话状态已改变，请重新连接终端")
                .await;
            return false;
        }
        // Serialize OS calls and recheck backoff under the gate. Multiple
        // open challenges must not turn into concurrent authentication attempts.
        static CHECK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
        let Ok(guard) = CHECK.try_lock() else {
            self.send_login_error("另一个验证请求正在处理，请稍后重试")
                .await;
            return false;
        };
        let scope = FailureScope::TerminalOsLogin;
        if !self.check_failure_with_scope(0, scope).await.1 {
            return false;
        }
        let verified = tokio::task::spawn_blocking(move || {
            std::str::from_utf8(&password).is_ok_and(|s| !s.chars().any(char::is_control))
                && identity::verify(&password)
        })
        .await
        .unwrap_or(false);
        if !verified {
            record_os_credential_failure(scope);
            self.send_login_error("系统身份验证失败，请检查被控电脑当前用户的登录密码")
                .await;
            return false;
        }
        drop(guard);
        if pending.expired()
            || !self.live_terminal()
            || pending.user != crate::platform::get_active_username()
        {
            return false;
        }
        // Continue the normal session-user path, including the existing PTY
        // ownership and resume checks. Never request an administrator token.
        if !self.send_logon_response_and_keep_alive().await || !self.authorized {
            return false;
        }
        self.try_start_cm(self.lr.my_id.clone(), self.lr.my_name.clone(), true);
        true
    }
}
