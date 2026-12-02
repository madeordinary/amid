"""Check that Apple accepted the exact uploaded ZIP and that its ticket covers every signed executable.

Usage: check-notary-log.py <work directory from sign.sh>
"""
import hashlib
import json
import pathlib
import re
import subprocess
import sys

work = pathlib.Path(sys.argv[1])
submission = json.loads((work / "submission.json").read_text())
log = json.loads((work / "notary-log.json").read_text())
if log.get("jobId") != submission["id"] or log.get("status") != "Accepted":
    raise SystemExit(f"Not accepted for the expected submission: {log.get('status')}")
archives = list(work.glob("Amid-*-submission.zip"))
if len(archives) != 1 or log.get("sha256", "").lower() != hashlib.sha256(archives[0].read_bytes()).hexdigest():
    raise SystemExit("The notary log's archive SHA-256 differs from the submitted ZIP")
print("Apple accepted the exact uploaded ZIP. Issues:", json.dumps(log.get("issues")))

app = work / "staging/Amid.app"
framework = app / "Contents/Frameworks/Sparkle.framework"


def cdhash(path):
    out = subprocess.run(["/usr/bin/codesign", "-d", "--arch", "arm64", "--verbose=4", str(path)],
                         capture_output=True, text=True).stderr
    return re.search(r"^CDHash=([a-f0-9]{40})$", out, re.M)[1]


expected = {cdhash(path): name for path, name in [
    (app, "Amid"), (app / "Contents/Resources/DevelopmentFixture/AmidFixture", "AmidFixture"),
    (framework, "Sparkle"), (framework / "Versions/B/Autoupdate", "Autoupdate"),
    (framework / "Versions/B/Updater.app", "Updater"),
]}
matched = set()
for record in log.get("ticketContents", []):
    key = record.get("cdhash", "").lower()
    if key in expected and record.get("arch") == "arm64":
        print(f"{expected[key]} covered: {record.get('path')}")
        matched.add(key)
if matched != set(expected):
    raise SystemExit("The ticket does not cover every signed executable: " + ", ".join(expected[k] for k in set(expected) - matched))
