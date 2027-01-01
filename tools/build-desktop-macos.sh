#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out_dir="${MEETDESK_DESKTOP_DIR:-$root/bin/desktop}"
build_dir="$root/.build/desktop-macos"
qt_args=()
if [[ -n "${QT_DIR:-}" ]]; then
    qt_args+=("-DCMAKE_PREFIX_PATH=$QT_DIR")
fi

cd "$root"
cmake -S desktop/qt -B "$build_dir/qt" -DCMAKE_BUILD_TYPE=Release ${qt_args[@]+"${qt_args[@]}"}
cmake --build "$build_dir/qt" --config Release --parallel
cargo build --locked --release --bin meetdesk --target-dir "$build_dir/rust"
cmake --install "$build_dir/qt" --config Release --prefix "$out_dir"
install -m 755 "$build_dir/rust/release/meetdesk" "$out_dir/MeetDesk.app/Contents/MacOS/meetdesk-core"
# x86_64 Rust binaries do not receive an implicit ad hoc signature.
codesign --force --sign - "$out_dir/MeetDesk.app/Contents/MacOS/meetdesk-core"
codesign --force --sign - "$out_dir/MeetDesk.app"
printf 'Qt build artifacts: %s\nRun tools/package-macos.sh to assemble the runnable client with meetdesk-native, Moonlight, and Sunshine.\n' "$out_dir/MeetDesk.app"
