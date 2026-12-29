#!/bin/bash
# Puts together what goes into vmctl.app, from the builds of build.sh:
#   ./bundle.sh arm64|x86_64|universal
#
# The result is .work/bundle: bin, lib, libexec and share, which find each
# other wherever the folder is. Nothing in it is needed from elsewhere, which
# is checked at the end.
set -euo pipefail
which=${1:-$(uname -m)}
cd "$(dirname "$0")"
work=$PWD/.work
case $which in universal) list="arm64 x86_64" ;; arm64|x86_64) list=$which ;; *) echo "arm64, x86_64 or universal?" >&2; exit 2 ;; esac

programs="qemu-system-x86_64 qemu-system-aarch64 qemu-system-ppc qemu-system-m68k qemu-img"
helpers="swtpm vmnet-helper"
loaded="libEGL.dylib libGLESv2.dylib libMoltenVK.dylib"     # opened by name, not linked

needs() { otool -L "$1" | awk 'NR > 1 { print $1 }' | grep "^$prefix/" || true; }

collect() {
    arch=$1 prefix=$work/$1/prefix out=$work/$1/bundle
    local file name library todo
    rm -rf "$out"; mkdir -p "$out"/{bin,lib,libexec,share}
    for file in $programs; do cp "$work/$arch/qemu/opt/vmctl/bin/$file" "$out/bin/"; done
    for file in $helpers; do cp "$prefix/bin/$file" "$out/bin/"; done
    cp "$prefix/libexec/virgl_render_server" "$out/libexec/"
    for file in $loaded; do cp "$prefix/lib/$file" "$out/lib/"; done

    # The libraries that these need, and what those need
    todo=$(find "$out" -type f)
    while [ -n "$todo" ]; do
        local next=
        for file in $todo; do
            for library in $(needs "$file"); do
                name=${library##*/}
                [ -f "$out/lib/$name" ] || { cp -L "$library" "$out/lib/$name"; next="$next $out/lib/$name"; }
            done
        done
        todo=$next
    done
    chmod -R u+w "$out"

    # Where they are, as seen from the file itself
    for file in "$out"/{bin,lib,libexec}/*; do
        local changes=() from=@loader_path/../lib
        [[ $file == */lib/* ]] && { from=@loader_path; changes+=(-id "@rpath/${file##*/}"); }
        for library in $(needs "$file"); do
            [[ $file == */lib/${library##*/} ]] || changes+=(-change "$library" "$from/${library##*/}")
        done
        for library in $(otool -l "$file" | awk '$1 == "path" { print $2 }' | sort -u); do
            changes+=(-delete_rpath "$library")
        done
        strip -x "$file" 2> /dev/null || strip -S "$file" 2> /dev/null
        [ ${#changes[@]} = 0 ] || install_name_tool "${changes[@]}" "$file" 2> /dev/null
    done
}

for arch in $list; do collect "$arch"; done

out=$work/bundle
rm -rf "$out"; mkdir -p "$out"
first=${list%% *}
cp -R "$work/$first/bundle/." "$out/"
if [ "$which" = universal ]; then
    # The same files have to be there for both
    diff <(cd "$work/arm64/bundle" && find . -type f | sort) <(cd "$work/x86_64/bundle" && find . -type f | sort)
    (cd "$out" && find bin lib libexec -type f) | while read -r file; do
        lipo -create "$work/arm64/bundle/$file" "$work/x86_64/bundle/$file" -output "$out/$file"
    done
fi

# Firmware: only what the guests that vmctl offers use
from=$work/$first/qemu/opt/vmctl/share/qemu
to=$out/share/qemu
mkdir -p "$to"
cp -R "$from"/{keymaps,edk2-licenses.txt} "$to/"
cp "$from"/{bios-256k,bios-microvm,bios,kvmvapic,linuxboot_dma,multiboot_dma,pvh}.bin "$from"/qboot.rom \
   "$from"/vgabios*.bin "$from"/efi-*.rom "$from"/pxe-*.rom "$to/"
cp "$from"/{openbios-ppc,qemu_vga.ndrv} "$to/"                    # PowerPC Macs
cp "$from"/edk2-{x86_64-code,x86_64-secure-code,aarch64-code}.fd "$to/"
# Secure Boot on Intel Macs: see firmware/build.sh
bunzip2 -c firmware/edk2-x86_64-secure-nosmm-code.fd.bz2 > "$to/edk2-x86_64-secure-nosmm-code.fd"
cp "$from/edk2-aarch64-vars.fd" "$to/edk2-arm-vars.fd"
# QEMU 11.2 has no blank settings for the PC firmware, nor any with Secure
# Boot's keys. This is the one of 11.1.4, which has the same layout.
bunzip2 -c firmware/edk2-i386-vars.fd.bz2 > "$to/edk2-i386-vars.fd"
"${VIRT_FW_VARS:-/opt/local/Library/Frameworks/Python.framework/Versions/3.14/bin/virt-fw-vars}" \
    --input "$to/edk2-i386-vars.fd" --enroll-redhat --secure-boot --output "$to/edk2-i386-secure-vars.fd" > /dev/null 2>&1
mkdir -p "$out/share/vulkan"
cp -R "$work/$first/prefix/share/vulkan/icd.d" "$out/share/vulkan/"

# Signed without a certificate, with the rights that each program needs
hypervisor=$work/qemu/accel/hvf/entitlements.plist
vmnet=$work/$first/build/vmnet-helper/building/entitlements.plist
for file in "$out"/lib/* "$out"/libexec/* "$out"/bin/*; do
    case ${file##*/} in
        qemu-system-*) rights=(--entitlements "$hypervisor") ;;
        vmnet-helper)  rights=(--entitlements "$vmnet") ;;
        *)             rights=() ;;
    esac
    codesign --force --sign "${SIGN:--}" ${rights[@]+"${rights[@]}"} "$file" 2> /dev/null
done

# Nothing from elsewhere, and nothing for a newer macOS
bad=0
for file in "$out"/{bin,lib,libexec}/*; do
    others=$(otool -L "$file" | awk '/^\t/ { print $1 }' | grep -vE '^(@loader_path/|@rpath/|/usr/lib/|/System/)' || true)
    newer=$(otool -l "$file" | awk '$1 == "minos" && $2 + 0 > 26 { print $2 }' | sort -u)
    paths=$(strings -a "$file" | grep -E '^/(opt/local|opt/homebrew|usr/local)/(lib|bin)' | sort -u | head -3 || true)
    [ -z "$others$newer$paths" ] || { echo "${file#"$out"/}: $others $newer $paths" >&2; bad=1; }
done
du -sh "$out"
exit $bad
