#!/usr/bin/env bash
set -euo pipefail

# Build patched LICEcap (ReaCap.app) on macOS from upstream source + ReaCap/source/licecap-silent.patch.
# Produces ReaCap/ReaCap.app (universal arm64 + x86_64, ad-hoc signed).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="${1:-/tmp/licecap-macos-build}"

rm -rf "$BUILD_DIR"
git clone --depth 1 https://github.com/justinfrankel/licecap.git "$BUILD_DIR"
cd "$BUILD_DIR"

# WDL is required alongside licecap/
git clone --depth 1 https://github.com/justinfrankel/WDL.git WDL

# Apply ReaCap patch (ignore CRLF differences)
git apply --ignore-whitespace "$SCRIPT_DIR/licecap-silent.patch"

# Regenerate SWELL macOS dialog resources from patched licecap.rc
php WDL/swell/swell_resgen.php licecap/licecap.rc

# Build universal binary with Xcode
xcodebuild \
  -project licecap/licecap.xcodeproj \
  -target licecap \
  -configuration Release \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO \
  MACOSX_DEPLOYMENT_TARGET=11.0 \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  SYMROOT="$BUILD_DIR/build"

rm -rf "$OUT_DIR/ReaCap.app"
cp -R "$BUILD_DIR/build/Release/licecap.app" "$OUT_DIR/ReaCap.app"
codesign --force --deep --sign - "$OUT_DIR/ReaCap.app"
echo "Built $OUT_DIR/ReaCap.app"
