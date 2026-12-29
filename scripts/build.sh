#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
mkdir -p build dist

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
if [[ ! -d "$DEVELOPER_DIR" ]]; then
  echo "BLOCKED: Full Xcode is missing at $DEVELOPER_DIR." >&2
  exit 2
fi

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
NAME="LCWallpaperAddOn"
OUTPUT="$PROJECT_DIR/build/${NAME}.dylib"

xcrun --sdk iphoneos clang -target arm64-apple-ios15.0 -isysroot "$SDK_PATH" \
  -dynamiclib -fobjc-arc -fblocks -O2 -Wall -Wextra \
  -Wno-unused-parameter -Wno-deprecated-declarations \
  -framework Foundation -framework UIKit -framework PhotosUI -framework QuartzCore -framework CoreGraphics \
  -install_name "@rpath/${NAME}.dylib" \
  -Wl,-undefined,error Sources/LCWallpaperAddOn.m -o "$OUTPUT"

codesign --force --sign "-" --timestamp=none "$OUTPUT"
codesign --verify --strict --verbose=2 "$OUTPUT"
file "$OUTPUT"
xcrun lipo -archs "$OUTPUT"
cp "$OUTPUT" "$PROJECT_DIR/dist/${NAME}.dylib"
echo "BUILT $PROJECT_DIR/dist/${NAME}.dylib"
