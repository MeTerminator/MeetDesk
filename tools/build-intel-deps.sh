#!/bin/bash
set -euo pipefail
prefix="$VCPKG_INSTALLED_ROOT/x64-osx"
mkdir -p "$prefix" .build/intel
cd .build/intel
source_archive() {
    local name="$1" url="$2" digest="$3"
    curl -fsSL --retry 4 --retry-all-errors "$url" -o "$name.tar.gz"
    echo "$digest  $name.tar.gz" | shasum -a 256 -c -
    mkdir -p "$name"
    tar -xzf "$name.tar.gz" --strip-components=1 -C "$name"
}
build_cmake() {
    local name="$1"
    shift
    cmake -S "$name" -B "$name-build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib "$@"
    cmake --build "$name-build" --parallel 4
    cmake --install "$name-build"
}
source_archive opus https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz 65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1
build_cmake opus -DOPUS_INSTALL_PKG_CONFIG_MODULE=ON
if [[ "$1" == streaming ]]; then
    source_archive miniupnpc https://miniupnp.tuxfamily.org/files/miniupnpc-2.3.3.tar.gz d52a0afa614ad6c088cc9ddff1ae7d29c8c595ac5fdd321170a05f41e634bd1a
    build_cmake miniupnpc -DUPNPC_BUILD_SHARED=OFF -DUPNPC_BUILD_TESTS=OFF
    exit
fi
source_archive sodium https://download.libsodium.org/libsodium/releases/libsodium-1.0.21.tar.gz 9e4285c7a419e82dedb0be63a72eea357d6943bc3e28e6735bf600dd4883feaf
(cd sodium && ./configure --prefix="$prefix" --disable-shared && make -j4 install)
source_archive vpx https://github.com/webmproject/libvpx/archive/refs/tags/v1.15.2.tar.gz 26fcd3db88045dee380e581862a6ef106f49b74b6396ee95c2993a260b4636aa
(cd vpx && ./configure --target=generic-gnu --prefix="$prefix" --disable-examples --disable-tools --disable-docs --disable-unit-tests --enable-vp9-highbitdepth && make -j4 install)
source_archive aom https://storage.googleapis.com/aom-releases/libaom-3.13.1.tar.gz 19e45a5a7192d690565229983dad900e76b513a02306c12053fb9a262cbeca7d
build_cmake aom -DAOM_TARGET_CPU=generic -DENABLE_TESTS=OFF -DENABLE_EXAMPLES=OFF -DENABLE_TOOLS=OFF -DENABLE_DOCS=OFF
