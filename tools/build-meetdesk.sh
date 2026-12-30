#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: tools/build-meetdesk.sh {server|client} {prepare|check|build}

Stages the locally vendored RustDesk sources with the MeetDesk overlay in .build/meetdesk/.
The server build produces hbbs and hbbr.
The client build produces the MeetDesk native remote-session engine.
USAGE
}

if [[ $# != 2 ]]; then
    usage >&2
    exit 2
fi

case "$1" in
    server)
        targets=(--bin hbbs --bin hbbr)
        ;;
    client)
        features=inline
        if [[ "$(uname -s)" == Darwin ]]; then
            features+=,unix-file-copy-paste,screencapturekit
        fi
        targets=(--features "$features" --bin meetdesk-native)
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac

case "$2" in
    prepare|check|build) operation=$2 ;;
    *)
        usage >&2
        exit 2
        ;;
esac

root="$(cd "$(dirname "$0")/.." && pwd)"
destination="$(python3 "$root/tools/stage-meetdesk.py" "$1")"

if [[ "$operation" == prepare ]]; then
    printf '%s\n' "$destination"
    exit 0
fi

cd "$destination"
export CARGO_NET_GIT_FETCH_WITH_CLI="${CARGO_NET_GIT_FETCH_WITH_CLI:-true}"
exec cargo "$operation" --locked "${targets[@]}"
