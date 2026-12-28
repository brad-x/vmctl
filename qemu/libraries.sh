#!/bin/bash
# Builds what QEMU needs, and the programs that vmctl runs beside it, from the
# sources in sources.list:  ./libraries.sh arm64|x86_64 [name...]
#
# Everything goes to .work/<processor>/prefix. What is there already isn't
# built again, unless named. Logs are in .work/<processor>/build.
set -euo pipefail
arch=${1:-$(uname -m)}; shift || true
. "$(dirname "$0")/common.sh"
only=("$@")

# unpack <name> [folder]: into the build folder, with our patches
unpack() {
    local target=${2:-$objects/$1} address patch
    address=$(awk -v name="$1" '$1 == name { print $4 }' "$here/sources.list")
    rm -rf "$target"; mkdir -p "$target"
    tar -xf "$downloads/${address##*/}" -C "$target" --strip-components 1
    for patch in "$here/patches/$1"/*.{diff,patch}; do
        [ -f "$patch" ] || continue
        # Some of them name the files without a folder in front
        if patch -d "$target" -p1 --dry-run -s -f < "$patch" > /dev/null 2>&1
        then patch -d "$target" -p1 -s < "$patch"
        else patch -d "$target" -p0 -s < "$patch"; fi
    done
}

configure() {
    ./configure --prefix="$prefix" --build="$build" --host="$host" \
        --disable-static --enable-shared --disable-dependency-tracking "$@"
}
install() { make -j"$jobs" && make install; }
with_meson() {
    meson setup out --cross-file "$work/$arch/meson.ini" --prefix "$prefix" --libdir lib \
        --buildtype release --wrap-mode nodownload -Ddefault_library=shared "$@"
    ninja -C out install
}
with_cmake() {
    cmake -S . -B out -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DCMAKE_INSTALL_NAME_DIR="$prefix/lib" -DCMAKE_PREFIX_PATH="$prefix" \
        -DCMAKE_C_COMPILER=/usr/bin/clang -DCMAKE_CXX_COMPILER=/usr/bin/clang++ \
        -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_SYSTEM_NAME=Darwin \
        -DCMAKE_SYSTEM_PROCESSOR="$arch" -DCMAKE_IGNORE_PREFIX_PATH="$tools" "$@"
    ninja -C out install
}

build_gettext() {                       # libintl, for glib
    cd gettext-runtime
    configure --disable-java --disable-csharp --disable-libasprintf --with-included-gettext
    make -C intl -j"$jobs"
    make -C intl install
}
build_libffi() { configure --disable-docs; install; }
build_pcre2() { configure --enable-jit; install; }
build_glib() {
    with_meson -Dtests=false -Dintrospection=disabled -Dman-pages=disabled -Ddocumentation=false \
        -Dnls=disabled -Ddtrace=disabled -Dsysprof=disabled
}
build_pixman() { with_meson -Dtests=disabled -Ddemos=disabled -Dgtk=disabled -Dlibpng=disabled -Dopenmp=disabled; }
build_dtc() {                           # libfdt only
    sed -i '' 's/-Werror//' Makefile
    gmake NO_PYTHON=1 NO_YAML=1 CC="$CC" libfdt
    cp libfdt/{fdt,libfdt,libfdt_env}.h "$prefix/include/"
    local library; library=$(find libfdt -name '*.dylib*' -type f | head -1)
    cp "$library" "$prefix/lib/libfdt.1.dylib"
    install_name_tool -id "$prefix/lib/libfdt.1.dylib" "$prefix/lib/libfdt.1.dylib"
    ln -sf libfdt.1.dylib "$prefix/lib/libfdt.dylib"
}
build_zstd() {
    gmake -C lib -j"$jobs" PREFIX="$prefix" UNAME_TARGET_SYSTEM=Darwin install-shared install-includes install-pc
    install_name_tool -id "$prefix/lib/libzstd.1.dylib" "$prefix/lib/libzstd.1.dylib"
}
build_libpng() { configure --disable-tools --disable-tests; install; }
# Without public keys it needs no GMP: QEMU only uses ciphers and hashes here
build_nettle() {
    ./configure --prefix="$prefix" --libdir="$prefix/lib" --build="$build" --host="$host" \
        --disable-static --disable-public-key --disable-documentation --disable-openssl
    install
}
build_libslirp() { with_meson; }
build_spice-protocol() { with_meson; }       # headers, for sharing the clipboard
build_libusb() { configure; install; }
build_openssl() {                       # libcrypto, for the TPM
    ./Configure "darwin64-$arch-cc" --prefix="$prefix" --libdir=lib --openssldir=/private/etc/ssl \
        shared no-tests no-docs no-apps no-legacy no-engine no-module
    make -j"$jobs"
    make install_dev
}
build_json-glib() { with_meson -Dintrospection=disabled -Ddocumentation=disabled -Dman=false -Dtests=false -Dnls=disabled -Dconformance=false; }
build_libtpms() {
    NOCONFIGURE=1 ./autogen.sh
    configure --with-openssl --with-tpm2
    install
}
build_swtpm() {
    # libtasn1 is for swtpm_cert, which vmctl doesn't use
    sed -i '' 's/^LIBTASN1_LIBS=.*/LIBTASN1_LIBS=/' configure.ac
    NOCONFIGURE=1 ./autogen.sh
    configure --with-openssl --without-gnutls --without-cuse --without-seccomp --without-selinux --disable-tests
    make -C include -j"$jobs"
    make -C src/swtpm -j"$jobs" install
}
build_vmnet-helper() { with_meson; }
build_angle() {
    local part folder
    while read -r part _; do
        [[ $part == angle/* ]] || continue
        folder=${part#angle/}
        unpack "$part" "$PWD/$folder"
    done < "$here/sources.list"
    local patches=$here/patches/angle
    for part in "$patches"/after/*.diff; do patch -p0 -s < "$part"; done
    cp "$patches/gclient_args.gni" build/config/
    sed -i '' 's/@COMMIT_POSITION@/29252/' src/commit_id.py

    # The shaders are compiled with Xcode's Metal toolchain, which is a
    # download of its own: xcodebuild -downloadComponent MetalToolchain.
    # Where xcrun can't find it, one linked in /Library/Developer is used.
    cat > shim/xcrun <<'EOF'
#!/bin/sh
shared=/Library/Developer/Toolchains/Metal.xctoolchain/usr/bin
case "$1" in metal|metallib|metal-ar)
    unset SDKROOT
    if ! /usr/bin/xcrun metal --version > /dev/null 2>&1 && [ -x "$shared/$1" ]; then
        t=$1; shift; exec "$shared/$t" "$@"
    fi ;;
esac
exec /usr/bin/xcrun "$@"
EOF
    chmod +x shim/xcrun
    local cpu; [ "$arch" = arm64 ] && cpu=arm64 || cpu=x64
    export ANGLE_UPSTREAM_HASH=a9d273575638 PATH=$PWD/shim:$PATH
    export CC="/usr/bin/clang" CXX="/usr/bin/clang++ -I$PWD/shim/include/include -Wl,-headerpad_max_install_names"
    gn gen --script-executable="$python" --args="
        target_cpu=\"$cpu\" mac_sdk_min=\"$minimum\" mac_deployment_target=\"$minimum\"
        install_prefix=\"$prefix\" is_official_build=true is_clang=false
        treat_warnings_as_errors=false fatal_linker_warnings=false use_custom_libcxx=false
        enable_rust=false angle_build_tests=false angle_enable_vulkan=false angle_enable_metal=true" out
    ninja -C out angle
    ninja -C out install_angle
    local library
    for library in EGL GLESv2 GLESv1_CM; do
        install_name_tool -id "$prefix/lib/lib$library.dylib" "$prefix/lib/lib$library.dylib"
    done
    install_name_tool -change ./libGLESv2.dylib "$prefix/lib/libGLESv2.dylib" "$prefix/lib/libGLESv1_CM.dylib"
    rm -rf "$prefix"/include/{CL,GLX,WGL,GLSLANG,vulkan,platform}
    sed -i '' "s|^prefix=.*|prefix=$prefix|" "$prefix"/lib/pkgconfig/{egl,gles*}*.pc
}
build_libepoxy() { with_meson -Degl=yes -Dx11=false -Dglx=no -Dtests=false; }
build_vulkan-headers() { with_cmake; }
build_vulkan-loader() { with_cmake -DBUILD_TESTS=OFF -DFALLBACK_DATA_DIRS=/usr/local/share:/usr/share; }
build_moltenvk() {
    local from=MoltenVK/dylib/macOS
    lipo -thin "$arch" $from/libMoltenVK.dylib -output "$prefix/lib/libMoltenVK.dylib"
    install_name_tool -id "$prefix/lib/libMoltenVK.dylib" "$prefix/lib/libMoltenVK.dylib"
    mkdir -p "$prefix/share/vulkan/icd.d"
    sed 's|"\./libMoltenVK|"../../../lib/libMoltenVK|' $from/MoltenVK_icd.json \
        > "$prefix/share/vulkan/icd.d/MoltenVK_icd.json"
}
build_virglrenderer() {                 # as UTM builds it, without Direct3D
    with_meson -Dplatforms=egl -Dvenus=true -Dvulkan-dload=false -Drender-server-mode=process \
        -Dneptune=false -Dcheck-gl-errors=false -Dtests=false
}

"$here/fetch.sh"
for name in gettext libffi pcre2 glib pixman dtc zstd libpng nettle libslirp libusb spice-protocol \
            openssl json-glib libtpms swtpm vmnet-helper \
            angle libepoxy vulkan-headers vulkan-loader moltenvk virglrenderer; do
    stamp=$prefix/.built-$name
    # Built from this very archive?
    now=$(awk -v name="$name" '$1 == name { print $3 }' "$here/sources.list")
    if [ ${#only[@]} -gt 0 ]; then [[ " ${only[*]} " == *" $name "* ]] || continue
    elif [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$now" ]; then continue; fi
    echo "==> $name ($arch)"
    log=$objects/$name.log
    # Not inside an "if": bash would then go on after a step that failed
    set +e
    ( set -e; unpack "$name"; cd "$objects/$name"; "build_$name" ) > "$log" 2>&1
    status=$?
    set -e
    if [ $status != 0 ]; then
        tail -30 "$log" >&2; echo "$name failed: $log" >&2; exit 1
    fi
    echo "$now" > "$stamp"
done
