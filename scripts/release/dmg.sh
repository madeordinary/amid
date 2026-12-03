#!/bin/bash
# Usage: scripts/release/dmg.sh <work directory from sign.sh> <release directory from finish.sh>
# Puts the stapled Amid.app in Amid.dmg with Finder's drag-to-Applications window, signs the image with Developer ID,
# notarizes and staples it, verifies a mounted copy with Gatekeeper, and writes SHA256SUMS for Amid.dmg, the one
# release asset people download and Sparkle installs. Needs AMID_SIGNING_IDENTITY, AMID_TEAM_ID and the AMID_NOTARY_*
# variables notarize.sh reads. Rerun the same command to resume: a signed image already in <work>/dmg is reused, never
# rebuilt, so its saved notarization submission stays valid. Making the image needs a logged-in session (make-dmg.sh).
set -euo pipefail
: "${AMID_SIGNING_IDENTITY:?Set AMID_SIGNING_IDENTITY}" "${AMID_TEAM_ID:?Set AMID_TEAM_ID}"
here="$(cd "$(dirname "$0")" && pwd)"
work="$(cd "$1" && pwd)"
release="$(cd "$2" && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
bundle="$release/Amid.app"
state="$work/dmg"
image="$state/Amid.dmg"
scratch=""
mount=""
locks=()
cleanup() {
    set +e  # Every step below runs even if an earlier one fails.
    local detached=1
    if [ -n "$mount" ]; then
        hdiutil detach -quiet "$mount" 2>/dev/null || hdiutil detach -quiet -force "$mount" 2>/dev/null || detached=""
    fi
    if [ -z "$detached" ]; then
        echo "Left $scratch in place because $mount is still attached." >&2
    elif [ -n "$scratch" ]; then
        rm -rf "$scratch" || true
    fi
    if [ "${#locks[@]}" -gt 0 ]; then
        rm -f "$release/.Amid.dmg.partial" "$release/.SHA256SUMS.partial"
        for lock in "${locks[@]}"; do rm -f "$lock/pid"; rmdir "$lock"; done
    fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
# One run at a time per release directory and per work directory: two runs could otherwise pair one run's checksum
# with the other's image, or overwrite an image after its notarization ID was saved. A lock whose run no longer
# exists, after a crash or a restart, is replaced.
take_lock() {
    local holder
    if ! mkdir "$1" 2>/dev/null; then
        holder="$(cat "$1/pid" 2>/dev/null || true)"
        if [ -n "$holder" ] && ps -p "$holder" >/dev/null 2>&1; then
            echo "Another dmg.sh run (process $holder) holds $1." >&2
            exit 1
        fi
        # Reclaim only a lock folder holding nothing but a stale pid file; anything else is left for a person.
        rm -f "$1/pid"
        rmdir "$1" 2>/dev/null || { echo "$1 is not a dmg.sh lock; remove it by hand." >&2; exit 1; }
        mkdir "$1"
    fi
    locks+=("$1")
    echo $$ > "$1/pid"
}
mkdir -p "$state"
take_lock "$release/.dmg.lock"
take_lock "$state/.lock"
test ! -e "$release/Amid.dmg"
python3 "$here/check-bundle.py" "$bundle" signed
xcrun stapler validate "$bundle"
# The release app must be the one Apple accepted for this work directory, so the image and its evidence stay together.
zip=("$work"/Amid-*-submission.zip)
test "${#zip[@]}" -eq 1
test -f "${zip[0]}"
python3 "$here/check-notary-log.py" "$work" "${zip[0]}" "$bundle"
identifier=com.madeordinary.amid.diskimage
requirement="identifier \"$identifier\" and anchor apple generic and certificate leaf[subject.OU] = \"$AMID_TEAM_ID\" \
and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
scratch="$(mktemp -d "$state/.scratch.XXXXXX")"

if [ ! -f "$image" ]; then
    version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$bundle/Contents/Info.plist")"
    build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$bundle/Contents/Info.plist")"
    kind="Amid"
    if /usr/libexec/PlistBuddy -c 'Print :AmidReleaseChannel' "$bundle/Contents/Info.plist" >/dev/null 2>&1; then
        kind="This development preview"
    fi
    stage="$scratch/stage"
    mkdir "$stage"
    /usr/bin/ditto "$bundle" "$stage/Amid.app"
    ln -s /Applications "$stage/Applications"
    cat > "$stage/Read Me First.txt" <<README
Amid ${version} (build ${build})

${kind} needs an Apple silicon Mac with macOS 15 or later.

Drag Amid into Applications and open it from there. It appears in the menu bar
and asks how much history to keep. Nothing is measured until you choose.

To update by hand, quit Amid (Quit is in its menu panel), then drag the new copy
over the one in Applications. Your history, preferences and the names you give
apps are stored separately from the app, so they stay.

Amid can also check for and install updates from Settings. It makes no network
request until you click Check Now or turn on weekly checks.

Source, privacy details and release notes: https://github.com/madeordinary/amid
README
    "$here/make-dmg.sh" "$stage" Amid "$scratch/Amid.dmg"
    /usr/bin/codesign --force --sign "$AMID_SIGNING_IDENTITY" --timestamp --identifier "$identifier" "$scratch/Amid.dmg"
    mv "$scratch/Amid.dmg" "$image"
fi
/usr/bin/codesign --verify --strict --verbose=2 -R="$requirement" "$image"
hdiutil verify -quiet "$image"
"$here/notarize.sh" "$state" "$image" "$bundle"

# Staple a copy, so an interrupted run resumes from the exact image Apple accepted.
cp "$image" "$scratch/Amid.dmg"
xcrun stapler staple "$scratch/Amid.dmg"
xcrun stapler validate "$scratch/Amid.dmg"
/usr/bin/codesign --verify --strict --verbose=2 -R="$requirement" "$scratch/Amid.dmg"
/usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$scratch/Amid.dmg"
mkdir "$scratch/mount"
mount="$scratch/mount"  # Set before attaching, so an interruption during the attach still detaches it.
hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$mount" "$scratch/Amid.dmg" >/dev/null
ls -la "$mount"
python3 "$here/check-bundle.py" "$mount/Amid.app" signed
xcrun stapler validate "$mount/Amid.app"
/usr/sbin/spctl --assess --type execute --verbose=4 "$mount/Amid.app"
/usr/bin/syspolicy_check distribution "$mount/Amid.app"
python3 "$here/compare-bundles.py" "$bundle" "$mount/Amid.app"
test "$(readlink "$mount/Applications")" = /Applications
test -s "$mount/Read Me First.txt"
test -s "$mount/.DS_Store"
test -s "$mount/.background/background.tiff"
# Spotlight or Gatekeeper can briefly hold the volume after the scans above.
for attempt in 1 2 3 4 5; do
    if hdiutil detach -quiet "$mount"; then mount=""; break; fi
    [ "$attempt" = 5 ] && { echo "Couldn't eject the verified image." >&2; exit 1; }
    sleep 2
done
(cd "$scratch" && /usr/bin/shasum -a 256 Amid.dmg > SHA256SUMS)
# Copy under temporary names on the release volume and check the copy before renaming. Amid.dmg goes last: its
# presence marks a finished release, and an interrupted run can resume until then.
cp "$scratch/SHA256SUMS" "$release/.SHA256SUMS.partial"
cp "$scratch/Amid.dmg" "$release/.Amid.dmg.partial"
(cd "$release" && sed 's/  Amid\.dmg$/  .Amid.dmg.partial/' .SHA256SUMS.partial | /usr/bin/shasum -a 256 -c -)
mv "$release/.SHA256SUMS.partial" "$release/SHA256SUMS"
mv "$release/.Amid.dmg.partial" "$release/Amid.dmg"
cat "$release/SHA256SUMS"
