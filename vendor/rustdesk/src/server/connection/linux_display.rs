// Prefer a driver-backed virtual connector. When there isn't one, extend the
// root window with a temporary RandR monitor without assigning any outputs.
#[path = "wayland_layout/mod.rs"]
pub(super) mod wayland_layout;
#[path = "x11_panel.rs"]
mod x11_panel;

use dbus::blocking::{stdintf::org_freedesktop_dbus::Properties, Connection};
use std::{
    env,
    process::Command,
    sync::{mpsc, Mutex},
    time::Duration,
};

// Xwayland also sets DISPLAY. Never configure its synthetic XRandR outputs.
pub(super) fn is_wayland() -> bool {
    let session = env::var("XDG_SESSION_TYPE").unwrap_or_default();
    session.eq_ignore_ascii_case("wayland")
        || (!session.eq_ignore_ascii_case("x11")
            && env::var_os("WAYLAND_DISPLAY").is_some_and(|s| !s.is_empty()))
}

// Safe to run before sending an invitation. Only the authenticated connection
// requests a session (and therefore shows the system permission dialog).
pub(super) fn check_portal(bus: &Connection) -> Result<(), String> {
    let desktop = bus.with_proxy(
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        Duration::from_secs(3),
    );
    let sources: u32 = desktop
        .get("org.freedesktop.portal.ScreenCast", "AvailableSourceTypes")
        .map_err(|_| "无法访问屏幕共享服务，请检查 xdg-desktop-portal 和桌面后端")?;
    let devices: u32 = desktop
        .get(
            "org.freedesktop.portal.RemoteDesktop",
            "AvailableDeviceTypes",
        )
        .map_err(|_| "当前 Wayland 桌面未提供远程输入服务")?;
    check_capabilities(sources, devices)
}

fn check_capabilities(sources: u32, devices: u32) -> Result<(), String> {
    if sources & 4 == 0 {
        Err("当前 Wayland 桌面不支持自动创建虚拟显示器，请更新桌面及其门户组件".into())
    } else if devices & 2 == 0 {
        Err("当前 Wayland 桌面不支持副屏指针输入".into())
    } else {
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Direction {
    Left,
    Right,
    Above,
    Below,
}

pub(super) struct LayoutRequest {
    pub direction: Direction,
    pub reply: mpsc::Sender<Result<(), String>>,
}

enum Active {
    Connector(Plan),
    Logical(Box<x11_panel::Panel>, Option<LayoutRequest>),
    Wayland {
        movable: bool,
        pending: Option<LayoutRequest>,
    },
}

static ACTIVE: Mutex<Option<Active>> = Mutex::new(None);

// Only the desktop core can submit local layout changes. The capture
// worker owns live changes, including stopping the old crop before moving.
static INITIAL_DIRECTION: Mutex<Option<Direction>> = Mutex::new(None);

pub(crate) fn display_direction_request(
    direction: Option<Direction>,
) -> Result<Option<bool>, String> {
    // Keep X11's original unit acknowledgement. Only a Wayland-aware
    // engine advertises that it accepts the post-negotiation status query.
    if let Some(direction) = direction {
        set_display_direction(direction)?;
        return Ok(is_wayland().then_some(true));
    }
    let active = ACTIVE.lock().map_err(|_| "无法访问副屏布局")?;
    Ok(Some(matches!(
        active.as_ref(),
        Some(Active::Wayland { movable: true, .. })
    )))
}

fn set_display_direction(direction: Direction) -> Result<(), String> {
    let (reply, result) = mpsc::channel();
    {
        let mut active = ACTIVE.lock().map_err(|_| "无法访问副屏布局")?;
        match active.as_mut() {
            None => {
                *INITIAL_DIRECTION.lock().map_err(|_| "无法保存副屏布局")? = Some(direction);
                return Ok(());
            }
            Some(Active::Connector(_) | Active::Wayland { movable: false, .. }) => {
                return Err("请在系统显示设置中调整此显示器".into())
            }
            Some(Active::Wayland { pending, .. }) => {
                if pending.is_some() {
                    return Err("正在调整副屏位置".into());
                }
                *pending = Some(LayoutRequest { direction, reply });
            }
            Some(Active::Logical(panel, pending)) => {
                if pending.is_some() {
                    return Err("正在调整副屏位置".into());
                }
                if panel.direction() == direction {
                    return Ok(());
                }
                panel.can_move(direction)?;
                *pending = Some(LayoutRequest { direction, reply });
            }
        }
    }
    match result.recv_timeout(Duration::from_secs(3)) {
        Ok(status) => status,
        Err(_) => {
            if let Ok(mut active) = ACTIVE.lock() {
                if let Some(Active::Logical(_, pending) | Active::Wayland { pending, .. }) =
                    active.as_mut()
                {
                    pending.take();
                }
            }
            Err("副屏未能确认布局，请稍后重试".into())
        }
    }
}

pub fn preferred_direction(preference: Option<Direction>) -> Option<Direction> {
    if is_wayland() {
        available().ok()?;
        wayland_layout::Layout::snapshot()?;
        return Some(preference.unwrap_or(Direction::Right));
    }
    if !use_logical_monitor() {
        return None;
    }
    x11_panel::Panel::preferred(preference)
}

fn xrandr(args: &[&str]) -> Result<String, String> {
    let result = Command::new("xrandr")
        .env("LC_ALL", "C")
        .args(args)
        .output()
        .map_err(|_| "无法启动 xrandr，请安装 x11-xserver-utils")?;
    if !result.status.success() {
        return Err(format!(
            "xrandr 操作失败：{}",
            String::from_utf8_lossy(&result.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&result.stdout).into_owned())
}

fn virtual_connector(name: &str) -> bool {
    ["VIRTUAL", "Virtual", "DUMMY"].iter().any(|prefix| {
        name.strip_prefix(prefix).is_some_and(|s| {
            s.bytes().any(|c| c.is_ascii_digit())
                && s.bytes().all(|c| c.is_ascii_digit() || c == b'-')
        })
    })
}

#[derive(Debug, PartialEq)]
struct Plan {
    output: String,
    mode: String,
    position: String,
    attach: bool,
}

fn plan(query: &str) -> Result<Plan, String> {
    let mut candidates: Vec<(&str, Vec<&str>)> = Vec::new();
    let mut selected = false;
    let mut right = 0;
    let mut modes = Vec::new();
    let mut current = String::new();
    for line in query.lines() {
        let mut parts = line.split_ascii_whitespace();
        let Some(name) = parts.next() else { continue };
        if line.starts_with(' ') {
            if selected {
                if let Some((_, supported)) = candidates.last_mut() {
                    supported.push(name);
                }
            }
            if parts.any(|rate| rate.contains('*')) && current.is_empty() {
                current = name.to_owned();
            }
            modes.push(name);
            continue;
        }
        selected = false;
        if !matches!(parts.next(), Some("connected" | "disconnected")) {
            continue;
        }
        if let Some((w, x)) = parts.find_map(|part| {
            let (size, origin) = part.split_once('+')?;
            Some((
                size.split_once('x')?.0.parse::<u16>().ok()?,
                origin.split_once('+')?.0.parse::<u16>().ok()?,
            ))
        }) {
            right = right.max(x.saturating_add(w));
        } else if virtual_connector(name) && !line.contains(" primary ") {
            candidates.push((name, Vec::new()));
            selected = true;
        }
    }
    if right == 0 {
        return Err("请先登录 X11 图形桌面并启用主显示器".into());
    }
    let (output, supported) = candidates.first().ok_or("没有空闲的驱动虚拟输出")?;
    let safe = |s: &str| {
        s.split_once('x').is_some_and(|(w, h)| {
            w.parse::<u16>().is_ok_and(|v| (800..=4096).contains(&v))
                && h.parse::<u16>().is_ok_and(|v| (600..=2400).contains(&v))
        })
    };
    let preferred = ["1920x1080", "1600x900", "1280x720", &current];
    let mode = preferred
        .iter()
        .copied()
        .find(|s| safe(s) && supported.contains(s))
        .or_else(|| supported.iter().copied().find(|s| safe(s)))
        .or_else(|| {
            preferred
                .iter()
                .copied()
                .find(|s| safe(s) && modes.contains(s))
        })
        .ok_or("虚拟输出没有可用的显示模式")?;
    Ok(Plan {
        output: output.to_string(),
        mode: mode.into(),
        position: format!("{right}x0"),
        attach: !supported.contains(&mode),
    })
}

fn probe() -> Result<Plan, String> {
    if is_wayland() || env::var_os("DISPLAY").is_none() {
        return Err("请在已登录的图形桌面中使用无线副屏".into());
    }
    plan(&xrandr(&["--query"])?)
}

pub(super) fn use_logical_monitor() -> bool {
    !is_wayland() && probe().is_err()
}

pub fn available() -> Result<(), String> {
    if is_wayland() {
        let bus = Connection::new_session().map_err(|_| "无法连接 Wayland 桌面的会话总线")?;
        return check_portal(&bus);
    }
    if use_logical_monitor() {
        x11_panel::Panel::probe()?;
    }
    Ok(())
}

pub struct Output(String);

impl Output {
    pub(super) fn claim_wayland(movable: bool) -> Result<(Self, Option<Direction>), String> {
        let mut active = ACTIVE.lock().map_err(|_| "无法访问副屏布局")?;
        if active.is_some() {
            return Err("本机正在使用无线副屏".into());
        }
        let direction = INITIAL_DIRECTION
            .lock()
            .map_err(|_| "无法读取副屏布局")?
            .take();
        *active = Some(Active::Wayland {
            movable,
            pending: None,
        });
        Ok((Self("MeetDesk-Wayland".into()), direction))
    }

    pub fn create() -> Result<Self, String> {
        let mut active = ACTIVE.lock().map_err(|_| "无法配置虚拟输出")?;
        if active.is_some() {
            return Err("本机正在使用无线副屏".into());
        }
        let p = probe()?;
        if p.attach {
            xrandr(&["--addmode", &p.output, &p.mode])?;
        }
        if let Err(error) = xrandr(&[
            "--output",
            &p.output,
            "--mode",
            &p.mode,
            "--pos",
            &p.position,
        ]) {
            if p.attach {
                let _ = xrandr(&["--delmode", &p.output, &p.mode]);
            }
            return Err(error);
        }
        let output = Self(p.output.clone());
        *active = Some(Active::Connector(p));
        Ok(output)
    }

    pub fn create_logical() -> Result<Self, String> {
        let mut active = ACTIVE.lock().map_err(|_| "无法配置虚拟输出")?;
        if active.is_some() {
            return Err("本机正在使用无线副屏".into());
        }
        let direction = INITIAL_DIRECTION
            .lock()
            .map_err(|_| "无法读取副屏布局")?
            .take();
        let panel = x11_panel::Panel::create_at(direction)?;
        let output = Self(x11_panel::NAME.into());
        *active = Some(Active::Logical(Box::new(panel), None));
        Ok(output)
    }

    pub fn name(&self) -> &str {
        &self.0
    }

    pub fn area(&self) -> Result<(i32, i32, i32, i32), String> {
        self.with_panel(|panel| Ok(panel.area()))
    }

    fn with_panel<T>(
        &self,
        f: impl FnOnce(&mut x11_panel::Panel) -> Result<T, String>,
    ) -> Result<T, String> {
        let mut active = ACTIVE.lock().map_err(|_| "无法访问虚拟屏")?;
        match active.as_mut() {
            Some(Active::Logical(panel, _)) if self.0 == x11_panel::NAME => f(panel),
            _ => Err("X11 副屏已关闭".into()),
        }
    }

    pub(super) fn take_layout_request(&self) -> Result<Option<LayoutRequest>, String> {
        let mut active = ACTIVE.lock().map_err(|_| "无法访问副屏布局")?;
        match active.as_mut() {
            Some(Active::Logical(_, pending) | Active::Wayland { pending, .. }) => {
                Ok(pending.take())
            }
            _ => Err("副屏已关闭".into()),
        }
    }

    pub(super) fn move_to(&self, direction: Direction) -> Result<(), String> {
        self.with_panel(|panel| panel.move_to(direction))
    }

    pub fn check(&self) -> Result<(), String> {
        self.with_panel(|panel| panel.check())
    }

    pub fn pointer(&self, mask: i32, x: i32, y: i32) -> Result<(), String> {
        self.with_panel(|panel| panel.pointer(mask, x, y))
    }
}

impl Drop for Output {
    fn drop(&mut self) {
        shutdown_wireless_output();
    }
}

// The native host exits immediately on EOF from the desktop core. It cannot
// rely on connection destructors running on that exit path.
pub(crate) fn shutdown_wireless_output() {
    let mut active = ACTIVE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(Active::Connector(p)) = active.take() {
        if xrandr(&["--output", &p.output, "--off"]).is_ok() && p.attach {
            let _ = xrandr(&["--delmode", &p.output, &p.mode]);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn requires_virtual_source_and_pointer() {
        assert!(check_capabilities(3, 7).is_err());
        assert!(check_capabilities(4, 5).is_err());
        assert!(check_capabilities(4, 2).is_ok());
        assert!(check_capabilities(7, 7).is_ok());
    }
    const QUERY: &str = "DP-1 connected primary 1920x1080+0+0\n   1920x1080 60.0*\nHDMI-1 disconnected\nVirtual-1 connected 1280x720+1920+0\n   1280x720 60*\n";
    #[test]
    fn skips_physical_and_occupied_outputs() {
        assert!(plan(QUERY).is_err());
        let next = plan(&format!("{QUERY}VIRTUAL2 disconnected\n")).unwrap();
        assert_eq!(next.position, "3200x0");
        assert_eq!(next.output, "VIRTUAL2");
        assert!(next.attach);
        assert!(!virtual_connector("VIRTUAL2;"));
    }
    #[test]
    fn respects_advertised_virtual_mode() {
        let next = plan(&format!("{QUERY}DUMMY1 connected\n   1280x720 60.0\n")).unwrap();
        assert_eq!(next.mode, "1280x720");
        assert!(!next.attach);
    }
    #[test]
    #[ignore = "requires an isolated Xorg server with a spare virtual output"]
    fn restores_topology() {
        let before = xrandr(&["--listactivemonitors"]).unwrap();
        let extra = Output::create().unwrap();
        let during = xrandr(&["--listactivemonitors"]).unwrap();
        assert!(during
            .lines()
            .any(|l| l.split_ascii_whitespace().last() == Some(extra.name())));
        drop(extra);
        assert_eq!(xrandr(&["--listactivemonitors"]).unwrap(), before);
    }
}
