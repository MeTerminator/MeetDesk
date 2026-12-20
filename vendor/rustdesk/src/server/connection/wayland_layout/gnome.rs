//! GNOME Mutter's DisplayConfig operates on the entire monitor layout.
//! Never persist changes or reuse a configuration after a topology change.
use super::{arrange, Direction, Rect};
use dbus::{
    arg::{prop_cast, PropMap, Variant},
    blocking::{stdintf::org_freedesktop_dbus::Properties, Connection, Proxy},
};
use std::time::Duration;

const SERVICE: &str = "org.gnome.Mutter.DisplayConfig";
const PATH: &str = "/org/gnome/Mutter/DisplayConfig";
const TIMEOUT: Duration = Duration::from_millis(400);
const CHANGED: &str = "显示器布局已变化，请检查系统显示设置";
const UNKNOWN: &str = "无法确认本次共享的 GNOME 虚拟屏";
const DENIED: &str = "GNOME 未允许调整显示器布局";

type Spec = (String, String, String, String);
type Mode = (String, i32, i32, f64, f64, Vec<f64>, PropMap);
type Physical = (Spec, Vec<Mode>, PropMap);
type Logical = (i32, i32, f64, u32, bool, Vec<Spec>, PropMap);
type Current = (u32, Vec<Physical>, Vec<Logical>, PropMap);

#[derive(PartialEq)]
struct Member {
    spec: Spec,
    mode: String,
    pixels: (i32, i32),
    underscanning: Option<bool>,
    color: Option<u32>,
    rgb: Option<u32>,
}

impl Member {
    fn config(&self) -> (&str, &str, PropMap) {
        let mut props = PropMap::new();
        if let Some(value) = self.underscanning {
            props.insert("underscanning".into(), Variant(Box::new(value)));
        }
        for (key, value) in [("color-mode", self.color), ("rgb-range", self.rgb)] {
            if let Some(value) = value {
                props.insert(key.into(), Variant(Box::new(value)));
            }
        }
        (&self.spec.0, &self.mode, props)
    }
}

#[derive(PartialEq)]
struct Monitor {
    rect: Rect,
    scale: f64,
    transform: u32,
    primary: bool,
    members: Vec<Member>,
}

#[derive(PartialEq)]
struct State {
    serial: u32,
    specs: Vec<Spec>,
    monitors: Vec<Monitor>,
    layout_mode: Option<u32>,
}

impl State {
    fn parse((serial, physical, logical, props): Current) -> Result<Self, String> {
        let mode = *prop_cast::<u32>(&props, "layout-mode").ok_or(CHANGED)?;
        if !matches!(mode, 1 | 2)
            || logical.is_empty()
            || physical
                .iter()
                .any(|p| prop_cast::<bool>(&p.2, "is-for-lease") == Some(&true))
        {
            return Err(CHANGED.into());
        }
        let mut monitors = Vec::new();
        for (x, y, scale, transform, primary, specs, _) in logical {
            if !scale.is_finite() || scale <= 0.0 || transform > 7 {
                return Err(CHANGED.into());
            }
            let mut members = Vec::new();
            for spec in specs {
                let (_, modes, props) = physical.iter().find(|p| p.0 == spec).ok_or(CHANGED)?;
                let mut current = modes
                    .iter()
                    .filter(|m| prop_cast::<bool>(&m.6, "is-current") == Some(&true));
                let (id, w, h, ..) = current.next().ok_or(CHANGED)?;
                if current.next().is_some() || *w <= 0 || *h <= 0 {
                    return Err(CHANGED.into());
                }
                members.push(Member {
                    spec,
                    mode: id.clone(),
                    pixels: (*w, *h),
                    underscanning: prop_cast(props, "is-underscanning").copied(),
                    color: prop_cast(props, "color-mode").copied(),
                    rgb: prop_cast(props, "rgb-range").copied(),
                });
            }
            let (mut width, mut height) = members.first().ok_or(CHANGED)?.pixels;
            if transform % 2 != 0 {
                std::mem::swap(&mut width, &mut height);
            }
            if mode == 1 {
                width = (width as f32 / scale as f32).round() as i32;
                height = (height as f32 / scale as f32).round() as i32;
            }
            monitors.push(Monitor {
                rect: Rect {
                    x,
                    y,
                    width,
                    height,
                },
                scale,
                transform,
                primary,
                members,
            });
        }
        Ok(Self {
            serial,
            specs: physical.into_iter().map(|p| p.0).collect(),
            monitors,
            layout_mode: (prop_cast::<bool>(&props, "supports-changing-layout-mode")
                == Some(&true))
            .then_some(mode),
        })
    }

    fn panel(&self, before: &[Spec], pixels: (i32, i32), region: Rect) -> Result<usize, String> {
        if self.specs.len() != before.len() + 1 || !before.iter().all(|s| self.specs.contains(s)) {
            return Err(UNKNOWN.into());
        }
        self.monitors
            .iter()
            .position(|monitor| {
                let [member] = monitor.members.as_slice() else {
                    return false;
                };
                let (name, vendor, product, serial) = &member.spec;
                !before.contains(&member.spec)
                    && name
                        .strip_prefix("Meta-")
                        .is_some_and(|n| n.parse::<u32>().is_ok())
                    && vendor == "MetaVendor"
                    && product == "Virtual remote monitor"
                    && !serial.is_empty()
                    && monitor.transform == 0
                    && member.pixels == pixels
                    && monitor.rect == region
            })
            .ok_or_else(|| UNKNOWN.into())
    }
}

pub(super) struct Gnome {
    bus: Connection,
    owner: String,
    before: Vec<Spec>,
    target: Option<(Spec, (i32, i32))>,
}

impl Gnome {
    pub(super) fn snapshot() -> Option<Self> {
        let bus = Connection::new_session().ok()?;
        let (owner,): (String,) = bus
            .with_proxy("org.freedesktop.DBus", "/org/freedesktop/DBus", TIMEOUT)
            .method_call("org.freedesktop.DBus", "GetNameOwner", (SERVICE,))
            .ok()?;
        let mut layout = Self {
            bus,
            owner,
            before: Vec::new(),
            target: None,
        };
        layout.before = layout.read().ok()?.specs;
        Some(layout)
    }

    fn proxy(&self) -> Proxy<'_, &Connection> {
        self.bus.with_proxy(self.owner.as_str(), PATH, TIMEOUT)
    }

    fn read(&self) -> Result<State, String> {
        let proxy = self.proxy();
        if !proxy
            .get::<bool>(SERVICE, "ApplyMonitorsConfigAllowed")
            .unwrap_or(false)
        {
            return Err(DENIED.into());
        }
        State::parse(
            proxy
                .method_call(SERVICE, "GetCurrentState", ())
                .map_err(|_| CHANGED)?,
        )
    }

    pub(super) fn bind(&mut self, pixels: (i32, i32), region: Option<Rect>) -> Result<(), String> {
        let state = self.read()?;
        let i = state.panel(&self.before, pixels, region.ok_or(UNKNOWN)?)?;
        self.target = Some((state.monitors[i].members[0].spec.clone(), pixels));
        Ok(())
    }

    pub(super) fn move_to(
        &self,
        direction: Direction,
        region: Option<Rect>,
    ) -> Result<Rect, String> {
        let (spec, pixels) = self.target.as_ref().ok_or(UNKNOWN)?;
        let mut state = self.read()?;
        let i = state.panel(&self.before, *pixels, region.ok_or(UNKNOWN)?)?;
        if &state.monitors[i].members[0].spec != spec {
            return Err(UNKNOWN.into());
        }
        let rects: Vec<_> = state.monitors.iter().map(|m| m.rect).collect();
        let positions = arrange(&rects, i, direction)?;
        if positions
            .iter()
            .zip(&rects)
            .all(|(&pos, r)| pos == (r.x, r.y))
        {
            return Ok(rects[i]);
        }
        let mut props = PropMap::new();
        if let Some(mode) = state.layout_mode {
            props.insert("layout-mode".into(), Variant(Box::new(mode)));
        }
        {
            let configs: Vec<_> = state
                .monitors
                .iter()
                .zip(&positions)
                .map(|(m, &(x, y))| {
                    (
                        x,
                        y,
                        m.scale,
                        m.transform,
                        m.primary,
                        m.members.iter().map(Member::config).collect::<Vec<_>>(),
                    )
                })
                .collect();
            // VERIFY before TEMPORARY. A layout-only change need not bump
            // Mutter's hardware serial, so compare the full state too.
            for method in [0u32, 1u32] {
                if method == 1 && self.read()? != state {
                    return Err(CHANGED.into());
                }
                let () = self
                    .proxy()
                    .method_call(
                        SERVICE,
                        "ApplyMonitorsConfig",
                        (state.serial, method, &configs, &props),
                    )
                    .map_err(|_| DENIED)?;
            }
        }
        for (monitor, (x, y)) in state.monitors.iter_mut().zip(positions) {
            (monitor.rect.x, monitor.rect.y) = (x, y);
        }
        let applied = self.read()?;
        if applied.monitors.len() != state.monitors.len()
            || !state.monitors.iter().all(|m| applied.monitors.contains(m))
        {
            return Err(CHANGED.into());
        }
        Ok(state.monitors[i].rect)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_only_the_new_remote_monitor_at_the_authorized_region() {
        let primary: Spec = (
            "Meta-0".into(),
            "MetaVendor".into(),
            "MetaVirtualMonitor".into(),
            "0x00".into(),
        );
        let panel: Spec = (
            "Meta-1".into(),
            "MetaVendor".into(),
            "Virtual remote monitor".into(),
            "0x000001".into(),
        );
        let physical = |spec: &Spec| {
            let mut props = PropMap::new();
            props.insert("is-current".into(), Variant(Box::new(true)));
            (
                spec.clone(),
                vec![("mode".into(), 1920, 1080, 30.0, 1.0, vec![1.0, 1.5], props)],
                PropMap::new(),
            )
        };
        let mut props = PropMap::new();
        props.insert("layout-mode".into(), Variant(Box::new(1u32)));
        let state = State::parse((
            2,
            vec![physical(&primary), physical(&panel)],
            vec![
                (0, 0, 1.5, 1, true, vec![primary.clone()], PropMap::new()),
                (720, 0, 1.0, 0, false, vec![panel.clone()], PropMap::new()),
            ],
            props,
        ))
        .unwrap();
        let pixels = (1920, 1080);
        let region = Rect {
            x: 720,
            y: 0,
            width: 1920,
            height: 1080,
        };
        assert_eq!(
            state.monitors[0].rect,
            Rect {
                x: 0,
                y: 0,
                width: 720,
                height: 1280
            }
        );
        let before = std::slice::from_ref(&primary);
        assert_eq!(state.panel(before, pixels, region), Ok(1));
        assert!(state
            .panel(before, pixels, Rect { x: 0, ..region })
            .is_err());
        assert!(state.panel(before, (1280, 720), region).is_err());
        assert!(state.panel(&[panel], pixels, region).is_err());
        assert!(state.panel(&[], pixels, region).is_err());
    }
}
