#!/bin/bash
# Real account broker, ephemeral CA and a synthetic encrypted peer, all on loopback.
set -euo pipefail
cd "$(dirname "$0")/.."
cargo build --locked --no-default-features --bin meetdesk-server
root=$PWD
bash ios/prepare.sh iphonesimulator
cd .build/ios
if [[ ! -x test-env/bin/python ]]; then python3 -m venv test-env; fi
test-env/bin/python -m pip install 'websockets==15.0.1' 'pynacl==1.6.2' 'protobuf>=6.33,<8'
for p in "$root"/vendor/rustdesk/libs/{base/protos/message,hbb_common/protos/rendezvous}.proto; do
 protoc -I "$(dirname "$p")" --python_out=. "$p"
done
ssl="${OPENSSL:-/opt/homebrew/opt/openssl@3/bin/openssl}"
"$ssl" req -new -newkey rsa:2048 -nodes -x509 -days 2 -subj /CN=MeetDeskFixture -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout ca.key -out ca.pem
"$ssl" req -new -newkey rsa:2048 -nodes -subj /CN=localhost -keyout host.key -out host.csr
printf '%s\n' 'subjectAltName=DNS:localhost,IP:127.0.0.1' 'extendedKeyUsage=serverAuth' 'basicConstraints=CA:FALSE' > ext
"$ssl" x509 -req -in host.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 1 -extfile ext -out host.pem
frame(){ ffmpeg -loglevel error -f lavfi -i color=c=blue:s=128x96 -frames:v 1 -c:v "$1" -f "$2" -y "test.$3"; }
frame libvpx ivf ivf
frame libvpx-vp9 ivf vp9
frame h264 h264 h264
frame hevc hevc hevc
pid=""
stop_peer(){
 if [[ -n "$pid" ]]; then
   kill "$pid" 2>/dev/null || true
   wait "$pid" || true
   pid=""
 fi
}
cleanup(){
 stop_peer
 for file in "$root"/.build/ios/{ca.pem,ca.key,host.key,host.pem,host.csr}; do
   if [[ -f "$file" ]]; then unlink "$file"; fi
 done
}
trap cleanup EXIT
start_peer(){
 cd "$root/.build/ios"
 : >host.log
 NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 PYTHONPATH="$PWD" test-env/bin/python -u "$root/ios/fixtures/host.py" "$@" >host.log 2>&1 &
 pid=$!
 for i in {1..150}; do if grep -q "^READY" host.log || ! kill -0 "$pid" 2>/dev/null; then break; fi; sleep .1; done
 grep -q "^READY" host.log || { cat host.log; exit 1; }
 kill -0 "$pid" || { cat host.log;exit 1; }
}
start_peer
cd "$root/ios"
export TEST_RUNNER_MEETDESK_TUNNEL_IDLE="${MEETDESK_TUNNEL_IDLE:-0}"
xcodebuild -scheme MeetDesk -derivedDataPath ../.build/ios/dd -destination "platform=iOS Simulator,id=${1:?Pass an iOS simulator UDID}" -skip-testing:MeetDeskTests/Integration/testWirelessDisplay test

# Optional controller-only UI test on an isolated simulator with the ephemeral fixture trust root.
ui=${MEETDESK_UI_TESTS:-0}
if [[ "$ui" == windows || "$ui" == wireless ]]; then
 stop_peer
 start_peer "--$ui"
 cd "$root/ios"
fi
if [[ "$ui" == 1 || "$ui" == windows || "$ui" == wireless ]]; then
 (
   device=$(xcrun simctl create MDParityUITests "${MEETDESK_UI_DEVICE:-com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro}" "${MEETDESK_UI_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-27-2}")
   trap 'xcrun simctl shutdown "$device" || true; xcrun simctl delete "$device"' EXIT
   xcrun simctl boot "$device"
   xcrun simctl bootstatus "$device"
   xcrun simctl keychain "$device" add-root-cert "$root/.build/ios/ca.pem"
   if [[ "$ui" == wireless ]]; then
     export TEST_RUNNER_MEETDESK_WIRELESS=1
     selection=-only-testing:NavigationTests/Navigation/testWirelessDisplay
   else
     selection=-skip-testing:NavigationTests/Navigation/testWirelessDisplay
   fi
   xcodebuild -scheme MeetDeskNavigation -derivedDataPath ../.build/ios/dd -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO "$selection" test
 )
 if [[ "$ui" == wireless ]]; then
   grep -q '^WIRELESS declined' "$root/.build/ios/host.log"
   grep -q '^WIRELESS touch' "$root/.build/ios/host.log"
 fi
 if [[ "$ui" == windows ]]; then
   # The simulated peer must receive exactly one launch, for Beta Viewer.
   [[ "$(grep '^LAUNCH ' "$root/.build/ios/host.log")" == "$(printf 'LAUNCH %064x' 2)" ]]
   # The final menu interaction mutes audio, shows the desktop and cancels restart.
   [[ "$(grep '^MENU ' "$root/.build/ios/host.log")" == "$(printf 'MENU mute\nMENU show desktop')" ]]
   ! grep -q '^POWER ' "$root/.build/ios/host.log" || exit 1
   # Upper bar right, lower bar left, lower bar right again after rotation.
   # Check the wire, including the absence of an accidental click or wheel event.
   awk '
     /^MOUSE / {
       if ($2 != 0) bad = 1
       if (phase == 0 && $3 >= 90) phase = 1
       else if (phase == 1 && $3 <= 75) phase = 2
       else if (phase == 2 && $3 >= 90) phase = 3
     }
     END { exit (bad || phase != 3) }
   ' "$root/.build/ios/host.log"
 fi
fi

# A fresh broker isolates invitations from the ordinary session tests.
stop_peer
start_peer --wireless
cd "$root/ios"
TEST_RUNNER_MEETDESK_WIRELESS=1 xcodebuild -scheme MeetDesk -derivedDataPath ../.build/ios/dd \
 -destination "platform=iOS Simulator,id=$1" -parallel-testing-enabled NO \
 -only-testing:MeetDeskTests/Integration/testWirelessDisplay test
grep -q '^WIRELESS verified touch, layout and disconnect' "$root/.build/ios/host.log"
