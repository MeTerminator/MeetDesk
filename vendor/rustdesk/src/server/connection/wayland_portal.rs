//! Private, single-output portal session for one wireless display grant.
//! Never reuse desktop capture, its restore token or its input device.
use super::{
    linux_display::{wayland_layout::Layout, Direction, Output},
    wayland_ei::Input,
};
use dbus::{
    arg::{AppendAll, Iter, OwnedFd, PropMap, Variant},
    blocking::{stdintf::org_freedesktop_dbus::Properties, Connection, Proxy},
    Message, MessageType, Path,
};
use std::{
    collections::HashMap,
    sync::Arc,
    time::{Duration, Instant},
};

const DESKTOP: &str = "org.freedesktop.portal.Desktop";
const ROOT: &str = "/org/freedesktop/portal/desktop";
const REMOTE: &str = "org.freedesktop.portal.RemoteDesktop";
const CAST: &str = "org.freedesktop.portal.ScreenCast";
const REQUEST: &str = "org.freedesktop.portal.Request";
const SESSION: &str = "org.freedesktop.portal.Session";
const VIRTUAL: u32 = 4;
const POINTER: u32 = 2;
const EMBEDDED: u32 = 2;
const BTN_LEFT: i32 = 0x110;
const UNAVAILABLE: &str = "无法连接桌面共享服务";
const CLOSED: &str = "桌面共享已关闭";
const INVALID: &str = "未能确认独立虚拟显示器";
const INPUT_ERROR: &str = "副屏触控失败";
const CALL_TIMEOUT: Duration = Duration::from_secs(2);

// Keep variant contents typed until we know which property we are reading.
type Fields<'a> = HashMap<String, Variant<Iter<'a>>>;

#[derive(Debug, PartialEq)]
struct Stream {
    node: u32,
    logical: Option<(i32, i32)>,
    mapping: Option<String>,
}

fn stream(reply: &Message) -> Result<Stream, String> {
    let (_, mut fields) = reply.read2::<u32, Fields<'_>>().map_err(|_| INVALID)?;
    let devices = fields
        .get_mut("devices")
        .and_then(|v| v.0.get::<u32>())
        .unwrap_or(0);
    if devices & POINTER == 0 {
        return Err("未授权副屏触控".into());
    }
    let value = &mut fields.get_mut("streams").ok_or(INVALID)?.0;
    if &*value.signature() != "a(ua{sv})" {
        return Err(INVALID.into());
    }
    // Check cardinality before inspecting properties: never filter a mixed
    // list down to one stream, even if only one claims to be virtual.
    let mut entries = value.get::<Vec<(u32, Fields<'_>)>>().ok_or(INVALID)?;
    let [(node, props)] = entries.as_mut_slice() else {
        return Err(INVALID.into());
    };
    if *node == 0
        || *node == u32::MAX
        || props.get_mut("source_type").and_then(|v| v.0.get::<u32>()) != Some(VIRTUAL)
    {
        return Err(INVALID.into());
    }
    // A virtual output may acquire its size only at PipeWire negotiation.
    let logical = match props.get_mut("size") {
        Some(size) => {
            if &*size.0.signature() != "(ii)" {
                return Err(INVALID.into());
            }
            let (w, h) = size.0.get::<(i32, i32)>().ok_or(INVALID)?;
            if w <= 0 || h <= 0 {
                return Err(INVALID.into());
            }
            Some((w, h))
        }
        None => None,
    };
    let mapping = match props.get_mut("mapping_id") {
        Some(id) => Some(
            id.0.get::<String>()
                .filter(|s| !s.is_empty())
                .ok_or(INVALID)?,
        ),
        None => None,
    };
    Ok(Stream {
        node: *node,
        logical,
        mapping,
    })
}

fn options(token: &str) -> PropMap {
    let mut map = PropMap::new();
    map.insert("handle_token".into(), Variant(Box::new(token.to_owned())));
    map
}

fn sources(embedded: bool) -> PropMap {
    let mut map = options("sources");
    map.insert("types".into(), Variant(Box::new(VIRTUAL)));
    map.insert("multiple".into(), Variant(Box::new(false)));
    if embedded {
        map.insert("cursor_mode".into(), Variant(Box::new(EMBEDDED)));
    }
    map
}

struct Session {
    bus: Connection,
    owner: String,
    path: Path<'static>,
    pending: Option<Path<'static>>,
}

impl Session {
    fn new() -> Result<Self, String> {
        let bus = Connection::new_session().map_err(|_| UNAVAILABLE)?;
        super::linux_display::check_portal(&bus)?;
        // Pin the service's unique sender. A restarted portal cannot inherit
        // this session or receive input meant for the old one.
        let (owner,): (String,) = bus
            .with_proxy(
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                CALL_TIMEOUT,
            )
            .method_call("org.freedesktop.DBus", "GetNameOwner", (DESKTOP,))
            .map_err(|_| UNAVAILABLE)?;
        let sender = bus.unique_name().trim_start_matches(':').replace('.', "_");
        let path = Path::new(format!("{ROOT}/session/{sender}/meetdesk")).map_err(|_| INVALID)?;
        // Subscribe before any request. The reply can arrive while libdbus
        // is still waiting for the method's returned request path.
        for (interface, member, filter) in [
            (
                REQUEST,
                "Response",
                format!("path_namespace='{ROOT}/request/{sender}'"),
            ),
            (SESSION, "Closed", format!("path='{path}'")),
        ] {
            bus.add_match_no_cb(&format!(
                "type='signal',sender='{owner}',interface='{interface}',member='{member}',{filter}"
            ))
            .map_err(|_| UNAVAILABLE)?;
        }
        bus.add_match_no_cb(&format!(
            "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='{owner}'"
        )).map_err(|_| UNAVAILABLE)?;
        Ok(Self {
            bus,
            owner,
            path,
            pending: None,
        })
    }

    fn proxy(&self, timeout: Duration) -> Proxy<'_, &Connection> {
        self.bus.with_proxy(self.owner.as_str(), ROOT, timeout)
    }

    fn receive(&self, timeout: Duration) -> Result<Option<Message>, String> {
        let Some(msg) = self
            .bus
            .channel()
            .blocking_pop_message(timeout)
            .map_err(|_| CLOSED)?
        else {
            return Ok(None);
        };
        if msg.msg_type() != MessageType::Signal {
            return Ok(Some(msg));
        }
        if msg.sender().as_deref() == Some("org.freedesktop.DBus")
            && msg.interface().as_deref() == Some("org.freedesktop.DBus")
            && msg.member().as_deref() == Some("NameOwnerChanged")
            && msg.get1::<&str>() == Some(self.owner.as_str())
        {
            return Err(CLOSED.into());
        }
        if msg.sender().as_deref() == Some(self.owner.as_str())
            && msg.interface().as_deref() == Some(SESSION)
            && msg.member().as_deref() == Some("Closed")
            && msg.path().as_deref() == Some(&*self.path)
        {
            return Err(CLOSED.into());
        }
        Ok(Some(msg))
    }

    fn request(
        &mut self,
        interface: &str,
        method: &str,
        args: impl AppendAll,
        remaining: &impl Fn() -> Result<Duration, String>,
    ) -> Result<Message, String> {
        let (path,): (Path<'static>,) = self
            .proxy(remaining()?.min(CALL_TIMEOUT))
            .method_call(interface, method, args)
            .map_err(|_| "无法发起桌面共享请求")?;
        self.pending = Some(path);
        loop {
            let Some(msg) = self.receive(remaining()?.min(Duration::from_millis(40)))? else {
                continue;
            };
            if msg.msg_type() != MessageType::Signal
                || msg.sender().as_deref() != Some(self.owner.as_str())
                || msg.interface().as_deref() != Some(REQUEST)
                || msg.member().as_deref() != Some("Response")
                || msg.path().as_deref() != self.pending.as_deref()
            {
                continue;
            }
            self.pending = None;
            return match msg.get1::<u32>() {
                Some(0) => Ok(msg),
                Some(1) => Err("已取消桌面共享授权".into()),
                _ => Err("未能获得桌面共享授权".into()),
            };
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let close = |interface: &str, path: &Path<'_>| {
            let _: Result<(), _> = self
                .bus
                .with_proxy(
                    self.owner.as_str(),
                    path.clone(),
                    Duration::from_millis(250),
                )
                .method_call(interface, "Close", ());
        };
        if let Some(request) = &self.pending {
            close(REQUEST, request);
        }
        close(SESSION, &self.path);
    }
}

pub(super) struct Portal {
    // Release the EI device before closing the associated portal session.
    input: Option<Input>,
    layout: Option<Layout>,
    output: Option<Output>,
    session: Session,
    fd: Arc<OwnedFd>,
    stream: Stream,
    down: bool,
}

impl Portal {
    pub(super) fn open(cancelled: impl Fn() -> bool) -> Result<Self, String> {
        let deadline = Instant::now() + Duration::from_secs(28);
        let remaining = || {
            if cancelled() {
                return Err("副屏连接已取消".to_owned());
            }
            deadline
                .checked_duration_since(Instant::now())
                .ok_or_else(|| "桌面共享授权超时".to_owned())
        };
        remaining()?;
        let mut session = Session::new()?;
        let cursor: u32 = session
            .proxy(remaining()?.min(CALL_TIMEOUT))
            .get(CAST, "AvailableCursorModes")
            .unwrap_or(0);
        let mut create = options("create");
        create.insert(
            "session_handle_token".into(),
            Variant(Box::new("meetdesk".to_owned())),
        );
        let reply = session.request(REMOTE, "CreateSession", (create,), &remaining)?;
        let (_, fields) = reply.read2::<u32, PropMap>().map_err(|_| INVALID)?;
        if fields.get("session_handle").and_then(|v| v.0.as_str()) != Some(&*session.path) {
            return Err("桌面共享会话无效".into());
        }
        let mut devices = options("devices");
        devices.insert("types".into(), Variant(Box::new(POINTER)));
        session.request(
            REMOTE,
            "SelectDevices",
            (session.path.clone(), devices),
            &remaining,
        )?;
        session.request(
            CAST,
            "SelectSources",
            (session.path.clone(), sources(cursor & EMBEDDED != 0)),
            &remaining,
        )?;
        let layout = Layout::snapshot();
        let reply = session.request(
            REMOTE,
            "Start",
            (session.path.clone(), "", options("start")),
            &remaining,
        )?;
        let stream = stream(&reply)?;
        let (fd,): (OwnedFd,) = session
            .proxy(remaining()?.min(CALL_TIMEOUT))
            .method_call(CAST, "OpenPipeWireRemote", (&session.path, PropMap::new()))
            .map_err(|_| "无法打开虚拟显示器视频流")?;
        // GNOME virtual outputs can provide a mapping ID before they have a
        // size. ConnectToEIS is exclusive: never issue Notify* on this path.
        let input = if let (None, Some(mapping)) = (stream.logical, &stream.mapping) {
            let (ei_fd,): (OwnedFd,) = session
                .proxy(remaining()?.min(CALL_TIMEOUT))
                .method_call(REMOTE, "ConnectToEIS", (&session.path, PropMap::new()))
                .map_err(|_| "无法连接副屏输入服务")?;
            Some(Input::open(ei_fd, mapping.clone())?)
        } else {
            None
        };
        remaining()?;
        let mut portal = Self {
            input,
            layout,
            output: None,
            session,
            fd: Arc::new(fd),
            stream,
            down: false,
        };
        portal.poll()?;
        Ok(portal)
    }

    pub(super) fn fd(&self) -> Arc<OwnedFd> {
        self.fd.clone()
    }

    pub(super) fn node(&self) -> u32 {
        self.stream.node
    }

    pub(super) fn bind_layout(&mut self, pixels: (i32, i32)) -> Result<(), String> {
        if let Some(layout) = &mut self.layout {
            let region = self.input.as_ref().and_then(Input::region);
            if let Err(reason) = layout.bind(
                pixels,
                self.stream.logical,
                self.stream.mapping.as_deref(),
                region,
            ) {
                // A portal may create a usable stream without exposing enough
                // information to move it. Preserve that session and fail closed
                // on any later requests to change its placement.
                hbb_common::log::warn!("Wayland display layout unavailable: {reason}");
                self.layout = None;
            }
        }
        let (output, direction) = Output::claim_wayland(self.layout.is_some())?;
        self.output = Some(output);
        if let (Some(_), Some(direction)) = (&self.layout, direction) {
            self.move_to(direction)?;
        }
        Ok(())
    }

    fn move_to(&mut self, direction: Direction) -> Result<(), String> {
        if self.down || self.input.as_ref().is_some_and(Input::dragging) {
            return Err("请先结束副屏上的拖动再调整方向".into());
        }
        let region = self.input.as_ref().and_then(Input::region);
        let layout = self
            .layout
            .as_mut()
            .ok_or("无法确认副屏位置，请使用系统显示设置")?;
        if let Some(expected) = layout.move_to(direction, region)? {
            let deadline = Instant::now() + Duration::from_millis(600);
            // No pointer events leave this worker while Mutter replaces the
            // absolute device. The new region must still own our mapping ID.
            loop {
                self.poll()?;
                if self.input.as_ref().and_then(Input::region) == Some(expected) {
                    break;
                }
                if Instant::now() >= deadline {
                    return Err("副屏触控区域尚未更新".into());
                }
                std::thread::sleep(Duration::from_millis(5));
            }
        }
        Ok(())
    }

    pub(super) fn poll_layout(&mut self) -> Result<(), String> {
        if let Some(output) = &self.output {
            if let Some(request) = output.take_layout_request()? {
                let _ = request.reply.send(self.move_to(request.direction));
            }
        }
        Ok(())
    }

    pub(super) fn poll(&mut self) -> Result<(), String> {
        while self.session.receive(Duration::ZERO)?.is_some() {}
        if let Some(input) = &mut self.input {
            input.poll()?;
        }
        Ok(())
    }

    pub(super) fn input_ready(&mut self) -> Result<bool, String> {
        self.poll()?;
        Ok(self.input.as_ref().map_or(true, Input::ready))
    }

    fn button(&mut self, down: bool) -> Result<(), String> {
        let () = self
            .session
            .proxy(Duration::from_millis(250))
            .method_call(
                REMOTE,
                "NotifyPointerButton",
                (
                    &self.session.path,
                    PropMap::new(),
                    BTN_LEFT,
                    u32::from(down),
                ),
            )
            .map_err(|_| INPUT_ERROR)?;
        self.down = down;
        Ok(())
    }

    pub(super) fn pointer(
        &mut self,
        mask: i32,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
    ) -> Result<(), String> {
        self.poll()?;
        if let Some(input) = &mut self.input {
            return input.pointer(mask, x, y, width, height);
        }
        match mask {
            9 if self.down => return Ok(()),
            10 if !self.down => return Ok(()),
            0 | 9 | 10 => {}
            _ => return Err(INPUT_ERROR.into()),
        }
        let (x, y) = self.stream.coordinates(x, y, width, height)?;
        let () = self
            .session
            .proxy(Duration::from_millis(250))
            .method_call(
                REMOTE,
                "NotifyPointerMotionAbsolute",
                (&self.session.path, PropMap::new(), self.stream.node, x, y),
            )
            .map_err(|_| INPUT_ERROR)?;
        if mask != 0 {
            self.button(mask == 9)?;
        }
        Ok(())
    }
}

impl Stream {
    fn coordinates(&self, x: i32, y: i32, width: i32, height: i32) -> Result<(f64, f64), String> {
        if !(0..width).contains(&x) || !(0..height).contains(&y) {
            return Err(INPUT_ERROR.into());
        }
        // Portal coordinates are relative to this stream, even if the
        // compositor moves the output to a different desktop position.
        let (w, h) = self.logical.unwrap_or((width, height));
        Ok((
            x as f64 * w as f64 / width as f64,
            y as f64 * h as f64 / height as f64,
        ))
    }
}

impl Drop for Portal {
    fn drop(&mut self) {
        if self.input.is_none() && self.down {
            let _ = self.button(false);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use dbus::arg::prop_cast;

    fn source(kind: u32, size: Option<(i32, i32)>) -> PropMap {
        let mut props = PropMap::new();
        props.insert("source_type".into(), Variant(Box::new(kind)));
        if let Some(size) = size {
            props.insert("size".into(), Variant(Box::new(size)));
        }
        props
    }

    fn response(devices: u32, entries: Vec<(u32, PropMap)>) -> Message {
        let mut props = PropMap::new();
        props.insert("devices".into(), Variant(Box::new(devices)));
        props.insert("streams".into(), Variant(Box::new(entries)));
        Message::new_signal(ROOT, REQUEST, "Response")
            .unwrap()
            .append2(0u32, props)
    }

    #[test]
    fn requests_only_one_fresh_virtual_monitor() {
        for embedded in [false, true] {
            let fields = sources(embedded);
            assert_eq!(prop_cast::<u32>(&fields, "types"), Some(&4));
            assert_eq!(prop_cast::<bool>(&fields, "multiple"), Some(&false));
            assert_eq!(
                prop_cast::<u32>(&fields, "cursor_mode"),
                embedded.then_some(&2)
            );
            assert!(!fields.contains_key("restore_token"));
        }
    }

    #[test]
    fn requires_pointer_and_exactly_one_verified_virtual_source() {
        let valid = || (23, source(VIRTUAL, None));
        assert!(stream(&response(1, vec![valid()])).is_err());
        for entries in [
            vec![],
            vec![(23, PropMap::new())],
            vec![(23, source(1, None))],
            vec![(23, source(2, None))],
            vec![(23, source(5, None))],
            vec![valid(), (24, source(1, None))],
            vec![valid(), (24, source(4, None))],
            vec![(23, source(4, Some((0, 1080))))],
            vec![(0, source(4, None))],
            vec![(u32::MAX, source(4, None))],
        ] {
            assert!(stream(&response(POINTER, entries)).is_err());
        }
        let parsed = stream(&response(POINTER, vec![valid()])).unwrap();
        assert_eq!(
            parsed,
            Stream {
                node: 23,
                logical: None,
                mapping: None,
            }
        );
        assert_eq!(parsed.coordinates(99, 75, 100, 100).unwrap(), (99., 75.));
    }

    #[test]
    fn retains_mapping_for_layout_even_when_the_stream_has_a_size() {
        for size in [Some((1920, 1080)), None] {
            let mut entry = source(VIRTUAL, size);
            entry.insert("mapping_id".into(), Variant(Box::new("panel".to_owned())));
            let result = stream(&response(POINTER, vec![(7, entry)])).unwrap();
            assert_eq!(result.mapping.as_deref(), Some("panel"));
        }
        let mut entry = source(VIRTUAL, None);
        entry.insert("mapping_id".into(), Variant(Box::new(String::new())));
        assert!(stream(&response(POINTER, vec![(7, entry)])).is_err());
    }

    #[test]
    fn maps_pixels_to_local_logical_coordinates_and_rejects_outside_input() {
        let mut virtual_screen = source(VIRTUAL, Some((1280, 720)));
        virtual_screen.insert("position".into(), Variant(Box::new((-1280i32, 110i32))));
        let panel = stream(&response(POINTER, vec![(21, virtual_screen)])).unwrap();
        assert_eq!(panel.coordinates(0, 0, 1920, 1080).unwrap(), (0., 0.));
        assert_eq!(
            panel.coordinates(960, 540, 1920, 1080).unwrap(),
            (640., 360.)
        );
        assert!(panel.coordinates(1920, 0, 1920, 1080).is_err());
        assert!(panel.coordinates(0, -1, 1920, 1080).is_err());
        assert!(panel.coordinates(0, 0, 0, 1080).is_err());
    }

    #[test]
    fn already_cancelled_does_not_open_a_bus() {
        assert_eq!(
            Portal::open(|| true).err().as_deref(),
            Some("副屏连接已取消")
        );
    }
}
