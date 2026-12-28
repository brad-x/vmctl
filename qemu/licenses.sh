#!/bin/bash
# The licences of everything in the app, into a folder:
#   ./licenses.sh <folder> arm64|x86_64
# Ends with an error if something has none, so that nothing gets forgotten.
set -euo pipefail
to=$1; mkdir -p "$to"; to=$(cd "$to" && pwd)
cd "$(dirname "$0")"
work=$PWD/.work
shopt -s nullglob nocaseglob

take() {                                # take <name> <source folder>
    local file found=0
    mkdir -p "$to/$1"
    for file in "$2"/{COPYING,COPYRIGHT,LICENSE,LICENCE,GPL,BSD-2-Clause}*; do
        cp -R "$file" "$to/$1/"; found=1
    done
    [ $found = 1 ] || { echo "no licence found for $1 in $2" >&2; exit 1; }
}

while read -r name _; do
    [[ -n $name && $name != \#* ]] || continue
    case $name in
        qemu|qemu-patch|engine) continue ;;                                # below
        angle/build|angle/testing|angle/third_party/rust) continue ;;      # only used to build
        angle/third_party/jsoncpp) continue ;;                             # build files for jsoncpp/source
        angle/shim/include) take rapidjson "$work/$2/build/$name" ;;
        angle/*) part=${name#angle/third_party/}; take "angle-${part%/src*}" "$work/$2/build/$name" ;;
        *) take "$name" "$work/$2/build/$name" ;;
    esac
done < sources.list
[ ! -f ../LICENSE ] || take vmctl "$(cd .. && pwd)"
take qemu "$work/qemu"
if [ -d "$work/arm64/engine" ]; then
    take HybridHypervisor "$work/arm64/engine"
    for part in "$work"/arm64/engine/Sources/CEngine/third_party/*; do take "HybridHypervisor-${part##*/}" "$part"; done
fi
for part in ../vmctl-cli/.build/checkouts/*; do take "${part##*/}" "$part"; done
