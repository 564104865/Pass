#!/usr/bin/env python3
"""Check packaged contents without printing embedded machine paths."""
import getpass
from pathlib import Path

root = Path(".build/Pass.app")
allowed = {"Contents/Info.plist", "Contents/MacOS/Pass", "Contents/Resources/AppIcon.icns",
           "Contents/_CodeSignature/CodeResources"}
actual = {p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file()}
if actual != allowed or any(p.is_symlink() for p in root.rglob("*")):
    raise SystemExit("Unexpected bundle contents")
patterns = [b"/" + b"Users/", b"/private/var/folders/", str(Path.home()).encode(),
            ("com." + getpass.getuser() + ".pass").encode()]
for name in actual:
    data = (root / name).read_bytes()
    if any(pattern in data for pattern in patterns):
        raise SystemExit("Embedded local path or bundle identifier in " + name)
print("Bundle privacy check passed")
