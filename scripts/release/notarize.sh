#!/bin/bash
# Usage: scripts/release/notarize.sh <work directory from sign.sh>
# Submits the signed ZIP and checks Apple's log. Authenticates with an App Store Connect API key passed by path only:
# AMID_NOTARY_KEY_PATH, AMID_NOTARY_KEY_ID and AMID_NOTARY_ISSUER. Never print or copy the key file.
set -euo pipefail
: "${AMID_NOTARY_KEY_PATH:?Set AMID_NOTARY_KEY_PATH}" "${AMID_NOTARY_KEY_ID:?Set AMID_NOTARY_KEY_ID}" "${AMID_NOTARY_ISSUER:?Set AMID_NOTARY_ISSUER}"
here="$(cd "$(dirname "$0")" && pwd)"
work="$(cd "$1" && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
key=(--key "$AMID_NOTARY_KEY_PATH" --key-id "$AMID_NOTARY_KEY_ID" --issuer "$AMID_NOTARY_ISSUER")
zip=("$work"/Amid-*-submission.zip)
test "${#zip[@]}" -eq 1 && test -f "${zip[0]}"
# The submission ID is saved only once Apple returns one, so a rerun after a dropped connection or a timeout resumes
# waiting on the same submission instead of uploading again or refusing to start.
if [ ! -s "$work/submission-id.txt" ]; then
    xcrun notarytool submit "${zip[0]}" "${key[@]}" --output-format json > "$work/submit.json.partial"
    python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["id"])' "$work/submit.json.partial" > "$work/submission-id.txt.partial"
    mv "$work/submission-id.txt.partial" "$work/submission-id.txt"
    rm -f "$work/submit.json.partial"
fi
id="$(cat "$work/submission-id.txt")"
xcrun notarytool wait "$id" "${key[@]}" --timeout 45m --output-format json > "$work/submission.json.partial"
mv "$work/submission.json.partial" "$work/submission.json"
cat "$work/submission.json"; echo
xcrun notarytool log "$id" "${key[@]}" "$work/notary-log.json"
python3 "$here/check-notary-log.py" "$work"
