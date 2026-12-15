use cpal::traits::{DeviceTrait, HostTrait};
use cpal::{Device, Host};

#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Mode {
    Standard,
    Dual,
}

pub(crate) fn mode() -> Option<Mode> {
    if std::env::args_os().nth(1)? != "host" {
        return None;
    }
    let file = crate::meetdesk_debug::directory()?.join("meetdesk-vb-cable");
    match std::fs::read_to_string(file).ok()?.trim() {
        "standard" => Some(Mode::Standard),
        "ab" => Some(Mode::Dual),
        _ => None,
    }
}

pub(crate) fn dual() -> bool {
    mode() == Some(Mode::Dual)
}

// VB-CABLE's Input is a Windows playback device. Applications record its Output.
// Match the driver name as well as the endpoint label so a 16-channel pin or
// an unrelated device cannot receive the controller's microphone.
fn matches(name: &str, cable: &str, render: bool) -> bool {
    let name = name.trim().to_ascii_lowercase();
    let (label, driver) = name.split_once(" (").unwrap_or((&name, ""));
    let label = label.trim_start_matches(|c: char| c.is_ascii_digit()).trim_start_matches("- ");
    let driver = driver.trim_end_matches(')').trim_start_matches(|c: char| c.is_ascii_digit()).trim_start_matches("- ");
    let direction = if render { "input" } else { "output" };
    let short = if render { "in" } else { "out" };
    if cable.is_empty() {
        (driver.is_empty() || driver == "vb-audio virtual cable")
            && (label == format!("cable {direction}") || label == format!("cable {short}"))
    } else {
        (driver.is_empty() || driver == format!("vb-audio cable {cable}"))
            && (label == format!("cable-{cable} {direction}") || label == format!("cable {short} {cable}"))
    }
}

fn find(host: &Host, cable: &str, render: bool) -> Option<Device> {
    let devices = if render { host.output_devices().ok()? } else { host.input_devices().ok()? };
    let mut selected = devices.filter(|device| device.name().is_ok_and(|n| matches(&n, cable, render)));
    let first = selected.next()?;
    selected.next().is_none().then_some(first)
}

pub(crate) fn microphone(host: &Host) -> Option<Device> {
    let cable = match mode()? {
        Mode::Standard => "",
        Mode::Dual => "b",
    };
    find(host, cable, false)?;
    find(host, cable, true)
}

pub(crate) fn loopback(host: &Host) -> Option<Device> {
    match mode() {
        Some(Mode::Dual) => find(host, "a", true),
        Some(Mode::Standard) => {
            // Process capture normally excludes our injected voice. Never fall
            // back to recording the injection endpoint if process capture fails.
            let device = host.default_output_device()?;
            (!matches(&device.name().ok()?, "", true)).then_some(device)
        }
        None => host.default_output_device(),
    }
}

pub(crate) fn status(host: &Host) -> serde_json::Value {
    let name = |cable, render| find(host, cable, render).and_then(|d| d.name().ok());
    serde_json::json!({
        "standard": {"input": name("", true), "output": name("", false)},
        "ab": {"speaker": name("a", true), "input": name("b", true), "output": name("b", false)},
    })
}
