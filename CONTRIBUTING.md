# Contributing to NewExplorer

Start with the [project rules](AGENTS.md) and [current handover](HANDOVER.md). For a bug report, include the build on each device, operation, connection, expected and actual result, and steps using disposable data. Remove personal information. Do not upload unfiltered logs or signing materials.

## Before review and before push

Run checks from the repository root. Include the exact base and candidate, command, outcome and any missing environment in the review packet. Reuse results for unchanged inputs. Rerun checks affected by a correction.

| Change | Minimum relevant checks |
| --- | --- |
| Every candidate | `git diff --check` against the approved base, inspect staged and untracked files, then `python3 Scripts/check_version.py` and `python3 Scripts/check_link.py`. Confirm only intended files changed. |
| Documentation or site | Resolve edited links, anchors, assets and release URLs. Compare product claims with source and release metadata. Run `node --check docs/site.js` when touching the site. |
| Transfers or Companion | Run the batch checks and locked Rust tests below. Exercise cancel, conflict, interrupted reply, partial data and recovery on both sides. Check the release build without test-only code. |
| Testing, tuning or timing records | Also run the timing and dashboard checks below. Inspect the effective settings in an exported run from each initiator. |
| Swift, native Windows or packaging | Use the matching native toolchain where available. Check generated project membership, version and artifact naming. List target-specific work left for CI. |
| UI | Exercise the affected action with mouse or touch, dark and light appearance, long labels and narrow layouts. Check established identifiers, selection and navigation. |

### Companion and transfers

Run in a POSIX shell with Node.js and Rust available.

```sh
node --check Companion/ui/app.js
node Scripts/test_file_batches.cjs
node Scripts/test_transfer_rows79.cjs
node Scripts/test_window_delete84.cjs
node Scripts/test_window_problem85.cjs
node Scripts/test_my_devices85.cjs
node Scripts/test_away86.cjs
node Scripts/test_box_select86.cjs
node Scripts/test_rules87.cjs
python3 Scripts/check_problem.py
python3 Scripts/check_unused.py
RUSTFLAGS="-D warnings" cargo test --locked --manifest-path Companion/Cargo.toml
RUSTFLAGS="-D warnings" cargo check --release --locked --manifest-path Companion/Cargo.toml
```

### Testing and performance

```sh
python3 -B Scripts/benchmark_b75.py selftest
python3 -I Scripts/test_timing_records.py
node Scripts/test_testing_tab.cjs
```

The last two commands use Rust to produce examples unless given existing input files. Use real paired runs to evaluate performance. Record payload, direction, route, engine, effective piece size and concurrency, versions, elapsed time through verification, retries, memory and thermal state. Include the default profile as a reference. Keep failed runs in the record.

## Evidence and release checks

- Give the reviewer one diff or patch with its base, changed files, risks, tests and pending checks. Reference previous findings by ID. Mark blockers and unresolved assumptions explicitly.
- For an approved build, inspect [the simulator and packaging workflow](.github/workflows/simulator.yml) at the candidate SHA. Inspect job results, warning exceptions and expected failures. An already completed run for the same code can supply the artifacts.
- Report Windows packaging, IPA inspection, simulator results and real-device tests separately. Check hashes on the original downloads before signing. A signed IPA has different bytes.
- Keep [downloads](README.md#downloads) and the website tied to published assets. A recovery tag is a source snapshot. For an approved release, match run ID, build SHA, release tag, version and checksums before using [the release workflow](.github/workflows/release-assets.yml). Its example defaults may point to an older release.
