use std::collections::HashMap;
use std::sync::{Arc, Mutex, Weak};

// The portal thread holds RDP_SESSION_INFO while awaiting a local decision.
// Publish independently so heartbeat processing never waits for that lock.
// None preserves standalone capture outside the MeetDesk host.
static GRANTS: Mutex<Option<HashMap<String, Arc<()>>>> = Mutex::new(None);

pub fn update_desktop_grants<'a>(ids: impl Iterator<Item = &'a str>) {
    let mut guard = GRANTS.lock().unwrap();
    let mut previous = guard.take().unwrap_or_default();
    *guard = Some(ids.map(|id| {
        previous.remove_entry(id).unwrap_or_else(|| (id.to_owned(), Arc::new(())))
    }).collect());
}

pub(super) struct Picker(Option<Vec<Weak<()>>>);

pub(super) fn begin() -> Picker {
    Picker(GRANTS.lock().unwrap().as_ref().map(|grants| {
        grants.values().map(Arc::downgrade).collect()
    }))
}

impl Picker {
    pub(super) fn active(&self) -> bool {
        self.0.as_ref().is_none_or(|grants| grants.iter().any(|g| g.strong_count() != 0))
    }
}
