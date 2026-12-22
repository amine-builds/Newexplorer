# NewExplorer engineering handover

Updated 22 December 2026. Read [project rules](AGENTS.md) and [verification steps](CONTRIBUTING.md) before editing. See [version history](CHANGELOG.md) for user-visible changes.

## Build 79 development build

The 2.0.79 branch `dev/build79` starts at the unmerged [Build 78 tip](https://github.com/amine-builds/Newexplorer/commit/7a372cfc944ef2a5c6fd1d06279faea0c6ad2736), with the maintainer's authority for that branch only. Rust, dashboard and script checks ran on Linux. The Rust tests also ran as a Windows program under Wine, where the same five tests fail for Build 78. The Swift code was typechecked on Linux against stand-ins for Apple's frameworks, and its framework-free parts ran their tests. Nothing ran on Windows itself, in Xcode or on a device before the push. Read the result of the push's workflow run before using its artifacts.

| Area | Where | What to know before changing it |
| --- | --- | --- |
| Save to PC | `Companion/src/save_job.rs` owns the state under one lock. `usb_bridge/save_run.rs` moves and proves the bytes. | Cancel and publishing can't both win. Tries count only breaks without 8 MiB of progress. The cable is tried after 3 stable seconds with 64 MiB left, held for 2 seconds at most, three times for each connection. Photos stay on their route. |
| Content check | `save_run.rs`, `App/USBBridge.swift` (`files/check`) | One answer needs the same revision after the last byte. A joined file needs revision, SHA-256 and revision again. Only a difference, Cancel or lost access removes a finished copy. It looks for the iPhone by itself, except while the window is locked, and waits when another program holds the file. |
| Paired protocol | `save-control-v1`, `App/PCTransferReports.swift` | Reports with `control=1` are answered with the job, the iPhone's Cancel and `last`. The PC sends new state words only to a phone that offers the feature. A Rust test compares the words of both sides. |
| Pause | `jobs.rs` (`Gate`), `usb_bridge.rs`, `App/TransferCenter.swift` | Paused means that no request is out. An older iPhone pauses after the item. ZIP and tests have no Pause. |
| Unfinished copies | `stages.rs`, `unfinished-saves.json` beside the settings | Removed only after the person agrees, and only if the file is still the one noted. Never by name. |
| Duplicate search | `App/ScanControl.swift`, `App/Files.swift` | One coordinator for each folder or file. A granted read must never last as long as a search. Every search goes through `BackgroundOpCenter.search`. |
| Tests | `bench.rs`, `server.rs`, `App/TransferTesting.swift` | The folder is served by its real path and checked by identity. A test may rename only its own `.NX-put-` upload to its final name. A refusal ends the series. The main screen owns the iPhone's test. |
| Diagnostics | `nxlog.rs` (`WORD_FIELDS`), `App/DiagnosticsReport.swift` (`wordFields`) | Change both lists together. A Rust test compares them. |

Check first on devices: all tests in both directions on Windows, ten cable cycles in one large save with SHA-256 compared, Cancel from the iPhone while the file is being checked, a paused save after the iPhone was locked for ten minutes, a search left with Home for a minute, and a paused iPhone batch past Auto-Lock.

Known limits: a Cancel pressed while the connection is down arrives when it is back. An edit that keeps a file's size and date isn't noticed in a save that came in one answer. One paused save holds up the next ones. Long copies started on the iPhone still hold a coordinated read for a whole item.

## Build 77 local review

The 2.0.77 candidate starts at the unmerged [Build 76 documentation tip](https://github.com/amine-builds/Newexplorer/commit/2e44d28eb3338482533a64c3f0409236715548bd). The automation and published downloads below still refer to earlier builds. No Build 77 binaries or CI results are implied.

Review the full delta for selection and navigation races, local identity checks at publication and undo, session changes during a preview, and transfer status after interrupted responses. The Windows control reproduced connection resets. Instrumented failures included complete HTTP messages followed by resets. Recheck both denied writes and bodyless reads under parallel load. Verify grant readiness and cold launch with pane B on a signed device.

Use disposable data for sleep, cancellation, revocation, a changed destination and recovery. In Testing, the storage probe reports synchronized write, first read, repeated read and SHA-256 read separately. The transport probe includes round-trip protocol overhead. Keep both separate from verified copy speed. No speed recommendation is available. Profile scrolling before changing rendering.

## Current evidence

| State | Reference | Meaning |
| --- | --- | --- |
| Published prerelease | [v2.0.71](https://github.com/amine-builds/Newexplorer/releases/tag/v2.0.71) | Public IPA, Windows installer and checksums. |
| Development | [Build 76 source](https://github.com/amine-builds/Newexplorer/tree/build76) · [changes since 71](https://github.com/amine-builds/Newexplorer/compare/v2.0.71...build76) | Paired iPhone and Windows 2.0.76. Includes builds 72–75. Unmerged at this checkpoint. |
| Automation | [Run 50340711996](https://github.com/amine-builds/Newexplorer/actions/runs/50340711996) at `f4899e3276557c7ae28465a0aa8730fff75ed8c5` | All three jobs passed. The single-file system picker test still has an expected failure. |
| Physical verification | Pending for this pair | No claim of device stability or transfer speed. Retest before recommending release. |

Use the run SHA when comparing binaries. Later documentation changes do not create new binaries. The [previous detailed engineering log](https://github.com/amine-builds/Newexplorer/blob/build76/HANDOVER.md) is preserved at the original Build 76 snapshot. Its task status and proposed work are historical.

## Changes that affect other components

| Build | Failure or constraint | Implementation and regression risk |
| --- | --- | --- |
| 72 | Partial work and stale destination information could affect existing files. | Staging, identity checks, batch rollback and archive length checks. Interrupt a write and verify existing content survives. |
| 73 | A PC edit during a Replace prompt could be overwritten. | Both upload paths carry the pre-prompt revision. Verify Replace All per file, cancellation and retained move sources. Equal metadata and a last-instant external edit remain risks. |
| 74 | Interrupted replacements and retries could leave ambiguous copies. | Recovery keeps uncertain backups. Remote saves and PC sends check identity. Test relaunch, changed sources, group selection and single-row deletion. |
| 75 | A dropped connection could repeat work. Up-front reads delayed transfer. | Resume missing ranges, reconcile receipts and prefer USB on the same peer. Eligible source hashing overlaps reads. Verify staging, seek behavior and lost final replies. |
| 76 | A shared grant could expose unrelated devices. Timing samples could mix unlike operations. | Use per-device grants and distinguish engine, route, workload and app versions. Check revocation during an active operation and reject invalid samples. |
| 76 | The system viewer did not reliably page between neighboring local still images. | A dedicated pager handles eligible PNG and JPEG images. Check zoom, edge navigation and single-file fallback on hardware. |

## Next verification

1. Use a matching pair and disposable data. Check file and folder picker access after signing, reopening, Photos, selection, archive operations and viewer gestures.
2. Confirm code matching, refusal, revocation in both directions, independent grants and behavior after restart. Check the shared WebDAV option separately.
3. Exercise both initiators over USB and Wi-Fi. Interrupt a transfer, change a destination during Replace, cancel during verification and check final bytes, duplicate prevention and source retention.
4. Compare defaults against any proposed setting under matched conditions. PC-initiated Save to PC is a fixed stream. Test each direction independently. A transfer benchmark includes disk, protocol and verification costs.

## Keeping this page current

Replace the current checkpoint when evidence changes. Include the exact tested commit and run, cause, fix, affected paths, compatibility, unresolved risks and next check. Link earlier evidence through permanent snapshots. Keep assignments, private hardware records and raw diagnostics outside the public repository.
