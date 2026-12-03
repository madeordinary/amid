"""Require two app bundles to match: the same paths, file bytes, permission bits and symlink targets.

Usage: compare-bundles.py <expected Amid.app> <actual Amid.app>

`diff -rq` compares only file contents, so a copy that lost an executable bit or retargeted a symlink would pass it.
"""
import hashlib
import os
import stat
import sys
from pathlib import Path


def bundle(argument):
    path = Path(argument)
    if path.is_symlink() or not path.is_dir():
        raise SystemExit(f"{path} must be an app folder, not a link or a file")
    return path.resolve(strict=True)


def manifest(root):
    entries = {".": ("directory", oct(stat.S_IMODE(root.lstat().st_mode)))}
    for directory, folders, files in os.walk(root, followlinks=False):
        for name in folders + files:
            path = Path(directory) / name
            info = path.lstat()
            relative = str(path.relative_to(root))
            if stat.S_ISLNK(info.st_mode):
                entries[relative] = ("symlink", os.readlink(path))
            elif stat.S_ISDIR(info.st_mode):
                entries[relative] = ("directory", oct(stat.S_IMODE(info.st_mode)))
            elif stat.S_ISREG(info.st_mode):
                entries[relative] = ("file", oct(stat.S_IMODE(info.st_mode)), hashlib.sha256(path.read_bytes()).hexdigest())
            else:
                entries[relative] = ("other", oct(info.st_mode))
    return entries


expected, actual = (bundle(argument) for argument in sys.argv[1:3])
left, right = manifest(expected), manifest(actual)
differences = sorted(path for path in left.keys() | right.keys() if left.get(path) != right.get(path))
if differences:
    for path in differences[:20]:
        print(f"{path}: {left.get(path)} != {right.get(path)}", file=sys.stderr)
    raise SystemExit(f"{actual} differs from {expected} in {len(differences)} entries")
print(f"{actual.name} matches {expected}: {len(left)} entries, including permissions and symlink targets")
