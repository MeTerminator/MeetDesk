// The scheduled task and the interactive CLI use the same Windows user's profile.
// Never fall back to machine-wide protection or a UI prompt during boot.
use std::{io, ptr, slice};
use windows_sys::Win32::{
    Foundation::LocalFree,
    Security::Cryptography::{
        CryptProtectData, CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB,
    },
};

pub fn protect(data: &[u8]) -> io::Result<Vec<u8>> {
    transform(data, true)
}

pub fn unprotect(data: &[u8]) -> io::Result<Vec<u8>> {
    transform(data, false)
}

fn transform(data: &[u8], encrypt: bool) -> io::Result<Vec<u8>> {
    let input = CRYPT_INTEGER_BLOB {
        cbData: data
            .len()
            .try_into()
            .map_err(|_| io::ErrorKind::InvalidInput)?,
        pbData: data.as_ptr().cast_mut(),
    };
    let mut output = CRYPT_INTEGER_BLOB::default();
    // DPAPI borrows the input for this call and allocates the result with LocalAlloc.
    unsafe {
        let ok = if encrypt {
            CryptProtectData(
                &input,
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        } else {
            CryptUnprotectData(
                &input,
                ptr::null_mut(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        };
        if ok == 0 {
            return Err(io::Error::last_os_error());
        }
        if output.pbData.is_null() {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let bytes = slice::from_raw_parts(output.pbData, output.cbData as usize).to_vec();
        LocalFree(output.pbData.cast());
        Ok(bytes)
    }
}

#[test]
fn round_trip_and_reject_truncation() -> io::Result<()> {
    let data = "test credential 测试".as_bytes();
    let encrypted = protect(data)?;
    assert_ne!(encrypted, data);
    assert_eq!(unprotect(&encrypted)?, data);
    assert!(unprotect(&encrypted[..encrypted.len() / 2]).is_err());
    Ok(())
}
