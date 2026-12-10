#!/bin/bash
# Builds the app and packages it as build/PDFEdit.dmg (drag PDFEdit onto Applications to install).
set -euo pipefail
cd "$(dirname "$0")"

./build.sh
STAGE="build/dmg"
DMG="build/PDFEdit.dmg"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R build/PDFEdit.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "PDFEdit" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$STAGE"

echo "Created $DMG"
