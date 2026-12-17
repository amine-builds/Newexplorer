#!/usr/bin/env python3
"""Build 75 (NX075-09): repeatable transfer benchmark helper.

Runs on the PC. It never reads, changes or deletes anything outside the `.NX-bench-*` folders it makes.

  generate  Makes a new `.NX-bench-<id>` folder with random payloads (OS random bytes) and a SHA-256
            manifest. Payload A: one 4 GiB file. Payload B: 500 files of 128 KiB in 10 folders.
            It is built under `.NX-bench-<id>.partial` and renamed only when complete, so a stop
            (Ctrl+C, a full disk) leaves nothing half made: the partial folder is removed on the way out,
            and `cleanup` removes one left by a killed process.
  verify    Checks a received folder against a manifest: every file present with the same SHA-256,
            nothing missing, and no extra copies such as `name (2).bin`.
  parse     Reads `transfer_timing` records from exported diagnostics (the iPhone ZIP, its
            `iphone-events.jsonl` / `pc-companion.jsonl`, or the PC's `NewExplorer-Diagnostics.jsonl`)
            and prints prep, transfer, final and total times with effective and wire MB/s, plus the
            median and range for each direction and route.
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
    result["ok"] = not (result["mismatch"] or result["missing"] or result["copies"])
    return result


# ---------------------------------------------------------------- parse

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
        rec = {"source": source, "component": row.get("component", "?"), "operation": row.get("operation", ""),
               "utc_ms": row.get("utc_ms", 0)}
        for key in ("kind", "outcome", "transport"):
            rec[key] = str(fields.get(key, "?"))
        for key in ("prep_ms", "xfer_ms", "final_ms", "total_ms", "bytes", "switches", "thermal_start", "thermal_end"):
            value = fields.get(key)
            rec[key] = value if isinstance(value, (int, float)) and not isinstance(value, bool) else None
        if rec["total_ms"] is None or rec["bytes"] is None:
            continue  # an incomplete record is not a run
        rows.append(rec)
    return rows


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
    if not bytes_ or not ms:
        return None
    return bytes_ / 1e6 / (ms / 1000)


def summarize(rows: list[dict]) -> list[dict]:
    groups: dict[tuple, list[dict]] = {}
    for r in rows:
        if r["outcome"] == "done":
            groups.setdefault((r["component"], r["kind"], r["transport"]), []).append(r)
    out = []
    for (component, kind, transport), items in sorted(groups.items()):
        line = {"component": component, "kind": kind, "transport": transport, "runs": len(items)}
        for key in ("prep_ms", "xfer_ms", "final_ms", "total_ms"):
            values = [i[key] for i in items if i[key] is not None]
            if values:
                line[key] = {"median": statistics.median(values), "min": min(values), "max": max(values)}
        eff = [m for m in (_mbps(i["bytes"], i["total_ms"]) for i in items) if m]
        wire = [m for m in (_mbps(i["bytes"], i["xfer_ms"]) for i in items) if m]
        if eff:
            line["effective_mbps"] = {"median": statistics.median(eff), "min": min(eff), "max": max(eff)}
        if wire:
            line["wire_mbps"] = {"median": statistics.median(wire), "min": min(wire), "max": max(wire)}
        out.append(line)
    return out


def print_table(rows: list[dict]) -> None:
    head = f"{'component':9} {'kind':9} {'route':5} {'outcome':9} {'bytes':>13} {'prep':>8} {'xfer':>9} {'final':>8} {'total':>9} {'eff MB/s':>9} {'wire MB/s':>9} {'sw':>3} {'heat':>5}"
    print(head)
    for r in rows:
        eff, wire = _mbps(r["bytes"], r["total_ms"]), _mbps(r["bytes"], r["xfer_ms"])
        heat = "" if r["thermal_start"] is None else f"{r['thermal_start']}>{r['thermal_end']}"
        print(f"{r['component']:9} {r['kind']:9} {r['transport']:5} {r['outcome']:9} {r['bytes'] or 0:>13} "
              f"{r['prep_ms'] or 0:>8} {r['xfer_ms'] or 0:>9} {r['final_ms'] or 0:>8} {r['total_ms'] or 0:>9} "
              f"{(eff or 0):>9.1f} {(wire or 0):>9.1f} {r['switches'] or 0:>3} {heat:>5}")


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
        assert eng["effective_mbps"]["median"] == 2.0 and eng["wire_mbps"]["median"] == 4.0
    print("selftest PASS")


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
        for key in ("mismatch", "missing", "copies"):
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
            print(json.dumps({"runs": rows, "summary": summarize(rows)}, indent=1))
        else:
            print_table(rows)
            print()
            for s in summarize(rows):
                print(json.dumps(s))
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
