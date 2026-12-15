use std::time::{Duration, Instant};

// The portable service needs up to 15s to complete its authenticated handshake.
// A successful process launch alone does not mean capture is available.
#[derive(Default)]
pub(super) struct HelperHealth {
    attempts: usize,
    deadline: Option<Instant>,
    video: bool,
}

impl HelperHealth {
    pub(super) fn should_start(&mut self, now: Instant, ready: bool, video: bool) -> bool {
        let new_session = video && !self.video;
        self.video = video;
        if ready {
            self.attempts = 0;
            self.deadline = None;
            return false;
        }
        if self.deadline.is_some_and(|deadline| now < deadline) {
            return false;
        }
        // Bound retries on persistent driver or policy errors. After that only
        // a new desktop session can trigger another attempt, at most once/minute.
        if self.attempts >= 3 && !new_session {
            return false;
        }
        let delay = if self.attempts < 2 { 20 } else { 60 };
        self.deadline = Some(now + Duration::from_secs(delay));
        self.attempts += 1;
        true
    }
}

#[derive(Default)]
pub(crate) struct SecureCapture {
    waiting: Option<Instant>,
    timed_out: bool,
    missing: bool,
    retried: bool,
}

impl SecureCapture {
    // Keep fallback available while IPC is down. A reconnect gets one fresh
    // negotiation per desktop switch, even if a previous host timed out.
    pub(crate) fn fallback(
        &mut self,
        now: Instant,
        secure: bool,
        connected: bool,
        delivered: Option<bool>,
    ) -> bool {
        if !secure {
            *self = Self::default();
            return false;
        }
        if !connected {
            self.missing = true;
            self.waiting = None;
            return true;
        }
        if self.missing {
            if self.retried {
                return true;
            }
            self.missing = false;
            self.retried = true;
            self.timed_out = false;
        }
        if self.timed_out {
            return true;
        }
        // None means Sunshine has not returned an offer yet. Its startup
        // timeout is independent of the wait for a helper frame.
        if delivered == Some(false) {
            let start = *self.waiting.get_or_insert(now);
            self.timed_out = now.duration_since(start) >= Duration::from_secs(8);
        } else {
            self.waiting = None;
        }
        self.timed_out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovery_after_long_ipc_outage_is_bounded() {
        let mut capture = SecureCapture::default();
        let at = |s| Instant::now() + Duration::from_secs(s);
        assert!(capture.fallback(at(0), true, false, Some(false)));
        assert!(!capture.fallback(at(20), true, true, None));
        assert!(!capture.fallback(at(45), true, true, Some(false)));
        assert!(!capture.fallback(at(51), true, true, Some(true)));
        assert!(capture.fallback(at(52), true, false, None));
        assert!(capture.fallback(at(53), true, true, None));
        assert!(!capture.fallback(at(54), false, false, None));
    }

    #[test]
    fn timeout_counts_only_continuous_missing_frames_with_a_host() {
        let mut capture = SecureCapture::default();
        let now = Instant::now();
        let at = |s| now + Duration::from_secs(s);
        assert!(!capture.fallback(at(0), true, true, None));
        assert!(!capture.fallback(at(30), true, true, Some(false)));
        assert!(!capture.fallback(at(35), true, true, Some(true)));
        assert!(!capture.fallback(at(60), true, true, Some(false)));
        assert!(capture.fallback(at(68), true, true, Some(false)));
        assert!(capture.fallback(at(69), true, true, None));
        assert!(capture.fallback(at(70), true, false, None));
        assert!(!capture.fallback(at(71), true, true, None));
    }

    #[test]
    fn waits_for_handshake_and_recovers_after_disconnect() {
        let mut health = HelperHealth::default();
        let now = Instant::now();
        assert!(health.should_start(now, false, false));
        assert!(!health.should_start(now + Duration::from_secs(14), false, true));
        assert!(health.should_start(now + Duration::from_secs(20), false, true));
        assert!(!health.should_start(now + Duration::from_secs(21), true, true));
        assert!(health.should_start(now + Duration::from_secs(45), false, true));
    }

    #[test]
    fn persistent_failure_needs_fresh_session_after_budget() {
        let mut health = HelperHealth::default();
        let at = |s| Instant::now() + Duration::from_secs(s);
        for s in [0, 20, 40] {
            assert!(health.should_start(at(s), false, false));
        }
        assert!(!health.should_start(at(60), false, true));
        assert!(!health.should_start(at(120), false, true));
        assert!(!health.should_start(at(121), false, false));
        assert!(health.should_start(at(122), false, true));
    }
}
