use std::time::{Duration, Instant};

// XTest can only click wheel buttons. Keep fractional motion local to this
// connection, never shared with another controller or a reconnected session.
#[derive(Default)]
pub(super) struct Scroll<M> {
    remainder: (i32, i32),
    modifiers: Vec<M>,
    last: Option<Instant>,
}

impl<M: Clone + PartialEq> Scroll<M> {
    pub(super) fn reset(&mut self) {
        self.remainder = (0, 0);
        self.modifiers.clear();
        self.last = None;
    }

    pub(super) fn steps(&mut self, x: i32, y: i32, modifiers: &[M], now: Instant) -> (i32, i32) {
        if self.modifiers != modifiers
            || self.last.is_some_and(|t| now.duration_since(t) >= Duration::from_millis(400))
        {
            self.reset();
            self.modifiers.extend_from_slice(modifiers);
        }
        self.last = Some(now);
        fn axis(rest: &mut i32, delta: i32) -> i32 {
            // Approximate three lines per notch. Bound the number of synchronous
            // X11 button clicks so a large momentum sample cannot stall input.
            const PIXELS: i32 = 40;
            let total = delta.saturating_add(*rest);
            *rest = total % PIXELS;
            (total / PIXELS).clamp(-8, 8)
        }
        (axis(&mut self.remainder.0, x), axis(&mut self.remainder.1, y))
    }
}

#[test]
fn fractional_steps_are_per_gesture_and_connection() {
    let now = Instant::now();
    let mut scroll = Scroll::<u8>::default();
    assert_eq!(scroll.steps(8, -17, &[], now), (0, 0));
    assert_eq!(scroll.steps(32, -23, &[], now), (1, -1));
    assert_eq!(scroll.steps(0, 39, &[], now), (0, 0));
    assert_eq!(scroll.steps(0, 1, &[1], now), (0, 0));
    let later = now + Duration::from_millis(500);
    assert_eq!(scroll.steps(0, 39, &[1], later), (0, 0));
    let mut other = Scroll::default();
    assert_eq!(other.steps(0, 1, &[1], later), (0, 0));
    assert_eq!(scroll.steps(0, 1, &[1], later), (0, 1));
    assert_eq!(scroll.steps(i32::MAX, i32::MIN, &[], later), (8, -8));
}
