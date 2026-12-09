use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, AtomicUsize},
        Arc, LazyLock, Mutex, Weak,
    },
};

// Two authenticated transports can briefly serve the same grant during promotion.
// The native display handles belong to the grant until its last transport closes.
static LEASES: LazyLock<Mutex<HashMap<String, Weak<DisplayLease>>>> =
    LazyLock::new(Default::default);

pub(super) struct DisplayLease {
    grant: String,
    #[cfg(target_os = "macos")]
    pub previous_display: Mutex<Option<String>>,
    pub owner: i32,
    pub selected: AtomicUsize,
    pub exclusive: AtomicBool,
    pub virtual_only: AtomicBool,
    pub muted: AtomicBool,
    pub extended: AtomicBool,
}

impl DisplayLease {
    pub fn acquire(grant: &str, owner: i32) -> Arc<Self> {
        let mut leases = LEASES.lock().unwrap();
        if let Some(existing) = leases.get(grant).and_then(Weak::upgrade) {
            return existing;
        }
        let lease = Arc::new(Self {
            grant: grant.to_owned(),
            #[cfg(target_os = "macos")]
            previous_display: Mutex::new(None),
            owner,
            selected: AtomicUsize::new(usize::MAX),
            exclusive: AtomicBool::new(false),
            virtual_only: AtomicBool::new(false),
            muted: AtomicBool::new(false),
            extended: AtomicBool::new(false),
        });
        leases.insert(grant.to_owned(), Arc::downgrade(&lease));
        lease
    }
}

impl Drop for DisplayLease {
    fn drop(&mut self) {
        let mut leases = LEASES.lock().unwrap();
        if leases
            .get(&self.grant)
            .is_some_and(|entry| entry.strong_count() == 0)
        {
            leases.remove(&self.grant);
        }
        drop(leases);
        unsafe { super::meetdesk_display_release(self.owner) };
    }
}
