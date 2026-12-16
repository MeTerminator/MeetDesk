#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$root/.build/streaming"
runtime="$root/bin/streaming"
platform="$(uname -s)"
if [[ "$platform" == Linux ]]; then
    runtime="${MEETDESK_DESKTOP_DIR:-$root/bin/linux}/streaming"
fi
machine="$(uname -m)"
jobs="${MEETDESK_BUILD_JOBS:-4}"
mkdir -p "$work/downloads" "$runtime"

download() {
    local url="$1" sum="$2"
    local file="$work/downloads/${url##*/}"
    if [[ ! -f "$file" ]] || ! printf '%s  %s\n' "$sum" "$file" | shasum -a 256 -c --status; then
        local temporary
        temporary="$(mktemp "$file.XXXXXXXX")"
        if ! curl --retry 3 --retry-all-errors -fsSL "$url" -o "$temporary" ||
            ! printf '%s  %s\n' "$sum" "$temporary" | shasum -a 256 -c >&2; then
            rm -f "$temporary"
            return 1
        fi
        mv -f "$temporary" "$file"
    fi
    printf '%s\n' "$file"
}

build_moonlight() {
    local source="$work/moonlight-src"
    local build="$work/moonlight-build"
    local archive name digest
    local qmake="${QMAKE:-qmake6}"
    mkdir -p "$source" "$build"
    rsync -a --delete --exclude=/libs/mac --exclude=/libs/windows "$root/vendor/moonlight-qt/" "$source/"
    case "$platform" in
        Darwin)
            name=macOS-universal.zip
            digest=39fab7c95f5d513a6eb3bb19c66f1ae66bbf41dfe4118f82fabe3b46cc502d17
            ;;
        MINGW*|MSYS*)
            case "${VSCMD_ARG_TGT_ARCH:-x64}" in
                arm64) name=Windows-ARM64.zip; digest=ac606be421c8bf14e94128ea2116d3257a425c3d6fa102cd92bbd017f56647e2 ;;
                x64) name=Windows-x64.zip; digest=65ff1bd439222e1e2750054f960dcd6fac46190027da16db7403e345c295f10f ;;
                *) echo "Moonlight requires the x64 or arm64 MSVC toolchain" >&2; return 1 ;;
            esac
            ;;
    esac
    if [[ -n "${name:-}" ]]; then
        archive="$(download "https://github.com/moonlight-stream/moonlight-qt-deps/releases/download/v19/$name" "$digest")"
        local dependency_dir="$source/libs/windows"
        if [[ "$platform" == Darwin ]]; then dependency_dir="$source/libs/mac"; fi
        if [[ ! -f "$dependency_dir/$name.ready" ]]; then
            mkdir -p "$dependency_dir"
            unzip -oq "$archive" -d "$dependency_dir"
            touch "$dependency_dir/$name.ready"
        fi
    fi
    case "$platform:${VSCMD_ARG_TGT_ARCH:-x64}" in
        MINGW*:x64|MSYS*:x64)
            bash "$root/tools/build-moonlight-nvdec.sh" "$work/windows-codecs" "$source/libs/windows" "$jobs"
            ;;
    esac
    (
        cd "$build"
        "$qmake" "$source/moonlight-qt.pro"
        case "$platform" in
            MINGW*|MSYS*) nmake.exe release ;;
            *) make -j"$jobs" release ;;
        esac
    )
    case "$platform" in
        Darwin)
            local bundle="$runtime/Moonlight.app"
            local qt_bin
            qt_bin="$("$qmake" -query QT_INSTALL_BINS)"
            rsync -a --delete "$build/app/Moonlight.app/" "$bundle/"
            PATH="$qt_bin:$PATH" "$qt_bin/macdeployqt" "$bundle" -qmldir="$source/app/gui" -libpath="$source/libs/mac/lib" -no-codesign
            xattr -cr "$bundle"
            codesign --force --deep --sign - "$bundle"
            codesign --verify --deep --strict "$bundle"
            ;;
        MINGW*|MSYS*)
            mkdir -p "$runtime/moonlight"
            cp "$build/app/release/Moonlight.exe" "$runtime/moonlight/"
            cp "$source/libs/windows/lib/${VSCMD_ARG_TGT_ARCH:-x64}/"*.dll "$runtime/moonlight/"
            local qt_bin
            qt_bin="$("$qmake" -query QT_INSTALL_BINS)"
            "$qt_bin/windeployqt.exe" --release --qmldir "$source/app/gui" "$runtime/moonlight/Moonlight.exe"
            ;;
        *)
            mkdir -p "$runtime/moonlight"
            cp "$build/app/moonlight" "$runtime/moonlight/"
            ;;
    esac
}

build_sunshine() {
    local source="$work/sunshine-src"
    local build="$work/sunshine-build"
    local install="$work/sunshine-install"
    local deps="$work/ffmpeg-$platform-$machine"
    local asset digest archive
    local platform_options=()
    case "$platform:$machine" in
        Darwin:arm64) asset=Darwin-arm64; digest=dac277b307498011e747019941e794514b2824ef73a574fec33f0cf85fbcd291 ;;
        Darwin:x86_64) asset=Darwin-x86_64; digest=cb63a85c4599d94b547d68b240d96c6cc146eba33e6bf22b4d591a1bf52ecfc7 ;;
        Linux:aarch64) asset=Linux-aarch64; digest=21f99409e1aba09191f9df28688fb7f9d44f98e65378a651324c632c19823aa0 ;;
        Linux:x86_64) asset=Linux-x86_64; digest=496d2bbb674d01e6033e31b9dfc15cbc9dc1494e882a4505f6ab1e03f75b385c ;;
        MINGW*:x86_64|MSYS*:x86_64) asset=Windows-AMD64; digest=ee79a7a295e8fbd24305a3f4ec94a06f550e0b52f49cb1c4535f649e2dd8b234 ;;
        MINGW*:aarch64|MSYS*:aarch64) asset=Windows-ARM64; digest=900629d5f74f3988bf47397f8a5aa9c3926e8aeb5aeffa31707bb16462a01780 ;;
        *) echo "No Sunshine FFmpeg build for $platform $machine" >&2; return 1 ;;
    esac
    archive="$(download "https://github.com/LizardByte/build-deps/releases/download/v2026.910.121303/$asset-ffmpeg.tar.gz" "$digest")"
    mkdir -p "$deps" "$source"
    if [[ ! -f "$deps/ffmpeg/lib/libavcodec.a" ]]; then tar -xf "$archive" -C "$deps"; fi
    rsync -a --delete --exclude=/node_modules "$root/vendor/sunshine/" "$source/"
    if [[ "$platform" == Darwin ]]; then
        platform_options+=(-DOPUS_USE_STATIC=OFF)
    elif [[ "$platform" == Linux ]]; then
        # MeetDesk selects X11 or the existing desktop portal session. The
        # unused KMS backend also requires newer libstdc++ than Ubuntu 24.04.
        platform_options+=(-DCUDA_FAIL_ON_MISSING=OFF -DSUNSHINE_ENABLE_DRM=OFF
            -DSUNSHINE_ENABLE_PORTAL=ON -DSUNSHINE_ENABLE_X11=ON
            -DSUNSHINE_SYSTEM_VULKAN_HEADERS=ON -DSUNSHINE_ASSETS_DIR_DEF=../assets)
    elif [[ "$platform" == MINGW* || "$platform" == MSYS* ]]; then
        # MeetDesk embeds the host in its portable Windows package.
        platform_options+=(-DSUNSHINE_PACKAGE_WIX=OFF)
    fi
    BRANCH=meetdesk BUILD_VERSION=2026.914.233613 COMMIT=63d35f702ee9e362e43263742981836ec0710384 \
        cmake -S "$source" -B "$build" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$install" -DFFMPEG_PREPARED_BINARIES="$deps/ffmpeg" \
        -DBUILD_TESTS=OFF -DBUILD_DOCS=OFF -DSUNSHINE_ENABLE_TRAY=OFF \
        "${platform_options[@]}"
    cmake --build "$build" --parallel "$jobs"
    cmake --install "$build"
    case "$platform" in
        Darwin)
            local bundle="$runtime/Sunshine.app"
            rsync -a --delete "$install/Sunshine.app/" "$bundle/"
            xattr -cr "$bundle"
            codesign --force --deep --sign - "$bundle"
            codesign --verify --deep --strict "$bundle"
            ;;
        *) rsync -a --delete "$install/" "$runtime/sunshine/" ;;
    esac
}

case "${1:-all}" in
    moonlight) build_moonlight ;;
    sunshine) build_sunshine ;;
    all) build_moonlight; build_sunshine ;;
    *) echo "Usage: bash tools/build-streaming.sh {moonlight|sunshine|all}" >&2; exit 2 ;;
esac
