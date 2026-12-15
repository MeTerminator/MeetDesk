#!/bin/bash
set -eu
case "${1:-}" in iphoneos|iphonesimulator) ;; *) echo "Expected iphoneos or iphonesimulator" >&2; exit 2;; esac
cd "$(dirname "$0")/../.build/ios"
base=$PWD
sdk=$1
mkdir -p "$sdk"; cd "$sdk"
prefix=$PWD
export CC="$(xcrun --sdk "$sdk" -f clang)"
export CXX="$(xcrun --sdk "$sdk" -f clang++)"
target=arm64-apple-ios17.0
if [ "$sdk" = iphonesimulator ]; then target=$target-simulator; fi
export CFLAGS="-target $target -isysroot $(xcrun --sdk "$sdk" --show-sdk-path) -O2"
export CXXFLAGS="$CFLAGS" LDFLAGS="$CFLAGS"
mkdir -p lib include
if [ ! -f lib/libsodium.a ]; then
 mkdir -p sodium
 (cd sodium; "$base/libsodium-1.0.20/configure" --host=aarch64-apple-darwin --prefix="$prefix" --disable-shared --disable-asm --disable-dependency-tracking; make -j6 install)
fi
if [ ! -f lib/libopus.a ]; then
 mkdir -p opus
 (cd opus; "$base/opus-1.5.2/configure" --host=aarch64-apple-darwin --prefix="$prefix" --disable-shared --disable-asm --disable-extra-programs --disable-doc --disable-rtcd; make -j6 install)
fi
if [ ! -f lib/libzstd.a ]; then
 mkdir -p zstd
 (cd zstd; for f in "$base"/zstd-1.5.7/lib/{common,decompress}/*.c; do "$CC" $CFLAGS -DZSTD_DISABLE_ASM -c "$f"; done; ar rcs ../lib/libzstd.a *.o)
 cp ../zstd-1.5.7/lib/zstd*.h include
fi
# The old generic-gnu archive contains only scalar VP8/VP9 kernels. Rebuild
# existing caches once, using only the SIMD extensions guaranteed on arm64.
if [ ! -f lib/libvpx.a ] || [ ! -f lib/.vpx-1.15.2-arm64-neon ]; then
  (
    src="$base/libvpx-1.15.2"
    build=$(mktemp -d "$prefix/vpx-neon.XXXXXX")
    trap 'rm -rf "$build"' EXIT
    cd "$build"
    # libvpx's Darwin target defaults to the device SDK. Use its arm64
    # configuration and compile the intrinsics with our exact SDK and triple.
    env -u CFLAGS -u CXXFLAGS -u LDFLAGS "$src/configure" --target=arm64-darwin-gcc \
      --disable-neon-asm --disable-neon-dotprod --disable-neon-i8mm --disable-sve --disable-sve2 \
      --prefix="$prefix" --disable-examples --disable-tools --disable-docs --disable-unit-tests \
      --disable-vp8-encoder --disable-vp9-encoder --disable-runtime-cpu-detect --disable-webm-io
    grep -q '^#define HAVE_NEON 1$' vpx_config.h
    make -j6 CFLAGS="$CFLAGS -DNDEBUG -O3 -fPIC -I. -I$src" install
    touch "$prefix/lib/.vpx-1.15.2-arm64-neon"
  )
fi
moon="$base/../../vendor/moonlight-qt/moonlight-common-c/moonlight-common-c"
if [ ! -f lib/libcrypto.a ]; then
  mkdir -p crypto
  platform=ios64-xcrun
  if [ "$sdk" = iphonesimulator ]; then platform=iossimulator-arm64-xcrun; fi
  (cd crypto; "$base/openssl-openssl-3.5.7/Configure" "$platform" no-shared no-tests no-apps no-module no-dso no-engine no-asm --prefix="$prefix"
   make -j6 build_generated; make -j6 libcrypto.a; cp libcrypto.a ../lib/)
fi
mkdir -p moon
(cd moon
 for f in "$moon"/{src,enet}/*.c "$moon"/nanors/rs.c "$moon"/nanors/deps/obl/{oblas_common,oblas_lite}.c; do
   "$CC" $CFLAGS -DNDEBUG -DHAS_SOCKLEN_T=1 -DHAVE_CLOCK_GETTIME=1 -I../crypto/include -I"$base/openssl-openssl-3.5.7/include" -I"$moon/src" -I"$moon/enet/include" -I"$moon/nanors" -I"$moon/nanors/deps/obl" -c "$f"
 done
 ar rcs ../lib/libmoon.a *.o)
cp "$moon/src/Limelight.h" include
