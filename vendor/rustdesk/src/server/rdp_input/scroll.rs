// Inputs use Enigo's left/up-negative convention. KWin's continuous portal
// reverses the vertical axis and maps ten units to one 120-unit Qt notch.
pub(super) fn axis(x: i32, y: i32, trackpad: bool, kde: bool) -> (f64, f64) {
    let scale = if kde && !trackpad { 10.0 } else { 1.0 };
    let dx = f64::from(x) * scale;
    let dy = f64::from(y) * scale;
    (dx, if kde { -dy } else { dy })
}
