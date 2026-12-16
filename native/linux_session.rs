/// Select the desktop for both capture and input. A Wayland client can use
/// the default wayland-0 socket without setting WAYLAND_DISPLAY.
pub(super) fn display_server(
    session: Option<&str>,
    x_display: bool,
    wayland_display: bool,
) -> Option<&'static str> {
    match (session, x_display, wayland_display) {
        (Some("x11"), true, _) => Some("x11"),
        (Some("wayland"), _, _) | (_, _, true) => Some("wayland"),
        (_, true, _) => Some("x11"),
        _ => None, // Keep the engine's logind fallback.
    }
}

#[cfg(test)]
mod tests {
    use super::display_server;

    #[test]
    fn xwayland_does_not_select_x11_capture() {
        assert_eq!(display_server(Some("wayland"), true, true), Some("wayland"));
        assert_eq!(
            display_server(Some("wayland"), true, false),
            Some("wayland")
        );
        assert_eq!(display_server(None, true, true), Some("wayland"));
        assert_eq!(display_server(None, false, true), Some("wayland"));
    }

    #[test]
    fn nested_x_and_logind_fallback() {
        assert_eq!(display_server(Some("x11"), true, true), Some("x11"));
        assert_eq!(display_server(None, true, false), Some("x11"));
        assert_eq!(display_server(Some("tty"), false, false), None);
    }
}
