"""Check the assets downloaded from a draft release against the signed feed before the feed is published.

Usage: check-release-assets.py <directory holding the downloaded Amid.dmg and SHA256SUMS> <tag>
                               [--feed appcast.xml] [--download-base URL]

The feed must verify with Amid's key and hold an item whose enclosure URL is <download base>/Amid.dmg (by default the
GitHub release download for <tag>). The downloaded Amid.dmg must have that item's length and a valid EdDSA signature
under it, SHA256SUMS must hold exactly its digest, and its notarization ticket must be stapled. Run it on files
downloaded from the draft release, so the published feed never points at bytes other than the ones uploaded.
"""
import argparse
import hashlib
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
    parser.add_argument("downloads", type=Path)
    parser.add_argument("tag")
    parser.add_argument("--feed", type=Path, default=root / "appcast.xml")
    parser.add_argument("--download-base", default=None)
    args = parser.parse_args()

    downloads = args.downloads.resolve(strict=True)
    image = downloads / "Amid.dmg"
    base = args.download_base or f"https://github.com/madeordinary/amid/releases/download/{args.tag}"
    tools = list(root.glob(".build/artifacts/*/Sparkle/bin"))  # SwiftPM names this folder after the checkout
    if len(tools) != 1:
        raise SystemExit("Build once so SwiftPM downloads Sparkle's tools into .build/artifacts")
    signer = [tools[0] / "sign_update", *ACCOUNT]
    # Verify with Amid's key, not whatever this Keychain account holds: installed copies check SUPublicEDKey.
    public_key = subprocess.check_output([tools[0] / "generate_keys", *ACCOUNT, "-p"], text=True).strip()
    if public_key != plistlib.loads((root / "Resources/Info.plist").read_bytes())["SUPublicEDKey"]:
        raise SystemExit("The Keychain update key does not match Amid's SUPublicEDKey.")

    digest = hashlib.sha256(image.read_bytes()).hexdigest()
    if (downloads / "SHA256SUMS").read_text().splitlines() != [f"{digest}  Amid.dmg"]:
        raise SystemExit("The downloaded SHA256SUMS must hold exactly one entry, for the downloaded Amid.dmg")
    subprocess.run(["xcrun", "stapler", "validate", image], check=True)
    subprocess.run(["/usr/sbin/spctl", "--assess", "--type", "open", "--context", "context:primary-signature", image],
                   check=True)

    with tempfile.TemporaryDirectory() as scratch:
        # One private copy is both verified and parsed, so a file replaced in between cannot be read unverified.
        feed = Path(scratch) / "appcast.xml"
        feed.write_bytes(args.feed.read_bytes())
        subprocess.run([*signer, "--verify", feed], check=True)
        enclosures = [item.find("enclosure") for item in ET.parse(feed).getroot().iter("item")]
    matches = [e for e in enclosures if e is not None and e.get("url") == f"{base}/Amid.dmg"]
    if len(matches) != 1:
        raise SystemExit(f"The feed must hold exactly one item for {base}/Amid.dmg; found {len(matches)}")
    enclosure = matches[0]
    if enclosure.get("length") != str(image.stat().st_size):
        raise SystemExit(f"The feed's length {enclosure.get('length')} differs from the download's {image.stat().st_size}")
    signature = enclosure.get(f"{{{SPARKLE}}}edSignature", "")
    if not signature:
        raise SystemExit("The feed's item has no EdDSA signature")
    subprocess.run([*signer, "--verify", image, signature], check=True)
    print(f"{image}: SHA-256 {digest}, stapled, and signed as the feed's item for {base}/Amid.dmg")


if __name__ == "__main__":
    main()
