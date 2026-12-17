use std::collections::HashMap;
use std::error::Error;
use std::os::unix::io::AsRawFd;
use std::process::Command;
use std::sync::{
    atomic::{AtomicBool, AtomicU8, Ordering},
    Arc, Mutex,
};
use std::time::Duration;
use tracing::{debug, error, trace, warn};

use dbus::{
    arg::{OwnedFd, PropMap, RefArg, Variant},
    blocking::{Proxy, SyncConnection},
    message::{MatchRule, MessageType},
    Message,
};

use gstreamer as gst;
use gstreamer::prelude::*;
use gstreamer_app::AppSink;

use lazy_static::lazy_static;
use serde::{Deserialize, Serialize};

use base::platform::linux::{WaylandDisplayInfo, CMD_SH};
use hbb_common::{anyhow::anyhow, bail, config, serde_json, tokio, ResultType};

use super::capturable::PixelProvider;
use super::capturable::{Capturable, Recorder};
use super::display::{clear_wayland_displays_cache, get_displays, Displays};
use super::remote_desktop_portal::OrgFreedesktopPortalRemoteDesktop as remote_desktop_portal;
use super::request_portal::OrgFreedesktopPortalRequestResponse;
use super::screencast_portal::OrgFreedesktopPortalScreenCast as screencast_portal;

mod picker;
pub use picker::update_desktop_grants;

lazy_static! {
    pub static ref RDP_SESSION_INFO: Mutex<Option<RdpSessionInfo>> = Mutex::new(None);
    pub static ref GNOME_PORTAL: bool = std::env::var("XDG_CURRENT_DESKTOP")
        .is_ok_and(|desktop| desktop.split(':').any(|d| d.eq_ignore_ascii_case("GNOME")));
}

#[derive(Serialize, Deserialize)]
// For KDE Plasma only, because GNOME provides position info.
struct PipewireDisplayOffsetCache {
    // We need to compare the displays, because:
    // 1. On Archlinux KDE Plasma
    // 2. One display, and connect, remember share choice.
    // 3. Plug in another monitor.
    // 4. The portal will reuse the restore token, no new share choice dialog, but the share screen is different.
    //    The controlling side will see the new monitor.
    // All displays as one string for easy comparison
    // name1-x1-y1-width1-height1;name2-x2-y2-width2-height2;...
    display_key: String,
    restore_token: String,
    offsets: Vec<(i32, i32)>,
}

// KDE Plasma may not provide position info
static HAS_POSITION_ATTR: AtomicBool = AtomicBool::new(false);
static IS_SERVER_RUNNING: AtomicU8 = AtomicU8::new(0); // 0: uninitialized, 1:true, 2: false

impl PipewireDisplayOffsetCache {
    fn displays_to_key(displays: &Arc<Displays>) -> String {
        displays
            .displays
            .iter()
            .map(|d| format!("{}-{}-{}-{}-{}", d.name, d.x, d.y, d.width, d.height))
            .collect::<Vec<String>>()
            .join(";")
    }
}

#[inline]
pub fn close_session() {
    let _ = RDP_SESSION_INFO.lock().unwrap().take();
    clear_wayland_displays_cache();
    HAS_POSITION_ATTR.store(false, Ordering::SeqCst);
}

#[inline]
pub fn is_rdp_session_hold() -> bool {
    // try_lock: a request waiting for the user holds the slot (no session yet), and so do the short
    // looks while a session is set up. Busy answers no session rather than wait.
    matches!(RDP_SESSION_INFO.try_lock(), Ok(info) if info.is_some())
}

// Retain only the existing selection. A new account grant is still mandatory,
// and dropping the portal session also invalidates its pending timeout.
const RECONNECT_GRACE: Duration = Duration::from_secs(300);

pub fn hold_portal(owner: String) {
    let Ok(mut state) = RDP_SESSION_INFO.try_lock() else { return };
    let Some(info) = state.as_mut() else { return };
    if info.streams.len() < 2 || info.watch.changed
        || info.outputs.is_empty() || info.watch.known != info.watch.candidate
    {
        return;
    }
    let deadline = std::time::Instant::now() + RECONNECT_GRACE;
    if !info.timer_running {
        let conn = Arc::downgrade(&info.conn);
        if std::thread::Builder::new().name("portal-grace".into()).spawn(move || {
            let mut until = deadline;
            loop {
                std::thread::sleep(until.saturating_duration_since(std::time::Instant::now()));
                let mut state = RDP_SESSION_INFO.lock().unwrap();
                let Some(info) = state.as_mut().filter(|i| Arc::as_ptr(&i.conn) == conn.as_ptr())
                    else { return };
                if let Some((_, next)) = &info.reconnect {
                    until = *next;
                    if until > std::time::Instant::now() {
                        continue;
                    }
                    *state = None;
                    clear_wayland_displays_cache();
                    HAS_POSITION_ATTR.store(false, Ordering::SeqCst);
                } else {
                    info.timer_running = false;
                }
                return;
            }
        }).is_err() {
            return;
        }
        info.timer_running = true;
    }
    info.reconnect = Some((owner, deadline));
    if *GNOME_PORTAL {
        // The retained virtual pointer otherwise keeps a touchpad gesture
        // active across disconnects, including the next discrete wheel tick.
        let mut options = PropMap::new();
        options.insert("finish".into(), Variant(Box::new(true)));
        let _ = remote_desktop_portal::notify_pointer_axis(
            &get_portal(&info.conn), &info.session, options, 0.0, 0.0,
        );
    }
}

pub fn resume_portal(owner: &str) {
    let mut state = RDP_SESSION_INFO.lock().unwrap();
    let Some(info) = state.as_mut() else { return };
    let Some((previous, until)) = info.reconnect.take() else { return };
    if previous != owner || std::time::Instant::now() >= until || info.watch.changed
        || !base::platform::linux::get_wayland_displays().is_ok_and(|ds| {
            output_names(&ds) == info.watch.known
                && (!*GNOME_PORTAL || same_mutter_layout(&info.streams, &info.outputs, &ds))
        })
        // Mutter retires nodes when a monitor moves or changes size. Even
        // with unchanged rectangles the user may have ended sharing locally.
        // Check the existing session, never open a new one without consent.
        || (*GNOME_PORTAL && get_portal(&info.conn)
            .open_pipe_wire_remote(info.session.clone(), HashMap::new()).is_err())
    {
        *state = None;
        clear_wayland_displays_cache();
        HAS_POSITION_ATTR.store(false, Ordering::SeqCst);
    }
}

pub fn try_close_session() {
    let mut rdp_info = RDP_SESSION_INFO.lock().unwrap();
    let mut close = false;
    if let Some(rdp_info) = &*rdp_info {
        // A later viewer must select any new or replaced monitor explicitly.
        if (is_server_running() && rdp_info.is_support_restore_token)
            || (std::env::var_os("MEETDESK_CM_ID").is_some()
                && ((rdp_info.streams.len() > 1 && rdp_info.reconnect.is_none()) || rdp_info.watch.changed))
        {
            close = true;
        }
    }
    if close {
        *rdp_info = None;
        clear_wayland_displays_cache();
        HAS_POSITION_ATTR.store(false, Ordering::SeqCst);
    }
}

pub struct RdpSessionInfo {
    reconnect: Option<(String, std::time::Instant)>,
    timer_running: bool,
    watch: OutputWatch,
    extra: HashMap<u64, PortalRoute>,
    outputs: Vec<String>,
    sinks: PortalSinks,
    pub conn: Arc<SyncConnection>,
    pub streams: Vec<PwStreamInfo>,
    pub fd: OwnedFd,
    pub session: dbus::Path<'static>,
    pub is_support_restore_token: bool,
    pub resolution: Arc<Mutex<Option<(usize, usize)>>>,
}

type PortalRoute = (Arc<SyncConnection>, dbus::Path<'static>);

impl Drop for RdpSessionInfo {
    fn drop(&mut self) {
        if std::env::var_os("MEETDESK_CM_ID").is_none() {
            return;
        }
        // Capturables can outlive this slot and keep their D-Bus connections
        // alive. End the actual portal sessions without waiting under the lock.
        let close = |conn: &SyncConnection, path: &dbus::Path<'static>| {
            use dbus::channel::Sender;
            if let Ok(mut msg) = Message::new_method_call(
                "org.freedesktop.portal.Desktop",
                path.clone(),
                "org.freedesktop.portal.Session",
                "Close",
            ) {
                msg.set_no_reply(true);
                let _ = conn.send(msg);
            }
        };
        for (conn, path) in self.extra.values() {
            close(conn, path);
        }
        close(&self.conn, &self.session);
    }
}

impl RdpSessionInfo {
    // A PipeWire node and absolute pointer events belong to the session
    // that granted that node, even when another session covers the same seat.
    pub fn route(&self, path: u64) -> PortalRoute {
        self.extra
            .get(&path)
            .cloned()
            .unwrap_or_else(|| (self.conn.clone(), self.session.clone()))
    }
}

#[derive(Default)]
struct OutputWatch {
    changed: bool,
    known: Vec<String>,
    candidate: Vec<String>,
    pending: std::sync::Weak<()>,
    lifetime: Arc<()>,
}

fn output_names(outputs: &[WaylandDisplayInfo]) -> Vec<String> {
    let mut names: Vec<_> = outputs.iter().map(|o| o.name.clone()).collect();
    names.sort();
    names
}

impl OutputWatch {
    // Wait for two identical enumerations. A declined output stays known
    // until unplugged. Only expired grants are explicitly forgotten.
    fn observe(&mut self, names: Vec<String>) -> Option<PortalAddition> {
        if names.is_empty()
            || names.iter().any(String::is_empty)
            || names.windows(2).any(|w| w[0] == w[1])
        {
            return None;
        }
        if names != self.candidate {
            self.candidate = names;
            return None;
        }
        if self.pending.strong_count() != 0 {
            self.known.retain(|n| names.contains(n));
            return None;
        }
        if self.known == names {
            return None;
        }
        self.changed = true;
        let added: Vec<_> = names
            .iter()
            .filter(|n| !self.known.contains(n))
            .cloned()
            .collect();
        self.known = names;
        if added.is_empty() {
            return None;
        }
        let ticket = Arc::new(());
        self.pending = Arc::downgrade(&ticket);
        Some(PortalAddition {
            ticket,
            lifetime: Arc::downgrade(&self.lifetime),
            names: added,
            grants: Vec::new(),
        })
    }
}

pub struct PortalAddition {
    ticket: Arc<()>,
    lifetime: std::sync::Weak<()>,
    names: Vec<String>,
    grants: Vec<(String, PwStreamInfo, PortalRoute)>,
}

impl PortalAddition {
    // SelectSources is single-use. Leave the current grant, capture and input
    // running while the local user decides on a separate portal connection.
    pub fn prepare(&mut self) -> ResultType<Vec<crate::Display>> {
        let (conn, fd, streams, session, _) =
            request_remote_desktop_while(false, || self.lifetime.strong_count() != 0)?;
        let conn = Arc::new(conn);
        let outputs = base::platform::linux::get_wayland_displays()?;
        let sinks = {
            let state = RDP_SESSION_INFO.lock().unwrap();
            let info = state
                .as_ref()
                .filter(|s| self.current(s))
                .ok_or_else(|| anyhow!("Sharing ended"))?;
            info.sinks.clone()
        };
        let mut displays = Vec::new();
        for stream in streams {
            let Some(mut names) = bind_outputs(&[stream], &outputs) else {
                continue;
            };
            let name = names.remove(0);
            if !self.names.contains(&name) || self.grants.iter().any(|(n, _, _)| n == &name) {
                continue;
            }
            let remote = if displays.is_empty() {
                fd.clone()
            } else {
                get_portal(&conn).open_pipe_wire_remote(session.clone(), HashMap::new())?
            };
            let mut capture =
                PipeWireCapturable::new(conn.clone(), remote, Default::default(), &stream);
            capture.sinks = Some(sinks.clone());
            displays.push(crate::Display::portal(capture));
            self.grants
                .push((name, stream, (conn.clone(), session.clone())));
        }
        Ok(displays)
    }

    fn current(&self, info: &RdpSessionInfo) -> bool {
        info.watch.pending.as_ptr() == Arc::as_ptr(&self.ticket)
    }

    // Called only after every new recorder has started, with the display
    // map locked. Reject a stale response after disconnect or unplug.
    pub fn commit(self, count: usize) -> Option<(Vec<usize>, Vec<PwStreamInfo>)> {
        let mut state = RDP_SESSION_INFO.lock().unwrap();
        let info = state.as_mut().filter(|s| self.current(s))?;
        if info.streams.len() != count
            || self.grants.iter().any(|(name, stream, _)| {
                !info.watch.candidate.contains(name)
                    || info.outputs.contains(name)
                    || info.streams.iter().any(|old| old.size.0 > 0 && old.path == stream.path)
            })
        {
            return None;
        }
        let mut indices = Vec::new();
        for (name, stream, route) in self.grants {
            info.extra.insert(stream.path, route);
            let vacant = info.streams.iter().position(|s| s.size.0 == 0 && s.path == stream.path)
                .or_else(|| info.outputs.iter().position(String::is_empty));
            if let Some(i) = vacant {
                indices.push(i);
                info.outputs[i] = name;
                info.streams[i] = stream;
            } else {
                indices.push(info.outputs.len());
                info.outputs.push(name);
                info.streams.push(stream);
            }
        }
        Some((indices, info.streams.clone()))
    }
}

// Node IDs are local to a PipeWire session. Expose only connectors bound to
// live, approved nodes, never the compositor's list of unshared monitors.
pub fn portal_output_names() -> HashMap<String, String> {
    let Ok(state) = RDP_SESSION_INFO.try_lock() else { return HashMap::new() };
    let Some(info) = state.as_ref() else { return HashMap::new() };
    info.streams.iter().zip(&info.outputs)
        .filter(|(stream, name)| stream.size.0 > 0 && !name.is_empty())
        .map(|(stream, name)| (format!("portal-{}", stream.path), name.clone()))
        .collect()
}

// Bind output names once, while the grant still describes the current layout.
// Never infer a new node from a later monitor occupying the same rectangle.
fn bind_outputs(streams: &[PwStreamInfo], outputs: &[WaylandDisplayInfo]) -> Option<Vec<String>> {
    let mut names = Vec::new();
    for stream in streams {
        let mut matches = outputs.iter().filter(|d| {
            !d.name.is_empty()
                && (d.x, d.y) == stream.position
                && d.logical_size == Some((stream.size.0 as i32, stream.size.1 as i32))
        });
        let output = matches.next()?;
        if matches.next().is_some()
            || names.contains(&output.name)
            || outputs.iter().filter(|d| d.name == output.name).count() != 1
        {
            return None;
        }
        names.push(output.name.clone());
    }
    Some(names)
}

fn same_mutter_layout(
    streams: &[PwStreamInfo],
    approved: &[String],
    displays: &[WaylandDisplayInfo],
) -> bool {
    !approved.is_empty() && bind_outputs(streams, displays).as_deref() == Some(approved)
}

fn remap_outputs(
    streams: &[PwStreamInfo],
    names: &[String],
    outputs: &[WaylandDisplayInfo],
) -> Option<Vec<PwStreamInfo>> {
    if streams.len() != names.len() || outputs.is_empty() {
        return None;
    }
    let mut next = streams.to_vec();
    for (stream, name) in next.iter_mut().zip(names) {
        let mut matches = outputs
            .iter()
            .filter(|d| !name.is_empty() && &d.name == name);
        let Some(d) = matches.next() else {
            // Preserve node indices, but never route input to a missing output.
            stream.size = (0, 0);
            continue;
        };
        let (w, h) = d.logical_size?;
        if w <= 0 || h <= 0 || matches.next().is_some() {
            return None;
        }
        stream.position = (d.x, d.y);
        stream.size = (w as usize, h as usize);
    }
    Some(next)
}

// Mutter closes an individual monitor stream when its logical rectangle
// changes, even though the RemoteDesktop session remains open. Reusing its
// node would freeze the picture and can misdirect absolute pointer events.
fn retire_mutter_streams(
    watch: &mut OutputWatch,
    names: &[String],
    previous: &[PwStreamInfo],
    next: &mut [PwStreamInfo],
) {
    for ((name, old), new) in names.iter().zip(previous).zip(next) {
        if !name.is_empty() && new.size.0 > 0 && old.size.0 > 0
            && (old.size != new.size || old.position != new.position)
        {
            watch.known.retain(|n| n != name);
            new.size = (0, 0);
        }
    }
}

pub fn refresh_portal_layout() -> Option<(Vec<PwStreamInfo>, Option<PortalAddition>)> {
    let conn = {
        let state = RDP_SESSION_INFO.try_lock().ok()?;
        let info = state.as_ref().filter(|s| !s.outputs.is_empty())?;
        Arc::downgrade(&info.conn)
    };
    // The compositor round trip must not block mouse events or portal teardown.
    let outputs = base::platform::linux::get_wayland_displays().ok()?;
    let mut state = RDP_SESSION_INFO.try_lock().ok()?;
    let info = state
        .as_mut()
        .filter(|s| conn.as_ptr() == Arc::as_ptr(&s.conn))?;
    let mut next = remap_outputs(&info.streams, &info.outputs, &outputs)?;
    let names = output_names(&outputs);
    let stable = names == info.watch.candidate;
    if *GNOME_PORTAL {
        if !stable {
            // Do not lose the previous rectangles during hotplug debounce.
            info.watch.observe(names);
            return None;
        }
        retire_mutter_streams(&mut info.watch, &info.outputs, &info.streams, &mut next);
    }
    let addition = info.watch.observe(names);
    if stable {
        // A replug may have the same connector name but a new PipeWire node.
        // Retire the binding, retaining indices of all surviving monitors.
        for (name, stream) in info.outputs.iter_mut().zip(&next) {
            if stream.size.0 == 0 && !name.is_empty() {
                name.clear();
                info.extra.remove(&stream.path);
                info.sinks.lock().unwrap().remove(&stream.path);
            }
        }
        while next.len() > 1 && next.last().is_some_and(|s| s.size.0 == 0) {
            next.pop();
            info.outputs.pop();
        }
    }
    info.streams.clone_from(&next);
    Some((next, addition))
}

// Keep a weak handle only. Closing the recorder or the portal invalidates the
// snapshot even if a later session reuses the same PipeWire node number.
type PortalSinks = Arc<Mutex<HashMap<u64, std::sync::Weak<AppSink>>>>;

pub fn portal_snapshot(conn: &Arc<SyncConnection>, path: u64) -> Option<(u32, u32, Vec<u8>)> {
    let sink = {
        let state = RDP_SESSION_INFO.lock().ok()?;
        let info = state
            .as_ref()
            .filter(|s| Arc::ptr_eq(&s.route(path).0, conn))?;
        info.streams
            .iter()
            .find(|s| s.path == path && s.size.0 > 0)?;
        let sinks = info.sinks.lock().ok()?;
        sinks.get(&path)?.upgrade()?
    };
    use std::convert::TryFrom;
    let sample = sink
        .get_property("last-sample")
        .ok()?
        .get::<gst::Sample>()
        .ok()??;
    let caps = sample.get_caps()?.get_structure(0)?;
    let width = u32::try_from(caps.get::<i32>("width").ok()??).ok()?;
    let height = u32::try_from(caps.get::<i32>("height").ok()??).ok()?;
    let format = caps.get::<&str>("format").ok()??;
    let buffer = sample.get_buffer()?;
    if !(1..=8192).contains(&width)
        || !(1..=8192).contains(&height)
        || buffer
            .get_meta::<gstreamer_video::VideoCropMeta>()
            .is_some_and(|m| m.get_rect() != (0, 0, width, height))
    {
        return None;
    }
    let map = buffer.map_readable().ok()?;
    if map.len() != (width * height * 4) as usize {
        return None;
    }
    let mut pixels = map.as_slice().to_vec();
    match format {
        "BGRx" => {}
        "RGBx" => pixels.chunks_exact_mut(4).for_each(|p| p.swap(0, 2)),
        _ => return None,
    }
    Some((width, height, pixels))
}

#[derive(Debug, Clone, Copy)]
pub struct PwStreamInfo {
    pub path: u64,
    source_type: u64,
    position: (i32, i32),
    size: (usize, usize),
}

impl PwStreamInfo {
    pub fn get_size(&self) -> (usize, usize) {
        self.size
    }

    pub fn get_position(&self) -> (i32, i32) {
        self.position
    }

    pub fn contains(&self, x: i32, y: i32) -> bool {
        let (left, top) = self.position;
        x >= left && y >= top
            && (x.abs_diff(left) as usize) < self.size.0
            && (y.abs_diff(top) as usize) < self.size.1
    }
}

#[cfg(test)]
#[test]
fn portal_hotplug_prompts_once_until_a_stable_replug() {
    let mut watch = OutputWatch::default();
    let one = vec!["A".to_string()];
    let both = vec!["A".to_string(), "B".to_string()];
    watch.known = one.clone();
    assert!(watch.observe(both.clone()).is_none());
    let request = watch.observe(both.clone()).unwrap();
    assert_eq!(request.names, ["B"]);
    assert!(watch.observe(both.clone()).is_none());
    drop(request); // cancelled
    assert!(watch.observe(both.clone()).is_none());
    assert!(watch.observe(one.clone()).is_none());
    assert!(watch.observe(one).is_none());
    assert!(watch.observe(both.clone()).is_none());
    let request = watch.observe(both).unwrap();
    drop(watch);
    assert!(request.lifetime.upgrade().is_none());
}

#[test]
fn portal_mutter_requests_only_expired_rectangles_once() {
    let names = vec!["DP-1".to_string(), "DP-2".to_string()];
    let first = PwStreamInfo {
        path: 7,
        source_type: 1,
        position: (0, 0),
        size: (1280, 900),
    };
    let previous = [first, PwStreamInfo { path: 8, position: (1280, 0), ..first }];
    for (position, size) in [((1280, 0), (1024, 720)), ((-1280, 0), (1280, 900))] {
        let mut watch = OutputWatch {
            known: names.clone(),
            candidate: names.clone(),
            ..Default::default()
        };
        let mut next = previous;
        next[1].position = position;
        next[1].size = size;
        retire_mutter_streams(&mut watch, &names, &previous, &mut next);
        assert_eq!(next[0].size, first.size);
        assert_eq!(next[1].size, (0, 0));
        let request = watch.observe(names.clone()).unwrap();
        assert_eq!(request.names, ["DP-2"]);
        drop(request);
        assert!(watch.observe(names.clone()).is_none());
    }
}

#[test]
fn portal_hotplug_ignores_ambiguous_connectors() {
    let mut watch = OutputWatch::default();
    for names in [vec![String::new()], vec!["A".into(), "A".into()]] {
        assert!(watch.observe(names.clone()).is_none());
        assert!(watch.observe(names).is_none());
    }
}

#[test]
fn portal_layout_preserves_granted_nodes_across_reorder_scale_and_removal() {
    let output = |name: &str, x, width| WaylandDisplayInfo {
        name: name.into(),
        x,
        y: 0,
        width: 1280,
        height: 900,
        logical_size: Some((width, width * 900 / 1280)),
        refresh_rate: 60000,
        transform: 0,
    };
    let streams = [
        PwStreamInfo {
            path: 7,
            source_type: 1,
            position: (0, 0),
            size: (1280, 900),
        },
        PwStreamInfo {
            path: 2,
            source_type: 1,
            position: (1280, 0),
            size: (1024, 720),
        },
    ];
    let first = output("DP-1", 0, 1280);
    let second = output("DP-2", 1280, 1024);
    assert!(bind_outputs(&streams, &[first.clone(), first.clone(), second.clone()]).is_none());
    let names = bind_outputs(&streams, &[second.clone(), first.clone()]).unwrap();
    assert!(same_mutter_layout(&streams, &names, &[first.clone(), second.clone()]));
    for changed in [
        output("DP-2", -1024, 1024),
        output("DP-2", 1280, 640),
        output("DP-3", 1280, 1024),
    ] {
        assert!(!same_mutter_layout(&streams, &names, &[first.clone(), changed]));
    }
    let moved = remap_outputs(
        &streams,
        &names,
        &[output("DP-2", -640, 640), output("DP-1", 0, 1280)],
    )
    .unwrap();
    assert_eq!(moved[1].path, 2);
    assert!(moved[1].contains(-640, 449));
    assert!(!moved[1].contains(-640, 450));
    let removed = remap_outputs(
        &moved,
        &names,
        &[output("DP-3", -640, 640), output("DP-1", 0, 1280)],
    )
    .unwrap();
    assert!(!removed[1].contains(-640, 0));
    assert_eq!(removed[0].path, 7);
}

#[cfg(test)]
#[test]
fn portal_bounds_are_logical_and_exclude_the_next_monitor() {
    let stream = PwStreamInfo {
        path: 1,
        source_type: 1,
        position: (-1024, -100),
        size: (1024, 720),
    };
    assert!(stream.contains(-1024, -100));
    assert!(stream.contains(-1, 619));
    assert!(!stream.contains(0, 619));
    assert!(!stream.contains(-1, 620));
    assert!(!stream.contains(-1025, 0));
}

#[derive(Debug)]
pub struct DBusError(String);

impl std::fmt::Display for DBusError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let Self(s) = self;
        write!(f, "{}", s)
    }
}

impl Error for DBusError {}

#[derive(Debug)]
pub struct GStreamerError(String);

impl std::fmt::Display for GStreamerError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let Self(s) = self;
        write!(f, "{}", s)
    }
}

impl Error for GStreamerError {}

#[derive(Clone)]
pub struct PipeWireCapturable {
    sinks: Option<PortalSinks>,
    // connection needs to be kept alive for recording
    dbus_conn: Arc<SyncConnection>,
    fd: OwnedFd,
    path: u64,
    source_type: u64,
    pub primary: bool,
    pub position: (i32, i32),
    pub logical_size: (usize, usize),
    pub physical_size: (usize, usize),
    // False when `physical_size` is the portal size standing in for a resolution get_res() could
    // not read.
    physical_size_measured: bool,
}

impl PipeWireCapturable {
    fn new(
        conn: Arc<SyncConnection>,
        fd: OwnedFd,
        resolution: Arc<Mutex<Option<(usize, usize)>>>,
        stream: &PwStreamInfo,
    ) -> Self {
        // alternative to get screen resolution as stream.size is not always correct ex: on fractional scaling
        // https://github.com/rustdesk/rustdesk/issues/6116#issuecomment-1817724244
        let measured = get_res(Self {
            sinks: None,
            dbus_conn: conn.clone(),
            fd: fd.clone(),
            path: stream.path,
            source_type: stream.source_type,
            primary: false,
            position: stream.position,
            logical_size: stream.size,
            physical_size: (0, 0),
            physical_size_measured: false,
        });
        let physical_size_measured = measured.is_ok();
        let physical_size = measured.unwrap_or(stream.size);
        *resolution.lock().unwrap() = Some(physical_size);
        Self {
            sinks: None,
            dbus_conn: conn,
            fd,
            path: stream.path,
            source_type: stream.source_type,
            primary: false,
            position: stream.position,
            logical_size: stream.size,
            physical_size,
            physical_size_measured,
        }
    }
}

impl std::fmt::Debug for PipeWireCapturable {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "PipeWireCapturable {{dbus: {}, fd: {}, path: {}, source_type: {}}}",
            self.dbus_conn.unique_name(),
            self.fd.as_raw_fd(),
            self.path,
            self.source_type
        )
    }
}

impl Capturable for PipeWireCapturable {
    fn name(&self) -> String {
        let type_str = match self.source_type {
            1 => "Desktop",
            2 => "Window",
            _ => "Unknow",
        };
        format!("Pipewire {}, path: {}", type_str, self.path)
    }

    fn geometry_relative(&self) -> Result<(f64, f64, f64, f64), Box<dyn Error>> {
        Ok((0.0, 0.0, 1.0, 1.0))
    }

    fn before_input(&mut self) -> Result<(), Box<dyn Error>> {
        Ok(())
    }

    fn recorder(&self, _capture_cursor: bool) -> Result<Box<dyn Recorder>, Box<dyn Error>> {
        Ok(Box::new(PipeWireRecorder::new(self.clone())?))
    }
}

fn get_res(capturable: PipeWireCapturable) -> Result<(usize, usize), Box<dyn Error>> {
    let rec = PipeWireRecorder::new(capturable)?;
    if let Some(sample) = rec
        .appsink
        .try_pull_sample(gst::ClockTime::from_mseconds(300))
    {
        let cap = sample
            .get_caps()
            .ok_or("Failed get caps")?
            .get_structure(0)
            .ok_or("Failed to get structure")?;
        let w: i32 = cap.get_value("width")?.get_some()?;
        let h: i32 = cap.get_value("height")?.get_some()?;
        let w = w as usize;
        let h = h as usize;
        Ok((w, h))
    } else {
        Err(Box::new(GStreamerError(
            "Error getting screen resolution".into(),
        )))
    }
}

pub struct PipeWireRecorder {
    refresh: bool,
    buffer: Option<gst::MappedBuffer<gst::buffer::Readable>>,
    buffer_cropped: Vec<u8>,
    pix_fmt: String,
    is_cropped: bool,
    pipeline: gst::Pipeline,
    appsink: Arc<AppSink>,
    width: usize,
    height: usize,
}

// Element creation fails the same way for a plugin that is not installed as for one that is
// broken, so the tag does not claim which. Only the name travels to the peer -- it is what
// says which package to look at -- and the factory's own error stays here in the log.
fn gst_element(name: &str) -> ResultType<gst::Element> {
    gst::ElementFactory::make(name, None).map_err(|e| {
        error!("Failed to create GStreamer element {}: {}", name, e);
        anyhow!(stage_err("gst-plugin", "unavailable", name))
    })
}

impl PipeWireRecorder {
    pub fn new(capturable: PipeWireCapturable) -> ResultType<Self> {
        let pipeline = gst::Pipeline::new(None);
        // Clock waits on stale capture timestamps can exhaust the compositor's buffers.
        pipeline.use_clock(None::<&gst::Clock>);

        let src = gst_element("pipewiresrc")?;
        src.set_property("fd", &capturable.fd.as_raw_fd())?;
        src.set_property("path", &format!("{}", capturable.path))?;
        src.set_property("keepalive_time", &1_000.as_raw_fd())?;

        // For some reason pipewire blocks on destruction of AppSink if this is not set to true,
        // see: https://gitlab.freedesktop.org/pipewire/pipewire/-/issues/982
        src.set_property("always-copy", &true)?;

        // COSMIC/Wayland fix: insert videoconvert between pipewiresrc and appsink.
        // xdg-desktop-portal-cosmic's modifier negotiation fails when the downstream
        // format set is too narrow (appsink only accepts BGRx/RGBx), producing
        // "no more output formats" / not-negotiated (-4). videoconvert accepts any
        // system-memory video/x-raw format, widening negotiation so the portal can
        // settle on a format it can deliver via its SHM path.
        let convert = gst_element("videoconvert")?;

        let sink = gst_element("appsink")?;
        // PipeWire already timestamps and paces capture. Deliver the latest sample
        // immediately so the encoder does not wait for another playback clock.
        sink.set_property("sync", &false)?;
        sink.set_property("enable-last-sample", &capturable.sinks.is_some())?;
        sink.set_property("drop", &true)?;
        sink.set_property("max-buffers", &1u32)?;

        pipeline.add_many(&[&src, &convert, &sink])?;
        src.link(&convert)?;
        convert.link(&sink)?;

        let appsink = sink
            .dynamic_cast::<AppSink>()
            .map_err(|_| GStreamerError("Sink element is expected to be an appsink!".into()))?;
        let mut caps = gst::Caps::new_empty();
        caps.merge_structure(gst::structure::Structure::new(
            "video/x-raw",
            &[("format", &"BGRx")],
        ));
        caps.merge_structure(gst::structure::Structure::new(
            "video/x-raw",
            &[("format", &"RGBx")],
        ));
        appsink.set_caps(Some(&caps));
        let appsink = Arc::new(appsink);
        if let Some(sinks) = &capturable.sinks {
            sinks.lock().unwrap().insert(capturable.path, Arc::downgrade(&appsink));
        }

        // [Workaround]
        // Crash may occur if there are multiple pipelines started at the same time.
        // `pipeline.get_state()` can significantly reduce the probability of crashes,
        // but cannot completely resolve this issue.
        // Adding a short sleep period can also reduce the probability of crashes.
        debug!(
            "[gstreamer] Setting pipeline {} to PLAYING state...",
            capturable.fd.as_raw_fd()
        );
        pipeline.set_state(gst::State::Playing)?;

        if is_server_running() || std::env::var_os("MEETDESK_CM_ID").is_some() {
            // Wait for the state change to actually complete before proceeding.
            // The 2000ms timeout for pipeline state change was chosen based on empirical testing.
            let state_change = pipeline.get_state(gst::ClockTime::from_mseconds(2000));
            match state_change {
                (Ok(_), gst::State::Playing, _) => {
                    debug!(
                        "[gstreamer] Pipeline {} state confirmed as PLAYING.",
                        capturable.fd.as_raw_fd()
                    );
                }
                (result, state, pending) => {
                    warn!(
                    "[gstreamer] Pipeline {} state change incomplete: result={:?}, state={:?}, pending={:?}",
                    capturable.fd.as_raw_fd(), result, state, pending
                );
                }
            }
            std::thread::sleep(std::time::Duration::from_millis(150));
        }

        Ok(Self {
            refresh: false,
            pipeline,
            appsink,
            buffer: None,
            pix_fmt: "".into(),
            width: 0,
            height: 0,
            buffer_cropped: vec![],
            is_cropped: false,
        })
    }
}

impl Recorder for PipeWireRecorder {
    fn refresh(&mut self) {
        self.refresh = true;
    }

    fn capture(&mut self, timeout_ms: u64) -> Result<PixelProvider<'_>, Box<dyn Error>> {
        // A new video subscriber needs the last image even on a motionless
        // output. Prefer any newer sample that is already queued.
        let refresh = std::mem::take(&mut self.refresh) && self.buffer.is_some();
        if let Some(sample) =
            self.appsink
                .try_pull_sample(gst::ClockTime::from_mseconds(if refresh {
                    0
                } else {
                    timeout_ms
                }))
        {
            let cap = sample
                .get_caps()
                .ok_or("Failed get caps")?
                .get_structure(0)
                .ok_or("Failed to get structure")?;
            let w: i32 = cap.get_value("width")?.get_some()?;
            let h: i32 = cap.get_value("height")?.get_some()?;
            let w = w as usize;
            let h = h as usize;
            let pix_fmt = cap
                .get::<&str>("format")?
                .ok_or("Failed to get pixel format")?
                .to_string();

            let buf = sample
                .get_buffer_owned()
                .ok_or_else(|| GStreamerError("Failed to get owned buffer.".into()))?;
            let mut crop = buf
                .get_meta::<gstreamer_video::VideoCropMeta>()
                .map(|m| m.get_rect());
            // only crop if necessary
            if Some((0, 0, w as u32, h as u32)) == crop {
                crop = None;
            }
            let buf = buf
                .into_mapped_buffer_readable()
                .map_err(|_| GStreamerError("Failed to map buffer.".into()))?;
            let buf_size = buf.get_size();
            // BGRx is 4 bytes per pixel
            if buf_size != (w * h * 4) {
                // for some reason the width and height of the caps do not guarantee correct buffer
                // size, so ignore those buffers, see:
                // https://gitlab.freedesktop.org/pipewire/pipewire/-/issues/985
                trace!(
                    "Size of mapped buffer: {} does NOT match size of capturable {}x{}@BGRx, \
                    dropping it!",
                    buf_size,
                    w,
                    h
                );
                return Ok(PixelProvider::NONE);
            } else {
                // The previous mapped sample remains owned until we replace it.
                if !refresh
                    && crop.is_none()
                    && !self.is_cropped
                    && self.width == w
                    && self.height == h
                    && self.pix_fmt == pix_fmt
                    && self.buffer.as_ref().is_some_and(|old| old.as_slice() == buf.as_slice())
                {
                    return Ok(PixelProvider::NONE);
                }
                self.pix_fmt = pix_fmt;
                // Copy region specified by crop into self.buffer_cropped
                // TODO: Figure out if ffmpeg provides a zero copy alternative
                if let Some((x_off, y_off, w_crop, h_crop)) = crop {
                    let x_off = x_off as usize;
                    let y_off = y_off as usize;
                    let w_crop = w_crop as usize;
                    let h_crop = h_crop as usize;
                    self.buffer_cropped.clear();
                    let data = buf.as_slice();
                    // BGRx is 4 bytes per pixel
                    self.buffer_cropped.reserve(w_crop * h_crop * 4);
                    for y in y_off..(y_off + h_crop) {
                        let i = 4 * (w * y + x_off);
                        self.buffer_cropped.extend(&data[i..i + 4 * w_crop]);
                    }
                    self.width = w_crop;
                    self.height = h_crop;
                } else {
                    self.width = w;
                    self.height = h;
                }
                self.is_cropped = crop.is_some();
                self.buffer = Some(buf);
            }
        } else if !refresh {
            return Ok(PixelProvider::NONE);
        }
        if self.buffer.is_none() {
            return Err(Box::new(GStreamerError("No buffer available!".into())));
        }
        let buf = if self.is_cropped {
            self.buffer_cropped.as_slice()
        } else {
            self.buffer
                .as_ref()
                .ok_or("Failed to get buffer as ref")?
                .as_slice()
        };
        match self.pix_fmt.as_str() {
            "BGRx" => Ok(PixelProvider::BGR0(self.width, self.height, buf)),
            "RGBx" => Ok(PixelProvider::RGB0(self.width, self.height, buf)),
            _ => Err(Box::new(GStreamerError(format!(
                "Unreachable! Unknown pix_fmt, {}",
                &self.pix_fmt
            )))),
        }
    }
}

impl Drop for PipeWireRecorder {
    fn drop(&mut self) {
        if let Err(err) = self.pipeline.set_state(gst::State::Null) {
            warn!("Failed to stop GStreamer pipeline: {}.", err);
        }
        // Wait for state change to complete to avoid races during PipeWire teardown.
        let _ = self.pipeline.get_state(gst::ClockTime::from_mseconds(2000));
    }
}

// The portal handshake is four sequential requests whose outcomes arrive as asynchronous
// `Response` signals, so where and why it failed is known only inside the signal handler.
// Recording it here, instead of collapsing every outcome into one `failed` flag, is what lets
// the app side name the real cause rather than guess it from the error text.
#[derive(Clone, Copy)]
enum PortalStage {
    CreateSession = 1,
    SelectDevices = 2,
    SelectSources = 3,
    Start = 4,
    OpenPipeWireRemote = 5,
}

impl PortalStage {
    fn as_str(&self) -> &'static str {
        match self {
            Self::CreateSession => "create-session",
            Self::SelectDevices => "select-devices",
            Self::SelectSources => "select-sources",
            Self::Start => "start",
            Self::OpenPipeWireRemote => "open-pipewire-remote",
        }
    }

    fn from_u8(v: u8) -> Self {
        match v {
            2 => Self::SelectDevices,
            3 => Self::SelectSources,
            4 => Self::Start,
            5 => Self::OpenPipeWireRemote,
            _ => Self::CreateSession,
        }
    }
}

// `wl-stage:<stage>:<kind>:<detail>`, parsed by `map_err_scrap` on the app side. The detail
// reaches the user through a `{}` placeholder in a translated string, so it must not bring
// braces, control characters or unbounded length of its own.
const STAGE_TAG: &str = "wl-stage:";

fn stage_err(stage: &str, kind: &str, detail: &str) -> String {
    let detail: String = detail
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .filter(|c| *c != '{' && *c != '}')
        .take(200)
        .collect();
    format!("{}{}:{}:{}", STAGE_TAG, stage, kind, detail.trim())
}

// The name alone is usually the generic `org.freedesktop.DBus.Error.Failed`; the message is
// where a backend says what it objected to. This ends up in the log, so carry both.
fn dbus_stage_err(stage: &str, err: &dbus::Error) -> String {
    let detail = match (err.name(), err.message()) {
        (Some(name), Some(message)) if !name.is_empty() && !message.is_empty() => {
            format!("{}: {}", name, message)
        }
        (Some(name), _) if !name.is_empty() => name.to_owned(),
        (_, message) => message.unwrap_or_default().to_owned(),
    };
    let kind = match err.name().unwrap_or_default() {
        "org.freedesktop.DBus.Error.UnknownMethod"
        | "org.freedesktop.DBus.Error.UnknownInterface" => "unsupported",
        _ => "dbus",
    };
    stage_err(stage, kind, &detail)
}

#[derive(Clone)]
struct PortalTrace {
    failed: Arc<AtomicBool>,
    reason: Arc<Mutex<Option<String>>>,
    // The stage whose `Response` we are still waiting for, so the polling loop can tell a
    // non-interactive step apart from the one that waits for a human.
    waiting_for: Arc<AtomicU8>,
}

impl PortalTrace {
    fn new() -> Self {
        Self {
            failed: Arc::new(AtomicBool::new(false)),
            reason: Arc::new(Mutex::new(None)),
            waiting_for: Arc::new(AtomicU8::new(PortalStage::CreateSession as u8)),
        }
    }

    fn fail(&self, stage: PortalStage, kind: &str, detail: &str) {
        self.record(stage_err(stage.as_str(), kind, detail));
        self.failed.store(true, Ordering::SeqCst);
    }

    // The first failure is the cause; whatever follows it is a consequence.
    fn record(&self, tag: String) {
        if let Ok(mut reason) = self.reason.lock() {
            if reason.is_none() {
                *reason = Some(tag);
            }
        }
    }

    fn waiting(&self, stage: PortalStage) {
        self.waiting_for.store(stage as u8, Ordering::SeqCst);
    }

    fn waiting_stage(&self) -> PortalStage {
        PortalStage::from_u8(self.waiting_for.load(Ordering::SeqCst))
    }

    fn take_reason(&self) -> Option<String> {
        self.reason.lock().ok().and_then(|mut r| r.take())
    }
}

fn handle_response<F>(
    conn: &SyncConnection,
    path: dbus::Path<'static>,
    mut f: F,
    trace: PortalTrace,
    stage: PortalStage,
) -> Result<dbus::channel::Token, dbus::Error>
where
    F: FnMut(
            OrgFreedesktopPortalRequestResponse,
            &SyncConnection,
            &Message,
        ) -> Result<(), Box<dyn Error>>
        + Send
        + Sync
        + 'static,
{
    let mut m = MatchRule::new();
    m.path = Some(path);
    m.msg_type = Some(MessageType::Signal);
    m.sender = Some("org.freedesktop.portal.Desktop".into());
    m.interface = Some("org.freedesktop.portal.Request".into());
    conn.add_match(m, move |r: OrgFreedesktopPortalRequestResponse, c, m| {
        debug!("Response from DBus: response: {:?}, message: {:?}", r, m);
        match r.response {
            0 => {}
            1 => {
                warn!("DBus response: User cancelled interaction.");
                trace.fail(stage, "declined", "");
                return true;
            }
            2 => {
                warn!("DBus response: User interaction ended in some other way.");
                trace.fail(stage, "ended", "");
                return true;
            }
            c => {
                warn!("DBus response: Unknown error, code: {}.", c);
                trace.fail(stage, "portal-error", &c.to_string());
                return true;
            }
        }
        if let Err(err) = f(r, c, m) {
            let text = err.to_string();
            warn!("Error requesting screen capture via dbus: {}", text);
            if text.starts_with(STAGE_TAG) {
                trace.record(text);
                trace.failed.store(true, Ordering::SeqCst);
            } else {
                trace.fail(trace.waiting_stage(), "internal", &text);
            }
        }
        true
    })
}

// The request object path a portal method call will use, derived from our unique
// bus name and the `handle_token` we pass in the call arguments. Knowing it up
// front lets us subscribe to the `Response` signal *before* making the call.
// https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Request.html
fn get_request_path(
    conn: &SyncConnection,
    handle_token: &str,
) -> Result<dbus::Path<'static>, dbus::Error> {
    let sender = conn.unique_name().trim_start_matches(':').replace('.', "_");
    dbus::Path::new(format!(
        "/org/freedesktop/portal/desktop/request/{}/{}",
        sender, handle_token
    ))
    .map_err(|_| dbus::Error::new_failed("Failed to construct portal request path"))
}

pub fn get_portal(conn: &SyncConnection) -> Proxy<&SyncConnection> {
    conn.with_proxy(
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        Duration::from_millis(1000),
    )
}

fn streams_from_response(response: OrgFreedesktopPortalRequestResponse) -> Vec<PwStreamInfo> {
    (move || {
        Some(
            response
                .results
                .get("streams")?
                .as_iter()?
                .next()?
                .as_iter()?
                .filter_map(|stream| {
                    let mut itr = stream.as_iter()?;
                    let path = itr.next()?.as_u64()?;
                    let (keys, values): (Vec<(usize, &dyn RefArg)>, Vec<(usize, &dyn RefArg)>) =
                        itr.next()?
                            .as_iter()?
                            .enumerate()
                            .partition(|(i, _)| i % 2 == 0);
                    let attributes = keys
                        .iter()
                        .filter_map(|(_, key)| Some(key.as_str()?.to_owned()))
                        .zip(
                            values
                                .iter()
                                .map(|(_, arg)| *arg)
                                .collect::<Vec<&dyn RefArg>>(),
                        )
                        .collect::<HashMap<String, &dyn RefArg>>();
                    let mut info = PwStreamInfo {
                        path,
                        source_type: attributes
                            .get("source_type")
                            .map_or(Some(0), |v| v.as_u64())?,
                        position: (0, 0),
                        size: (0, 0),
                    };
                    let v = attributes
                        .get("size")?
                        .as_iter()?
                        .filter_map(|v| {
                            Some(
                                v.as_iter()?
                                    .map(|x| x.as_i64().unwrap_or(0))
                                    .collect::<Vec<i64>>(),
                            )
                        })
                        .next();
                    if let Some(v) = v {
                        if v.len() == 2 {
                            info.size.0 = v[0] as _;
                            info.size.1 = v[1] as _;
                        }
                    }
                    if let Some(pos) = attributes.get("position") {
                        let v = pos
                            .as_iter()?
                            .filter_map(|v| {
                                Some(
                                    v.as_iter()?
                                        .map(|x| x.as_i64().unwrap_or(0))
                                        .collect::<Vec<i64>>(),
                                )
                            })
                            .next();
                        if let Some(v) = v {
                            if v.len() == 2 {
                                info.position.0 = v[0] as _;
                                info.position.1 = v[1] as _;
                                HAS_POSITION_ATTR.store(true, Ordering::SeqCst);
                            }
                        }
                    }
                    Some(info)
                })
                .collect::<Vec<PwStreamInfo>>(),
        )
    })()
    .unwrap_or_default()
}

const RESTORE_TOKEN: &str = "restore_token";
const RESTORE_TOKEN_CONF_KEY: &str = "wayland-restore-token";
const PIPEWIRE_DISPLAY_OFFSET_CONF_KEY: &str = "wayland-pipewire-display-offset";

pub fn get_available_cursor_modes() -> Result<u32, dbus::Error> {
    let conn = SyncConnection::new_session()?;
    let portal = get_portal(&conn);
    portal.available_cursor_modes()
}

// mostly inspired by https://gitlab.gnome.org/-/snippets/39
pub fn request_remote_desktop(capture_cursor: bool) -> ResultType<PortalResponse> {
    let picker = picker::begin();
    request_remote_desktop_while(capture_cursor, || picker.active())
}

type PortalResponse = (
    SyncConnection,
    OwnedFd,
    Vec<PwStreamInfo>,
    dbus::Path<'static>,
    bool,
);

fn request_remote_desktop_while(
    capture_cursor: bool,
    active: impl Fn() -> bool,
) -> ResultType<PortalResponse> {
    if !active() {
        bail!("Sharing ended before portal request");
    }
    gstreamer::init()?;
    let conn =
        SyncConnection::new_session().map_err(|e| anyhow!(dbus_stage_err("session-bus", &e)))?;
    let portal = get_portal(&conn);
    let mut args: PropMap = HashMap::new();
    let fd: Arc<Mutex<Option<OwnedFd>>> = Arc::new(Mutex::new(None));
    let fd_res = fd.clone();
    let streams: Arc<Mutex<Vec<PwStreamInfo>>> = Arc::new(Mutex::new(Vec::new()));
    let streams_res = streams.clone();
    let trace = PortalTrace::new();
    let trace_res = trace.clone();
    let session: Arc<Mutex<Option<dbus::Path>>> = Arc::new(Mutex::new(None));
    let session_res = session.clone();
    let create_session_handle_token = "u1";
    args.insert(
        "session_handle_token".to_string(),
        Variant(Box::new(create_session_handle_token.to_string())),
    );
    args.insert(
        "handle_token".to_string(),
        Variant(Box::new(create_session_handle_token.to_string())),
    );

    let mut is_support_restore_token = false;
    if let Ok(version) = screencast_portal::version(&portal) {
        if version >= 4 {
            is_support_restore_token = true;
        }
    }

    // The following code may be improved.
    // https://flatpak.github.io/xdg-desktop-portal/#:~:text=To%20avoid%20a%20race%20condition
    // To avoid a race condition
    // between the caller subscribing to the signal after receiving the reply for the method call and the signal getting emitted,
    // a convention for Request object paths has been established that allows
    // the caller to subscribe to the signal before making the method call.
    handle_response(
        &conn,
        get_request_path(&conn, create_session_handle_token)
            .map_err(|e| anyhow!(dbus_stage_err("create-session", &e)))?,
        on_create_session_response(
            fd.clone(),
            streams.clone(),
            session.clone(),
            trace.clone(),
            is_support_restore_token,
            capture_cursor,
        ),
        trace.clone(),
        PortalStage::CreateSession,
    )
    .map_err(|e| anyhow!(dbus_stage_err("create-session", &e)))?;
    if is_server_running() {
        let _ = screencast_portal::create_session(&portal, args)
            .map_err(|e| anyhow!(dbus_stage_err("create-session", &e)))?;
    } else {
        let _ = remote_desktop_portal::create_session(&portal, args)
            .map_err(|e| anyhow!(dbus_stage_err("create-session", &e)))?;
    }

    // wait 3 minutes for user interaction
    for _ in 0..1800 {
        if !active() {
            bail!("Sharing ended during portal request");
        }
        conn.process(Duration::from_millis(100))
            .map_err(|e| anyhow!(dbus_stage_err(trace_res.waiting_stage().as_str(), &e)))?;
        // Once we got a file descriptor we are done!
        if fd_res.lock().unwrap().is_some() {
            break;
        }

        if trace_res.failed.load(Ordering::SeqCst) {
            break;
        }
    }
    if !active() {
        bail!("Sharing ended during portal request");
    }
    let fd_res = fd_res.lock().unwrap();
    let streams_res = streams_res.lock().unwrap();
    let session_res = session_res.lock().unwrap();
    let have_fd = fd_res.is_some();

    if let Some(fd_res) = fd_res.clone() {
        if let Some(session) = session_res.clone() {
            if !streams_res.is_empty() {
                return Ok((
                    conn,
                    fd_res,
                    streams_res.clone(),
                    session,
                    is_support_restore_token,
                ));
            }
        }
    }
    bail!(trace_res.take_reason().unwrap_or_else(|| {
        if have_fd {
            stage_err("streams", "empty", "")
        } else {
            stage_err(trace_res.waiting_stage().as_str(), "no-response", "")
        }
    }))
}

fn on_create_session_response(
    fd: Arc<Mutex<Option<OwnedFd>>>,
    streams: Arc<Mutex<Vec<PwStreamInfo>>>,
    session: Arc<Mutex<Option<dbus::Path<'static>>>>,
    trace: PortalTrace,
    is_support_restore_token: bool,
    capture_cursor: bool,
) -> impl Fn(
    OrgFreedesktopPortalRequestResponse,
    &SyncConnection,
    &dbus::Message,
) -> Result<(), Box<dyn Error>> {
    move |r: OrgFreedesktopPortalRequestResponse, c, _| {
        let ses: dbus::Path = r
            .results
            .get("session_handle")
            .ok_or_else(|| {
                DBusError(format!(
                    "Failed to obtain session_handle from response: {:?}",
                    r
                ))
            })?
            .as_str()
            .ok_or_else(|| DBusError("Failed to convert session_handle to string.".into()))?
            .to_string()
            .into();

        let mut session = match session.lock() {
            Ok(session) => session,
            Err(_) => return Err(Box::new(DBusError("Failed to lock session.".into()))),
        };
        session.replace(ses.clone());

        let portal = get_portal(c);
        let mut args: PropMap = HashMap::new();
        // See `is_server_running()` to understand the following code.
        if is_server_running() {
            if is_support_restore_token {
                let restore_token = config::LocalConfig::get_option(RESTORE_TOKEN_CONF_KEY);
                if !restore_token.is_empty() {
                    args.insert(RESTORE_TOKEN.to_string(), Variant(Box::new(restore_token)));
                }
                // persist_mode may be configured by the user.
                args.insert("persist_mode".to_string(), Variant(Box::new(2u32)));
            }
            let select_sources_handle_token = "u3";
            args.insert(
                "handle_token".to_string(),
                Variant(Box::new(select_sources_handle_token.to_string())),
            );
            // https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.ScreenCast.html
            if is_server_running() {
                args.insert("multiple".into(), Variant(Box::new(true)));
            }
            args.insert("types".into(), Variant(Box::new(1u32))); //| 2u32)));

            if capture_cursor {
                get_available_cursor_modes().ok().map(|modes| {
                    if modes & 0x2 != 0 {
                        args.insert("cursor_mode".to_string(), Variant(Box::new(2u32)));
                    }
                });
            }

            trace.waiting(PortalStage::SelectSources);
            handle_response(
                c,
                get_request_path(c, select_sources_handle_token)?,
                on_select_sources_response(
                    fd.clone(),
                    streams.clone(),
                    trace.clone(),
                    ses.clone(),
                    is_support_restore_token,
                ),
                trace.clone(),
                PortalStage::SelectSources,
            )?;
            let _ = portal
                .select_sources(ses.clone(), args)
                .map_err(|e| DBusError(dbus_stage_err("select-sources", &e)))?;
        } else {
            // TODO: support persist_mode for remote_desktop_portal
            // https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.RemoteDesktop.html

            let select_devices_handle_token = "u2";
            args.insert(
                "handle_token".to_string(),
                Variant(Box::new(select_devices_handle_token.to_string())),
            );
            args.insert("types".to_string(), Variant(Box::new(7u32)));

            trace.waiting(PortalStage::SelectDevices);
            handle_response(
                c,
                get_request_path(c, select_devices_handle_token)?,
                on_select_devices_response(
                    fd.clone(),
                    streams.clone(),
                    trace.clone(),
                    ses.clone(),
                    is_support_restore_token,
                ),
                trace.clone(),
                PortalStage::SelectDevices,
            )?;
            let _ = portal
                .select_devices(ses.clone(), args)
                .map_err(|e| DBusError(dbus_stage_err("select-devices", &e)))?;
        }

        Ok(())
    }
}

fn on_select_devices_response(
    fd: Arc<Mutex<Option<OwnedFd>>>,
    streams: Arc<Mutex<Vec<PwStreamInfo>>>,
    trace: PortalTrace,
    session: dbus::Path<'static>,
    is_support_restore_token: bool,
) -> impl Fn(
    OrgFreedesktopPortalRequestResponse,
    &SyncConnection,
    &dbus::Message,
) -> Result<(), Box<dyn Error>> {
    move |_: OrgFreedesktopPortalRequestResponse, c, _| {
        let portal = get_portal(c);
        let mut args: PropMap = HashMap::new();
        let select_sources_handle_token = "u3";
        args.insert(
            "handle_token".to_string(),
            Variant(Box::new(select_sources_handle_token.to_string())),
        );
        // https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.ScreenCast.html
        if is_server_running() || std::env::var_os("MEETDESK_CM_ID").is_some() {
            args.insert("multiple".into(), Variant(Box::new(true)));
        }
        args.insert("types".into(), Variant(Box::new(1u32))); //| 2u32)));

        let session = session.clone();
        trace.waiting(PortalStage::SelectSources);
        handle_response(
            c,
            get_request_path(c, select_sources_handle_token)?,
            on_select_sources_response(
                fd.clone(),
                streams.clone(),
                trace.clone(),
                session.clone(),
                is_support_restore_token,
            ),
            trace.clone(),
            PortalStage::SelectSources,
        )?;
        let _ = portal
            .select_sources(session.clone(), args)
            .map_err(|e| DBusError(dbus_stage_err("select-sources", &e)))?;

        Ok(())
    }
}

fn on_select_sources_response(
    fd: Arc<Mutex<Option<OwnedFd>>>,
    streams: Arc<Mutex<Vec<PwStreamInfo>>>,
    trace: PortalTrace,
    session: dbus::Path<'static>,
    is_support_restore_token: bool,
) -> impl Fn(
    OrgFreedesktopPortalRequestResponse,
    &SyncConnection,
    &dbus::Message,
) -> Result<(), Box<dyn Error>> {
    move |_: OrgFreedesktopPortalRequestResponse, c, _| {
        let portal = get_portal(c);
        let mut args: PropMap = HashMap::new();
        let start_handle_token = "u4";
        args.insert(
            "handle_token".to_string(),
            Variant(Box::new(start_handle_token.to_string())),
        );
        trace.waiting(PortalStage::Start);
        handle_response(
            c,
            get_request_path(c, start_handle_token)?,
            on_start_response(
                fd.clone(),
                streams.clone(),
                session.clone(),
                trace.clone(),
                is_support_restore_token,
            ),
            trace.clone(),
            PortalStage::Start,
        )?;
        if is_server_running() {
            let _ = screencast_portal::start(&portal, session.clone(), "", args)
                .map_err(|e| DBusError(dbus_stage_err("start", &e)))?;
        } else {
            let _ = remote_desktop_portal::start(&portal, session.clone(), "", args)
                .map_err(|e| DBusError(dbus_stage_err("start", &e)))?;
        }

        Ok(())
    }
}

fn on_start_response(
    fd: Arc<Mutex<Option<OwnedFd>>>,
    streams: Arc<Mutex<Vec<PwStreamInfo>>>,
    session: dbus::Path<'static>,
    trace: PortalTrace,
    is_support_restore_token: bool,
) -> impl Fn(
    OrgFreedesktopPortalRequestResponse,
    &SyncConnection,
    &dbus::Message,
) -> Result<(), Box<dyn Error>> {
    move |r: OrgFreedesktopPortalRequestResponse, c, _| {
        let portal = get_portal(c);
        // See `is_server_running()` to understand the following code.
        if is_server_running() {
            if is_support_restore_token {
                if let Some(restore_token) = r.results.get(RESTORE_TOKEN) {
                    if let Some(restore_token) = restore_token.as_str() {
                        config::LocalConfig::set_option(
                            RESTORE_TOKEN_CONF_KEY.to_owned(),
                            restore_token.to_owned(),
                        );
                    }
                }
            }
        }

        streams
            .clone()
            .lock()
            .unwrap()
            .append(&mut streams_from_response(r));
        // Past this point the user has granted the request; anything that fails now is the
        // hand-over of the PipeWire fd, which is a different thing to go looking at.
        trace.waiting(PortalStage::OpenPipeWireRemote);
        fd.clone().lock().unwrap().replace(
            portal
                .open_pipe_wire_remote(session.clone(), HashMap::new())
                .map_err(|e| DBusError(dbus_stage_err("open-pipewire-remote", &e)))?,
        );

        Ok(())
    }
}

pub fn get_capturables() -> Result<Vec<PipeWireCapturable>, Box<dyn Error>> {
    let mut rdp_connection = match RDP_SESSION_INFO.lock() {
        Ok(conn) => conn,
        Err(err) => return Err(Box::new(err)),
    };

    if rdp_connection.is_none() {
        let (conn, fd, mut streams, session, is_support_restore_token) = request_remote_desktop(false)?;
        if !is_server_running() && streams.len() > 1 {
            // Some portals omit positions. Give overlapping nodes distinct logical
            // origins shared by the advertised display list and the input router.
            for i in 1..streams.len() {
                let (x, y) = streams[i].position;
                let (w, h) = streams[i].size;
                if streams[..i].iter().any(|other| {
                    let (a, b) = other.position;
                    x < a.saturating_add_unsigned(other.size.0 as u32)
                        && a < x.saturating_add_unsigned(w as u32)
                        && y < b.saturating_add_unsigned(other.size.1 as u32)
                        && b < y.saturating_add_unsigned(h as u32)
                }) {
                    streams[i].position.0 = streams[..i].iter()
                        .map(|s| s.position.0.saturating_add_unsigned(s.size.0 as u32))
                        .max().unwrap_or(0);
                }
            }
        }
        let conn = Arc::new(conn);

        let mut watch = OutputWatch::default();
        let outputs = if std::env::var_os("MEETDESK_CM_ID").is_some() && !is_server_running() {
            let ds = base::platform::linux::get_wayland_displays().unwrap_or_default();
            watch.known = output_names(&ds);
            bind_outputs(&streams, &ds).unwrap_or_default()
        } else {
            Vec::new()
        };
        let rdp_info = RdpSessionInfo {
            reconnect: None,
            timer_running: false,
            watch,
            extra: Default::default(),
            outputs,
            sinks: Default::default(),
            conn,
            streams,
            fd,
            session,
            is_support_restore_token,
            resolution: Arc::new(Mutex::new(None)),
        };
        *rdp_connection = Some(rdp_info);
    }

    let rdp_info = match rdp_connection.as_mut() {
        Some(res) => res,
        None => {
            return Err(Box::new(DBusError("RDP response is None.".into())));
        }
    };

    rdp_info
        .streams
        .iter()
        .enumerate()
        .map(|(index, s)| {
            // Concurrent GStreamer pipelines must not interleave protocol
            // messages on duplicated descriptors of the same PipeWire socket.
            let (conn, session) = rdp_info.route(s.path);
            let fd = if index == 0 || is_server_running() {
                rdp_info.fd.clone()
            } else {
                get_portal(&conn).open_pipe_wire_remote(session, HashMap::new())?
            };
            let mut capture = PipeWireCapturable::new(conn, fd, rdp_info.resolution.clone(), s);
            if std::env::var_os("MEETDESK_CM_ID").is_some() {
                capture.sinks = Some(rdp_info.sinks.clone());
            }
            Ok(capture)
        })
        .collect()
}

// If `is_server_running()` is true, then `screencast_portal::start` is called.
// Otherwise, `remote_desktop_portal::start` is called.
//
// If `is_server_running()` is true, `--service` process is running,
// then we can use uinput as the input method.
// Otherwise, we have to use remote_desktop_portal's input method.
//
// `screencast_portal` supports restore_token and persist_mode if the version is greater than or equal to 4.
// `remote_desktop_portal` does not support restore_token and persist_mode.
pub(crate) fn is_server_running() -> bool {
    let v = IS_SERVER_RUNNING.load(Ordering::SeqCst);
    if v > 0 {
        return v == 1;
    }

    let app_name = config::APP_NAME.read().unwrap().clone().to_lowercase();
    let output = match Command::new(CMD_SH.as_str())
        .arg("-c")
        .arg(&format!("ps aux | grep {}", app_name))
        .output()
    {
        Ok(output) => output,
        Err(_) => {
            return false;
        }
    };

    let output_str = String::from_utf8_lossy(&output.stdout);
    let is_running = output_str.contains(&format!("{} --server", app_name));
    IS_SERVER_RUNNING.store(if is_running { 1 } else { 2 }, Ordering::SeqCst);
    is_running
}

// The logical size reported by portal may be different from the size reported by `get_displays()`.
// So we need to use the workaround here.
// 1. openSUSE, KDE Plasma
// 2. Kubuntu 24.04 TLS, after running `sudo apt install plasma-workspace-wayland`
// Maybe it's a bug, and we can remove this workaround in the future.
pub fn try_fix_logical_size(shared_displays: &mut Vec<crate::Display>) {
    if !is_server_running() {
        return;
    }

    let wayland_displays = get_displays();
    if wayland_displays.displays.is_empty() {
        return;
    }

    for sd in shared_displays.iter_mut() {
        if let crate::Display::WAYLAND(d) = sd {
            let capturable = &mut d.0;
            for wd in wayland_displays.displays.iter() {
                if capturable.position.0 == wd.x && capturable.position.1 == wd.y {
                    if let Some(logical_size) = wd.logical_size {
                        if capturable.physical_size.0 != wd.width as usize
                            || capturable.physical_size.1 != wd.height as usize
                        {
                            // If "Full Workspace" is selected in the portal dialog,
                            // the physical size reported by portal may not match the display info.
                            debug!(
                            "Physical size of capturable ({:?}) does not match display info: ({:?}) - ({:?}). Skipping logical size fix.",
                            capturable.position,
                            capturable.physical_size,
                            (wd.width as usize, wd.height as usize)
                        );
                            break;
                        }

                        if capturable.logical_size.0 != logical_size.0 as usize
                            || capturable.logical_size.1 != logical_size.1 as usize
                        {
                            warn!(
                            "Fixing logical size of capturable from {:?} to {:?} based on display info {:?}.",
                            capturable.logical_size,
                            logical_size,
                            wd
                        );
                            capturable.logical_size =
                                (logical_size.0 as usize, logical_size.1 as usize);
                        }
                    }
                    break;
                }
            }
        }
    }
}

pub fn fill_displays(
    mouse_move_to: impl Fn(i32, i32),
    get_cursor_pos: fn() -> Option<(i32, i32)>,
    shared_displays: &mut Vec<crate::Display>,
) -> ResultType<()> {
    if !is_server_running() {
        return Ok(());
    }

    let mut rdp_connection = RDP_SESSION_INFO.lock().unwrap();
    let rdp_info = match rdp_connection.as_mut() {
        Some(res) => res,
        None => {
            // Unreachable
            bail!("RDP session info is None when filling display positions.");
        }
    };

    let all_displays = get_displays();
    if !HAS_POSITION_ATTR.load(Ordering::SeqCst) {
        if all_displays.displays.len() > 1 {
            debug!("Multiple Wayland displays detected, adjusting stream positions accordingly.");
            try_fill_positions(
                mouse_move_to,
                get_cursor_pos,
                &all_displays,
                shared_displays,
                &mut rdp_info.streams,
            )?;
        }
        HAS_POSITION_ATTR.store(true, Ordering::SeqCst);
    }

    if all_displays.displays.len() > 1 {
        for (i, sd) in shared_displays.iter_mut().enumerate() {
            if let crate::Display::WAYLAND(d) = sd {
                let capturable = &mut d.0;
                if let Some(origin) = reconciled_origin(
                    capturable.position,
                    capturable.physical_size,
                    capturable.physical_size_measured,
                    &all_displays.displays,
                ) {
                    warn!(
                        "Position {:?} names no output of size {:?}, using {:?}.",
                        capturable.position, capturable.physical_size, origin
                    );
                    capturable.position = origin;
                    if let Some(pw_stream) = rdp_info.streams.get_mut(i) {
                        pw_stream.position = origin;
                    }
                }
            }
        }
        sort_streams(&all_displays, shared_displays, &mut rdp_info.streams);
    }

    shared_displays.iter_mut().next().map(|d| {
        if let crate::Display::WAYLAND(d) = d {
            d.0.primary = true;
        }
    });

    Ok(())
}

// The origin a stream takes when its position names no output of its size. Only a measured size
// moves a position: when get_res() failed, the size is the portal size, which can be the mode of
// another output and says less than the position does, whether the portal sent that position or
// try_fill_positions restored it from its cache.
fn reconciled_origin(
    position: (i32, i32),
    size: (usize, usize),
    size_measured: bool,
    outputs: &[WaylandDisplayInfo],
) -> Option<(i32, i32)> {
    if !size_measured {
        return None;
    }
    corrected_origin(position, size, outputs)
}

// The origin for a stream whose position names no output of the stream's size (a rotated output
// counts in either orientation), when exactly one output has that size. xdg-desktop-portal-hyprland reports every stream at (0, 0):
// with no output there `sort_streams` dropped the stream, and with another output there the
// stream took its origin and missed `try_fix_logical_size`, so the pointer landed on the wrong
// output (#15731). With several outputs of that size the position is kept.
fn corrected_origin(
    position: (i32, i32),
    size: (usize, usize),
    outputs: &[WaylandDisplayInfo],
) -> Option<(i32, i32)> {
    let has_size = |o: &&WaylandDisplayInfo| {
        let mode = (o.width as usize, o.height as usize);
        mode == size || (o.transform % 180 != 0 && (mode.1, mode.0) == size)
    };
    if outputs
        .iter()
        .filter(has_size)
        .any(|o| (o.x, o.y) == position)
    {
        return None;
    }
    let mut same_size = outputs.iter().filter(has_size);
    match (same_size.next(), same_size.next()) {
        (Some(o), None) => Some((o.x, o.y)),
        _ => None,
    }
}

fn try_fill_positions(
    mouse_move_to: impl Fn(i32, i32),
    get_cursor_pos: fn() -> Option<(i32, i32)>,
    displays: &Arc<Displays>,
    shared_displays: &mut Vec<crate::Display>,
    streams: &mut Vec<PwStreamInfo>,
) -> ResultType<()> {
    let pipewire_display_offset = config::LocalConfig::get_option(PIPEWIRE_DISPLAY_OFFSET_CONF_KEY);
    if !pipewire_display_offset.is_empty() {
        if try_fill_positions_from_cache(
            pipewire_display_offset,
            displays,
            shared_displays,
            streams,
        ) {
            return Ok(());
        }
        config::LocalConfig::set_option(PIPEWIRE_DISPLAY_OFFSET_CONF_KEY.to_owned(), "".to_owned());
    }

    let mut multi_matched_indices = Vec::new();
    for (i, sd) in shared_displays.iter_mut().enumerate() {
        if let crate::Display::WAYLAND(d) = sd {
            let capturable = &mut d.0;
            let mut match_count = 0;
            for wd in displays.displays.iter() {
                if capturable.physical_size.0 == wd.width as usize
                    && capturable.physical_size.1 == wd.height as usize
                {
                    capturable.position = (wd.x, wd.y);
                    if let Some(pw_stream) = streams.get_mut(i) {
                        pw_stream.position = (wd.x, wd.y);
                    }
                    match_count += 1;
                }
            }
            if match_count == 0 {
                warn!(
                    "No matching display found for capturable with size {:?}.",
                    capturable.physical_size
                );
            } else if match_count > 1 {
                multi_matched_indices.push(i);
            }
        }
    }

    if !multi_matched_indices.is_empty() {
        fill_multi_matched_positions(
            mouse_move_to,
            get_cursor_pos,
            displays,
            shared_displays,
            streams,
            multi_matched_indices,
        )?;
    }

    save_positions_to_cache(displays, shared_displays);
    Ok(())
}

fn try_fill_positions_from_cache(
    cache_str: String,
    displays: &Arc<Displays>,
    shared_displays: &mut Vec<crate::Display>,
    streams: &mut Vec<PwStreamInfo>,
) -> bool {
    let Ok(cache) = serde_json::from_str::<PipewireDisplayOffsetCache>(&cache_str) else {
        return false;
    };

    if cache.offsets.len() != shared_displays.len() {
        return false;
    }

    let display_key = PipewireDisplayOffsetCache::displays_to_key(displays);
    if cache.display_key != display_key {
        return false;
    }

    let restore_token = config::LocalConfig::get_option(RESTORE_TOKEN_CONF_KEY);
    if cache.restore_token != restore_token {
        return false;
    }

    for (i, sd) in shared_displays.iter_mut().enumerate() {
        if let crate::Display::WAYLAND(d) = sd {
            let capturable = &mut d.0;
            if let Some((x_off, y_off)) = cache.offsets.get(i) {
                capturable.position = (*x_off, *y_off);
                if let Some(pw_stream) = streams.get_mut(i) {
                    pw_stream.position = (*x_off, *y_off);
                }
            }
        }
    }
    true
}

fn save_positions_to_cache(displays: &Arc<Displays>, shared_displays: &Vec<crate::Display>) {
    let restore_token = config::LocalConfig::get_option(RESTORE_TOKEN_CONF_KEY);
    if restore_token.is_empty() {
        return;
    }

    let mut offsets = Vec::new();
    for sd in shared_displays.iter() {
        if let crate::Display::WAYLAND(d) = sd {
            let capturable = &d.0;
            offsets.push((capturable.position.0, capturable.position.1));
        }
    }

    let display_key = PipewireDisplayOffsetCache::displays_to_key(displays);
    let cache = PipewireDisplayOffsetCache {
        display_key,
        restore_token,
        offsets,
    };

    if let Ok(s) = serde_json::to_string(&cache) {
        config::LocalConfig::set_option(PIPEWIRE_DISPLAY_OFFSET_CONF_KEY.to_owned(), s);
    }
}

fn compare_left_up_corner(w: usize, d1: &[u8], d2: &[u8]) -> bool {
    if w == 0 {
        return false;
    }
    if d1.len() != d2.len() {
        return false;
    }
    let bpp = 4; // BGR0/RGB0
    let stride = w.saturating_mul(bpp);
    if stride == 0 || d1.len() < stride || d2.len() < stride {
        return false;
    }
    let h = d1.len() / stride;
    if h == 0 {
        return false;
    }

    let roi_w = std::cmp::min(36, w);
    let roi_h = std::cmp::min(36, h);
    let mut diff_px = 0usize;
    let total_px = roi_w * roi_h;
    // Minimum number of differing pixels required to consider images different.
    const MIN_DIFF_PIXELS: usize = 8;
    // Divisor for threshold calculation: allows up to 1/8 of ROI pixels to differ before returning true.
    const DIFF_THRESHOLD_DIVISOR: usize = 8;
    let threshold = std::cmp::max(MIN_DIFF_PIXELS, total_px / DIFF_THRESHOLD_DIVISOR);

    for y in 0..roi_h {
        let row_off = y * stride;
        for x in 0..roi_w {
            let i = row_off + x * bpp;
            let a = &d1[i..i + bpp];
            let b = &d2[i..i + bpp];
            if a != b {
                diff_px += 1;
                if diff_px >= threshold {
                    return true;
                }
            }
        }
    }
    false
}

fn fill_multi_matched_positions(
    mouse_move_to: impl Fn(i32, i32),
    get_cursor_pos: fn() -> Option<(i32, i32)>,
    displays: &Arc<Displays>,
    shared_displays: &mut Vec<crate::Display>,
    streams: &mut Vec<PwStreamInfo>,
    multi_matched_indices: Vec<usize>,
) -> ResultType<()> {
    debug!(
        "Multiple capturables ({:?}) match the same display size, attempting to disambiguate positions.",
    &multi_matched_indices);
    if multi_matched_indices.is_empty() {
        return Ok(());
    }

    let is_support_embeded_cursor = get_available_cursor_modes()
        .ok()
        .map(|modes| modes & 0x2 != 0)
        .unwrap_or(false);
    if is_support_embeded_cursor {
        fill_multi_matched_positions_cursor(
            mouse_move_to,
            get_cursor_pos,
            displays,
            shared_displays,
            streams,
            multi_matched_indices,
        )?;
    }

    Ok(())
}

fn mouse_move_to_(
    mouse_move_to: &impl Fn(i32, i32),
    get_cursor_pos: fn() -> Option<(i32, i32)>,
    x: i32,
    y: i32,
) {
    const MOVE_MOUSE_TIMEOUT: Duration = Duration::from_millis(150);
    let start = std::time::Instant::now();
    while start.elapsed() < MOVE_MOUSE_TIMEOUT {
        mouse_move_to(x, y);
        std::thread::sleep(Duration::from_millis(20));
        if let Some((x1, y1)) = get_cursor_pos() {
            if x1 == x && y1 == y {
                return;
            }
        }
    }
    warn!(
        "Failed to move mouse to ({}, {}) within timeout: {:?}.",
        x, y, &MOVE_MOUSE_TIMEOUT
    );
}

fn fill_multi_matched_positions_cursor(
    mouse_move_to: impl Fn(i32, i32),
    get_cursor_pos: fn() -> Option<(i32, i32)>,
    displays: &Arc<Displays>,
    shared_displays: &mut Vec<crate::Display>,
    streams: &mut Vec<PwStreamInfo>,
    multi_matched_indices: Vec<usize>,
) -> ResultType<()> {
    // This creates a new remote desktop session for cursor-based position detection.
    // The session is temporary, used only for disambiguation, and is dropped after detection completes.
    let (conn, fd, streams_with_cursor, _session, _is_support_restore_token) =
        request_remote_desktop(true)?;
    let conn = Arc::new(conn);

    let mut matched_indices = Vec::new();
    const CAPTURE_TIMEOUT_MS: u64 = 1_000;
    for idx in multi_matched_indices {
        match (
            shared_displays.get_mut(idx),
            streams.get_mut(idx),
            streams_with_cursor.get(idx),
        ) {
            (Some(crate::Display::WAYLAND(d)), Some(pw_stream), Some(pw_stream_with_cursor)) => {
                // Check if only one display matches the size
                let mut match_count = 0;
                for (i, wd) in displays.displays.iter().enumerate() {
                    if matched_indices.contains(&i) {
                        continue;
                    }
                    if d.0.physical_size.0 == wd.width as usize
                        && d.0.physical_size.1 == wd.height as usize
                    {
                        match_count += 1;
                    }
                }
                if match_count == 0 {
                    error!(
                        "No matching display found for capturable with size {:?}.",
                        d.0.physical_size
                    );
                    continue;
                }
                if match_count == 1 {
                    for (i, wd) in displays.displays.iter().enumerate() {
                        if matched_indices.contains(&i) {
                            continue;
                        }
                        if d.0.physical_size.0 == wd.width as usize
                            && d.0.physical_size.1 == wd.height as usize
                        {
                            d.0.position = (wd.x, wd.y);
                            pw_stream.position = (wd.x, wd.y);
                            matched_indices.push(i);
                            debug!(
                                "Disambiguated position for capturable with size {:?} to ({}, {}).",
                                d.0.physical_size, wd.x, wd.y
                            );
                            break;
                        }
                    }
                    continue;
                }

                // Move the mouse to a neutral position first,
                // to avoid interference from previous position.
                mouse_move_to_(&mouse_move_to, get_cursor_pos, 300, 300);

                let mut rec = PipeWireRecorder::new(PipeWireCapturable {
                    sinks: None,
                    dbus_conn: conn.clone(),
                    fd: fd.clone(),
                    path: pw_stream_with_cursor.path,
                    source_type: pw_stream_with_cursor.source_type,
                    primary: false,
                    position: pw_stream_with_cursor.position,
                    logical_size: pw_stream_with_cursor.size,
                    physical_size: (0, 0),
                    physical_size_measured: false,
                })?;
                // Take first frame and copy owned buffer to avoid borrow across second capture
                let (is_bgr, w, first_buf): (bool, usize, Vec<u8>) =
                    match rec.capture(CAPTURE_TIMEOUT_MS) {
                        Ok(PixelProvider::BGR0(w, _, data1)) => (true, w, data1.to_vec()),
                        Ok(PixelProvider::RGB0(w, _, data1)) => (false, w, data1.to_vec()),
                        Ok(_) => {
                            error!("Unexpected pixel format on first capture.");
                            continue;
                        }
                        Err(e) => {
                            error!(
                                "Failed to capture screen for position disambiguation: {}",
                                e
                            );
                            continue;
                        }
                    };

                let matched_len = matched_indices.len();
                for (i, wd) in displays.displays.iter().enumerate() {
                    if matched_indices.contains(&i) {
                        continue;
                    }

                    if wd.width as usize == d.0.physical_size.0
                        && wd.height as usize == d.0.physical_size.1
                    {
                        mouse_move_to_(&mouse_move_to, get_cursor_pos, wd.x + 8, wd.y + 8);
                        rec.buffer = None;
                        match rec.capture(CAPTURE_TIMEOUT_MS) {
                            Ok(PixelProvider::BGR0(_, _, data2)) if is_bgr => {
                                if compare_left_up_corner(w, &first_buf, data2) {
                                    d.0.position = (wd.x, wd.y);
                                    pw_stream.position = (wd.x, wd.y);
                                    matched_indices.push(i);
                                    debug!(
                                        "Disambiguated position for capturable with size {:?} to ({}, {}).",
                                        d.0.physical_size, wd.x, wd.y
                                    );
                                    break;
                                }
                            }
                            Ok(PixelProvider::RGB0(_, _, data2)) if !is_bgr => {
                                if compare_left_up_corner(w, &first_buf, data2) {
                                    d.0.position = (wd.x, wd.y);
                                    pw_stream.position = (wd.x, wd.y);
                                    matched_indices.push(i);
                                    debug!(
                                        "Disambiguated position for capturable with size {:?} to ({}, {}).",
                                        d.0.physical_size, wd.x, wd.y
                                    );
                                    break;
                                }
                            }
                            Ok(_) => {
                                // unreachable
                                error!("Pixel format changed between captures, cannot disambiguate position.");
                            }
                            Err(e) => {
                                error!(
                                    "Failed to capture screen for position disambiguation: {}",
                                    e
                                );
                            }
                        }
                    }
                }
                if matched_len == matched_indices.len() {
                    error!(
                        "Failed to disambiguate position for capturable with size {:?}.",
                        d.0.physical_size
                    );
                }
            }
            _ => {}
        }
    }

    Ok(())
}

fn sort_streams(
    displays: &Arc<Displays>,
    shared_displays: &mut Vec<crate::Display>,
    streams: &mut Vec<PwStreamInfo>,
) {
    if streams.is_empty() {
        // unreachable
        error!("No streams available to sort.");
        return;
    }

    // put the main display first, then the rest by the order of displays
    let mut display_order: Vec<(i32, i32)> = Vec::new();
    if let Some(d) = displays.displays.get(displays.primary) {
        display_order.push((d.x, d.y));
    }
    for (i, d) in displays.displays.iter().enumerate() {
        if i != displays.primary {
            display_order.push((d.x, d.y));
        }
    }

    let mut sorted_streams = Vec::new();
    let mut sorted_shared_displays = Vec::new();
    // Move matching items in order without cloning
    for (x, y) in display_order.into_iter() {
        for i in 0..streams.len() {
            if streams[i].position.0 == x && streams[i].position.1 == y {
                sorted_streams.push(streams.remove(i));
                // shared_displays.len() must be equal to streams.len()
                // But we still check the length to avoid panic
                if shared_displays.len() > i {
                    sorted_shared_displays.push(shared_displays.remove(i));
                }
                break;
            }
        }
    }
    // Keep a stream whose position names no display, e.g. a full-workspace stream at (0, 0) when
    // no display sits there (#17027). A stream at an origin another stream already took is still
    // dropped.
    for (s, d) in streams.drain(..).zip(shared_displays.drain(..)) {
        if !displays
            .displays
            .iter()
            .any(|wd| (wd.x, wd.y) == s.position)
        {
            sorted_streams.push(s);
            sorted_shared_displays.push(d);
        }
    }
    *streams = sorted_streams;
    *shared_displays = sorted_shared_displays;
}

#[cfg(test)]
mod tests {
    use super::{corrected_origin, WaylandDisplayInfo};

    fn output(x: i32, y: i32, mode: (i32, i32)) -> WaylandDisplayInfo {
        WaylandDisplayInfo {
            name: String::new(),
            x,
            y,
            width: mode.0,
            height: mode.1,
            logical_size: None,
            refresh_rate: 60,
            transform: 0,
        }
    }

    #[test]
    fn a_portal_position_naming_no_output_of_its_size_moves_to_the_only_one() {
        // 1920x1080 at the origin, 2880x1800 to its right: xdph puts the right one at (0, 0).
        let pair = [output(0, 0, (1920, 1080)), output(1920, 0, (2880, 1800))];
        assert_eq!(
            corrected_origin((0, 0), (2880, 1800), &pair),
            Some((1920, 0))
        );
        // A real origin is kept.
        assert_eq!(corrected_origin((1920, 0), (2880, 1800), &pair), None);
        // Nothing starts at the origin (the hyprland layout in #15731).
        let three = [
            output(0, 120, (1920, 1200)),
            output(1920, 0, (3440, 1440)),
            output(5360, 180, (1920, 1080)),
        ];
        assert_eq!(
            corrected_origin((0, 0), (3440, 1440), &three),
            Some((1920, 0))
        );
        // Two outputs of that size cannot be told apart: the position is kept.
        let twins = [
            output(0, 0, (2560, 1600)),
            output(2560, 0, (1920, 1080)),
            output(4480, 0, (1920, 1080)),
        ];
        assert_eq!(corrected_origin((0, 0), (1920, 1080), &twins), None);
        // A portrait panel turned to landscape keeps its position next to a 1920x1080 output.
        let turned = [
            WaylandDisplayInfo {
                transform: 90,
                ..output(0, 0, (1080, 1920))
            },
            output(1920, 0, (1920, 1080)),
        ];
        assert_eq!(corrected_origin((0, 0), (1920, 1080), &turned), None);
        // A rotated output that try_fill_positions could not match by its mode is found in its
        // delivered orientation.
        let turned_right = [
            output(0, 0, (2560, 1440)),
            WaylandDisplayInfo {
                transform: 90,
                ..output(2560, 0, (1080, 1920))
            },
        ];
        assert_eq!(
            corrected_origin((0, 0), (1920, 1080), &turned_right),
            Some((2560, 0))
        );
    }
}
