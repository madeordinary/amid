#!/bin/bash
# Usage: scripts/release/finish.sh <work directory after notarize.sh> <new release directory>
# Staples the ticket, makes the release ZIP, verifies a fresh extraction with Gatekeeper, and writes SHA256SUMS.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(cd "$1" && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
test ! -e "$2"
mkdir -p "$2"
release="$(cd "$2" && pwd)"
bundle="$release/Amid.app"
/usr/bin/ditto "$work/staging/Amid.app" "$bundle"
python3 "$here/check-bundle.py" "$bundle" signed
xcrun stapler staple "$bundle"
xcrun stapler validate "$bundle"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$bundle/Contents/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$bundle/Contents/Info.plist")"
name="Amid-$version-build$build-macOS-arm64.zip"
output="$(mktemp -d "$release/.verify.XXXXXXXX")"
/usr/bin/ditto -c -k --keepParent "$bundle" "$output/$name"
mkdir "$output/extraction"
/usr/bin/ditto -x -k "$output/$name" "$output/extraction"
extracted="$output/extraction/Amid.app"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$extracted"
python3 "$here/check-bundle.py" "$extracted" signed
xcrun stapler validate "$extracted"
/usr/sbin/spctl --assess --type execute --verbose=4 "$extracted"
/usr/bin/syspolicy_check distribution "$extracted"
mv "$output/$name" "$release/$name"
rm -rf "$output"
(cd "$release" && /usr/bin/shasum -a 256 "$name" > SHA256SUMS && cat SHA256SUMS)
