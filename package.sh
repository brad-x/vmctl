#!/bin/bash
# Makes a release of the self-contained vmctl: ./package.sh <version> [arm64|x86_64]
#
# Release/<version> gets, always together:
#   vmctl-<version>.pkg            the installer: the app and the vmctl command
#   vmctl-<version>.zip            only the app
#   vmctl-<version>-sources.tar    the source of everything in them
#   SHA256SUMS
#
# Both processors, unless one is named. SIGN names a certificate; without one
# the signature is ad hoc, and macOS asks before it opens the app.
set -euo pipefail
version=${1:?which version?} only=${2:-}
cd "$(dirname "$0")"
root=$PWD
archs=${only:-arm64 x86_64}
release=$root/Release/$version
stage=$root/.build/package
sign=${SIGN:--}
mkdir -p .build

# The source archive is what is committed
if [ -n "$(git status --porcelain)" ]; then
    [ -n "${TRIAL:-}" ] || { echo "commit your changes first, or set TRIAL=1" >&2; exit 1; }
    echo "Trial: the source archive won't have the changes that aren't committed" >&2
fi

echo "==> QEMU and its libraries"
for arch in $archs; do qemu/build.sh "$arch" > "qemu/.work/build-$arch.log" 2>&1 \
    || { tail -30 "qemu/.work/build-$arch.log" >&2; exit 1; }; done
qemu/bundle.sh "${only:-universal}"

echo "==> vmctl"
flags=(); for arch in $archs; do flags+=(--arch "$arch"); done
(cd vmctl-cli && swift build -c release "${flags[@]}" 2>&1 | tail -1)
built=$(cd vmctl-cli && swift build -c release "${flags[@]}" --show-bin-path)/vmctl-cli
cli=vmctl-cli/.build/apple/Products/Release/vmctl-cli       # where the project looks for it
mkdir -p "${cli%/*}"
[ "$built" -ef "$cli" ] || cp "$built" "$cli"
xcodebuild -project vmctl.xcodeproj -scheme vmctl -configuration Release \
    -derivedDataPath .build/xcode ARCHS="$archs" ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO MARKETING_VERSION="$version" \
    CURRENT_PROJECT_VERSION="$(git rev-list --count HEAD)" build > .build/xcodebuild.log 2>&1 \
    || { grep -E 'error|FAILED' .build/xcodebuild.log >&2; exit 1; }

echo "==> The app"
rm -rf "$stage" "$release"; mkdir -p "$stage/apps/Applications" "$stage/command/usr/local/bin" "$release"
app=$stage/apps/Applications/vmctl.app
cp -R .build/xcode/Build/Products/Release/vmctl.app "$app"
resources=$app/Contents/Resources
cp -R qemu/.work/bundle "$resources/qemu"
qemu/licenses.sh "$resources/licenses" "${archs%% *}"
# macOS shows this in the About window
cat > "$resources/Credits.html" <<EOF
<style>body { font: 11px -apple-system; text-align: center } @media (prefers-color-scheme: dark) { body { color: #ddd } }</style>
<p>vmctl runs QEMU, which is free software under the GNU General Public License, version 2,
with changes by the vmctl project. It uses:</p>
<p>$(cd "$resources/licenses" && ls | sed 's/^angle-/ANGLE: /; s/^HybridHypervisor-/HybridHypervisor: /' | paste -sd, - | sed 's/,/, /g')</p>
<p>Their licences are in the app, in Contents/Resources/licenses. The source of all of it is in
vmctl-$version-sources.tar, where you got vmctl.</p>
EOF
codesign --force --sign "$sign" --entitlements vmctl/vmctl.entitlements "$app/Contents/MacOS/vmctl-cli"
codesign --force --sign "$sign" --entitlements vmctl/vmctl.entitlements "$app"
codesign --verify --strict "$app"

echo "==> Packages"
ditto -c -k --keepParent "$app" "$release/vmctl-$version.zip"
ln -s /Applications/vmctl.app/Contents/MacOS/vmctl-cli "$stage/command/usr/local/bin/vmctl"
pkgbuild --analyze --root "$stage/apps" "$stage/apps.plist" > /dev/null
# Install to /Applications, not over a copy found elsewhere
plutil -replace 0.BundleIsRelocatable -bool NO "$stage/apps.plist"
pkgbuild --quiet --root "$stage/apps" --component-plist "$stage/apps.plist" \
    --identifier com.brad-x.vmctl.app --version "$version" "$stage/app.pkg"
pkgbuild --quiet --root "$stage/command" --identifier com.brad-x.vmctl.command --version "$version" "$stage/command.pkg"
cat > "$stage/distribution.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>vmctl $version</title>
    <options customize="allow" require-scripts="false" hostArchitectures="${archs// /,}"/>
    <domains enable_localSystem="true"/>
    <volume-check><allowed-os-versions><os-version min="26.0"/></allowed-os-versions></volume-check>
    <choices-outline><line choice="app"/><line choice="command"/></choices-outline>
    <choice id="app" title="vmctl" description="The app, with QEMU." enabled="false"><pkg-ref id="com.brad-x.vmctl.app"/></choice>
    <choice id="command" title="The vmctl command" description="A link in /usr/local/bin, for the Terminal."><pkg-ref id="com.brad-x.vmctl.command"/></choice>
    <pkg-ref id="com.brad-x.vmctl.app" version="$version">app.pkg</pkg-ref>
    <pkg-ref id="com.brad-x.vmctl.command" version="$version">command.pkg</pkg-ref>
</installer-gui-script>
EOF
productbuild --quiet --distribution "$stage/distribution.xml" --package-path "$stage" "$release/vmctl-$version.pkg"
qemu/sources.sh "$version" "$release"
(cd "$release" && shasum -a 256 vmctl-* > SHA256SUMS)
ls -lh "$release"
