#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
build="$root/.build/headless-macos"
out="${MEETDESK_HEADLESS_DIR:-$root/bin/macos-headless}"
dist="${MEETDESK_DIST_DIR:-$root/dist}"
cli="${MEETDESK_HEADLESS_BIN:-}"
engine="${MEETDESK_NATIVE_BIN:-}"
cd "$root"

if [[ -z "$cli" ]]; then
    cargo build --locked --release --no-default-features --features headless \
        --bin meetdesk-headless --target-dir "$build/core"
    cli="$build/core/release/meetdesk-headless"
fi
if [[ -z "$engine" ]]; then
    staged="$(tools/build-meetdesk.sh client prepare)"
    native_build=(cargo rustc --locked --release --features inline
        --bin meetdesk-native --target-dir "$build/native")
    # Some Homebrew libaom archives reference libvmaf. Check the actual
    # archive so a standalone vcpkg build does not pull in Homebrew libraries.
    if command -v pkg-config >/dev/null && pkg-config --print-requires aom 2>/dev/null | grep -q '^libvmaf'; then
        aom="$(pkg-config --variable=libdir aom)/libaom.a"
        triplet="$(uname -m | sed 's/^x86_64$/x64/')-osx"
        installed="${VCPKG_INSTALLED_ROOT:-${VCPKG_ROOT:-}/installed}"
        if [[ -z "${VCPKG_ROOT:-}" || "$installed/$triplet/lib/libaom.a" -ef "$aom" ]]; then
            native_build+=(-- -L "native=$(pkg-config --variable=libdir libvmaf)" -l vmaf)
        fi
    fi
    (cd "$staged" && "${native_build[@]}")
    engine="$build/native/release/meetdesk-native"
fi

arch="$(lipo -archs "$cli")"
if [[ "$(lipo -archs "$engine")" != "$arch" ]]; then
    echo "Headless client and native engine architectures must match." >&2
    exit 1
fi
version="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)"
mkdir -p "$build" "$out" "$dist"
stage="$(mktemp -d "$build/stage.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
package="$stage/macos-headless"
mkdir "$package"
install -m 755 "$cli" "$package/meetdesk-headless"
install -m 755 "$engine" "$package/meetdesk-native"
install -m 755 macos/service.sh "$package/"
install -m 644 macos/com.meetdesk.headless.plist README.md LICENSE THIRD_PARTY_NOTICES.md "$package/"
install -m 644 vendor/rustdesk/LICENCE "$package/RustDesk-LICENCE.txt"

# Carry non-system libraries (e.g. Homebrew libvmaf) beside the daemon,
# where dyld can find them without a login shell or a developer's PATH.
bundle_libraries() {
    local target="$1" dep base
    while IFS= read -r dep; do
        case "$dep" in
            /usr/lib/*|/System/Library/*|@loader_path/*|@executable_path/*) continue ;;
        esac
        if [[ ! -f "$dep" || "$dep" != *.dylib ]]; then
            echo "Cannot package dependency $dep of $target" >&2
            exit 1
        fi
        base="${dep##*/}"
        if [[ ! -f "$package/$base" ]]; then
            install -m 755 "$dep" "$package/$base"
            install_name_tool -id "@loader_path/$base" "$package/$base"
            bundle_libraries "$package/$base"
        fi
        install_name_tool -change "$dep" "@loader_path/$base" "$target"
    done < <(otool -L "$target" | sed -n 's/^[[:space:]]*\(.*\) (compatibility version.*/\1/p')
}
bundle_libraries "$package/meetdesk-headless"
bundle_libraries "$package/meetdesk-native"

identity="${MACOS_CODESIGN_IDENTITY:--}"
sign=(--force --sign "$identity")
if [[ "$identity" != "-" ]]; then sign+=(--options runtime --timestamp); fi
shopt -s nullglob
for binary in "$package"/*.dylib "$package/meetdesk-headless" "$package/meetdesk-native"; do
    codesign "${sign[@]}" "$binary"
    codesign --verify --strict "$binary"
done

archive="$dist/MeetDesk-Headless-$version-macos-${arch// /-}.tar.gz"
COPYFILE_DISABLE=1 tar -czf "$archive" -C "$stage" macos-headless
ditto "$package" "$out"
printf 'Headless client: %s/meetdesk-headless\nArchive: %s\n' "$out" "$archive"
