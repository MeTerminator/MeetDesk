#!/usr/bin/env bash
# Build the Moonlight v19 FFmpeg ABI with NVDEC in addition to upstream's Windows backends.
# Run from an x64 VS developer shell with clang-cl, lld-link, MSYS make, NASM and pkgconf.
set -euo pipefail
work="$1"
deps="$2"
jobs="$3"
mkdir -p "$work"
work="$(cd "$work" && pwd)"
deps="$(cd "$deps" && pwd)"
checkout() {
    local dir="$work/$1" url="$2" revision="$3"
    if [[ ! -d "$dir/.git" ]]; then git init -q "$dir"; fi
    if ! git -C "$dir" cat-file -e "$revision^{commit}" 2>/dev/null; then
        git -C "$dir" fetch -q --depth=1 "$url" "$revision"
    fi
    if [[ "$(git -C "$dir" rev-parse --verify HEAD 2>/dev/null || true)" != "$revision" ]]; then
        git -C "$dir" checkout -q --detach "$revision"
    fi
}

checkout upstream https://github.com/moonlight-stream/moonlight-qt-deps 79621271459ebb945343f58d7acd6ad24d402c38
checkout ffmpeg https://github.com/FFmpeg/FFmpeg 946fcce07b6dcd0331c8cc609192aeff5e1924f8
checkout dav1d https://github.com/videolan/dav1d 54706fc6bc0cdecab7e9593974a4039cc038fca7
checkout nvheaders https://github.com/FFmpeg/nv-codec-headers 451da99614412a7f9526ef301a5ee0c7a6f9ad76
patch="$work/upstream/patches/ffmpeg_dxva_hevc_rext.patch"
if ! git -C "$work/ffmpeg" apply --reverse --check "$patch" 2>/dev/null; then
    git -C "$work/ffmpeg" apply "$patch"
fi
mkdir -p "$work/pkgconfig" "$work/build"
sed "s|@@PREFIX@@|$(cygpath -m "$work/nvheaders")|g" "$work/nvheaders/ffnvcodec.pc.in" > "$work/pkgconfig/ffnvcodec.pc"
cat > "$work/pkgconfig/dav1d.pc" <<EOF
Name: dav1d
Description: Moonlight v19 dav1d
Version: 1.5.4
Cflags: -I"$(cygpath -m "$work/dav1d/include")"
Libs: -L"$(cygpath -m "$deps/lib/x64")" -ldav1d
EOF
export PKG_CONFIG_LIBDIR="$(cygpath -m "$work/pkgconfig")"
cd "$work/build"
"$work/ffmpeg/configure" --toolchain=msvc --arch=x86_64 --cc=clang-cl --cxx=clang-cl --host-cc=clang-cl \
    --ld=lld-link --host-ld=lld-link --pkg-config="$(command -v pkgconf)" --enable-shared --disable-static \
    --disable-all --disable-autodetect --disable-doc --enable-avcodec --enable-avformat --enable-swscale \
    --enable-decoder=h264,hevc,av1,libdav1d --enable-libdav1d --enable-dxva2 --enable-d3d11va \
    --enable-d3d12va --enable-vulkan --extra-cflags="-I$(cygpath -m "$deps/include")" \
    --enable-ffnvcodec --enable-nvdec \
    --enable-hwaccel=h264_nvdec,hevc_nvdec,av1_nvdec,h264_vulkan,hevc_vulkan,av1_vulkan,h264_d3d11va,hevc_d3d11va,av1_d3d11va,h264_d3d11va2,hevc_d3d11va2,av1_d3d11va2,h264_d3d12va,hevc_d3d12va,av1_d3d12va,h264_dxva2,hevc_dxva2,av1_dxva2
make -j"$jobs"
for library in libavcodec libavutil libavformat libswscale; do
    cp "$library/"*-*.dll "$deps/lib/x64/"
done