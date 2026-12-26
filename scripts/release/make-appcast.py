"""Add a finished release to Amid's signed update feed.

Usage: AMID_TEAM_ID=<team> make-appcast.py <release directory from dmg.sh> --notes "Markdown notes"
                       [--feed appcast.xml] [--download-base URL]

Signs the release disk image, Amid.dmg (the file people download), with Amid's own update key (Keychain account
com.madeordinary.amid, never Sparkle's default), adds or replaces this build's item at the top of the feed, then
signs and verifies the whole feed. Earlier items are kept only if the existing feed still verifies, so an unreviewed
edit to an older item is never re-signed. Only preview builds tag their item with a channel; stable builds use
Sparkle's default channel. --download-base and --feed exist for local end-to-end tests over loopback; a release uses
the defaults.

The Keychain lets only generate_keys, which created the key, use it silently. The first sign_update run from a given
checkout asks for the login password; choose Always Allow so later runs from that checkout do not ask again.
"""
import argparse
import hashlib
import re
from datetime import datetime, timezone
from email.utils import format_datetime
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ACCOUNT = ["--account", "com.madeordinary.amid"]


def verify_image(release, archive):
    """Amid.dmg must be this release's own image: Amid's Developer ID disk image holding exactly release/Amid.app.

    The team comes from AMID_TEAM_ID, never from the files being signed, so an app and an image signed by another
    team cannot vouch for each other. check-bundle.py checks both apps against the same team."""
    team = os.environ.get("AMID_TEAM_ID", "")
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise SystemExit("Set AMID_TEAM_ID to Amid's Developer ID team")
    here = Path(__file__).resolve().parent
    subprocess.run([sys.executable, here / "check-bundle.py", release / "Amid.app", "signed"], check=True)
    requirement = (f'identifier "com.madeordinary.amid.diskimage" and anchor apple generic and certificate '
                   f'leaf[subject.OU] = "{team}" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", f"-R={requirement}", archive], check=True)
    with tempfile.TemporaryDirectory() as scratch:
        mount = Path(scratch) / "mount"
        mount.mkdir()
        try:
            subprocess.run(["hdiutil", "attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount, archive],
                           check=True, stdout=subprocess.DEVNULL)
            subprocess.run([sys.executable, here / "check-bundle.py", mount / "Amid.app", "signed"], check=True)
            subprocess.run([sys.executable, here / "compare-bundles.py", release / "Amid.app", mount / "Amid.app"],
                           check=True)
        finally:
            for attempt in range(5):
                if not os.path.ismount(mount) or subprocess.run(["hdiutil", "detach", "-quiet", mount]).returncode == 0:
                    break
                if attempt == 4:
                    subprocess.run(["hdiutil", "detach", "-quiet", "-force", mount])
                    if os.path.ismount(mount):
                        raise SystemExit(f"Couldn't eject {mount}")
                time.sleep(2)


def main():
    # Closing the terminal or a TERM signal raises SystemExit, so the finally blocks still detach the image.
    for number in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(number, lambda received, frame: sys.exit(128 + received))
    root = Path(__file__).resolve().parents[2]
    parser = argparse.ArgumentParser()
    parser.add_argument("release", type=Path)
    parser.add_argument("--notes", required=True)
    parser.add_argument("--feed", type=Path, default=root / "appcast.xml")
    parser.add_argument("--download-base", default=None)
    args = parser.parse_args()

    release = args.release.resolve(strict=True)
    info = plistlib.loads((release / "Amid.app/Contents/Info.plist").read_bytes())
    if info != plistlib.loads((root / "Resources/Info.plist").read_bytes()):
        raise SystemExit("The release's Info.plist differs from Resources/Info.plist")
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    channel_name = info.get("AmidReleaseChannel")
    if channel_name not in (None, "preview"):
        raise SystemExit(f"AmidReleaseChannel must be absent (stable) or preview, not {channel_name!r}")
    tag = f"v{version}-build{build}"
    archive = release / "Amid.dmg"  # The same file people download from the release page.
    base = args.download_base or f"https://github.com/madeordinary/amid/releases/download/{tag}"
    tools = list(root.glob(".build/artifacts/*/Sparkle/bin"))  # SwiftPM names this folder after the checkout
    if len(tools) != 1:
        raise SystemExit("Build once so SwiftPM downloads Sparkle's tools into .build/artifacts")
    tools = tools[0]

    public_key = subprocess.check_output([tools / "generate_keys", *ACCOUNT, "-p"], text=True).strip()
    if public_key != info["SUPublicEDKey"]:
        raise SystemExit("The Keychain update key does not match Amid's SUPublicEDKey.")
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    if (release / "SHA256SUMS").read_text().splitlines() != [f"{digest}  Amid.dmg"]:
        raise SystemExit("SHA256SUMS must hold exactly one entry, for this Amid.dmg")
    for stapled in (release / "Amid.app", archive):
        subprocess.run(["xcrun", "stapler", "validate", stapled], check=True)
    subprocess.run(["/usr/sbin/spctl", "--assess", "--type", "open", "--context", "context:primary-signature", archive],
                   check=True)
    verify_image(release, archive)
    signer = [tools / "sign_update", *ACCOUNT]
    signature = subprocess.check_output([*signer, "-p", archive], text=True).strip()
    subprocess.run([*signer, "--verify", archive, signature], check=True)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        raise SystemExit("Amid.dmg changed while it was being signed")

    ET.register_namespace("sparkle", SPARKLE)
    scratch_dir = tempfile.TemporaryDirectory(dir=args.feed.resolve().parent)
    scratch = Path(scratch_dir.name)
    if args.feed.exists():
        # Older items are re-signed below, so the feed must carry Amid's valid signature first. One private copy is
        # both verified and parsed, so a file replaced in between cannot slip unverified items in.
        previous = scratch / "previous.xml"
        previous.write_bytes(args.feed.read_bytes())
        subprocess.run([*signer, "--verify", previous], check=True)
        rss = ET.parse(previous).getroot()  # The parser drops the old signature comment; the feed is re-signed below.
        channel = rss.find("channel")
    else:
        rss = ET.Element("rss", {"version": "2.0"})
        channel = ET.SubElement(rss, "channel")
        ET.SubElement(channel, "title").text = "Amid"
    for old in channel.findall("item"):
        if old.findtext(f"{{{SPARKLE}}}version") == build:
            # Installed copies of this build would never see different bytes under the same build number, so only
            # the notes may change. Replacing the image needs a new CFBundleVersion.
            enclosure = old.find("enclosure")
            if enclosure is None or enclosure.get(f"{{{SPARKLE}}}edSignature") != signature:
                raise SystemExit(f"Build {build} is already in the feed with a different Amid.dmg; raise CFBundleVersion")
            channel.remove(old)
    item = ET.Element("item")
    ET.SubElement(item, "title").text = f"Amid {version} (build {build})"
    ET.SubElement(item, "pubDate").text = format_datetime(datetime.now(timezone.utc))
    ET.SubElement(item, f"{{{SPARKLE}}}version").text = build
    ET.SubElement(item, f"{{{SPARKLE}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{SPARKLE}}}minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    if channel_name == "preview":
        ET.SubElement(item, f"{{{SPARKLE}}}channel").text = "preview"
    # Sparkle reads sparkle:format and shows a description without it as HTML, which joins every line into one paragraph.
    ET.SubElement(item, "description", {f"{{{SPARKLE}}}format": "markdown"}).text = args.notes
    ET.SubElement(item, "enclosure", {
        "url": f"{base}/{archive.name}", "length": str(archive.stat().st_size),
        "type": "application/octet-stream", f"{{{SPARKLE}}}edSignature": signature,
    })
    position = list(channel).index(channel.find("title")) + 1
    channel.insert(position, item)

    with scratch_dir:
        feed = scratch / "appcast.xml"
        ET.indent(rss)
        ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
        subprocess.run([*signer, feed], check=True)
        subprocess.run([*signer, "--verify", feed], check=True)
        os.replace(feed, args.feed)
    print(f"{args.feed}: Amid {version} ({build}) at {base}/{archive.name}, feed signed and verified")


if __name__ == "__main__":
    main()
