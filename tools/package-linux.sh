#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
from="${MEETDESK_DESKTOP_DIR:-$root/bin/linux}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
pkg="$stage/package"
version="$(sed -n 's/^version = "\([^"]*\)"$/\1/p' "$root/Cargo.toml" | head -1)"
case "${1:-}" in
    --tar) arch="$(uname -m)" ;;
    "") arch="$(dpkg --print-architecture)" ;;
    *) echo "Usage: bash tools/package-linux.sh [--tar]" >&2; exit 2 ;;
esac
mkdir -p "$pkg/opt/meetdesk" "$pkg/usr/bin" "$pkg/usr/share/applications" "$pkg/DEBIAN" "$stage/debian" "$root/dist"
for app in meetdesk meetdesk-core meetdesk-native; do
    install -m755 "$from/$app" "$pkg/opt/meetdesk/$app"
done
executables=("$pkg"/opt/meetdesk/meetdesk*)
if [[ -d "$from/streaming" ]]; then
    stream="$pkg/opt/meetdesk/streaming"
    for binary in moonlight/moonlight sunshine/bin/sunshine; do
        install -Dsm755 "$from/streaming/$binary" "$stream/$binary"
        executables+=("$stream/$binary")
    done
    cp -a "$from/streaming/sunshine/assets" "$stream/sunshine/"
    find "$stream/sunshine/assets" -type f -exec chmod 644 {} +
fi
if [[ "${1:-}" == --tar ]]; then
    install -m644 "$root/LICENSE" "$root/THIRD_PARTY_NOTICES.md" "$pkg/opt/meetdesk/"
    tar -C "$pkg/opt" -czf "$root/dist/MeetDesk-${version}-linux-${arch}.tar.gz" meetdesk
    exit 0
fi
ln -s /opt/meetdesk/meetdesk "$pkg/usr/bin/meetdesk"
install -Dm644 "$root/LICENSE" "$pkg/usr/share/doc/meetdesk/copyright"
install -m644 "$root/THIRD_PARTY_NOTICES.md" "$pkg/usr/share/doc/meetdesk/"
cat > "$pkg/usr/share/applications/com.meetdesk.client.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=MeetDesk
Exec=/opt/meetdesk/meetdesk
Terminal=false
Categories=Network;RemoteAccess;
DESKTOP
cd "$stage"
printf 'Source: meetdesk\nSection: net\nPriority: optional\nMaintainer: MeetDesk contributors\n\nPackage: meetdesk\nArchitecture: any\nDescription: MeetDesk remote desktop\n' > debian/control
depends="$(dpkg-shlibdeps -O --ignore-missing-info "${executables[@]}" | sed -n 's/^shlibs:Depends=//p')"
cat > "$pkg/DEBIAN/control" <<CONTROL
Package: meetdesk
Version: $version
Architecture: $arch
Maintainer: MeetDesk contributors
Depends: $depends, qt6-qpa-plugins, libxdo3, libxrandr2, xdg-desktop-portal, gstreamer1.0-pipewire, gstreamer1.0-plugins-base
Recommends: qt6-wayland, gstreamer1.0-plugins-ugly, gnome-keyring | kwalletmanager, fonts-noto-cjk
Suggests: xdg-desktop-portal-gnome | xdg-desktop-portal-kde
Description: MeetDesk self-hosted remote desktop client and host
CONTROL
dpkg-deb --build --root-owner-group "$pkg" "$root/dist/MeetDesk-${version}-${arch}.deb"
