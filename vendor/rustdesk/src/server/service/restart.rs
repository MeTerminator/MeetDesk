use std::{fmt, time::Duration};

/// A requested keyframe or format change needs a fresh encoder, not fault recovery.
/// Keep real encoder and capture errors (including legacy "SWITCH" errors) distinct.
#[derive(Debug)]
pub struct VideoRefresh;

impl fmt::Display for VideoRefresh {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("video refresh requested")
    }
}

impl std::error::Error for VideoRefresh {}

#[derive(Default)]
pub struct RefreshLimiter {
    restarted: bool,
}

impl RefreshLimiter {
    // Never spin if the requested configuration keeps oscillating. A stable
    // capture interval or a new service run restores one prompt restart.
    pub fn immediate(&mut self, runtime: Duration) -> bool {
        let allow = !self.restarted || runtime >= Duration::from_secs(1);
        self.restarted = true;
        allow
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn switches_are_immediate_but_an_unstable_encoder_cannot_spin() {
        let mut limiter = RefreshLimiter::default();
        assert!(limiter.immediate(Duration::ZERO));
        for _ in 0..100 {
            assert!(!limiter.immediate(Duration::from_millis(10)));
        }
        assert!(!limiter.immediate(Duration::from_millis(999)));
        assert!(limiter.immediate(Duration::from_secs(1)));
        assert!(!limiter.immediate(Duration::ZERO));
    }

    #[test]
    fn fault_text_does_not_request_a_fast_restart() {
        let fault: &dyn std::error::Error = &std::io::Error::other("SWITCH");
        assert!(!fault.is::<VideoRefresh>());
        let refresh: &dyn std::error::Error = &VideoRefresh;
        assert!(refresh.is::<VideoRefresh>());
    }
}
