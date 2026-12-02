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
# The submission ID is saved with the ZIP's SHA-256 only once Apple returns one, so a rerun after a dropped connection
# or a timeout resumes waiting on that submission. A different ZIP in the same directory is refused, never resumed.
digest="$(/usr/bin/shasum -a 256 "${zip[0]}" | awk '{print $1}')"
if [ ! -s "$work/submission-id.txt" ]; then
    xcrun notarytool submit "${zip[0]}" "${key[@]}" --output-format json > "$work/submit.json.partial"
    python3 -c 'import json, re, sys
i = json.load(open(sys.argv[1])).get("id") or ""
if not re.fullmatch(r"[0-9a-f-]{36}", i): raise SystemExit("notarytool returned no submission ID")
print(i, sys.argv[2])' "$work/submit.json.partial" "$digest" > "$work/submission-id.txt.partial"
    mv "$work/submission-id.txt.partial" "$work/submission-id.txt"
    rm -f "$work/submit.json.partial"
fi
read -r id saved_digest < "$work/submission-id.txt"
if [ "$saved_digest" != "$digest" ]; then
    echo "submission-id.txt belongs to a different ZIP; use a new work directory." >&2
    exit 1
fi
xcrun notarytool wait "$id" "${key[@]}" --timeout 45m --output-format json > "$work/submission.json.partial"
mv "$work/submission.json.partial" "$work/submission.json"
cat "$work/submission.json"; echo
xcrun notarytool log "$id" "${key[@]}" "$work/notary-log.json"
python3 "$here/check-notary-log.py" "$work"
