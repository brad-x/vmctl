#!/bin/bash
# Builds edk2-x86_64-secure-nosmm-code.fd.bz2, the Secure Boot firmware for PCs
# on Intel Macs:  ./build.sh        (needs Docker, takes a few minutes)
#
# The one that comes with QEMU stops at once without System Management Mode,
# which Hypervisor.framework on Intel Macs doesn't have. This is the same
# firmware, from the edk2 in QEMU's own archive, built not to ask for it.
#
# Only needed after a change of QEMU's version: the result is in git.
set -euo pipefail
cd "$(dirname "$0")"
roms=../.work/qemu/roms
[ -d "$roms/edk2" ] || ../source.sh

container=$(docker run -d --rm debian:13 sleep 3600)
trap 'docker kill "$container" > /dev/null' EXIT
in_container() { docker exec -i "$container" bash -euo pipefail -c "$1"; }

in_container 'apt-get -qq update; mkdir -p /build/out
    DEBIAN_FRONTEND=noninteractive apt-get -qq install --no-install-recommends \
        gcc g++ make nasm acpica-tools uuid-dev python3 python3-setuptools > /dev/null 2>&1'
COPYFILE_DISABLE=1 tar --no-xattrs -C "$roms" -cf - edk2 edk2-build.py edk2-version | in_container 'tar -xf - -C /build'
in_container 'cat > /build/our.config' < secure-nosmm.config
in_container 'cd /build
    version() { sed -n "s/^$1 *= *//p" edk2-version; }
    python3 edk2-build.py --config our.config --silent --no-logs \
        --version-override "$(version EDK2_STABLE)-vmctl" --release-date "$(version EDK2_DATE)" >&2'
in_container 'cat /build/out/edk2-x86_64-secure-nosmm-code.fd' | bzip2 -9 > new.bz2
mv new.bz2 edk2-x86_64-secure-nosmm-code.fd.bz2
