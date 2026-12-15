#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
moon=vendor/moonlight-qt/moonlight-common-c/moonlight-common-c
tmp=$(mktemp -d)
trap 'rm -f "$tmp/test"; rmdir "$tmp"' EXIT
case "$(uname)" in
  Darwin)
    strip=-Wl,-dead_strip
    if command -v brew >/dev/null; then
      export CPATH="$(brew --prefix openssl@3)/include${CPATH:+:$CPATH}"
    fi ;;
  *) strip=-Wl,--gc-sections ;;
esac
"${CC:-cc}" -O2 -ffunction-sections -fdata-sections "$strip" \
  -DHAS_SOCKLEN_T=1 -DHAVE_CLOCK_GETTIME=1 -I"$moon/src" -I"$moon/enet/include" \
  tests/relay_disconnect.c "$moon/src/Misc.c" "$moon"/enet/*.c -o "$tmp/test"
"$tmp/test"
