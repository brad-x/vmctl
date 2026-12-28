#!/bin/bash
# Builds the QEMU of ./source.sh for this Mac: ./build.sh [source folder]
# The program is then .work/build/qemu-system-*. TARGETS picks other guests.
# On Apple silicon, HVDBT_ENGINE names a built checkout of HybridHypervisor.
set -euo pipefail
cd "$(dirname "$0")"
source=$(cd "${1:-.work/qemu}" && pwd)
build=$PWD/.work/build
prefix=${PREFIX:-/opt/local}
targets=${TARGETS:-x86_64-softmmu,aarch64-softmmu}

export PATH=$prefix/bin:$prefix/sbin:$PATH
export PKG_CONFIG_PATH=$prefix/lib/pkgconfig LIBTOOL=$prefix/bin/glibtool
options=(--target-list="$targets" --python="${PYTHON:-$prefix/bin/python3.14}"
         --extra-cflags="-I$prefix/include" --extra-ldflags="-L$prefix/lib"
         --disable-containers --container-command=none    # looking for Docker can hang
         --iasl=/usr/bin/false --disable-docs --disable-werror
         --enable-cocoa --enable-opengl --enable-virglrenderer --enable-hvf
         --enable-slirp --enable-vnc --disable-sdl --disable-gtk --disable-curses
         --disable-spice --disable-dbus-display --disable-guest-agent)
[ "$(sw_vers -productVersion | cut -d. -f1)" -lt 27 ] || options+=(--disable-pvg)
[ -z "${HVDBT_ENGINE:-}" ] || options+=(--hvdbt-engine="$HVDBT_ENGINE")

mkdir -p "$build" && cd "$build"
[ -f build.ninja ] || "$source/configure" "${options[@]}"
ninja
