#!/usr/bin/env python3
"""Build 76 Pass 2 (B76-05, B76-13): a real PC timing record, written by the Rust PhaseClock and cleaned
the way the PC exports it, is read by benchmark_b75.py as an eligible run with its workload and piece
sizes. An iPhone row with the fields Diagnostics.swift writes is checked beside it (the Swift side's own
record is checked by Build76ReviewTests in CI).

Usage: python3 -I Scripts/test_timing_records.py [exported.jsonl]
With no file it runs the Rust test that writes one (cargo is needed)."""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "Scripts"))
import benchmark_b75 as bench  # noqa: E402


def pc_sample() -> str:
    if len(sys.argv) > 1:
        return Path(sys.argv[1]).read_text(encoding="utf-8")
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp) / "pc.jsonl"
        env = dict(os.environ, NX_WRITE_TIMING_SAMPLE=str(out))
        subprocess.run(["cargo", "test", "--locked", "--quiet", "b76_05_exported_timing_record_has_workload_and_sizes"],
                       cwd=ROOT / "Companion", env=env, check=True, stdout=subprocess.DEVNULL)
        return out.read_text(encoding="utf-8")


def main() -> int:
    text = pc_sample()
    pc_rows = bench._rows_from_text(text, "pc.jsonl")
    assert len(pc_rows) == 1, pc_rows
    raw = json.loads(text.splitlines()[0])
    assert raw["data"]["chunk_sizes"], "the export keeps the piece sizes"
    pc_groups = bench.summarize(pc_rows)
    assert len(pc_groups) == 1 and pc_groups[0]["eligible"] == 1 and pc_groups[0]["workload"] == "batch", pc_groups
    # The iPhone's record: the keys of NXDiagnostics.timing for a checked speed test.
    phone = bench._v2("d" * 32, workload="screen_batch", profile="trial", chunk_req=2_097_152, workers_req=2,
                      mem_peak=12_582_912)
    phone_groups = bench.summarize(bench._parse_lines([phone]))
    assert phone_groups[0]["eligible"] == 1 and phone_groups[0]["workload"] == "screen_batch", phone_groups
    print(f"TIMING RECORDS OK: PC record eligible (workload {pc_groups[0]['workload']}, "
          f"{len(raw['data']['chunk_sizes'])} piece sizes kept); iPhone-shaped record eligible")
    return 0


if __name__ == "__main__":
    sys.exit(main())
