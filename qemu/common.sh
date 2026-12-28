# For the build scripts here: where things are, and compiling for one of the
# two processors, whichever this Mac has. Sourced, after setting "arch".

minimum=26.0                            # the macOS that vmctl needs
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$here/.work
downloads=$work/downloads
tools=${TOOLS:-/opt/local}              # MacPorts: only programs, no libraries
python=$tools/bin/python3.14

case $arch in
    arm64)  processor=aarch64 ;;
    x86_64) processor=x86_64 ;;
    *) echo "arm64 or x86_64?" >&2; exit 2 ;;
esac
host=$processor-apple-darwin
machine=$(uname -m)
[ "$machine" = arm64 ] && build=aarch64-apple-darwin || build=$machine-apple-darwin

prefix=$work/$arch/prefix
objects=$work/$arch/build
mkdir -p "$prefix/lib/pkgconfig" "$objects" "$work/$arch/bin"

# "python3" is to be the one with the modules that the builds import
ln -sf "$python" "$work/$arch/bin/python3"
export PATH=$work/$arch/bin:$prefix/bin:$tools/bin:$tools/sbin:/usr/bin:/bin:/usr/sbin:/sbin
export MACOSX_DEPLOYMENT_TARGET=$minimum
export PKG_CONFIG_LIBDIR=$prefix/lib/pkgconfig:$prefix/share/pkgconfig PKG_CONFIG_PATH=
SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
export SDKROOT
export CC="/usr/bin/clang -arch $arch" CXX="/usr/bin/clang++ -arch $arch" OBJC="/usr/bin/clang -arch $arch"
export CFLAGS="-O2 -I$prefix/include" CXXFLAGS="-O2 -I$prefix/include" OBJCFLAGS="-O2 -I$prefix/include"
export LDFLAGS="-L$prefix/lib -Wl,-headerpad_max_install_names"
jobs=$(sysctl -n hw.ncpu)

# meson: always as a cross build, so that both processors get the same
cat > "$work/$arch/meson.ini" <<EOF
[binaries]
c = ['/usr/bin/clang', '-arch', '$arch']
cpp = ['/usr/bin/clang++', '-arch', '$arch']
objc = ['/usr/bin/clang', '-arch', '$arch']
ar = '/usr/bin/ar'
strip = '/usr/bin/strip'
pkg-config = '$tools/bin/pkg-config'
[built-in options]
c_args = ['-I$prefix/include']
cpp_args = ['-I$prefix/include']
c_link_args = ['-L$prefix/lib', '-Wl,-headerpad_max_install_names']
cpp_link_args = ['-L$prefix/lib', '-Wl,-headerpad_max_install_names']
[properties]
needs_exe_wrapper = $([ "$arch" = "$machine" ] && echo false || echo true)
[host_machine]
system = 'darwin'
subsystem = 'macos'
cpu_family = '$processor'
cpu = '$processor'
endian = 'little'
EOF

# macOS has zlib, but nothing that tells pkg-config
cat > "$prefix/lib/pkgconfig/zlib.pc" <<EOF
Name: zlib
Description: the one in macOS
Version: 1.2.12
Libs: -lz
EOF
