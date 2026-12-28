#!/bin/bash
# Makes the source archive that goes next to each release:
#   ./sources.sh <version> <folder>
#
# QEMU is under the GPL and several libraries under the LGPL: whoever gets the
# programs has to be able to get their complete source from the same place.
# The archive is this repository as committed, with every download in the place
# where the build scripts look for it, so that it builds without a network.
set -euo pipefail
version=$1 to=$(cd "$2" && pwd)
cd "$(dirname "$0")"
name=vmctl-$version-sources
work=$PWD/.work
./fetch.sh

tree=$work/$name
rm -rf "$tree"; mkdir -p "$tree"
git -C .. archive HEAD | tar -x -C "$tree"
mkdir -p "$tree/qemu/.work/downloads" "$tree/qemu/.work/ports/emulators"
while read -r file _ _ address; do
    [[ -n $file && $file != \#* ]] || continue
    cp "$work/downloads/${address##*/}" "$tree/qemu/.work/downloads/"
done < sources.list
cp "$work"/qemu-*.tar.xz "$tree/qemu/.work/"
engine=$(readlink "$work/engine.tar.gz")
cp "$work/$engine" "$tree/qemu/.work/"
cp -R "$work/ports/emulators/qemu-hvdbt" "$tree/qemu/.work/ports/emulators/"
mkdir -p "$tree/swift-packages"
for package in ../vmctl-cli/.build/checkouts/*; do
    mkdir "$tree/swift-packages/${package##*/}"
    git -C "$package" archive HEAD | tar -x -C "$tree/swift-packages/${package##*/}"
done
cat > "$tree/SOURCES.txt" <<EOF
The complete source of vmctl $version and of everything in vmctl.app.

  vmctl/, vmctl-cli/    the app and the command line tool
  swift-packages/       the Swift packages they use
  qemu/                 the scripts that build QEMU and what it needs, and our
                        patches: patches/ and display/
  qemu/.work/           the original archives: QEMU, the HybridHypervisor
                        engine, and the libraries in downloads/ (listed in
                        qemu/sources.list). The patches for QEMU are in
                        ports/emulators/qemu-hvdbt/files.

To build it: ./package.sh $version. See qemu/README.md for what that takes.
EOF
# The downloads are compressed already
tar -cf "$to/$name.tar" -C "$work" "$name"
rm -rf "$tree"
echo "$to/$name.tar"
