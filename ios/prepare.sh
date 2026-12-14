#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/ios/{proto,terminal}
root=$PWD
cd .build/ios
fetch() {
 if ! echo "$2  $1" | shasum -a256 -c - >/dev/null 2>&1; then
  curl --retry 3 -fsSL "$3" -o "$1"
  echo "$2  $1" | shasum -a256 -c -
 fi
 if [[ $1 == *.tgz && ! -d $4 ]]; then tar xf "$1"; fi
}
fetch crypto.tgz d71a811bfbd9153d7b30cbe476263302ee4b04a9a47ffea6e6a782326805c93f https://codeload.github.com/openssl/openssl/tar.gz/refs/tags/openssl-3.5.7 openssl-openssl-3.5.7
fetch sodium.tgz ebb65ef6ca439333c2bb41a0c1990587288da07f6c7fd07cb3a18cc18d30ce19 https://download.libsodium.org/libsodium/releases/libsodium-1.0.20.tar.gz libsodium-1.0.20
fetch swift.tgz fbcdcca3aae7ca11756d4d183cb7b886c0e95bea4f516352f3a6aad77270b091 https://codeload.github.com/apple/swift-protobuf/tar.gz/refs/tags/1.30.0 swift-protobuf-1.30.0
fetch zstd.tgz 37d7284556b20954e56e1ca85b80226768902e2edabd3b649e9e72c0c9012ee3 https://codeload.github.com/facebook/zstd/tar.gz/refs/tags/v1.5.7 zstd-1.5.7
fetch opus.tgz 65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1 https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz opus-1.5.2
fetch vpx.tgz 26fcd3db88045dee380e581862a6ef106f49b74b6396ee95c2993a260b4636aa https://codeload.github.com/webmproject/libvpx/tar.gz/refs/tags/v1.15.2 libvpx-1.15.2
fetch xterm.jar cd465633695ab527bb95f29cbc46e597edd849ecc28240d6b29a1d3c1d927c6a https://repo.maven.apache.org/maven2/org/webjars/npm/xterm__xterm/5.5.0/xterm__xterm-5.5.0.jar terminal
unzip -jo xterm.jar '*/lib/xterm.js' '*/css/xterm.css' '*/LICENSE' -d terminal
cp "$root/ios/console.html" terminal/
mkdir -p Notices
cp libsodium-1.0.20/LICENSE Notices/libsodium.txt
cp opus-1.5.2/COPYING Notices/Opus.txt
cp libvpx-1.15.2/LICENSE Notices/libvpx.txt
cp libvpx-1.15.2/PATENTS Notices/libvpx-patents.txt
cp zstd-1.5.7/LICENSE Notices/Zstd.txt
cp swift-protobuf-1.30.0/LICENSE.txt Notices/SwiftProtobuf.txt
cp openssl-openssl-3.5.7/LICENSE.txt Notices/OpenSSL.txt
cp "$root/vendor/moonlight-qt/moonlight-common-c/moonlight-common-c/LICENSE.txt" Notices/Moonlight.txt
cp "$root/LICENSE" Notices/MeetDesk.txt
cp "$root/THIRD_PARTY_NOTICES.md" Notices/ThirdParty.md
swift build --package-path swift-protobuf-1.30.0 --product protoc-gen-swift
for p in "$root"/vendor/rustdesk/libs/{base/protos/message,hbb_common/protos/rendezvous}.proto; do
 protoc -I "$(dirname "$p")" --plugin=protoc-gen-swift=swift-protobuf-1.30.0/.build/debug/protoc-gen-swift --swift_out=proto "$p"
done
cd "$root/ios"
if [[ $# == 0 ]]; then set -- iphonesimulator iphoneos; fi
for sdk in "$@"; do bash native.sh "$sdk"; done
xcodegen generate
