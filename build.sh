#!/bin/bash
# Builds build/PDFEdit.app as a universal app:
#   Intel (x86_64) for macOS 10.15 Catalina and later, Apple Silicon (arm64) for macOS 11 and later.
# Requires Xcode or the Xcode Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/PDFEdit.app"
OBJ="build/obj"
rm -rf "$APP" "$OBJ"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$OBJ"

FLAGS=(-swift-version 5 -O -module-name PDFEdit)
swiftc "${FLAGS[@]}" -target x86_64-apple-macos10.15 Sources/PDFEdit/*.swift -o "$OBJ/PDFEdit-x86_64"
swiftc "${FLAGS[@]}" -target arm64-apple-macos11.0 Sources/PDFEdit/*.swift -o "$OBJ/PDFEdit-arm64"
lipo -create "$OBJ/PDFEdit-x86_64" "$OBJ/PDFEdit-arm64" -output "$APP/Contents/MacOS/PDFEdit"

cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
rm -rf "$OBJ"

echo "Built $APP"
