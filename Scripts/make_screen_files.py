#!/usr/bin/env python3
"""Makes the files for the pictures of every screen (UITests/ScreenTourTests.swift).

    python3 Scripts/make_screen_files.py FOLDER

FOLDER/Documents becomes the app's own files, FOLDER/Backgrounds holds the two photos for the background. One of each kind
the viewer knows, some with very long names. Every name and every picture is made up here: the pictures of the screens
are public.
"""
import base64
import io
import math
import os
import random
import shutil
import struct
import subprocess
import sys
import wave
import zipfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LONG = "Drawing of the bracket for the workshop shelf, third version with rounded corners and longer slots (final)"
NOW = 1_797_000_000  # A fixed day, so that the dates in the pictures don't change.

# A 40 second film without sound (moving colours) and a 7z archive with the password "shelf".
FILM = (
    "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAYLbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAnEAAAQAAAQAAAAAAAAAAAAAA"
    "AAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAABTZ0cmFrAAAAXHRraGQAAAAD"
    "AAAAAAAAAAAAAAABAAAAAAAAnEAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAeAAAAEOAAAAAAAk"
    "ZWR0cwAAABxlbHN0AAAAAAAAAAEAAJxAAABAAAABAAAAAASubWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAKAABVxAAAAAAALWhkbHIAAAAA"
    "AAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAAEWW1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAA"
    "AQAAAAx1cmwgAAAAAQAABBlzdGJsAAAAvXN0c2QAAAAAAAAAAQAAAK1hdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAeABDgBIAAAASAAAAAAA"
    "AAABFExhdmM2My4xLjEwMiBsaWJ4MjY0AAAAAAAAAAAAAAAAGP//AAAAM2F2Y0MBTUAf/+EAGmdNQB+5AiDwR/WAiAAAAwAIAAADACB4wYwjAQAG"
    "aOhDg5LIAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAAA10AAAAAAAAAGHN0dHMAAAAAAAAAAQAAAFAAACAAAAAAGHN0c3MAAAAAAAAAAgAA"
    "AAEAAAApAAABoGN0dHMAAAAAAAAAMgAAAAEAAEAAAAAAAQAA4AAAAAABAABgAAAAAAIAAAAAAAAAAgAAIAAAAAABAADAAAAAAAEAAEAAAAAAAQAA"
    "AAAAAAACAAAgAAAAAAEAAMAAAAAAAQAAQAAAAAABAAAAAAAAAAIAACAAAAAAAQABQAAAAAABAACAAAAAAAMAAAAAAAAABAAAIAAAAAABAAEgAAAA"
    "AAEAAIAAAAAAAwAAAAAAAAADAAAgAAAAAAEAAOAAAAAAAQAAYAAAAAACAAAAAAAAAAIAACAAAAAAAQAAQAAAAAABAADgAAAAAAEAAGAAAAAAAgAA"
    "AAAAAAACAAAgAAAAAAEAAOAAAAAAAQAAYAAAAAACAAAAAAAAAAIAACAAAAAAAQABIAAAAAABAACAAAAAAAMAAAAAAAAAAwAAIAAAAAABAAEgAAAA"
    "AAEAAIAAAAAAAwAAAAAAAAADAAAgAAAAAAEAAOAAAAAAAQAAYAAAAAACAAAAAAAAAAIAACAAAAAAAQAAwAAAAAABAABAAAAAAAEAAAAAAAAAAgAA"
    "IAAAAAAcc3RzYwAAAAAAAAABAAAAAQAAAFAAAAABAAABVHN0c3oAAAAAAAAAAAAAAFAAAAPAAAAAgAAAACkAAAAeAAAAJwAAABkAAAATAAAAVgAA"
    "AB0AAAAYAAAAGAAAABcAAABRAAAAIAAAABcAAAARAAAAFwAAAFkAAAAyAAAAGQAAABgAAAAWAAAAFwAAABoAAAAbAAAAGgAAAGcAAAAyAAAAHAAA"
    "ABoAAAAWAAAAGQAAABoAAAAeAAAAgAAAACUAAAAZAAAAFgAAABEAAAAVAAAAqQAAAGkAAAAiAAAAFgAAABUAAAATAAAAFgAAAHsAAAAdAAAAGAAA"
    "ABUAAAAXAAAAEwAAAJIAAAAjAAAAGAAAABoAAAAeAAAAFQAAABoAAAARAAAApgAAACoAAAAWAAAAGQAAABkAAAAWAAAAHwAAABgAAACTAAAAJAAA"
    "ABwAAAAXAAAAGAAAABEAAACMAAAAJgAAABcAAAAbAAAAEQAAABRzdGNvAAAAAAAAAAEAAAY7AAAAYXVkdGEAAABZbWV0YQAAAAAAAAAhaGRscgAA"
    "AAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAAAsaWxzdAAAACSpdG9vAAAAHGRhdGEAAAABAAAAAExhdmY2My4xLjEwMgAAAAhmcmVlAAAQ3W1kYXQA"
    "AAKgBgX//5zcRem95tlIt5Ys2CDZI+7veDI2NCAtIGNvcmUgMTY1IC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAy"
    "NSAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTE2IGRlYmxvY2s9MTowOjAgYW5hbHlz"
    "ZT0weDE6MHgxMzEgbWU9dW1oIHN1Ym1lPTEwIHBzeT0xIHBzeV9yZD0xLjAwOjAuMDAgbWl4ZWRfcmVmPTEgbWVfcmFuZ2U9MjQgY2hyb21hX21l"
    "PTEgdHJlbGxpcz0yIDh4OGRjdD0wIGNxbT0wIGRlYWR6b25lPTIxLDExIGZhc3RfcHNraXA9MSBjaHJvbWFfcXBfb2Zmc2V0PS0yIHRocmVhZHM9"
    "NiBsb29rYWhlYWRfdGhyZWFkcz0xIHNsaWNlZF90aHJlYWRzPTAgbnI9MCBkZWNpbWF0ZT0xIGludGVybGFjZWQ9MCBibHVyYXlfY29tcGF0PTAg"
    "Y29uc3RyYWluZWRfaW50cmE9MCBiZnJhbWVzPTggYl9weXJhbWlkPTIgYl9hZGFwdD0yIGJfYmlhcz0wIGRpcmVjdD0zIHdlaWdodGI9MSBvcGVu"
    "X2dvcD0wIHdlaWdodHA9MiBrZXlpbnQ9NDAga2V5aW50X21pbj0yIHNjZW5lY3V0PTQwIGludHJhX3JlZnJlc2g9MCByY19sb29rYWhlYWQ9NDAg"
    "cmM9Y3JmIG1idHJlZT0xIGNyZj00MC4wIHFjb21wPTAuNjAgcXBtaW49MCBxcG1heD02OSBxcHN0ZXA9NCBpcF9yYXRpbz0xLjQwIGFxPTE6MS4w"
    "MACAAAABGGWIgQAN//5Q7rEFFaLgfDIEVgs9zZXJhw8ZPgT2/y1VL8GFWsSCS7EbJj2tnHL3etQh7kR6cggTd1R0EvS9BbhqlLQdEjTS1mSRxJRx"
    "bJsgbk+Ru8C6GGAfzvRtYq1pKcHAERcy0Ldu56PwLwywazXk1bWFD8wFqLKAT70zIOjeJXHS+252tqC07lZQ6YfzBNrv1LET0doqOYY+NyGsrsGA"
    "AAADAHz4iiRTs1+GESCE5nTSxmhc4mIIFb9EAAAI+aNSd5Qewtgs7dP1IpccoAAKaIirWbqBxCkXz1+KFxBT/Y8SZ1H830AAe+77P5weEru8MWiN"
    "P1h+EwKDed3AkK9VAdrXlr+sX/7mCHSK/8/dqYY62cd+AUMAAAB8QZoIzYj/34uvmCFEuo1IXY29q6nt1WId3kBoA37E9W66cxm7Z594FqsVkIVs"
    "HVZzSbfaz2I36UcNTyTttrfFQcU3ZemAvcftJr5AzXULZ1B67w6EZwowdz9Zj3X4y4maeNeTIOm70bTuMKfclqA4yw9wl8KxHN+Oha1wcAAAACVB"
    "nhBnEf/9jkIUy4IhJHlQ5Yu3Ek9ce9JQzQzh6s/oUncVqSXhAAAAGgGeGCaIv3eym0AGgmhATkSGbcWU2ezrOAnYAAAAIwGeGEaIv4R/6v1M2bRu"
    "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"
    "PvzaVsBIwQAAAA0BnmzMZIJfGq+ioAct"
)
LOCKED = (
    "N3q8ryccAAQh/MMMsAAAAAAAAAApAAAAAAAAABungi0Lcp3d0LQRT2wjcOJcFZcxKed+ZfYMY24344v0lmLNRVmGFNqxcLF6jwVRby0ZL6U/jg7O"
    "hiyTSSu2jbwfpFSRBJNmgjK6AbInxXVlytbLOjtTRVr9myewJ+hDcsV9FU9wMVqQfpVnnBwCJe77lDnXys4i57So3FO+xRS0O3FiuGyu3BuBIugD"
    "sCfYjZrMhoBB1wX8/t0mNs2+eZLcYHPUhTeqqXlLuWpXelLedjNIhRcGMAEJgIAABwsBAAEkBvEHARJTD+5XdggJ7EL/jRLX4k+nR84MfwAA"
)


def write(path, data, age=0):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data.encode() if isinstance(data, str) else data)
    os.utime(path, (NOW - age, NOW - age))
    return path


def png(width, height, rows):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"".join(b"\x00" + row for row in rows), 6)) + chunk(b"IEND", b""))


def photo(width, height, dark, seed, grain=4):
    """A made-up landscape: a sky, five rows of hills and many small lights, so the background is restless."""
    rnd = random.Random(seed)
    w, h = width // grain, height // grain
    sky = ((10, 14, 34), (46, 30, 70)) if dark else ((120, 186, 246), (255, 244, 214))
    hills = [(18, 30, 44), (14, 40, 40), (30, 34, 24), (22, 20, 26), (8, 10, 14)] if dark \
        else [(172, 206, 150), (238, 214, 120), (246, 246, 240), (140, 190, 110), (252, 226, 190)]
    waves = [(rnd.uniform(1.0, 3.2), rnd.uniform(0, 6.3), rnd.uniform(4, 9), rnd.uniform(0, 6.3)) for _ in hills]
    tops = [[(0.34 + 0.12 * i + 0.05 * math.sin(a * x / w * 6.3 + b) + 0.02 * math.sin(c * x / w * 6.3 + d)) * h
             for x in range(w)] for i, (a, b, c, d) in enumerate(waves)]
    lights = {}
    for _ in range(w * h // 260):
        x, y, size = rnd.randrange(w), rnd.randrange(h), rnd.choice([1, 1, 2, 3])
        shade = rnd.choice([(255, 214, 120), (255, 255, 255), (120, 200, 255), (255, 120, 90)] if dark
                           else [(40, 60, 90), (255, 255, 255), (200, 60, 50), (30, 110, 80)])
        for dx in range(size):
            for dy in range(size):
                lights[(x + dx, y + dy)] = shade
    rows = []
    for y in range(h):
        t = y / h
        base = [int(a + (b - a) * min(1, t * 2)) for a, b in zip(*sky)]
        row = bytearray()
        for x in range(w):
            colour = lights.get((x, y))
            if colour is None:
                colour = base
                for i in range(len(hills) - 1, -1, -1):
                    if y >= tops[i][x]:
                        colour = hills[i]
                        break
                noise = rnd.randrange(-7, 8)
                colour = [min(255, max(0, c + noise)) for c in colour]
            row += bytes(colour) * grain
        rows += [bytes(row)] * grain
    return png(w * grain, h * grain, rows)


def jpeg(path, data, age=0):
    """On a Mac a real JPEG; elsewhere (only for trying this script) the PNG under the same name."""
    write(path, data, age)
    if shutil.which("sips"):
        made = path.with_suffix(".made.png")
        path.rename(made)
        subprocess.run(["sips", "-s", "format", "jpeg", "-s", "formatOptions", "80", str(made), "--out", str(path)],
                       check=True, stdout=subprocess.DEVNULL)
        made.unlink()
        os.utime(path, (NOW - age, NOW - age))
    return path


def pdf(pages):
    objects = ["<< /Type /Catalog /Pages 2 0 R >>", None, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
    kids = []
    for title, lines in pages:
        text = "BT /F1 22 Tf 60 770 Td (%s) Tj /F1 11 Tf 0 -34 Td 16 TL " % title
        text += " ".join("(%s) Tj T*" % line.replace("(", "\\(").replace(")", "\\)") for line in lines) + " ET"
        text += " 0.1 0.4 0.86 rg 60 60 480 6 re f"
        objects.append("<< /Length %d >>\nstream\n%s\nendstream" % (len(text), text))
        objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 3 0 R >> >> /Contents %d 0 R >>"
                       % len(objects))
        kids.append("%d 0 R" % len(objects))
    objects[1] = "<< /Type /Pages /Count %d /Kids [%s] >>" % (len(kids), " ".join(kids))
    out, offsets = b"%PDF-1.4\n", []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += ("%d 0 obj\n%s\nendobj\n" % (number, body)).encode()
    start = len(out)
    out += ("xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)).encode()
    out += b"".join(b"%010d 00000 n \n" % offset for offset in offsets)
    return out + ("trailer << /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, start)).encode()


def docx(paragraphs):
    body = "".join('<w:p><w:r><w:t xml:space="preserve">%s</w:t></w:r></w:p>' % p for p in paragraphs)
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("[Content_Types].xml", '<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>')
        z.writestr("_rels/.rels", '<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="r1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>')
        z.writestr("word/document.xml", '<?xml version="1.0" encoding="UTF-8"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>%s</w:body></w:document>' % body)
    return data.getvalue()


def sound(seconds=30, rate=8000):
    data = io.BytesIO()
    with wave.open(data, "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(rate)
        out.writeframes(b"".join(struct.pack("<h", int(3000 * math.sin(i * 2 * math.pi * 330 / rate))) for i in range(seconds * rate)))
    return data.getvalue()


def dxf():
    def section(name, pairs):
        return [(0, "SECTION"), (2, name)] + pairs + [(0, "ENDSEC")]
    layers = [("Outline of the bracket", 7), ("Holes and slots", 1), ("Dimensions", 3), ("Centre lines", 5), ("Notes", 6), ("Frame", 8)]
    table = [(0, "TABLE"), (2, "LAYER")]
    for name, colour in layers:
        table += [(0, "LAYER"), (2, name), (70, 0), (62, colour), (6, "CONTINUOUS")]
    table += [(0, "ENDTAB"), (0, "TABLE"), (2, "BLOCK_RECORD"), (0, "BLOCK_RECORD"), (5, "1F"), (2, "*Model_Space"),
              (0, "BLOCK_RECORD"), (5, "1B"), (2, "*Paper_Space"), (0, "ENDTAB")]

    def line(layer, x1, y1, x2, y2, paper=False):
        return [(0, "LINE")] + ([(67, 1)] if paper else []) + [(8, layer), (10, x1), (20, y1), (11, x2), (21, y2)]

    def box(layer, x1, y1, x2, y2, paper=False):
        return (line(layer, x1, y1, x2, y1, paper) + line(layer, x2, y1, x2, y2, paper)
                + line(layer, x2, y2, x1, y2, paper) + line(layer, x1, y2, x1, y1, paper))
    shapes = box("Frame", 0, 0, 220, 140) + box("Outline of the bracket", 30, 35, 180, 110)
    for x in (50, 105, 160):
        for y in (52, 93):
            shapes += [(0, "CIRCLE"), (8, "Holes and slots"), (10, x), (20, y), (40, 6)]
            shapes += line("Centre lines", x - 10, y, x + 10, y) + line("Centre lines", x, y - 10, x, y + 10)
    shapes += line("Dimensions", 30, 25, 180, 25)
    for x, y, height, words in [(92, 28, 5, "150.0"), (35, 120, 6, "Bracket for the workshop shelf"), (120, 8, 4, "Scale 1:1, sheet 1 of 2")]:
        shapes += [(0, "TEXT"), (8, "Notes"), (10, x), (20, y), (30, 0), (40, height), (1, words)]
    shapes += box("0", 5, 5, 292, 205, True) + [
        (0, "VIEWPORT"), (67, 1), (8, "0"), (10, 148), (20, 105), (30, 0), (40, 260), (41, 180), (68, 1), (69, 2),
        (12, 110), (22, 70), (17, 0), (27, 0), (37, 0), (45, 160), (51, 0)]
    sheets = []
    for name, tab, handle, record, size in [("Model", 0, "1A", "1F", (420, 297)), ("Sheet for the workshop, A4", 1, "1E", "1B", (297, 210))]:
        sheets += [(0, "LAYOUT"), (5, handle), (330, "D"), (100, "AcDbPlotSettings"), (1, ""), (100, "AcDbLayout"), (1, name),
                   (70, 1), (71, tab), (10, 0), (20, 0), (11, size[0]), (21, size[1]), (330, record)]
    pairs = section("TABLES", table) + section("ENTITIES", shapes) + section("OBJECTS", sheets) + [(0, "EOF")]
    return "".join("%s\n%s\n" % pair for pair in pairs)


def gcode(layers, label):
    lines = ["; HEADER_BLOCK_START", "; BambuStudio 01.09.07.52",
             "; model printing time: 1h 2m 3s; total estimated time: 1h 8m 15s", "; total layer number: %d" % layers,
             "; total filament length [mm] : 4521.52", "; total filament weight [g] : 13.48", "; HEADER_BLOCK_END",
             "; " + label, "M140 S65", "M104 S220", "G90", "M83"]
    for layer in range(1, layers + 1):
        inset = 6 * math.sin(layer / 7)
        lines += ["; CHANGE_LAYER", "; Z_HEIGHT: %.1f" % (layer * 0.2), "G1 Z%.1f F600" % (layer * 0.2)]
        for ring in range(3):
            a, b = 60 + inset + ring, 190 - inset - ring
            lines += ["G1 X%.2f Y%.2f F9000" % (a, a), "G1 X%.2f Y%.2f E1.2 F1800" % (b, a), "G1 X%.2f Y%.2f E1.2" % (b, b),
                      "G1 X%.2f Y%.2f E1.2" % (a, b), "G1 X%.2f Y%.2f E1.2" % (a, a)]
        for step in range(int(70 + inset), int(185 - inset), 8):
            low, high = 66 + inset, 184 - inset
            lines += ["G1 X%.2f Y%.2f F9000" % ((step, low) if layer % 2 else (low, step)),
                      "G1 X%.2f Y%.2f E0.9 F2400" % ((step, high) if layer % 2 else (high, step))]
    return "\r\n".join(lines) + "\r\n"


SCAD = """// Bracket for the workshop shelf

/* [Size of the bracket] */
// Width of the bracket in millimetres
width = 60; // [20:5:160]
// Height of the plate at the wall
height = 40; // [10:1:80]
// Thickness of both plates
thickness = 5; // [2:0.5:12]

/* [Holes and corners] */
holes = 3; // [1:6]
hole_diameter = 5.2;
corner = "round"; // [round, square, chamfer]
countersink = true;

/* [Text on the plate] */
label = "SHELF 3";

echo("Width of the bracket", width);
echo("Holes", holes, "with a diameter of", hole_diameter);
echo(str("The plate at the wall is ", height, " mm high and ", thickness, " mm thick, so the slots start ", thickness * 2, " mm above the lower edge"));

module plate(w, h) { cube([w, h, thickness]); }

difference() {
    union() {
        plate(width, height);
        cube([width, thickness, height]);
    }
    for (i = [0 : holes - 1])
        translate([width / holes * (i + 0.5), height / 2, -1])
            cylinder(d = hole_diameter, h = thickness + 2, $fn = 32);
}
"""


def code(lines):
    out = ['"""Sorts the drawings of the workshop by their names. An example file."""', "import os", "", "",
           "class ShelfPlanner:", "    # One plan for each shelf, with the brackets that carry it.",
           "    def __init__(self, width, height, brackets=3, material=\"oak\", comment=\"A long line that goes on past the right edge of the screen in portrait\"):",
           "        self.width = width", "        self.height = height", ""]
    number = 1
    while len(out) < lines:
        out += ["    def step_%d(self, length):" % number, "        # Step %d of the plan" % number,
                "        if length > %d:" % (number * 10), "            return \"too long: \" + str(length)",
                "        return self.width * %d + length" % number, ""]
        number += 1
    return "\n".join(out[:lines - 1]) + "\nprint(\"The last line of the file\")\n"


MARKDOWN = """# Plan for the workshop shelf

A shelf with **three brackets**, made in one afternoon. This page has a list, a table, code and a quotation.

> Measure twice, cut once.

## What is needed

| Part | Count | Material | Where it goes |
| --- | ---: | --- | --- |
| Board, 1200 × 280 × 18 mm | 1 | Oak | On the brackets |
| Bracket | 3 | Printed, PETG | At the wall, 400 mm apart |
| Screw 5 × 60 | 6 | Steel | Two in each bracket |

## Steps

1. Print the brackets.
2. Mark the holes with the paper template.
   - The outer brackets sit 200 mm from the ends.
   - The one in the middle sits at 600 mm.
3. Screw the brackets to the wall.
- [x] Board sawn to length
- [ ] Edges sanded

```python
def load(boards, weight=4.2):
    return boards * weight  # kilograms
```

Read more in the [notes](Notes.txt), or run `plan --help`.

"""


def documents(folder):
    long_names = folder / "Long names"
    write(long_names / (LONG + ".step"), (ROOT / "Tests/ColoredAssembly.step").read_bytes(), 3_600)
    for index, (name, size) in enumerate([
            ("Annual overview of all measurements in the workshop including the corrections from the second half of the year.pdf", 0),
            ("IMG_20261224_184512_workshop_shelf_with_three_brackets_and_the_new_light_above_it_edited_version_2.jpg", 0),
            ("Notes.txt", 0), ("A.txt", 0),
            ("Letter to the supplier about the delivery of the oak boards and the missing screws (second reminder).docx", 0),
            ("Backup of the settings of the printer before the update to the new version of its software.zip", 48_000),
            ("Recording of the noise that the machine makes while it is cutting the long side of the board.wav", 0),
            ("spreadsheet-with-a-name-without-any-spaces-so-that-it-cannot-be-broken-between-two-words.csv", 0),
            ("Zubehör für die Werkstatt – Übersicht der Schrauben, Dübel und Unterlegscheiben.txt", 0),
            ("قائمة المواد المطلوبة لرف الورشة مع جميع القياسات.txt", 0)]):
        kind = name.rsplit(".", 1)[1]
        data = {"pdf": lambda: pdf([("Overview", ["One line of text."] * 5)]), "docx": lambda: docx(["Good morning,"]),
                "wav": lambda: sound(2), "jpg": lambda: photo(480, 360, False, 5)}.get(kind)
        body = data() if data else (os.urandom(size) if size else "Name,Count\nScrew,12\n" * 40)
        (jpeg if kind == "jpg" else write)(long_names / name, body, 7_200 * (index + 1))
    (long_names / "Photos of the workshop before and after the new shelves were put up").mkdir()
    write(long_names / "Photos of the workshop before and after the new shelves were put up/Notes.txt", "Two photos are missing.\n")

    viewer = folder / "Viewer"
    write(viewer / "Pictures/Photo 1 of the workshop shelf with its new light.png", photo(3200, 2400, False, 11, 8), 60)
    jpeg(viewer / "Pictures/Photo 2.jpg", photo(1200, 900, True, 12), 120)
    jpeg(viewer / "Pictures/Photo 3.jpg", photo(900, 1200, False, 13), 180)
    text = ["This line is number %d of the page, and it is long enough to reach the right edge." % i for i in range(1, 42)]
    write(viewer / "Documents/Report about the workshop shelf and its brackets, second edition.pdf",
          pdf([("Workshop shelf, page %d" % page, text) for page in range(1, 5)]))
    write(viewer / "Documents/Letter.docx", docx(["Good morning,"] + [" ".join(text[:4])] * 12))
    write(viewer / "Media/Film of the workshop shelf being put up.mp4", base64.b64decode(FILM))
    write(viewer / "Media/Sound of the saw.wav", sound())
    write(viewer / "Text/Shelf planner for the workshop.py", code(420))
    write(viewer / "Text/Plan for the workshop shelf with brackets.md", MARKDOWN * 4)
    write(viewer / "Text/Notes.txt", "The shelf is 1200 mm long.\n" * 60)
    write(viewer / "Drawings/Drawing of the bracket with two sheets.dxf", dxf())
    write(viewer / "Models/Assembly of the shelf with coloured parts.step", (ROOT / "Tests/ColoredAssembly.step").read_bytes())
    write(viewer / "Models/Hole gauge.stl", (ROOT / "Tests/HoleGauge.stl").read_bytes())
    presets = ('{"parameterSets": {"Narrow shelf": {"width": "40", "height": "30"}, "Wide shelf for the long wall": '
               '{"width": "140", "height": "60"}}, "fileFormatVersion": "1"}')
    write(viewer / "OpenSCAD/Bracket for the shelf.scad", SCAD)
    write(viewer / "OpenSCAD/Bracket for the shelf.json", presets)
    write(viewer / "OpenSCAD/Bracket with a mistake.scad", "width = 20;\nmodule plate() {\n    cube([width, 10, 5)\n}\nplate();\n")
    write(viewer / "Print/Bracket for the shelf, 40 layers.gcode", gcode(40, "one plate"))
    sliced = io.BytesIO()
    with zipfile.ZipFile(sliced, "w", zipfile.ZIP_DEFLATED) as z:
        for plate, layers in ((1, 24), (2, 12)):
            z.writestr("Metadata/plate_%d.gcode" % plate, gcode(layers, "plate %d" % plate))
            z.writestr("Metadata/plate_%d.png" % plate, photo(256, 256, plate == 1, plate))
    write(viewer / "Print/Brackets on two plates.gcode.3mf", sliced.getvalue())

    review = folder / "Storage review"
    rnd = random.Random(7)
    for group in range(6):
        data = bytes(rnd.randrange(256) for _ in range(4_000)) * (12 * (group + 1))
        for copy, place in enumerate(["Drawings of the first year", "Copies/Backup from the old computer in the office", "Copies"][:2 + group % 2]):
            write(review / place / ("Measurement %d of the workshop shelf%s.dat" % (group + 1, " (copy)" * copy)), data, 9_000 * copy)
    for name in ["Empty folder", "Copies/Another empty folder with a longer name", "Drawings of the first year/New folder"]:
        (review / name).mkdir(parents=True)

    left, right = folder / "Compare A", folder / "Compare B"
    for index in range(3):
        write(left / ("Only on the left, drawing number %d of the workshop shelf.txt" % (index + 1)), "Left\n" * 9)
        write(right / ("Only on the right %d.txt" % (index + 1)), "Right\n" * 7)
        write(left / ("Newer on the left %d.txt" % (index + 1)), "New\n" * 8, 0)
        write(right / ("Newer on the left %d.txt" % (index + 1)), "Old\n" * 6, 90_000)
        for side in (left, right):
            write(side / ("The same on both sides %d.txt" % (index + 1)), "Same\n" * 5, 5_000)
    write(left / "Newer on the right.txt", "Old\n", 90_000)
    write(right / "Newer on the right.txt", "New\n" * 3)
    write(left / "Another size at the same time.txt", "Short\n", 700)
    write(right / "Another size at the same time.txt", "Much longer\n" * 30, 700)

    fixed = folder / "Read-only folder with a long name"
    for index in range(5):
        for copy in range(2):
            write(fixed / ("Measurement %d of the workshop shelf%s.dat" % (index + 1, " (copy)" * copy)), b"%d" % index * 30_000)
    write(fixed / "Bracket for the shelf.scad", SCAD)

    questions = folder / "Questions"
    write(questions / (LONG + ".txt"), "One\n" * 5)
    write(questions / "Drawing.txt", "Two\n" * 5)
    write(questions / "Letter.txt", "Three\n" * 5)
    write(questions / "Locked drawings of the workshop.7z", base64.b64decode(LOCKED))
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as z:
        z.writestr("Notes.txt", "Notes\n")
    write(questions / "Packed drawings.zip", data.getvalue())
    for name in (LONG + ".txt", "Drawing.txt", "Letter.txt"):
        write(folder / "Questions, the other side" / name, "An older one\n", 90_000)

    write(folder / "Empty/.keep", "")
    (folder / "Empty/.keep").unlink()
    write(folder / "Notes.txt", "The shelf is 1200 mm long.\n")


def main():
    target = Path(sys.argv[1])
    if target.exists():
        shutil.rmtree(target)
    documents(target / "Documents")
    jpeg(target / "Backgrounds/dark.jpg", photo(1320, 2868, True, 3, 6))
    jpeg(target / "Backgrounds/bright.jpg", photo(1320, 2868, False, 4, 6))
    # What the SFTP test server shows, in a folder of its own.
    served = target / "Server"
    for name in [LONG + ".txt", "Letter.txt", "Photo 1.jpg", "Plan for the workshop shelf with brackets.md"]:
        write(served / name, "One line of text.\n")
    for name in ["Drawings", "Photos of the workshop before and after the new shelves were put up"]:
        (served / name).mkdir()
    count = sum(1 for p in target.rglob("*") if p.is_file())
    print("Made", count, "files,", sum(p.stat().st_size for p in target.rglob("*") if p.is_file()) // 1024, "KB in", target)


main()
