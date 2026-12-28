#!/bin/bash
# Unpacks the QEMU and the engine of sources.list, with our changes to QEMU:
#   ./source.sh          into .work/qemu and .work/arm64/engine
set -euo pipefail
cd "$(dirname "$0")"
work=$PWD/.work
./fetch.sh
download() { awk -v name="$1" '$1 == name { print $4 }' sources.list | sed "s|.*/|$work/downloads/|"; }

[ ! -e "$work/qemu" ] || { echo "$work/qemu exists already: remove it first" >&2; exit 1; }
mkdir -p "$work/qemu" "$work/arm64/engine"
tar -xf "$(download qemu)" -C "$work/qemu" --strip-components 1
patch -d "$work/qemu" -p1 -s < "$(download qemu-patch)"
tar -xf "$(download engine)" -C "$work/arm64/engine" --strip-components 1
