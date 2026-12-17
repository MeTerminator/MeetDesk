use super::{Enigo, MouseButton, MouseControllable, ENIGO};
use crate::input::*;
use std::sync::Mutex;

// Input threads can overlap during reconnect. Serialize ownership changes with
// injection under ENIGO, so a late disconnect cannot cancel a newer drag.
static HELD: Mutex<Vec<(i32, i32)>> = Mutex::new(Vec::new());

fn button(code: i32) -> Option<MouseButton> {
    Some(match code {
        MOUSE_BUTTON_LEFT => MouseButton::Left,
        MOUSE_BUTTON_RIGHT => MouseButton::Right,
        MOUSE_BUTTON_WHEEL => MouseButton::Middle,
        MOUSE_BUTTON_BACK => MouseButton::Back,
        MOUSE_BUTTON_FORWARD => MouseButton::Forward,
        _ => return None,
    })
}

pub(super) fn update(en: &mut Enigo, conn: i32, code: i32, down: bool) {
    let Some(button) = button(code) else { return };
    let mut held = HELD.lock().unwrap();
    if down {
        if !held.contains(&(conn, code)) {
            if !held.iter().any(|&(_, b)| b == code) && en.mouse_down(button).is_err() {
                return;
            }
            held.push((conn, code));
        }
    } else if let Some(index) = held.iter().position(|&pair| pair == (conn, code)) {
        held.swap_remove(index);
        if !held.iter().any(|&(_, b)| b == code) {
            en.mouse_up(button);
        }
    }
}

pub(in crate::server) fn release_mouse_buttons(conn: i32) {
    let mut en = ENIGO.lock().unwrap();
    for code in [
        MOUSE_BUTTON_LEFT,
        MOUSE_BUTTON_RIGHT,
        MOUSE_BUTTON_WHEEL,
        MOUSE_BUTTON_BACK,
        MOUSE_BUTTON_FORWARD,
    ] {
        update(&mut en, conn, code, false);
    }
}
