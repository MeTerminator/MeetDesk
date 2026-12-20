#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
build="${MEETDESK_LINUX_BUILD_DIR:-$root/.build/desktop-linux/$(uname -m)}"
out="${MEETDESK_DESKTOP_DIR:-$root/bin/linux}"
case "${1:-desktop}" in
desktop)
    cmake -S desktop/qt -B "$build/qt" -DCMAKE_BUILD_TYPE=Release
    cmake --build "$build/qt" --parallel
    cmake --install "$build/qt" --prefix "$out"
    cargo build --locked --release --bin meetdesk --target-dir "$build/core"
    install -m755 "$build/core/release/meetdesk" "$out/meetdesk-core"
    app=meetdesk
    ;;
headless)
    out="${MEETDESK_HEADLESS_DIR:-$root/bin/linux-headless}"
    mkdir -p "$out"
    cargo build --locked --release --no-default-features --features headless --bin meetdesk-headless --target-dir "$build/core"
    install -m755 "$build/core/release/meetdesk-headless" "$out/meetdesk-headless"
    app=meetdesk-headless
    ;;
*) echo "Usage: $0 [desktop|headless]" >&2; exit 2 ;;
esac
engine="${MEETDESK_NATIVE_BIN:-}"
if [[ -z "$engine" ]]; then
    staged="$(tools/build-meetdesk.sh client prepare)"
    features=inline
    if [[ -z "${VCPKG_ROOT:-}" ]]; then
        features+=,linux-pkg-config
        # Debian ships libyuv headers and the linker name without a .pc file.
        if ! pkg-config --exists libyuv && [[ -f /usr/include/libyuv.h ]]; then
            mkdir -p "$build/pkgconfig"
            cat > "$build/pkgconfig/libyuv.pc" <<'PC'
Name: libyuv
Description: system libyuv
Version: 1
Libs: -lyuv
Cflags: -I/usr/include
PC
            export PKG_CONFIG_PATH="$build/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
        fi
    fi
    cargo build --locked --release --manifest-path "$staged/Cargo.toml" --features "$features" --bin meetdesk-native --target-dir "$build/native"
    engine="$build/native/release/meetdesk-native"
fi
install -m755 "$engine" "$out/meetdesk-native"
printf 'Run %s/%s\n' "$out" "$app"
