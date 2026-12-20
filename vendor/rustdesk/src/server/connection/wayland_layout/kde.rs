//! KWin's portal creates a real output, removed when the stream closes.
//! Keep the original placement for that output combination until then.
use super::{arrange, Direction, Rect};
use dbus::blocking::Connection;
use serde_json::Value;
use std::process::{Command, Stdio};
use std::time::Duration;

const PORTAL: &str = "Virtual-virtual-xdp-kde-";
const UNAVAILABLE: &str = "无法读取 KDE 显示器布局，请检查 kscreen-doctor";
const UNKNOWN: &str = "无法确认本次创建的 KDE 虚拟屏";
const CHANGED: &str = "KDE 显示器布局已变化，请重新连接副屏";

#[derive(Clone, Debug, PartialEq)]
struct Output {
    uuid: String,
    name: String,
    rect: Rect,
    pixels: (i32, i32),
    mm: (i32, i32),
    scale: f64,
    rotation: i32,
    priority: i32,
    enabled: bool,
}

// Bound each of the three calls (read, apply, verify) within the IPC deadline.
fn doctor(args: &[impl AsRef<std::ffi::OsStr>]) -> Result<String, String> {
    let result = Command::new("timeout")
        .args(["-s", "KILL", "0.75", "kscreen-doctor"])
        .args(args)
        .env("LC_ALL", "C")
        .env("QT_QPA_PLATFORM", "wayland")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .map_err(|_| UNAVAILABLE)?;
    if !result.status.success() {
        return Err("KDE 显示器配置请求失败或超时".into());
    }
    String::from_utf8(result.stdout).map_err(|_| UNAVAILABLE.into())
}

fn uuid_valid(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, byte)| match i {
            8 | 13 | 18 | 23 => byte == b'-',
            _ => byte.is_ascii_hexdigit(),
        })
}

// -j has machine-readable geometry but no UUID. -o in the same invocation
// provides the UUID. Numeric KScreen IDs start over in every process, and
// output names containing dots cannot be used in the doctor's command syntax.
fn parse(text: &str) -> Option<Vec<Output>> {
    let mut json = serde_json::Deserializer::from_str(text).into_iter::<Value>();
    let config = json.next()?.ok()?;
    let mut headers = text[json.byte_offset()..].lines().filter_map(|line| {
        let (_, info) = line.split_once("Output: ")?;
        Some(info.trim_start_matches("\x1b[0;0m"))
    });
    let integer = |v: &Value| i32::try_from(v.as_i64()?).ok();
    let size = |v: &Value| Some((integer(&v["width"])?, integer(&v["height"])?));
    let mut outputs: Vec<Output> = Vec::new();
    for obj in config["outputs"].as_array()? {
        let name = obj["name"].as_str()?;
        let header = format!("{} {name} ", integer(&obj["id"])?);
        let uuid = headers.next()?.strip_prefix(&header)?;
        let pixels = size(&obj["size"])?;
        let scale = obj["scale"].as_f64()?;
        let enabled = obj.get("enabled").map_or(Some(true), Value::as_bool)?;
        if !uuid_valid(uuid)
            || name.is_empty()
            || name.chars().any(char::is_control)
            || outputs.iter().any(|o| o.uuid == uuid || o.name == name)
            || !obj["connected"].as_bool()?
            || integer(&obj["replicationSource"])? != 0
            || !obj["clones"].as_array()?.is_empty()
            || !(0.25..=8.0).contains(&scale)
        {
            return None;
        }
        // KScreen's size already includes rotation, but not fractional scale.
        let rect = Rect {
            x: integer(&obj["pos"]["x"])?,
            y: integer(&obj["pos"]["y"])?,
            width: (pixels.0 as f64 / scale).ceil() as i32,
            height: (pixels.1 as f64 / scale).ceil() as i32,
        };
        if enabled
            && (!(0..=1_000_000).contains(&rect.x)
                || !(0..=1_000_000).contains(&rect.y)
                || !(1..=1_000_000).contains(&rect.width)
                || !(1..=1_000_000).contains(&rect.height))
        {
            return None;
        }
        outputs.push(Output {
            uuid: uuid.into(),
            name: name.into(),
            rect,
            pixels,
            scale,
            enabled,
            mm: size(&obj["sizeMM"])?,
            rotation: integer(&obj["rotation"])?,
            priority: integer(&obj["priority"])?,
        });
    }
    // KWin can start at zero; KScreen renumbers from one when applying.
    // Only the order is significant. Refuse ties rather than pick a primary.
    outputs
        .sort_by(|a, b| (!a.enabled, a.priority, &a.uuid).cmp(&(!b.enabled, b.priority, &b.uuid)));
    let n = outputs.iter().take_while(|o| o.enabled).count();
    if n == 0
        || headers.next().is_some()
        || outputs[..n]
            .windows(2)
            .any(|w| w[0].priority == w[1].priority)
        || outputs[..n]
            .iter()
            .any(|o| o.priority < 0 || outputs.iter().any(|s| s.name == o.uuid))
    {
        return None;
    }
    for (i, output) in outputs[..n].iter_mut().enumerate() {
        output.priority = i as i32 + 1;
    }
    Some(outputs)
}

fn read() -> Result<Vec<Output>, String> {
    parse(&doctor(&["-j", "-o"])?).ok_or_else(|| UNAVAILABLE.into())
}

fn identify(
    before: &[Output],
    after: &[Output],
    pixels: (i32, i32),
    logical: Option<(i32, i32)>,
    mapping: Option<&str>,
) -> Option<usize> {
    if after.len() != before.len() + 1 {
        return None;
    }
    let index = after
        .iter()
        .position(|o| !before.iter().any(|old| old.uuid == o.uuid))?;
    let panel = &after[index];
    // Older KDE portals omit mapping_id. Require one new, uniquely named
    // portal output with KWin's synthetic physical size and the captured mode.
    if !panel.enabled
        || !panel.name.starts_with(PORTAL)
        || mapping.is_some_and(|id| id != panel.name)
        || (mapping.is_none()
            && (logical.is_none() || before.iter().any(|o| o.name.starts_with(PORTAL))))
        || before.iter().any(|old| old.name == panel.name)
        || panel.pixels != pixels
        || panel.mm != pixels
        || panel.rotation != 1
        || logical.is_some_and(|size| size != (panel.rect.width, panel.rect.height))
    {
        return None;
    }
    // KWin may recall a previously used left/above layout. Permit a common
    // translation of the desktop but no independent changes or hotplug.
    let mut offset = None;
    for old in before {
        let mut now = after.iter().find(|o| o.uuid == old.uuid)?.clone();
        if old.enabled {
            let delta = (now.rect.x - old.rect.x, now.rect.y - old.rect.y);
            if *offset.get_or_insert(delta) != delta {
                return None;
            }
            now.rect.x = old.rect.x;
            now.rect.y = old.rect.y;
        }
        if now != *old {
            return None;
        }
    }
    Some(index)
}

fn positions(outputs: &[Output], target: usize) -> Vec<String> {
    // Resolve the portal UUID first. A missing target must not leave queued
    // changes to physical monitors. One invocation submits one configuration.
    let mut args: Vec<_> = outputs
        .iter()
        .take_while(|o| o.enabled)
        .map(|o| format!("output.{}.position.{},{}", o.uuid, o.rect.x, o.rect.y))
        .collect();
    args.swap(0, target);
    args
}

fn apply(outputs: &[Output], target: usize) -> Result<(), String> {
    doctor(&positions(outputs, target))?;
    // Some versions exit successfully even when KWin rejects the request.
    if read()? != outputs {
        return Err("KDE 未能确认副屏位置".into());
    }
    Ok(())
}

pub(super) struct Kde {
    current: Vec<Output>,
    bound: Option<(Vec<Output>, usize)>,
    // KWin may have applied a change even if the verification timed out.
    unconfirmed: Option<Vec<Output>>,
}

impl Kde {
    pub(super) fn snapshot() -> Option<Self> {
        let bus = Connection::new_session().ok()?;
        let proxy = bus.with_proxy(
            "org.freedesktop.DBus",
            "/org/freedesktop/DBus",
            Duration::from_millis(400),
        );
        let (owned,): (bool,) = proxy
            .method_call("org.freedesktop.DBus", "NameHasOwner", ("org.kde.KWin",))
            .ok()?;
        if !owned {
            return None;
        }
        Some(Self {
            current: read().ok()?,
            bound: None,
            unconfirmed: None,
        })
    }

    pub(super) fn bind(
        &mut self,
        pixels: (i32, i32),
        logical: Option<(i32, i32)>,
        mapping: Option<&str>,
    ) -> Result<(), String> {
        if self.bound.is_some() {
            return Err(CHANGED.into());
        }
        let after = read()?;
        let index = identify(&self.current, &after, pixels, logical, mapping).ok_or(UNKNOWN)?;
        self.bound = Some((after.clone(), index));
        self.current = after;
        Ok(())
    }

    fn owns_layout(&self, live: &[Output]) -> bool {
        live == self.current || self.unconfirmed.as_deref() == Some(live)
    }

    pub(super) fn move_to(&mut self, direction: Direction) -> Result<(), String> {
        let (_, target) = self.bound.as_ref().ok_or(UNKNOWN)?;
        let live = read()?;
        if !self.owns_layout(&live) {
            return Err(CHANGED.into());
        }
        self.current = live;
        self.unconfirmed = None;
        let rects: Vec<_> = self
            .current
            .iter()
            .take_while(|o| o.enabled)
            .map(|o| o.rect)
            .collect();
        let mut next = self.current.clone();
        for (output, (x, y)) in next.iter_mut().zip(arrange(&rects, *target, direction)?) {
            if x > 1_000_000 || y > 1_000_000 {
                return Err("副屏位置超出 KDE 布局范围".into());
            }
            (output.rect.x, output.rect.y) = (x, y);
        }
        if next != self.current {
            self.unconfirmed = Some(next.clone());
            apply(&next, *target)?;
            self.current = next;
            self.unconfirmed = None;
        }
        Ok(())
    }
}

impl Drop for Kde {
    fn drop(&mut self) {
        if let Some((original, target)) = &self.bound {
            if (original != &self.current || self.unconfirmed.is_some())
                && read().is_ok_and(|live| live != *original && self.owns_layout(&live))
            {
                let _ = apply(original, *target);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const PRIMARY: &str = "deec0000-0000-4000-8000-000000000001";
    const VIRTUAL: &str = "deec0000-0000-4000-8000-000000000002";
    const NAME: &str = "Virtual-virtual-xdp-kde-org.meetdesk.Desktop";
    const MODE: (i32, i32) = (1920, 1080);

    fn sample() -> String {
        let config = json!({"outputs":[
            {"id": 3, "name": "eDP-1", "size": {"width":1920,"height":1080},
            "sizeMM":{"width":320,"height":180}, "enabled":true, "connected":true,
            "rotation":1, "scale":1.05, "pos":{"x":0,"y":0},
            "priority":1, "replicationSource":0, "clones":[]},
            {"id": 8, "name": NAME, "size": {"width":1920,"height":1080},
            "sizeMM":{"width":1920,"height":1080}, "connected":true,
            "rotation":1, "scale":1, "pos":{"x":1829,"y":0},
            "priority":2, "replicationSource":0, "clones":[]}
        ]});
        format!(
            "{config}\n\x1b[01;32mOutput: \x1b[0;0m3 eDP-1 {PRIMARY}\n\tenabled\n\
            \x1b[01;32mOutput: \x1b[0;0m8 {NAME} {VIRTUAL}\n\tpriority 2\n"
        )
    }

    #[test]
    fn targets_uuid_first_even_for_dotted_app_ids() {
        let outputs = parse(&sample()).unwrap();
        assert_eq!(
            (outputs[0].rect.width, outputs[0].rect.height),
            (1829, 1029)
        );
        assert_eq!(
            positions(&outputs, 1),
            [
                format!("output.{VIRTUAL}.position.1829,0"),
                format!("output.{PRIMARY}.position.0,0"),
            ]
        );
        for bad in ["", PRIMARY, "output.1"] {
            assert!(parse(&sample().replace(VIRTUAL, bad)).is_none());
        }
        assert!(parse(&sample().replace("8 Virtual-", "7 Virtual-")).is_none());
        assert!(parse(&sample().replace(NAME, "eDP-1")).is_none());
    }

    #[test]
    fn empty_app_id_and_zero_based_kwin_priorities_are_valid() {
        let text = sample().replace(NAME, PORTAL);
        let reference = parse(&text).unwrap();
        let from_zero = text
            .replace("\"priority\":1", "\"priority\":0")
            .replace("\"priority\":2", "\"priority\":1");
        let outputs = parse(&from_zero).unwrap();
        assert_eq!(outputs, reference);
        assert_eq!(
            identify(&outputs[..1], &outputs, MODE, Some(MODE), Some(PORTAL)),
            Some(1)
        );
        assert!(parse(&text.replace("\"priority\":2", "\"priority\":1")).is_none());
    }

    #[test]
    fn checks_mapping_and_rejects_ambiguous_or_unrelated_outputs() {
        let mut after = parse(&sample()).unwrap();
        let before = after[..1].to_vec();
        let find =
            |outputs: &[Output], mapping| identify(&before, outputs, MODE, Some(MODE), mapping);
        assert_eq!(find(&after, Some(NAME)), Some(1));
        assert_eq!(find(&after, None), Some(1));
        assert_eq!(find(&after, Some("another-output")), None);
        assert_eq!(identify(&before, &after, MODE, None, None), None);
        assert_eq!(
            identify(&before, &after, MODE, Some((1280, 720)), None),
            None
        );
        after[0].rect.x += 1920;
        after[1].rect.x = 0;
        assert_eq!(find(&after, None), Some(1));
        after.push(after[1].clone());
        assert_eq!(find(&after, None), None);
        after.pop();
        after[0].rotation = 4;
        assert_eq!(find(&after, None), None);
        after[0].rotation = 1;
        after[1].name = "Virtual-1".into(); // Common physical DRM output in a VM.
        assert_eq!(find(&after, None), None);
        after[1].name = NAME.into();
        after[1].mm = (340, 180);
        assert_eq!(find(&after, None), None);
    }

    #[test]
    fn never_restores_over_an_external_change() {
        let current = parse(&sample()).unwrap();
        let mut requested = current.clone();
        requested[0].rect.x = 1920;
        requested[1].rect.x = 0;
        let kde = Kde {
            current: current.clone(),
            bound: None,
            unconfirmed: Some(requested.clone()),
        };
        assert!(kde.owns_layout(&current));
        assert!(kde.owns_layout(&requested));
        requested[0].rect.y += 10;
        assert!(!kde.owns_layout(&requested));
        assert!(!kde.owns_layout(&current[..1]));
    }
}
