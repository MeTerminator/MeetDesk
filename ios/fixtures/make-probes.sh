#!/bin/bash
# Recreate the single-frame capability probes shipped with the app.
set -euo pipefail
cd "$(dirname "$0")/../App"
ffmpeg -loglevel error -f lavfi -i 'color=c=white:s=128x96,format=yuv420p10le' -frames:v 1 -c:v libx265 -preset ultrafast -x265-params 'log-level=error:pools=none:info=0:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc' -f hevc -y Main10.bin
ffmpeg -loglevel error -f lavfi -i 'testsrc=s=128x96,format=yuv444p' -frames:v 1 -c:v libx264 -profile:v high444 -preset ultrafast -bsf:v 'filter_units=remove_types=6' -f h264 -y High444.bin
