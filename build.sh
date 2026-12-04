#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CLI_DIR="$SCRIPT_DIR/vmctl-cli"
APP_PROJECT="$SCRIPT_DIR/vmctl.xcodeproj"
RELEASE_DIR="$SCRIPT_DIR/Release"
TIMESTAMP="$(date +%Y%m%d-%H%M)"
DEST_DIR="$RELEASE_DIR/$TIMESTAMP"
ENTITLEMENTS="$SCRIPT_DIR/vmctl/vmctl.entitlements"

echo "==> Building vmctl-cli (universal binary)..."
cd "$CLI_DIR"
swift build -c release --arch x86_64 --arch arm64

# SwiftPM's output directory differs between Xcode releases
# (.build/apple/... in Xcode 26, .build/out/... in Xcode 27); the app's Copy
# Files phase expects .build/apple/Products/Release/vmctl-cli.
BUILT_BIN="$(swift build -c release --arch x86_64 --arch arm64 --show-bin-path)/vmctl-cli"
CLI_BIN="$CLI_DIR/.build/apple/Products/Release/vmctl-cli"
if [ ! -f "$BUILT_BIN" ]; then
    echo "ERROR: vmctl-cli binary not found at $BUILT_BIN"
    exit 1
fi
if [ "$BUILT_BIN" != "$CLI_BIN" ]; then
    mkdir -p "$(dirname "$CLI_BIN")"
    cp "$BUILT_BIN" "$CLI_BIN"
fi
echo "    vmctl-cli built: $(file "$CLI_BIN" | sed 's/.*: //')"

echo "==> Signing vmctl-cli with entitlements..."
codesign --force --sign - --entitlements "$ENTITLEMENTS" "$CLI_BIN"
echo "    Entitlements applied:"
codesign -d --entitlements - "$CLI_BIN" 2>&1 | grep -A999 '<?xml' || true

echo "==> Building vmctl.app..."
cd "$SCRIPT_DIR"
xcodebuild \
    -project "$APP_PROJECT" \
    -scheme vmctl \
    -configuration Release \
    -derivedDataPath "$SCRIPT_DIR/.build/xcode" \
    clean build \
    | tail -1

BUILD_DIR="$SCRIPT_DIR/.build/xcode/Build/Products/Release"
APP_PATH="$BUILD_DIR/vmctl.app"

if [ ! -d "$APP_PATH" ]; then
    echo "ERROR: vmctl.app not found at $APP_PATH"
    exit 1
fi

echo "==> Copying to $DEST_DIR..."
mkdir -p "$DEST_DIR"
cp -R "$APP_PATH" "$DEST_DIR/"
cp "$CLI_BIN" "$DEST_DIR/vmctl"

echo ""
echo "==> Build complete"
echo "    $DEST_DIR/vmctl.app"
echo "    $DEST_DIR/vmctl"
echo "    $(du -sh "$DEST_DIR" | cut -f1) total"
