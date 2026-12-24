#!/usr/bin/env python3
"""Checks the pictures of every screen: each state in UITests/ScreenTourTests.swift needs its four pictures.

    python3 Scripts/check_screen_tour.py FOLDER

Prints what is missing and what the tour noted, and ends with an error when a picture is missing or one of Apple's own
pages didn't open and close.
"""
import collections
import re
import sys
from pathlib import Path

LOOKS = ["light-portrait", "dark-portrait", "dark-landscape", "light-landscape"]
APPLE = ["share-sheet", "files", "photo-picker"]


def main():
    folder = Path(sys.argv[1])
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
