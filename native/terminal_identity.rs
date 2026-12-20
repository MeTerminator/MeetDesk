// Verify only the current physical console account. The caller owns and wipes the
// input bytes. This synchronous check never impersonates the account or unlocks it.
pub(crate) fn verify(password: &[u8]) -> bool {
    #[cfg(any(windows, target_os = "macos"))]
    return verify_with(password, platform::console, platform::authenticate);

    #[cfg(not(any(windows, target_os = "macos")))]
    {
        let _ = password;
        false
    }
}

struct Password(Vec<u16>);

impl Drop for Password {
    fn drop(&mut self) {
        for word in &mut self.0 {
            // Do not let the compiler elide the final write before deallocation.
            unsafe { std::ptr::write_volatile(word, 0) }
        }
    }
}

fn verify_with<I: PartialEq>(
    password: &[u8],
    mut console: impl FnMut() -> Option<I>,
    authenticate: impl FnOnce(&I, &mut [u16]) -> bool,
) -> bool {
    if password.is_empty() || password.len() > 1024 || password.contains(&0) {
        return false;
    }
    let Ok(text) = std::str::from_utf8(password) else {
        return false;
    };
    let Some(user) = console() else {
        return false;
    };
    // A UTF-8 byte count bounds the UTF-16 code units. Never reallocate.
    let mut wide = Password(Vec::with_capacity(text.len() + 1));
    wide.0.extend(text.encode_utf16());
    wide.0.push(0);
    let valid = authenticate(&user, &mut wide.0);
    drop(wide);
    // Directory lookups may block during a logout or fast user switch.
    valid && console() == Some(user)
}

#[cfg(target_os = "macos")]
mod platform {
    use std::{
        ffi::c_void,
        ptr::{null, null_mut},
    };

    type Ref = *const c_void;
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFAllocatorNull: Ref;
        fn CFRelease(object: Ref);
        fn CFEqual(a: Ref, b: Ref) -> u8;
        fn CFArrayGetCount(array: Ref) -> isize;
        fn CFArrayGetValueAtIndex(array: Ref, index: isize) -> Ref;
        fn CFStringCreateWithCharacters(alloc: Ref, chars: *const u16, count: isize) -> Ref;
        fn CFStringCreateMutableWithExternalCharactersNoCopy(
            alloc: Ref,
            chars: *mut u16,
            count: isize,
            capacity: isize,
            allocator: Ref,
        ) -> Ref;
    }
    #[link(name = "SystemConfiguration", kind = "framework")]
    extern "C" {
        fn SCDynamicStoreCopyConsoleUser(store: Ref, uid: *mut u32, gid: *mut u32) -> Ref;
    }
    extern "C" {
        fn geteuid() -> u32;
        fn getuid() -> u32;
    }
    #[link(name = "OpenDirectory", kind = "framework")]
    extern "C" {
        static kODSessionDefault: Ref;
        static kODRecordTypeUsers: Ref;
        static kODAttributeTypeUniqueID: Ref;
        fn ODNodeCreateWithNodeType(alloc: Ref, session: Ref, kind: u32, err: *mut Ref) -> Ref;
        fn ODNodeCopyRecord(node: Ref, kind: Ref, name: Ref, attrs: Ref, err: *mut Ref) -> Ref;
        fn ODRecordCopyValues(record: Ref, attr: Ref, err: *mut Ref) -> Ref;
        fn ODRecordVerifyPassword(record: Ref, password: Ref, err: *mut Ref) -> bool;
    }

    struct Owned(Ref);
    impl Owned {
        fn take(ptr: Ref) -> Option<Self> {
            (!ptr.is_null()).then(|| Self(ptr))
        }
    }
    impl Drop for Owned {
        fn drop(&mut self) {
            unsafe { CFRelease(self.0) }
        }
    }
    pub(super) struct User {
        name: Owned,
        uid: u32,
    }
    impl PartialEq for User {
        fn eq(&self, other: &Self) -> bool {
            self.uid == other.uid && unsafe { CFEqual(self.name.0, other.name.0) != 0 }
        }
    }

    pub(super) fn console() -> Option<User> {
        let mut uid = 0;
        unsafe {
            let name = Owned::take(SCDynamicStoreCopyConsoleUser(null(), &mut uid, null_mut()))?;
            if uid == 0 || uid != getuid() || uid != geteuid() {
                return None;
            }
            Some(User { name, uid })
        }
    }

    fn record(user: &User) -> Option<Owned> {
        const AUTHENTICATION_NODE: u32 = 0x2201; // kODNodeTypeAuthentication
        unsafe {
            let node = Owned::take(ODNodeCreateWithNodeType(
                null(),
                kODSessionDefault,
                AUTHENTICATION_NODE,
                null_mut(),
            ))?;
            let record = Owned::take(ODNodeCopyRecord(
                node.0,
                kODRecordTypeUsers,
                user.name.0,
                kODAttributeTypeUniqueID,
                null_mut(),
            ))?;
            // The search node can contain both local and directory accounts.
            // An identically named record with a different UID is not sufficient.
            let ids = Owned::take(ODRecordCopyValues(
                record.0,
                kODAttributeTypeUniqueID,
                null_mut(),
            ))?;
            let digits: Vec<_> = user.uid.to_string().encode_utf16().collect();
            let expected = Owned::take(CFStringCreateWithCharacters(
                null(),
                digits.as_ptr(),
                digits.len() as isize,
            ))?;
            if CFArrayGetCount(ids.0) != 1
                || CFEqual(expected.0, CFArrayGetValueAtIndex(ids.0, 0)) == 0
            {
                return None;
            }
            Some(record)
        }
    }

    pub(super) fn authenticate(user: &User, password: &mut [u16]) -> bool {
        let Some(record) = record(user) else {
            return false;
        };
        let len = (password.len() - 1) as isize;
        unsafe {
            // Keep the external storage under our control until the synchronous
            // verification and CFRelease both finish. Exclude the trailing NUL.
            let Some(secret) = Owned::take(CFStringCreateMutableWithExternalCharactersNoCopy(
                null(),
                password.as_mut_ptr(),
                len,
                len,
                kCFAllocatorNull,
            )) else {
                return false;
            };
            ODRecordVerifyPassword(record.0, secret.0, null_mut())
        }
    }
}

#[cfg(windows)]
mod platform {
    use std::{
        ffi::c_void,
        mem::size_of_val,
        os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle, RawHandle},
        ptr::{null, null_mut},
    };

    #[link(name = "kernel32")]
    extern "system" {
        fn WTSGetActiveConsoleSessionId() -> u32;
        fn ProcessIdToSessionId(pid: u32, session: *mut u32) -> i32;
        fn GetCurrentProcess() -> RawHandle;
    }
    #[link(name = "wtsapi32")]
    extern "system" {
        fn WTSQuerySessionInformationW(
            server: RawHandle,
            session: u32,
            class: i32,
            data: *mut *mut u16,
            size: *mut u32,
        ) -> i32;
        fn WTSFreeMemory(data: *mut c_void);
        fn WTSQueryUserToken(session: u32, token: *mut RawHandle) -> i32;
    }
    #[link(name = "advapi32")]
    extern "system" {
        fn OpenProcessToken(process: RawHandle, access: u32, token: *mut RawHandle) -> i32;
        fn GetTokenInformation(
            token: RawHandle,
            class: i32,
            data: *mut c_void,
            size: u32,
            used: *mut u32,
        ) -> i32;
        fn LookupAccountNameW(
            system: *const u16,
            name: *const u16,
            sid: *mut c_void,
            size: *mut u32,
            domain: *mut u16,
            chars: *mut u32,
            kind: *mut i32,
        ) -> i32;
        fn EqualSid(first: *const c_void, second: *const c_void) -> i32;
        fn LogonUserW(
            name: *const u16,
            domain: *const u16,
            password: *const u16,
            kind: u32,
            provider: u32,
            token: *mut RawHandle,
        ) -> i32;
    }

    type Sid = [u32; 17]; // SECURITY_MAX_SID_SIZE = 68 bytes, DWORD aligned
    #[derive(PartialEq)]
    pub(super) struct User {
        session: u32,
        name: Vec<u16>,
        domain: Vec<u16>,
        sid: Sid,
    }

    fn session_field(session: u32, class: i32) -> Option<Vec<u16>> {
        let mut data = null_mut();
        let mut size = 0;
        unsafe {
            if WTSQuerySessionInformationW(null_mut(), session, class, &mut data, &mut size) == 0
                || data.is_null()
            {
                return None;
            }
            let text = std::slice::from_raw_parts(data, size as usize / 2).to_vec();
            WTSFreeMemory(data.cast());
            let chars = text.strip_suffix(&[0])?;
            if size % 2 != 0 || chars.is_empty() || chars.contains(&0) {
                return None;
            }
            Some(text)
        }
    }

    fn token_matches(token: OwnedHandle, sid: &Sid) -> bool {
        // TOKEN_USER starts with SID_AND_ATTRIBUTES, followed by room for the
        // variable-length SID. Compare before moving or dropping this buffer.
        const TOKEN_USER: i32 = 1;
        #[repr(C)]
        struct SidAndAttributes {
            sid: *const c_void,
            attributes: u32,
        }
        #[repr(C)]
        struct TokenUser {
            user: SidAndAttributes,
            storage: Sid,
        }
        let mut buffer = TokenUser {
            user: SidAndAttributes {
                sid: null(),
                attributes: 0,
            },
            storage: Sid::default(),
        };
        let mut used = 0;
        unsafe {
            GetTokenInformation(
                token.as_raw_handle(),
                TOKEN_USER,
                std::ptr::addr_of_mut!(buffer).cast(),
                size_of_val(&buffer) as u32,
                &mut used,
            ) != 0
                && !buffer.user.sid.is_null()
                && EqualSid(buffer.user.sid, sid.as_ptr().cast()) != 0
        }
    }

    fn console_token(session: u32) -> Option<OwnedHandle> {
        const TOKEN_QUERY: u32 = 8;
        let mut token = null_mut();
        unsafe {
            // WTSQueryUserToken requires LocalSystem. For a normal host the
            // process must itself be running in the active physical session.
            if WTSQueryUserToken(session, &mut token) == 0 {
                let mut own_session = 0;
                if ProcessIdToSessionId(std::process::id(), &mut own_session) == 0
                    || own_session != session
                    || OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0
                {
                    return None;
                }
            }
            (!token.is_null()).then(|| OwnedHandle::from_raw_handle(token))
        }
    }

    pub(super) fn console() -> Option<User> {
        const WTS_USER_NAME: i32 = 5;
        const WTS_DOMAIN_NAME: i32 = 7;
        const SID_TYPE_USER: i32 = 1;
        let session = unsafe { WTSGetActiveConsoleSessionId() };
        if session == 0 || session == u32::MAX {
            return None;
        }
        let name = session_field(session, WTS_USER_NAME)?;
        let domain = session_field(session, WTS_DOMAIN_NAME)?;
        let mut qualified = domain[..domain.len() - 1].to_vec();
        qualified.push(b'\\' as u16);
        qualified.extend_from_slice(&name);
        let mut sid = Sid::default();
        let mut size = size_of_val(&sid) as u32;
        let mut referenced_domain = [0u16; 256];
        let mut chars = referenced_domain.len() as u32;
        let mut kind = 0;
        let ok = unsafe {
            LookupAccountNameW(
                null(),
                qualified.as_ptr(),
                sid.as_mut_ptr().cast(),
                &mut size,
                referenced_domain.as_mut_ptr(),
                &mut chars,
                &mut kind,
            )
        };
        if ok == 0 || kind != SID_TYPE_USER || !token_matches(console_token(session)?, &sid) {
            return None;
        }
        Some(User {
            session,
            name,
            domain,
            sid,
        })
    }

    pub(super) fn authenticate(user: &User, password: &mut [u16]) -> bool {
        // NETWORK does not cache credentials. Query and immediately close the
        // resulting token; it is never assigned to a process or thread.
        const LOGON32_LOGON_NETWORK: u32 = 3;
        const LOGON32_PROVIDER_DEFAULT: u32 = 0;
        let mut token = null_mut();
        unsafe {
            LogonUserW(
                user.name.as_ptr(),
                user.domain.as_ptr(),
                password.as_ptr(),
                LOGON32_LOGON_NETWORK,
                LOGON32_PROVIDER_DEFAULT,
                &mut token,
            ) != 0
                && !token.is_null()
                && token_matches(OwnedHandle::from_raw_handle(token), &user.sid)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::verify_with;

    #[test]
    fn malformed_input_never_reaches_account_lookup() {
        // Keep system APIs linked in standalone builds, without logging on.
        std::hint::black_box(super::verify as fn(&[u8]) -> bool);
        for input in [b"".as_slice(), b"abc\0xyz", b"\xff", &[1; 1025]] {
            assert!(!verify_with::<()>(input, || panic!(), |_, _| panic!()));
        }
    }

    #[test]
    fn no_console_or_switched_user_fails_closed() {
        assert!(!verify_with::<()>(b"x", || None, |_, _| panic!()));
        for after in [None, Some(2)] {
            let mut reads = [Some(1), after].into_iter();
            assert!(!verify_with(b"x", || reads.next().unwrap(), |_, _| true));
        }
    }

    #[test]
    fn one_attempt_preserves_unicode_and_spaces() {
        for ok in [false, true] {
            let result = verify_with(
                " 汉🐈 ".as_bytes(),
                || Some(1),
                |_, pw| {
                    assert_eq!(pw, [32, 0x6c49, 0xd83d, 0xdc08, 32, 0]);
                    ok
                },
            );
            assert_eq!(result, ok);
        }
    }
}
