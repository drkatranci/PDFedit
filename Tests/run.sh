#!/bin/bash
# Usage: Tests/run.sh <input.pdf> <output-folder>
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
SOURCES=$(ls Sources/PDFEdit/*.swift | grep -v main.swift)
swiftc -swift-version 5 -module-name PDFEdit $SOURCES Tests/main.swift -o build/selftest
# NSDocument needs the document type declared in an Info.plist next to the binary.
rm -rf build/SelfTest.app && mkdir -p build/SelfTest.app/Contents/MacOS
cp Resources/Info.plist build/SelfTest.app/Contents/Info.plist
mv build/selftest build/SelfTest.app/Contents/MacOS/PDFEdit
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.pdfedit.PDFEdit.selftest" build/SelfTest.app/Contents/Info.plist
build/SelfTest.app/Contents/MacOS/PDFEdit "$@"
