#!/usr/bin/env bash
# Exercise an installed or unpacked dual-engine build without a real account.
set -euo pipefail
tests="$(cd "$(dirname "$0")" && pwd)"
desktop="$(cd "${1:-$tests/../bin/linux}" && pwd)"
for program in meetdesk meetdesk-core meetdesk-native streaming/moonlight/moonlight streaming/sunshine/bin/sunshine; do
    binary="$desktop/$program"
    [[ -x "$binary" ]] || { echo "Missing executable: $binary" >&2; exit 1; }
    libraries="$(LC_ALL=C ldd "$binary")"
    if grep -F 'not found' <<<"$libraries"; then
        echo "Missing runtime libraries for $program" >&2
        exit 1
    fi
done

# Keep the login window and X11 capture away from the developer's desktop.
work="$(mktemp -d)"
cleanup() {
    # The private D-Bus session can start xdg-document-portal. Its FUSE
    # mount can outlive dbus-run-session briefly. Never descend into it.
    for attempt in {1..50}; do
        if ! mountpoint -q "$work/doc"; then
            rm -rf --one-file-system -- "$work"
            return
        fi
        sleep 0.1
    done
    echo "Document portal still mounted in $work" >&2
    return 1
}
trap cleanup EXIT
# Sunshine queries the compositor's DMA-BUF formats before opening a portal
# stream. Preserve the socket path only for the denied-portal test.
compositor="${WAYLAND_DISPLAY:-wayland-0}"
if [[ "$compositor" != /* ]]; then
    compositor="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/$compositor"
fi
export HOME="$work" XDG_CONFIG_HOME="$work/config" XDG_DATA_HOME="$work/data"
export XDG_RUNTIME_DIR="$work" XDG_SESSION_TYPE=x11 QT_QPA_PLATFORM=xcb
unset WAYLAND_DISPLAY RUSTDESK_FORCED_DISPLAY_SERVER MEETDESK_PORTAL
xvfb-run -a -s "-screen 0 1280x720x24 -nolisten tcp" dbus-run-session -- \
    bash -eu -c '
        python3 "$2/x11_input.py"
        "$1/meetdesk" >"$HOME/frontend.log" 2>&1 &
        ui=$!
        trap "kill $ui 2>/dev/null || true" EXIT
        for attempt in {1..50}; do
            if ! kill -0 "$ui" 2>/dev/null; then
                cat "$HOME/frontend.log" >&2
                exit 1
            fi
            # The core creates its local device key on startup.
            if [[ -s "$XDG_CONFIG_HOME/MeetDesk/device-key" ]]; then
                python3 "$2/managed_streaming.py" "$1/streaming/sunshine/bin/sunshine" --display screen
                if [[ -S "$3" ]]; then
                    WAYLAND_DISPLAY="$3" XDG_SESSION_TYPE=wayland \
                        python3 "$2/linux_portal.py" "$1/streaming/sunshine/bin/sunshine"
                else
                    echo "Skipping denied-portal test (no Wayland compositor)"
                fi
                kill -0 "$ui"
                exit 0
            fi
            sleep 0.1
        done
        cat "$HOME/frontend.log" >&2
        echo "The Qt frontend did not start the account core" >&2
        exit 1
    ' linux-desktop-test "$desktop" "$tests" "$compositor"
