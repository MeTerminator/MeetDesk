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

/// A seatless graphical host can identify only its own unprivileged account.
pub(super) fn file_user_allowed(uid: u32, euid: u32, shell: &std::path::Path, graphical: bool) -> bool {
    graphical && uid != 0 && uid == euid && shell.is_absolute()
        && !matches!(shell.file_name().and_then(|s| s.to_str()), None | Some("false" | "nologin"))
}

#[cfg(test)]
mod tests {
    #[test]
    fn file_user_requires_a_regular_graphical_account() {
        let check = |uid, euid, shell: &str, desktop| {
            super::file_user_allowed(uid, euid, std::path::Path::new(shell), desktop)
        };
        assert!(check(1000, 1000, "/bin/bash", true));
        assert!(!check(1000, 1000, "/bin/bash", false));
        assert!(!check(0, 0, "/bin/bash", true));
        assert!(!check(1000, 0, "/bin/bash", true));
        assert!(!check(1000, 1001, "/bin/bash", true));
        assert!(!check(1000, 1000, "/usr/sbin/nologin", true));
        assert!(!check(1000, 1000, "/bin/false", true));
        assert!(!check(1000, 1000, "", true));
    }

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
