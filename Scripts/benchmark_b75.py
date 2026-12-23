#!/usr/bin/env python3
"""Build 75 (NX075-09), Build 76 (NX076-01): repeatable transfer benchmark helper.

Runs on the PC. It never reads, changes or deletes anything outside the `.NX-bench-*` folders it makes.

  generate  Makes a new `.NX-bench-<id>` folder with random payloads (OS random bytes) and a SHA-256
            manifest. Payload A: one 4 GiB file. Payload B: 500 files of 128 KiB in 10 folders.
            It is built under `.NX-bench-<id>.partial` and renamed only when complete, so a stop
            (Ctrl+C, a full disk) leaves nothing half made: the partial folder is removed on the way out,
            and `cleanup` removes one left by a killed process.
  verify    Checks a received folder against a manifest: every file present with the same SHA-256,
            nothing missing, and no extra file at all (a `name (2).bin` copy or any other name).
  parse     Reads `transfer_timing` records from exported diagnostics (the iPhone ZIP, its
            `iphone-events.jsonl` / `pc-companion.jsonl`, or the PC's `NewExplorer-Diagnostics.jsonl`)
            and prints prep, transfer, final and total times with effective MB/s (completed payload bytes
            over the whole measured time). Build 76 records are grouped by their full context (both builds,
            engine, initiator, direction, route history, workload and settings); each run counts once
            across repeated exports and both ends; conflicting copies are rejected; Build 73 to 75 records
            are shown as legacy and never count toward tuning.
  cleanup   Removes `.NX-bench-*` folders directly inside a folder, only those that carry the marker
            file this script writes.
  selftest  Runs the above on small payloads in a temporary folder.

Examples:
  python3 Scripts/benchmark_b75.py generate --out D:\\bench
  python3 Scripts/benchmark_b75.py verify --manifest D:\\bench\\.NX-bench-1a2b\\manifest.json --dir E:\\received
  python3 Scripts/benchmark_b75.py parse NewExplorer-Diagnostics-2026-12-17.zip
  python3 Scripts/benchmark_b75.py cleanup --root D:\\bench
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import re
import secrets
import shutil
import signal
import statistics
import sys
import tempfile
import zipfile
from pathlib import Path

PREFIX = ".NX-bench-"
MARKER = ".nx-bench"
MANIFEST = "manifest.json"
CHUNK = 4 * 1024 * 1024
LARGE_BYTES = 4 * 1024 ** 3
SMALL_COUNT = 500
SMALL_BYTES = 128 * 1024
SMALL_FOLDERS = 10
COPY_SUFFIX = re.compile(r" \(\d+\)(\.[^.]*)?$")


# ---------------------------------------------------------------- generate

def _write_random(path: Path, size: int) -> str:
    digest = hashlib.sha256()
    with open(path, "xb") as out:
        left = size
        while left:
            block = os.urandom(min(CHUNK, left))
            out.write(block)
            digest.update(block)
            left -= len(block)
        out.flush()
        os.fsync(out.fileno())
    return digest.hexdigest()


def generate(out_dir: Path, large: int = LARGE_BYTES, count: int = SMALL_COUNT, small: int = SMALL_BYTES,
             folders: int = SMALL_FOLDERS) -> Path:
    out_dir = out_dir.resolve()
    if not out_dir.is_dir():
        raise SystemExit(f"Not a folder: {out_dir}")
    if count and (folders < 1 or count % folders):
        raise SystemExit("--small-count must split evenly into --folders.")
    need = large + count * small + 64 * 1024 * 1024
    free = shutil.disk_usage(out_dir).free
    if free < need:
        raise SystemExit(f"Not enough free space: need {need} bytes, {free} free.")
    ident = secrets.token_hex(4)
    final = out_dir / f"{PREFIX}{ident}"
    partial = out_dir / f"{PREFIX}{ident}.partial"
    partial.mkdir()  # fails if it exists: never reuses a folder
    (partial / MARKER).write_text("NewExplorer benchmark workspace. Safe to delete.\n", encoding="utf-8")

    def stop(signum, _frame):
        raise KeyboardInterrupt(signum)

    old = signal.signal(signal.SIGINT, stop)
    old_term = signal.signal(signal.SIGTERM, stop) if hasattr(signal, "SIGTERM") else None
    try:
        files: dict[str, dict] = {}
        if large:
            (partial / "A").mkdir()
            files["A/large.bin"] = {"bytes": large, "sha256": _write_random(partial / "A" / "large.bin", large)}
        if count:
            per = count // folders
            for f in range(folders):
                sub = partial / "B" / f"f{f:02d}"
                sub.mkdir(parents=True)
                for i in range(per):
                    rel = f"B/f{f:02d}/s{i:03d}.bin"
                    files[rel] = {"bytes": small, "sha256": _write_random(partial / rel, small)}
        manifest = {"schema": 1, "workspace": final.name, "files": files,
                    "payload_a_bytes": large, "payload_b_count": count, "payload_b_bytes": count * small}
        (partial / MANIFEST).write_text(json.dumps(manifest, indent=1, sort_keys=True), encoding="utf-8")
        partial.rename(final)
        return final
    except BaseException:
        _remove_workspace(partial)
        raise
    finally:
        signal.signal(signal.SIGINT, old)
        if old_term is not None:
            signal.signal(signal.SIGTERM, old_term)


# ---------------------------------------------------------------- verify

def _sha(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(CHUNK), b""):
            digest.update(block)
    return digest.hexdigest()


def verify(manifest_path: Path, received: Path) -> dict:
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        raise SystemExit(f"verify: {manifest_path.name} is missing or not a benchmark manifest")
    if not isinstance(manifest, dict) or not isinstance(manifest.get("files"), dict):
        raise SystemExit(f"verify: {manifest_path.name} is not a benchmark manifest")
    want = manifest["files"]
    result = {"pass": [], "mismatch": [], "missing": [], "extra": [], "copies": []}
    for rel, info in sorted(want.items()):
        p = received / rel
        if not p.is_file():
            result["missing"].append(rel)
        elif p.stat().st_size != info["bytes"] or _sha(p) != info["sha256"]:
            result["mismatch"].append(rel)
        else:
            result["pass"].append(rel)
    known = {Path(r).as_posix() for r in want}
    for p in sorted(received.rglob("*")):
        if not p.is_file() or p.name in (MANIFEST, MARKER):
            continue
        rel = p.relative_to(received).as_posix()
        if rel in known:
            continue
        (result["copies"] if COPY_SUFFIX.search(p.name) else result["extra"]).append(rel)
    # Build 76 (NX076-01): the destination must hold exactly the payload set. An extra file (a duplicate
    # under any name) fails the check as much as a "(2)" copy does.
    result["ok"] = not (result["mismatch"] or result["missing"] or result["copies"] or result["extra"])
    return result


# ---------------------------------------------------------------- parse

# Build 76 (NX076-01): records carry `timing_v` 2 with the context a fair comparison needs. Rows without
# it (Builds 73 to 75) stay readable but are labelled legacy, their missing context shows as "?", and
# they never count toward tuning.
TEXT_FIELDS = ("kind", "outcome", "transport", "engine", "initiator", "route_seq", "workload", "profile", "run", "trial")
NUMBER_FIELDS = ("prep_ms", "xfer_ms", "final_ms", "total_ms", "bytes", "switches", "route_changes", "waits",
                 "retries", "retry_bytes", "files", "chunk_req", "chunk_eff", "workers_req", "workers_eff",
                 "mem_peak", "thermal_start", "thermal_end", "timing_v")
FLAG_FIELDS = ("verified", "adaptive")
OPAQUE_ID = re.compile(r"^[0-9a-f]{8,64}$")


def _number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def _build_number(value) -> str:
    """The build number from a version such as "2.0.76" or "development"; "?" when unknown."""
    if isinstance(value, int) and not isinstance(value, bool) and value > 0:
        return str(value)
    if isinstance(value, str):
        last = value.rsplit(".", 1)[-1]
        if last.isdigit():
            return last
    return "?"


def _rows_from_text(text: str, source: str) -> list[dict]:
    rows = []
    for line in text.splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if not isinstance(row, dict) or row.get("stage") != "transfer_timing":
            continue
        fields = row.get("data") if isinstance(row.get("data"), dict) else row  # the PC nests its fields
        rec = {"source": source, "component": str(row.get("component", "?")), "operation": row.get("operation", ""),
               "utc_ms": row.get("utc_ms", 0), "seq": row.get("seq"), "pid": row.get("pid"),
               "build": _build_number(row.get("build"))}
        for key in TEXT_FIELDS:
            value = fields.get(key)
            rec[key] = str(value) if isinstance(value, str) and value else "?"
        for key in NUMBER_FIELDS:
            rec[key] = _number(fields.get(key))
        for key in FLAG_FIELDS:
            value = fields.get(key)
            rec[key] = value if isinstance(value, bool) else None
        # B76-13: the peer's build may be a number (76) or a version ("2.0.76"); both are read.
        rec["peer_build"] = _build_number(fields.get("peer_build"))
        rec["legacy"] = rec["timing_v"] is None or rec["timing_v"] < 2
        # Only opaque ids are used to match records, never a name or a path.
        for key in ("run", "trial"):
            if not OPAQUE_ID.match(rec[key]):
                rec[key] = "?"
        if not OPAQUE_ID.match(str(rec["operation"] or "")):
            rec["operation"] = ""
        if rec["total_ms"] is None or rec["bytes"] is None:
            continue  # an incomplete record is not a run
        rows.append(rec)
    return rows


def _identity(r: dict) -> tuple:
    """One record, however many exports carry it. A record without its full position in the log
    (older or hand-made files) is matched by its whole content instead, so two different rows that
    merely lack a position are never mistaken for one."""
    if r["pid"] is None or r["seq"] is None or r["utc_ms"] is None:
        return ("content",) + _content(r)
    return (r["component"], r["pid"], r["seq"], r["utc_ms"], r["operation"])


def _content(r: dict) -> tuple:
    return tuple((k, r[k]) for k in sorted(r) if k != "source")


def _logical_key(r: dict) -> tuple:
    """One logical run: by its run id for Build 76 records (both ends share it), else by the record."""
    if not r["legacy"] and r["run"] != "?":
        return ("run", r["run"], r["trial"])
    return ("record",) + _identity(r)


def _initiator_component(r: dict) -> str:
    return {"iphone": "iphone", "pc": "engine"}.get(r["initiator"], "")


def dedupe(rows: list[dict]) -> tuple[list[dict], list[dict]]:
    """Counts each logical run once across repeated exports and both endpoints. Two different records
    claiming the same record or the same run from the same side are a conflict: both are rejected."""
    seen: dict[tuple, dict] = {}
    conflicts: dict[tuple, dict] = {}
    for r in rows:
        ident = _identity(r)
        if ident in conflicts:
            continue
        kept = seen.get(ident)
        if kept is None:
            seen[ident] = r
        elif _content(kept) != _content(r):
            conflicts[ident] = r
            del seen[ident]
    runs: dict[tuple, list[dict]] = {}
    for r in seen.values():
        runs.setdefault(_logical_key(r), []).append(r)
    out, rejected = [], [dict(r, reject="conflicting copies of one record") for r in conflicts.values()]
    for key, items in runs.items():
        if len(items) == 1:
            out.append(items[0])
            continue
        by_side: dict[str, list[dict]] = {}
        for r in items:
            by_side.setdefault(r["component"], []).append(r)
        if any(len(v) > 1 for v in by_side.values()):
            rejected += [dict(r, reject="one run recorded twice by the same side") for r in items]
            continue
        lead = next((r for r in items if r["component"] == _initiator_component(r)), None)
        if lead is None or len({(r["engine"], r["kind"], r["initiator"]) for r in items}) != 1:
            rejected += [dict(r, reject="the two ends disagree about this run") for r in items]
            continue
        lead = dict(lead)
        lead["peer_record"] = next(r for r in items if r is not lead and r["component"] != lead["component"])
        out.append(lead)
    out.sort(key=lambda r: r["utc_ms"] or 0)
    return out, rejected


def route_label(r: dict) -> str:
    """The route a run used. A run that changed route is labelled with its whole sequence."""
    if r["legacy"]:
        # B76-13: an older record only says how many times it switched; a switched run is never
        # grouped with one that stayed on its route.
        return ("switched:" + r["transport"]) if (r["switches"] or 0) > 0 else r["transport"]
    changes = r["route_changes"] or 0
    if changes:
        return "switched:" + r["route_seq"]
    return r["transport"]


def exclusion(r: dict) -> str | None:
    """Why a run can't inform tuning, or None when it can."""
    if r["legacy"]:
        return "legacy record without context"
    if r["outcome"] != "done":
        return "not completed"
    if r["verified"] is not True:
        return "not verified"
    if (r["route_changes"] or 0) > 0:
        return "route changed"
    if (r["waits"] or 0) > 0:
        return "waited for a reconnect"
    if (r["retries"] or 0) > 0 or (r["retry_bytes"] or 0) > 0:
        return "retried"
    if (r["thermal_end"] or 0) >= 2 or (r["thermal_start"] or 0) >= 2:
        return "device was hot"
    if not r["total_ms"]:
        return "no elapsed time"
    if "?" in (r["engine"], r["initiator"], r["workload"]):
        return "missing context"
    return None


def context(r: dict) -> tuple:
    """Runs are compared only with runs of the same context: never across builds, engines, directions,
    workloads, profiles or switched routes."""
    return (r["component"], r["build"], r["peer_build"], r["engine"], r["initiator"], r["kind"], route_label(r),
            r["workload"], r["profile"], r["chunk_eff"], r["workers_eff"], r["adaptive"], r["legacy"])


CONTEXT_KEYS = ("component", "build", "peer_build", "engine", "initiator", "kind", "route", "workload", "profile",
                "chunk_eff", "workers_eff", "adaptive", "legacy")


def load(paths: list[Path]) -> tuple[list[dict], list[dict]]:
    rows, thermal = [], []
    for path in paths:
        if not path.is_file():
            raise SystemExit(f"parse: {path.name} is not a file")
        if path.suffix.lower() == ".zip" and not zipfile.is_zipfile(path):
            raise SystemExit(f"parse: {path.name} is not a readable ZIP")
        if zipfile.is_zipfile(path):
            with zipfile.ZipFile(path) as z:
                for name in z.namelist():
                    if name.endswith(".jsonl"):
                        rows += _rows_from_text(z.read(name).decode("utf-8", "replace"), f"{path.name}:{name}")
                    elif name.endswith("report.json"):
                        try:
                            report = json.loads(z.read(name))
                            thermal.append({"source": path.name, "device": report.get("device", {})})
                        except ValueError:
                            pass
        else:
            rows += _rows_from_text(path.read_text(encoding="utf-8", errors="replace"), path.name)
    rows.sort(key=lambda r: r["utc_ms"] or 0)
    return rows, thermal


def _mbps(bytes_: int | None, ms: int | None) -> float | None:
    """MB/s of completed payload bytes over a measured elapsed time; None when either is unknown or zero."""
    if not bytes_ or not ms:
        return None
    return bytes_ / 1e6 / (ms / 1000)


def summarize(rows: list[dict]) -> list[dict]:
    """Groups by full context after de-duplication. Each line says how many runs could inform tuning."""
    runs, rejected = dedupe(rows)
    groups: dict[tuple, list[dict]] = {}
    for r in runs:
        if r["outcome"] == "done":
            groups.setdefault(context(r), []).append(r)
    out = []
    for key, items in sorted(groups.items(), key=lambda kv: tuple(str(x) for x in kv[0])):
        line = dict(zip(CONTEXT_KEYS, key))
        line["runs"] = len(items)
        eligible = [i for i in items if exclusion(i) is None]
        line["eligible"] = len(eligible)
        reasons: dict[str, int] = {}
        for i in items:
            why = exclusion(i)
            if why:
                reasons[why] = reasons.get(why, 0) + 1
        if reasons:
            line["excluded"] = reasons
        # B76-13: the numbers come from the eligible runs only, so a run that waited or retried never pulls a
        # clean median. A group with no eligible run still shows its numbers, marked as such.
        basis = eligible or items
        line["stats_from"] = "eligible runs" if eligible else "all runs (none eligible)"
        for k in ("prep_ms", "xfer_ms", "final_ms", "total_ms"):
            values = [i[k] for i in basis if i[k] is not None]
            if values:
                line[k] = {"median": statistics.median(values), "min": min(values), "max": max(values)}
        eff = [m for m in (_mbps(i["bytes"], i["total_ms"]) for i in basis) if m]
        if eff:
            line["effective_mbps"] = {"median": statistics.median(eff), "min": min(eff), "max": max(eff)}
        # The copy phase only, from the first byte sent to the last one confirmed. Not a link speed.
        phase = [m for m in (_mbps(i["bytes"], i["xfer_ms"]) for i in basis if not i["legacy"]) if m]
        if phase:
            line["copy_phase_mbps"] = {"median": statistics.median(phase), "min": min(phase), "max": max(phase)}
        out.append(line)
    return out


def rejected_summary(rows: list[dict]) -> dict:
    """How many records were rejected as conflicting, and why. Kept apart from the groups."""
    _, rejected = dedupe(rows)
    return {"rejected": len(rejected), "reasons": sorted({r["reject"] for r in rejected})}


def print_table(rows: list[dict]) -> None:
    runs, rejected = dedupe(rows)
    head = (f"{'component':9} {'build':>5} {'engine':22} {'init':6} {'kind':9} {'route':18} {'outcome':9} "
            f"{'bytes':>13} {'total':>9} {'eff MB/s':>9} {'chg':>3} {'wait':>4} {'retry':>5} note")
    print(head)
    for r in runs:
        eff = _mbps(r["bytes"], r["total_ms"])
        note = exclusion(r) or "eligible"
        print(f"{r['component']:9} {r['build']:>5} {r['engine']:22} {r['initiator']:6} {r['kind']:9} "
              f"{route_label(r):18} {r['outcome']:9} {r['bytes'] or 0:>13} {r['total_ms'] or 0:>9} "
              f"{(eff or 0):>9.1f} {r['route_changes'] or 0:>3} {r['waits'] or 0:>4} {r['retries'] or 0:>5} {note}")
    for r in rejected:
        print(f"REJECTED {r['component']} {r['operation'] or '-'}: {r['reject']}")


# ---------------------------------------------------------------- cleanup

def _remove_workspace(path: Path) -> bool:
    if not path.name.startswith(PREFIX) or not path.is_dir() or path.is_symlink():
        return False
    if not (path / MARKER).is_file():
        return False
    shutil.rmtree(path)
    return True


def cleanup(root: Path) -> list[str]:
    removed = []
    for child in sorted(root.iterdir()):
        if child.name.startswith(PREFIX) and _remove_workspace(child):
            removed.append(child.name)
    return removed


# ---------------------------------------------------------------- selftest

def selftest() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        ws = generate(root, large=3 * CHUNK + 17, count=20, small=4096, folders=4)
        assert not list(root.glob("*.partial")), "partial folder left"
        manifest = ws / MANIFEST
        data = json.loads(manifest.read_text())
        assert len(data["files"]) == 21
        # A faithful copy passes.
        copy = root / "received"
        shutil.copytree(ws, copy)
        assert verify(manifest, copy)["ok"]
        # A changed byte, a missing file and a "(2)" copy fail.
        target = copy / "B/f01/s002.bin"
        raw = bytearray(target.read_bytes()); raw[0] ^= 1; target.write_bytes(bytes(raw))
        (copy / "B/f02/s000.bin").unlink()
        shutil.copy(copy / "B/f03/s001.bin", copy / "B/f03/s001 (2).bin")
        res = verify(manifest, copy)
        assert res["mismatch"] == ["B/f01/s002.bin"] and res["missing"] == ["B/f02/s000.bin"]
        assert res["copies"] == ["B/f03/s001 (2).bin"] and not res["ok"]
        # An interrupted generation leaves nothing behind.
        before = set(os.listdir(root))
        real = _write_random
        calls = {"n": 0}

        def failing(path, size):
            calls["n"] += 1
            if calls["n"] == 3:
                raise KeyboardInterrupt
            return real(path, size)

        globals()["_write_random"] = failing
        try:
            generate(root, large=1024, count=4, small=1024, folders=2)
            raise AssertionError("expected an interruption")
        except KeyboardInterrupt:
            pass
        finally:
            globals()["_write_random"] = real
        assert set(os.listdir(root)) == before, "interrupted workspace was left"
        # Cleanup touches only marked benchmark folders.
        keep = root / f"{PREFIX}not-ours"
        keep.mkdir()
        (keep / "user.txt").write_text("keep")
        removed = cleanup(root)
        assert removed == [ws.name] and keep.exists() and copy.exists()
        # Parsing: PC records nest fields under "data", iPhone records keep them at the top.
        pc = {"schema": 72, "component": "engine", "utc_ms": 2, "seq": 1, "stage": "transfer_timing",
              "data": {"kind": "to_iphone", "outcome": "done", "transport": "usb", "bytes": 4_000_000,
                       "prep_ms": 100, "xfer_ms": 1000, "final_ms": 900, "total_ms": 2000, "switches": 0}}
        phone = {"schema": 72, "component": "iphone", "utc_ms": 1, "seq": 1, "stage": "transfer_timing",
                 "kind": "to_pc", "outcome": "done", "transport": "wifi", "bytes": 8_000_000, "prep_ms": 0,
                 "xfer_ms": 2000, "final_ms": 0, "total_ms": 2000, "switches": 1, "thermal_start": 0, "thermal_end": 1}
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr("iphone-events.jsonl", json.dumps(phone) + "\n{bad\n")
            z.writestr("pc-companion.jsonl", json.dumps(pc) + "\n")
        report = root / "report.zip"
        report.write_bytes(buf.getvalue())
        rows, _ = load([report])
        assert [r["component"] for r in rows] == ["iphone", "engine"]
        summary = summarize(rows)
        eng = next(s for s in summary if s["component"] == "engine")
        assert eng["effective_mbps"]["median"] == 2.0 and eng["eligible"] == 0  # legacy rows never tune
        assert eng["excluded"] == {"legacy record without context": 1}
    regression()
    print("selftest PASS")


def _v2(run: str, **over) -> dict:
    """A Build 76 record as the iPhone writes it (fields at the top level)."""
    row = {"schema": 72, "component": "iphone", "build": "2.0.76", "utc_ms": 10, "pid": 7, "seq": 1,
           "operation": run, "stage": "transfer_timing", "timing_v": 2, "kind": "to_pc", "outcome": "done",
           "transport": "usb", "engine": "phone_upload_chunked", "initiator": "iphone", "route_seq": "usb",
           "route_changes": 0, "waits": 0, "retries": 0, "retry_bytes": 0, "workload": "a_large",
           "profile": "default", "chunk_eff": 4194304, "workers_eff": 4, "adaptive": False, "verified": True,
           "peer_build": 76, "run": run, "trial": "0" * 8, "bytes": 100_000_000, "prep_ms": 10, "xfer_ms": 900,
           "final_ms": 90, "total_ms": 1000, "files": 1}
    row.update(over)
    return row


def _parse_lines(rows: list[dict], name: str = "t.jsonl") -> list[dict]:
    return _rows_from_text("".join(json.dumps(r) + "\n" for r in rows), name)


def regression() -> None:
    """Build 76 (NX076-01): the gaps the Build 75 probe found, and the cases the plan lists."""
    run_a, run_b, run_c = "a" * 32, "b" * 32, "c" * 32
    # Two contexts (different builds and route histories) are never merged into one median.
    legacy = [{"schema": 72, "component": "iphone", "build": b, "utc_ms": i, "pid": 1, "seq": i,
               "operation": "", "stage": "transfer_timing", "kind": "copy", "outcome": "done",
               "transport": "wifi", "switches": sw, "bytes": size, "total_ms": 1000}
              for i, (b, sw, size) in enumerate([("2.0.75", 0, 100_000_000), ("2.0.74", 1, 20_000_000)])]
    once = summarize(_parse_lines(legacy))
    assert len(once) == 2 and all(g["runs"] == 1 for g in once), once
    # Importing the same export twice counts each run once.
    twice = summarize(_parse_lines(legacy) + _parse_lines(legacy, "again.jsonl"))
    assert [g["runs"] for g in twice] == [1, 1], twice
    # Both endpoints record the same logical run: it counts once, from the side that started it.
    pc_side = {"schema": 72, "component": "engine", "build": "2.0.76", "utc_ms": 11, "pid": 9, "seq": 4,
               "operation": run_a, "stage": "transfer_timing",
               "data": {k: v for k, v in _v2(run_a).items() if k not in ("schema", "component", "build", "utc_ms",
                                                                          "pid", "seq", "operation", "stage")}}
    both = dedupe(_parse_lines([_v2(run_a), pc_side]))
    assert len(both[0]) == 1 and both[0][0]["component"] == "iphone" and not both[1], both
    # A changed build is its own group.
    builds = summarize(_parse_lines([_v2(run_a), _v2(run_b, build="2.0.75", seq=2, utc_ms=20)]))
    assert sorted(g["build"] for g in builds) == ["75", "76"]
    # A wait on the same route, and a USB -> Wi-Fi -> USB run, never tune, even when they end on USB.
    waited = _v2(run_b, waits=1, seq=2, utc_ms=20)
    switched = _v2(run_c, route_seq="usb_wifi_usb", route_changes=2, seq=3, utc_ms=30)
    groups = summarize(_parse_lines([_v2(run_a), waited, switched]))
    clean = next(g for g in groups if g["route"] == "usb")
    assert clean["runs"] == 2 and clean["eligible"] == 1 and clean["excluded"] == {"waited for a reconnect": 1}
    sw = next(g for g in groups if g["route"] == "switched:usb_wifi_usb")
    assert sw["eligible"] == 0 and sw["excluded"] == {"route changed": 1}
    # Zero duration gives no speed instead of infinity or a crash.
    zero = summarize(_parse_lines([_v2(run_a, total_ms=0, xfer_ms=0)]))
    assert "effective_mbps" not in zero[0] and zero[0]["eligible"] == 0
    # A single piece and a short last piece count the bytes really moved.
    tail = summarize(_parse_lines([_v2(run_a, bytes=4_194_304 + 17, total_ms=1000)]))
    assert abs(tail[0]["effective_mbps"]["median"] - (4_194_321 / 1e6)) < 1e-9
    # A retried run is kept for inspection and never tunes.
    retried = summarize(_parse_lines([_v2(run_a, retries=1, retry_bytes=4_194_304)]))
    assert retried[0]["eligible"] == 0 and retried[0]["excluded"] == {"retried": 1}
    # Two different records claiming to be the same record are both rejected.
    conflict = dedupe(_parse_lines([_v2(run_a)]) + _parse_lines([_v2(run_a, total_ms=500)], "edited.jsonl"))
    assert not conflict[0] and len(conflict[1]) == 1
    # Ids that are not opaque (a path, a name) are never used to match records.
    named = _parse_lines([_v2("/Users/amine/big.mov")])
    assert named[0]["run"] == "?" and named[0]["operation"] == ""
    # An unexpected extra file under any name fails the payload check.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        ws = generate(root, large=4096, count=4, small=512, folders=2)
        dest = root / "received"
        dest.mkdir()
        for letter in ("A", "B"):
            shutil.copytree(ws / letter, dest / letter)
        assert verify(ws / MANIFEST, dest)["ok"]
        shutil.copyfile(dest / "A" / "large.bin", dest / "A" / "duplicate.bin")
        res = verify(ws / MANIFEST, dest)
        assert not res["ok"] and res["extra"] == ["A/duplicate.bin"], res
    regression_b76_pass2()
    regression_b80()


def regression_b80() -> None:
    """Build 80 (NX080-06 c): the runs of Auto optimize's own sizes are read and grouped by their workload id."""
    for i, word in enumerate(("speed_check", "small_one", "small_batch", "small_confirm_one", "small_confirm_batch")):
        groups = summarize(_parse_lines([_v2(f"{i:x}" * 32, workload=word)]))
        assert len(groups) == 1 and groups[0]["eligible"] == 1 and groups[0]["workload"] == word, groups


def regression_b76_pass2() -> None:
    """Build 76 Pass 2: Neon's parser probes 1 to 4 (B76-05, B76-13), as regression cases."""
    run_a, run_b = "a" * 32, "b" * 32
    # Probe 1 (B76-05): real-shaped Build 76 rows from both apps with their workload are eligible.
    phone = _v2(run_a, workload="batch")
    pc = {"schema": 72, "component": "engine", "build": "2.0.76", "utc_ms": 20, "pid": 9, "seq": 5,
          "operation": run_b, "stage": "transfer_timing",
          "data": {"timing_v": 2, "kind": "to_iphone", "outcome": "done", "transport": "usb", "engine": "pc_upload_v2",
                   "initiator": "pc", "route_seq": "usb", "route_changes": 0, "switches": 0, "waits": 0,
                   "bytes": 8_388_608, "files": 2, "retries": 0, "retry_bytes": 0, "prep_ms": 0, "xfer_ms": 400,
                   "final_ms": 100, "total_ms": 500, "verified": True, "profile": "optimized", "adaptive": True,
                   "chunk_req": 2_097_152, "chunk_eff": 2_097_152, "workers_req": 4, "workers_eff": 4,
                   "chunk_sizes": [2_097_152, 4_194_304], "adapt_changes": 1, "workload": "batch",
                   "run": run_b, "peer_build": 76}}
    for g in summarize(_parse_lines([phone, pc])):
        assert g["eligible"] == 1 and g["workload"] == "batch", g
    # A row with no workload is still left out, with its reason.
    nowork = summarize(_parse_lines([_v2(run_a, workload=None)]))
    assert nowork[0]["eligible"] == 0 and nowork[0]["excluded"] == {"missing context": 1}, nowork
    # Probe 2 (B76-13): same-build legacy rows with and without a switch are two groups.
    legacy = [{"schema": 72, "component": "iphone", "build": "2.0.75", "utc_ms": i, "pid": 1, "seq": i,
               "operation": "", "stage": "transfer_timing", "kind": "to_pc", "outcome": "done",
               "transport": "usb", "switches": sw, "bytes": size, "total_ms": 1000}
              for i, (sw, size) in enumerate([(0, 100_000_000), (1, 20_000_000)])]
    groups = summarize(_parse_lines(legacy))
    assert sorted(g["route"] for g in groups) == ["switched:usb", "usb"], groups
    assert sorted(g["effective_mbps"]["median"] for g in groups) == [20.0, 100.0], groups
    # Probe 3 (B76-13): a clean run and a waited run share a group, but the numbers are the clean run's.
    mixed = summarize(_parse_lines([_v2(run_a), _v2(run_b, waits=1, seq=2, utc_ms=20, bytes=20_000_000)]))
    assert len(mixed) == 1 and mixed[0]["eligible"] == 1, mixed
    assert mixed[0]["effective_mbps"]["median"] == 100.0 and mixed[0]["stats_from"] == "eligible runs", mixed
    # Probe 4 (B76-13): a peer build written as a version is read as its build number.
    assert _parse_lines([_v2(run_a, peer_build="2.0.76")])[0]["peer_build"] == "76"
    assert _parse_lines([_v2(run_a, peer_build=76)])[0]["peer_build"] == "76"
    assert _parse_lines([_v2(run_a, peer_build=None)])[0]["peer_build"] == "?"


# ---------------------------------------------------------------- main

def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("generate")
    g.add_argument("--out", type=Path, required=True, help="folder to make the .NX-bench-* workspace in")
    g.add_argument("--large-bytes", type=int, default=LARGE_BYTES)
    g.add_argument("--small-count", type=int, default=SMALL_COUNT)
    g.add_argument("--small-bytes", type=int, default=SMALL_BYTES)
    g.add_argument("--folders", type=int, default=SMALL_FOLDERS)
    v = sub.add_parser("verify")
    v.add_argument("--manifest", type=Path, required=True)
    v.add_argument("--dir", type=Path, required=True)
    p = sub.add_parser("parse")
    p.add_argument("files", type=Path, nargs="+")
    p.add_argument("--json", action="store_true")
    c = sub.add_parser("cleanup")
    c.add_argument("--root", type=Path, required=True)
    sub.add_parser("selftest")
    args = ap.parse_args(argv)

    if args.cmd == "generate":
        ws = generate(args.out, args.large_bytes, args.small_count, args.small_bytes, args.folders)
        print(ws)
    elif args.cmd == "verify":
        res = verify(args.manifest, args.dir)
        print(json.dumps({k: (v if isinstance(v, bool) else len(v)) for k, v in res.items()}))
        for key in ("mismatch", "missing", "copies", "extra"):
            for rel in res[key]:
                print(f"{key.upper()}: {rel}")
        print("PASS" if res["ok"] else "FAIL")
        return 0 if res["ok"] else 1
    elif args.cmd == "parse":
        rows, _ = load(args.files)
        if not rows:
            print("parse: no complete transfer_timing records found", file=sys.stderr)
            return 1
        if args.json:
            runs, rejected = dedupe(rows)
            print(json.dumps({"runs": runs, "rejected": rejected, "summary": summarize(rows)}, indent=1))
        else:
            print_table(rows)
            print()
            for s in summarize(rows):
                print(json.dumps(s))
            print(json.dumps(rejected_summary(rows)))
    elif args.cmd == "cleanup":
        for name in cleanup(args.root):
            print(f"removed {name}")
    elif args.cmd == "selftest":
        selftest()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("interrupted: nothing partial was left behind", file=sys.stderr)
        sys.exit(130)
