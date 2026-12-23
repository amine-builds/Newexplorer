#!/usr/bin/env python3
"""Measures how long the files of a pane stay blank after a switch, from a screen recording.

    python3 Scripts/pane_switch_measure.py video.mp4                      any recording: lists each switch it finds
    python3 Scripts/pane_switch_measure.py --runs folder --out results    the recordings of pane-switch.yml
    python3 Scripts/pane_switch_measure.py --selftest                     checks the verdict with made-up rows

Needs ffmpeg and numpy. For each switch it takes the settled picture just before the next switch, counts the sharp
edges (text and icons) in the lower part of the screen, and reports when 80 % of them had come back for good.
A slide that shows its files gives about 0.2 s. Build 79 on an iPhone with iOS 27.2 gave 0.92 s.
"""
import argparse
import json
import pathlib
import statistics
import subprocess
import sys

import numpy as np

# The steps of paneProbe() in Scripts/pane_switch_probe.py.
ORDER = ["tabs", "panes", "tabs", "panes", "tabs", "panes", "tabs", "tab2", "tab1", "tab2", "tab1"]
FPS, WIDTH = 60, 330
PANES = (0.16, 0.92)        # between the title bar and the bottom bar, whose clock and icons may change at any time
ROWS = (0.64, 0.90)         # the list of the lower pane; in tab mode, the lower part of the only list
GOOD, BAD = 0.35, 0.60      # seconds: files there with the slide; files blank


def frames(video):
    size = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
                           "-of", "csv=p=0", str(video)], capture_output=True, text=True, check=True).stdout
    width, height = [int(n) for n in size.strip().strip(",").split(",")[:2]]
    if width > height:
        raise SystemExit(f"{video}: hold the phone upright for the recording.")
    rows = round(height * WIDTH / width / 2) * 2
    pipe = subprocess.Popen(["ffmpeg", "-v", "error", "-i", str(video), "-vf", f"fps={FPS},scale={WIDTH}:{rows}:flags=area,format=gray",
                             "-f", "rawvideo", "-"], stdout=subprocess.PIPE)
    out = []
    while True:
        data = pipe.stdout.read(WIDTH * rows)
        if len(data) < WIDTH * rows:
            break
        out.append(np.frombuffer(data, np.uint8).reshape(rows, WIDTH))
    pipe.wait()
    if not out:
        raise SystemExit(f"{video}: no pictures in this file.")
    return np.stack(out)


def edges(picture):
    """How many sharp steps the list area has: many with files, almost none when it is blank."""
    rows = picture.shape[0]
    area = picture[int(rows * ROWS[0]):int(rows * ROWS[1])].astype(np.int16)
    return int((np.abs(np.diff(area, axis=1)) > 14).sum())


def switches(film):
    """The first changed frame of each switch: something moves after a still moment and the picture ends up different."""
    top, bottom = [int(film.shape[1] * part) for part in PANES]
    small = film[:, top:bottom:3, ::3].astype(np.int16)
    moved = np.concatenate([[0.0], np.abs(np.diff(small, axis=0)).mean(axis=(1, 2))])
    found, still = [], 0
    for i in range(1, len(film)):
        if moved[i] < 0.25:
            still += 1
            continue
        if still >= int(0.5 * FPS):
            ahead = small[i:min(i + FPS, len(film))]
            if np.abs(ahead - small[i - 1]).mean(axis=(1, 2)).max() > 2:
                found.append(i)
        still = 0
    return found, moved


def measure(video):
    film = frames(video)
    found, moved = switches(film)
    ink = np.array([edges(p) for p in film])
    out = []
    for n, start in enumerate(found):
        end = found[n + 1] if n + 1 < len(found) else len(film)
        settled = int(np.median(ink[max(start, end - 12):max(end - 2, start + 1)]))
        if settled < 150:
            out.append({"at": round(start / FPS, 3), "blank": None})
            continue
        share = ink[start:end] / settled
        back = len(share)
        for i in range(len(share)):
            if share[i] >= 0.8 and (share[i:i + 6] >= 0.7).all() and share[i:].min() >= 0.5:
                back = i
                break
        still = [i for i in range(start, end) if moved[i] >= 0.25]
        out.append({"at": round(start / FPS, 3), "blank": round(back / FPS, 3), "least": round(float(share.min()), 2),
                    "motion": round((still[-1] - start) / FPS, 3) if still else 0.0, "frame": start})
    return film, out


def probe_steps(found):
    """The probe's own steps: the last ones, 2.5 s apart. Starting the app and opening the folders come before them."""
    steps = found[-len(ORDER):]
    times = [row["at"] for row in steps]
    if len(steps) < len(ORDER) or any(not 1.9 < b - a < 3.6 for a, b in zip(times, times[1:])):
        return None
    return steps


def sheet(film, start, path):
    """The pictures around one switch, side by side, to look at. Without a switch, eight moments of the whole film."""
    if start is None:
        picks = [film[len(film) * k // 8] for k in range(8)]
    else:
        picks = [film[min(max(start + round(s * FPS), 0), len(film) - 1)] for s in (-0.02, 0.05, 0.12, 0.25, 0.45, 0.7, 1.0, 1.5)]
    strip = np.hstack(picks)
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "gray", "-s", f"{strip.shape[1]}x{strip.shape[0]}",
                    "-i", "-", str(path)], input=strip.tobytes(), check=True)


def verdict(seconds):
    if seconds is None:
        return "not measured"
    return "good" if seconds <= GOOD else "lags" if seconds >= BAD else "unclear"


def slowest(middle):
    """Build 80 (R1-10): the slowest of the four medians; one that couldn't be measured leaves the whole unmeasured."""
    times = [middle.get(k) for k in ("panes", "tabs", "tab2", "tab1")]
    return None if None in times else max(times)


def judge(table, unreadable):
    """The table, its text and whether the run passes. Each row has "blank" (four medians) or only "switches"."""
    lines = ["| Recording | Tabs to panes | Panes to tabs | To tab 2 | To tab 1 | Verdict (slowest of the four) |", "|---|---|---|---|---|---|"]
    show = lambda v: "–" if v is None else f"{v:.2f} s"
    for name, row in table.items():
        if "blank" not in row:
            lines.append(f"| {name} | – | – | – | – | not readable |")
            continue
        b = row["blank"]
        lines.append(f"| {name} | {show(b.get('panes'))} | {show(b.get('tabs'))} | {show(b.get('tab2'))} | {show(b.get('tab1'))} | {row['verdict']} |")
    text = "Time until the files are back after a switch (median).\n\n" + "\n".join(lines) + "\n"
    if unreadable:
        text += "\nNot readable (see the pictures): " + ", ".join(unreadable) + ".\n"
    before = next((table[n]["verdict"] for n in ("now-old", "b79-shipped") if "verdict" in table.get(n, {})), None)
    now = table.get("now-shipped", {}).get("verdict")
    measured = now not in (None, "not measured")
    if before == "lags":
        text += "\nThe old slide lags here as on the iPhone, so these numbers count. "
        text += f"This build: {now or 'not measured'}.\n"
        ok = measured and now == "good"
    else:
        text += "\nThe old slide doesn't lag here, so these numbers can't show whether the lag is gone.\n"
        ok = measured and now != "lags"
    return text, not unreadable and ok


def selftest():
    """Build 80 (R1-10): made-up rows, no films."""
    def row(*four):
        middle = dict(zip(("panes", "tabs", "tab2", "tab1"), four))
        return {"blank": middle, "verdict": verdict(slowest(middle))}
    lagging = row(0.90, 0.90, 0.90, 0.90)
    cases = [
        ("one fast column doesn't hide three slow ones", {"now-old": lagging, "now-shipped": row(0.20, 0.90, 0.90, 0.90)}, False),
        ("four fast columns pass when the old slide lags", {"now-old": lagging, "now-shipped": row(0.20, 0.20, 0.20, 0.20)}, True),
        ("one missing median is not measured", {"now-old": lagging, "now-shipped": row(0.20, None, 0.20, 0.20)}, False),
        ("without a lagging old slide, this build mustn't lag", {"now-old": row(0.20, 0.20, 0.20, 0.20), "now-shipped": row(0.20, 0.90, 0.20, 0.20)}, False),
        ("without a lagging old slide, unclear is enough", {"now-old": row(0.20, 0.20, 0.20, 0.20), "now-shipped": row(0.20, 0.45, 0.20, 0.20)}, True),
        ("this build not filmed", {"now-old": lagging}, False),
    ]
    failed = []
    for name, table, want in cases:
        text, ok = judge(table, [])
        if ok != want:
            failed.append(name)
        if name == "one missing median is not measured" and "| not measured |" not in text:
            failed.append(name + " (table)")
        if name == "without a lagging old slide, unclear is enough" and "can't show whether the lag is gone" not in text:
            failed.append(name + " (text)")
    text, ok = judge({"now-old": lagging, "now-shipped": {"switches": []}}, ["now-shipped"])
    if ok or "| now-shipped | – | – | – | – | not readable |" not in text:
        failed.append("a recording that can't be read")
    for name in failed:
        print("FAILED:", name)
    print(f"{len(cases) + 1 - len(failed)} of {len(cases) + 1} self-test cases passed.")
    return not failed


def runs(folder, out):
    out.mkdir(parents=True, exist_ok=True)
    table, unreadable = {}, []
    for video in sorted(folder.rglob("*.mp4")):
        film, found = measure(video)
        name = video.stem                                  # <build>-<way>
        steps = probe_steps(found)
        if steps is None:
            unreadable.append(name)
            table[name] = {"switches": found}
            sheet(film, None, out / f"{name}.png")
            continue
        kinds = {}
        for kind, row in zip(ORDER, steps):
            kinds.setdefault(kind, []).append(row["blank"])
            row["to"] = kind
        middle = {k: (round(statistics.median(v), 3) if None not in v else None) for k, v in kinds.items()}
        table[name] = {"blank": middle, "verdict": verdict(slowest(middle)), "switches": steps}
        sheet(film, steps[1].get("frame"), out / f"{name}.png")
    text, ok = judge(table, unreadable)
    (out / "pane-switch.json").write_text(json.dumps(table, indent=1))
    (out / "pane-switch.md").write_text(text)
    print(text)
    return ok


if __name__ == "__main__":
    ask = argparse.ArgumentParser()
    ask.add_argument("video", nargs="?", type=pathlib.Path)
    ask.add_argument("--runs", type=pathlib.Path)
    ask.add_argument("--out", type=pathlib.Path, default=pathlib.Path("pane-switch-results"))
    ask.add_argument("--selftest", action="store_true", help="check the verdict with made-up rows")
    given = ask.parse_args()
    if given.selftest:
        sys.exit(0 if selftest() else 1)
    if given.runs:
        sys.exit(0 if runs(given.runs, given.out) else 1)
    if not given.video:
        ask.error("give a recording, or --runs with a folder")
    for row in measure(given.video)[1]:
        print(row, verdict(row["blank"]))
