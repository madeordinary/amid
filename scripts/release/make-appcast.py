"""Add a finished release to Amid's signed update feed.

Usage: make-appcast.py <release directory from finish.sh> --notes "Plain-text notes"
                       [--feed appcast.xml] [--download-base URL]

Signs the release ZIP with Amid's own update key (Keychain account com.madeordinary.amid, never Sparkle's default),
adds or replaces this build's item at the top of the feed, then signs and verifies the whole feed. Earlier items are
kept. --download-base and --feed exist for local end-to-end tests over loopback; a release uses the defaults.
"""
import argparse
from email.utils import formatdate
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ACCOUNT = ["--account", "com.madeordinary.amid"]


def main():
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
    tag = f"v{version}-build{build}"
    archive = release / f"Amid-{version}-build{build}-macOS-arm64.zip"
    base = args.download_base or f"https://github.com/madeordinary/amid/releases/download/{tag}"
    tools = root / ".build/artifacts/amid/Sparkle/bin"

    public_key = subprocess.check_output([tools / "generate_keys", *ACCOUNT, "-p"], text=True).strip()
    if public_key != info["SUPublicEDKey"]:
        raise SystemExit("The Keychain update key does not match Amid's SUPublicEDKey.")
    subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=release, check=True)
    subprocess.run(["xcrun", "stapler", "validate", release / "Amid.app"], check=True)
    signer = [tools / "sign_update", *ACCOUNT]
    signature = subprocess.check_output([*signer, "-p", archive], text=True).strip()
    subprocess.run([*signer, "--verify", archive, signature], check=True)

    ET.register_namespace("sparkle", SPARKLE)
    if args.feed.exists():
        rss = ET.parse(args.feed).getroot()  # The parser drops the old signature comment; the feed is re-signed below.
        channel = rss.find("channel")
    else:
        rss = ET.Element("rss", {"version": "2.0"})
        channel = ET.SubElement(rss, "channel")
        ET.SubElement(channel, "title").text = "Amid"
    for old in channel.findall("item"):
        if old.findtext(f"{{{SPARKLE}}}version") == build:
            channel.remove(old)
    item = ET.Element("item")
    ET.SubElement(item, "title").text = f"Amid {version} (build {build})"
    ET.SubElement(item, "pubDate").text = formatdate(usegmt=True)
    ET.SubElement(item, f"{{{SPARKLE}}}version").text = build
    ET.SubElement(item, f"{{{SPARKLE}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{SPARKLE}}}minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    if info.get("AmidReleaseChannel"):
        ET.SubElement(item, f"{{{SPARKLE}}}channel").text = info["AmidReleaseChannel"]
    ET.SubElement(item, "description", {f"{{{SPARKLE}}}format": "plain-text"}).text = args.notes
    ET.SubElement(item, "enclosure", {
        "url": f"{base}/{archive.name}", "length": str(archive.stat().st_size),
        "type": "application/octet-stream", f"{{{SPARKLE}}}edSignature": signature,
    })
    position = list(channel).index(channel.find("title")) + 1
    channel.insert(position, item)

    with tempfile.TemporaryDirectory(dir=release) as scratch:
        feed = Path(scratch) / "appcast.xml"
        ET.indent(rss)
        ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
        subprocess.run([*signer, feed], check=True)
        subprocess.run([*signer, "--verify", feed], check=True)
        os.replace(feed, args.feed)
    print(f"{args.feed}: Amid {version} ({build}) at {base}/{archive.name}, feed signed and verified")


if __name__ == "__main__":
    main()
