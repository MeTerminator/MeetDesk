#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

here="$(cd "$(dirname "$0")" && pwd -P)"
label=com.meetdesk.headless
destination=/Library/MeetDeskHeadless
plist="/Library/LaunchDaemons/$label.plist"
log=/var/log/meetdesk-headless.log

usage() {
    echo 'Usage: service.sh {install USER|plist USER|start|stop|uninstall}' >&2
    exit 2
}

stop_service() {
    if launchctl print "system/$label" >/dev/null 2>&1; then
        launchctl bootout "system/$label"
    fi
}

start_service() {
    launchctl enable "system/$label"
    launchctl bootstrap system "$plist"
    echo "Check status with sudo launchctl print system/$label"
}

# Resolve the local account and its shell before loading the system job.
# plutil encodes paths as property list values, including spaces and XML metacharacters.
prepare_plist() {
    [[ "$1" != -* ]] || usage
    user="$(id -un "$1")"
    if [[ "$(id -u "$user")" == 0 ]]; then
        echo "Choose a non-root local user." >&2
        exit 1
    fi
    home="$(dscl . -read "/Users/$user" NFSHomeDirectory | sed -n 's/^NFSHomeDirectory: //p')"
    shell="$(dscl . -read "/Users/$user" UserShell | sed -n 's/^UserShell: //p')"
    [[ "$home" == /* && -d "$home" && "$shell" == /* && -x "$shell" ]] || {
        echo "Missing home directory or shell for $user." >&2
        exit 1
    }
    tmp="$(mktemp -d /private/tmp/meetdesk-headless.XXXXXXXX)"
    trap 'rm -rf "$tmp"' EXIT
    prepared="$tmp/$label.plist"
    cp "$here/$label.plist" "$prepared"
    for key in UserName EnvironmentVariables.USER EnvironmentVariables.LOGNAME; do
        plutil -replace "$key" -string "$user" "$prepared"
    done
    plutil -replace EnvironmentVariables.HOME -string "$home" "$prepared"
    plutil -replace EnvironmentVariables.SHELL -string "$shell" "$prepared"
    plutil -replace WorkingDirectory -string "$home" "$prepared"
    plutil -lint -s "$prepared"
}

case "${1:-}" in
    plist) [[ $# == 2 ]] || usage; prepare_plist "$2"; cat "$prepared"; exit ;;
    install) [[ $# == 2 ]] || usage ;;
    start|stop|uninstall) [[ $# == 1 ]] || usage ;;
    *) usage ;;
esac
if [[ $EUID != 0 ]]; then
    echo "Use sudo to manage the system LaunchDaemon." >&2
    exit 1
fi
if [[ -L "$destination" || -L "$plist" ]]; then
    echo "Refusing to replace a symlink at the service installation path." >&2
    exit 1
fi
shopt -s nullglob
case "$1" in
    install)
        prepare_plist "$2"
        if [[ ! -f "$home/.config/meetdesk-headless/login.json" ]]; then
            echo "Run meetdesk-headless login as $user before installing." >&2
            exit 1
        fi
        binaries=("$here/meetdesk-headless" "$here/meetdesk-native" "$here"/*.dylib)
        for binary in "${binaries[@]}"; do
            codesign --verify --strict "$binary"
        done
        # The unprivileged daemon cannot create a file under /var/log.
        if [[ -L "$log" || ( -e "$log" && ! -f "$log" ) ]]; then
            echo "Invalid log file at $log" >&2
            exit 1
        fi
        stop_service
        touch "$log"
        chmod 600 "$log"
        chown "$user":wheel "$log"
        if [[ "$here" != "$destination" ]]; then
            install -d -o root -g wheel -m 755 "$destination"
            install -o root -g wheel -m 755 "${binaries[@]}" "$here/service.sh" "$destination/"
            install -o root -g wheel -m 644 "$here/$label.plist" "$here/LICENSE" "$here/THIRD_PARTY_NOTICES.md" "$destination/"
        fi
        install -o root -g wheel -m 644 "$prepared" "$plist"
        start_service
        ;;
    start) start_service ;;
    stop) stop_service ;;
    uninstall)
        stop_service
        rm -f "$plist" "$destination/meetdesk-headless" "$destination/meetdesk-native" \
            "$destination/service.sh" "$destination/$label.plist" "$destination"/*.dylib \
            "$destination/LICENSE" "$destination/THIRD_PARTY_NOTICES.md"
        if [[ -d "$destination" ]]; then rmdir "$destination"; fi
        echo "Service removed. The user's login and device identity are preserved."
        ;;
esac
