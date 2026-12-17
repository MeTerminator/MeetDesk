//! Run with rustc --edition=2021 --test tests/linux_buttons.rs -o /tmp/linux_buttons
//! and /tmp/linux_buttons. No display server or native engine build is needed.
#[path = "../vendor/rustdesk/src/server/connection/x11_scroll.rs"]
mod x11_scroll;

#[path = "../vendor/rustdesk/src/server/rdp_input/scroll.rs"]
mod portal_scroll;

#[test]
fn kde_wheel_notches_and_touchpad_pixels_keep_their_units() {
    // The input service has already converted the controller's sign convention.
    assert_eq!(portal_scroll::axis(0, -1, false, true), (0., 10.));
    assert_eq!(portal_scroll::axis(-1, 2, false, true), (-10., -20.));
    assert_eq!(portal_scroll::axis(-3, -17, true, true), (-3., 17.));
    assert_eq!(portal_scroll::axis(-3, -17, true, false), (-3., -17.));
}

#[test]
fn x11_switch_discards_both_axes_without_losing_new_motion() {
    let now = std::time::Instant::now();
    let later = now + std::time::Duration::from_millis(120);
    for modifiers in [&[][..], &[1, 2][..]] {
        let mut scroll = x11_scroll::Scroll::<u8>::default();
        assert_eq!(scroll.steps(-39, 39, modifiers, now), (0, 0));
        scroll.reset();
        assert_eq!(scroll.steps(-1, 1, modifiers, later), (0, 0));
        assert_eq!(scroll.steps(-39, 39, modifiers, later), (-1, 1));
    }
}

#[test]
fn x11_scroll_conserves_small_deltas_in_both_directions() {
    let mut scroll = x11_scroll::Scroll::<u8>::default();
    let now = std::time::Instant::now();
    let mut total = (0, 0);
    for _ in 0..40 {
        let (x, y) = scroll.steps(-3, 7, &[], now);
        total.0 += x;
        total.1 += y;
    }
    assert_eq!(total, (-3, 7));
    assert_eq!(scroll.steps(13, -19, &[], now), (0, 0));
    assert_eq!(scroll.steps(-13, 19, &[], now), (0, 0));
    assert_eq!(scroll.steps(39, -39, &[], now), (0, 0));
}

mod input {
    pub const MOUSE_BUTTON_LEFT: i32 = 1;
    pub const MOUSE_BUTTON_RIGHT: i32 = 2;
    pub const MOUSE_BUTTON_WHEEL: i32 = 4;
    pub const MOUSE_BUTTON_BACK: i32 = 8;
    pub const MOUSE_BUTTON_FORWARD: i32 = 16;
}

mod server {
    use super::input::*;
    use std::sync::Mutex;

    #[derive(Debug, PartialEq)]
    enum MouseButton {
        Left,
        Right,
        Middle,
        Back,
        Forward,
    }
    struct Enigo(Vec<(MouseButton, bool)>);
    static ENIGO: Mutex<Enigo> = Mutex::new(Enigo(Vec::new()));
    trait MouseControllable {
        fn mouse_down(&mut self, button: MouseButton) -> Result<(), ()>;
        fn mouse_up(&mut self, button: MouseButton);
    }
    impl MouseControllable for Enigo {
        fn mouse_down(&mut self, button: MouseButton) -> Result<(), ()> {
            if button == MouseButton::Forward {
                return Err(());
            }
            self.0.push((button, true));
            Ok(())
        }
        fn mouse_up(&mut self, button: MouseButton) {
            self.0.push((button, false));
        }
    }
    mod linux_buttons {
        include!("../vendor/rustdesk/src/server/input_service/linux_buttons.rs");
    }

    #[test]
    fn disconnect_releases_only_the_last_holder() {
        use linux_buttons::{release_mouse_buttons, update};
        use MouseButton::*;
        {
            let mut en = ENIGO.lock().unwrap();
            update(&mut en, 1, MOUSE_BUTTON_LEFT, true);
            update(&mut en, 1, MOUSE_BUTTON_LEFT, true);
            update(&mut en, 1, MOUSE_BUTTON_RIGHT, true);
            update(&mut en, 1, MOUSE_BUTTON_FORWARD, true); // failed injection
            update(&mut en, 2, MOUSE_BUTTON_LEFT, true);
            update(&mut en, 2, MOUSE_BUTTON_RIGHT, false); // unrelated release
            update(&mut en, 2, MOUSE_BUTTON_BACK, true);
            update(&mut en, 2, MOUSE_BUTTON_BACK, false);
        }
        release_mouse_buttons(1);
        release_mouse_buttons(1);
        let events = std::mem::take(&mut ENIGO.lock().unwrap().0);
        assert_eq!(
            events,
            [
                (Left, true),
                (Right, true),
                (Back, true),
                (Back, false),
                (Right, false)
            ]
        );
        release_mouse_buttons(2);
        assert_eq!(ENIGO.lock().unwrap().0, [(Left, false)]);
    }
}
