#!/bin/bash
# Build vmctl for Linux: self-contained binaries for x86_64 and aarch64, in
# Release/linux. Runs in a swift container, so it needs docker.
set -euo pipefail

VERSION=6.2.4
SDK="swift-$VERSION-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz"
SDK_SHA256=24bdf84495dd31a6de2eb679647c1982b747bfbfe1a2060c779d84dcecd902a4

ROOT="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$ROOT/Release/linux"
docker run --rm -i -e SDK="$SDK" -e SDK_SHA256="$SDK_SHA256" -e VERSION="$VERSION" \
    -v "$ROOT:/src:ro" -v "$ROOT/Release/linux:/out" -v vmctl-swift-build:/build \
    "swift:$VERSION" bash -s <<'EOF'
set -euo pipefail
export HOME=/build/home
mkdir -p "$HOME"
swift sdk list | grep -q "$VERSION.*static-linux" || swift sdk install --checksum "$SDK_SHA256" \
    "https://download.swift.org/swift-$VERSION-release/static-sdk/swift-$VERSION-RELEASE/$SDK"
cd /src/vmctl-cli
swift test --scratch-path /build/test
for arch in x86_64 aarch64; do
    # -s: leave the symbols out
    swift build -c release --product vmctl-cli --swift-sdk "$arch-swift-linux-musl" \
        --scratch-path "/build/$arch" -Xlinker -s
    install -m 755 "/build/$arch/$arch-swift-linux-musl/release/vmctl-cli" "/out/vmctl-$arch"
done
ls -l /out
EOF
