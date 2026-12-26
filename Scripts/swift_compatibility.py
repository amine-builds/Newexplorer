#!/usr/bin/env python3
"""Build 81: puts Apple's small Swift library for older iOS versions into the app, if Xcode didn't.

    python3 Scripts/swift_compatibility.py Newexplorer.app iphoneos|iphonesimulator

Since Xcode 26 a program for iOS 18 may need libswiftCompatibilitySpan.dylib. iOS 26 has it, iOS 18 doesn't, and an app
without it ends at its start there ("Library not loaded"). Prints what each program of the app needs and what was added.
"""
from pathlib import Path
import re
import shutil
import subprocess
import sys

MACH_O = {b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe"}


def programs(app):
    """The app, its libraries and its extensions."""
    for file in sorted(app.rglob("*")):
        if file.is_file() and not file.is_symlink():
            with file.open("rb") as handle:
                if handle.read(4) in MACH_O:
                    yield file


def needed(app):
    """The compatibility libraries that are looked for inside the app, and who needs them."""
    found = {}
    for file in programs(app):
        for line in subprocess.check_output(["otool", "-L", str(file)], text=True).splitlines()[1:]:
            name = re.match(r"\s+@rpath/(libswiftCompatibility\w*\.dylib)\s", line)
            if name and name[1] != file.name:
                found.setdefault(name[1], []).append(str(file.relative_to(app)))
    return found


def embed(app, platform):
    toolchain = Path(subprocess.check_output(["xcrun", "--find", "swiftc"], text=True).strip()).parents[1] / "lib"
    wanted = needed(app)
    for name, users in wanted.items():
        target = app / "Frameworks" / name
        if target.exists():
            print(f"{name} is in the app already, for {', '.join(users)}")
            continue
        sources = sorted(toolchain.glob(f"swift*/{platform}/{name}"))
        print("This Xcode has", name, "for", ", ".join(sorted({file.parent.name for file in toolchain.glob(f"swift*/*/{name}")})) or "nothing")
        assert sources, f"{name} is needed by {', '.join(users)}, but this Xcode has none for {platform}"
        target.parent.mkdir(exist_ok=True)
        shutil.copyfile(sources[-1], target)
        target.chmod(0o755)
        print(f"Added {name} for {', '.join(users)}, from {sources[-1].relative_to(toolchain)}")
    if not wanted:
        print("No program in the app needs a Swift library for older iOS versions")
    return wanted


if __name__ == "__main__":
    embed(Path(sys.argv[1]), sys.argv[2])
