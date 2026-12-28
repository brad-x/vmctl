#!/bin/bash
# Builds the QEMU of source.sh with the libraries of libraries.sh, after making
# both if they aren't there:  ./build.sh arm64|x86_64
#
# The result is in .work/<processor>/qemu. TARGETS picks other guests. On Apple
# silicon the HybridHypervisor engine is built in; HVDBT_ENGINE names a
# checkout of it to use instead of the release that the port names.
set -euo pipefail
arch=${1:-$(uname -m)}
. "$(dirname "$0")/common.sh"
targets=${TARGETS:-x86_64-softmmu,aarch64-softmmu,ppc-softmmu,m68k-softmmu}     # what vmctl offers

"$here/libraries.sh" "$arch"
[ -d "$work/qemu" ] || "$here/source.sh"

options=(--cpu="$processor" --cross-prefix= --cc="$CC" --cxx="$CXX" --objcc="$OBJC" --host-cc=/usr/bin/clang
         --target-list="$targets" --python="$python" --prefix=/opt/vmctl
         --extra-cflags="-I$prefix/include" --extra-ldflags="$LDFLAGS"
         --without-default-features
         --disable-containers --container-command=none    # looking for Docker can hang
         --iasl=/usr/bin/false --disable-docs --disable-werror --disable-guest-agent
         --enable-system --enable-tools --enable-tcg --enable-hvf --enable-fdt=system
         --enable-cocoa --enable-coreaudio --enable-opengl --enable-virglrenderer --enable-pixman
         --enable-vnc --enable-png --enable-nettle --enable-libusb --enable-tpm --enable-spice-protocol
         --enable-slirp --enable-vmnet --enable-virtfs --enable-hv-balloon
         --enable-zstd --enable-bzip2 --enable-dmg --enable-vdi --enable-vhdx --enable-vmdk
         --enable-vpc --enable-qcow1 --enable-qed --enable-parallels --enable-bochs --enable-cloop
         --enable-vvfat --enable-iconv --enable-replication
         --enable-hmp --enable-relocatable --enable-stack-protector --enable-coroutine-pool
         --enable-install-blobs --enable-strip)

if [ "$arch" = arm64 ]; then
    engine=${HVDBT_ENGINE:-}
    if [ -z "$engine" ]; then
        engine=$work/arm64/engine
        if [ ! -d "$engine" ]; then
            mkdir -p "$engine"
            tar -xf "$work/engine.tar.gz" -C "$engine" --strip-components 1
        fi
        (cd "$engine" && env -u CC -u CXX -u OBJC -u CFLAGS -u CXXFLAGS -u OBJCFLAGS -u LDFLAGS \
            -u SDKROOT -u MACOSX_DEPLOYMENT_TARGET ./build.sh release --library-only)
    fi
    options+=(--hvdbt-engine="$engine")
fi

mkdir -p "$objects/qemu" && cd "$objects/qemu"
# Again if the options are others than last time
if [ ! -f build.ninja ] || [ "${options[*]}" != "$(cat options 2> /dev/null)" ]; then
    "$work/qemu/configure" "${options[@]}"
    echo "${options[*]}" > options
fi
ninja
rm -rf "$work/$arch/qemu"
DESTDIR=$work/$arch/qemu ninja install > install.log
