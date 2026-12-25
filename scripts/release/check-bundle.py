"""Verify an Amid.app bundle before and after Developer ID signing.

Usage: check-bundle.py <Amid.app> [signed]

Checks the exact code inventory (Amid, the development fixture, and Sparkle's framework, Autoupdate and Updater),
that no file names a home folder, architectures, minimum macOS, imported libraries, search paths, the update settings in Info.plist and the fixture's
SHA-256 and CDHash pins. In signed mode it also requires Developer ID from AMID_TEAM_ID, the hardened runtime, a
secure timestamp and no entitlements on every signed item.
"""
import hashlib
import os
import pathlib
import plistlib
import re
import subprocess
import sys

root = pathlib.Path(__file__).resolve().parents[2]
app = pathlib.Path(sys.argv[1]).resolve(strict=True)
signed = len(sys.argv) > 2 and sys.argv[2] == "signed"


def require(value, reason):
    if not value:
        raise SystemExit(reason)


def run(*args):
    return subprocess.check_output([str(arg) for arg in args], stderr=subprocess.STDOUT, text=True)


info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
require(info == plistlib.loads((root / "Resources/Info.plist").read_bytes()), "Info.plist differs from Resources/Info.plist")
for key, value in {
    "CFBundleIdentifier": "com.madeordinary.amid", "CFBundleExecutable": "Amid", "LSMinimumSystemVersion": "15.0",
    "SUFeedURL": "https://raw.githubusercontent.com/madeordinary/amid/main/appcast.xml",
    "SURequireSignedFeed": True, "SUVerifyUpdateBeforeExtraction": True, "SUSignedFeedFailureExpirationInterval": 0,
    "SUEnableAutomaticChecks": False, "SUAllowsAutomaticUpdates": False, "SUAutomaticallyUpdate": False,
    "SUAllowsPackageUpdates": False,
    "SUEnableSystemProfiling": False,
}.items():
    require(info.get(key) == value and type(info.get(key)) is type(value), f"Unexpected {key}: {info.get(key)!r}")
require(re.fullmatch(r"[A-Za-z0-9+/]{43}=", info.get("SUPublicEDKey", "")), "Missing or malformed SUPublicEDKey")
# Stable builds omit the key and read Sparkle's default channel; any other value would match no feed item.
require(info.get("AmidReleaseChannel") in (None, "preview"), f"AmidReleaseChannel must be absent or preview: {info.get('AmidReleaseChannel')!r}")

contents = app / "Contents"
main = contents / "MacOS/Amid"
fixture_root = contents / "Resources/DevelopmentFixture"
fixture = fixture_root / "AmidFixture"
framework = contents / "Frameworks/Sparkle.framework"
sparkle = framework / "Versions/B/Sparkle"
autoupdate = framework / "Versions/B/Autoupdate"
updater_app = framework / "Versions/B/Updater.app"
updater = updater_app / "Contents/MacOS/Updater"

found = set()
home_folder = re.compile(rb"/Users/[^/\x00\s\"']+/")
for item in app.rglob("*"):
    if item.is_symlink():
        # Only the framework's own version links, each resolving inside the framework.
        require(framework in item.parents and framework.resolve() in item.resolve().parents, f"Unexpected symlink {item}")
        continue
    # Debug symbols name the build machine's home folder. Read every byte: `strings` skips parts of a Mach-O.
    if item.is_file():
        named = len(home_folder.findall(item.read_bytes()))
        require(not named, f"{item.relative_to(app)} names a home folder {named} times")
    if item.is_file() and "Mach-O" in run("/usr/bin/file", "-b", item):
        found.add(item)
require(found == {main, fixture, sparkle, autoupdate, updater}, f"Review code inventory: {sorted(map(str, found))}")
require(not (framework / "Versions/B/XPCServices").exists(), "Sparkle's XPC services must be removed; Amid is not sandboxed")
require((contents / "Resources/Sparkle-LICENSE.txt").is_file(), "Sparkle's license is missing")

allowed_rpaths = {"/usr/lib/swift", "@loader_path", "@executable_path/../Frameworks"}
for target in [main, fixture]:
    require(run("/usr/bin/lipo", "-archs", target).strip() == "arm64", f"Architecture: {target}")
    require(re.search(r"\bminos\s+15\.0(?:\.0)?\b", run("xcrun", "vtool", "-show-build", target)), f"Deployment target: {target}")
    linked = [row.strip().split(" (compatibility version", 1)[0] for row in run("/usr/bin/otool", "-L", target).splitlines()[1:]]
    permitted = ("/System/Library/", "/usr/lib/") + (("@rpath/Sparkle.framework/Versions/B/Sparkle",) if target == main else ())
    require(linked and all(name.startswith(permitted) for name in linked), f"Review imported libraries: {linked}")
    rpaths = re.findall(r"cmd LC_RPATH\n\s+cmdsize \d+\n\s+path (.+?) \(offset", run("/usr/bin/otool", "-l", target))
    if target == main:
        require("@executable_path/../Frameworks" in rpaths, "Amid cannot find Sparkle without @executable_path/../Frameworks")
    if signed:
        require(set(rpaths) <= allowed_rpaths, f"Unexpected release rpaths in {target.name}: {rpaths}")
    print(f"{target.name}: arm64, minimum macOS 15, rpaths {rpaths}")
for target in [sparkle, autoupdate, updater]:
    require("arm64" in run("/usr/bin/lipo", "-archs", target).split(), f"Architecture: {target}")

if signed:
    team = os.environ.get("AMID_TEAM_ID", "")
    require(re.fullmatch(r"[A-Z0-9]{10}", team), "Set AMID_TEAM_ID to the Developer ID team")
    requirement = (f'anchor apple generic and certificate leaf[subject.OU] = "{team}" '
                   "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists")
    for subject in [autoupdate, updater_app, framework, fixture, app]:
        run("/usr/bin/codesign", "--verify", "--strict", "-R=" + requirement, subject)
        display = run("/usr/bin/codesign", "-d", "--verbose=4", subject)
        for phrase in ["(runtime)", f"TeamIdentifier={team}", "Authority=Developer ID Application:", "Timestamp="]:
            require(phrase in display, f"{subject.name} missing {phrase}")
        entitlements = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(subject)],
                                      capture_output=True, check=True).stdout
        require(not entitlements or not plistlib.loads(entitlements), f"Unexpected entitlements: {subject.name}")
        print(f"{subject.name}: Developer ID {team}, hardened runtime, secure timestamp, no entitlements")
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", app)

observed = re.search(r"^CDHash=([a-f0-9]{40})$", run("/usr/bin/codesign", "-d", "--verbose=4", fixture), re.M)
require(observed and observed[1] == (fixture_root / "cdhash.txt").read_text().strip(), "Fixture CDHash pin differs")
require(hashlib.sha256(fixture.read_bytes()).hexdigest() == (fixture_root / "sha256.txt").read_text().strip(), "Fixture SHA-256 pin differs")
print(f"com.madeordinary.amid {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}): "
      "exact code inventory, update settings and both fixture pins verified")
