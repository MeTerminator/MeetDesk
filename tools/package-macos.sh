#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
version="$(sed -n 's/^version = "\(.*\)"/\1/p' "$root/Cargo.toml" | head -n 1)"
version="${version:-0.0.0}"

desktop_app="${MEETDESK_DESKTOP_APP:-$root/bin/desktop/MeetDesk.app}"
meetdesk_bin="$desktop_app/Contents/MacOS/MeetDesk"
core_bin="$desktop_app/Contents/MacOS/meetdesk-core"
native_bin="${MEETDESK_NATIVE_BIN:-$root/bin/meetdesk-native}"
icon_png="${MEETDESK_ICON_PNG:-}"
sign_identity="${MACOS_CODESIGN_IDENTITY:--}"
out_dir="${MEETDESK_DIST_DIR:-$root/dist}"
streaming_dir="${MEETDESK_STREAMING_DIR:-$root/bin/streaming}"

for required in "$meetdesk_bin" "$core_bin" "$native_bin" "$desktop_app/Contents/PlugIns/platforms/libqcocoa.dylib" \
    "$streaming_dir/Moonlight.app/Contents/MacOS/Moonlight" \
    "$streaming_dir/Sunshine.app/Contents/MacOS/Sunshine"; do
    if [[ ! -f "$required" ]]; then
        echo "Missing required client artifact: $required (see the build instructions in README.md)" >&2
        exit 1
    fi
done

arch="$(lipo -archs "$meetdesk_bin" | tr ' ' '-')"
minimum_macos="$(
    {
        for executable in "$meetdesk_bin" "$core_bin" "$native_bin"; do
            xcrun vtool -show-build "$executable"
        done
        for framework in "$desktop_app/Contents/Frameworks"/*.framework; do
            name="${framework##*/}"
            xcrun vtool -show-build "$framework/${name%.framework}"
        done
    } | awk '/minos/ {print $2}' | sort -t . -k1,1n -k2,2n -k3,3n | tail -n 1
)"
minimum_macos="${minimum_macos:-12.0}"
for executable in "$core_bin" "$native_bin"; do
    if [[ "$(lipo -archs "$executable" | tr ' ' '-')" != "$arch" ]]; then
        echo "Architecture mismatch: $executable" >&2
        exit 1
    fi
done
app_name="MeetDesk.app"
app_dir="$out_dir/$app_name"
contents_dir="$app_dir/Contents"
macos_dir="$contents_dir/MacOS"
frameworks_dir="$contents_dir/Frameworks"
resources_dir="$contents_dir/Resources"
helpers_dir="$contents_dir/Helpers"

if [[ "$desktop_app" -ef "$app_dir" ]]; then
    echo "Choose a distribution directory separate from the Qt build artifacts." >&2
    exit 1
fi
rm -rf "$app_dir"
ditto "$desktop_app" "$app_dir"
mkdir -p "$macos_dir" "$frameworks_dir" "$resources_dir" "$helpers_dir"
if [[ -n "${MEETDESK_DEFAULT_SERVER:-}" ]]; then
    printf '%s\n' "$MEETDESK_DEFAULT_SERVER" > "$resources_dir/server-url"
fi

for name in Moonlight Sunshine; do
    helper="$helpers_dir/$name.app"
    ditto "$streaming_dir/$name.app" "$helper"
    chmod u+w "$helper/Contents/Info.plist"
    plutil -replace LSUIElement -bool YES "$helper/Contents/Info.plist"
done
cp "$root/vendor/moonlight-qt/LICENSE" "$resources_dir/Moonlight-LICENSE.txt"
cp "$root/vendor/sunshine/LICENSE" "$resources_dir/Sunshine-LICENSE.txt"
cp "$root/vendor/sunshine/NOTICE" "$resources_dir/Sunshine-NOTICE.txt"

cp -f "$native_bin" "$macos_dir/meetdesk-native"
chmod 755 "$macos_dir/MeetDesk" "$macos_dir/meetdesk-core" "$macos_dir/meetdesk-native"

# Bundle any non-system dynamic libraries referenced by the executables.
bundle_dylibs() {
    local target="$1"
    local dep base copied
    while IFS= read -r dep; do
        [[ -z "$dep" ]] && continue
        case "$dep" in
            /System/Library/*|/usr/lib/*|@rpath/*|@executable_path/*|@loader_path/*)
                continue
                ;;
        esac
        if [[ ! -f "$dep" ]]; then
            echo "Warning: referenced dylib not found: $dep" >&2
            continue
        fi
        base="$(basename "$dep")"
        copied="$frameworks_dir/$base"
        if [[ ! -f "$copied" ]]; then
            cp -L "$dep" "$copied"
            chmod 755 "$copied"
            install_name_tool -id "@executable_path/../Frameworks/$base" "$copied"
            bundle_dylibs "$copied"
        fi
        install_name_tool -change "$dep" "@executable_path/../Frameworks/$base" "$target"
    done < <(otool -L "$target" | tail -n +2 | awk '{print $1}')
}

bundle_dylibs "$macos_dir/MeetDesk"
bundle_dylibs "$macos_dir/meetdesk-core"
bundle_dylibs "$macos_dir/meetdesk-native"

# An explicit packaging override replaces the icon already in the Qt bundle.
if [[ -f "$icon_png" ]]; then
    tmp_iconset="$(mktemp -d "${TMPDIR:-/tmp}/meetdesk-icon.XXXXXX")/MeetDesk.iconset"
    mkdir -p "$tmp_iconset"
    for size in 16 32 128 256 512; do
        sips -z "$size" "$size" "$icon_png" --out "$tmp_iconset/icon_${size}x${size}.png" >/dev/null
        size2=$((size * 2))
        sips -z "$size2" "$size2" "$icon_png" --out "$tmp_iconset/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$tmp_iconset" -o "$resources_dir/MeetDesk.icns"
    rm -rf "$(dirname "$tmp_iconset")"
fi

chmod u+w "$contents_dir/Info.plist"
cat > "$contents_dir/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>MeetDesk</string>
    <key>CFBundleExecutable</key>
    <string>MeetDesk</string>
    <key>CFBundleIconFile</key>
    <string>MeetDesk</string>
    <key>CFBundleIdentifier</key>
    <string>com.meetdesk.client</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MeetDesk</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${version}</string>
    <key>CFBundleVersion</key>
    <string>${version}</string>
    <key>LSMinimumSystemVersion</key>
    <string>${minimum_macos}</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>MeetDesk 需要访问本地网络以发现并连接远程桌面服务。</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>MeetDesk 需要屏幕录制权限以在被控端共享桌面画面。</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>MeetDesk 需要音频权限以在远程桌面会话中传输声音。</string>
</dict>
</plist>
PLIST

# Code sign inside-out so all nested binaries and dylibs have valid signatures.
sign_args=(--force --sign "$sign_identity")
if [[ "$sign_identity" != "-" ]]; then
    sign_args+=(--options runtime --timestamp)
fi

shopt -s nullglob
for dylib in "$frameworks_dir"/*.dylib "$macos_dir"/*.dylib; do
    codesign "${sign_args[@]}" "$dylib"
done
shopt -u nullglob

for helper in "$helpers_dir/Moonlight.app" "$helpers_dir/Sunshine.app"; do
    codesign --deep "${sign_args[@]}" "$helper"
done
codesign "${sign_args[@]}" "$macos_dir/meetdesk-core"
codesign "${sign_args[@]}" "$macos_dir/meetdesk-native"
codesign "${sign_args[@]}" "$macos_dir/MeetDesk"
for plugin in "$contents_dir"/PlugIns/*/*.dylib; do
    [[ ! -f "$plugin" ]] || codesign "${sign_args[@]}" "$plugin"
done
for framework in "$frameworks_dir"/*.framework; do
    [[ ! -d "$framework" ]] || codesign "${sign_args[@]}" "$framework"
done
codesign "${sign_args[@]}" "$app_dir"
codesign --verify --deep --strict --verbose=2 "$app_dir"

# Build DMG image with Applications symlink.
dmg_path="$out_dir/MeetDesk-${version}-macos-${arch}.dmg"
dmg_stage="$(mktemp -d "${TMPDIR:-/tmp}/meetdesk-dmg.XXXXXX")"
trap 'rm -rf "$dmg_stage"' EXIT

cp -R "$app_dir" "$dmg_stage/$app_name"
ln -s /Applications "$dmg_stage/Applications"

rm -f "$dmg_path"
hdiutil create \
    -volname "MeetDesk ${version}" \
    -srcfolder "$dmg_stage" \
    -ov \
    -format UDZO \
    "$dmg_path" >/dev/null

if [[ "$sign_identity" != "-" ]]; then
    codesign --force --sign "$sign_identity" --timestamp "$dmg_path"
fi

echo "App bundle: $app_dir"
echo "DMG image:  $dmg_path"
