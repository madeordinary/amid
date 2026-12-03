#!/bin/bash
# Usage: scripts/release/finish.sh <work directory after notarize.sh> <new release directory>
# Staples the ticket to a copy of the signed app and verifies it with Gatekeeper. dmg.sh then puts it in Amid.dmg.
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
/usr/bin/codesign --verify --deep --strict --verbose=2 "$bundle"
python3 "$here/check-bundle.py" "$bundle" signed
/usr/sbin/spctl --assess --type execute --verbose=4 "$bundle"
/usr/bin/syspolicy_check distribution "$bundle"
