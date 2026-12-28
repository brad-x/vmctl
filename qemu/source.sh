#!/bin/bash
# Fetches the QEMU that ships in vmctl.app and applies our patches:
#   ./source.sh [folder]      (default: .work/qemu)
#
# QEMU's version and most patches are those of the qemu-hvdbt port, taken from
# one commit of macports-custom, so that they are kept in one place only. What
# is in display/ is ours alone: the display that vmctl shows in its own window.
set -euo pipefail
cd "$(dirname "$0")"

PORTS=${PORTS:-https://git.brad-x.com/brad/macports-custom.git}
PORTS_COMMIT=d3d98b3                    # qemu-hvdbt 11.2.0 revision 5
port=emulators/qemu-hvdbt

here=$PWD
work=$here/.work
target=${1:-$work/qemu}
mkdir -p "$work"
[ ! -e "$target" ] || { echo "$target exists already: remove it first" >&2; exit 1; }

# In a source archive of vmctl it's there, without its history
if [ ! -d "$work/ports" ]; then git clone -q "$PORTS" "$work/ports"; fi
if [ -d "$work/ports/.git" ]; then
    git -C "$work/ports" cat-file -e "$PORTS_COMMIT^{commit}" 2> /dev/null || git -C "$work/ports" fetch -q
    git -C "$work/ports" checkout -q "$PORTS_COMMIT"
fi
portfile=$work/ports/$port/Portfile

version=$(awk '$1 == "version" { print $2; exit }' "$portfile")
checksum=$(awk '$1 == "sha256" { print $2; exit }' "$portfile")
archive=$work/qemu-$version.tar.xz
[ -f "$archive" ] || curl -fL -o "$archive" "https://download.qemu.org/qemu-$version.tar.xz"
echo "$checksum  $archive" | shasum -a 256 -c -

# The x86 engine for Apple silicon, of the release that goes with the patches
engine=$(awk '$1 == "set" && $2 == "engine_tag" { print $3 }' "$portfile")
checksum=$(awk '$1 == "sha256" { print $2 }' "$portfile" | sed -n 2p)
[ -f "$work/$engine.tar.gz" ] || curl -fL -o "$work/$engine.tar.gz" \
    "https://git.brad-x.com/brad/HybridHypervisor/archive/$engine.tar.gz"
echo "$checksum  $work/$engine.tar.gz" | shasum -a 256 -c -
ln -sf "$engine.tar.gz" "$work/engine.tar.gz"

mkdir -p "$target"
tar -xf "$archive" -C "$target" --strip-components 1
cd "$target"

# In the Portfile's order; MacPorts' own fix for compressed files isn't needed,
# but does no harm
for patch in $(grep -oE '(^|[[:space:]])patch-[A-Za-z0-9._-]+\.diff' "$portfile"); do
    echo "$patch"
    patch -p1 -s --no-backup-if-mismatch < "$work/ports/$port/files/$patch"
done

# Our fixes, and our display. Links, so that a change in display/ only needs a new build
for patch in "$here"/patches/qemu/*.patch "$here"/display/*.patch; do
    echo "${patch##*/}"
    patch -p1 -s --no-backup-if-mismatch < "$patch"
done
ln -s "$here/display/vmctl.m" ui/vmctl.m
ln -s "$here/display/vmctl-display.h" include/ui/vmctl-display.h

# A repository of its own, so that "git diff" shows our changes
git init -q && git add -Af && git -c user.name=vmctl -c user.email=vmctl@localhost commit -qm "QEMU $version with the port's patches"
