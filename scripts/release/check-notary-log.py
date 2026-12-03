"""Check that Apple accepted the exact uploaded archive and that its ticket covers every signed executable.

Usage: check-notary-log.py <directory holding submission.json and notary-log.json> <archive> <Amid.app inside it>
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
archive = pathlib.Path(sys.argv[2])
if log.get("sha256", "").lower() != hashlib.sha256(archive.read_bytes()).hexdigest():
    raise SystemExit(f"The notary log's archive SHA-256 differs from {archive.name}")
print(f"Apple accepted the exact uploaded {archive.name}. Issues:", json.dumps(log.get("issues")))

app = pathlib.Path(sys.argv[3])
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
