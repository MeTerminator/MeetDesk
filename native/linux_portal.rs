//! Give the bundled encoder a fresh PipeWire connection for each probe or
//! capture restart. Duplicating the active GStreamer socket would interleave
//! two independent PipeWire protocol streams.
use dbus::arg::{OwnedFd, PropMap};
use hbb_common::tokio::process::Command;
use nix::{
    libc,
    sys::socket::{sendmsg, ControlMessage, MsgFlags},
};
use scrap::wayland::pipewire::{get_portal, RDP_SESSION_INFO};
use std::{
    io::{self, IoSlice, Read, Write},
    os::{fd::AsRawFd, unix::net::UnixStream},
    sync::Arc,
};

pub(super) fn attach(command: &mut Command, display: &str) -> io::Result<()> {
    let (connection, session, stream) = {
        let state = RDP_SESSION_INFO.lock().unwrap();
        let info = state
            .as_ref()
            .ok_or_else(|| io::Error::other("No active portal session"))?;
        let stream = info
            .streams
            .iter()
            .find(|s| s.get_size().0 > 0 && display == format!("portal-{}", s.path))
            .ok_or_else(|| io::Error::other("Monitor is no longer shared"))?;
        let (conn, session) = info.route(stream.path);
        (Arc::downgrade(&conn), session, *stream)
    };
    let (mut host, child) = UnixStream::pair()?;
    let (width, height) = stream.get_size();
    let (x, y) = stream.get_position();
    let fd = child.as_raw_fd();
    command.env("MEETDESK_PORTAL_SNAPSHOT", "1");
    command.env(
        "MEETDESK_PORTAL",
        format!("{fd} {} {width} {height} {x} {y}", stream.path),
    );
    // Keep CLOEXEC in the parent. Only this child inherits the private socket.
    unsafe {
        command.pre_exec(move || {
            if libc::fcntl(child.as_raw_fd(), libc::F_SETFD, 0) < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    std::thread::Builder::new()
        .name("sunshine-portal".into())
        .spawn(move || {
            let mut request = [0];
            while host.read_exact(&mut request).is_ok() {
                let Some(conn) = connection.upgrade() else {
                    break;
                };
                // KWin may only deliver damage after a second consumer joins.
                // Reply with a tightly packed BGRx frame or a zero-size header.
                if request[0] == 2 {
                    let (width, height, pixels) =
                        scrap::wayland::pipewire::portal_snapshot(&conn, stream.path)
                            .unwrap_or_default();
                    if host.write_all(&width.to_ne_bytes()).is_err()
                        || host.write_all(&height.to_ne_bytes()).is_err()
                        || host.write_all(&pixels).is_err()
                    {
                        break;
                    }
                    continue;
                }
                if request[0] != 1 {
                    break;
                }
                let result: Result<(OwnedFd,), _> = get_portal(&conn).method_call(
                    "org.freedesktop.portal.ScreenCast",
                    "OpenPipeWireRemote",
                    (session.clone(), PropMap::new()),
                );
                let remote = match result {
                    Ok((remote,)) => remote,
                    Err(err) => {
                        hbb_common::log::warn!("Cannot open shared PipeWire stream: {err}");
                        break;
                    }
                };
                if sendmsg::<()>(
                    host.as_raw_fd(),
                    &[IoSlice::new(&[1])],
                    &[ControlMessage::ScmRights(&[remote.as_raw_fd()])],
                    MsgFlags::MSG_NOSIGNAL,
                    None,
                )
                .is_err()
                {
                    break;
                }
            }
        })?;
    Ok(())
}
