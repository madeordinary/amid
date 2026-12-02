#!/bin/bash
# Usage: scripts/release/sign.sh <Amid.app from scripts/package.sh> <new work directory>
# Signs a copy with Developer ID, inside-out, and zips it for notarization.
# Needs AMID_SIGNING_IDENTITY (certificate name or SHA-1) and AMID_TEAM_ID.
set -euo pipefail
: "${AMID_SIGNING_IDENTITY:?Set AMID_SIGNING_IDENTITY}" "${AMID_TEAM_ID:?Set AMID_TEAM_ID}"
here="$(cd "$(dirname "$0")" && pwd)"
source_app="$(cd "$1" && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
test ! -e "$2"
mkdir -p "$2/staging"
work="$(cd "$2" && pwd)"
app="$work/staging/Amid.app"
fixture="$app/Contents/Resources/DevelopmentFixture/AmidFixture"
framework="$app/Contents/Frameworks/Sparkle.framework"
/usr/bin/ditto "$source_app" "$app"
/usr/bin/xattr -cr "$app"
python3 "$here/check-bundle.py" "$app"
# Drop the build machine's Xcode search paths; keep @executable_path/../Frameworks for Sparkle.
for macho in "$app/Contents/MacOS/Amid" "$fixture"; do
    /usr/bin/otool -l "$macho" | awk '$1 == "path" && $2 ~ /^\/Applications\/Xcode/ { print $2 }' | while read -r rpath; do
        /usr/bin/install_name_tool -delete_rpath "$rpath" "$macho"
        echo "Removed build-toolchain search path $rpath from ${macho##*/}"
    done
done
sign=(/usr/bin/codesign --force --options runtime --timestamp --sign "$AMID_SIGNING_IDENTITY")
# Sparkle's helpers first, without entitlements, as Sparkle's code-signing guide shows; then the framework.
"${sign[@]}" "$framework/Versions/B/Autoupdate"
"${sign[@]}" "$framework/Versions/B/Updater.app"
"${sign[@]}" "$framework"
# The fixture's pins must describe its final signed bytes, and are sealed into the app's signature below.
"${sign[@]}" --identifier com.madeordinary.amid.fixture "$fixture"
/usr/bin/shasum -a 256 "$fixture" | awk '{print $1}' > "${fixture%/*}/sha256.txt"
/usr/bin/codesign -d --verbose=4 "$fixture" 2> "$work/fixture-signature.txt"
awk -F= '/^CDHash=/{print $2}' "$work/fixture-signature.txt" > "${fixture%/*}/cdhash.txt"
grep -Eqx '[0-9a-f]{40}' "${fixture%/*}/cdhash.txt"
grep -Eqx '[0-9a-f]{64}' "${fixture%/*}/sha256.txt"
"${sign[@]}" "$app"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
python3 "$here/check-bundle.py" "$app" signed
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")"
/usr/bin/ditto -c -k --keepParent "$app" "$work/Amid-$version-build$build-submission.zip"
/usr/bin/shasum -a 256 "$work/Amid-$version-build$build-submission.zip"
