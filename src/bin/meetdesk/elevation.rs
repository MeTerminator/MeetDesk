#[cfg(windows)]
pub(super) use windows::{is_elevated, relaunch, show_startup_error, wait_for_previous};

fn command_line(arguments: impl IntoIterator<Item = Vec<u16>>) -> Vec<u16> {
    use std::iter::repeat_n;

    const QUOTE: u16 = b'"' as u16;
    const SLASH: u16 = b'\\' as u16;
    let mut line = Vec::new();
    for argument in arguments {
        if !line.is_empty() {
            line.push(b' ' as u16);
        }
        line.push(QUOTE);
        let mut slashes = 0;
        for unit in argument {
            if unit == SLASH {
                slashes += 1;
                continue;
            }
            let escaped = if unit == QUOTE {
                slashes * 2 + 1
            } else {
                slashes
            };
            line.extend(repeat_n(SLASH, escaped));
            line.push(unit);
            slashes = 0;
        }
        line.extend(repeat_n(SLASH, slashes * 2));
        line.push(QUOTE);
    }
    line.push(0);
    line
}

#[cfg(windows)]
mod windows {
    use std::{
        io,
        mem::size_of,
        os::windows::{
            ffi::OsStrExt,
            io::{AsRawHandle, FromRawHandle, OwnedHandle},
        },
        ptr::null_mut,
        time::{Duration, Instant},
    };

    use anyhow::{bail, Result};
    use windows_sys::Win32::{
        Foundation::{
            ERROR_ACCESS_DENIED, ERROR_CANCELLED, ERROR_INVALID_PARAMETER, ERROR_NO_MORE_FILES,
            INVALID_HANDLE_VALUE, WAIT_OBJECT_0, WAIT_TIMEOUT,
        },
        Security::{GetTokenInformation, TokenElevation, TOKEN_ELEVATION, TOKEN_QUERY},
        System::Diagnostics::ToolHelp::{
            CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W,
            TH32CS_SNAPPROCESS,
        },
        System::Threading::{
            GetCurrentProcess, OpenProcess, OpenProcessToken, WaitForSingleObject,
            PROCESS_SYNCHRONIZE,
        },
        UI::{
            Shell::{ShellExecuteExW, SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC, SHELLEXECUTEINFOW},
            WindowsAndMessaging::{MessageBoxW, MB_ICONERROR, SW_SHOWNORMAL},
        },
    };

    pub(in super::super) fn is_elevated() -> bool {
        let mut token = null_mut();
        if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) } == 0 {
            return false;
        }
        let token = unsafe { OwnedHandle::from_raw_handle(token) };
        let mut elevation = TOKEN_ELEVATION::default();
        let mut returned = 0;
        let result = unsafe {
            GetTokenInformation(
                token.as_raw_handle(),
                TokenElevation,
                (&mut elevation as *mut TOKEN_ELEVATION).cast(),
                size_of::<TOKEN_ELEVATION>() as u32,
                &mut returned,
            )
        };
        result != 0 && elevation.TokenIsElevated != 0
    }

    pub(in super::super) fn relaunch() -> io::Result<bool> {
        let file: Vec<_> = std::env::current_exe()?
            .as_os_str()
            .encode_wide()
            .chain([0])
            .collect();
        let directory: Vec<_> = std::env::current_dir()?
            .as_os_str()
            .encode_wide()
            .chain([0])
            .collect();
        let verb: Vec<_> = "runas".encode_utf16().chain([0]).collect();
        let parameters = super::command_line(
            std::env::args_os()
                .skip(1)
                .map(|arg| arg.encode_wide().collect())
                .chain([
                    "--wait-for-process".encode_utf16().collect(),
                    std::process::id().to_string().encode_utf16().collect(),
                ]),
        );
        let mut launch = SHELLEXECUTEINFOW {
            cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
            fMask: SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI,
            lpVerb: verb.as_ptr(),
            lpFile: file.as_ptr(),
            lpParameters: parameters.as_ptr(),
            lpDirectory: directory.as_ptr(),
            nShow: SW_SHOWNORMAL,
            ..Default::default()
        };
        if unsafe { ShellExecuteExW(&mut launch) } != 0 {
            return Ok(true);
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() == Some(ERROR_CANCELLED as i32) {
            Ok(false)
        } else {
            Err(error)
        }
    }

    pub(in super::super) fn show_startup_error(error: &anyhow::Error) {
        let message: Vec<_> = format!("{error:#}").encode_utf16().chain([0]).collect();
        let title: Vec<_> = "MeetDesk".encode_utf16().chain([0]).collect();
        unsafe {
            MessageBoxW(null_mut(), message.as_ptr(), title.as_ptr(), MB_ICONERROR);
        }
    }

    fn process_exists(pid: u32) -> io::Result<bool> {
        let snapshot = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) };
        if snapshot == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let snapshot = unsafe { OwnedHandle::from_raw_handle(snapshot) };
        let mut entry = PROCESSENTRY32W {
            dwSize: size_of::<PROCESSENTRY32W>() as u32,
            ..Default::default()
        };
        let mut found = unsafe { Process32FirstW(snapshot.as_raw_handle(), &mut entry) };
        while found != 0 {
            if entry.th32ProcessID == pid {
                return Ok(true);
            }
            found = unsafe { Process32NextW(snapshot.as_raw_handle(), &mut entry) };
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() == Some(ERROR_NO_MORE_FILES as i32) {
            Ok(false)
        } else {
            Err(error)
        }
    }

    pub(in super::super) fn wait_for_previous(pid: u32) -> Result<()> {
        let process = unsafe { OpenProcess(PROCESS_SYNCHRONIZE, 0, pid) };
        if process.is_null() {
            let error = io::Error::last_os_error();
            if error.raw_os_error() == Some(ERROR_INVALID_PARAMETER as i32) {
                return Ok(());
            }
            // UAC may have launched us under a different administrator account.
            if error.raw_os_error() == Some(ERROR_ACCESS_DENIED as i32) {
                let deadline = Instant::now() + Duration::from_secs(30);
                while process_exists(pid)? {
                    if Instant::now() >= deadline {
                        bail!("等待旧的 MeetDesk 进程退出超时");
                    }
                    std::thread::sleep(Duration::from_millis(100));
                }
                return Ok(());
            }
            return Err(error.into());
        }
        let process = unsafe { OwnedHandle::from_raw_handle(process) };
        match unsafe { WaitForSingleObject(process.as_raw_handle(), 30_000) } {
            WAIT_OBJECT_0 => Ok(()),
            WAIT_TIMEOUT => bail!("等待旧的 MeetDesk 进程退出超时"),
            _ => Err(io::Error::last_os_error().into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::command_line;

    #[test]
    fn relaunch_keeps_quoted_paths_and_trailing_backslashes() {
        let line = command_line(
            ["--data-dir", r"C:\我的 软件\", r#"a"b"#, ""]
                .into_iter()
                .map(|arg| arg.encode_utf16().collect()),
        );
        assert_eq!(
            String::from_utf16(&line[..line.len() - 1]).unwrap(),
            r#""--data-dir" "C:\我的 软件\\" "a\"b" """#,
        );
        assert_eq!(line.last(), Some(&0));
    }
}
