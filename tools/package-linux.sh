#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
from="${MEETDESK_DESKTOP_DIR:-$root/bin/linux}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
pkg="$stage/package"
version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' "$root/Cargo.toml" | head -1)"
arch="$(dpkg --print-architecture)"
case "${1:-desktop}" in
headless)
    from="${MEETDESK_HEADLESS_DIR:-$root/bin/linux-headless}"
    name=meetdesk-headless
    title=MeetDesk-Headless
    description="MeetDesk headless file transfer, terminal and port forwarding host"
    extra="systemd, libpam-systemd, dbus-user-session, ca-certificates"
    recommends=""
    install -Dm644 "$root/linux/meetdesk-headless.service" "$pkg/usr/lib/systemd/user/meetdesk-headless.service"
    apps=(meetdesk-headless meetdesk-native)
    ;;
desktop)
    name=meetdesk
    title=MeetDesk
    description="MeetDesk self-hosted remote desktop client and host"
    extra="qt6-qpa-plugins, x11-xserver-utils, xdg-desktop-portal, libei1 (>= 1.1), gstreamer1.0-pipewire, gstreamer1.0-plugins-base, gstreamer1.0-plugins-good"
    recommends="qt6-wayland, gstreamer1.0-plugins-ugly, gnome-keyring | kwalletmanager, fonts-noto-cjk"
    apps=(meetdesk meetdesk-core meetdesk-native)
    mkdir -p "$pkg/usr/share/applications"
    cat > "$pkg/usr/share/applications/com.meetdesk.client.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=MeetDesk
Exec=/opt/meetdesk/meetdesk
Terminal=false
Categories=Network;RemoteAccess;
DESKTOP
    ;;
*) echo "Usage: $0 [desktop|headless]" >&2; exit 2 ;;
esac
mkdir -p "$pkg/opt/$name" "$pkg/usr/bin" "$pkg/DEBIAN" "$stage/debian" "$root/dist"
for app in "${apps[@]}"; do
    install -m755 "$from/$app" "$pkg/opt/$name/$app"
done
ln -s "/opt/$name/$name" "$pkg/usr/bin/$name"
install -Dm644 "$root/LICENSE" "$pkg/usr/share/doc/$name/copyright"
install -m644 "$root/THIRD_PARTY_NOTICES.md" "$pkg/usr/share/doc/$name/"
cd "$stage"
printf 'Source: meetdesk\nSection: net\nPriority: optional\nMaintainer: MeetDesk contributors\n\nPackage: meetdesk\nArchitecture: any\nDescription: MeetDesk remote desktop\n' > debian/control
depends="$(dpkg-shlibdeps -O --ignore-missing-info "$pkg/opt/$name/"* | sed -n 's/^shlibs:Depends=//p')"
cat > "$pkg/DEBIAN/control" <<CONTROL
Package: $name
Version: $version
Architecture: $arch
Maintainer: MeetDesk contributors
Depends: $depends, $extra
Description: $description
CONTROL
if [[ -n "$recommends" ]]; then echo "Recommends: $recommends" >> "$pkg/DEBIAN/control"; fi
dpkg-deb --build --root-owner-group "$pkg" "$root/dist/${title}-${version}-${arch}.deb"
