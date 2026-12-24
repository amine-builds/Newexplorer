#!/usr/bin/env python3
"""Checks the pictures of every screen: each state in UITests/ScreenTourTests.swift needs its four pictures.

    python3 Scripts/check_screen_tour.py FOLDER [--pack]

--pack also puts the pictures into FOLDER/zip, in files of about 4 MB, for whoever can't open hundreds of single files.

Prints what is missing and what the tour noted, and ends with an error when a picture is missing or one of Apple's own
pages didn't open and close.
"""
import collections
import re
import sys
import zipfile
from pathlib import Path

LOOKS = ["light-portrait", "dark-portrait", "dark-landscape", "light-landscape"]
APPLE = ["share-sheet", "files", "photo-picker"]


def pack(folder):
    (folder / "zip").mkdir(exist_ok=True)
    number, size = 0, float("inf")
    for file in sorted(folder.glob("*.*")):
        if size > 4_000_000:
            number, size = number + 1, 0
        with zipfile.ZipFile(folder / "zip" / ("part-%02d.zip" % number), "a") as part:
            part.write(file, file.name)
        size += file.stat().st_size


def main():
    folder = Path(sys.argv[1])
    if "--pack" in sys.argv:
        pack(folder)
    source = (Path(__file__).resolve().parents[1] / "UITests/ScreenTourTests.swift").read_text()
    states = re.findall(r'shoot\("([^"]+)"', source)
    twice = [state for state, count in collections.Counter(states).items() if count > 1]
    assert states and not twice, ("Names used twice", twice)
    missing = [state + "_" + look for state in states for look in LOOKS if not (folder / (state + "_" + look + ".jpg")).is_file()]
    listed = folder / "list.txt"
    notes = listed.read_text().splitlines() if listed.is_file() else []
    for line in notes:
        print(line)
    pages = [page for page in APPLE if "apple | " + page + " | opened and closed" not in notes]
    print("%d states, %d pictures, %d missing" % (len(states), 4 * len(states) - len(missing), len(missing)))
    for name in missing:
        print("missing:", name)
    for page in pages:
        print("Apple's page didn't open and close:", page)
    if missing or pages:
        sys.exit("::error::%d pictures of the screens are missing, and %d of Apple's pages didn't open and close." % (len(missing), len(pages)))


main()
