// A RandR 1.5 monitor with no outputs can occupy unused root-window pixels.
// Xorg normally constrains the cursor to the active CRTCs. Give one CRTC a
// fixed viewport (total = scanout, tracking = enlarged root) so the cursor
// can cross that boundary without panning or changing a physical mode.
use super::Direction;
use std::error::Error;
use x11rb::{
    connection::Connection,
    protocol::{
        randr::{
            ConnectionExt as _, Crtc, GetCrtcInfoReply, GetPanningReply, MonitorInfo, NotifyMask,
            Rotation, SetConfig,
        },
        render::Transform,
        xproto::{
            ConfigureWindowAux, ConnectionExt as _, CreateWindowAux, ImageFormat, KeyButMask,
            MapState, Window, WindowClass, BUTTON_PRESS_EVENT, BUTTON_RELEASE_EVENT,
            MOTION_NOTIFY_EVENT,
        },
        xtest::ConnectionExt as _,
    },
    rust_connection::RustConnection,
    CURRENT_TIME,
};

pub(super) const NAME: &str = "MeetDesk-X11";
const CHANGED: &str = "X11 显示器布局已变化，请重新连接无线副屏";
type XResult<T> = Result<T, Box<dyn Error>>;
type Size = (u16, u16);

fn extension((w, h): Size, (max_w, max_h): Size) -> XResult<(i16, i16, u16, u16)> {
    // Keep a full common edge to avoid unreachable strips of desktop. XTest
    // and RandR monitor origins are signed 16-bit coordinates.
    if w == 0 || h == 0 || w > max_w || h > max_h {
        return Err("X11 桌面尺寸无效".into());
    }
    let room = |max: u16, used| max.min(i16::MAX as u16).saturating_sub(used) & !1;
    if (600..=2160).contains(&h) && room(max_w, w) >= 800 {
        let width = ((h * 8 + 4) / 9 * 2).min(1920).min(room(max_w, w));
        return Ok((w as i16, 0, width, h));
    }
    if (800..=3840).contains(&w) && room(max_h, h) >= 600 {
        let height = ((w * 9 / 32 * 2).clamp(600, 1080)).min(room(max_h, h));
        return Ok((0, h as i16, w, height));
    }
    Err("X11 桌面没有足够的可扩展空间".into())
}

type Origin = (i16, i16);

#[derive(Clone, Copy, Debug, PartialEq)]
struct Layout {
    direction: Direction,
    panel: Origin,
    desktop: Origin,
    expanded: Size,
}

impl Layout {
    // X11 does not accept negative CRTC positions. Left and above therefore
    // translate *all* scanouts by the same amount, preserving their spacing.
    fn new(direction: Direction, (w, h): Size, (pw, ph): Size, max: Size) -> XResult<Self> {
        let horizontal = matches!(direction, Direction::Left | Direction::Right);
        let expanded = if horizontal {
            (w.saturating_add(pw), h.max(ph))
        } else {
            (w.max(pw), h.saturating_add(ph))
        };
        if expanded.0 > max.0.min(i16::MAX as u16) || expanded.1 > max.1.min(i16::MAX as u16) {
            return Err("此方向超出 X11 桌面尺寸限制，请选择其他方向".into());
        }
        let (panel, desktop) = match direction {
            Direction::Right => ((w as i16, 0), (0, 0)),
            Direction::Below => ((0, h as i16), (0, 0)),
            Direction::Left => ((0, 0), (pw as i16, 0)),
            Direction::Above => ((0, 0), (0, ph as i16)),
        };
        Ok(Self {
            direction,
            panel,
            desktop,
            expanded,
        })
    }
}

struct WindowMove {
    id: Window,
    target: Origin,
    physical: bool,
}

struct Scanout {
    id: Crtc,
    original: GetCrtcInfoReply,
    shifted: bool,
}

fn millimeters(pixels: u16, old_pixels: u16, old_mm: u16) -> u32 {
    let mm = if old_mm == 0 {
        (old_pixels as u32 * 254 + 480) / 960
    } else {
        old_mm.into()
    };
    (mm * pixels as u32 + old_pixels as u32 / 2) / old_pixels as u32
}

fn panning(conn: &RustConnection, crtc: Crtc) -> XResult<GetPanningReply> {
    let p = conn.randr_get_panning(crtc)?.reply()?;
    if p.status != SetConfig::SUCCESS {
        return Err("X11 不支持读取显示器平移范围".into());
    }
    Ok(GetPanningReply {
        sequence: 0,
        timestamp: 0,
        length: 0,
        ..p
    })
}

pub(super) struct Panel {
    conn: RustConnection,
    root: Window,
    original: Size,
    original_mm: Size,
    layout: Layout,
    max: Size,
    scanouts: Vec<Scanout>,
    can_shift: bool,
    monitor: MonitorInfo,
    crtc: Crtc,
    previous: GetPanningReply,
    fixed: GetPanningReply,
    resized: bool,
    added: bool,
    pinned: bool,
    down: bool,
}

impl Panel {
    pub(super) fn probe() -> Result<(), String> {
        Self::open(false, None)
            .map(drop)
            .map_err(|e| format!("无法自动扩展 X11 桌面：{e}"))
    }

    pub(super) fn preferred(preference: Option<Direction>) -> Option<Direction> {
        Self::open(false, preference).ok().map(|p| p.direction())
    }

    pub(super) fn create_at(preference: Option<Direction>) -> Result<Self, String> {
        Self::open(true, preference).map_err(|e| format!("无法自动创建 X11 副屏：{e}"))
    }

    fn open(apply: bool, preference: Option<Direction>) -> XResult<Self> {
        if super::is_wayland() || !std::env::var_os("DISPLAY").is_some_and(|s| !s.is_empty()) {
            return Err("请先登录 X11 图形桌面".into());
        }
        let (conn, screen) = RustConnection::connect(None)?;
        let s = &conn.setup().roots[screen];
        let root = s.root;
        let (white, black) = (s.white_pixel, s.black_pixel);
        let version = conn.randr_query_version(1, 5)?.reply()?;
        if (version.major_version, version.minor_version) < (1, 5)
            || conn.query_extension(b"XWAYLAND")?.reply()?.present
        {
            return Err("需要支持 RandR 1.5 的原生 X11 桌面".into());
        }
        conn.xtest_get_version(2, 2)?
            .reply()
            .map_err(|_| "X11 桌面不支持 XTEST 指针输入")?;

        // Keep discovery and changes atomic with respect to display managers.
        // Only X protocol requests on this connection run under the grab.
        // On any error the connection drops, which also releases the grab.
        if apply {
            conn.grab_server()?.check()?;
        }
        let geo = conn.get_geometry(root)?.reply()?;
        let original = (geo.width, geo.height);
        let original_mm = (s.width_in_millimeters, s.height_in_millimeters);
        if original != (s.width_in_pixels, s.height_in_pixels) {
            return Err(CHANGED.into());
        }
        let range = conn.randr_get_screen_size_range(root)?.reply()?;
        let max = (range.max_width, range.max_height);
        let (auto_x, _, width, height) = extension(original, max)?;
        let direction = preference.unwrap_or(if auto_x == 0 {
            Direction::Below
        } else {
            Direction::Right
        });
        let layout = Layout::new(direction, original, (width, height), max)?;
        let (x, y) = layout.panel;
        let name = conn.intern_atom(!apply, NAME.as_bytes())?.reply()?.atom;
        let monitors = conn.randr_get_monitors(root, false)?.reply()?.monitors;
        if monitors.iter().any(|m| m.name == name) {
            return Err("同名 X11 副屏已存在".into());
        }
        if !monitors.iter().all(|m| fits(m, original)) {
            return Err("已有 X11 逻辑屏位于桌面之外".into());
        }
        let can_shift = monitors.iter().all(|m| m.automatic);
        if layout.desktop != (0, 0) && !can_shift {
            return Err("已有自定义逻辑显示器，无法移动原桌面".into());
        }
        let monitor = MonitorInfo {
            name,
            x,
            y,
            width,
            height,
            width_in_millimeters: millimeters(width, original.0, original_mm.0),
            height_in_millimeters: millimeters(height, original.1, original_mm.1),
            ..Default::default()
        };
        let resources = conn.randr_get_screen_resources_current(root)?.reply()?;
        let mut anchor = None;
        let mut scanouts = Vec::new();
        for crtc in resources.crtcs {
            let c = conn
                .randr_get_crtc_info(crtc, resources.config_timestamp)?
                .reply()?;
            if c.status != SetConfig::SUCCESS {
                return Err(CHANGED.into());
            }
            if c.mode == 0 {
                continue;
            }
            let previous = panning(&conn, crtc)?;
            // Xorg adjusts existing panning areas on resize. Never overwrite
            // a user's scrolling desktop or a transformed scanout.
            let transform = conn
                .randr_get_crtc_transform(crtc)?
                .reply()?
                .current_transform;
            let identity = Transform {
                matrix11: 1 << 16,
                matrix22: 1 << 16,
                matrix33: 1 << 16,
                ..Default::default()
            };
            if previous.width != 0
                || previous.height != 0
                || transform != identity
                || c.x < 0
                || c.y < 0
                || c.x as u32 + c.width as u32 > original.0 as u32
                || c.y as u32 + c.height as u32 > original.1 as u32
            {
                return Err("当前 X11 显示器的平移或缩放设置不支持自动扩展".into());
            }
            if anchor.is_none() && c.rotation == Rotation::ROTATE0 {
                let fixed = GetPanningReply {
                    left: (c.x + layout.desktop.0) as u16,
                    top: (c.y + layout.desktop.1) as u16,
                    width: c.width,
                    height: c.height,
                    track_width: layout.expanded.0,
                    track_height: layout.expanded.1,
                    ..Default::default()
                };
                anchor = Some((crtc, previous, fixed));
            }
            scanouts.push(Scanout {
                id: crtc,
                original: c,
                shifted: false,
            });
        }
        let (crtc, previous, fixed) = anchor.ok_or("需要至少一台启用且未旋转的 X11 显示器")?;
        let mut panel = Self {
            conn,
            root,
            original,
            original_mm,
            layout,
            max,
            scanouts,
            can_shift,
            monitor,
            crtc,
            previous,
            fixed,
            resized: false,
            added: false,
            pinned: false,
            down: false,
        };
        if apply {
            let windows = panel.windows_to_move(None, Some(layout))?;
            panel.install()?;
            panel.move_windows(&windows)?;
            panel.conn.ungrab_server()?.check()?;
            panel.confirm_windows(&windows)?;
            panel.check_rendering(white, black)?;
        }
        Ok(panel)
    }

    fn install(&mut self) -> XResult<()> {
        let (w, h) = self.layout.expanded;
        let (mw, mh) = self.original_mm;
        self.conn
            .randr_set_screen_size(
                self.root,
                w,
                h,
                millimeters(w, self.original.0, mw),
                millimeters(h, self.original.1, mh),
            )?
            .check()?;
        self.resized = true;
        if self.layout.desktop != (0, 0) {
            for scanout in &mut self.scanouts {
                scanout.translate(&self.conn, self.root, self.layout.desktop, true)?;
            }
        }
        self.conn
            .randr_set_monitor(self.root, self.monitor.clone())?
            .check()?;
        self.added = true;
        self.set_panning(self.fixed)
            .map_err(|_| "当前 X11 显示驱动不支持固定原屏的显示范围")?;
        self.pinned = true;
        self.verify()?;
        // Invalidate even if a resize is quickly undone while a frame is in
        // the encoder. A recycled rectangle must never become a capture source.
        self.conn
            .randr_select_input(
                self.root,
                NotifyMask::SCREEN_CHANGE
                    | NotifyMask::CRTC_CHANGE
                    | NotifyMask::OUTPUT_CHANGE
                    | NotifyMask::RESOURCE_CHANGE,
            )?
            .check()?;
        while self.conn.poll_for_event()?.is_some() {}
        Ok(())
    }

    // Some compositors accept RandR monitors but only paint on scanouts.
    // Check a tiny bordered window inside the new area *before* streaming.
    // Never wait for the compositor while holding a server grab.
    fn check_rendering(&self, white: u32, black: u32) -> XResult<()> {
        let window = self.conn.generate_id()?;
        let (x, y) = (self.monitor.x + 16, self.monitor.y + 16);
        let attrs = CreateWindowAux::new()
            .override_redirect(1)
            .background_pixel(white)
            .border_pixel(black);
        self.conn
            .create_window(
                0,
                window,
                self.root,
                x,
                y,
                4,
                4,
                2,
                WindowClass::INPUT_OUTPUT,
                0,
                &attrs,
            )?
            .check()?;
        self.conn.map_window(window)?.check()?;
        for _ in 0..20 {
            let row = self
                .conn
                .get_image(ImageFormat::Z_PIXMAP, self.root, x, y + 4, 8, 1, u32::MAX)?
                .reply()?
                .data;
            // Two border pixels, four interior pixels, two border pixels.
            // Compare runs so this also works on 16-bit and 30-bit screens.
            let n = row.len() / 4;
            if n > 0
                && row[..n] == row[3 * n..]
                && row[n..2 * n] == row[2 * n..3 * n]
                && row[..n] != row[n..2 * n]
            {
                self.conn.destroy_window(window)?.check()?;
                return Ok(());
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        Err("当前 X11 桌面未能在逻辑副屏上绘制窗口".into())
    }

    fn set_panning(&self, p: GetPanningReply) -> XResult<()> {
        let reply = self
            .conn
            .randr_set_panning(
                self.crtc,
                CURRENT_TIME,
                p.left,
                p.top,
                p.width,
                p.height,
                p.track_left,
                p.track_top,
                p.track_width,
                p.track_height,
                p.border_left,
                p.border_top,
                p.border_right,
                p.border_bottom,
            )?
            .reply()?;
        if reply.status != SetConfig::SUCCESS {
            return Err("无法固定 X11 原屏的显示范围".into());
        }
        Ok(())
    }

    fn verify(&self) -> XResult<()> {
        let mons = self
            .conn
            .randr_get_monitors(self.root, true)?
            .reply()?
            .monitors;
        if mons.len() < 2
            || !mons.contains(&self.monitor)
            || mons
                .iter()
                .any(|m| m != &self.monitor && !fits_at(m, self.original, self.layout.desktop))
            || panning(&self.conn, self.crtc)? != self.fixed
        {
            return Err(CHANGED.into());
        }
        Ok(())
    }

    pub(super) fn area(&self) -> (i32, i32, i32, i32) {
        let m = &self.monitor;
        (m.x.into(), m.y.into(), m.width.into(), m.height.into())
    }

    pub(super) fn check(&self) -> Result<(), String> {
        self.verify().map_err(|e| e.to_string())?;
        match self.conn.poll_for_event() {
            Ok(None) => Ok(()),
            _ => Err(CHANGED.into()),
        }
    }

    pub(super) fn pointer(&mut self, mask: i32, x: i32, y: i32) -> Result<(), String> {
        self.input(mask, x, y)
            .map_err(|e| format!("X11 副屏输入失败：{e}"))
    }

    fn input(&mut self, mask: i32, x: i32, y: i32) -> XResult<()> {
        let (left, top, w, h) = self.area();
        if !(0..w).contains(&x) || !(0..h).contains(&y) || !matches!(mask, 0 | 9 | 10) {
            return Err("输入超出副屏范围".into());
        }
        self.check()?;
        let (x, y) = ((left + x) as i16, (top + y) as i16);
        self.conn
            .xtest_fake_input(MOTION_NOTIFY_EVENT, 0, CURRENT_TIME, self.root, x, y, 0)?
            .check()?;
        let pos = self.conn.query_pointer(self.root)?.reply()?;
        if !pos.same_screen || (pos.root_x, pos.root_y) != (x, y) {
            return Err("桌面无法将指针移动到副屏".into());
        }
        if mask == 0 || self.down == (mask == 9) {
            return Ok(());
        }
        if mask == 9 && (u16::from(pos.mask) & u16::from(KeyButMask::BUTTON1)) != 0 {
            return Err("本机鼠标左键正被占用".into());
        }
        self.button(mask == 9)
    }

    fn button(&mut self, down: bool) -> XResult<()> {
        let kind = if down {
            BUTTON_PRESS_EVENT
        } else {
            BUTTON_RELEASE_EVENT
        };
        self.conn
            .xtest_fake_input(kind, 1, CURRENT_TIME, self.root, 0, 0, 0)?
            .check()?;
        self.down = down;
        Ok(())
    }
}

fn fits(m: &MonitorInfo, size: Size) -> bool {
    fits_at(m, size, (0, 0))
}

fn fits_at(m: &MonitorInfo, (w, h): Size, (dx, dy): Origin) -> bool {
    m.x >= dx
        && m.y >= dy
        && (m.x - dx) as u32 + m.width as u32 <= w as u32
        && (m.y - dy) as u32 + m.height as u32 <= h as u32
}

impl Drop for Panel {
    fn drop(&mut self) {
        if !self.resized {
            return;
        }
        if self.down {
            let _ = self.button(false);
        }
        // Restore only state we still own. If another client has changed
        // the layout, never force its outputs back to the previous mode.
        let _ = self.restore();
    }
}

impl Scanout {
    fn translate(
        &mut self,
        conn: &RustConnection,
        root: Window,
        offset: Origin,
        enable: bool,
    ) -> XResult<()> {
        let config = conn
            .randr_get_screen_resources_current(root)?
            .reply()?
            .config_timestamp;
        let now = conn.randr_get_crtc_info(self.id, config)?.reply()?;
        let original = &self.original;
        let position = |shifted: bool| {
            if shifted {
                (original.x + offset.0, original.y + offset.1)
            } else {
                (original.x, original.y)
            }
        };
        // An out-of-band mode change or a recycled CRTC is never ours to undo.
        if now.status != SetConfig::SUCCESS
            || now.mode != original.mode
            || now.outputs != original.outputs
            || now.rotation != original.rotation
            || (now.x, now.y) != position(self.shifted)
        {
            return Err(CHANGED.into());
        }
        let (x, y) = position(enable);
        let reply = conn
            .randr_set_crtc_config(
                self.id,
                CURRENT_TIME,
                config,
                x,
                y,
                original.mode,
                original.rotation,
                &original.outputs,
            )?
            .reply()?;
        if reply.status != SetConfig::SUCCESS {
            return Err("X11 无法移动原显示器".into());
        }
        self.shifted = enable;
        Ok(())
    }
}

impl Panel {
    pub(super) fn direction(&self) -> Direction {
        self.layout.direction
    }

    fn placement(&self, direction: Direction) -> XResult<Layout> {
        let size = (self.monitor.width, self.monitor.height);
        let layout = Layout::new(direction, self.original, size, self.max)?;
        if layout.desktop != (0, 0) && !self.can_shift {
            return Err("已有自定义逻辑显示器，无法移动原桌面".into());
        }
        if self.down {
            return Err("请先结束副屏上的拖动".into());
        }
        Ok(layout)
    }

    pub(super) fn can_move(&self, direction: Direction) -> Result<(), String> {
        self.placement(direction)
            .map(drop)
            .map_err(|e| e.to_string())
    }

    pub(super) fn move_to(&mut self, direction: Direction) -> Result<(), String> {
        self.reposition(direction).map_err(|e| e.to_string())
    }

    fn reposition(&mut self, direction: Direction) -> XResult<()> {
        let next = self.placement(direction)?;
        if self.layout == next {
            return Ok(self.check()?);
        }
        self.conn.grab_server()?.check()?;
        let result = self.change_locked(next);
        self.conn.ungrab_server()?.check()?;
        self.confirm_windows(&result?)?;
        let screen = self
            .conn
            .setup()
            .roots
            .iter()
            .find(|s| s.root == self.root)
            .ok_or(CHANGED)?;
        self.check_rendering(screen.white_pixel, screen.black_pixel)?;
        self.check()?;
        Ok(())
    }

    fn change_locked(&mut self, next: Layout) -> XResult<Vec<WindowMove>> {
        self.check()?;
        let old = self.layout;
        let windows = self.windows_to_move(Some(old), Some(next))?;
        self.remove_locked()?;
        self.set_layout(next);
        if let Err(reason) = self.install() {
            if self.resized {
                self.remove_locked()?;
            }
            self.set_layout(old);
            self.install()?;
            return Err(reason);
        }
        self.move_windows(&windows)?;
        Ok(windows)
    }

    fn set_layout(&mut self, layout: Layout) {
        self.fixed.left =
            (self.fixed.left as i16 - self.layout.desktop.0 + layout.desktop.0) as u16;
        self.fixed.top = (self.fixed.top as i16 - self.layout.desktop.1 + layout.desktop.1) as u16;
        self.fixed.track_width = layout.expanded.0;
        self.fixed.track_height = layout.expanded.1;
        self.monitor.x = layout.panel.0;
        self.monitor.y = layout.panel.1;
        self.layout = layout;
    }

    // A CRTC move alone leaves clients at their old root coordinates, which
    // could put existing desktop content on a newly created left/top panel.
    // Keep visible top-level windows with their original display. Window
    // managers still arbitrate ConfigureWindow for managed applications.
    fn windows_to_move(
        &self,
        old: Option<Layout>,
        next: Option<Layout>,
    ) -> XResult<Vec<WindowMove>> {
        let old_desktop = old.map_or((0, 0), |l| l.desktop);
        let new_desktop = next.map_or((0, 0), |l| l.desktop);
        if old.is_none() && new_desktop == (0, 0) {
            return Ok(Vec::new());
        }
        let mut moves = Vec::new();
        for id in self.conn.query_tree(self.root)?.reply()?.children {
            let attrs = self.conn.get_window_attributes(id)?.reply()?;
            if attrs.class != WindowClass::INPUT_OUTPUT || attrs.map_state != MapState::VIEWABLE {
                continue;
            }
            let g = self.conn.get_geometry(id)?.reply()?;
            let center = (
                g.x as i32 + g.width as i32 / 2,
                g.y as i32 + g.height as i32 / 2,
            );
            let on_panel = old.filter(|l| {
                let x = center.0 - l.panel.0 as i32;
                let y = center.1 - l.panel.1 as i32;
                (0..self.monitor.width as i32).contains(&x)
                    && (0..self.monitor.height as i32).contains(&y)
            });
            let (from, to) = match on_panel {
                Some(l) => (l.panel, next.map_or((0, 0), |n| n.panel)),
                None => (old_desktop, new_desktop),
            };
            let mut x = g.x.saturating_add(to.0 - from.0);
            let mut y = g.y.saturating_add(to.1 - from.1);
            if next.is_none() && on_panel.is_some() {
                x = x.clamp(0, self.original.0.saturating_sub(g.width) as i16);
                y = y.clamp(0, self.original.1.saturating_sub(g.height) as i16);
            }
            if (x, y) != (g.x, g.y) {
                moves.push(WindowMove {
                    id,
                    target: (x, y),
                    physical: on_panel.is_none(),
                });
            }
        }
        Ok(moves)
    }

    fn move_windows(&self, windows: &[WindowMove]) -> XResult<()> {
        for entry in windows {
            let (x, y) = entry.target;
            self.conn
                .configure_window(entry.id, &ConfigureWindowAux::new().x(x as i32).y(y as i32))?
                .check()?;
        }
        Ok(())
    }

    // With SubstructureRedirect, a successful ConfigureWindow request only
    // means the WM received it. Wait without holding the server grab and
    // reject the layout if a previous desktop window remains on the panel.
    fn confirm_windows(&self, moves: &[WindowMove]) -> XResult<()> {
        if !moves.iter().any(|m| m.physical) {
            return Ok(());
        }
        let (x, y, w, h) = self.area();
        for _ in 0..20 {
            let visible = self.conn.query_tree(self.root)?.reply()?.children;
            let mut waiting = false;
            for entry in moves
                .iter()
                .filter(|m| m.physical && visible.contains(&m.id))
            {
                let g = self.conn.get_geometry(entry.id)?.reply()?;
                let (left, top) = (g.x as i32, g.y as i32);
                if left < x + w
                    && top < y + h
                    && left + g.width as i32 > x
                    && top + g.height as i32 > y
                    && self
                        .conn
                        .get_window_attributes(entry.id)?
                        .reply()?
                        .map_state
                        == MapState::VIEWABLE
                {
                    waiting = true;
                    break;
                }
            }
            if !waiting {
                return Ok(());
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        Err("窗口管理器未能移开原桌面的窗口，已停止共享".into())
    }

    fn restore(&mut self) -> XResult<()> {
        // The monitor may have already been deleted externally. The scanout
        // checks below, not the presence of the monitor, determine ownership.
        self.conn.grab_server()?.check()?;
        let windows = if self.pinned {
            self.windows_to_move(Some(self.layout), None)
        } else {
            Ok(Vec::new())
        };
        // Always undo our display changes even if window enumeration failed.
        self.remove_locked()?;
        self.move_windows(&windows?)?;
        self.conn.ungrab_server()?.check()?;
        Ok(())
    }

    fn remove_locked(&mut self) -> XResult<()> {
        let monitors = self
            .conn
            .randr_get_monitors(self.root, false)?
            .reply()?
            .monitors;
        if self.added && monitors.contains(&self.monitor) {
            self.conn
                .randr_delete_monitor(self.root, self.monitor.name)?
                .check()?;
        }
        self.added = false;
        if self.pinned {
            let current = panning(&self.conn, self.crtc)?;
            if current == self.fixed {
                self.set_panning(self.previous)?;
            } else if current.width != 0 || current.height != 0 {
                return Err(CHANGED.into());
            }
            self.pinned = false;
        }
        let size = self.conn.get_geometry(self.root)?.reply()?;
        if (size.width, size.height) != self.layout.expanded {
            return Err(CHANGED.into());
        }
        for scanout in &mut self.scanouts {
            if scanout.shifted {
                scanout.translate(&self.conn, self.root, self.layout.desktop, false)?;
            }
        }
        let remaining = self
            .conn
            .randr_get_monitors(self.root, false)?
            .reply()?
            .monitors;
        if !remaining.iter().all(|m| fits(m, self.original)) {
            return Err(CHANGED.into());
        }
        let (w, h) = self.original;
        let (mw, mh) = self.original_mm;
        self.conn
            .randr_set_screen_size(self.root, w, h, mw.into(), mh.into())?
            .check()?;
        self.resized = false;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shares_an_edge_and_respects_server_and_pointer_limits() {
        let desktop = (1920, 1080);
        assert_eq!(
            extension(desktop, (4096, 2160)).unwrap(),
            (1920, 0, 1920, 1080)
        );
        assert_eq!(
            extension(desktop, (3001, 1080)).unwrap(),
            (1920, 0, 1080, 1080)
        );
        assert_eq!(
            extension(desktop, (2000, 2160)).unwrap(),
            (0, 1080, 1920, 1080)
        );
        assert_eq!(
            extension((1366, 768), (4096, 4096)).unwrap(),
            (1366, 0, 1366, 768)
        );
        assert!(extension(desktop, desktop).is_err());
        assert!(extension((32000, 1080), (u16::MAX, u16::MAX)).is_err());
        assert!(extension((0, 1080), (4096, 4096)).is_err());
        assert_eq!(millimeters(3840, 1920, 508), 1016);
        assert_eq!(millimeters(1920, 1920, 0), 508);
    }

    #[test]
    fn translates_the_whole_desktop_and_preserves_the_mobile_video_size() {
        use Direction::*;
        let desktop = (3200, 1080);
        let panel = (1920, 1080);
        for (direction, origin, base, expanded) in [
            (Left, (0, 0), (1920, 0), (5120, 1080)),
            (Right, (3200, 0), (0, 0), (5120, 1080)),
            (Above, (0, 0), (0, 1080), (3200, 2160)),
            (Below, (0, 1080), (0, 0), (3200, 2160)),
        ] {
            let l = Layout::new(direction, desktop, panel, (8192, 8192)).unwrap();
            assert_eq!((l.panel, l.desktop, l.expanded), (origin, base, expanded));
        }
        assert!(Layout::new(Above, desktop, panel, (5120, 2048)).is_err());
        assert!(Layout::new(Left, (31900, 1080), panel, (u16::MAX, u16::MAX)).is_err());
    }

    #[test]
    #[ignore = "requires an isolated Xorg desktop with no other input"]
    fn moves_windows_and_pointer_with_each_screen() {
        use Direction::*;
        let before = Panel::open(false, None).unwrap();
        let window = |x, y| {
            let id = before.conn.generate_id().unwrap();
            before
                .conn
                .create_window(
                    0,
                    id,
                    before.root,
                    x,
                    y,
                    120,
                    80,
                    0,
                    WindowClass::INPUT_OUTPUT,
                    0,
                    &CreateWindowAux::new().override_redirect(1),
                )
                .unwrap()
                .check()
                .unwrap();
            before.conn.map_window(id).unwrap().check().unwrap();
            id
        };
        let position = |id| {
            let g = before.conn.get_geometry(id).unwrap().reply().unwrap();
            (g.x, g.y)
        };
        let physical = window(40, 60);
        let mut panel = Panel::create_at(Some(Left)).unwrap();
        let tablet = window(140, 180);
        for d in [Left, Above, Right, Below, Left] {
            panel.move_to(d).unwrap();
            let (dx, dy) = panel.layout.desktop;
            let (x, y) = panel.layout.panel;
            assert_eq!(position(physical), (dx + 40, dy + 60));
            assert_eq!(position(tablet), (x + 140, y + 180));
            panel.pointer(9, 300, 400).unwrap();
            assert!(panel
                .can_move(if d == Left { Right } else { Left })
                .is_err());
            panel.pointer(10, 300, 400).unwrap();
            let pos = before
                .conn
                .query_pointer(before.root)
                .unwrap()
                .reply()
                .unwrap();
            assert_eq!((pos.root_x, pos.root_y), (x + 300, y + 400));
        }
        before
            .conn
            .randr_delete_monitor(before.root, panel.monitor.name)
            .unwrap()
            .check()
            .unwrap();
        assert!(panel.check().is_err());
        drop(panel);
        assert_eq!(position(physical), (40, 60));
        assert_eq!(position(tablet), (140, 180));
        assert_eq!(Panel::open(false, None).unwrap().original, before.original);
    }

    #[test]
    #[ignore = "requires an isolated Xorg desktop with no other input"]
    fn automatic_monitor_lifecycle() {
        let before = Panel::open(false, None).unwrap();
        let snapshot = || {
            let (conn, screen) = RustConnection::connect(None).unwrap();
            let s = &conn.setup().roots[screen];
            (
                (s.width_in_pixels, s.height_in_pixels),
                (s.width_in_millimeters, s.height_in_millimeters),
                conn.randr_get_monitors(s.root, true)
                    .unwrap()
                    .reply()
                    .unwrap()
                    .monitors,
                panning(&conn, before.crtc).unwrap(),
            )
        };
        let original = snapshot();
        Panel::probe().unwrap();
        assert_eq!(snapshot(), original);
        {
            let mut panel = Panel::create_at(None).unwrap();
            let (x, y, w, h) = panel.area();
            assert_eq!(snapshot().0, panel.layout.expanded);
            assert!(Panel::create_at(None).is_err());
            assert!(panel.pointer(9, -1, 0).is_err());
            assert!(panel.pointer(0, w, h).is_err());
            assert!(panel.pointer(17, 10, 10).is_err());
            for mask in [0, 9, 0, 10, 9] {
                panel.pointer(mask, w - 1, h - 1).unwrap();
            }
            let pos = before
                .conn
                .query_pointer(before.root)
                .unwrap()
                .reply()
                .unwrap();
            assert_eq!(
                (i32::from(pos.root_x), i32::from(pos.root_y)),
                (x + w - 1, y + h - 1)
            );
            assert_ne!(u16::from(pos.mask) & u16::from(KeyButMask::BUTTON1), 0);
            // Disconnect while dragging.
        }
        assert_eq!(snapshot(), original);
        let pos = before
            .conn
            .query_pointer(before.root)
            .unwrap()
            .reply()
            .unwrap();
        assert_eq!(u16::from(pos.mask) & u16::from(KeyButMask::BUTTON1), 0);
        {
            // Simulate a display manager deleting the monitor mid-session.
            let mut panel = Panel::create_at(None).unwrap();
            before
                .conn
                .randr_delete_monitor(before.root, panel.monitor.name)
                .unwrap()
                .check()
                .unwrap();
            assert!(panel.check().is_err());
            assert!(panel.pointer(9, 10, 10).is_err());
        }
        assert_eq!(snapshot(), original);
        {
            // Fail after both the resize and the monitor creation.
            let mut panel = Panel::open(false, None).unwrap();
            panel.crtc = 0;
            assert!(panel.install().is_err());
            assert!(panel.added);
        }
        assert_eq!(snapshot(), original);
    }
}
