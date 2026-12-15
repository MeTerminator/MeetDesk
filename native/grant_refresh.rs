use super::tokio;
use std::time::Duration;
use tokio::{
    sync::Notify,
    time::{self, Instant, Interval},
};

/// A hint to the existing presence loop, never a source of authorization.
pub(super) struct GrantRefresh {
    needed: Notify,
    updated: Notify,
}

impl GrantRefresh {
    pub(super) const fn new() -> Self {
        Self {
            needed: Notify::const_new(),
            updated: Notify::const_new(),
        }
    }

    pub(super) async fn resolve<T>(&self, mut lookup: impl FnMut() -> Option<T>) -> Option<T> {
        let until = Instant::now() + Duration::from_millis(1200);
        let mut requested = false;
        loop {
            // Register before reading the cache so a concurrent publication
            // cannot fall between the failed lookup and the wait.
            let changed = self.updated.notified();
            let grant = lookup();
            if grant.is_some() || Instant::now() >= until {
                return grant;
            }
            if !requested {
                self.needed.notify_one();
                requested = true;
            }
            if time::timeout_at(until, changed).await.is_err() {
                return lookup();
            }
        }
    }

    pub(super) fn published(&self) {
        self.updated.notify_waiters();
    }

    pub(super) async fn next_pulse(&self, regular: &mut Interval, earliest: &mut Instant) {
        // Keep the ordinary heartbeat independent of incoming connections.
        // Notify retains one permit for a burst while a request is in flight.
        tokio::select! {
            _ = regular.tick() => {}
            _ = async {
                time::sleep_until(*earliest).await;
                self.needed.notified().await;
            } => {
                *earliest = Instant::now() + Duration::from_millis(500);
            }
        }
    }
}
