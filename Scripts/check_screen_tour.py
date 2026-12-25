#!/usr/bin/env python3
"""The pictures of every screen: each state in UITests/ScreenTourTests.swift needs its four pictures.

    python3 Scripts/check_screen_tour.py FOLDER [--pack]
    python3 Scripts/check_screen_tour.py --part 1|2|3
    python3 Scripts/check_screen_tour.py --states 1|2|3
    python3 Scripts/check_screen_tour.py --again 1|2|3 FOLDER

With a folder: prints what is missing and what the tour noted, and ends with an error when a picture is missing, when a dark
picture is as bright as its light one or when one of Apple's own pages didn't open and close. --pack first makes one overview
for each look and puts all pictures into FOLDER/zip, in files of about 4 MB, for whoever can't open hundreds of single files.
It needs Pillow.

--part prints the tests of one of the three jobs that take the pictures, as options for xcodebuild; --states says how many
states these tests open. --again prints only the tests of that part that left out a picture in the folder, for a second try.
"""
import collections
import re
import sys
import zipfile
from pathlib import Path

LOOKS = ["light-portrait", "dark-portrait", "dark-landscape", "light-landscape"]
APPLE = ["share-sheet", "files", "photo-picker"]
# The last test of each part, by the number in its name. Each part takes about the same time.
LAST = {1: 10, 2: 22, 3: 99}
SOURCE = Path(__file__).resolve().parents[1] / "UITests/ScreenTourTests.swift"


def tests():
    """Each test of the tour with its states, in the order in which they run."""
    pieces = re.split(r"\n    func (test(\d\d)\w*)\(", SOURCE.read_text())
    found = [(pieces[i], int(pieces[i + 1]), re.findall(r'shoot\("([^"]+)"', pieces[i + 2])) for i in range(1, len(pieces), 3)]
    return sorted(found)


def part(number):
    first = LAST.get(number - 1, 0) + 1
    return [(name, states) for name, place, states in tests() if first <= place <= LAST[number]]


def overviews(folder):
    from PIL import Image, ImageDraw, ImageFont
    font = ImageFont.load_default(size=15)
    for look in LOOKS:
        files = sorted(folder.glob("*_" + look + ".jpg"))
        files = [file for file in files if not file.name.startswith("overview_")]
        if not files:
            continue
        portrait = look.endswith("portrait")
        width, height, columns = (220, 478, 14) if portrait else (478, 220, 8)
        title, gap = 26, 10
        lines = (len(files) + columns - 1) // columns
        sheet = Image.new("RGB", (gap + columns * (width + gap), gap + lines * (height + title + gap)), (128, 128, 128))
        draw = ImageDraw.Draw(sheet)
        for index, file in enumerate(files):
            x = gap + index % columns * (width + gap)
            y = gap + index // columns * (height + title + gap)
            draw.text((x, y + 3), file.name[: -len("_" + look + ".jpg")], fill="white", font=font)
            sheet.paste(Image.open(file).convert("RGB").resize((width, height), Image.LANCZOS), (x, y + title))
        sheet.save(folder / ("overview_" + look + ".jpg"), quality=75)


def bright(file):
    from PIL import Image, ImageStat
    return ImageStat.Stat(Image.open(file).convert("L").resize((80, 80))).mean[0]


def not_dark(folder, states):
    """The dark pictures that are as bright as their light ones. A page that is black in both, like the two of the camera,
    can't get darker."""
    found = []
    for state in states:
        for direction in ["portrait", "landscape"]:
            light, dark = [folder / (state + "_" + look + "-" + direction + ".jpg") for look in ["light", "dark"]]
            if light.is_file() and dark.is_file() and bright(light) > 60 and bright(dark) > bright(light) - 15:
                found.append(state + "_dark-" + direction)
    return found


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
    states = [state for _, _, names in tests() for state in names]
    twice = [state for state, count in collections.Counter(states).items() if count > 1]
    assert states and not twice, ("Names used twice", twice)
    assert sum(len(names) for number in LAST for _, names in part(number)) == len(states), "A state is in no part"
    if sys.argv[1] == "--part":
        print(*["-only-testing:NewexplorerUITests/ScreenTourTests/" + name for name, _ in part(int(sys.argv[2]))])
        return
    if sys.argv[1] == "--again":
        print(*["-only-testing:NewexplorerUITests/ScreenTourTests/" + name for name, names in part(int(sys.argv[2]))
                if any(not (Path(sys.argv[3]) / (state + "_" + look + ".jpg")).is_file() for state in names for look in LOOKS)])
        return
    if sys.argv[1] == "--states":
        print(sum(len(names) for _, names in part(int(sys.argv[2]))))
        return
    folder = Path(sys.argv[1])
    light = not_dark(folder, states)
    if "--pack" in sys.argv:
        overviews(folder)
        pack(folder)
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
    for name in light:
        print("as bright as its light picture:", name)
    if missing or pages or light:
        sys.exit("::error::%d pictures of the screens are missing, %d dark ones are as bright as their light ones, and %d of Apple's "
                 "pages didn't open and close." % (len(missing), len(light), len(pages)))


main()
