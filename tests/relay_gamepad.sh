#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
moon=vendor/moonlight-qt/moonlight-common-c/moonlight-common-c
if [ -n "${ANDROID_CC:-}" ]; then
  : "${ANDROID_OUTPUT:?Specify the output path for the Android test executable}"
  CC="$ANDROID_CC"
  output="$ANDROID_OUTPUT"
  strip=-Wl,--gc-sections
  export CPATH="$PWD/android/build/moonlight-crypto/include"
elif [ "$(uname)" = Darwin ]; then
  tmp=$(mktemp -d)
  output="$tmp/test"
  trap 'rm -f "$output"; rmdir "$tmp"' EXIT
  strip=-Wl,-dead_strip
  export CPATH="$(brew --prefix openssl@3)/include${CPATH:+:$CPATH}"
else
  echo 'Requires macOS or an Android NDK compiler' >&2
  exit 77
fi
"${CC:-cc}" -O2 -DNDEBUG -ffunction-sections -fdata-sections "$strip" \
  -DHAS_SOCKLEN_T=1 -DHAVE_CLOCK_GETTIME=1 -I"$moon/src" -I"$moon/enet/include" \
  tests/relay_gamepad.c "$moon/src/LinkedBlockingQueue.c" "$moon/src/Platform.c" -o "$output"
if [ -z "${ANDROID_CC:-}" ]; then "$output"; fi
