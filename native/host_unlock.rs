// The input worker may be behind other keyboard or mouse events. Keep the
// password and Return together and discard stale requests before typing.
use super::*;
use zeroize::{Zeroize, Zeroizing};

pub(super) struct Unlock {
    pub(super) password: Zeroizing<String>,
    pub(super) grant: String,
    pub(super) created: Instant,
}

impl Unlock {
    pub(super) fn dispatch(self, connection: Sender, blocked: bool) {
        let apply = move || {
            self.type_if(
                || !connection.is_closed(),
                crate::meetdesk_session::grant_live,
                crate::platform::is_logon_screen,
                |key| {
                    #[cfg(windows)]
                    if !blocked {
                        return handle_key(key);
                    }
                    // BlockInput requires its own thread on Windows. macOS
                    // needs the main queue for the final lock check and input.
                    crate::input_service::handle_key_(key);
                    #[cfg(target_os = "macos")]
                    std::thread::sleep(Duration::from_millis(12));
                },
            );
        };
        #[cfg(windows)]
        apply();
        #[cfg(target_os = "macos")]
        {
            let _ = blocked;
            dispatch::Queue::main().exec_async(apply);
        }
    }

    fn type_if(
        mut self,
        connected: impl Fn() -> bool,
        authorized: impl Fn(&str) -> bool,
        locked: impl FnOnce() -> bool,
        mut input: impl FnMut(&KeyEvent),
    ) {
        let current = || {
            self.created.elapsed() < Duration::from_secs(2)
                && connected()
                && authorized(&self.grant)
        };
        if !current() || !locked() || !current() {
            return;
        }
        let mut key = KeyEvent::new();
        key.mode = KeyboardMode::Legacy.into();
        key.set_seq(std::mem::take(&mut *self.password));
        input(&key);
        key.take_seq().zeroize();
        key.set_control_key(ControlKey::Return);
        CLICK_TIME.store(get_time(), Ordering::SeqCst);
        MOUSE_MOVE_TIME.store(get_time(), Ordering::SeqCst);
        key.down = true;
        input(&key);
        key.down = false;
        input(&key);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stale_unlock_never_types_even_return() {
        for (seconds, connected, authorized, locked) in [
            (3, true, true, true),
            (0, false, true, true),
            (0, true, false, true),
            (0, true, true, false),
        ] {
            let request = Unlock {
                password: Zeroizing::new("fixture".into()),
                grant: "test".into(),
                created: Instant::now() - Duration::from_secs(seconds),
            };
            request.type_if(
                || connected,
                |_| authorized,
                || locked,
                |_| panic!("stale input"),
            );
        }
    }
}
