# NewExplorer handover

## 2.0.75 development on dev/build75

Made from `dev/build74` at `b9d938ce3d6730cc1399e0a8d4ed51514b5cc2e8` on Amine's word (17 Dec 2026), following Neon's Build 75 brief. `main` stays at `v2.0.71`. Held locally for Neon's review: not pushed, no PR, no CI.

### Connection indicator and diagnostics export (NX075-11)

Icon: Amine's decision, option B with a broken chain for not connected. The plug is shown only when something is connected, with a small round badge in its bottom corner for the route, and no word beside it. The brief's "Option A" wording is superseded by Amine's own words on 17 Dec 2026.

| Case | Icon | Badge | Colour | VoiceOver label |
| --- | --- | --- | --- | --- |
| Nothing connected | broken chain (drawn, `BrokenChainIcon`) | none | grey (secondary) | Not connected |
| USB Cable Mode on, a cable in, PC Companion not linked | `powerplug` | `cable.connector.horizontal` | amber (orange) | Cable in, PC Companion not linked |
| USB with Companion | `powerplug` | `cable.connector.horizontal` | green | Connected: USB (to PC name) |
| Wi-Fi through Companion | `powerplug` | `wifi` | green | Connected: Wi-Fi through Companion to PC name |
| PC browsing this iPhone (only route Wi-Fi through Companion) | `powerplug` | `laptopcomputer.and.iphone` | green | Connected: Wi-Fi through Companion, PC name is browsing this iPhone |
| Wi-Fi through SMB | `powerplug` | `network` | green | Connected: Wi-Fi through SMB |
| SFTP over SSH | `powerplug` | `lock.shield` | green | Connected: SFTP over SSH |
| Two or more links at once | `powerplug` | the number (2 to 9, then 9+) | green | Connected: each route in order |

The icon stays one accessible image with the identifier `connection-status`. The PC Connection sheet's own status icon is unchanged. Limit: iOS can't tell a PC cable from a charger, so the amber state shows for any power cable while USB Cable Mode is on and the PC isn't linked. The broken chain is drawn in code because no broken-chain SF Symbol can be relied on for iOS 18.

Diagnostics export: "Share diagnostics report…" is now also in each pane's 3-dot menu (`pane-export-diagnostics-A`/`-B`), the same ZIP as the gear menu, which keeps `export-diagnostics`. On the PC, Settings > About > Log file keeps Export diagnostics beside the log path and Open log folder, in a button group that wraps below the path in a narrow window and follows Compact sizes. With no records yet it saves an empty `NewExplorer-Diagnostics.jsonl` and says so, instead of an error. The export keeps `transport` (`usb`, `wifi`) and drops paths, user names, host names, addresses and secrets (`b75_settings_export_keeps_routes_and_drops_private_text`).

## 2.0.74 development on dev/build74

Made from `dev/build73` at `0d981d6` on Amine's word (Build 73 is still unmerged). Claude took the Build 74 lead from ChatGPT on 17 Dec 2026 and kept the earlier work as submitted:

| Change | Source | Patch SHA-256 |
| --- | --- | --- |
| Multi-selection menu for list and grid | NX074-02 r2 (Carbon r1, Codex one-line `nonisolated` fix) | `c1ade8b4657feaf6b54e1d679207fd4509b66847b8ee2bfd76e915ec42177e4e` |
| Crash recovery for interrupted file operations | NX074-01 r3 (Claude) | `4925d02f7f1a5396e3c6c150e268bdf3f2c511569de52e7561513c18f0da3e9b` |
| Five-state connection indicator | Amine's request on 17 Dec 2026 | in this branch |
| Shared diagnostics report (iPhone ZIP, PC endpoint) | Amine's request on 17 Dec 2026 | in this branch |
| Remote editor protection | NX074-04 (Claude) | in this branch |
| Safe Send to iPhone | NX074-05 (Claude) | in this branch |
| USB photo retries | NX074-06 (Claude) | in this branch |
| Regression tests | NX074-07 (Claude) | `Tests/Build74Tests.swift`, Companion tests |

Problem and cause: an interrupted replace, backup or batch rename could leave hidden `.NX-` items with no way back, because nothing recorded the step in progress. Recovery now writes a journal before anything moves and settles it at the next start, keeping anything it cannot prove under a visible `Recovered-` name. A folder is never proven unchanged by its date alone. The menu patch failed native type checking in review because a main-actor helper was called from a plain getter; r2 marks the pure helper `nonisolated`. The plug icon only knew the USB cable and the Companion Wi-Fi link, so SMB and SFTP panes looked disconnected. It now shows none, USB, Wi-Fi (Companion), SMB or SFTP, with a count when more than one is open. The first CI run failed to compile because the indicator was written inline in the already long `ExplorerView` header (`the compiler is unable to type-check this expression in reasonable time`); it moved into `ConnectionIndicatorBadge` and `connectionRoutes()`.

Diagnostics: until now the iPhone could only share its own event file, with no device facts, no crash or freeze reports and nothing from the PC, so a report from a tester rarely showed the cause. "Share diagnostics report…" (gear menu, identifier `export-diagnostics` kept) now makes one ZIP: `report.json` (device model identifier, iOS, app version, free and total space, memory, battery, heat, Low Power Mode, network kind, open routes, Companion versions, what happened to the PC part), `iphone-events.jsonl`, `crash-reports/` (MetricKit crash, hang, CPU and disk-write payloads, newest 10, with exception messages and memory region names removed) and `pc-companion.jsonl` from the new authenticated `GET /_nx/v1/diagnostics` when a Companion that advertises `diagnostics` is open or the USB cable is connected. The PC filters its lines with the same `safe_line` rule as its own export. The share sheet lets the tester look before sending; nothing is sent by itself. The iPhone name, file names, paths, addresses and passwords are never included.

Remote editor (NX074-04). Problem: a text file opened from an SFTP server, a WebDAV server or the PC over Companion was saved back with a plain replace, so a change made on the server while it was open was silently overwritten, and a deleted file came back. Cause: the editor kept no record of the file it opened. Fix: `RemoteTextTarget` (`App/RemoteEdit.swift`) notes the file before the download (the Companion revision where the PC offers `dest-revision`, otherwise size and date from the listing) and checks it again at Save. A changed, deleted or unverifiable file is not replaced: the edits stay in the editor and the alert offers "Save a copy" (`name (edited).ext`, then `(edited 2)`; identifiers `editor-save-copy`, `editor-keep-editing`). On the Companion the upload also carries the revision, so a change between the check and the upload is refused by the PC. Limit (before the review fixes below): SFTP and plain WebDAV compared size and date only.

Send to iPhone (NX074-05). Problem: a PC file that changed while it was being sent could arrive on the iPhone as a mix of old and new bytes, a file that grew was cut silently, and a lost final answer was reported as a failure, which led to a second send and a "(2)" copy. Cause: the PC sent the size from planning and nothing else; the iPhone published whatever arrived in full. Fix: the PC reads the file once for its SHA-256, sends it as `X-NX-SHA256`, and holds back the last piece until the bytes read match and the file's size and date are unchanged; otherwise it stops and the iPhone discards the partial copy. The iPhone hashes the staged copy and publishes it only on a match (422 otherwise, nothing kept). After a lost answer, the PC asks `files/check?…&digest=1` and counts the file as sent only when the iPhone holds exactly those bytes. Wi-Fi uses the same iPhone handler. Older iPhone apps ignore the header and older Companions send none, so the pair still works with the PC-side check only. Each file is read twice on the PC.

USB photo retries (NX074-06). Problem: when a photo for the PC viewer stopped halfway, the next try asked for the rest without checking the answer, so a full 200 answer or a new export of the photo could be joined to the bytes already read. Cause: the status, `Content-Range` and the photo's identity were not checked. Fix: the iPhone names the exported bytes with `X-NX-Version` when asked (`X-NX-Want-Version: 1`); the PC appends only a 206 that starts at the right byte with the same total and version, starts over with a whole answer, and drops anything else (`plan_resume`). An older iPhone app gives no version, so its reads start over instead of resuming. The simulated phone (`Scripts/mock_iphone.py`) sends the version.

Checks so far: both patches applied unchanged on a clean `0d981d6`; the batch checks passed locally; `RUSTFLAGS="-D warnings" cargo test --locked` for Companion passed locally (133 tests: 2 for diagnostics, 4 for the checked send, 3 for photo resumes). Native tests, packaging and physical tests come from the Actions run. Still open: no independent review of either patch, WebDAV/Companion recovery, a recovery list in the browser, NX074-07D on hold. Next check: on device, interrupt a Replace and a batch rename, relaunch and compare both copies; open USB, Companion Wi-Fi, SMB and SFTP panes in turn and read the indicator in both appearances and a narrow layout; share a diagnostics report with and without the PC connected and open `report.json`; open a text file over SFTP, WebDAV and Companion, change it on the server, then Save and Save a copy; send a large file to the iPhone over USB and Wi-Fi while changing it on the PC; unplug the cable while a photo opens in the PC viewer.

### Independent review fixes (17 Dec 2026)

ChatGPT reviewed Build 74 and found five gaps plus open diagnostics work. Amine asked Claude to fix all of them on `dev/build74` and report back for an independent review. No merge, no Build 75.

| # | Problem | Cause | Fix | Tests |
| --- | --- | --- | --- | --- |
| 1 | A local folder backup was removed although a file inside it had changed after the move. | A folder counted as proven by its inode alone. | `ItemIdentity.contents`: a SHA-256 over every item inside (kind, inode, size, modification time, to 128 levels). A folder is proven only when inode and contents match; otherwise it is kept as `Recovered-`. Only the items a record names are walked. | `testALocalFolderBackupEditedAfterTheMoveIsKeptOverTwoRecoveryPasses`, `testAnUnchangedLocalFolderBackupIsStillRemoved` |
| 2 | Inbound USB and Wi-Fi uploads, USB moves with overwrite, WebDAV same-server moves, WebDAV folder replaces and SFTP uploads moved the original aside with no record, so a stop between the two moves left it under a hidden name. | Those paths renamed directly instead of going through the recovery journal. | Inbound USB/Wi-Fi and the USB overwrite move use `Files.place`. WebDAV and SFTP write a record first, commit after publishing, and keep the backup when the outcome is unknown. New `WebDAVOperationDirectory` finds a backup by name even when the listing hides it. A record is settled only in the device, server and folder it was made in. | `Build74ReviewTests` (USB replace, stop between the moves), three WebDAV recovery tests |
| 3 | A lost or cut final answer from the iPhone was read as a refusal (synthetic 502), and a Cancel during the last write was reported as a cancel. | `read_iphone_answer` made up a status. | Empty, cut or malformed answers are errors. The PC then asks the iPhone (`files/check?…&digest=1`, 4 tries 1.5 s apart) and reports sent, not kept, or not confirmed. The PC file always stays. A Cancel after the last byte is logged as too late. | 5 Companion tests |
| 4 | The remote editor accepted size alone when dates were missing, and equal sizes with dates up to a second apart. | A one-second tolerance and no content check. | Size and date are both required, in the same whole second. Before Save, the current file is downloaded and its SHA-256 compared with the one opened; any difference, a failed download or a stamp change means Save a copy. Companion keeps its conditional write. | 5 new tests in `Build74Tests` |
| 5 | Photo retries checked start, total and version but not the end or `Content-Length`; reads with no length had no limit; the result was not checked. | `plan_resume` and the read loop trusted the rest of the answer. | Append needs a 206 from the right byte to the last byte, inside the file, with a matching `Content-Length` and the same version. Reads stop at the size and at the 512 MiB viewer limit. The final bytes must match `X-NX-Version` (first 32 hex of the SHA-256) or the try is discarded. | 4 Companion tests incl. a fixture over repeated cuts |

Diagnostics. The report read Companion versions before it made the fallback USB session, so a report shared with no PC pane open named no PC version; the versions are now read after the session exists. PC records passed a schema check only, so any extra field could leave the PC; both the PC export and the iPhone report now rebuild each line from the known fields with type checks (text only in `kind`, `outcome`, `transport` and short constant `detail` lines, with paths and addresses refused). The delivery check after a lost answer now carries the send job's ID, so both apps record it under one operation. Overhead tests: 20,000 PC records and 5,000 iPhone events stay under a second.

Simulator traces. The Photos test stalls in Photos → Others with a spinner. Listing Others reads every image and asks Photos for each image's resources while the root list's count scan does the same; the CI fixture is two PNGs added with `simctl addmedia` just before the tests. No Build 74 change touches `PhotosAccess`. The app now records access status, list start, images scanned, kept and time, and pane refresh completion (numbers only); the new "Photos trace" CI step prints them so the next run shows which stage stops. The system Files picker expected failure (`testSystemFilesPickerDeliversSingleFile`) is Apple's picker staying open; CI now reports it as its own notice instead of with the app's flaky tests.

Remaining risks: plain WebDAV and SFTP have no conditional write, so a change between the content check and the upload can still be overwritten. A WebDAV folder backup is always kept as `Recovered-` after publishing, because a date can't prove a folder. A crash during an inbound USB upload can leave a hidden `.NX-usb-` stage (as before). "Not kept" after four checks is very likely but not certain.

Test notes. Local: `node Scripts/test_file_batches.cjs` (6 of 6), `RUSTFLAGS="-D warnings" cargo test --locked --offline` for Companion (144 passed), `git diff --check`. Swift is compiled and tested only in CI. CI run 50118626032 on `3533650`: iPhone simulator tests, Companion on Windows and the CAD helper all passed; no test on the allowed-flaky list failed and the Files picker had no expected failure this time. The Photos trace there shows Others listing 3 of 8 images in 56 to 949 ms and Pictures 5 in 382 ms, so the listing itself finishes; in the run before, the Photos test got past Others and stopped at the viewer title instead. Two earlier runs on this work failed on mistakes in the new tests and the CI check (fixed in `7dca307` and `3533650`). Device checks still to do: list and grid selection with the long-press menu; single-row swipe delete; the plug for none, USB, Companion Wi-Fi, SMB and SFTP in both appearances and a narrow layout; a diagnostics report with and without a PC pane open (PC version and `pc-companion.jsonl` present); the four Build 73 protection cases (edit the PC file during the prompt, disconnect at publication, Replace All, an older Companion); interrupt a local, USB, WebDAV and SFTP Replace and relaunch; unplug during the last piece of a Send to iPhone; edit a remote file on the server with the same size, then Save.

## 2.0.73 development on dev/build73

Carries forward the eight Build 72 commits from `main` at `e6efcaf` through `3a27f88`. The reviewed NX073-03 patch supersedes NX073-02. Do not apply both.

The fast listing lacked a pre-prompt revision. A staged upload overwrote the destination without an identity check, and a chunked upload first sampled it after consent. Build 73 takes a HEAD revision before asking. The Companion advertises `dest-revision`, checks `X-NX-Dest-Revision` on MOVE and checks the chunked revision at init and commit. A changed approved file stops the operation. Keep the phone source on refusal or uncertain publication. Never silently retry with a new revision.

Local preflight passed all six file batch checks and 124 locked Companion tests on Linux. The non-test build flagged two unused legacy helpers. They are now test-only. The suite and non-test build passed again with warnings denied. The Swift parser passed. Check the Actions run for native tests and packaging. Physical device testing is pending.

Test the pair with disposable Copy and Move cases at 1 KiB, 2 MiB minus one byte, exactly 2 MiB and 8 MiB. Edit the PC target during the prompt, disconnect at publication and compare both copies. Include mixed folders, new arrivals, older Companions and both diagnostic exports. Windows metadata can miss a same-size edit with identical times. The last check and rename are separate. Folder backup recovery and editor saves remain separate work.

## 2.0.72 development on dev/build72

Based on main e6efcaf. Stale pane requests, ambiguous replies and partial copies could affect the wrong files. Build 72 checks request scope and revisions, stages writes, checks archive lengths and improves rollback. Metadata checks cannot detect every concurrent edit. Cross-location remote folder Moves may require manual cleanup. Inspect both ends after a disconnect. There is no automatic recovery across every relaunch.

The apps record structured operation events with IDs and bounded local history. Use the new exports to correlate failures. Abrupt exits can lose queued events. Legacy log files are outside the export.

Run simulator.yml for native results. On disposable data test both directions on Wi-Fi and USB, switch folders during a conflict, cancel and disconnect near completion, compare hashes, verify archive passwords and non-ASCII names, and inspect both diagnostic exports for IDs and private data. Physical tests pending.

## GitHub account rename on 14 December 2026

Use [amine-builds/Newexplorer](https://github.com/amine-builds/Newexplorer) for Git remotes, release lookups and agent tasks. The [project site](https://amine-builds.github.io/Newexplorer/) keeps the case-sensitive path. The GitHub account ID remains `25528276` and the repository ID remains `1465657482`. When bringing older work forward, preserve the updated links in the docs and release lookup script.

## Release roadmap

| Version | Approved scope |
| --- | --- |
| 0.12.0 | Optimize CAD memory, cancel CAD loading, recover interrupted SMB transfers, improve regression testing, establish shared AI handover. |
| 0.13.0 | Original STEP colors, assembly hierarchy, individual component selection, hide and isolate components, dimensions and measurement tools. |
| 0.14.0 | 7z and encrypted archives, transfer queue, favorite locations, additional tabs, SFTP support. |
| 0.15.0 | Incoming file preview & archive browsing, interactive storage review with largest files, SHA-256/MD5 checksums in Info, plain-text/config/G-code editor, and file-manager bug sweep. |
| 0.16.0 | OpenSCAD (`.scad`) 3D B-Rep viewer, **3D \| Code** switch, Customizer parameter controls, and export to `.step`, `.stp`, and `.stl`. |
| 0.17.0 | Consolidated to `main` at `0.17.33` (build 33): live transfer speed and ETA; bidirectional SMB throughput test & read-size comparison; app-folder alias detection and rename UI; Milestone 1 (Option A) credit-aware pipelined `libsmb2`/`AMSMB2` + batched Apple CommonCrypto AES-CMAC/CCM signing and selectable `Pipelined (Fast)` / `Legacy (8 MiB)` SMB engine; Build 32 27-bug codebase audit sweep; Build 33 offline GFM Markdown viewer with horizontally scrollable tables and **Preview \| Raw** toggle. |
| 0.18.0 | Build 34 (`0.18.34`, merged): preserved folder navigation & scroll state, color-coded file-type icons & thumbnail badges, persistent per-folder/global sorting, and quick wins (keep screen awake, Copy speed report, Paste-to-Verify checksums, multi-tab Send to). Build 35 (`0.18.35`, `dev/build35`): Dual-Pane Compare & Sync, Batch Rename, browsable `.7z` archives (including password-protected), full-text content search (grep), upgraded Code/Text Editor (Find & Replace, line numbers + Go to line, symbol accessory bar, syntax highlighting, remote SFTP edit-and-save-back), non-blocking cancellable background operations, 3D Inspector + Camera Presets + Section-Cut Plane on STL/3MF/OBJ/SCAD, OpenSCAD `echo` console & Customizer `.json` presets, G-code summary & 2D interactive layer preview, DXF layers sheet & 2D distance ruler, 3D model thumbnails, first-class SFTP pane (Keychain, Password & SSH key auth, TOFU host-key verification, atomic uploads), dedicated SMB transfer connection, and optional HEIC → JPEG conversion for Windows shares. |
| 0.19.0 | Build 36 (`0.19.36`, `dev/build36`): Milestone 2 (Option B) — pure-Rust `vdavid/smb2` (`0.43.4`, MIT OR Apache-2.0, zero C dependencies) SMB2/3 client plugged into `SMBBackend` as selectable engine **Rust (smb2)** alongside **Pipelined (Fast)** and **Legacy (8 MiB)**, with live `SwitchableSMBBackend` routing and no-reconnect A/B/C comparison. |
| 0.20.0 | Build 37 (`0.20.37`, `dev/build37`): Milestone 3 (Option C Hybrid) — first-class standard RFC 4918 WebDAV client in NewExplorer with automatic capability detection unlocking 4-stream parallel transfers, instant server-side search/measure/SHA-256 against the tiny portable zero-dependency Rust Windows companion (`Companion/` → `newexplorer-companion.exe`). |
| 1.0.0 | Build 38 (`1.0.38`) → Build 39 (`1.0.39`, `dev/build38`): Milestone 4 — Bidirectional Wired USB-C Mode over Apple `usbmuxd` (Direction 1: browse/search/preview/save/ZIP iPhone Photos by real albums & iPhone Files from a zero-CLI Windows browser dashboard & WebDAV endpoint; Direction 2: browse Windows shared folder inside NewExplorer panes over a 6-stream pooled Reverse USB Tunnel with Wi-Fi off) + Zero-CLI Windows Companion System Tray app with one-click startup auto-launch (`HKCU\...\Run`) and visual PC folder picker; Build 39 fixes the >2 GB upload stall with constant-memory POSIX chunked streaming, idempotent per-chunk retries, single-handle Windows staged uploads, and periodic HTTP/1.1 keep-alive rotation. |

## Companion roadmap (milestones 1 to 7)

Agreed with Amine on 12 Dec 2026: bring the iPhone app's features to the Windows Companion (the PC window), milestone by milestone. These milestones are separate from the older SMB milestones 1 to 4 (Options A to C and USB-C, builds 31 to 39) in the table above.

| Milestone | Scope | Status |
| --- | --- | --- |
| 1 | PC explorer: browse all PC drives in the Companion (two panes or tabs, search, copy and move with progress, ZIP and unzip, rename, delete, checksums, thumbnails) | Done in build 54 (C# WinUI 3), rebuilt as the **This PC** page of the Tauri window in build 55 (`Companion/src/pc_files.rs`, `jobs.rs`, `Companion/ui/`) |
| 2 | Viewer, archives and tools: open files in the Companion like the iPhone viewer, browse archives, file tools | Done in builds 61 and 62 (61: grid size on both apps, Sort by in the PC app, text in pictures search; 62: viewer, archives as folders, ISO, compare folders and duplicates in the PC app). Waiting for Amine's test |
| 3 | 3D view: STEP, IGES, STL, 3MF and OBJ in the Companion. Plan: reuse the iPhone's Open CASCADE (OCCT) C++ code | Build 64 (made from build 63 on Amine's word): STL, OBJ and 3MF read in the engine, STEP and IGES through `nx-cad.exe` (OCCT 7.9.3), WebGL view with turn, move, zoom, Fit, edges and model size. Waiting for Amine's test |
| 4 | 3D tools, OpenSCAD and export: measure and inspect, `.scad` with Customizer, export to STL, STEP and STP, as on the iPhone | Split in two on 15 Dec 2026 (Amine's pick "A: split in two"). Build 65: measure (Point, Face, Circle, Edge), section cut, camera views and parts list in the PC 3D view. Build 66: OpenSCAD with Customizer and presets, Save values, export to STL, STEP and STP. Amine tested build 66 on 15 Dec 2026; build 67 adds the 3D globe. Build 68 (his wishes from 15 Dec): the cut can go through the selected part only, cut faces are filled, Measure works on a cut model, on both apps |
| 5 | DXF and G-code viewers, as on the iPhone | Build 69: Amine said on 15 Dec 2026 "after completed successfully start milestone 5, 3mf thingys can wait". G-code (and sliced `.gcode.3mf` with plates) and DXF (sheets, layers, measure, pictures, text, 3D) in the PC viewer. Amine tested builds 68 and 69 on 15 Dec 2026 ("Okay good 👍"). The Bambu 3MF Print panel came in build 70 |
| 6 | Content search on the PC | Text in pictures done in build 61 (14 Dec 2026, Amine's pick: "searching text in pictures"), on the iPhone (Vision) and the PC (Windows OCR). The rest moved to milestone 7 |
| 7 | Optional: picture labels and smart search (describe a photo in your own words, a model of about 100 to 300 MB) | Only if Amine decides to add it later ("we add this on 7th milestone if I decide to add otherwise we don't need it much"). Don't start it without his word |

Builds outside the plan, approved by Amine one at a time:
- Build 55: the Companion window rewritten in Tauri 2 in his approved light design (he found WinUI 3 flat). Every later milestone builds on `Windows/Desktop/` and `Companion/ui/`, not the removed C# app.
- Build 56: fixes from his build 55 test.
- Build 57: fixes from his build 56 test (old window, Wi-Fi shared-folder status, switch name, tray log) and the installer moved to Program Files with updates from the iPhone kept (his option B).
- Build 58: connection fixes from his build 57 test: Trust this PC (no PIN, Wi-Fi link starts by itself), one PC section in the menu, fewer settings, frozen transfer pieces retried in seconds (his picks: all A).
- Build 59 (planned, not started): the iOS app redesigned in the Companion's style, with a background photo he picks. Show him a prototype first.

Decisions:
- The iPhone still sees only the shared folder; the PC explorer is for the person at the PC.
- Ideas from rustyfiles (MIT) only; no code copied.
- UI parts are built into the engine (`include_bytes`), so rebuild the engine after a UI change.

Rules for every agent (Amine's rules and how we have worked):
- Milestones 2 to 7 have only the scope above. Agree the details with Amine before starting each one.
- Describe the plan and wait for his OK before building anything. Do only what he asks; no extra redesigns or changes.
- One build at a time, on its own `dev/buildNN` branch made from `main` (current: `dev/build58`, next: `dev/build59`). No PR and no merge to `main` until he says so. After he says to merge, fast-forward `main`, tag the build `buildNN` and delete its branch.
- Keep signing material, his bundle ID and tokens out of git (`BUNDLE_ID` is a GitHub secret only).
- For each build, record in this file the problem he reported, its cause and the fix, and add a README version entry.
- In every build report, give a direct download link for each file (IPA, Windows setup, engine): `https://github.com/amine-builds/Newexplorer/actions/runs/RUN_ID/artifacts/ARTIFACT_ID`, ids from `gh api repos/amine-builds/Newexplorer/actions/runs/RUN_ID/artifacts`. Not only the run page.

## Current work

Version 2.0 (2.0.71 in both apps, iPhone build 71): on 15 Dec 2026 Amine asked, once build 70 passed, to "merge to main ..., update docs and publish releases for ipa and exe as version 2.0 and update the website", and chose "Prerelease". Builds 57 to 70 were merged into `main` (merge of `dev/build70`, which holds 57 to 69). The first try used 2.0.0 and failed `testAppVersionEndsWithBuildNumber`; Amine chose 2.0.71 for both apps so the rule that a version ends with its build number still holds. Release `v2.0.71` is a prerelease with the IPA, the setup EXE and `SHA256SUMS.txt` from run #311. GitHub doesn't let this agent create releases, so Amine creates the release page; the hand-started `Release assets` workflow (`.github/workflows/release-assets.yml`, inputs run_id, tag, version, started by Amine from the Actions tab) then attaches the files, because this agent's network can't download CI artifacts. The website (`docs/`) and README point to it. The `dev/build57` to `dev/build70` branches still exist; Amine wants to approve any cleanup first. Next builds start from `main`.

Build 70 (1.0.70) is on `dev/build70`, made from `dev/build69`; it waits for Amine's test. Build 69 (1.0.69) is on `dev/build69`, made from `dev/build68`; Amine tested 68 and 69 on 15 Dec 2026 ("Okay good 👍"). Build 68 (1.0.68) is on `dev/build68`, made from `dev/build67`; it waits for Amine's test. Build 67 (1.0.67) is on `dev/build67`, made from `dev/build66`; it waits for Amine's test. Build 66 (1.0.66) was tested by Amine on 15 Dec 2026 (his fixes are build 67); it is on `dev/build66`, made from `dev/build65`. Build 65 (1.0.65) is on `dev/build65`, made from `dev/build64`; it waits for Amine's test. Build 64 (1.0.64) is on `dev/build64`, made from `dev/build63`; it waits for Amine's test. Build 63 (1.0.63) is on `dev/build63`, made from `dev/build62`; it waits for Amine's test. Build 62 (1.0.62) was tested by Amine on 14 Dec 2026 ("good so far!"); it is on `dev/build62`, made from `dev/build61`. Build 61 (1.0.61) is on `dev/build61`, made from `dev/build60`; it waits for Amine's test. Build 60 (1.0.60) is on `dev/build60`, made from `dev/build59`; it waits for Amine's test. Build 59 (1.0.59) is on `dev/build59`, made from `dev/build58`; it waits for Amine's test. Build 58 (1.0.58) is on `dev/build58`, made from `dev/build57` because build 57 isn't merged yet; it waits for Amine's test. Build 57 (1.0.57) is on `dev/build57`; see their sections below. Repository layout since 13 Dec 2026: `main` is build 56 (1.0.56), merged on Amine's word ("Merge 56 to main and clean the mess"). It is the only branch. Every earlier build branch was turned into an annotated tag on its last commit and deleted: `build36`, `build37`, `build39` (was `dev/build38`), `build40` (was `dev/build40-ui`), `build41`, `build42` (was `dev/build42-companion`), `build43` (was `dev/build43-premium`), and `build44` to `build56` (were `dev/build44` to `dev/build56`). Branch names in the build notes below now mean those tags. `tmp/b41-picker-check` (3 throwaway picker experiments) was deleted. Draft PRs #34 to #39 were closed (their work is in `main`). CI builds the IPA and setup file on `main` and on any `dev/build*` branch; the artifact names still carry the version, so bump it with every build. Build 56 had not yet been tested on Amine's PC and iPhone when it was merged.

### Build 70 (1.0.70) — free-turning globe, Compact layout and the 3MF Print panel, PC app only (`dev/build70`, based on `dev/build69`)

Amine said on 15 Dec 2026 at 14:10 UTC: "Now let's fix the glove 3d it's not moving freely like in the iPhone. One more thing, beside the existing design we add a compacted one, too much free space is unused so a switch in settings to switch between both modes ... You can add the 3mf panel alongside this fix", then "no need to touch the ipa now it's fine". He approved the compact mockups (v2, with the Normal/Compact button) and said "Start build 70" at 14:50 UTC. After it passes he asked to merge to main, update the docs, publish the IPA and EXE as version 2.0 and update the website; cleanup of branches only on his approval. The iPhone app has no changes in this build (only its version number).

Problem / cause / fix:
1. The PC globe stopped at the top and bottom. Cause: the camera was two angles (azimuth, elevation) with elevation clamped to ±1.55. Fix: the camera keeps a direction and an up vector; the globe turns them around the camera's own up and right (a trackball, 0.02 rad per point, as `AxisGlobe.trackball` on the iPhone), so it passes over the poles. Dragging the model keeps the turntable (it doesn't pass the poles), as before. Views and the axis clicks glide along the shortest turn. `camera()` takes and gives both `{d, u}` and `{az, el}`; the screenshot test's `openCut` az/el still work.
2. Too much unused space in the window. Fix: a Compact layout (`html.compact`, saved as `appear.compact`): 56 px icon side bar (words on hover), page title in the 32 px window-bar row with the page's tools moved beside it, 8 px page padding, 28 px file rows with Date modified / Type / Size columns and a column header, drive chips with free space, smaller controls and more photos per row. The Normal / Compact button sits left of the window buttons in both layouts; Settings > Appearance > Layout does the same; Reset includes it. The old drag strip is hidden in Compact and the page headers are the drag area.
3. 3MF files had no print information. Fix: `Companion/src/threemf.rs` (new) reads `Metadata/project_settings.config` (Bambu Studio, OrcaSlicer) or `Metadata/Slic3r_PE.config` (PrusaSlicer), `model_settings.config` (plates and which build items are on them), `slice_info.config` (time, weight and filaments of sliced plates) and `plate_<n>.png`. Routes: `/_nx_ui/pc/3mf-info` (JSON) and `/_nx_ui/pc/3mf-pic`. The 3D view has a Print button for `.3mf`: printer, nozzle, plates (all or one, with picture, objects, time and weight), the bed drawn at real size under the model with a 1 cm grid toggle, filament colors, print settings. "Show on the bed of" offers the file's printer and Bambu A1 mini, A1, P1P/P1S, X1 and H2D beds, for a look only. A model bigger than the chosen bed is flagged. Plate positions follow Bambu Studio's plate grid (columns of ceil(sqrt(plates)), 1/5 of a bed apart); when the objects aren't inside that grid, the bed is centred under them.

Found in the first CI run (49571791256): iPhone tests and the Windows job passed, but packaging the IPA stopped: `Scripts/package_ipa.py` still checked for build number 69 (only the version string had been bumped). Fix: it checks 70. Bump both lines in that script with every build. The screenshots also showed that in Compact the page title sat at the top edge when the page's tools wrap to a second row (Photos, iPhone Files); the title row now has the window-bar height (32 px) so it lines up with the Normal / Compact button.

Not doable (told Amine before the build): saving a printer change into the file, and a print time for plates that were never sliced.

Tests: `threemf.rs` unit tests (Bambu project with two plates, sliced plate 2, Prusa settings, a file with no slicer data). The Windows screenshot test builds `print.3mf`, checks `/_nx_ui/pc/3mf-info`, and shoots 14 (all plates), 15 (plate 1 on an A1 mini bed), 16 (globe dragged over the top) and 17 (Compact on every page).

### Build 69 (1.0.69) — milestone 5: G-code and DXF viewers in the PC app (`dev/build69`, based on `dev/build68`)

Amine said on 15 Dec 2026 at 11:07 UTC: "Start, after completed successfully start milestone 5, 3mf thingys can wait". Build 68 went green first. Milestone 5 brings the iPhone's G-code and DXF viewers to the PC app. No PR and no merge until he decides.

Problem / cause / fix:
1. The PC app couldn't show G-code or DXF; double-click opened them with Windows (usually no program, or a text editor). Cause: milestone 5 wasn't built yet. Fix: two new engine readers and two viewers in the window.
2. G-code: `Companion/src/gcode.rs` (new) is a port of `App/GCode.swift`: moves split into layers (by the slicer's layer comments, or by Z), printing and travel kept apart, absolute and relative moves and E, inches, arcs left as straight lines as on the iPhone, a file with no extrusion (CNC) shown as one layer, up to 2 million moves. It reads what the slicer wrote: slicer name (PrusaSlicer, SuperSlicer, OrcaSlicer, Bambu Studio, Cura), time, filament length and weight, layer height, nozzle and bed temperature. A sliced `.gcode.3mf` (Bambu Studio, OrcaSlicer) is read from inside the zip, one plate at a time (`Metadata/plate_N.gcode`). Routes: `/_nx_ui/pc/gcode` (a JSON summary, then the moves as floats) and `/_nx_ui/pc/gcode-code` (the first 2 MB of a plate's G-code). The window (`app.js` `showGcode`) draws the current layer in teal, the 12 layers below it faintly, travel moves dashed in orange when **Travel moves** is on, and the part's box; a layer slider with − and + (also the Up, Down, Page Up and Page Down keys), "Layer N of M · Z = …", the slicer's summary line, a **Plate** menu for a sliced 3MF, and a **Preview / Code** switch (Code shows the first 2 MB). Extensions: `.gcode .gco .g .nc .cnc .tap .mpf` and `.gcode.3mf`.
3. DXF: `Companion/src/dxf.rs` (new) is a port of `App/DXF.swift` and `App/DXFScene.swift`: text and binary DXF of every version, UTF-8 or the old Windows code page; layers (color, off, frozen, line type, line weight), line types (dashes scaled by `$LTSCALE`), text styles, blocks (placed with scale, rotation and arrays, nested up to 16 deep), layouts with their paper size and windows (viewports) onto the main drawing, and pictures. Entities: LINE, POINT, CIRCLE, ARC, ELLIPSE, LWPOLYLINE and POLYLINE (bulges, widths, 3D polylines, polyface and polygon meshes), SPLINE (NURBS or fit points), TEXT, ATTRIB, MTEXT (formatting codes removed, stacked fractions, wrapping), SOLID, TRACE, 3DFACE, MESH, HATCH (solid fills; patterned hatches show their outline), IMAGE, LEADER, MLINE, XLINE, RAY, VIEWPORT, INSERT, tables and dimensions (their blocks). Route `/_nx_ui/pc/dxf` answers with JSON: the sheets (Model first, then each layout), each a scene of lines, fills, dots, text and pictures, plus the line looks and layer names, and for drawings with 3D faces or 3D lines the main drawing as triangles and lines for the 3D view. The window (`app.js` `showDxf`) draws it on a canvas like the iPhone: fills, pictures (from the drawing's folder; a frame with the file name when the picture isn't there), lines with their colors, weights and dashes, dots and text; layouts show the paper and their windows onto the plan, clipped. A **Sheet** menu (Model and layouts), **Layers** (tick to show or hide, with color and count, Show all, Hide all; the button says "N off"), **Measure** (click two points: "L … · ΔX … · ΔY …" in the drawing's unit), the drawing's size on the Model sheet, and **2D / 3D** for drawings with 3D parts (the build 64 3D view with its tools and globe). Colors close to white are drawn in the dark foreground, as AutoCAD swaps them on a white page.
4. Both: wheel zooms around the pointer, drag moves (any mouse button), double-click or **Fit** fits it, Esc closes the Layers list or stops Measure before it closes the viewer.

Found while building:
- `zip` 9 gives file names as `Result`, so plate names are read with `filter_map`.
- A layer name escaping a closure in the layer count map (`-D warnings`). Fix: the map keeps owned names.
- The first CI run failed on Windows: the release engine build (`-D warnings`) found `EXTENSIONS`, `handles` and `parse_str` in `gcode.rs` used only by tests. The local Windows cross-check had used `--tests`, which hides that. Fix: those three are `#[cfg(test)]`; run the Windows cross-check both with and without `--tests`.

Limits:
- DXF text uses the window's font (Segoe UI), not the drawing's SHX or TrueType fonts, so widths can differ a little.
- Patterned hatches show their boundary, not the pattern (as on the iPhone). 3D solids (ACIS) can't be shown; a drawing with only those says so.
- The DXF 3D view has one color for lines and no Layers list.
- G-code arcs (G2/G3) are drawn as straight lines, as on the iPhone.
- No thumbnails for DXF and G-code in file lists yet (the icons are the iPhone's).

Checked here: 103 engine tests (new: G-code layers and summary, relative and inch moves, CNC files, sliced 3MF plates, the binary answer; DXF layers, blocks, curves, bulges, text codes, hatches, layouts with windows, binary DXF, damaged and empty files, 3D faces, colors and dashes), Windows cross-check with tests, `node --check` and eslint. `Scripts/fixtures/plan.dxf` and `pyramid.dxf` read here: 2 sheets, 26 lines on the plan, units mm; the pyramid has 3D.

CI checks (`Scripts/windows_screenshots.ps1`): the engine reads a 30-layer G-code tower and a two-plate `.gcode.3mf` (made in the script) and both DXF fixtures, and gives plate 2's code. Screenshots: `9-gcode-layers` (layer 18 with travel moves), `10-gcode-3mf-plates` (the Plate menu), `11-dxf-layers` (the plan with its Layers list), `12-dxf-layout-measure` (the layout sheet with its window onto the plan and a measurement), `13-dxf-3d` (the pyramid in 3D).

Not checked here:
- The look: no headless browser here, so it is seen in the CI screenshots only.
- Large real drawings and big G-code files on Amine's PC.

### Build 68 (1.0.68) — globe fix, cut through the selected part, filled cut faces, Measure on a cut model (`dev/build68`, based on `dev/build67`)

Amine asked on 15 Dec 2026 (after his build 67 look): fix the PC globe moving left while dragging; on both apps, cut only the selected part of a multi-part model; picking a part must not clash with Measure, and Measure must work on a cut model; cut faces filled solid ("no need to be as printed but solid") while holes and inner spaces stay empty. He said "Start" at 11:07 UTC. The Bambu 3MF panel waits. No PR and no merge until he decides.

Problem / cause / fix:
1. The PC globe jumped left as soon as it was dragged. Cause: while dragging, the globe canvas got the class `drag`, which is also the window's drag strip (`.drag{position:absolute;left:0;right:138px;top:0;height:30px}` in `app.css`), so the canvas moved to the left edge. The picture viewer's pan had the same fault. Fix: the dragging class is now `grabbing` for the globe, the 3D canvas and the picture viewer, with its own cursor rule.
2. The section cut always went through every part. Fix: the Section cut card has **All parts / Selected part** (PC, shown when the model has parts) and the iPhone's Section cut menu has a **Cut through** choice. With Selected part, only the part picked in the Parts list (and what is under it) is cut; the rest stays whole. The label says which part, or "Select a part to cut it". The part is picked in the Parts list, which Measure doesn't use, so the two don't clash. PC: each draw group gets its own `cutOn` uniform. iPhone: each surface keeps its own materials and gets a cut copy only when it is cut (`Model3DView.swift` `look`, `applySectionUniforms`); the yellow tint of a selected part moved there from `CADInspector` too, so tint and cut no longer overwrite each other.
3. A cut model looked hollow: only the skin was cut. Fix: the cut faces are filled with the part's color, a little darker. Holes and inner spaces stay open because the fill uses the even-odd rule: a spot is filled only when it is inside the outline an odd number of times. PC: a stencil pass in WebGL2 (context made with `stencil:true`): the cut part is drawn into the stencil, flipping a bit for each layer in front, then a quad on the cut plane is drawn only where the bit is set. iPhone: `sectionLoops` joins where the cut crosses each triangle into closed loops (off the main thread), and an `SCNShape` with an even-odd `UIBezierPath` is placed on the cut, one per part, under that part (hiding the part hides its fill).
4. Measure on a cut model hit the parts that were cut away. Cause: iPhone taps used the nearest hit, which could be on the hidden side of the cut; the PC already skipped cut-away triangles but had nothing on the cut face. Fix: iPhone taps look through all hits and skip spots that are cut away (`CADInspector.firstHit`); edges past the cut aren't offered. PC: a click on a filled cut face picks it (inside test by counting crossings), Point and Face measure on it, and Circle fits a circle to the hole outline nearest the click on the cut (`cutLoops`).

Limits:
- A surface with gaps (an open mesh) gets no fill where its outline doesn't close, so it still looks hollow there.
- iPhone: models over 1.5 million triangles get no fill (working it out while dragging would be slow); the cut works as before.
- PC: Face on a filled cut face measures the point and its direction; it has no outlined patch like a real face.

Checked here: 93 engine tests, Windows cross-check, `node --check` and eslint. New iPhone tests (`Tests/SectionCutTests.swift`): cut loops of a block with a closed inner space (two loops, so the inner space stays empty), a block with a missing side (left open), and a cube's cut face filled and gone when the cut is off. There's no Swift compiler here, so the iPhone code compiles first in CI. CI screenshots: `7-cut-solid-with-holes` (a plate cut through its holes) and `8-cut-selected-part` (the STEP assembly with only the pin cut).

Not checked here:
- The look on a real PC and iPhone: seen in the CI screenshots only.
- Very complex STEP parts: the fill can have small gaps where OCCT's mesh of a part isn't closed.

### Build 67 (1.0.67) — fixes from Amine's build 66 test: 3D globe, iPhone-style icons and thumbnails, ISO inside the app, app logo, iPhone photos, log folder (`dev/build67`, based on `dev/build66`)

Amine tested build 66 on 15 Dec 2026 and asked for six fixes; he said "Yes" to the plan. No PR and no merge until he decides.

Problem / cause / fix:
1. The PC 3D view had no X/Y/Z globe like the iPhone's. Cause: build 64 ported the view but not `App/AxisGlobe.swift`. Fix: `app.js` `view3d` draws the globe on its own canvas (`canvas.m3globe`, top right, moves left when Parts or the OpenSCAD Customizer is open): the see-through ball (radius 1.08 in an orthographic scale of 1.35, as on the iPhone), three turning rings, X red, Y green, Z blue sticks with lettered + caps and small faint − caps, far parts first. It turns with the camera. Dragging it turns the model (0.02 radians a pixel, as on the iPhone); clicking a cap glides the camera to look along that axis and fits the model.
2. No thumbnails for pictures in list view, PDF or 3D files, and plain letter badges instead of the iPhone's icons. Cause: the PC app only asked the Windows shell for thumbnails (which has none for PDF or 3D files without extra software) and only in grid view; its icons were build 54's text badges. Fix: `filethumbs.rs` (new) makes thumbnails in the engine: PDF first page through Windows' own PDF reader (`Windows.Data.Pdf`), STL/OBJ/3MF/STEP/IGES/SCAD drawn like the iPhone's thumbnails (same angle, light and colors; STEP, IGES and SCAD read by `nx-cad.exe`, one at a time, 60 s limit, size limits), everything else from the Windows shell. They are cached in the config folder's `thumbs\` (up to 3000 files; keyed on path, size and modified time). `app.js` icons now follow the iPhone's `FileIcon.style`: the same colored rounded tiles, symbols and type tag, in list and grid; list rows show a small thumbnail too, and a grid tile with a thumbnail keeps its name as a caption, as the iPhone shows names under its tiles. iPhone Files rows get the icons as well.
3. ISO files opened in a Windows Explorer window. Cause: build 62 mounted them with a drive letter, and Windows opens a new drive in Explorer. Fix: ISO files open inside the app like a ZIP. `iso9660.rs` (new) reads ISO 9660 with Joliet names (and plain names), files over 4 GB in several pieces, and dates. Discs that keep their files only in UDF (Windows install discs: their ISO 9660 side only holds a README) are mounted by Windows with `-NoDriveLetter`, so nothing pops up, and read from that hidden volume; the window ejects it when no pane shows it any more (or with Eject ISO). Extract and the viewer work as for other archives.
4. A blue folder in the top left instead of the app logo. Cause: build 54's placeholder. Fix: the logo from the app icon (`Companion/ui/logo.png`, served at `/app/logo.png`).
5. iPhone photos loaded partly, then asked to save to see them; a 3-second video played. Cause: the window streamed the photo straight from the iPhone; when the stream stopped partway nothing was logged and nothing tried again (Amine's log had no photo lines at all). Why the iPhone's stream stops is not known yet. Fix: the engine now downloads the whole photo first (`/_nx_ui/iphone-photo`), resumes from where it stopped with a Range request (up to 4 tries), and logs every try: link, bytes, seconds and why it stopped. A failure shows a clear message instead of half a picture. The proxy also logs any iPhone answer that ends early. Amine's next log will show where the cut happens.
6. No easy way to find the log. Fix: Settings → About shows the log file's path (`%APPDATA%\NewExplorer\companion.log`) with an **Open log folder** button that opens Explorer with the file selected.

Found while building:
- A `-D warnings` failure for an unused first value in the proxy's stop reason. Fix: the variable is set on each way out.
- 3D thumbnails were cached as "no thumbnail" when `nx-cad.exe` was missing or slow. Fix: those cases aren't cached, so the next look tries again.
- The old archive test said `.iso` isn't an archive. Fix: the test now expects ISO.

Checked here: 93 engine tests (new: ISO with Joliet, plain names, UDF-only and README-only discs, not a disc, ISO extract and viewer copy, photo resume, cut answers, 3D thumbnail drawing), Linux build, Windows cross-check with and without tests, `node --check` and eslint. With the mock iPhone cutting a photo halfway, the engine resumed and returned the whole picture; STL, STEP and SCAD thumbnails were drawn and cached.

CI checks (`Scripts/windows_screenshots.ps1`): thumbnails for a PNG, a PDF, STL, STEP and SCAD; two ISO files made by Windows' own disc writer (IMAPI2), ISO 9660 + Joliet (read by the engine) and UDF only (mounted with no drive letter, checked, then ejected); and a new `6-icons-and-thumbnails` screenshot with the demo folder in grid and list.

Not checked here:
- The look of the icons, thumbnails and globe: no headless browser here, so they are seen in the CI screenshots.
- The photo fix against the real iPhone: the mock iPhone cuts a download on purpose, but the real cause of the cut is still open.

What to test:
- Open a STEP or STL file: the globe in the top right turns with the model; drag it; click X, Y or Z.
- This PC in list and grid: icons like the iPhone's, thumbnails for pictures, PDFs and 3D files.
- Double-click an ISO: it opens inside the app with no Explorer window; open a file from it and extract it. Try a Windows install ISO too.
- The logo in the top left.
- iPhone Photos: open large photos; then Settings → About → Open log folder and send `companion.log`.

### Build 66 (1.0.66) — milestone 4, part 2: OpenSCAD files and export in the PC app (`dev/build66`, based on `dev/build65`)

Amine said "Start" on 15 Dec 2026 for build 66, the second half of milestone 4 as he split it ("A: split in two"): `.scad` files with the Customizer and presets, and export to STL, STEP and STP, as on the iPhone. No PR and no merge until he decides.

What was built:
- `Windows/CADHelper/scad.cpp` (new): a C++ port of the iPhone's OpenSCAD reader (`App/SCAD.swift`): lexer, parser, Customizer comments (groups, sliders, lists, captions), the evaluator with all modules and functions the iPhone has, `echo`/`assert`, the same limits and the same error wording ("… on line N"). It draws with the same two kernels as the iPhone: Manifold for the view and STL (`SCADManifold.cpp`), OCCT for STEP (`SCADShape.cpp`), both from `App/`. `import()` reads STL, STEP and IGES; 3MF in `import()` says it isn't available in the PC app yet. `text()` takes its letter shapes from Windows fonts through GDI (`scad_text.cpp`), so the font names are Windows ones (default Arial).
- `nx-cad.exe` has `--scad` (draw with values, answer plus info JSON), `--scad-export` (STL or STEP), `--scad-save` (write changed values into the file, last to first, so the byte offsets stay right) and `--scad-self-test` (9 of the iPhone's test models, exports and save). CMake builds Manifold and Clipper2 from `Vendor/` (`Scripts/prepare_manifold.sh`) as a static library; their licences are installed under `licenses\manifold` and `licenses\clipper2`.
- `Companion/src/model3d.rs`: `.scad` files open in the 3D view. The model answer (`NXM2`) sets flag 2 and adds a JSON block after the floats: parameters, echo lines, error and a stamp (size and modified time). The answer is always 200 for a `.scad` file, so the Customizer shows even when the model has an error. New routes under `/_nx_ui/pc/scad/`: `presets` and `presets-save` (`name.json` beside the file, OpenSCAD's `parameterSets` format), `save` (refuses with 409 when the file changed since it was drawn) and `export` (`step`, `stp` or `stl`, written next to the file as `name.stl`, `name (2).stl` and so on, through a staged file). Exports can run up to 10 minutes.
- `Companion/ui/app.js` and `app.css`: for `.scad` files the 3D view's tool bar adds **Customizer**, **Code**, **Console** and **Export**. The Customizer opens by itself when the file has parameters; changes draw the model again after a short pause and keep the camera. Presets: pick, save as, delete (values in presets are read as the parameter's own kind, as the iPhone's `SCADPresetStore.coerce`). **Reset to the file's values**, **Save values to the .scad file**. A file opened from inside an archive can't save presets, values or exports.
- CI: the Windows helper job runs `--scad-self-test` and draws `text("Hi")` with a Windows font. `Scripts/windows_screenshots.ps1` draws `plate.scad` through the installed engine with `width = 100` (checks 4 parameters and the echo line), exports STL and STEP, saves a preset, and opens the file at start for the `5-3d-view-scad` screenshot.

Problem / cause / fix:
1. Two self-test models (extrude, hull) failed on their size. Cause: my expected sizes were wrong, not the reader; checked by hand and against the iPhone code. Fix: expectations corrected (47 x 20 x 12, 25 x 45 x 15).
2. The Customizer test with a value assigned twice gave the first value's size. Cause: assignments run in order, as `registerDefinitions` on the iPhone does. Fix: kept the iPhone's behaviour so both apps draw the same; the test expects it.
3. The engine test for a broken file expected "line 2" and got "line 3". Cause: the file ends with a newline, so the end of the file is on line 3, where the reader notices the missing bracket. Fix: the test expects line 3 (same as the iPhone).
4. The Windows cross-compile warned about comparing signed and unsigned numbers in the STL triangle count. Fix: unsigned cast.
5. Each new drawing replaced the whole 3D area, which would have stopped a slider in the middle of a drag. Fix: the Customizer, code and console stay in place; only the model part is swapped.
6. First CI run: `nx-cad.exe` didn't build with Visual C++ (`scad_text.cpp`: illegal token on right side of '::' at `std::max`). Cause: `windows.h` makes `min` and `max` macros unless `NOMINMAX` is set; the local MinGW check didn't catch it. Fix: `NOMINMAX` before `windows.h`. That run did build and cache OCCT for this branch.

Not checked here:
- The window itself: no headless browser could be downloaded in this environment, so the Customizer was checked in code and through the API (draw with values, error answer, STL and STEP export, presets), and the CI screenshot `5-3d-view-scad` shows it on Windows.
- `text()` with Windows fonts runs only on Windows; CI checks that it draws.
- The OCCT build cache isn't shared between sibling branches, so a new `dev/buildNN` rebuilds OCCT (about 50 minutes) the first time.

What to test:
- Open an OpenSCAD file with Customizer comments (for example from Printables or Thingiverse): move sliders, pick from lists, switch toggles; the model follows.
- Save a preset, pick it again, delete it; open the same file in OpenSCAD and see the preset.
- Save values to the .scad file, then open the file in OpenSCAD.
- Export STEP, STP and STL and open them in Bambu Studio.
- A file with an error: the red message and the marked line in Code.

### Build 65 (1.0.65) — milestone 4, part 1: measure, section cut, views and parts in the PC 3D view (`dev/build65`, based on `dev/build64`)

Amine asked on 15 Dec 2026 to start build 65 and picked "A: split in two" for milestone 4: build 65 has the 3D tools, build 66 has OpenSCAD and export. No PR and no merge until he decides.

What was built:
- `Companion/ui/app.js`: the 3D view has a tool bar. **Measure** has Point, Face, Circle and Edge modes, ported from the iPhone's `MeshMeasure.swift` and `CADInspector` (same wording, edge reach 14 px, wall circles first in Circle mode, orange marks and face patch). Esc steps back one pick at a time. **Section cut** cuts along X, Y or Z with a slider; the inside shows darker. **Views**: Isometric (Fit), Top, Front, Right, Left, Back, Bottom, with a short glide. **Parts** (STEP and 3MF assemblies, OBJ files with named objects): a tree; click a part in the view or the list to select it (yellow, with its size), then Hide selected, Isolate selected or Show all. Hidden and cut-away parts can't be picked or measured.
- The measuring code works on welded triangles in typed arrays with its own hash tables, so a 1 million triangle model is ready in about half a second the first time a part is measured (checked with Node, not in a real browser: no headless browser could be downloaded here).
- `Companion/src/model3d.rs`: the mesh format is now `NXM2`: color groups and edge groups each carry a part number, followed by the parts list (parent and name). 3MF objects become parts with their `name` (XML escapes read), OBJ `o` names (or `g` when there's no `o`) become parts, and edges are worked out part by part. A model with fewer than 2 parts sends no list.
- `Windows/CADHelper/main.cpp`: the helper answers `NXC2` with the STEP assembly tree from the iPhone's reader (`CADPartCount`, `CADPartParent`, `CADPartName`). Its self-test also writes and reads back a 2-part STEP assembly (`asm.step`: "Bracket assembly" with "Base plate" and "Pin").
- CI: `Scripts/windows_screenshots.ps1` checks `NXM2`, reads `asm.step` through the installed engine and requires 3 parts, and opens it at start for the `4-3d-view-step` screenshot.

Problem / cause / fix:
1. 3MF test: a single object placed through a component showed a parts list of one. Cause: every placed object became a tree entry even when only one had triangles. Fix: the tree is sent only when 2 or more parts have triangles.
2. First timing of the measuring code took 5 seconds for 1 million triangles. Cause: the test harness ran the code through `eval`, which turns off the JavaScript engine's optimisation; through `new Function`, as in the app, it takes about 0.5 seconds. The typed-array rewrite done while looking for it stays (memory down from about 690 MB to about 11 MB).
3. First CI run: the Windows engine didn't build (`function parse_obj is never used`, warnings are errors). Cause: after the parts change only a test called `parse_obj`, and my local checks built with `--tests`, where it is used. Fix: `parse_obj` is marked test-only. Check without `--tests` too (`cargo build` and the Windows `cargo check`) before pushing.

What to test:
- Measure on an STL, a 3MF from Bambu Studio and a STEP part: Point to point, two faces (gap and angle), a hole (Circle), two edges, a round edge.
- Section cut on each axis, moving the slider; each camera view.
- A STEP assembly and a multi-object 3MF: the Parts button, selecting in the view and the list, Hide, Isolate, Show all.

### Build 64 (1.0.64) — milestone 3: the 3D view in the PC app (`dev/build64`, based on `dev/build63`)

Amine asked on 14 Dec 2026 to start build 64 after build 63 passes, on top of 63 ("Start build 64 after this one success", "On top of 63"). Scope as agreed before: STL, OBJ and 3MF read in Rust; STEP and IGES through OCCT 7.9.3 built for Windows in CI; a WebGL view with turn, move, zoom, Fit, shaded with edges, and the model's size. Measuring, OpenSCAD and export stay in milestone 4. No PR and no merge until he decides.

What was built:
- `Companion/src/model3d.rs`: `GET /_nx_ui/pc/model?path=…` answers a small binary mesh (`NXM1`: flags, triangle floats, line floats, color groups, then floats in mm). STL (binary and text), OBJ (polygons cut into triangles, negative indices) and 3MF (components in other model files as Bambu Studio and PrusaSlicer write them, base material and color group colors, the model's unit) are read here, ported from the iPhone's `App/Model3D.swift`. Up to 6 million triangles, as on the iPhone. Edges: where two triangles meet at more than about 30 degrees, plus open borders, worked out for models up to 2 million triangles (past that the view says edges are hidden).
- STEP, STP, IGES and IGS: `Windows/CADHelper/` builds `nx-cad.exe` from the iPhone's own reader (`App/CADMesh.cpp`, unchanged) and OCCT, linked statically with the static C runtime, so it needs nothing installed. The engine runs it as its own process (one at a time, 3 minute limit, no console window), so a file that makes OCCT crash or hang can't stop the engine. `nx-cad.exe --self-test DIR` writes a 10 × 20 × 30 mm box as STEP and IGES with OCCT and reads both back.
- `Scripts/build_occt_windows.ps1`: the same OCCT version and toolkits as `Scripts/build_occt.sh` (plus TKPrim for the self-test), static, x64. CI job `cad-helper-windows` builds it once per version of the script (about an hour) and keeps it in the Actions cache as `Vendor/occt-windows`, then builds `nx-cad.exe`, fails if it needs Visual C++ DLLs, runs the self-test and uploads `nx-cad-windows`. `companion-windows` waits for that artifact before making the setup file; the installer puts `nx-cad.exe` beside the engine and OCCT's LGPL licence in `licenses\occt`.
- `Companion/ui/app.js`: the viewer opens STL, OBJ, 3MF, STEP, STP, IGES and IGS in a WebGL2 view: drag to turn (Z up), right-drag or Shift-drag to move, wheel to zoom, double-click or **Fit**. Flat shading lit from the viewer, part colors from STEP and 3MF, dark edges. The bar shows the size (X × Y × Z mm) and triangle count.
- CI: `Scripts/windows_screenshots.ps1` makes the test box with the installed `nx-cad.exe`, reads `box.step`, `box.igs` and a small STL through the installed engine, and takes `4-3d-view-step` (the window opening the box at start through `openOnStart` in `ui-settings.json`, a CI-only setting that the window removes after use).

Problem / cause / fix:
1. First CI run: `nx-cad.exe` didn't build on Windows (`CP_UTF8` and `WideCharToMultiByte` undeclared in `main.cpp`). Cause: OCCT's `Standard_Macro.hxx` brings in `windows.h` with `NONLS` set, which leaves out the code-page part of Windows. Fix: the helper turns its arguments into UTF-8 with `TCollection_AsciiString(wchar_t*)` and opens its answer file with `OSD_OpenFile`, both OCCT's own; `windows.h` stays only for `SetErrorMode`. Checked here with a Linux OCCT build (self-test, STEP and IGES samples, a non-ASCII answer path) and a MinGW compile of the Windows part.
2. Second CI run: everything passed (helper, setup, screenshots, all iPhone tests) except packaging the IPA: `Scripts/package_ipa.py` still expected build number 63. Cause: I changed its version text to 1.0.64 but not the build number line. Fix: it now expects 64. When bumping a build, search the whole repo for the old build number too, not only the old version text.

What to test:
- Double-click an STL, OBJ, 3MF (one from Bambu Studio too), STEP and IGES file in This PC; also one inside a ZIP.
- Turn, move, zoom, Fit; check the size in the bar against the real part.
- A big STEP assembly: it should show colors and come back with a message if it takes over 3 minutes.

### Build 63 (1.0.63) — fixes from Amine's build 62 test: engine crash, Wi-Fi retry storm, row jumping, viewer close, single click, multi-select, iPhone keyboard (`dev/build63`, based on `dev/build62`)

Amine tested build 62 on 14 Dec 2026 and asked for these fixes before milestone 3 (3D view, planned as build 64). He sent `companion.log` and a video. Plan agreed in a Claude Duet task; started on his word ("go ahead"). No PR and no merge until he decides.

Problem / cause / fix:
1. The engine stopped after some light use, with an error in the window, and iPhone photos stopped loading halfway with "Failed to fetch". Cause, from his log: at 21:26 UTC build 62's engine wrote "a waiting iPhone connection didn't answer" 317 times in 12 seconds and then stopped without a line (1.0.57 and 1.0.58 did the same, 2134 and 705 lines). When the iPhone keeps sending Wi-Fi connections that fail at once (its server not answering), `PhoneTunnels::open_within` took the next one straight away, for up to 12 s per request, for every waiting request at once. The release build had `panic = "abort"`, so any failure in any thread ended the whole engine with no log line, and the window only started the engine when it opened. Fix: (a) `phone_tunnel.rs`: after 3 failed connections in a row (across all requests) iPhone requests fail at once for 2 s, a 150 ms pause between tries, and one log line instead of one per try; test `a_failing_iphone_is_not_retried_in_a_storm` (fails on build 62's code, passes now). (b) `Companion/Cargo.toml`: `panic = "unwind"`, and `install_panic_log` in `main.rs` writes "Error on … thread at file:line: message" to `companion.log`, so one failing request ends only its own thread. The tunnel's locks now recover from a poisoned lock. (c) The window (`Windows/Desktop/src/main.rs`, `watch_engine`) checks the engine every 3 s; if nothing answers on the port for 2 checks, or the port is held without an answer for 30 s, it starts a fresh engine and reloads its page; at most 5 times in 10 minutes. The engine writes `engine-quit` beside `config.json` when it is closed on purpose (tray Quit or an update), and the window then doesn't start it again; the file is removed when an engine starts.
2. This PC asked the iPhone for things while Amine was on This PC. Cause: This PC and iPhone Photos shared one thumbnail queue (4 at a time), and photo thumbnails queued on the Photos page kept loading after leaving it. Fix: `thumbLoader` in `app.js` gives This PC and Photos their own queues; leaving Photos stops its loads (cells keep their placeholder and load again on return). The engine now logs which iPhone request couldn't reach the iPhone (`note_iphone_failure` in `usb_bridge.rs`: the path only, never the query, at most one line every 5 s with a count).
3. Rows in This PC jumped up and down under the pointer in the lower part of the window (his video, filmed from the screen). Likely cause: list rows and tiles moved on hover (`translateX`, and `translateY` + scale on tiles) and had an entry animation (`rise`, which moves up from below); near an edge the hover move takes the row out from under the pointer and back. Fix: in This PC's panes rows and tiles no longer move or animate; only the highlight changes (end of `app.css`). Needs his check.
4. The picture viewers closed only with a back arrow. Fix: a **Close** button with ✕ at the right of the bar in both viewers (iPhone pictures `#viewer` and the PC viewer `#pcv`), and a click on the empty space around the file closes it. Dragging a zoomed picture doesn't close it (the press is remembered because dragging captures the pointer). Esc still closes.
5. Single click to open. Fix: Settings → Appearance → **Open with a single click** (off by default, kept in the UI settings as `appear.click1`). On: a plain click opens folders and files in This PC, iPhone Files and Photos; Ctrl or Shift click, or a box, selects; double click does nothing extra. Restore defaults turns it off.
6. Multi-select. Ctrl+click and Ctrl+A were there in This PC and iPhone Files, Shift was only in Photos. Fix: Shift+click selects a range in This PC and iPhone Files, and dragging a box from empty space selects what it touches in all three (with Ctrl it adds to the selection) (`selectRange`, `boxSelect` at the end of `app.js`).
7. iPhone: after tapping the search field the keyboard stayed until the app was closed. Cause: the pane's search `TextField` in `App/Browser.swift` had no focus handling. Fix: `@FocusState searchFocused`; Search on the keyboard closes it, scrolling the list closes it (`scrollDismissesKeyboard(.immediately)`), and a keyboard button beside the search box closes it. A first try closed it on any tap in the list, but that tap gesture stopped the list's own buttons (CI's `testEmptyPanesOfferLocationsAndRequestPhotoAccessOnDemand` failed), so it was replaced by the button.

Version 1.0.63 / build 63 everywhere build 62 bumped it.

Checked here: engine `cargo test --locked` with `-D warnings` (71 pass, including the new storm test), the engine and the window type-check for Windows (`cargo check --target x86_64-pc-windows-gnu`), `node --check` on `app.js`. Not checked here: the window on Windows, the iPhone app (CI builds and tests it on a Mac).

Open / next checks:
- PC: use iPhone Photos over Wi-Fi for a while; the engine should keep running. If it ever stops, `companion.log` now says why, and the window should start it again within a few seconds.
- PC: This PC with the pointer over the lower rows: nothing should move.
- PC: open a picture, close with Close, with a click beside it, and with Esc.
- PC: Settings → Appearance → Open with a single click, on and off.
- PC: Shift+click, Ctrl+click, box drag in This PC, iPhone Files and Photos.
- iPhone: tap search, type, press Search; tap search and scroll; the keyboard should go away. The keyboard button beside the search box also closes it.

### Build 62 (1.0.62) — PC app: viewer, archives as folders, ISO, compare folders, duplicates (`dev/build62`, based on `dev/build61`)

The rest of milestone 2, in the PC app only. Plan agreed with Amine on 14 Dec 2026 in a Claude Duet task; started on his word ("Start build 62 after 61 finishes successfully") once build 61's CI was green. No PR and no merge until he decides. The iPhone app has no changes beyond the version.

Problem / cause / fix:
1. The PC app opened every file in another Windows app. Cause: This PC only had `POST /pc/open` (ShellExecute). Fix: a viewer inside the window (`#pcv` in `index.html`, `openPcViewer` in `app.js`). Pictures (JPG, PNG, GIF, WebP, BMP, ICO, AVIF, SVG): mouse wheel or − / + zoom around the pointer, drag to move, double-click for Fit or 100%. Video (MP4, M4V, MOV, WebM, MKV, OGV) and sound (MP3, M4A, AAC, WAV, OGG, Opus, FLAC) with the WebView's own player. PDF in the WebView's PDF viewer. Markdown shown formatted (escaped first; links show their address and never open). Text and code: the first 2 MB, encoding from the BOM, else UTF-8, else Windows-1252; Ctrl+F finds with Enter / Shift+Enter and "n of m" (up to 5000 marks). ← → go through the viewable files in the pane, Esc closes, **Open with Windows** stays. Office and other files still open in their Windows app. The engine streams files with `GET /_nx_ui/pc/file?path=` (`Companion/src/viewer.rs`), with Range for video seeking and the first 2 MB of text, `nosniff`, `no-store`, and a sandbox CSP on everything except PDF.
2. Archives could only be extracted (ZIP only). Fix: ZIP, 7Z, RAR, TAR, TGZ / TAR.GZ open like a folder in the pane, read-only (`Companion/src/archive.rs`; paths look like `C:\x\a.zip::folder/sub`). Crumbs show the archive and its folders, search looks through the whole archive. Open a file inside to view it (it's copied to `%TEMP%\NewExplorer\viewer`, cleaned after 6 hours, 2 GB at most). Extract: ⋯ → **Extract to** the other pane, **Extract next to the archive** (a new folder named after it), **Extract all here**, or drag items to the other pane; on an archive file in a normal folder, **Extract here** or **Extract to** the other pane. Runs as a job with progress and Cancel. Protected ZIP (ZipCrypto and AES) and 7Z ask for the password in a box; the password is kept in the engine's memory only, until it closes; a wrong password says so. Names with `..` or a drive are dropped. Crates: `zip` 9 (MIT), `sevenz-rust2` 0.28 (Apache-2.0), `tar` 0.4 (MIT/Apache-2.0), `unrar` 0.5 (RAR; it builds RARLAB's unRAR source, whose licence allows extracting only, never making RAR files).
3. ISO files: Open mounts it with Windows (`Mount-DiskImage` through PowerShell, the path passed in an environment variable) and opens its drive in the pane; ⋯ → **Eject ISO** in that pane dismounts it and goes back to the ISO's folder (`POST /pc/iso/mount`, `/pc/iso/eject`).
4. Tools (⋯ on an empty spot in a folder): **Compare with** the other pane lists files only on one side and files that differ by size, date or kind, with counts (`GET /pc/compare`, `Companion/src/tools.rs`; at most 300,000 items and 30 seconds). **Find duplicate files** runs as a job: size, then the first 64 KB, then the whole file (SHA-256); groups are listed with nothing ticked, **Tick all but the newest** helps, and **Move to Recycle Bin** asks first and refuses to remove every copy of a set. Hidden and temporary files and linked folders are skipped.

Version 1.0.62 / build 62 everywhere build 61 bumped it.

Checked here: engine `cargo test` (70 pass on Linux: archive listing and unsafe names, extract selected and all, AES ZIP password, TGZ, 7Z, viewer Range and types, compare, duplicates), `cargo test --locked` with `-D warnings`, and the engine type-checks for Windows (`cargo check --target x86_64-pc-windows-gnu`). For that local check only, mingw needs two lower-case header shims (`PowrProf.h`, `Wbemidl.h`) for the unRAR C++ code; CI uses MSVC and doesn't need them. `node --check` on `app.js`; the Markdown and text decoding were run in Node. Not checked here: the window itself on Windows, PDF in WebView2, a real RAR file (no RAR maker here) and ISO mounting.

Open / next checks:
- PC: double-click a picture, a video, a song, a PDF, a .md and a .txt; zoom, ← →, Ctrl+F.
- PC: open a ZIP, 7Z, RAR and TAR.GZ like a folder; open a file inside; extract selected, all, and by dragging; a password-protected ZIP and 7Z.
- PC: open an ISO, then ⋯ → Eject ISO.
- PC: ⋯ → Compare with the other pane; ⋯ → Find duplicate files, then move some to the Recycle Bin.

### Build 61 (1.0.61) — grid size, Sort by on the PC, text in pictures, clearer search box, iPhone PNG thumbnails (`dev/build61`, based on `dev/build60`)

Planned with Amine on 14 Dec 2026 in a Claude Duet task and started on his word ("Start build 61"). No PR and no merge until he decides.

Problem / cause / fix:
1. Grid size couldn't be changed (Amine: "adjustable grid view"). Cause: the iPhone grid was fixed at 3 per row (`static let gridColumns = 3`); the PC grid fitted itself to the width with no control. Fix: iPhone: pinch the grid, or ⋯ → **Grid size**, 2 to 6 per row; the default stays 3 and each pane remembers its choice (`PaneLayouts.columns`, UserDefaults `gridColumns`); tiles grow or shrink with it (`Thumbnail.gridTile`). PC app: Ctrl + mouse wheel over a grid, or ⋯ → **Larger tiles** / **Smaller tiles** / **Fit to width**, 2 to 8 per row, remembered per pane (`p.cols`, `.grid.cols` in `app.css`). Without a choice the PC grid still fits itself to the width.
2. The PC app had no Sort option ("companion also lacks a sorting option"). Cause: the sort menu wasn't carried over when the window was rewritten in build 55; panes sorted by name only. Fix: ⋯ → **Sort by**: Name, Date modified, Size, Kind; picking the same one again reverses it; folders stay on top; each pane remembers its sort (`sortItems(a, sort)`, saved in `UIS.pc.panes`).
3. Content search: Amine picked "searching text in pictures" (labels and smart search moved to optional milestone 7). Fix: iPhone: the existing **search inside files** button (`contentSearch`) also finds words in JPEG, PNG and HEIC pictures, read with Apple Vision (`App/PictureText.swift`, used by `DeepSearch.scan`); results say "Text in picture". PC app: a **Text in pictures** switch in each pane's search box; the engine reads pictures with Windows' built-in OCR (`Windows.Media.Ocr` through the `windows` crate, `Companion/src/ocr.rs`, `search?ocr=1`). Each picture is read once; the text is cached (iPhone: Caches/picture-text.json; PC: %APPDATA%\NewExplorer\ocr-cache.json), keyed by path, size and modified time. Folders only, not the Photos library. The PC search reads pictures for at most 45 seconds and then says how many are left ("Search again to read them"). If no Windows OCR language is installed, it says so.
4. The search box was hard to see ("make the magnifier icon darker or thicker"). Fix: both apps: a darker, bolder magnifier and a visible grey border around the search box.
5. iPhone: PNG files showed no thumbnail or long-press preview without opening them. Causes: (a) on On My iPhone, iCloud and Files folders, QuickLook sometimes returns no thumbnail for a picture and there was no other way to draw it; (b) on a PC share (SMB), SFTP and in archives, pictures never had thumbnails, because those files aren't on the iPhone (`fileURL(for:)` is nil there). Fix: (a) when QuickLook gives nothing, the picture is drawn from the file with ImageIO (`ImageFileThumbnail`); (b) pictures up to 20 MB on SMB, SFTP and in archives are copied once their tile is on screen (at most three at a time) and the thumbnail is kept on disk (Caches/picture-thumbnails), so it's made once (`FetchedThumbnailSource`). The long-press preview uses the same thumbnail. Amine said the PC app's PNG thumbnails are fine ("Thumbnail in the iPhone not companion"), so the PC side is unchanged.

Version 1.0.61 / build 61 everywhere build 60 bumped it.

Tests: engine `cargo test` (60 pass on Linux, including `ocr::tests` and `search_finds_text_in_pictures_when_asked`); the engine also type-checks for Windows (`cargo check --target x86_64-pc-windows-gnu`), which covers the OCR code. iPhone: `Tests/Build61Tests.swift` (grid size per pane and its range, tile size, picture text cached and found by Search inside files, PNG thumbnail drawn from the file). Not checked here: the Windows window and the iPhone UI (no Mac or Windows here; CI is the first run).

Open / next checks:
- PC: Ctrl + wheel over a grid changes tiles per row; ⋯ → Sort by works and is remembered after restarting.
- PC: Text in pictures finds a screenshot by a word in it; a second search is instant.
- iPhone: pinch the grid; ⋯ → Grid size; Search inside files finds a picture by its text.
- iPhone: PNG thumbnails and long-press previews in On My iPhone, iCloud, a PC share, SFTP and a ZIP.

### Build 60 (1.0.60) — PC app: grid tiles, readable drive and tab titles, Settings order and About (`dev/build60`, based on `dev/build59`)

Planned and approved by Amine on 14 Dec 2026 in a Claude Duet task ("go ahead"). No PR and no merge until Amine decides. Amine's GitHub user name changed from `aminmigo88` to `amine-builds`; the repository is now `amine-builds/Newexplorer`.

Problem / cause / fix (Amine's 3 screenshots of the Windows app, This PC page):
1. Grid view: tiles overlapped and their names were hidden. Cause: the pane's grid is a scroll area with a fixed height, so the browser gave its `auto` rows only the tiles' minimum size (0, because the tiles hide overflow); each square tile then spilled over the next row. Fix: `.grid{grid-auto-rows:max-content}` in `Companion/ui/app.css`, so every row is as tall as its tile.
2. The drives row (C:, D:, iPhone) above the panes, and the tab titles in Tabs mode, were cut off and unreadable. Cause: in the page's column, the drives row and the tab strip could shrink to give the panes room. Fix: `.drives,.tabs.on{flex-shrink:0}`.
3. Settings order: now **Connections**, **Appearance**, **Sounds**, **About** (was Sounds, Appearance, Connection), and Settings opens on Connections.
4. New **About** tab: a short description of the app, the project page (github.com/amine-builds/Newexplorer) with an **Open** button, and the version (moved from Connections). The button calls the engine's new `POST /_nx_ui/open-repo`, which opens only the fixed `REPO_URL` in the default browser (`pc_files::open_repo_page`); the page can't send any other address. Test `the_about_page_opens_only_the_project_page`.
5. Links in README, CHANGELOG, HANDOVER and the project site (`docs/`, including `ownerRepo` in `docs/site.js`, which reads the releases) now use `amine-builds`. The site's address becomes https://amine-builds.github.io/Newexplorer/.

Version 1.0.60 / build 60 everywhere build 59 bumped it. The iPhone app has no changes beyond the version.

Checked here: engine `cargo test` (56 pass, Linux). Not checked here: the window on Windows (CI's companion-windows screenshots are the first look).

Open / next checks on Amine's PC:
- This PC in Two panes with grid view: every tile shows its name, nothing overlaps.
- The drives row and, in Tabs, the tab titles are fully readable.
- Settings → About → Open opens the project page in the browser.

### Build 59 (1.0.59) — iOS redesign: edge-to-edge glass over a background photo (`dev/build59`, based on `dev/build58`)

Planned with mockups and approved by Amine on 14 Dec 2026 in a Claude Duet task ("That's better go ahead"). Mockups: the "Newexplorer iOS redesign" canvas (5 screens; generator kept at `/mnt/project-files/newexplorer-mockups/gen.py` in the project folder, not in git). Only the look changes: buttons, menus and wording stay as in build 58. No PR and no merge until Amine decides.

Problem / cause / fix:
1. The app looked "windowed": floating rounded cards with 6 to 8 pt gaps and unused space around the panes. Amine asked for no gaps and full use of the screen. Cause: every bar and pane was a separate rounded card (`seaglassSurface()` with radius 18 plus outer padding; panes clipped to radius 16 with 6 pt padding; `paneFrame` gap 8; 8 pt spacing in the main stack). Fix: `seaglassSurface()` (`App/Seaglass.swift`) is now full-width glass (`.regularMaterial`, solid panel with Reduce Transparency) with a hairline on top, running under the status bar and home indicator where it touches them. Panes are edge-to-edge glass with no rounded corners; `ExplorerView.paneGap = 0` and a hairline marks where pane B starts. The top bar, transfer bars (copy, PC transfer, background work, undo, status, shelf) and the tab row are docked full width.
2. Background: new `AppBackground` (Settings ⚙︎ → **Background**: **Sample**, **Plain light**, **Choose photo…**, **Remove my photo**). The sample is a sky-and-hills picture drawn in SwiftUI (`SampleLandscape`, no image file). A chosen photo comes from the system photo picker (no Photos permission), is made smaller when its longest side is over 2400 px, and is saved as `Application Support/Background/background.jpg` on the iPhone; a missing photo falls back to the sample. In Dark Mode the photo or sample is dimmed.
3. Colours: the accent is the Companion's blue (#0065DC; a lighter blue in Dark Mode) instead of teal, so the phone and the PC look like one app. The pane location button is a solid blue button with white text.
4. **PC Connection** is one full-height glass sheet: a plain list with sections split by lines instead of grey cards.

Tests: `Tests/Build59Tests.swift` (panes touch with no gap; the sample is the first background and the choice is kept; a picked photo is saved, made smaller, shown and removed; a missing photo falls back to the sample). Version 1.0.59 / build 59 everywhere build 58 bumped it.

Checked here: nothing compiles Swift here (CI only). Not checked here: the look on a real iPhone.

CI: run [49288431087](https://github.com/amine-builds/Newexplorer/actions/runs/49288431087) on `3e102f7` passed (iPhone tests and companion-windows) on the first try.

Open / next checks on Amine's iPhone:
- The panes and bars reach the screen edges with no gaps, in both pane mode and tab mode, upright and sideways.
- ⚙︎ → Background → Choose photo…: the photo shows behind the glass and is still there after reopening the app.
- Text stays readable over a busy photo; Reduce Transparency (Settings → Accessibility) gives solid panes.

### Build 58 (1.0.58) — Trust this PC, one PC section, fewer settings, faster retry of a frozen piece (`dev/build58`, based on `dev/build57`)

Planned and approved by Amine on 14 Dec 2026 in a Claude Duet task: "Yes, use your picks" (all A: keep SMB only for other devices; keep only the Rust SMB engine; the trusted PC link starts by itself on the same Wi-Fi; these fixes are build 58 and the iOS redesign moves to build 59). He also asked that the top icon only show the connection mode. No PR and no merge until Amine decides.

Problem / cause (Amine's build 57 test, 14 Dec, 4 iPhone screenshots):
1. Both "MSI/shared" and "MSI" in the menu. Cause: the same PC was saved twice, once as an SMB share and once as a Companion (two separate lists). Fix: one **PC** section (saved Companion PCs, **PC Connection**, **Add a PC**) and **Other connections** (Network share (SMB), SFTP / SSH, WebDAV server); a saved SMB share whose host or name matches a saved PC isn't listed (it stays saved).
2. "Computer isn't answering" (SMB) and "request timed out" (Companion). Cause: the status bar showed 5G, so the iPhone wasn't on Wi-Fi. Fix: `WiFiStatus` (`App/CompanionTrust.swift`, `NWPathMonitor`) and the plain message "This iPhone isn't on Wi-Fi…" on SMB and Companion connect errors. Also: a saved PC is stored by its address, so a new IP address broke it. Fix: `PCRefinder` looks for Companions on Wi-Fi (Bonjour, 4 s), tries each with the saved certificate, and moves the saved PC to the new address (trust is kept by certificate).
3. After scanning the QR code the PC still wanted a PIN, and the Wi-Fi link was off. Cause: the iPhone's PIN is new each time its server starts, and since 1.0.53 the Wi-Fi switch is off at every app start. Fix: **Trust this PC**. The iPhone makes a 43-character key per trusted PC (Keychain `Newexplorer.TrustedPC`, keyed by certificate fingerprint), sends it to the PC on the Wi-Fi link (`X-NX-Phone-Key` on `/_nx/v1/phone-tunnel`) and over USB (`POST /_nx/v1/phone-key`, with the token). The engine keeps it in `%APPDATA%\NewExplorer\trusted-phones.json` (up to 8 iPhones) and sends it in place of the PIN; the iPhone's server accepts a trusted key. When the iPhone answers 401 to a key, the engine forgets it. A QR-paired PC is trusted, PCs saved before are trusted once (`trustedPCs.migrated.v1`), and the link to a trusted PC starts at app start and when the app comes back, only on Wi-Fi. The "Let my PC browse over Wi-Fi" switch and the "Also let this PC see…" question are gone; the PIN section is labelled for other PC apps (WinSCP, rclone) and a PC that isn't trusted.
4. Too many settings (SMB engine, WebDAV mode, sign-in method). Fix: `SMBSettings.currentEngine` is always Rust, `WebDAVSettings.currentMode` always Auto; the pickers in ⚙︎, the Windows share sheet and the SMB speed test are gone. The connect sheet opens as **Add a PC** (QR, address, token, PCs on Wi-Fi) or **WebDAV server** (user name and password or none).
5. "Waiting for data…" and resumes in Companion transfers (as in earlier builds). Likely cause, not proven: one piece of a parallel transfer hung and the iPhone waited 35 s before asking again. Fix: pieces time out after 12 s without data (`pieceIdleTimeout`) and are asked for again on a new connection; the iPhone logs it, and the engine logs a transfer piece that fails ("Transfer piece stopped after X ms"). Test `testAFrozenPieceIsAskedForAgainAndTheFileArrivesWhole` (a local server that freezes one piece).
6. The top plug icon only shows the connection (not connected, USB, Wi-Fi, Wi-Fi with the PC browsing in the last 8 s); PC Connection opens from the location menu.

Also: the PC window's notes say "turn on Trust this PC in PC Connection on the iPhone" instead of the removed switch. Version 1.0.58 / build 58 everywhere build 57 bumped it.

Checked here: engine `cargo test` (55 pass, Linux; `a_waiting_connection_carries_a_request_both_ways` failed once under load and passed on 3 reruns, timing only). Not checked here: Swift (compiled and tested only by CI), anything on a real PC or iPhone.

CI: run [49261156995](https://github.com/amine-builds/Newexplorer/actions/runs/49261156995) on `095b94c` passed (iPhone tests and companion-windows). Two earlier runs failed: `withUnsafeMutableBytes` was ambiguous in `Build58Tests` (fixed by building the bytes with `map`), and the trust test got no key because the CI simulator's test host has no Keychain. Fix: `TrustedPCs` takes a `TrustKeyStoring` store (the Keychain in the app, `MemoryKeyStore` in the test), and a PC is only shown as trusted when its key was saved.

Open / next checks on Amine's PC and iPhone:
- On Wi-Fi: open NewExplorer, the Wi-Fi icon turns green by itself, and the PC window shows Photos and iPhone Files with no PIN.
- On 5G: connecting to MSI says "This iPhone isn't on Wi-Fi".
- Trust off for MSI: the PC asks for the PIN again. Forget this PC: it leaves the menu.
- A large copy to and from the PC: no long "Waiting for data…".

### Build 57 (1.0.57) — Program Files installer, Wi-Fi shared-folder status, fixes from Amine's build 56 test (`dev/build57`, based on `main` at build 56)

Approved by Amine on 14 Dec 2026 ("Start build 57"), with option B for updates from the iPhone. Planned in the Claude Code session "Main branch bugs" on 13 Dec, which stopped at its usage limit; finished in a Claude Duet task. No PR and no merge until Amine decides. The iOS redesign moves to build 58.

Problem / cause (Amine's build 56 test, 13 Dec, 3 screenshots):
1. The old window left an empty grey strip on the right. Cause: at 1000 px and wider `body { align-items: start }`, and the later one-column body rule (`web_ui.html`, Build 42 design) didn't undo it, so header, page and transfer bar were only as wide as their contents. Fix: `align-items: stretch` on that rule; test `old_window_body_stretches_full_width` (`usb_bridge.rs`).
2. Both windows said "Not connected" / "Waiting for USB Cable…" while the iPhone was copying a file to the PC. Cause: the PC counts the iPhone as connected only for USB or the iPhone's **Let my PC browse over Wi-Fi**, which is off at every app start since 1.0.53; the iPhone was using the shared folder over Wi-Fi (seen by the engine as `wifi_visitors`). Fix: new state `share` in `ui/app.js` ("Using shared folder · Wi-Fi", note "To see its photos and files here, turn on Let my PC browse over Wi-Fi on the iPhone."), shown when no phone link is up and `wifi_visitors` isn't empty; a dropped link still shows Reconnecting first. The old window's pill and gate say the same. Photos and iPhone Files stay locked.
3. The Home switch "Let my PC browse over Wi-Fi" was mislabelled: it is the PC's **Share over Wi-Fi** (`lan_enabled`). Renamed, with "The iPhone can open the shared folder without a cable." Behaviour unchanged.
4. The tray icon opened the old window once. Not proven: his PowerShell output showed only the installed engine running, Start with Windows pointing to it, and no leftover copies; the tray opens the old window only when starting `NewExplorerCompanion.exe` fails. Asked whether the tray still opens the old window, he answered "it opens 1.056" (read as the new 1.0.56 window). Fix: `windows_tray::open_dashboard` logs which window opened, or the error (`companion.log`). Ask for the log if it happens again.
5. He asked for Program Files instead of AppData, and for setup to know it's an update.

What changed:
- Installer (`Windows/installer/NewExplorerCompanion.iss`): `{autopf}\NewExplorer Companion`, `PrivilegesRequired=admin`, dir page hidden, same AppId. Ready page says "Updating NewExplorer Companion from X to Y" (or "Reinstalling") from `DisplayVersion` in HKLM64, else HKCU (per-user installs up to 1.0.56), and the button reads Update. `PrepareToInstall`: taskkill both exes, then run the per-user uninstaller from HKCU silently, wait for it (it hands over to a temp copy), delete its key and anything left in `%LOCALAPPDATA%\Programs\NewExplorer Companion`. Start with Windows: ticked writes HKCU Run to the Program Files engine; unticked deletes the value (`CurStepChanged`). Post-install launch uses `runasoriginaluser`. `[InstallDelete]`/`[UninstallDelete]` remove `.exe.old*` and `.update-*.tmp`.
- Update from the iPhone in Program Files (option B, `self_update.rs`): `needs_elevation` probes the exe folder. If it can't be written, `install_with_elevation` saves the checked upload in `%APPDATA%\NewExplorer\update`, runs the engine itself with `ShellExecuteExW` verb `runas` and `--apply-update "<file>" <version> <sha256>` (handled first in `main`), and waits up to `ELEVATION_WAIT` (120 s). The elevated helper reads the file once, checks size, newer version, SHA-256, PE x64 and marker again, writes it beside the exe and swaps it with `install`, then exits 0 (2 when the file is gone). The engine that runs as the user then starts the new one (`schedule_restart`), so the Companion never runs as administrator. No (`ERROR_CANCELLED`) or no answer returns 409 with a message the iPhone shows, and the staged file is deleted so a late Yes changes nothing. The new engine can't delete `.exe.old` in Program Files; the next helper or setup does. Tests: `elevated_helper_rechecks_and_swaps_in_the_staged_update`, `elevated_helper_arguments_quote_the_staged_path`, `a_folder_the_user_cant_write_needs_elevation`.
- iPhone: the update request waits 180 s (was 120) and shows "Updating… If the PC shows an administrator prompt, click Yes on the PC." while it runs.
- CI: `Scripts/windows_screenshots.ps1` installs to Program Files, runs setup twice (install, then update), and checks no AppData copy and no Run entry with Start with Windows unticked.
- Version 1.0.57 / build 57 everywhere (`generate_project.py`, project, `package_ipa.py`, workflow artifacts, both Cargo.toml/lock, `tauri.conf.json`, `.iss`, `mock_iphone.py`). `docs/` still points to the build 56 release.

Checked here: `cargo test` for the engine (54 pass, Linux) and `cargo check` of engine (with tests) and window for `x86_64-pc-windows-gnu`. Not checked here: the .iss (compiled by CI), the old window's look (no browser here), anything on a real PC.

Open / next checks on Amine's PC:
- Update over 1.0.56 in AppData: setup says "Updating … from 1.0.56 to 1.0.57", the AppData folder is gone, settings and PIN pairing kept, Start with Windows as ticked.
- Update PC Companion from the iPhone: prompt shows, Yes updates and the Companion restarts as him (drag from File Explorer still works); No and no answer leave 1.0.57 and the iPhone says why.
- Known limit: setup and the helper use the HKCU and `%APPDATA%` of the account that runs them. If a standard Windows user types another account's administrator password, Start with Windows and the old-copy removal apply to that other account.
- Wi-Fi copy without Let my PC browse: both windows show "Using shared folder · Wi-Fi"; the old window has no grey strip.

### Build 56 (1.0.56) — fixes from Amine's build 55 test (`dev/build56`, based on `dev/build55`)

Approved by Amine on 13 Dec 2026 ("Start build 56"). No PR and no merge until Amine decides. Build 57 is the iOS redesign in the Companion's style (background photo he picks); show a prototype first.

Problem / cause (Amine's build 55 test, 13 Dec):
1. Pictures outside Photos didn't show in the PC's iPhone Files viewer. Fix: the engine now fetches them the way Save to PC does.
2. Transfer progress showed only on Home. Fix: the sidebar pill shows it on every page.
3. My Music, My Pictures and My Videos wouldn't open. Cause: they are old Windows link folders that Windows blocks on purpose. He chose to keep them listed and open the real folders.
4. The PIN over Wi-Fi got no answer, even after reinstalling and making a new PIN. Cause not proven: either the engine waited up to 300 s on a quiet Wi-Fi connection, or an old engine held port 8088 so the new one silently used another port. Both are now logged in `companion.log`; ask him for it if it happens again.
5. The iPhone's PC Connection status glitched. Cause: the PC closes idle Wi-Fi connections after 50 s, all at about once, and the status dropped while new ones opened.
6. 3D thumbnails were missing or wrong. Cause: models over 6,000 triangles were drawn with only every n-th triangle (broke his box.stl), and a thumbnail was dropped if its row scrolled away before it finished.
7. Scrolling stuttered. Likely cause (unconfirmed): 3D thumbnails being drawn again after scrolling; they are now kept once made.

- PIN over Wi-Fi: `open_iphone_get` waited 300 s for the iPhone's answer. Now 15 s for the answer (`IPHONE_ANSWER_WAIT`), then 120 s between pieces; the proxy waits 120 s. `PhoneTunnels::open_within` stops trying stale waiting connections 6 s past its wait. The UI shows "Checking the PIN…" and aborts after 35 s.
- Log: `nxlog.rs` writes `companion.log` beside config.json (start, ports that couldn't be opened, including the Wi-Fi port falling back to a spare port, PIN checks, stale Wi-Fi connections, failed pictures). The window adds its own lines.
- Window (`Windows/Desktop/src/main.rs`): when the engine doesn't answer, `taskkill /F /T /IM newexplorer-companion.exe`, then a fresh start; the splash says when another program holds the port.
- `pc_files.rs`: hidden is judged by the entry itself (`symlink_metadata`), so Windows' hidden system link folders are hidden; Amine chose that My Music, My Pictures and My Videos stay listed when they point to his own folders. Link folders carry `open` (their target) and the UI opens that; rename and delete act on the link.
- iPhone Files viewer: pictures come from `GET /_nx_ui/iphone-picture` (fetched like Save to PC, type by extension) as a blob; videos still use the proxy.
- Sidebar pill: shows the first running transfer (name, %, time left, 3 px bar); click opens Home.
- iOS `PhoneWiFiLink`: `.ready` stays while counts change and for 5 s (`reconnectGrace`) with no connection open, then shows the real error. The PC closes idle connections after 50 s, all at about once.
- iOS `Model3DThumbnail`: draws every triangle up to 250,000 (was 6,000 with a stride, which broke Amine's box.stl); bigger models are simplified by vertex clustering (256, 160, 96 cells). Thumbnails are cached even when the row scrolled away. `Tests/Build56Tests.swift`.

### Build 55 (1.0.55) — Companion window rewritten in Tauri 2, Wi-Fi flicker fix (`dev/build55`, based on `dev/build54`)

Approved by Amine on 13 Dec 2026 ("Start build 55"), after he approved the light design prototype and spec. He found the WinUI 3 window flat and classic. No PR and no merge until Amine decides. The icon change was dropped; the current icons stay.

Problem / cause:
- Amine found the WinUI 3 window flat and classic, so he chose Tauri and approved a light design.
- His video: the iPhone's PC Connection status flipped from Connected to "Connecting…" for a moment while the PC loaded many thumbnails over Wi-Fi. Cause: `PhoneWiFiLink.publishReady()` showed `.connecting` when no waiting connection was left, even though busy connections were still working.

- `Windows/Desktop/`: Tauri 2 window (`NewExplorerCompanion.exe`, Rust + WebView2), replacing the C# WinUI 3 app (removed with `Windows/global.json`). It starts the engine when needed, shows a local splash, then loads the engine's `/app/` page. Desktop Acrylic only on Windows 11 with transparency on (registry checked every 2 s, the page told through `window.nxNative`); DWM round corners; native resize, snap and shadow; one instance (`--page` on a second start switches page through `window.nxGo`). Cross-check here with `cargo check --target x86_64-pc-windows-gnu`.
- `Companion/ui/` (`index.html`, `app.css`, `app.js`, Inter): the approved screens, served by the engine at `/app/` (built in with `include_bytes`, so rebuild the engine after a UI change). Sounds play only after the engine reports the event. Settings: Sounds and Appearance, saved in `%APPDATA%\NewExplorer\ui-settings.json` (`/_nx_ui/ui-settings`).
- Engine: `pc_files.rs` (This PC: roots, list, search, info, hash, thumbnails, new folder, rename, delete, open, copy/move, ZIP, extract, write) and `jobs.rs` (transfer jobs with pause, resume, cancel and conflict answers), `save-from-iphone`, `zip-from-iphone`, `send-to-iphone`, `pair-qr`.
- Installer: takes the Tauri exe and runs Microsoft's WebView2 bootstrapper only when WebView2 is missing. CI builds `Windows/Desktop` with `--locked` and checks the bootstrapper's Microsoft signature. `Scripts/windows_screenshots.ps1` seeds `ui-settings.json` and shoots `3-thispc`.
- App `PhoneWiFiLink.swift`: connections serving a request count as connected (`busy`), so the state no longer drops to `.connecting` while all waiting connections are in use.

Open:
- On a real Windows 11 PC: the glass look, sounds, This PC, Photos, iPhone Files, transfers.
- Content search (milestone 6) waits on Amine's answer.
- Build 56 (planned): the iOS app in the same design with a photo background the user picks; prototype first.

### Build 54 (1.0.54) — This PC explorer in the Windows Companion (`dev/build54`, based on `dev/build53`)

Approved by Amine on 12 Dec 2026 ("Start build 54"), milestone 1 of 6 for bringing iPhone features to the Companion (2 viewer/archives/tools, 3 3D view, 4 3D tools/SCAD/export, 5 DXF and G-code, 6 content search). No PR and no merge until Amine decides.

Problem / cause:
- No reported problem: milestone 1 is a new feature.
- Also on this branch (13 Dec): `LocationChoiceTests` photo-folders test, folder-picker test and `ActionLineTests/testWaitingActionsStartInOrder` sometimes fail on the GitHub Mac runner (Apple's Files picker drops the pick; timing on a busy runner). Amine chose "Make them warnings": `.github/workflows/simulator.yml` reports them as warnings and fails on any other test.

- `Windows/NewExplorerCompanion/PcFiles.cs`: `PcFs` (drives and places, listing, sorted like Explorer via `StrCmpLogicalW`, subfolder search capped at 500, unique names, ZIP/unzip with temp names, Recycle Bin via `SHFileOperation`, SHA-256/MD5) and `PcSettings` (`%APPDATA%\NewExplorer\pc-explorer.json`: tabs, tab, hidden, each pane's path and sort).
- `PcPage.cs`: `PcRow` (Windows thumbnails via `StorageFile.GetThumbnailAsync`, 4 at a time, only for rows in view), `PcPane` (Back, Up, breadcrumb, Go to, ⋯ menu, search, keys) and `PcPage` (two panes or tabs, page clipboard, copy/move engine with `.NX-` temp names, Replace keeps the old item as `.NX-old-` until the new one is named, 4 MB chunks, progress with speed and time left, Cancel).
- `MainWindow.cs`: **This PC** in the menu (`--page pc`). `FilesPage.cs`: `CanReceive`, `Destination`, `Receive` for Send to iPhone (files only, like drag and drop).
- The iPhone's access is unchanged: it still sees only the shared folder.
- CI: `Scripts/windows_screenshots.ps1` makes a demo folder and `pc-explorer.json`, then takes `3-pc`.
- No rustyfiles code is used; only ideas.

### Build 53 (1.0.53) — plug icon until connected, nothing starts by itself (`dev/build53`, based on `dev/build52`)

Approved by Amine on 12 Dec 2026 after testing build 52 ("Start build 53"). No PR and no merge until Amine decides.

Problem / cause (Amine's build 52 test):
- He wanted a plug icon until something is connected.
- Opening the USB Cable Mode screen turned Wi-Fi on by itself. Cause: `USBModeSheet` called `refreshWiFiLink()` on appear, and the Wi-Fi switch was saved between launches.
- Wi-Fi didn't connect that day, which was expected: he was outside, on another network than the PC.

What changed:
- `USBBridgeStatusText.icon`: `powerplug` until connected, `cable.connector.horizontal` for USB, `wifi` when the Wi-Fi link is ready. Used by the Browser top button and the `USBModeSheet` status row; grey until connected, green after.
- `USBModeSheet` no longer calls `refreshWiFiLink()` on appear. `USBSettings.wifiLink` is no longer kept between launches (always off at start; the old saved value is removed).
- Screen renamed **PC Connection** (Amine's pick): `USBModeSheet` title, top button accessibility label, "iPhone Locations Shared with the PC", the QR alert text, Windows `HomePage`/`Gate` hints, `usb_bridge.rs` waiting detail and two `web_ui.html` lines. **Start USB Cable Mode** keeps its name.
- Tests: `Tests/Build53Tests.swift`.

Open:
- On the iPhone: plug icon, opening USB Cable Mode starts nothing, Wi-Fi switch off after relaunch.

### Build 52 (1.0.52) — Wi-Fi switch without USB, faster Wi-Fi thumbnails, steady "browsing" pill (`dev/build52`, based on `dev/build51`)

Approved by Amine on 12 Dec 2026 after testing build 51 ("Start build 52"). No PR and no merge until Amine decides.

Problem / cause (Amine's build 51 test, 7 fixes; his exact words aren't recorded, so this list is taken from the changes and is unconfirmed):
- Wi-Fi browsing only worked after Start USB Cable Mode. Cause: the iPhone's HTTP server started only with the USB part.
- Thumbnails over Wi-Fi were slow. Cause: the Companion didn't wait for a fresh iPhone connection, and Photos thumbnails asked iCloud first.
- The "browsing this PC" pill came and went. Cause: the Companion forgot a Wi-Fi visitor between pings.

What changed:
- `USBBridgeService`: the local HTTP server is shared (`ensureHTTPServer`, `stopHTTPServerIfUnused`); `start()`/`stop()` are only the USB part (reverse tunnel); `refreshWiFiLink()` starts the server and `PhoneWiFiLink` by itself when the switch is on; `stopAll()`. Screen wake lock follows the server. `USBModeSheet` no longer auto-starts on appear; PIN section shows when `isServing`; `USBBridgeStatusText` top line.
- Wi-Fi speed: Companion `PhoneTunnels::open()` waits up to `OPEN_WAIT` (6 s) for a waiting connection while an iPhone is present (Condvar), `MAX_IDLE_PER_PHONE` 10; iPhone `PhoneWiFiLink.defaultSlots` 8; Windows `PhotoTile` retries 3 times.
- `handlePhotoThumb`: local preview first (`isNetworkAccessAllowed = false`), iCloud only as fallback.
- `Pane.updateCompanionPing`: GET `/_nx/v1/caps` every 15 s while a pane shows a Companion over Wi-Fi; Companion `VISITOR_GRACE` 40 s.
- Windows `HomePage`: hero "Your iPhone is browsing this PC / One more step" when visitors exist but no phone link. Connect sheet: after a QR connect, alert offers to turn on the Wi-Fi switch.
- Wi-Fi icon: `USBPCTransferBar` and the Browser top button use `pcLinkIsWiFiOnly` / `wifiLinkActive`.
- Tests: `Tests/Build52Tests.swift`, Companion `open_waits_for_the_iphone_to_send_a_new_connection`, `open_does_not_wait_without_an_iphone`.

Open:
- On the iPhone and PC: Wi-Fi only (no Stop USB Cable Mode), thumbnails speed, screen awake, steady pill, QR question, Wi-Fi icon.

### Build 51 (1.0.51) — QR pairing, Wi-Fi switch always shown, token in any form, Send for ticked files (`dev/build51`, based on `dev/build50`)

Approved by Amine on 12 Dec 2026 after testing build 50 ("QR code is even better we go for it", "Yes for send button"). No PR and no merge until Amine decides.

Problem / cause (Amine's build 50 test):
- The PC stayed "Waiting for iPhone" over Wi-Fi. Causes found: the iPhone's Wi-Fi switch showed only after Start USB Cable Mode (`if bridge.isRunning`), and the link needs a saved Companion over https with its certificate pinned. Which step failed for him wasn't confirmed.
- The pairing token was hard to type. Cause: upper case with dashes, typed into a hidden password field, matched exactly. He chose QR pairing ("QR code is even better").
- Long-press Send sent only the pressed file, not all ticked files. He also chose a Send button in the selection bar.
- The Connect sheet's help text was out of date.

What changed:
- Companion `server.rs` `token_matches`: ignores dashes, spaces and case (Bearer, Basic password, `x-newexplorer-token`). `phone_tunnel.rs` keeps recent Wi-Fi visitors (45 s); status adds `wifi_visitors`.
- Windows `Qr.cs` (QRCoder 1.6.0, MIT): `nxcompanion://pair?v=1&url=…&token=…&fp=<64 hex>&name=…`; `HomePage` Wi-Fi card shows the QR and a "browsing this PC" pill.
- App `CompanionPairing.swift`: `CompanionPairingCode`, `CompanionPairing.pair`, `CompanionQRScanSheet` (AVFoundation, camera usage text in `generate_project.py`). Connect sheet: **Scan QR code from PC**, token as a visible field, normalised. `USBModeSheet`: Wi-Fi switch in its own section, starts the bridge, scan button when no PC is saved.
- `Browser.swift`: long-press **Send** uses the ticked rows; **Send** button in the selection bar.
- Tests: `Tests/Build51Tests.swift`, Companion `the_token_can_be_typed_in_lowercase_without_dashes`, `wifi_visitors_show_for_a_while_newest_first`.

Open:
- On the iPhone and PC: scan the QR code, Wi-Fi switch without the cable, Home pill, Send with several files.

### Build 50 (1.0.50) — native Windows Companion window, one setup file, Wi-Fi browsing of the iPhone (`dev/build50`, based on `dev/build49`)

Approved by Amine on 11 Dec 2026 ("Start build 50"). Build 49 is still being tested on his iPhone; no PR and no merge until Amine decides.

Problem / cause: no reported problem. New features Amine approved ("Start build 50"); his exact request isn't recorded here.

What changed:
- `Windows/NewExplorerCompanion/` (replaced in build 55 by `Windows/Desktop/`): C# .NET 8 WinUI 3 app (Windows App SDK 1.7, unpackaged, self-contained), UI built in code (`HomePage`, `PhotosPage`, `FilesPage`, `SettingsPage`, `TransferQueue`). It talks to the Rust engine's dashboard API on `127.0.0.1:<ui_port>` with the dashboard cookie, and starts the engine (`--background`) when it isn't running. The engine's tray **Open** starts `NewExplorerCompanion.exe --ui-url …` when it sits beside the engine, else the old webview window.
- `Windows/installer/NewExplorerCompanion.iss`: Inno Setup, per-user (`{localappdata}\Programs\NewExplorer Companion`), Start menu, optional start with Windows (`HKCU\…\Run`, engine `--background`), uninstaller.
- CI `companion-windows`: `dotnet publish`, ISCC, then `Scripts/windows_screenshots.ps1` installs silently, runs the engine in loopback mode against `Scripts/mock_iphone.py` and photographs the window (artifact `companion-windows-screenshots`).
- Wi-Fi link: Companion `phone_tunnel.rs` (`POST /_nx/v1/phone-tunnel`, token, TLS or loopback only; `G`/`K` handshake; idle connections closed after 50 s, at most 6 per phone). `usb_bridge.rs` `IphoneLink::{Usb, Wifi}` and `connect_iphone` replace the four direct USB connections; with no cable the watcher reports `connected` with `link: "wifi"`; status adds `link` and `wifi_phones`. App `PhoneWiFiLink.swift` (Network.framework, TLS pinned to the saved SHA-256, 4 lanes) and the **Let my PC browse over Wi-Fi** switch with a PC picker in `USBModeSheet`.
- Tests: Companion `phone_tunnel` tests, `the_iphone_can_leave_an_https_connection_for_the_dashboard`, `dashboard_reaches_the_iphone_over_wifi_without_a_cable`; `Tests/Build50Tests.swift`.

Open:
- On a real PC: install the setup file, check the window, Photos, Files, transfers, start with Windows, uninstall.
- On the iPhone and PC: Wi-Fi switch with the cable unplugged.
- The setup file is unsigned (SmartScreen warning).

### Build 49 (1.0.49) — review fixes, lasting measure picks, measure picture, Companion HTTPS (`dev/build49`, based on `dev/build48`)

Approved by Amine on 11 Dec 2026 after the code review: all fixes except 9 and 10 (left for later), feature 4 (measure picture) and lasting measure picks; features 2 (Compare & Sync) and 5 (circle centre distance) were already in the app. No PR and no merge until Amine decides.

Problem / cause:
- Amine on build 48: measure picks lit up briefly and didn't stay. Likely causes: a long press wasn't treated as a tap, so nothing was picked on release; Circle drew its marks on a node that `clearMeasurement` had detached. He asked that picks stay until a tap off the model.
- The code review (11 Dec, read only) found: the Companion over Wi-Fi was plain http (token and files readable on the network), SFTP sent one request at a time, Photos export state read across threads, Swift 6 warnings, three Keychain helpers, slow `screenEdges` on big models, no cap on Companion connections. He left fixes 9 (split big files) and 10 (rename per-build tests) for later.

What changed:
- Review fixes: `SFTPPipeline` (several requests in flight), Photos export state, `DeviceFinder` and `LANBenchmark` timeouts, SMB test mock lock, `KeychainStore` replaces the three Keychain helpers (service names unchanged), `ActionLine`, faster `MeshMeasure.screenEdges`, Companion connection cap (64, then 503).
- Measure picks: `CADInspector.commit(at:)`; marks stay until a tap off the model (`clearOnMiss`); `marker` re-attaches `marks`, which Circle drew on a detached node after `clearMeasurement`; `TouchTracker.onEnded` reports a held finger, picked once on lift (`PickDebounce`).
- Measure picture: camera button `cad-measure-share`, `CADInspector.measurementPicture` writes the status text along the bottom of `scene.snapshot()`.
- Companion HTTPS: `Companion/src/tls.rs` (rustls 0.23 with ring, rcgen 0.13), certificate made once beside the settings file, SHA-256 shown in console and dashboard. `handle_connection` peeks the first byte: TLS hello → TLS; loopback → plain; other plain → 426 with `X-NewExplorer-Companion: 1`. App: `WebDAVSession.connect` moves to `https` on that 426, so the existing TOFU sheet shows the fingerprint; the connect sheet drops the old `http` saved record.
- Tests: `Tests/MeasurePicksTests.swift`, `Tests/CompanionHTTPSTests.swift`, Companion `certificate_is_made_once_and_keeps_its_fingerprint`, `wifi_needs_https_and_loopback_keeps_plain_http`.

Open:
- On an iPhone and PC: re-add the PC over `https://`, compare fingerprints; Measure picks stay and the share picture.

### Build 48 (1.0.48) — Edge and Circle read the drawn triangles, pick on screen, preview and miss distance (`dev/build48`, based on `108a349`)

Approved by Amine on 11 Dec 2026 after Edge and Circle still failed in build 47. No PR and no merge until Amine decides.

What changed:
- Cause: `Model3DViewController.surfaceNode` makes `SCNGeometryElement(data: nil, bytesPerIndex: 0)`, and `MeshMeasure.raw(of:in:)` read only the index data, so it found no triangles and Face, Circle and Edge had no mesh. Tests built meshes directly and never went through the drawn geometry. `raw` now numbers corners in order when an element has no index list.
- `MeshMeasure.Mesh.sharpEdges` (30°, open edges included), `pickEdge(_:_:)` by edge, `screenPoint` and `screenEdges` (perspective-correct spot on the edge), `missText`.
- `CADInspector`: in Edge and Circle a tap calls `measureEdge`: a round wall under the tap still gives its circle; otherwise `edgeUnderFinger` projects every shown surface's sharp edges with the camera's clip matrix, keeps those the camera can see (`canSee`, a hit test at the edge's spot) and picks the nearest within `fingerReach` (22 pt). `TouchTracker` (never recognises, takes no touches) lights the edge up in yellow while the finger rests, and clears it when the finger lifts or moves 10 pt. `surfaceNode` is no longer private, for tests.
- Tests: `Tests/Build48Tests.swift` with Amine's `Tests/HoleGauge.stl` (OpenSCAD plate with five holes, 6.1 to 6.5 mm), bundled by `generate_project.py`. Build45 hint test updated.

Open:
- On an iPhone: Edge and Circle on the hole gauge and on STEP parts, the yellow preview, and that one-finger turning still works in Edge and Circle.

### Build 47 (1.0.47) — trackball globe, thinner lines, badge and globe placement, round edges in Circle and Edge (`dev/build47`, based on `30409dd`)

Approved by Amine on 11 Dec 2026 after trying build 46. No PR and no merge until Amine decides.

What changed:
- Globe drag: `AxisGlobeView.trackball` turns the camera about its own up and right axes around the target (no elevation clamp, no `lookAt` with world up), used by `Model3DViewController.orbit(yaw:pitch:)`. The old `orbit(offset:yaw:pitch:)` stays for Build45Tests. The one-finger model drag is unchanged.
- `ModelOutline.outlineWidth` 0.0006 (was 0.0012); edge lines use `Model3DViewController.edgeGrey` (0.4).
- Badge: `PreviewTypeBadge.inset(side:)` (8% of the side, at least 3 pt) moves the badge inside the corner in `FileThumbnail` and `PhotoThumbnail`; the zoom transition source clips thumbnails to `Thumbnail.shape`, which cut the old outside offset.
- Globe bottom pinned to the tool bar's bottom when the tool bar shows; `CADInspector.aboveToolbar` 72 (was 34).
- `MeshMeasure`: `sharpEdge(near:from:reach:)`, `chain(_:_:)` (follows sharp links, turns under 40°, closed when it returns), `pickEdge` (straight → `MeasuredEdge`, round → `MeasuredRoundEdge` with a circle fit on the chain's plane), and `circle(near:from:reach:)` (round wall first, else the nearest round edge). `CADInspector.findOnMesh` uses a reach of `snapMarkers` (6) marker sizes; Edge shows a round edge with `showRoundEdge`.
- Tests: `Tests/Build47Tests.swift`.

Open:
- On an iPhone: globe drag over the poles, line thickness, badge and globe placement, Circle and Edge on real STL and STEP rims.
- Still unanswered: zoom open/close on list rows too, and which model gave a wrong Face number.

### Build 46 (1.0.46) — outline shading, springy tab and pane moves with haptics, bigger globe (`dev/build46`, based on `d2ec484`)

Approved by Amine on 11 Dec 2026 after trying build 45. No PR and no merge until Amine decides.

What changed:
- `Model3DViewController`: SSAO removed (it made patchy shade on flat faces). Lit model materials carry a `.surface` shader (`depthShadeShader`) that darkens faces behind the model's middle by up to `depthShade` (0.28), using `nxShadeRadius`. `applySectionUniforms` now adds and removes only the `.fragment` cut and keeps other shader steps.
- `App/ModelOutline.swift`: welds each part's surfaces (one millionth of the model's size), turns triangles to agree with their neighbours and outward (signed volume per piece), gives sharp-edge lines (fold over 30°, open or shared by more than two triangles) and area-weighted smooth normals. Built off the main thread for models up to `ModelOutline.maxTriangles` (300,000). Added per part as `outline-edges` (lines pulled a hair toward the camera by `edgeLiftShader`) and `outline-hull` (inverted hull, front faces culled, grown along normals by `nxOutline` × camera distance), both `categoryBitMask` `outlineMask` (4), so picking and measuring (mask 1) skip them and the selection tint leaves them dark.
- `ExplorerView` (Browser.swift): one ZStack lays out A, B and the tab panes with `ExplorerView.paneFrame` (tabs off left or right; two panes side by side when wide, otherwise one above the other), animated with `Motion.bouncy` (spring 0.5 s, damping 0.68; ease when Reduce Motion is on) for `activeTab` and `tabMode`, with `sensoryFeedback` impacts on both. The `matchedGeometryEffect` from build 45 is gone. Still offset only for hidden panes.
- Globe: `Model3DViewController.globeSize` 108 (was 72), `globeInset` 12. The `CADInspector` tool bar's centre constraint is now high priority, not required, with the tool bar kept left of the globe and right of the safe-area leading edge; the measure and section panels sit `CADInspector.aboveToolbar` (34) above the tool bar.
- Tests: `Tests/Build46Tests.swift`; the Build35 section-cut test now checks the `.fragment` step only.

Open:
- On an iPhone: the outline and edge lines on real STL and STEP parts (especially the sun shield), the tab and pane bounce and haptics, the globe and tool bar layout.

### Build 45 (1.0.45) — pane and tab animation, model shading, draggable globe, Circle/Face fixes, Edge mode (`dev/build45`, based on `1a0eef4`)

Approved by Amine on 11 Dec 2026 after trying build 44. No PR and no merge until Amine decides.

What changed:
- `ExplorerView` (Browser.swift): `tabMode.toggle()` runs in `withAnimation(Motion.spring)`, panes A and B carry `matchedGeometryEffect(id: "A"/"B", in: paneSwitch)` in both layouts, and tab panes sit left or right of the active tab (`ExplorerView.tabOffset`) with `.animation(Motion.spring, value: activeTab)` on the ZStack. Still offset only: no opacity or hit-testing toggles (they broke hit-testing on iOS 26).
- `Model3DViewController.addLights`: default headlight off; ambient 250, a key light (850) and fill light (300) on a rig that copies the camera's turn through an `SCNTransformConstraint`; SSAO on the camera, radius 6% of the model's radius. `brightness(normal:)` mirrors the rig for tests.
- `AxisGlobeView`: glass ball (`globe-ball`), outline and three grid rings; a pan turns the main camera with `AxisGlobeView.orbit` (yaw around up, pitch stops at ±1.55 rad) through `Model3DViewController.orbit(yaw:pitch:)`. Taps on axis caps still work.
- `MeshMeasure`: `raw` also returns where each geometry element's triangles start; `Mesh` maps file triangles to welded ones, and `tappedTriangle` uses SceneKit's `geometryIndex`/`faceIndex` when that triangle is within 0.05 mm of the tap, else the nearest triangle by true distance (not by its middle). Circle finds the axis by voting over neighbouring triangle pairs (`turningAxis`), keeps only wall triangles within ~6° of square to it, and refuses flat surfaces. `flatFace` grows the coplanar face (1°) and area-averages its normal; `parallelCosine` is now cos 1°. Edge mode: `edge(near:from:)` snaps to the nearest sharp edge (fold over 30° or open edge) within four rings of the tapped triangle and follows it in a straight line; `edgeLink`/`edgeText` give parallel distance or closest distance and angle.
- `CADInspector`: Face, Circle and Edge run on the mesh off the main thread (`findOnMesh`, `show`); Face lights up the whole face (`addPatch`); a fourth segment "Edge".
- Tests: `Tests/Build45Tests.swift`; the Build44 mode-titles test now expects Edge too.

Open:
- CI on `dev/build45`.
- On an iPhone: the pane morph and tab slide, shading on real models, the globe drag, Circle/Face/Edge on real STL and STEP parts.

### Build 44 (1.0.44) — Inspect bar, measure modes, XYZ globe, pull-down close, zoom open (`dev/build44`, based on `9bdc3e6`)

Approved by Amine on 11 Dec 2026 after trying build 43. No PR and no merge until Amine decides.

What changed:
- Minimum iOS 18 (`generate_project.py`); `build_rust_smb.sh` and `build_occt.sh` stay at 17.0 so the cached libraries aren't rebuilt.
- `App/CADInspector.swift`: bottom glass tool bar `cad-inspect` with `cad-measure`, `cad-section`, `cad-views`, `cad-parts`, `cad-visibility`; a measure panel above it (`cad-measure-mode`, `cad-measure-done`); the status label stays first in the top stack view (CADTests reads it there).
- `App/MeshMeasure.swift`: Point, Face and Circle modes. Circle welds the tapped part's triangles, grows the smooth surface around the tap (stops at bends over 40°), takes the axis from the normals and fits a circle; flat or uneven surfaces are refused.
- `App/AxisGlobe.swift` and `Model3DViewController.look(fromWorldDirection:)`: the globe copies the camera's turn every frame; a tap glides the camera (0.55 s, none with Reduce Motion). The section bar now sits above the tool bar and animates in and out.
- `PageController`: one pull-down for video (anywhere), text, Markdown and G-code (only when scrolled to the top) and Quick Look documents (only when the drag starts within 140 pt of the top, because Quick Look runs in another process and its scrolling can't be read). Photos keep their own pull-down.
- `ViewerZoom` and `PaneView.viewerZoom`: files opened from a pane's grid zoom out of their thumbnail (`zoomThumbnail`) and back into the thumbnail of the file shown. List rows have no zoom source: with one, the long-press menu's Rename never showed its sheet in `testFolderPickerReturnsExternalDownloadsToPaneBAndReopensAfterRelaunch` (failed twice; passed once the rows dropped it). The incoming-preview and storage-review viewers keep the fade.
- `PaneView.body` is split into `paneStack`, `framedPane` and `body`: with the iOS 18 target the single body was past the type checker's limit.

Open:
- CI run 48755650720 on `d567025` passed (IPA and Companion built); only the known non-blocking photo test is allowed to fail.
- On an iPhone: Circle mode on real holes, the globe's labels, pull-down on PDFs and videos, and whether the system's own zoom drag clashes with the pull-down.

### Build 43 (1.0.43) — premium look, gestures and features (`dev/build43-premium`, based on `cdbba93`)

Approved by Amine on 10 Dec 2026 after the build 42 review: all review fixes, gestures and animations, the premium-look points, features 1 to 8, and the app icon on the Companion. No PR and no merge until Amine decides.

Commits:
- `f7bca65`: version 1.0.43 everywhere (project, packaging asserts, workflow artifacts); Companion icon embedded in the .exe (`Companion/build.rs`, `assets/companion.rc`, `embed-resource`), used for the tray and the window; WebView2 data under `%LOCALAPPDATA%\NewExplorer Companion\WebView2`; the dashboard treats 409 after Cancel as cancelled.
- `54b3a8c`: `USBUploadOutcome` (409 for a cancelled PC upload, 400 for a broken stream); viewer pull-down close, tap to hide bars, interactive back swipe with haptic, Send copies the loaded file and cleanup waits for the queue; row swipe actions, pull to refresh, context-menu preview, Delete with 5 s Undo, Rename undo; grid view per pane (`PaneLayouts`), Recent files (`RecentFiles`, 15), pane-to-pane drag (`PaneDrag` token), Shortcuts action for favorites (`App/Shortcuts.swift`); `Motion` helpers honour Reduce Motion; `Thumbnail` sizes 44/96 with size in the cache key. Tests: `Tests/Build43Tests.swift`.
- `2fbb5c1` (feature 6, separate so it can be dropped): `NewexplorerTransferActivity` WidgetKit extension (`Widget/`), shared `Shared/TransferActivityAttributes.swift`, `App/TransferLiveActivity.swift` paced to one update a second; `NSSupportsLiveActivities`; `package_ipa.py` checks the embedded appex. Tests: `Tests/Build43LiveActivityTests.swift`.

Decisions:
- The Close button still dismisses the viewer directly (UI tests depend on it); swipe and pull-down close animate the viewer off screen first.
- Delete keeps its confirmation, then hides the rows for 5 s with Undo; leaving the app runs the pending delete. Moves have no undo.
- The viewer opens with a fade and scale, not the iOS 18 zoom transition, because the app targets iOS 17 (changed in build 44).
- The Live Activity isn't started while iOS 26's continued-processing task holds the transfer, to avoid two progress views.
- Signing: the extension's bundle ID is `<BUNDLE_ID>.transferactivity`. A re-signing tool must sign the appex too; if it can't, drop `2fbb5c1`.

Open:
- CI on all three commits (no local Swift toolchain here; the Swift download was blocked).
- On an iPhone: drag between panes, pull-down close, context-menu preview, Live Activity on the Lock Screen and Dynamic Island, Shortcuts action.
- Companion icon in the tray and title bar on Windows.

### Build 42 (1.0.42) — development in progress (`dev/build42-companion`, based on `ddd7923`)

- Build 41 remains unchanged. Work session edits were not pushed; the branch initially pointed at the same base.
- `05429da`: iPhone cancellation diagnostics, queue callbacks, dismissible preview, durable transfer sources, MB/s display and queue regression coverage.
- `85bda5a`: native WebView2/Tao Windows window, tray integration, offline compact teal dashboard preserving existing handlers. Windows CI passed on that commit; visual/device verification outstanding.
- `2a372fe`: Windows Save to PC FIFO queue, byte progress from PC writes, cancellation cleanup and authenticated status forwarding to iPhone.
- Release metadata and artifact workflow updated to 1.0.42; incoming temporary source deletion deferred until the transfer queue drains. Cargo.lock was recovered from the successful Windows CI build at a72f2ea and CI now uses --locked. Build 42 is not approved for merging or installation until checks finish.
- `a72f2ea`: phone-initiated Fast Companion progress telemetry (USB/LAN), authenticated bounded/expiring registry, Windows progress rows.
- PC uploads enter the same Windows FIFO, snapshot their destination, report iPhone receiver bytes and support cancellation before committing the staged file.
- Remaining verification: latest Swift and Windows CI, physical wired/wireless transfer tests, native desktop screenshot against approved mockup. No physical device testing has been performed here.
- `f15d8d0` (review below): Swift and Windows CI pass on push and PR runs. Still open: physical wired/wireless transfer tests, the swipe-back check on the iPhone, and the desktop screenshot against the approved mockup. Merging stays Amine's decision after those checks.

#### Build 42 review and fixes (Claude, 9 Dec 2026, on `614a14a`)

Failing runs reviewed: push [48297207342](https://github.com/amine-builds/Newexplorer/actions/runs/48297207342) (168 passed, 3 failed, 1 expected failure) and PR [48297221427](https://github.com/amine-builds/Newexplorer/actions/runs/48297221427); every Build 42 run since `85bda5a` failed the queue and SMB tests the same way. Evidence comes from the runs' `SimulatorTests.xcresult` (issues with source lines and activities).

Findings:
- **Queue callback contract — confirmed (stale test, not an app defect).** Since `05429da` a queued job that is removed (`removeWaiting`, or `cancel(origin: .system)`) reports once, at once, with `cancelled = true`, `done = 0`, `finished = 0`; `BatchTwoTests.testQueuedTransferCanBeRemovedAndReportsCancellation` asserts it. `FileManagementTests.testTransferQueueCopiesInOrderAndRemovesPendingJob` still expected removed jobs to stay silent: `XCTAssertEqual(report.done, 1)` failed at line 136 when called from `removeWaiting` (line 142), then `["removed", "first"]` ≠ `["first", "last"]` at line 144. Every app caller needs that report: Paste puts the unfinished items back on the clipboard, the viewer clears "Queued/Sending", Save keeps the received files, Send to shows the status.
- **SMB benchmark failure — same cause, not SMB.** The old queue test returned after two of three reports while "last" was still queued, and its `defer` deleted the source folder. The queued copy then failed (`done = 0`) inside `SMBTransferTests.testBenchmarkAndReportAverageSpeedThroughMockSMBBackend`, the first later test that let the main actor run: its activities show `closure #1 in FileManagementTests.testTransferQueueCopiesInOrderAndRemovesPendingJob()` (line 136), then "Test crashed with signal abrt" from the third `fulfill()`. Build 42 changes no SMB code; the test passed in Build 41.
- **`testPhotoFoldersViewerSwipeInfoSendAndArchives`** (non-blocking since #10): fails at line 243 because pane B shows about four 58.7 pt rows and **Others** is the fifth, so it isn't in the accessibility tree until the list scrolls. Test-layout issue since the Build 40 rows; the app lists Others.
- **`testFolderPickerReturnsExternalDownloadsToPaneBAndReopensAfterRelaunch`**: failed in the PR run in `showOnMyIPhone` (line 416: the Files picker never listed "Folder Test Source" after three taps on On My iPhone) and passed in the push run on the same commit. Same intermittent system-picker behaviour as Build 41; no Build 42 change touches it. Left unchanged.
- **Companion review**: 28 Rust tests pass on Linux with `-D warnings` (`cargo test --locked`); the dashboard script parses (`node --check`) and every element id it uses exists; `transfer/status`, `phone-transfers`, `transfer`, `transfer/cancel` and the iPhone's `transfer-status`/`upload-status`/`upload-cancel` are behind the existing authentication. No defect found.

Changes:
- `FileManagementTests.testTransferQueueCopiesInOrderAndRemovesPendingJob` asserts the Build 42 contract exactly: the removed job reports first and at once (cancelled, nothing copied), the other two copy and report in queue order (`enforceOrder`), and the test waits for all three reports, so nothing outlives it. No assertion removed; the test is still blocking.
- New `Build42Tests.testSystemStopReportsEachQueuedCopyOnceThenRunsIdleCleanup`: iOS stopping the work reports each queued copy once, in order, then the running one; `whenIdle` cleanup runs once, after the queue drains; nothing is copied.
- Photos UI test scrolls pane B's list to reach a row (`reveal`) instead of expecting all five folders on screen. It stays in the workflow's non-blocking `reported` set, as before.
- **Swipe back (Amine's request):** in the viewer, a swipe in from the left screen edge closes it and returns to the folder, like **Close**. `UIScreenEdgePanGestureRecognizer` on the pager; the page swipe and gestures inside the page wait for it to fail (immediately for touches that don't start at the edge); gestures outside the viewer don't. It closes after a third of the width (at most 120 pt) or a flick of at least 30 pt at 500 pt/s. Swipes that start elsewhere still page; the 3D view's lock on paging doesn't affect it. Covered by `Build42Tests.testViewerLeftEdgeSwipeGoesBackAndLeavesPagingToOtherSwipes` and a final UI step in the Photos test.
- README: viewer gesture, Build 42 history and test coverage.

Evidence for `f15d8d0` (simulator iOS 26.2, iPhone 17 Pro, Xcode 16.4; package validation; no device results yet):
- Push run [48317571673](https://github.com/amine-builds/Newexplorer/actions/runs/48317571673): **success**, 174/174 passed, 0 failed, 0 skipped, 0 expected failures. Both `Build42Tests`, the queue test, `testQueuedTransferCanBeRemovedAndReportsCancellation` and the SMB benchmark pass. `testPhotoFoldersViewerSwipeInfoSendAndArchives` passed end to end for the first time since Build 40: it scrolled pane B to Others, paged left and right in the viewer, and the left-edge swipe closed the viewer back to App files. The folder picker test and `testSystemFilesPickerDeliversSingleFile` (delivered, no expected failure) passed too.
- PR run [48317589326](https://github.com/amine-builds/Newexplorer/actions/runs/48317589326): **success**, 173 passed, 1 non-blocking failure: the Photos test at line 257 — Photos ▸ Others kept its loading spinner for 45 s (Pictures showed no rows either), the known simulator Photos hang behind its non-blocking status. It did not reach the swipe steps.
- Companion: 28/28 Rust tests on macOS and Windows in both runs (and on Linux locally); Windows build passed.
- Package: `NewExplorer-v1.0.42-unsigned.ipa` 19,177,819 bytes, SHA-256 `f934b7d5…4d75` matches `SHA256.txt`; version 1.0.42 / 42, display name NewExplorer; `newexplorer-companion.exe` inside is identical to the Windows artifact (1,134,080 bytes, SHA-256 `1a1ed51f…70e9`, marker `NewExplorerCompanion/1.0.42`).
- Photos UI test: still non-blocking (it hung in one of the two runs). Make it blocking only after it passes in several consecutive runs.

Residual risks (not changed):
- WebView2 keeps its user data next to `newexplorer-companion.exe`; from a read-only folder the window shows the WebView2 error dialog instead of the dashboard.
- The iPhone's PC-transfer bar orders snapshots by `started`, which mixes the PC clock (Save to PC) and the iPhone clock (PC uploads); with clock skew the bar can keep showing the previous job for a few seconds (until it expires).
- The left-edge swipe takes over drags that start in the first ~20 pt (as the system back swipe does): to pan a zoomed photo or turn a 3D model from there, start further in.

Next checks on the iPhone 17 Pro Max (iOS 27.2.1, KravaSigner): open a photo, a PDF (Quick Look), a text file, a video and a 3D model; swipe in from the left edge → back in the same folder; swipe from the middle → next/previous file; pinch-zoom a photo and pan it; turn the 3D model. Then the Build 42 transfer checks above.

### Build 41 (1.0.41) · fixes and approved enhancements (`dev/build41`, from `dev/build40-ui`)

Approved by Amine ("Go, NewExplorer, include #5"). All nine items are implemented; CI and device checks are below.

Decisions:
- BGContinuedProcessingTask is created by name (`NSClassFromString` + `alloc`/`initWithIdentifier:title:subtitle:` IMPs) because CI builds with Xcode 16.4 / iOS 18.5 SDK; moving CI to Xcode 26 would also bring the Liquid Glass look, which wasn't approved. Requests are made only when Info.plist permits `<bundle ID>.transfer.*` (a re-signed IPA with another bundle ID just loses the system banner); every iOS version also gets a `beginBackgroundTask` grace period.
- Wrong PINs are counted as *different* wrong values (a stale client repeating one old PIN counts once), so the dashboard's in-flight requests after a manual "new PIN" can't trigger a second change.
- WebDAV over USB: besides Basic sign-in, the iPhone writes its links under `/iphone/dav/` when the Companion sends `X-NX-DAV-Base: /iphone`; without that, WebDAV apps lose their way after the first listing.
- G-code: one parser fed line by line (`GCodeParser`); files over 10 MB and plate G-code inside `.gcode.3mf` are streamed (cut only at CR/LF bytes). The preview keeps up to 2,000,000 moves (was 250,000) so whole multi-hour prints fit; the Code tab shows the first 2 MB of a file over 10 MB. Bambu header lines (BambuStudio, total estimated time, total layer number, total filament length/weight) are read.
- `.3mf` thumbnails use the slicer's picture (`Metadata/plate_1.png`, `thumbnail.png`, `plate_1_small.png`, other `plate_N.png`, MakerWorld `Auxiliaries/.thumbnails`) at any size; `pick_N.png`/`top_N.png` are never used; the mesh fallback keeps the 30 MB limit.
- The IPA carries the CI-built Windows Companion (`newexplorer-companion.exe` at the app root); `package_ipa.py` checks PE x64, the `NewExplorerCompanion/<app version>` marker and `SHA256.txt`. The phone offers the update only over USB and only when the PC's version is older; the PC re-checks everything.
- Visible name "NewExplorer" (display name, alerts, speed reports, README); keychain services, queue labels, targets, scheme and module keep "Newexplorer" so saved passwords and builds keep working.

Evidence (simulator, package validation; no device results yet):
- Companion: 28 Rust tests pass on Linux, macOS and Windows CI (`RUSTFLAGS="-D warnings"`). The first CI runs failed one test on macOS/Windows (shared root compared with a non-canonical temp path); fixed in `916749e`.
- iPhone simulator (iOS 26.2, iPhone 17 Pro, Xcode 16.4): run 48190005553 attempt 3 on `2003549` — 169 passed, 1 expected failure (`testSystemFilesPickerDeliversSingleFile`, known simulator picker drop), 1 known non-blocking failure (`testPhotoFoldersViewerSwipeInfoSendAndArchives`, also failing in Build 40). All 9 `Build41Tests` pass (USB PIN rules, background task state, continued-processing request created by name on iOS 26.2, PC thumbnail gate, sliced 3MF, streamed and >10 MB G-code, Companion checks, live update over loopback).
- `testFolderPickerReturnsExternalDownloadsToPaneBAndReopensAfterRelaunch` failed in attempts 1–2 (system picker kept "Open" without delivering the On My iPhone root). On a temporary branch it passed 13 of 13 times: alone, after the transfer tests, after all Build 41 tests, after the whole unit suite, in two full UI-suite runs, and with the old display name or without the new Info.plist keys. Attempt 3 passed it as well. Treated as a simulator flake; recheck if it comes back. The temporary branch `tmp/b41-picker-check` could not be deleted from this environment (the proxy refuses branch deletion); delete it on GitHub.
- Package: `NewExplorer-v1.0.41-unsigned.ipa` (18,939,994 bytes, SHA-256 matches `SHA256.txt`): version 1.0.41 / 41, display name NewExplorer, bundle ID from `BUNDLE_ID`, `BGTaskSchedulerPermittedIdentifiers` = `<bundle ID>.transfer.*`, `UIBackgroundModes` = processing, `newexplorer-companion.exe` inside identical to the Windows artifact (694,272 bytes, PE x64, marker `NewExplorerCompanion/1.0.41`).

Open issues / next checks (iPhone 17 Pro Max, iOS 27.2.1, KravaSigner):
1. Install the 1.0.41 IPA; replace the PC Companion by hand one last time with the 1.0.41 artifact.
2. USB: wrong PIN 10 different times in the dashboard → new PIN + orange notice; WinSCP/rclone WebDAV at `http://127.0.0.1:8089/iphone/dav/` with the PIN as password lists and opens folders.
3. Dashboard: "Share over Wi-Fi" off → phone can't reach the PC over Wi-Fi, USB still works.
4. Start a big copy, go to the Home Screen: the system progress shows and the copy finishes; Stop there cancels it.
5. Companion folder with photos/videos/PDFs on the PC: thumbnails appear.
6. Bambu `.3mf` and `.gcode.3mf` thumbnails; open a multi-plate `.gcode.3mf`, switch plates; open a G-code file over 10 MB.
7. Later Companion update: with a newer IPA, USB Cable Mode → Update PC Companion.

### Build 40 (1.0.40) · Seaglass and Silverline (`dev/build40-ui`, Draft [PR #37](https://github.com/amine-builds/Newexplorer/pull/37))

Approved visual update on `dev/build40-ui` from Build 39 `59bb797`. Preserves pane identity, action handlers, transfer status, USB pairing, tray entry points and browser element IDs.

- **Visual & chrome changes (`2577615`, `App/Seaglass.swift`, `App/Browser.swift`, `App/AddressBar.swift`, `App/TransferCenter.swift`, `Companion/src/web_ui.html`)**:
  - **iPhone Seaglass workspace**: Added adaptive `Seaglass` palette (`accent`, `canvas`, `panel` supporting light + charcoal/champagne dark mode) and `.seaglassSurface()` modifier (`.regularMaterial` falling back to opaque `Seaglass.panel` when Reduce Transparency is enabled), frosted top toolbar with `44×44` hit targets (`.contentShape(Rectangle())` added in `faad68e`) and `TransferBar` strip, capsule `PaneTabs`, tinted pane header pill with pane label, and continuous 16 pt rounded pane panels.
  - **Windows Silverline companion dashboard**: Updated `Companion/src/web_ui.html` with adaptive light/dark palette (`--on-accent`, `#1559aa` light / `#e2c999` dark champagne), `<nav class="tabs">` with inline SVG icons, 218 px sidebar layout on wide displays (`@media (min-width: 1000px)`), and compact stacked narrow layout (`@media (max-width: 600px)`), preserving all existing DOM IDs and event bindings.
  - Synced `1.0.40` / build `40` across `Scripts/generate_project.py`, `Newexplorer.xcodeproj/project.pbxproj`, `Scripts/package_ipa.py`, `.github/workflows/simulator.yml` (`Newexplorer-v1.0.40-unsigned` and `newexplorer-companion-v1.0.40-windows-x86_64`), `App/USBBridge.swift`, `Companion/Cargo.{toml,lock}`, `Companion/src/main.rs`, and `README.md`.
- **Simulator failure triage & fixes (`faad68e`, `96f7856`, `1b0c585`, `dcabee5`)**:
  - Initial Build 40 CI run (`48056282034` on `2577615`) failed in `LocationChoiceTests/testWorkspaceChromeKeepsBothPaneActionsReachable()` because `app.launchArguments += ["-tabMode", "NO", "-activeTab", "0"]` pinned those keys in Foundation's read-only `NSArgumentDomain`, masking every `@AppStorage("tabMode")` and `@AppStorage("activeTab")` write during the test (`faad68e` removed those launch arguments, normalized initial split-pane state with `defer` teardown restore, and added hittability waits).
  - Unblocking tab switching exposed a real iOS 26 SwiftUI tab-mode hit-testing bug in `ExplorerView` (`App/Browser.swift`): keeping inactive tabs in the same `ZStack` coordinates with `.opacity(0)` / `.allowsHitTesting(false)` / `.accessibilityHidden(true)` left overlapping accessibility elements on screen, and transitioning `.opacity(0 → 1)` / `.allowsHitTesting(false → true)` / `.accessibilityHidden(true → false)` caused iOS 26 SwiftUI to re-wrap the three bare-icon header buttons (`select-mode-*`, `nav-back-*`, `arrow.up`) around orphaned child `Image` accessibility nodes (`parentAccessibilityElement = nil`), making `isHittable` return `false` on the active tab (verified via `SimulatorTests.xcresult` binary element snapshots and screen recording).
  - Fixed via `ExplorerView.tabPane(_:label:visible:hiddenOffset:)` (`dcabee5`), isolating inactive panes purely by translating them off-screen (`offset(x: max(geo.size.width, 1000) + 100)`) inside a `.clipped()` `ZStack` — preserving SwiftUI pane identity, folder state, and scroll position without opacity/hit-test/accessibility state transitions. Strengthened `testWorkspaceChromeKeepsBothPaneActionsReachable()` to assert both that active-tab controls are hittable and inactive-tab controls are non-hittable across Tab 1, Tab 0, and split-pane return.
- **Host Rust Companion tests (`RUSTFLAGS="-D warnings"`, source `dcabee5`)**:
  - Linux VM: **17/17 PASS** (`0` warnings, `0.16 s`).
  - macOS-15 ([branch run 48077308528](https://github.com/amine-builds/Newexplorer/actions/runs/48077308528) & [PR #37 run 48077326671](https://github.com/amine-builds/Newexplorer/actions/runs/48077326671)): **17/17 PASS** (`0` warnings, `0.30 s` / `0.39 s`).
  - Windows (`windows-latest`, branch run `48077308528` & PR #37 run `48077326671`): **17/17 PASS** (`0` warnings, `0.15 s` / `0.22 s`), compiled standalone `newexplorer-companion.exe` with `-D warnings`.
- **Simulator results (source `dcabee5`, zero compiler warnings in Build 40 touched Swift/Rust files)**:
  - [Branch run 48077308528](https://github.com/amine-builds/Newexplorer/actions/runs/48077308528): **PASS** (`25m 12s`) across **162** tests (`157/157` unit PASS, `3` UI PASS including `testWorkspaceChromeKeepsBothPaneActionsReachable()` in `13.53 s`, `1` expected failure `testSystemFilesPickerDeliversSingleFile()`, `0` skipped, `0` unexpected/blocking failures; non-blocking known simulator Photos indexing warning on `LocationChoiceTests/testPhotoFoldersViewerSwipeInfoSendAndArchives()`).
  - [Draft PR #37 run 48077326671](https://github.com/amine-builds/Newexplorer/actions/runs/48077326671) ([Draft PR #37](https://github.com/amine-builds/Newexplorer/pull/37), stacked `dev/build40-ui` → `dev/build38`): **PASS** (`26m 33s`), `companion-windows` **PASS** (`17/17`), `tests` **PASS** (same non-blocking known simulator Photos warning on `testPhotoFoldersViewerSwipeInfoSendAndArchives()`).
- **Package validation (independently downloaded & verified from branch run `48077308528`, source `dcabee5`)**:
  - **iOS unsigned IPA** — Artifact [`Newexplorer-v1.0.40-unsigned`](https://github.com/amine-builds/Newexplorer/actions/runs/48077308528/artifacts/16178190615) (ID `16178190615`): `Newexplorer-v1.0.40-unsigned.ipa`, **`18,549,400` bytes**, SHA-256 `358bc86afa1004dfde8e793e413a0b418f007a0726f36cd264bf6245b5b9f67a`.
    - Verified: ZIP integrity OK (`37` entries, zero `_CodeSignature`), `SHA256.txt` match OK, `CFBundleShortVersionString = 1.0.40`, `CFBundleVersion = 40`, custom `BUNDLE_ID` secret embedded, `UIFileSharingEnabled = true`, `LSSupportsOpeningDocumentsInPlace = true`, `NSAllowsLocalNetworking = true`, all 3 permission usage descriptions present, `Assets.car` and `ThirdPartyNotices.txt` present, embedded frameworks `['AMSMB2.framework']` only (`1,088,240` bytes arm64 Mach-O), and main arm64 Mach-O binary (`57,587,096` bytes) contains all verified Build 40 + Build 39/38/37/36 markers (`Seaglass`, `seaglassSurface`, `SeaglassSurface`, `Show one pane with tabs`, `tabPane`, `NewExplorer`, `readPOSIXChunk`, `runChunkWithRetry`, `USBBridgeService`, `USBModeSheet`, `USBReverseTunnel`, `WebDAVSession`, `X-NewExplorer-Companion`, `nx_smb_client_new`, `smb2 0.43.4`).
  - **Windows portable Zero-CLI Companion** — Artifact [`newexplorer-companion-v1.0.40-windows-x86_64`](https://github.com/amine-builds/Newexplorer/actions/runs/48077308528/artifacts/16173504315) (ID `16173504315`): `newexplorer-companion.exe`, **`571,904` bytes**, SHA-256 `a09ffc7d7fcaafa4aa8e41465777b9e40be295027e036a6914eaae08a63a3f7e`.
    - Verified: `SHA256.txt` match OK, valid PE32+ x86_64 header (`MZ` / `PE\0\0` / machine `0x8664` / optional magic `0x020B`), and all 15 verified markers (`1.0.40`, `NewExplorerCompanion/1.0.40`, `Companion views`, `--on-accent`, `#1559aa`, `#e2c999`, `grid-template-columns: 218px`, `Shell_NotifyIconW`, `NX-REV 1`, `/_nx_ui/save-from-iphone`, `/_nx_ui/download-zip`, `X-NewExplorer-Companion`, `/_nx/v1/`, `BCryptGenRandom`, `Upload file handle is closed.`).
- **Open issues**:
  - Before merging PR #34–#37 to `main`, revert the `.github/workflows/simulator.yml` artifact `if:` gate back to `github.ref == 'refs/heads/main'` only.
  - The Build 39 physical retest (3.02 GB transfer both directions + cancellation) remains outstanding and can be verified directly on Build 40 (which includes all Build 39 fixes).
#### Physical-device results for Build 40

Amine confirmed both Photos checks on 8 December 2026 using NewExplorer 1.0.40 on his iPhone 17 Pro Max running iOS 27.2.1.

| Check | Result | Evidence |
| --- | --- | --- |
| Browse Photos → Others in Pane B | **PASS** | Amine’s device screenshot shows multiple photo filenames and thumbnails loaded in split view. |
| View, swipe and send a photo to Pane A | **PASS** | Amine confirmed he could open a photo, swipe to the next one, use **Send to Pane A**, and open the local copy in Pane A. |

The iOS 26.2 simulator run timed out waiting for a second photo in Others before reaching the viewer and send steps. The physical-device passes cover the two checks above. Archive operations and VoiceOver focus on inactive tabs are outside these results.

- **Remaining physical-device checks**
  - Use the matching Windows companion 1.0.40 (artifact ID `16173504315`) for the USB checks.
  - Verify Seaglass iPhone UI in portrait, landscape, split-pane ↔ tab switching (preserving folder & scroll position), large Dynamic Type text, light/dark mode, and Reduce Transparency; verify Silverline Windows Companion dashboard in wide sidebar and narrow layouts in light/dark mode.
  - Verify USB pairing, folder picking, the multi-GB (`3.02 GB`) transfer in both directions (confirming it passes the Build 38 `2 GB / 66%` mark cleanly with matching SHA-256), and mid-transfer cancellation preserving destination files with zero `.NX-` leftovers. Keep Draft PR #37 in draft until owner approval.

### Build 39 (1.0.39) · Bidirectional Wired USB-C Mode, Zero-CLI Windows Companion & >2 GB Transfer Fix (`dev/build38`)

Owner approved both USB directions with zero-CLI Windows UX initially as `1.0.38` (build `38`) on `dev/build38` (stacked cleanly on `dev/build37`, keeping PR #34 and PR #35 untouched in draft), tested `1.0.38` on physical hardware, reported the >2 GB upload stall, and requested bumping the fix release cleanly to **`1.0.39` (build `39`)** for both the iOS IPA and Windows `.exe` (`621d39f`).

- **iOS Bidirectional USB Bridge (`App/USBBridge.swift`, `App/Browser.swift`)**:
  - **Direction 1 — iPhone USB HTTP / Photos / Files / WebDAV Server (`USBHTTPServer`, `127.0.0.1:27889`)**: strictly loopback-only (`INADDR_LOOPBACK`, `SO_NOSIGPIPE`, `TCP_NODELAY`, unreachable from Wi-Fi), unauthenticated minimal `/_nx_usb/ping`, constant-time 6-digit CSPRNG pairing PIN enforcement on all user routes (`X-NX-Pin` / Bearer / query), full Photos API (`/_nx_usb/photos/{albums,items,thumb,download}` reusing `PhotosAccess` for All/Pictures/Videos/Screenshots/Others + custom albums, HEIC → JPEG conversion, and HTTP `Range` streaming for video scrubbing), full Files API (`/_nx_usb/files/{list,search,download,upload,mkdir,rename,item}` with root jailing, streaming staged `.NX-usb-` uploads with atomic backup+rollback, `overwrite=0` preservation, and APFS case-only renames across App files, On My iPhone, iCloud Drive, and open Pane A/B folders), plus standard RFC 4918 WebDAV at `/dav/<root>/...`.
  - **Direction 2 — Pooled Reverse USB Tunnel (`USBReverseTunnel`, `127.0.0.1:27890` → local loopback proxy)**: accepts standby USB connections from Windows Companion (`NX-REV 1 <hostname_b64> <token>\r\n`), automatically displays the PC name in `USBModeSheet` with zero URL/token typing, wakes idle reverse channels with a `0x01` trigger byte, and splices raw TCP bytes bidirectionally so `USBBridgeService.makeUSBWebDAVSession()` runs the full 4-stream parallel Fast Companion engine over USB-C even with Wi-Fi off.
  - **UI & Lifecycle (`USBBridgeService`, `USBSettings`, `USBModeSheet`, `App/Browser.swift`)**: accessible from the top bar USB Cable button (`usb-mode-button`) and **Location menu → Connect via USB Cable**, persists while panes browse, keeps the screen awake automatically via `ScreenWakeLock`, and lets users toggle shared iPhone locations or regenerate the 6-digit PIN anytime.
- **Zero-CLI Windows Companion (`Companion/Cargo.toml` `1.0.39`, `Companion/src/{usbmux,config,windows_tray,usb_bridge,main}.rs`, `Companion/src/web_ui.html`, `Companion/src/server.rs`)**:
  - Still **zero external crate dependencies** (pure Rust `std` + Win32 FFI).
  - Double-clicking `newexplorer-companion.exe` detaches any owned console window (`FreeConsole`), checks single-instance health on `127.0.0.1:8089`, installs a native Windows System Tray icon (`Shell_NotifyIconW`) with **Open NewExplorer**, **Start automatically with Windows** (`HKCU\Software\Microsoft\Windows\CurrentVersion\Run\NewExplorerCompanion`, no admin required), and **Quit**, and auto-opens the offline embedded Web Dashboard (`http://127.0.0.1:8089`).
  - Native pure-Rust `usbmuxd` client (`127.0.0.1:27015` on Windows, `/var/run/usbmuxd` on macOS/Linux) with `htons` network-byte-order port framing, XML plist USB device filtering (with `ClientVersionString` auto-bound to `CARGO_PKG_VERSION`), 6-worker reverse tunnel pool, hot-reloadable shared PC folder (`Arc<RwLock<PathBuf>>`) configurable via the in-browser Windows drive/folder picker, streaming `/api/iphone/*` & `/iphone/dav/*` proxy, direct USB-to-PC saving (`/_nx_ui/save-from-iphone` with staged writes & non-overwriting auto-rename), and streaming PKZIP Store-ZIP download (`/_nx_ui/download-zip`, constant RAM).
- **Regression coverage & CI (`Tests/Build38Tests.swift`, `Tests/Build37Tests.swift`, `App/WebDAVBackend.swift`, `Scripts/generate_project.py`, `Scripts/package_ipa.py`, `.github/workflows/simulator.yml`, `README.md`)**:
  - 17 Rust Companion host tests (`11` existing + `4` USB bridge/usbmux/config tests + `2` >2 GB fix tests covering single-handle idempotent chunk retry & commit, 32-request keep-alive connection rotation over both direct TCP and spliced reverse USB tunnel, and >4 GiB 64-bit byte-range/JSON offsets).
  - 4 Swift tests in `Tests/Build38Tests.swift` covering `USBSettings` & PIN generation, Direction 1 loopback HTTP/PIN/2 MiB streaming upload/Range/overwrite-preservation/search/case-rename/WebDAV/path-jail, Direction 2 live 4-stream parallel Reverse USB Tunnel transfer (5 MiB) & benchmark against the real loopback `newexplorer-companion` binary plus post-disconnect `WebDAVSession` safety, and `testChunkedUploadAndRangeDownloadRecoverFromTransientHTTP500AndConnectionDrops()` exercising `WebDAVSession.readPOSIXChunk`, retry policy classification, and live fault injection (HTTP 500 `os error 10060`, abrupt socket drop, keep-alive rotation every 2 requests, HTTP 503, truncated 206 byte range, and non-double-counted `TransferMeter` progress).
  - Concurrency & teardown hardening (`bcdca9e`, `ff5dde0`, `c40584b`): moved all blocking POSIX socket accept/recv/send/splice loops in `App/USBBridge.swift` and `Tests/Build38Tests.swift` onto dedicated OS threads (`Thread.detachNewThread`) with non-blocking `poll()+accept()`, active-FD shutdown on `stop()`, graceful TCP half-close (`SHUT_WR` + brief drain), `Expect: 100-continue` support for large `PUT` uploads, generation-guarded `@MainActor` callbacks, and detached splice handoff in both `Companion/src/usb_bridge.rs` (`SpliceGuard`) and `SimulatedCompanionReversePool`; synchronized the web UI Select-All checkbox in `Companion/src/web_ui.html`; and guarded `WebDAVSession.disconnect()` and all `URLSession` task creation atomically under `sessionLock` in `App/WebDAVBackend.swift` (plus awaited folder cleanup before `disconnect()` in `Tests/Build37Tests.swift`).
  - **>2 GB USB/Companion transfer stall fix (`42692d0`, bumped to `1.0.39` build `39` in `621d39f`)**:
    - **Physical device report (first Build 38 `c40584b` test on iPhone 17 Pro Max, `iOS 27.2.1`, KravaSigner + Windows `MSI (USB)`)**: Direction 1 & 2 worked cleanly for normal files, but uploading a `3.02 GB` `.nsp` from `On My iPhone / Downloads` → `MSI (USB)` started at `30.90 MB/s`, stalled at exactly **`2 GB of 3.02 GB · 66%`** (`Waiting for data…`), and failed 60 s later with **`HTTP 500: A connection attempt failed because the connected party did not properly respond after a period of time, or established connection failed because connected host has failed to respond. (os error 10060)`** (Winsock `WSAETIMEDOUT` in `Companion/src/server.rs` `stream_request_body`).
    - **Fixes shipped in `42692d0` / `621d39f`**:
      1. **Eliminated ~2 GB iOS autorelease memory accumulation (`App/WebDAVBackend.swift`, `App/Transfer.swift`)**: replaced Objective-C `FileHandle.read(upToCount:)` in `uploadChunkedParallel` (which leaked ~4 MiB autoreleased `NSData` per chunk on Swift cooperative threads — hitting ~2.00 GB dirty RAM around chunk #477) with pure-POSIX `Darwin.open` + `WebDAVSession.readPOSIXChunk(fd:maxBytes:)` (`Darwin.malloc` + `Darwin.read` + `Data(bytesNoCopy:count:deallocator:.free)`), waited for an in-flight worker slot *before* reading the next chunk so peak RAM stays `<= maxStreams * chunkSize` (~16 MiB even on 50 GB uploads), switched chunk uploads to `urlSession.uploadTask(with:from:)` wrapped in `autoreleasepool` (`sendUploadChunk`), replaced `FileHandle` in `StreamingDownloadState` with a pure-POSIX `Int32` fd, and raised `URLSession` / `commit` / `remoteSHA256` timeouts (`60s` request / `86400s` resource / `600s` multi-GB SHA-256 commit & stat).
      2. **Idempotent per-chunk retry (`App/WebDAVBackend.swift`)**: added `runChunkWithRetry` (4 attempts, `35s` per-chunk timeout, `0.25s / 0.75s / 1.5s` backoff) on both `uploadChunkedParallel` and `downloadParallel`, retrying transient `URLError`s, POSIX resets/timeouts, HTTP `408/500/502/503/504`, and truncated `206` byte ranges without double-counting `TransferMeter` progress and without retrying cancellation, certificate challenges, or non-transient 4xx errors.
      3. **Single-handle staged uploads on Windows (`Companion/src/fs_ops.rs`)**: refactored `UploadSession` to hold one open `File` handle (`file: Mutex<Option<File>>`), locking only around short disk `seek`+`write_all` slices (never during socket reads) and closing/flushing under exclusive `io_gate.write()` before commit/abort/drop, eliminating 750+ Windows `CreateFile`/`CloseHandle` + Defender scan cycles per 3 GB file while refreshing `last_activity` per chunk.
      4. **Periodic HTTP/1.1 keep-alive rotation & clean half-close (`Companion/src/{server,protocol,usb_bridge,usbmux}.rs`, `App/USBBridge.swift`)**: rotated keep-alive connections every `32` requests or `128 MiB` (`Connection: close`), raised Companion request timeout to `90s` and active USB splice timeouts to `300s` (`ACTIVE_SPLICES` cap `64`, cleared standby timeout on iOS `idlePool`, `popReverseConnection` wait `8s`, 2-strike `usb_watcher_loop` ping debounce), and switched clean EOF shutdown in both `splice_usb_and_tcp` (`UsbStream::shutdown_write()`) and `LoopbackSocket.spliceBidirectional` to TCP half-close (`SHUT_WR`) vs `SHUT_RDWR` on hard errors so rotated responses never race with `RST`.
  - Synced `1.0.39` / build `39` across `Companion/Cargo.toml`, `Companion/Cargo.lock`, `Companion/src/{main,usbmux,usb_bridge}.rs`, `App/USBBridge.swift`, `Tests/Build38Tests.swift`, `Scripts/generate_project.py`, `Newexplorer.xcodeproj/project.pbxproj`, `Scripts/package_ipa.py`, `.github/workflows/simulator.yml` (`Newexplorer-v1.0.39-unsigned` and `newexplorer-companion-v1.0.39-windows-x86_64`), `README.md`, and `HANDOVER.md`.
- **Host Rust Companion tests (`RUSTFLAGS="-D warnings"`, source `621d39f`)**:
  - Linux VM: **17/17 PASS**, `cargo check --release` **PASS** (`0` warnings, `0.17 s`).
  - macOS-15 ([branch run 48012874577](https://github.com/amine-builds/Newexplorer/actions/runs/48012874577)): **17/17 PASS** (`0` warnings, `0.26 s`), built release binary and ran live loopback fixture for `Build37Tests` & `Build38Tests`.
  - Windows (`windows-latest`, [branch run 48012874577](https://github.com/amine-builds/Newexplorer/actions/runs/48012874577) & [PR #36 run 48012882083](https://github.com/amine-builds/Newexplorer/actions/runs/48012882083)): **17/17 PASS** (`0` warnings, `0.21 s`), compiled standalone `newexplorer-companion.exe` with `-D warnings`.
- **Simulator results (source `621d39f`, zero compiler warnings in touched Swift/Rust files)**:
  - [Branch run 48012874577](https://github.com/amine-builds/Newexplorer/actions/runs/48012874577): **PASS** across all **161** unit + UI tests in 15m18s (`157/157` unit including all `4` `Build38Tests`, all `5` `Build37Tests`, and all `4` `Build36Tests` + `4/4` UI, `0` skipped, `0` failures, `0` simulator failure warnings, `0` compiler warnings in `WebDAVBackend.swift`, `USBBridge.swift`, `Transfer.swift`, `Build38Tests.swift`, or `Companion/`).
  - [Draft PR #36 run 48012882083](https://github.com/amine-builds/Newexplorer/actions/runs/48012882083) ([Draft PR #36](https://github.com/amine-builds/Newexplorer/pull/36), stacked `dev/build38` → `dev/build37`): `companion-windows` **PASS** (`17/17`); macOS `tests` completing on identical commit `621d39f` (and prior commit `42692d0` passed both push `48001519606` and PR #36 `48001529021`).
- **Package validation (independently downloaded & verified from branch run `48012874577`, source `621d39f`)**:
  - **iOS unsigned IPA** — Artifact [`Newexplorer-v1.0.39-unsigned`](https://github.com/amine-builds/Newexplorer/actions/runs/48012874577/artifacts/16145574919) (ID `16145574919`): `Newexplorer-v1.0.39-unsigned.ipa`, **`18,526,541` bytes**, SHA-256 `8566ddb5a4294755ffe21e6a8b68ad46e7b79259f66c733e79478d962a3106aa`.
    - Verified: ZIP integrity OK (`37` entries, zero `_CodeSignature`), `SHA256.txt` match OK, `CFBundleShortVersionString = 1.0.39`, `CFBundleVersion = 39`, custom `BUNDLE_ID` secret embedded, `UIFileSharingEnabled = true`, `LSSupportsOpeningDocumentsInPlace = true`, `NSAllowsLocalNetworking = true`, all 3 permission usage descriptions present, `Assets.car` and `ThirdPartyNotices.txt` present, embedded frameworks `['AMSMB2.framework']` only (`1,088,240` bytes arm64), and main arm64 Mach-O binary (`57,416,600` bytes) contains all 16 verified non-inlined Build 39 / 38 / 37 / 36 markers (`readPOSIXChunk`, `shouldRetryChunkError`, `runChunkWithRetry`, `sendUploadChunk`, `USBBridgeService`, `USBModeSheet`, `USBReverseTunnel`, `USBHTTPServer`, `/_nx_usb/photos/albums`, `/_nx_usb/files/list`, `Connect via USB Cable`, `Wired USB-C Status`, `WebDAVSession`, `X-NewExplorer-Companion`, `nx_smb_client_new`, `smb2 0.43.4`).
  - **Windows portable Zero-CLI Companion** — Artifact [`newexplorer-companion-v1.0.39-windows-x86_64`](https://github.com/amine-builds/Newexplorer/actions/runs/48012874577/artifacts/16146121694) (ID `16146121694`): `newexplorer-companion.exe`, **`569,344` bytes** (~556 KB standalone, zero external dependencies), SHA-256 `5f2dbf394a7b97d8df716fe9e4735d05dc1a45f33c3dae0c125d6e312ff60259`.
    - Verified: `SHA256.txt` match OK, valid PE32+ x86_64 header (`MZ` / `PE\0\0` / machine `0x8664` / optional magic `0x020B`), and all 13 verified markers (`1.0.39`, `NewExplorerCompanion/1.0.39`, `ListDevices`, `NewExplorerCompanion`, `Shell_NotifyIconW`, `NX-REV 1`, `/_nx_ui/save-from-iphone`, `/_nx_ui/download-zip`, `X-NewExplorer-Companion`, `/_nx/v1/`, `BCryptGenRandom`, `NewExplorer Companion`, `Upload file handle is closed.`).
- **Open issues**:
  - Before merging PR #34 / PR #35 / PR #36 to `main`, revert the `.github/workflows/simulator.yml` artifact `if:` gate back to `github.ref == 'refs/heads/main'` only.
- **Physical device check (next step — retest >2 GB transfers on `1.0.39`)**:
  - Update **both** sides from run [`48012874577`](https://github.com/amine-builds/Newexplorer/actions/runs/48012874577): re-sign & install `Newexplorer-v1.0.39-unsigned.ipa` (ID `16145574919`) via KravaSigner on iPhone 17 Pro Max (`iOS 27.2.1`) **and** quit the previous `1.0.38` tray icon on Windows and replace `newexplorer-companion.exe` with `1.0.39` (ID `16146121694`).
  - Re-test the exact `3.02 GB` `.nsp` upload from `On My iPhone / Downloads` → `MSI (USB)` (verify it passes the `2 GB / 66%` mark smoothly, completes SHA-256 commit cleanly, and matches the source SHA-256 in **ⓘ Info**).
  - Also test downloading a >2 GB file back from `MSI (USB)` → `On My iPhone` and cancelling mid-transfer (confirming zero `.NX-up-` leftovers on Windows and any existing destination file preserved).
  - Keep Draft PRs #34, #35, and #36 in draft until owner approval.

### Build 37 (0.20.37) · Hybrid WebDAV + Portable Fast Companion (Milestone 3 / Option C, `dev/build37`)

Amine's results on his iPhone and PC for this build aren't recorded here; only CI results are.

Owner requested starting Milestone 3 (`"Start milestone 3"`), implemented as **`0.20.37` (build `37`)** on `dev/build37` stacked cleanly on `dev/build36` (so the build includes both Milestone 2 pure-Rust SMB2/3 and Milestone 3 Hybrid WebDAV + Fast Companion while keeping PR #34 untouched in draft).

- **Portable zero-dependency Rust Companion (`Companion/Cargo.toml`, `Companion/src/{crypto,protocol,fs_ops,server,main}.rs`)**:
  - Standalone zero-external-dependency Rust HTTP/1.1 server (~534 KB stripped release binary on Linux, compiled in CI for Linux, macOS, and Windows `newexplorer-companion.exe` with zero runtime DLLs).
  - Full RFC 4918 WebDAV (`OPTIONS`, `PROPFIND` Depth 0/1, `GET`/`HEAD` with `206 Partial Content` & `416`, atomic staged `PUT`, `MKCOL`, `DELETE`, `MOVE` with APFS/NTFS case-preserving two-phase rename, `COPY`) plus Fast Companion extensions (`X-NewExplorer-Companion: 1`, `GET /_nx/v1/{caps,list,stat,measure,search}`, `POST /_nx/v1/upload/init`, parallel `PUT /_nx/v1/upload/<id>?offset=…`, `POST /_nx/v1/upload/<id>/commit` with SHA-256 verification, `DELETE /_nx/v1/upload/<id>` abort cleanup).
  - Security & durability: strict root-jailed path resolution blocking `..`, symlinks/junctions escaping `--root`, control characters, and Windows `:` characters; mandatory authentication by default (auto-generated random Bearer token or HTTP Basic; `--allow-anonymous` opt-in); Windows-safe `UploadManager` opening/closing handles per chunk under `RwLock` so zero handles remain open at rename/abort time; `--disable-fast-extensions` pure-WebDAV mode and `--ready-file` CI readiness hook.
- **First-class WebDAV & Companion pane in NewExplorer (`App/WebDAVBackend.swift`, `App/Info.plist`, `App/PaneSpot.swift`, `App/Locations.swift`, `App/AddressBar.swift`, `App/FileActions.swift`, `App/DeepSearch.swift`, `App/Info.swift`, `App/Viewer.swift`, `App/Transfer.swift`, `App/Browser.swift`)**:
  - Added `Location.webdav(WebDAVSession, String)` wired across navigation, breadcrumbs, state restoration, `FileActions`, `DeepSearch`, `Info` (including instant Companion server-computed SHA-256), `Viewer` (including remote text file edit-and-save-back), `Transfer` (same-server instant `MOVE`, conflict resolution, atomic staging), `SavedWebDAVServers` (Keychain `"Newexplorer.WebDAV"`), `WebDAVDiscovery` (Bonjour `_newexplorer._tcp`, `_webdav._tcp`, `_webdavs._tcp`), `NSAllowsLocalNetworking = true` in `App/Info.plist`, and strict TOFU SHA-256 certificate pinning (`WebDAVCertificateChallenge`) for self-signed HTTPS servers.
  - Added automatic Companion capability detection (`OPTIONS` + `GET /_nx/v1/caps`) unlocking 4-stream parallel `Range` downloads (`Darwin.pwrite`) and 4-stream parallel chunked uploads with streaming SHA-256 commit verification and abort cleanup, alongside native `URLSessionDataDelegate` single-stream Standard WebDAV transfers and a **WebDAV mode** toggle (**Auto (Companion Fast)** / **Standard WebDAV**) in **⚙︎** and **⋯ → WebDAV speed test…** (with **Copy report** and **Raw LAN comparison**).
- **Regression coverage & CI (`Tests/Build37Tests.swift`, `Scripts/generate_project.py`, `Scripts/package_ipa.py`, `.github/workflows/simulator.yml`, `README.md`)**:
  - Added 5 unit + live loopback integration tests in `Tests/Build37Tests.swift` exercising URL normalization, RFC 4918 XML multistatus parsing, settings/report formatting, saved server store, and live end-to-end transfers against loopback `newexplorer-companion` (wrong-token 401, capability auto-detection, 5 MiB 4-stream parallel upload & `pwrite` download, Standard WebDAV 1-stream transfer, overwrite/cancel file preservation, case-only rename, instant `MOVE`, server-side search, measure, server-side SHA-256, and bidirectional benchmarks in both `.auto` and `.standard` modes).
  - Updated `.github/workflows/simulator.yml` to run Companion Rust tests + live loopback fixture on `macos-15`, package `Newexplorer-v0.20.37-unsigned`, and run a parallel `companion-windows` job on `windows-latest` testing and packaging `newexplorer-companion-v0.20.37-windows-x86_64`.
- **Host Rust Companion tests (`RUSTFLAGS="-D warnings" cargo test --manifest-path Companion/Cargo.toml`)**:
  - Linux VM: **11/11 PASS** (`0` warnings, `0.17 s`, stripped release binary `534 KB`).
  - macOS-15 ([branch run 47871526027](https://github.com/amine-builds/Newexplorer/actions/runs/47871526027)): **11/11 PASS** (`0` warnings, `0.07 s`, compiled release binary and ran live loopback fixture for `Build37Tests`).
  - Windows (`windows-latest`, [branch run 47871526027](https://github.com/amine-builds/Newexplorer/actions/runs/47871526027) & [PR #35 run 47871545149](https://github.com/amine-builds/Newexplorer/actions/runs/47871545149)): **11/11 PASS** (`0` warnings, `0.11 s`).
- **Simulator results (source `ab8061f`, zero Build 37 compiler warnings)**:
  - [Branch run 47871526027](https://github.com/amine-builds/Newexplorer/actions/runs/47871526027): **PASS** across all **157** unit + UI tests (`153` unit including all `5` new `Build37Tests` live loopback Companion + Standard WebDAV integration tests + `4` UI, `0` skipped, `0` unexpected failures, `0` simulator failure warnings, `0` compiler warnings in Build 37 Swift/Rust files).
  - [Draft PR #35 run 47871545149](https://github.com/amine-builds/Newexplorer/actions/runs/47871545149) ([Draft PR #35](https://github.com/amine-builds/Newexplorer/pull/35), stacked `dev/build37` → `dev/build36`): `companion-windows` **PASS**; attempt 1 passed all `5` `Build37Tests` (`154/157` pass) and hit a pre-existing `SIGABRT` flake in `SMBTransferTests/testBenchmarkAndReportAverageSpeedThroughMockSMBBackend()` (unrelated `NSLock.lock()/unlock()` across `async` in `Tests/SMBTransferTests.swift:61-163`, which passed cleanly on the identical commit `ab8061f` in branch run `47871526027`); attempt 2 `tests` job was cancelled while queued by the GitHub `macos-15` runner pool.
- **Package validation**:
  - **iOS unsigned IPA** — Artifact [`Newexplorer-v0.20.37-unsigned`](https://github.com/amine-builds/Newexplorer/actions/runs/47871526027/artifacts/16086355118) (ID `16086355118`): `Newexplorer-v0.20.37-unsigned.ipa`, **`18,380,268` bytes**, SHA-256 `1fb0158c25c4e4702f6c83e42b94fc29f755bf39ca81c1c085caddb0d5679ab5`.
    - Downloaded and independently verified: ZIP integrity OK (`37` entries, zero `_CodeSignature`), `SHA256.txt` match OK, `CFBundleShortVersionString = 0.20.37`, `CFBundleVersion = 37`, custom `BUNDLE_ID` secret embedded, `UIFileSharingEnabled = true`, `LSSupportsOpeningDocumentsInPlace = true`, `NSAppTransportSecurity.NSAllowsLocalNetworking = true`, `NSBonjourServices = ['_newexplorer._tcp', '_smb._tcp', '_webdav._tcp', '_webdavs._tcp']`, all 3 permission usage strings present, `Assets.car` and `ThirdPartyNotices.txt` present, embedded frameworks unchanged (`['AMSMB2.framework']` only, `1,088,240` bytes arm64), and main binary (`56,883,128` bytes arm64 Mach-O) contains all 11 verified Build 37 + Build 36 markers (`WebDAVSession`, `WebDAVXMLParser`, `WebDAVConnectionSheet`, `WebDAVSpeedSheet`, `X-NewExplorer-Companion`, `SavedWebDAVServers`, `webdav-companion`, `webdav-standard`, `nx_smb_client_new`, `smb2 0.43.4`, `RustSMB2Backend`).
  - **Windows portable Companion** — Artifact [`newexplorer-companion-v0.20.37-windows-x86_64`](https://github.com/amine-builds/Newexplorer/actions/runs/47871526027/artifacts/16083731459) (ID `16083731459`): `newexplorer-companion.exe`, **`376,832` bytes** (~368 KB standalone, zero external dependencies), SHA-256 `17f13f71af81d09009a38560a87603634001318297e5751b6bfa4d53b8755cc4`.
    - Downloaded and independently verified: `SHA256.txt` match OK, valid PE32+ x86_64 header (`MZ` / `PE\0\0` / machine `0x8664` / optional magic `0x020B`), and Companion markers verified (`X-NewExplorer-Companion`, `/_nx/v1/`, `0.20.37`, `BCryptGenRandom`).
- **Open issues**:
  - Pre-existing `Tests/SMBTransferTests.swift` `MockSMBBackend` uses `NSLock.lock()/unlock()` inside `async` methods (16 Swift 6 concurrency warnings), which can rarely `SIGABRT` on thread hops in loaded CI runners (observed once on PR #35 run `47871545149` attempt 1; passed cleanly on `47871526027`). Worth migrating to `lock.withLock` in a follow-up cleanup.
  - Before merging PR #34 / PR #35 to `main`, revert the `.github/workflows/simulator.yml` artifact `if:` gate back to `github.ref == 'refs/heads/main'` only.
- **Physical device check (next step — pending)**:
  - Install `Newexplorer-v0.20.37-unsigned.ipa` via KravaSigner on iPhone 17 Pro Max (`iOS 27.2.1`) and download `newexplorer-companion.exe` on Windows.
  - Run `.\newexplorer-companion.exe --root <shared-folder>` on Windows, connect from **Location menu → Connect to WebDAV / Companion** (using the displayed LAN URL and pairing token), and confirm **Auto (Companion Fast)** is detected (`bolt.horizontal.circle` icon).
  - Run **⋯ → WebDAV speed test…** (32 MiB and 128 MiB) in both **Auto (Companion Fast)** (4-stream parallel) and **Standard WebDAV** (1-stream) modes alongside **Raw LAN comparison** (`py -3 Scripts/lan_peer.py`), and compare against **SMB speed test…** (**Pipelined (Fast)** vs **Rust (smb2)** vs **Legacy (8 MiB)**) on the same PC and Wi-Fi.
  - Verify browsing, 3D/CAD/DXF/photo/video viewing, remote text edit-and-save-back, subfolder search, folder Info & file **ⓘ Info** server-side SHA-256, large bidirectional copies, mid-transfer Cancel (confirming destination preserved and zero `.NX-` leftovers), and optional standard third-party WebDAV server (plus HTTPS self-signed TOFU pin prompt). Keep both PR #34 and PR #35 in draft until owner approval.

### Build 36 (0.19.36) · Pure-Rust `vdavid/smb2` SMB2/3 engine (Milestone 2 / Option B, `dev/build36`)

Amine's results on his iPhone and PC for this build aren't recorded here; only CI results are.

Owner approved merging Build 35 (`0.18.35`) to `main` and implementing Milestone 2 (Option B) as **`0.19.36` (build `36`)** on `dev/build36`.

- **Pure-Rust SMB2/3 static library (`RustSMB/Cargo.toml`, `RustSMB/include/nx_smb_rust.h`, `RustSMB/src/lib.rs`, `Scripts/build_rust_smb.sh`)**:
  - Wraps `vdavid/smb2` `=0.43.4` (pure Rust, zero C dependencies, MIT OR Apache-2.0) behind a panic-safe C11 FFI static library (`libnx_smb_rust.a`, statically linked into `Newexplorer` so KravaSigner needs no additional `.framework` bundle).
  - Supports SMB 2.0.2–3.1.1 negotiation, AES-CMAC/GMAC/HMAC signing, SMB3 encryption, LZ4 compression, auto-reconnect, share enumeration (`nx_smb_list_shares`), directory listing (`nx_smb_list_dir`, skipping `.`, `..`, and reparse links), file sizing (`nx_smb_file_size`), folder creation (`nx_smb_create_dir`), non-replacing rename/move (`nx_smb_move_item`), safe recursive deletion (`nx_smb_remove_item`, removing reparse links without descending into targets), pipelined downloads (`nx_smb_download_file` via `FileDownload` + `ReadAhead::Adaptive` with optional `max_read_size` cap, partial-file cleanup on error/cancel, and detailed `chunk`/`largest completed`/`returned`/`peak_in_flight`/timing traces), and pipelined uploads (`nx_smb_upload_file` via `FileWriter` with `abort()` on cancel/error and `finish()` auto-flush).
  - Includes 6 host Rust unit tests (`cargo test`) covering address formatting (IPv4/hostname/port/IPv6), `DOMAIN\user` splitting, SMB path normalization, JSON string escaping, `ErrorKind` → POSIX errno mapping, and C FFI lifecycle/error-buffer checks.
- **Swift backend & live engine switching (`App/RustSMBBackend.swift`, `App/SMBBackend.swift`, `App/Locations.swift`, `App/Newexplorer-Bridging-Header.h`)**:
  - Added `SMBEngine.rust` (**Rust (smb2)**) alongside **Pipelined (Fast)** (default) and **Legacy (8 MiB)** across **⚙︎**, **Connect to Windows**, and **SMB speed test**.
  - Added `RustSMB2Backend` (bridging `nx_smb_rust.h` on a dedicated concurrent queue with `RustHandleBox` lifetime safety, `openTransferSession()`, and cancellation/error mapping) and `SwitchableSMBBackend` (`SwitchableConnectionState` actor lazily connecting whichever engine is active so users can switch between all three engines live on an already-connected share without reconnecting).
  - Kept the pinned `AMSMB2` + `libsmb2` pipelined/legacy patches completely untouched for clean A/B/C comparison.
- **Licensing, build & regression coverage (`App/ThirdPartyNotices.txt`, `Tests/Build36Tests.swift`, `Scripts/generate_project.py`, `Scripts/package_ipa.py`, `.github/workflows/simulator.yml`, `README.md`)**:
  - Added `vdavid/smb2 0.43.4` MIT / Apache-2.0 attribution to `App/ThirdPartyNotices.txt`.
  - Added 4 Swift unit tests in `Tests/Build36Tests.swift` verifying `SMBEngine.rust` metadata/persistence, live linked `RustSMBInfo.engineVersion == "smb2 0.43.4"` + handle validation/lifecycle, `SwitchableSMBBackend` lazy per-engine connect/live routing/session opening/disconnect, and `Transfer.benchmark` + `ShareSpeedSheet.formattedReport` under `.rust`.
  - Wired cached `Vendor/rust-smb` cross-compilation (`Scripts/build_rust_smb.sh`) into `.github/workflows/simulator.yml` and synced `0.19.36` / build `36` across `generate_project.py`, `package_ipa.py`, `simulator.yml`, `README.md`, and `HANDOVER.md`.
- **Host Rust unit tests (`cargo test` on macOS-15)**:
  - [PR #34 run 47847804153](https://github.com/amine-builds/Newexplorer/actions/runs/47847804153): **6/6 PASS** (`0` failed, `0` warnings; `aarch64-apple-ios` and `aarch64-apple-ios-sim` `libnx_smb_rust.a` compiled cleanly and cached across subsequent runs).
- **Simulator results (source `d17bb1e`, zero Build 36 compiler warnings)**:
  - [Branch run 47847789762](https://github.com/amine-builds/Newexplorer/actions/runs/47847789762): **PASS** across all **152** unit + UI tests (`148` unit including all `4` new `Build36Tests` + `4` UI, `0` skipped, `0` unexpected failures, `0` simulator failure warnings, `0` compiler warnings in `RustSMB/`, `App/RustSMBBackend.swift`, `App/SMBBackend.swift`, and `Tests/Build36Tests.swift`).
  - [PR #34 run 47847804153](https://github.com/amine-builds/Newexplorer/actions/runs/47847804153) ([Draft PR #34](https://github.com/amine-builds/Newexplorer/pull/34)): **PASS** across all **152** tests (`0` skipped, `0` blocking failures; non-blocking simulator warning on `LocationChoiceTests/testPhotoFoldersViewerSwipeInfoSendAndArchives()`, which passed cleanly in branch run `47847789762`).
- **Package validation**:
  - Artifact [`Newexplorer-v0.19.36-unsigned`](https://github.com/amine-builds/Newexplorer/actions/runs/47847789762/artifacts/16074123213) (ID `16074123213`): `Newexplorer-v0.19.36-unsigned.ipa`, **`18,113,512` bytes**, SHA-256 `c7ad3750d4af50b702725eed92bdb1ca5ad4eb58c484c24cafb937852549aef8`.
  - Downloaded and independently verified: ZIP integrity OK (`37` entries, zero `_CodeSignature`), `SHA256.txt` match OK, `CFBundleShortVersionString = 0.19.36`, `CFBundleVersion = 36`, custom `BUNDLE_ID` secret embedded, `UIFileSharingEnabled = true`, `LSSupportsOpeningDocumentsInPlace = true`, all 3 permission usage strings present, `Assets.car` and `ThirdPartyNotices.txt` (with `vdavid/smb2 0.43.4` MIT/Apache-2.0 notice) present, embedded frameworks unchanged (`['AMSMB2.framework']` only; `AMSMB2.framework/AMSMB2` `1,088,240` bytes arm64 with pipelined symbols intact), and statically linked Rust + Swift markers verified in `Newexplorer` (`55,669,000` bytes Mach-O 64-bit arm64: `nx_smb_client_new`, `nx_smb_connect_share`, `nx_smb_download_file`, `nx_smb_upload_file`, `smb2 0.43.4`, `engine=rust-smb2 0.43.4`, `RustSMB2Backend`, `SwitchableSMBBackend`, `vdavid/smb2`).
- **Physical device check (next step — pending)**:
  - Install `Newexplorer-v0.19.36-unsigned.ipa` via KravaSigner on iPhone 17 Pro Max (`iOS 27.2.1`).
  - Open `MSI/shared → ⋯ → SMB speed test` (32 MiB and 128 MiB) and compare all three engines back-to-back without reconnecting: **Pipelined (Fast)** vs **Rust (smb2)** vs **Legacy (8 MiB)**, plus **Compare SMB read sizes** on **Rust (smb2)** and **Raw LAN comparison** (`py -3 Scripts/lan_peer.py`). Use **Copy report** to capture the `Request timings` (`dialect`, `signing`, `encryption`, `compression`, `chunk`, `largest completed`, `peak_in_flight`).
  - Also test normal browsing, large file copy (both directions), folder creation, rename, delete, and mid-transfer Cancel + recovery under **Rust (smb2)**. Keep PR #34 in draft until owner approval; revert `.github/workflows/simulator.yml` IPA branch gate back to `main` only before merging.

### Build 35 (0.18.35) · Power features across Dual-Pane, Archives, Editor, CAD/3D/DXF/G-code, SFTP, SMB & Media (merged to `main`)

Amine's results on his iPhone and PC for this build aren't recorded here; only CI results are.

Owner approved merging `0.18.35` (build `35`) into `main` via [PR #33](https://github.com/amine-builds/Newexplorer/pull/33) and starting `0.19.36` (build `36`, Milestone 2 / Option B pure-Rust `vdavid/smb2` engine).

- **Dual-Pane & Archive Power (`App/PaneSync.swift`, `App/BatchRename.swift`, `App/ProtectedArchives.swift`, `App/ArchiveTools.swift`, `App/DeepSearch.swift`, `App/Browser.swift`)**:
  - **Compare & Sync two panes**: Added `PaneCompare` (case-insensitive matching, 2 s timestamp tolerance, one-tap copy missing & newer in either direction or selective row sync) and `PaneCompareSheet` launched from `⋯ → Compare with other pane…`.
  - **Batch Rename**: Added `BatchRenamePlan` (live preview, Find & Replace, prefix/suffix, letter case, sequential numbering, conflict & Windows-name checks), collision-free two-phase `BatchRenameExecutor` (`.NX-rename-` staging with rollback so swap cycles and chains succeed safely), and `BatchRenameSheet` launched from `⋯ → Batch rename selected…`.
  - **Browse `.7z` archives like folders**: Added `"7z"` to `ArchiveTools.browsableTypes`, `ArchiveRef.password`, `ArchivePasswordError`, and `PLzmaSDK`-backed `ProtectedArchives.sevenZipItems` / `sevenZipUnpack`, with interactive password prompting when tapping an encrypted `.7z` archive.
  - **Full-text content search (grep)**: Added `DeepSearch.grepFile` (up to 2 MB local files, NUL-byte binary skipping, 1-based line number & snippet) and a pane search bar toggle (`contentSearch`) for local/place folders.
- **Code/Text Editor & Non-Blocking Operations (`App/TextFile.swift`, `App/BackgroundOps.swift`, `App/Viewer.swift`, `App/Browser.swift`)**:
  - **Upgraded Text & Code Editor**: Added `TextSearchEngine` (Find & Replace bar with match counter, case sensitivity, Replace / Replace All, Go to line), TextKit 1 `LineNumberTextView` + `LineNumberGutterView`, symbol keyboard accessory bar, `TextSyntaxHighlighter` (SCAD, G-code, JSON, CFG/YAML/INI, Markdown, code) used in both the viewer and editor, and SFTP remote edit-and-save-back (`TextEditorRequest.remoteSave` with retry-safe revision updates).
  - **Non-blocking cancellable operations**: Added `BackgroundOpCenter` + `BackgroundOpBar` (with automatic `ScreenWakeLock`) so Archive Extract, Create ZIP / Compress, Duplicate & Empty Folder Scan, and OpenSCAD Export run in the background without blocking pane browsing.
- **CAD, 3D Printing & DXF Power (`App/CADInspector.swift`, `App/Model3DView.swift`, `App/SCAD.swift`, `App/SCADView.swift`, `App/GCode.swift`, `App/DXFScene.swift`, `App/DXFView.swift`, `App/Model3DThumbnail.swift`, `App/Thumbnails.swift`)**:
  - **3D Inspector, Camera Presets & Section-Cut Plane**: Enabled `CADInspector` (X/Y/Z dimensions + two-point surface measurement) for all `.mesh` and `.scene` models (STL/3MF/OBJ/SCAD), added `Model3DCameraPreset` (`Iso`/`Top`/`Front`/`Right`/`Left`/`Back`/`Bottom`), and added `SectionCutAxis` (`Off`/`X`/`Y`/`Z` + bottom slider) using a dynamic Metal fragment shader modifier.
  - **OpenSCAD Console & Presets**: Added `SCADConsoleSheet` (`echo()` output drawer) and `SCADPresetStore` (standard OpenSCAD Customizer `<model>.json` presets load/save/delete in `SCADParametersSheet`).
  - **G-code Viewer**: Added `GCodeDocument` (PrusaSlicer/OrcaSlicer/Bambu/SuperSlicer/Cura metadata + G0/G1/G20/G21/G90/G91/G92/M82/M83/M104/M109/M140/M190 parser, 250k segment cap) and `GCodePreviewController` (Preview | Code toggle, zoomable 2D layer canvas, Travel toggle, layer slider + steppers).
  - **DXF Layers & 2D Ruler**: Added `DXFScene.layerInfos`, `DXFLayersSheet` (toggle layer visibility live), and 2D tap-to-measure ruler (`L · ΔX · ΔY` in drawing units).
  - **3D Model Thumbnails**: Added pure CoreGraphics isometric software renderer (`Model3DThumbnail` + `Model3DThumbnailGate`) for `.stl`, `.3mf`, `.obj`, and `.scad` files in file lists.
- **Networking & Media (`App/SFTPBackend.swift`, `App/Locations.swift`, `App/PaneSpot.swift`, `App/AddressBar.swift`, `App/FileActions.swift`, `App/Info.swift`, `App/Transfer.swift`, `App/SMBBackend.swift`, `App/PhotosAccess.swift`, `App/Browser.swift`)**:
  - **First-class SFTP pane**: Added `Location.sftp(SFTPSession, String)` with `SavedSFTPServers` (Keychain `"Newexplorer.SFTP"`), Password & SSH private key auth (Ed25519/RSA/ECDSA), strict TOFU SHA-256 host-key verification before sending credentials (`SFTPHostKeyChallenge`), atomic staged `.NX-` uploads preserving destination on failure, folder Info, recursive search, and remote text editing.
  - **Dedicated SMB transfer connection**: Added `SMBBackend.openTransferSession()` so background SMB copies/downloads use a separate connected session without blocking pane browsing.
  - **HEIC → JPEG for Windows shares**: Added `MediaExportSettings.convertHEICToJPEGForShares` (toggle in **⚙︎**) and `PhotosAccess.convertHEICToJPEG` (`ImageIO` preserving EXIF/GPS metadata) when copying Photos HEIC/HEIF images to SMB shares.
- **Regression coverage (`Tests/Build35Tests.swift`, `Tests/TransferTests.swift`)**:
  - Updated `TransferTests.swift` for browsable `.7z` archives and added 14 unit/integration tests in `Build35Tests.swift` covering all 14 Build 35 capabilities (including live loopback SFTP host-key challenge/mismatch/transfer/search and encrypted `.7z` browsing under `LC_CTYPE="C"`).
- **Simulator results (source `6b6d140`, zero simulator warnings, zero Build 35 compiler warnings)**:
  - [Branch run 47817480591](https://github.com/amine-builds/Newexplorer/actions/runs/47817480591): **PASS** across all **148** unit + UI tests (`144` unit including all `14` new `Build35Tests` + `4` UI, `0` skipped, `0` unexpected failures, `0` simulator failure warnings, `0` compiler warnings in Build 35 files).
  - [PR #33 run 47817493098](https://github.com/amine-builds/Newexplorer/actions/runs/47817493098) ([PR #33](https://github.com/amine-builds/Newexplorer/pull/33)): **PASS** across all **148** tests (`0` skipped, `0` unexpected failures, `0` simulator failure warnings).
- **Package validation**:
  - Artifact [`Newexplorer-v0.18.35-unsigned`](https://github.com/amine-builds/Newexplorer/actions/runs/47817480591/artifacts/16062020099): `Newexplorer-v0.18.35-unsigned.ipa`, **`16,710,984` bytes**, SHA-256 `afdf504f38081ee0347ab64883628492b246d70fae469490242d6e80984b798f`.
  - Downloaded and independently verified: ZIP integrity OK (`37` entries, no `_CodeSignature`), `SHA256.txt` match OK, `CFBundleShortVersionString = 0.18.35`, `CFBundleVersion = 35`, custom `BUNDLE_ID` secret embedded, `UIFileSharingEnabled = true`, `LSSupportsOpeningDocumentsInPlace = true`, all 3 permission usage strings present, `Assets.car` and `ThirdPartyNotices.txt` present, `AMSMB2.framework/AMSMB2` (`1,088,240` bytes Mach-O arm64) verified, and all 17 Build 35 markers confirmed in `Newexplorer` (`51,816,872` bytes Mach-O arm64: `PaneCompare`, `BatchRenameExecutor`, `BackgroundOpCenter`, `GCodePreviewController`, `Model3DThumbnail`, `SFTPSession`, `SavedSFTPServers`, `SCADPresetStore`, `SCADConsoleSheet`, `DXFLayersSheet`, `TextSyntaxHighlighter`, `TextSearchEngine`, `MediaExportSettings`, `convertHEICToJPEGForShares.v1`, `savedSFTPServers.v1`, `nxClipAxis`, `sevenZipItems`).
- **Physical device status**:
  - Owner approved merging `0.18.35` to `main` and requested starting `0.19.36` (build `36`).

### Build 34 (0.18.34) · Navigation state preservation, file-type icons & preview badges, persistent sorting, and quick wins (merged to `main`)

Amine's results on his iPhone and PC for this build aren't recorded here; only CI results are.

Owner approved merging `0.18.34` (build `34`) into `main` via [PR #32](https://github.com/amine-builds/Newexplorer/pull/32) after device verification on iPhone 17 Pro Max (iOS 27.2.1, KravaSigner).

- **Preserved folder navigation & scroll state (`App/Locations.swift`, `App/Browser.swift`)**:
  - Added canonical `Location.navigationKey` and `Location.childRowID(inside:)` across local folders, On My iPhone/iCloud Drive places, SMB shares, archives, and Photos folders so returning to a parent or ancestor via **Back (`‹`)**, **Parent (`↑`)**, or address-bar breadcrumbs restores the exact folder row even after a cold relaunch.
  - Added per-pane Back/Forward navigation history (`canGoBack`, `canGoForward`, `goBack()`, `goForward()`, `goToParent()`), per-folder `FolderNavigationState` (`anchorID` + `photoLimit`), visible top-row tracking (`rowAppeared`/`rowDisappeared`), `ScrollViewReader` scroll restoration in `PaneView`, and a subtle teal row highlight flash when returning up from a child folder or archive.
  - Added a compact **Back (`‹`)** button beside **Parent (`↑`)** (keeping `arrow.up` / `"Parent folder"` identifiers intact for UI tests) and **Forward** inside the `⋯` menu when available.
- **Color-coded file-type icons + bottom-right thumbnail type badges (`App/Thumbnails.swift`, `App/Views.swift`, `App/Browser.swift`)**:
  - Added `FileTypeStyle`, `FileIcon.style(for:isFolder:)`, `FileTypeIconView` (36×36 tinted rounded card with colored SF Symbol + extension tag pill for Markdown, OpenSCAD, STEP/IGES, STL/3MF/OBJ, DXF, G-code/CNC, archives, PDF, media, spreadsheets/presentations/docs, config/JSON/YAML/CFG, shell scripts, installers/IPA, source code, and generic extensions), and `PreviewTypeBadge` (15×15 corner badge with system-background ring).
  - Updated `FileThumbnail` and `PhotoThumbnail` (`name:` passed from `PaneView`) to render `FileTypeIconView` when no preview thumbnail is available and overlay `PreviewTypeBadge` at the bottom-right corner (`offset(x: 2, y: 2)`) whenever a thumbnail preview is displayed (e.g., photo vs purple play badge for videos, red PDF badge, teal ruler badge for DXF). Kept `FileIcon.symbol(for:isFolder:)` unchanged for backwards compatibility.
- **Persistent files/folders sorting (`App/Locations.swift`, `App/Browser.swift`)**:
  - Extended `ListOrder` with `foldersFirst: Bool = true` (backwards-compatible `.mixed` suffix in stored strings).
  - Added `@MainActor SortStore` (`UserDefaults`-backed global file/photo defaults + LRU-capped 500 per-folder overrides with Combine `$revision` fan-out so all open panes and tabs stay synchronized live).
  - Updated `Pane` and `PaneView`'s **Sort by** menu with per-folder persistence across launches/tabs, **Folders on top** toggle, **Use as default for all folders** (or **for Photos**) so newly added tabs and folders inherit the default, and **Reset folder to default** when a folder has a custom override.
- **Quick Wins (`App/TransferCenter.swift`, `App/Views.swift`, `App/Info.swift`, `App/Browser.swift`)**:
  - **Keep screen awake**: Added reference-counted `ScreenWakeLock` (`UIApplication.shared.isIdleTimerDisabled`, persisted under `keepScreenAwake.v1`, default on, toggle in ⚙︎ menu) automatically acquired during `TransferCenter` transfers, `ShareSpeedSheet` SMB/LAN tests, and `ExplorerView` long-running `working` actions (scans, archives, SCAD export).
  - **One-tap Copy report**: Added `ShareSpeedSheet.formattedReport(...)` and **Copy report** button (with checkmark confirmation) copying version, share, engine, upload/download throughput, SHA-256 status, request timings, and raw LAN results.
  - **Paste-to-Verify Checksum**: Added `ChecksumMatch`, `MediaInfo.verifyChecksum(_:sha256:md5:)` (handling raw hex, uppercase, `SHA256.txt` `"<hash>  filename"` lines, labeled strings, and spaced/colon hex), and live Paste-to-Verify UI inside `InfoView`'s Checksums section.
  - **Smart "Send to" picker in Tab Mode**: Passed all other open tabs (`SendTarget`) into `PaneView`; keeps a single one-tap `"Send to <address>"` button when 1 destination is eligible and shows a `Menu("Send to")` listing every eligible tab when 2+ destinations are available.
- **Regression coverage (`Tests/Build34Tests.swift`, `Tests/BatchOneTests.swift`, `Tests/TransferTests.swift`)**:
  - Added 8 unit tests covering navigation keys/child inference, `Pane` scroll anchor + Back/Forward/Parent restoration, `FileIcon.style` + legacy symbols, `ListOrder` `foldersFirst` serialization, `SortStore` per-folder persistence + global default + live multi-tab sync + reset, `MediaInfo.verifyChecksum` formats, `ScreenWakeLock` reference counting + persistence, and `ShareSpeedSheet.formattedReport`.
- **Simulator results (source `197272d`)**:
  - [Branch run 47782970160](https://github.com/amine-builds/Newexplorer/actions/runs/47782970160): **PASS** across all **134** unit + UI tests (`130` unit including all `8` new `Build34Tests` + `4` UI, `0` skipped, `0` unexpected failures, `0` simulator failure warnings; minor Swift 6 language-mode default-argument advisories noted on `Browser.swift:91` and `TransferCenter.swift:25`).
  - [PR #32 run 47783015791](https://github.com/amine-builds/Newexplorer/actions/runs/47783015791) ([Draft PR #32](https://github.com/amine-builds/Newexplorer/pull/32)): **PASS** across all **134** tests (`0` skipped, `0` blocking failures; non-blocking simulator warning on `LocationChoiceTests/testPhotoFoldersViewerSwipeInfoSendAndArchives()`, which passed cleanly in branch run `47782970160`).
- **Package validation**:
  - Artifact [`Newexplorer-v0.18.34-unsigned`](https://github.com/amine-builds/Newexplorer/actions/runs/47782970160/artifacts/16045901782): `Newexplorer-v0.18.34-unsigned.ipa`, **`16,231,524` bytes**, SHA-256 `d3d74a1ac23525570a1484eb3006469307b17b345ccc12df155898dd29242542`.
  - Downloaded and independently verified: ZIP integrity OK (`37` entries, no `_CodeSignature`), `SHA256.txt` match OK, `CFBundleShortVersionString = 0.18.34`, `CFBundleVersion = 34`, custom `BUNDLE_ID` secret embedded, `UIFileSharingEnabled = true`, `LSSupportsOpeningDocumentsInPlace = true`, all 3 permission usage strings present, `Assets.car` and `ThirdPartyNotices.txt` present, `AMSMB2.framework/AMSMB2` (`1,088,240` bytes arm64) + pipelined symbols verified, and Build 34 symbols confirmed in `Newexplorer` (`SortStore`, `ScreenWakeLock`, `FileTypeIconView`, `PreviewTypeBadge`, `ScrollRestore`, `verifyChecksum`, `formattedReport`, `keepScreenAwake.v1`, `sortStore.folders.v1`).
- **Physical device status**:
  - Owner approved merging `0.18.34` to `main` after testing on iPhone 17 Pro Max (iOS 27.2.1, KravaSigner) and requested starting `0.18.35`.

### Build 33 (0.17.33) · Consolidated `0.17.x` release merged to `main` & repository cleanup

Owner approved merging `0.17.33` (build `33`, encompassing Builds 28–33) into `main` via [PR #31](https://github.com/amine-builds/Newexplorer/pull/31) and cleaning up all superseded stacked Draft PRs (`#26`–`#30`) and stale/merged/experimental remote branches so `main` is the single clean branch on GitHub.

- **Formatted Markdown viewer (`App/MarkdownView.swift`, `App/Viewer.swift`, `App/TextFile.swift`)**:
  - Added offline, XSS-safe pure-Swift GitHub-Flavored Markdown (GFM) → HTML renderer (`MarkdownDocument`) handling `.md`, `.markdown`, `.mdown`, `.mkd`, and `.mkdn` files while keeping `PlainTextFile.canEdit` intact so the top-right **Edit** button and atomic `CodeTextEditor` continue to work and immediately refresh the rendered preview on save.
  - Supports horizontally scrollable rounded GFM pipe tables (`.table-wrap` with column alignments, escaped `\|`, pipes inside inline backticks, `<br>` breaks, and compact wrapped columns so 7+ column tables scroll smoothly inside the viewer without conflicting with file paging), ATX & Setext headings with anchor slugs, fenced/indented code blocks with language labels, nested ordered/unordered lists, GFM task lists (`[x]` / `[ ]`), blockquotes and GitHub callout alerts (`[!NOTE]`..`[!CAUTION]`), YAML frontmatter cards, inline bold/italic/strikethrough with intraword-underscore preservation (`MIGRATION_PLAN_v0`, `Agrikoda-Amine_laptop`), reference & autolinks, and safe local sibling image embedding (blocking parent traversal and symlinks).
  - Hardened `MarkdownPreviewController` (`WKWebView`): JavaScript disabled (`allowsContentJavaScript = false`), strict CSP (`default-src 'none'; style-src 'unsafe-inline'; img-src data:`), no remote network requests, external `http`/`https`/`mailto` links opened via `UIApplication.shared.open`, native Light/Dark mode CSS (`prefers-color-scheme`), Find-in-page enabled, and a compact **Preview | Raw** segmented toggle in the status bar alongside the line/encoding/line-ending footer.
- **Regression coverage (`Tests/MarkdownTests.swift`)**: Added 5 unit tests covering `.md` detection/editability, 7-column GFM tables with inline formatting and code pipes, headings/frontmatter/lists/task lists/callouts/code blocks, intraword underscores/links/XSS/local-image traversal protection, and `MarkdownPreviewController` Preview | Raw toggling.
- **Simulator results (source `c9a61f4`, zero simulator warnings)**:
  - [Branch run 47709840484](https://github.com/amine-builds/Newexplorer/actions/runs/47709840484): **PASS** across all **126** unit + UI tests (`122` unit including all `5` new `MarkdownTests` + `4` UI, `0` skipped, `0` unexpected failures, `0` simulator failure warnings, `0` compiler warnings in `MarkdownView.swift` / `MarkdownTests.swift`).
  - [PR #31 run 47709845516](https://github.com/amine-builds/Newexplorer/actions/runs/47709845516): **PASS** across all **126** tests (`0` skipped, `0` simulator failure warnings).
- **Package validation**:
  - Artifact [`Newexplorer-v0.17.33-unsigned`](https://github.com/amine-builds/Newexplorer/actions/runs/47709840484/artifacts/16013664539): `Newexplorer-v0.17.33-unsigned.ipa`, **`16,128,599` bytes**, SHA-256 `1beea232e28301129c196edf862971837592e6b80f565bcc32c9dc72ca78239b`.
  - Downloaded and independently verified: ZIP integrity OK (`37` entries, no `_CodeSignature`), `SHA256.txt` match OK, `CFBundleShortVersionString = 0.17.33`, `CFBundleVersion = 33`, custom `BUNDLE_ID` secret embedded, `UIFileSharingEnabled = true`, `LSSupportsOpeningDocumentsInPlace = true`, `Assets.car` and `ThirdPartyNotices.txt` present, `AMSMB2.framework/AMSMB2` (`1,088,240` bytes arm64) + pipelined symbols verified, and embedded `MarkdownPreviewController`/`MarkdownDocument`/`table-wrap` symbols confirmed in `Newexplorer`.
- **Physical device status & next check**:
  - Owner approved merging `0.17.33` to `main` after testing on iPhone 17 Pro Max (iOS 27.2.1, KravaSigner).
  - Remaining optional hardware measurements to record before starting Milestone 2 (`0.18.0` Rust `vdavid/smb2`): `MSI/shared → ⋯ → SMB speed test` (32 & 128 MiB) on **Pipelined (Fast)** vs **Legacy (8 MiB)** and **Compare SMB read sizes** alongside **Raw LAN comparison** (`py -3 Scripts/lan_peer.py`).

### Build 32 (0.17.32) · Full codebase bug-fix sweep across SMB, transfers, files, UI, OpenSCAD, CAD, 3D & DXF (`dev/build32`)

Stacked on Build 31 (`dev/build31` / Draft PR #29). Addresses all 27 bugs identified in the full `v0.17.31` audit across both the new `0.17.28–0.17.31` SMB/transfer/alias code and pre-existing subsystems, without altering working UI or file behavior.

- **SMB, transfer diagnostics & networking (`Scripts/libsmb2-pipelined.patch`, `Scripts/amsmb2-pipelined.patch`, `App/SMBBackend.swift`, `App/LANBenchmark.swift`, `App/TransferCenter.swift`, `App/Transfer.swift`, `App/ShareRecovery.swift`, `App/DeviceFinder.swift`, `App/SFTPBrowser.swift`)**:
  - **Read-size comparison & pipelined stats**: Added `max_chunk_size` and `struct smb2_pipeline_stats` (`calls`, `requested_bytes`, `returned_bytes`, `largest_io`, `chunk_size`, `max_inflight`, `peak_inflight`) to `smb2_pipeline_download`/`upload` and routed `maximumReadSize` through the active SMB engine in `AMSMB2Backend` so **Compare SMB read sizes** tests 512 KiB vs server max on the selected engine rather than silently mixing Pipelined vs Legacy.
  - **Pipelined safety & session recovery**: Validated `(uint32_t)status <= remaining` in `dl_read_cb`/`ul_write_cb` (`-EIO` on invalid server counts), added fast-fail on zero-credit deadlock (`credits <= 0` with empty `outqueue`/`waitqueue`/`inflight`), zeroized `aes128ccm_encrypt` output on `CCCryptorCreate` failure, captured `smb2_get_error` + `invalidateBrokenContext()` atomically inside `withThreadSafeContext`, and added automatic `connectShare` recovery in `AMSMB2Backend` so `ShareRecovery.reconcile` and subsequent refreshes/transfers recover cleanly after a broken pipelined session.
  - **Transfer rate, LAN peer & recovery**: Fixed `TransferRate.observe` stall-recovery burst spike, subtracted conflict-prompt pause duration from `report.elapsed`, separated `TransferMeter.transferredBytes` from metadata-only moves, preserved original benchmark run errors when cleanup fails in `ShareRecovery.withBenchmarkStage`, added a 10 s `waitReady` connect timeout + `max(..., 0.001)` divisors in `LANBenchmark.measure` (plus `"py -3 Scripts/lan_peer.py"` UI hint), fixed `LocalNetwork` to support USB-C Ethernet (`en*`), handle `.waiting` gracefully without premature cancellation, and cancel timeout timers.
  - **SFTP**: Added a Cancel toolbar button while busy, relaxed `S_IFREG` checks for servers omitting POSIX file-type bits, trimmed host/port/user inputs, and coordinated iCloud reads via `Files.read`/`Files.copyTree` with cancellation checks.
- **Files, viewer, iCloud, search, favorites, archives & text editor (`App/Files.swift`, `App/FileActions.swift`, `App/Browser.swift`, `App/BrowserWorkspace.swift`, `App/DeepSearch.swift`, `App/PaneSpot.swift`, `App/Places.swift`, `App/SavedShares.swift`, `App/ArchiveTools.swift`, `App/Viewer.swift`, `App/Views.swift`, `App/TextFile.swift`, `App/Info.swift`, `App/PhotosAccess.swift`, `App/Thumbnails.swift`)**:
  - Normalized symlinked paths (`.resolvingSymlinksInPath()`) in `PaneSpot.path`, `ScanReport.scan`, `DeepSearch`, and `Places.add`; extended `FolderGrant` lifetimes through SHA-256 hashing in `ScanReport.scan` with coordinated reads and cancellation; guarded `Transfer.upload`, `Files.copyTree`, and `Files.zip` against symlinks, `.NX-` staging entries, and nested `.name.icloud`/`.notDownloaded` stubs.
  - Keyed `DeepSearch` local `Entry.id` by canonical resolved path (eliminating duplicate alias collisions), deduplicated overlapping place roots, and skipped unreadable SMB subfolders in both `DeepSearch` and `MediaInfo.shareMeasure`.
  - Protected active temporary workspaces (`ViewerModel.scratch`, `ArchiveRef.temporaryWorkspace`, `shareTemporary`, `SCADViewController.tempExportFolder`) from `FileActions.clearTemporaryFiles()`, cleaned up Inbox archive temp folders on `ArchiveRef.deinit`, and surfaced friendly `ExplorerError`s on case-colliding archive paths.
  - Replaced SwiftUI `TextEditor` with `CodeTextEditor` (`UITextView` disabling Smart Quotes/Smart Dashes/Smart Insert-Delete) with debounced stats and POSIX permission + creation-date preservation in `PlainTextFile.save`.
  - Fixed `ViewerModel` in-flight download deduplication/cancellation, post-download iCloud editability, shared `TransferCenter` across panes/viewer/report, `AVAudioSession` `.playback` category for media playback with the silent switch on, streaming cancellable `PhotosAccess.export`, primary photo preference in `PhotosAccess.originals`, async network-aware `PhotoThumbnail`, bounded `DXFThumbnail` concurrency, cancellable `InfoView` hashing, `CGImageSourceCreateWithURL` photo EXIF, case-insensitive `SavedShare.id`, canonical `FavoriteLocations` dedup without clobbering `"Reopen"`, `Pane.deleteTargets` consistency under search filters, `Pane.connect` generation checks, `ConnectionView.listShares` cancellation, `ExplorerView.accepts` rejecting audio for Photos import, iCloud download trigger before archive extraction, and single-line trimmed rename / New folder inputs.
- **OpenSCAD, CAD Inspector, 3D models & DXF (`App/SCAD.swift`, `App/SCADView.swift`, `App/SCADManifold.{h,cpp}`, `App/SCADShape.{h,cpp}`, `App/CADInspector.swift`, `App/Model3D.swift`, `App/Model3DView.swift`, `App/DXF.swift`)**:
  - Broke `SCADEnv ↔ closure` retain cycles via `SCADEnvArena` (`liveEnvCountForTesting == 0` post-eval), grouped multi-node `.block` and `.forStmt` outputs for `difference()`/`intersection()`, propagated dynamic `$`-variables into `children()`, fixed `-2^2 == -4` precedence, `cylinder(h, r, center)`, `linear_extrude` positional args, `is_undef` single evaluation, `$preview = false` on STL export, `CADCancelIsRequested` checks in `writeBinarySTL` and after C++ geometry calls, Customizer parser continuation/deduplication/finite bounds, negative slider keyboards, Auto Layout constraint reuse, and save-conflict recovery in `SCADViewController`.
  - Fixed concave `polyhedron` triangulation via `manifold::Triangulate`, `NonZero` fill rule for overlapping CoreText variable-font glyphs (both Manifold and OCCT), explicit `slices = 1`, Z-translated 2D shapes staying 2D, `SCADFastBoolean` `is2D`/fallback handling, OCCT `CADGate()` locking, `CADCancelled` handling, 2D mirrored face orientation + multi-face compounds in `SCADTransform`, and non-mutating map `.find` lookups in `extract2DMesh`/`convexHull3D`.
  - Fixed `CADInspector` unnamed-sibling isolation, empty-tap deselection, and bounds checks; eliminated redundant sequential index buffers in `Model3DViewController.element`; bounded uncompressed XML memory in `ThreeMFReader.read`; fixed `DXFEntity.normal()` (`210`/`220`/`230`) and CR-only (`\r`) DXF parsing.
- **Regression coverage (`Tests/Build32RegressionTests.swift`)**: Added 18 new unit regression tests covering Build 32 fixes across transfers, recovery, LAN fast-fail, protected workspaces, symlinks, text permissions, archive collisions, shares, favorites, filtered selection, OpenSCAD leak/grouping/scope/precedence/Customizer/STL export, and DXF.
- **Native C/C++ verification (Linux `gcc`/`g++` with `-Wall -Wextra -Werror -fsanitize=address,undefined`, separate from iOS simulator/hardware)**:
  - `Scripts/prepare_amsmb2.sh` idempotency verified (2 consecutive clean runs).
  - `libsmb2-pipelined.patch` (`smb2-pipeline.c`, `aes.c`, `aes128ccm.c`): **0 warnings**, **7/7 native ASan+UBSan tests PASS** (512 KiB vs 1 MiB `max_chunk_size` & exact `stats`, byte-exact download/upload, oversized `status > remaining` `-EIO` rejection on both download and upload, zero-credit deadlock fast-fail `< 500 ms`).
  - `App/SCADManifold.cpp` + Manifold 3.0.1 + Clipper2 1.5.2: **0 warnings**, **5/5 native ASan+UBSan+LSan tests PASS** (concave L-polyhedron volume `150.000`, overlapping CCW squares `NonZero = 175.0` vs `EvenOdd = 150.0`, twisted `slices = 1` vs `4`, Z-translated 2D extrusion `200.0`, union with leading empty 3D + 2D).
- **Simulator results (source `5355757`)**:
  - [Branch run 47701942994](https://github.com/amine-builds/Newexplorer/actions/runs/47701942994): **PASS** across all **121** unit + UI tests (`117` unit including all `18` new `Build32RegressionTests` + `4` UI, `0` skipped, `0` unexpected failures, `0` simulator failure warnings; minor Swift 6 `Sendable` warning noted on `DispatchWorkItem` in `App/DeviceFinder.swift:309` plus existing `NSLock` warnings in `Tests/SMBTransferTests.swift`).
  - [PR #30 run 47701947748](https://github.com/amine-builds/Newexplorer/actions/runs/47701947748) ([Draft PR #30](https://github.com/amine-builds/Newexplorer/pull/30), stacked on `dev/build31` / PR #29): **PASS** across all **121** tests (`0` skipped, `0` blocking failures; non-blocking simulator warning on `LocationChoiceTests/testPhotoFoldersViewerSwipeInfoSendAndArchives()`).
- **Package validation**:
  - Artifact [`Newexplorer-v0.17.32-unsigned`](https://github.com/amine-builds/Newexplorer/actions/runs/47701942994/artifacts/16011175564): `Newexplorer-v0.17.32-unsigned.ipa`, **`16,079,583` bytes**, SHA-256 `43b20857c4621cf6d66252936673e825208cbe5a45e1e207ea6dfadf58d2c0b1`.
  - Downloaded and independently verified: ZIP integrity OK (`37` entries, no `_CodeSignature`), `SHA256.txt` match OK, `CFBundleShortVersionString = 0.17.32`, `CFBundleVersion = 32`, custom `BUNDLE_ID` secret embedded, `UIFileSharingEnabled = true`, `LSSupportsOpeningDocumentsInPlace = true`, all 3 permission usage strings present, `Assets.car` and `ThirdPartyNotices.txt` present, `AMSMB2.framework/AMSMB2` (`1,088,240` bytes arm64) dependencies verified, and embedded arm64 symbols confirmed (`smb2_pipeline_download`, `smb2_pipeline_upload`, `smb2_aes128_cbc_update_blocks_apple`, `downloadItemPipelined`, `uploadItemPipelined`).
- **Physical device check (next step — pending)**:
  - Install `Newexplorer-v0.17.32-unsigned.ipa` via KravaSigner on iPhone 17 Pro Max (iOS 27.2.1).
  - Verify `MSI/shared → ⋯ → SMB speed test` (32 MiB and 128 MiB) on **Pipelined (Fast)** vs **Legacy (8 MiB)**, **Compare SMB read sizes** (confirm both 512 KiB and server max run on the selected engine with `Request timings` showing `chunk` / `peak` / `largest completed`), and **Raw LAN comparison** (`py -3 Scripts/lan_peer.py`).
  - Verify large file copies in both directions, mid-transfer cancel + automatic SMB session recovery, Smart Quotes off in `.scad`/`.json`/`.cfg` editing, video audio with silent switch enabled, OpenSCAD Customizer / negative sliders / complex `.scad` memory stability, and rename/folder inputs. Keep PR #30 in draft until approved.

### Build 31 (0.17.31) · Pipelined SMB engine (Option A), `SMBBackend` selector & Apple AES-CMAC/CCM fix (`dev/build31`)

Stacked on Build 30 (`dev/build30` / PR #28, preserving all Build 28/29/30 diagnostics, speed test, raw LAN peer, ETA, and rename-layout work).

- **Root causes targeted for the "8 MiB → wait → 8 MiB → wait" stall (35.33 s / 35.34 s for 32 MiB on Build 28)**:
  1. `AMSMB2 4.0.3` issues a single synchronous 8 MiB stop-and-wait read/write per loop iteration with 3× 8 MiB copies and synchronous disk I/O (zero bytes on the wire between chunks, progress advancing only in 8 MiB jumps).
  2. On Windows 11 24H2+ signed/encrypted shares, `libsmb2`'s `aes_apple.c` called `CCCryptorCreate`/`Update`/`Release` on every 16-byte block (524,288× per 8 MiB write for AES-CMAC, 1,048,576× for AES-CCM) and `smb2-signing.c` `malloc`ed + `memcpy`ed the full 8 MiB PDU before signing.
- **Changes**:
  - **Patched `libsmb2` + `AMSMB2` (`Scripts/prepare_amsmb2.sh`, `Scripts/libsmb2-pipelined.patch`, `Scripts/amsmb2-pipelined.patch`, preserving `Scripts/amsmb2-transfer-trace.patch`)**:
    - Pinned `AMSMB2 4.0.3` (`1726aaaf7adf63d7d1d2a0c5d1b0e635028215c0`) + `libsmb2` (`aff9fa6ba9f41cfd3c15d184554601ec3f6d8d03`).
    - Added reusable `smb2_aes128_ecb_ctx` and batched 4 KiB hardware-accelerated `smb2_aes128_cbc_ctx` in `lib/aes_apple.{h,c}` / `lib/aes.{h,c}`, zero-copy scatter-gather `smb3_aes_cmac_128_iov` in `lib/smb2-signing.c`, and reused ECB cryptor in `lib/aes128ccm.c`.
    - Fixed `MAX_CREDITS - smb2->credits` underflow in `lib/pdu.c`, capped received credits in `lib/socket.c`, set `SO_NOSIGPIPE` on Darwin sockets, and fixed `AMSMB2/Context.swift` `poll()` to inspect platform `Darwin.errno`/`Glibc.errno` (retrying on `EINTR` and `EAGAIN`).
    - Added `smb2_pipeline_download` and `smb2_pipeline_upload` in `lib/smb2-pipeline.c` (`1 MiB` target chunks clamped to negotiated max / `64 KiB` on SMB 2.02, up to 8 concurrent in-flight requests, `<= 10 MiB` constant RAM with `+2` disk worker headroom, overlapped POSIX `pthread` `pread`/`pwrite` woken via self-pipe in `poll()`, credit accounting subtracting `outqueue`, short read/write retry, 2 s graceful cancel drain preserving the SMB session for `ShareRecovery`, and UAF-proof `pipeline_abort_context` on fatal disconnect/timeout).
    - Added `SMB2FileHandle.closeAsync()`, `SMB2Client.invalidateBrokenContext()`, and `SMB2Manager.downloadItemPipelined` / `uploadItemPipelined` with Build 29/30-compatible session & timing `trace` output.
  - **`SMBBackend` abstraction & engine selector (`App/SMBBackend.swift`, `App/Locations.swift`, `App/Transfer.swift`, `App/FileActions.swift`, `App/ShareRecovery.swift`, `App/Browser.swift`, `App/Views.swift`)**:
    - Isolated `import AMSMB2` to `App/SMBBackend.swift`; routed all `Share`, `Transfer`, `FileActions`, `ShareRecovery`, `Pane`, and `ConnectionView` SMB calls through `any SMBBackend`.
    - Added selectable `SMBEngine` (`.pipelined` = `Pipelined (Fast)` default, `.legacy` = `Legacy (8 MiB)`) persisted under `smbEngine.v1`, exposed in **⚙︎**, **Connect to Windows**, and **SMB speed test** (`ShareSpeedSheet`), plus average throughput (`avg`) in completion summary banners (`App/TransferCenter.swift`, `App/Browser.swift`).
  - **Regression coverage (`Tests/SMBTransferTests.swift`)**: Added 3 tests verifying `SMBSettings` persistence, end-to-end `Transfer` + `ShareRecovery` + `FileActions` through a mock `SMBBackend` (upload, download, size-mismatch guard, mid-upload cancel preserving existing file and removing `.NX-` staging), and `Transfer.benchmark` + `TransferCenter.Report.averageBytesPerSecond`.
- **Performance measurements (native Linux C loopback harness with ASan + UBSan + LeakSanitizer; separate from iPhone hardware)**:
  - Strict `-Wall -Wextra -Werror` passed on `aes.c`, `aes128ccm.c`, `smb2-signing.c`, `smb2-pipeline.c` (`-Wall -Werror` on `pdu.c`, `socket.c`).
  - All 12 native C protocol tests passed with 0 ASan/UBSan/leak errors (RFC 4493 AES-128-CMAC & multi-iovec equivalence, AES-128-CCM round-trip, 0 B / 17 B / 3.14 MiB / 18 MiB round-trips, 256 KiB short read/write cap, out-of-order batched replies, 12-credit low-budget throttling, signed CMAC-verified upload+download, SMB 2.02 single-credit 64 KiB, mid-transfer cancel keeping session alive for `smb2_echo`, sudden disconnect UAF/leak safety).
  - 32 MiB loopback download benchmark (40 ms simulated idle RTT): legacy 8 MiB `325–550 ms` (`58–98 MB/s`) vs pipelined 8×1 MiB `79–189 ms` (`169–405 MB/s`) — **`2.9×–4.1×` faster** with ~100 smooth progress ticks (vs 4 choppy 8 MiB steps).
- **Simulator results (source `ac54a48`, Attempt 1, zero simulator warnings)**:
  - [Branch run 47562923861](https://github.com/amine-builds/Newexplorer/actions/runs/47562923861): **PASS** across all **101** unit + UI tests (`0` skipped, `0` unexpected failures, `0` simulator failure warnings, `0` compiler warnings in `App/`, `AMSMB2/`, and `libsmb2/` including `aes_apple.c`; minor Swift 6 `NSLock` async-context warnings noted only in `Tests/SMBTransferTests.swift` mock).
  - [PR #29 run 47562928536](https://github.com/amine-builds/Newexplorer/actions/runs/47562928536) ([Draft PR #29](https://github.com/amine-builds/Newexplorer/pull/29), stacked on `dev/build30` / PR #28): **PASS** across all **101** tests (`0` skipped, `0` simulator failure warnings).
- **Package validation**:
  - Artifact [`Newexplorer-v0.17.31-unsigned`](https://github.com/amine-builds/Newexplorer/actions/runs/47562923861/artifacts/15950819748): `Newexplorer-v0.17.31-unsigned.ipa`, **`16,000,487` bytes**, SHA-256 `95cfd2f3cacb0b735df96eacc74a4dfc4dd6384b785b327b93863397dd91a290`.
  - Downloaded and independently verified: ZIP integrity OK (`37` entries), `SHA256.txt` match OK, `CFBundleShortVersionString = 0.17.31`, `CFBundleVersion = 31`, custom `BUNDLE_ID` secret embedded, `ThirdPartyNotices.txt` present, `AMSMB2.framework/AMSMB2` (`1,086,320` bytes arm64) dependencies verified, and embedded arm64 symbols confirmed (`smb2_pipeline_download`, `smb2_pipeline_upload`, `smb2_aes128_cbc_update_blocks_apple`, `downloadItemPipelined`, `uploadItemPipelined`).
- **Physical device check (next step — pending)**:
  - Install `Newexplorer-v0.17.31-unsigned.ipa` via KravaSigner on iPhone 17 Pro Max (iOS 27.2.1).
  - Open `MSI/shared → ⋯ → SMB speed test` (32 MiB and 128 MiB) with **Pipelined (Fast)**, then toggle **SMB engine** to **Legacy (8 MiB)** in the same sheet and run again; compare both against **Raw LAN comparison** (`py -3 Scripts/lan_peer.py`) and record the **Request timings** (`Dialect`, `read/write max`, `credits`, `sign`, `seal`) and throughput.
  - Also test a large normal file copy (e.g. ISO / video) in both directions to confirm smooth continuous progress/MB/s/ETA (no 8 MiB sawtooth stalls), mid-transfer Cancel + `ShareRecovery` cleanup, and rename field layout from Build 29. Keep PR #29 in draft until approved.

### Build 30 (0.17.30) · SMB read-size comparison

Branch `dev/build30` from Build 29 (`3cdb344`). Main and both earlier candidates retain their histories. Amine reported roughly 8 MiB progress increments from Windows on Build 28. The pinned AMSMB2 read loop asks for the negotiated maximum, waits for completion, writes locally and reports progress once. libsmb2 can reduce the wire request according to available credits. Request size and a single outstanding read are separate possible throughput limits. The 5-second ISO rate and the whole-file benchmark rate use different averaging intervals.

The optional comparison uses the existing transfer and journal path. Upload once, read the same staged file four times in ABBA or BAAB order (random start), measure each complete download and verify every digest. A uses the negotiated read size, B caps each application read at 512 KiB. Compare the actual sizes reported because some servers already negotiate small reads. Raw LAN and the original speed test remain available.

On the iPhone use MSI/shared → SMB speed test → 32 MiB → Compare SMB read sizes. Save pass times and request timings. If both capped runs consistently win, repeat at 128 MiB before trying a cap on ordinary copies. If request counts rise and times are flat or slower, compare a bounded credit-aware pipeline with the same request size and check raw LAN and local stream time. Keep signing, encryption, digest, cancellation and recovery semantics. Upload scheduling is a separate experiment. Rust is a candidate if profiling or a controlled transport comparison justifies the integration. Device throughput and the Build 29 rename fix await owner results.

### Build 29 (0.17.29) · Rename layout and transfer diagnostics

Branched from Build 28 a99d83a. Amine tested build 28 on iPhone 17 Pro Max. The two SMB benchmark directions, speed/ETA, Delta and Brave automatic names and persistent folder permissions passed. File/folder Rename showed clipped tops and bottoms of letters with the keyboard open. A regular item previously used a system alert while shortcut aliases used a sheet. Check accented capitals and descenders in both editors on device.

Build 28 branch CI passed. The independent PR attempt had two unexpected UI failures (Files picker and photo viewer) and its retry was cancelled. Keep existing assertions. The device baseline was 32 MiB in 35.33/35.34 s with verified digest and cleanup. The ISO meter advanced from 16.8 to 25.2 MB. Build 29 keeps transfer scheduling and recovery intact; benchmark tracing separates file reads/writes from SMB request time and the final upload flush. Compare three runs per size and direction against the raw LAN peer and a normal copy. Record physical results before choosing any optimization or merging #26.

### Build 28 (0.17.28) · Transfer diagnostics and app-folder names

Owner approved this milestone on 2026-12-01. Separate development branch `dev/v0.17.0` from consolidated main `0d15de3`. Changes split into rolling ETA, recoverable SMB speed test, and app-folder aliases; version, build, package and tests updated together.

- Transfer ETA: rolling 5-second rate from existing byte meter; minimum measurement window; unknown-size, stalled, conflict, cancellation and finishing states; adjust expected byte budget when skipped or metadata-only items complete. Effective rate is not raw link speed, and clones/renames may not yield a meaningful speed.
- SMB speed test: pane ⋯ menu on a writable share; 16/32/64/128 MiB random data, existing upload/download routines, elapsed times, SHA-256 round trip, cancellation and recoverable journal cleanup. No existing file is overwritten or published. A disconnect can leave a journaled .NX staging file until the same folder is reopened. Compare against a separate raw LAN benchmark; SFTP benchmark not implemented.
- App folders: public URL metadata, filesystem display name and conservative provider identifier inference. Unresolved Documents names prompt for a friendly shortcut alias after picker dismissal, with per-folder contents examples. Existing names/grants are preserved. Separate UUIDs/bookmarks remain independent. Larger rename sheet changes only the alias.
- Regression coverage: rate/ETA and stall recovery; random payload and digest; benchmark cleanup on success, cancellation and reconnect; independent Documents aliases and bookmark persistence; conservative identifier parsing. Existing picker UI test accepts the new optional naming step without suppressing assertions.
- Validation: candidate not yet compiled or verified on physical iPhone. CI must pass and package the unsigned IPA before installation. On device test both SMB directions, cancellation and cleanup, large-file ETA, Delta/Brave aliases, rename and access after relaunch. No direct Windows throughput or iOS metadata measurements on candidate. Hold merge until owner approval.



### Build 27 (0.16.27) · OpenSCAD preview fixes

Based on build 26. Fixed grouped coordinates after commas and separated the 300,000 statement/iteration budget from a two-million-expression budget. The laptop stand default assembly required 1,258,493 expressions and 209,651 other steps in the instrumented evaluator. The model sources were kept outside the repository.

**Release approval (2026-12-01):** The owner reported “Build 27 works fine” on the physical iPhone and explicitly approved repository consolidation. This is overall device feedback, not a separately documented test of every export, Customizer, iCloud or SMB path. Both [branch CI and IPA packaging](https://github.com/amine-builds/Newexplorer/actions/runs/46610702249) and [PR CI](https://github.com/amine-builds/Newexplorer/actions/runs/46611317899) passed for source `1f6a5ad`. [Unsigned Build 27 artifact](https://github.com/amine-builds/Newexplorer/actions/runs/46610702249/artifacts/15470772310).

**Integration (completed 2026-12-01):** Merged #25 → #24 → #22 → #21 into main at `a27296e`, preserving commit history and the tested Build 27 implementation. Closed superseded #23; zero open PRs at consolidation. The only tree difference relative to tested Build 27 source `1f6a5ad` was HANDOVER.md. #23 is superseded by #24: the editor regression tests are identical, and the editor implementation differs only in SCAD routing for the 0.16 branch. Do not merge the old 0.15 packaging. Next planned assignment: network link speed test between iPhone and Windows, followed by transfer ETA; start on a separate branch from consolidated main. Specific Windows/SMB and iCloud checks remain pending where not individually reported.

**Physical Files picker regression check (2026-12-01, owner-reported, installed Build 27, iPhone 17 Pro Max / iOS 27.2.1):** PASS — picker opens normally; On My iPhone root opens; adding external app folders works; external folder opens in pane B; folder access survives app restart. All five checks passed. The separate single-file picker test was not explicitly exercised in this manual checklist.

**Main CI:** [Run 46635968319](https://github.com/amine-builds/Newexplorer/actions/runs/46635968319), attempt 1: 90 passed, one failed, zero skipped. `LocationChoiceTests/testFolderPickerReturnsExternalDownloadsToPaneBAndReopensAfterRelaunch()` failed in `showOnMyIPhone(in:)` while searching for the simulator fixture; the diagnostic hierarchy showed the app's own panes rather than the system picker. Attempt 2 subsequently completed successfully. Device results support a simulator/UI automation reliability issue; precise cause remains unconfirmed. Keep the test enabled and investigate its picker navigation/presentation if repeated; do not change production file access solely to silence this failure.

**Additional device feedback (2026-12-01, Build 27):** Adding GarageBand shows its app name, while Delta and Brave appear as `Documents`; both third-party folders open, and changing one saved display name does not change the other. The native `Name in list` alert text field is too cramped for comfortable editing. `Places.displayName(for:)` currently checks container/localized metadata and a `#`-prefixed provider identifier, otherwise uses the last path component; the precise metadata returned for these apps is not yet measured. `Places.rename` uses the individual saved UUID and leaves the bookmark unchanged. Approved Build 28 follow-up: improve public-API name resolution with diagnostic evidence, prompt for a friendly alias only when unresolved (support multiple independent folders), and replace the rename alert with a roomy focused editor; preserve existing manually assigned names and grants. Add regressions for separate Documents folders and name persistence.

### Build 26 (0.16.26) · Editor safety on the OpenSCAD branch

Based on build 24 at fd9808b. Carries the editor changes and regression tests from PR #23 without its 0.15 packaging. The Customizer regression saves a parameter, reopens the model to verify its dimension and checks that a subsequent stale save preserves external edits. Existing build 24 findings remain tracked. Physical validation is pending.

Source c8dd6e9, [PR #24](https://github.com/amine-builds/Newexplorer/pull/24). All 88 tests succeeded independently in the [branch](https://github.com/amine-builds/Newexplorer/actions/runs/46536460857) and [PR](https://github.com/amine-builds/Newexplorer/actions/runs/46536475205) simulator results. The downloaded [build 26 IPA](https://github.com/amine-builds/Newexplorer/actions/runs/46536460857/artifacts/15436075398) passed archive integrity, embedded version, SMB framework, Manifold/Clipper2 notices and SHA-256 verification (79c3f6b5a8304d78d3ae96ecadcfb38382d769e0021da9ffdd09651b58a76197). Amine’s physical iPhone and iCloud tests remain pending.

### Build 24 (`0.16.24`) — Fast Manifold + Clipper2 OpenSCAD engine & optimized STEP export (`dev/v0.16.0`)

- **Physical-device feedback on build 23 (`0.16.23`)**: Amine tested `0.16.23` on iPhone 17 Pro Max (iOS 27.2.1, signed with KravaSigner) and reported that opening a complex `.scad` file took ~1 minute, asking whether that was expected before approving a two-speed engine upgrade.
- **Root cause & approved two-speed architecture**:
  - In `0.16.23`, opening any `.scad` file evaluated full single-threaded Open CASCADE B-Rep booleans (`SetRunParallel(Standard_False)`), ran `ShapeUpgrade_UnifySameDomain` after every intermediate boolean, fused multi-part user `module`s and `union()` blocks eagerly before cutting, and built circular 2D `offset` profiles by fusing one `gp_Circ` face per boundary vertex.
  - **1. Interactive 3D preview, Customizer updates & `.stl` export (`App/SCADManifold.h`, `App/SCADManifold.cpp`, `Scripts/prepare_manifold.sh`)**:
    - Pinned **Manifold `v3.0.1`** (`98b8142519d35c13e0e25cfa9fd6e3a271403be6`, Apache-2.0) and **Clipper2 `1.5.2`** (`6901921c4be75126d1de60bfd24bd86a61319fd0`, Boost-1.0) compiled directly in Xcode (`-O2 -DMANIFOLD_CROSS_SECTION -DMANIFOLD_PAR=-1`).
    - `SCADDocument.evaluate(...)` now runs exclusively on `SCADManifoldBackend` (`SCADFast*`), producing watertight `CADMesh*` buffers directly from `manifold::Manifold` / `manifold::CrossSection` with zero Open CASCADE calls when opening a `.scad` file, adjusting **Parameters** sliders, editing `.scad` code, or exporting binary `.stl`.
  - **2. Lazy group nodes & on-demand multi-core Open CASCADE `.step` / `.stp` export (`App/SCAD.swift`, `App/SCADShape.cpp`)**:
    - User `module`s and `union()` blocks now stay lazy group nodes (`shape: nil`) instead of eagerly fusing child shapes; `difference()`, `hull()` and `combineNodes` flatten leaf tool shapes directly into a single batch operation.
    - `SCADDocument.export(..., format: .step / .stp)` evaluates `SCADBRepBackend` on demand with multi-threaded booleans/meshing (`SetRunParallel(Standard_True)`), `Clipper2`-accelerated complex 2D `offset`/`projection`/`minkowski` (while preserving exact analytical `gp_Circ` cylindrical fillet surfaces on simple `<= 12`-edge profiles), and `ShapeUpgrade_UnifySameDomain` deferred once per exported leaf inside `SCADSceneExportSTEP`.
  - **Regression coverage (`Tests/SCADTests.swift`)**: Added `testComplexMultiHoleEnclosureEvaluatesFastViaManifoldAndExportsSTEPAndSTL` (**85 total tests**).
- **Performance measurements (native Linux `g++ -O2` benchmark on scalloped `offset` + 48-vent + 8-hex-nut + 4-`hull` + `rotate_extrude` enclosure; separate from iPhone hardware)**:
  - **Build 23 (`0.16.23`) OCCT 3D open/preview**: **`51,730.4 ms`** (`51.7 s`, matching Amine's ~1 minute observation on complex `.scad` models).
  - **Build 24 (`0.16.24`) Manifold + Clipper2 3D open/preview**: **`118.23 ms`** (`0.118 s`, median of 5 runs, `9,276` triangles) — **`437.6×` faster** 3D open and slider updates.
  - **Build 24 (`0.16.24`) on-demand optimized OCCT `.step` export**: **`2,038.9 ms`** (`2.04 s`, median of 3 runs, verified via `CADMeshRead` round-trip at `12,396` triangles) — **`25.4×` faster** `.step`/`.stp` export.
- **Build 24 (`0.16.24`) verification**:
  - **Candidate source**: `3eb317b` on `dev/v0.16.0` ([draft PR #22](https://github.com/amine-builds/Newexplorer/pull/22), stacked on [draft PR #21](https://github.com/amine-builds/Newexplorer/pull/21)).
  - **Simulator results**: [Branch run 46448410081](https://github.com/amine-builds/Newexplorer/actions/runs/46448410081) succeeded on Attempt 1 across all **85 tests** (`0` skipped, `0` failed): **84 passed** and **1 expected failure** (`testSystemFilesPickerDeliversSingleFile()`). [PR run 46448428307](https://github.com/amine-builds/Newexplorer/actions/runs/46448428307) on the same commit passed all **81 unit tests** (including all 6 `SCADTests`) and 2 UI tests (`83` passed, `1` expected failure) and stopped on the transient iOS simulator Files-picker delivery drop in `testFolderPickerReturnsExternalDownloadsToPaneBAndReopensAfterRelaunch()`.
  - **Package validation**: `Newexplorer-v0.16.24-unsigned.ipa` ([artifact 15395736526](https://github.com/amine-builds/Newexplorer/actions/runs/46448410081/artifacts/15395736526), `15,854,642` bytes, version `0.16.24`, build `24`, custom `BUNDLE_ID` embedded, `AMSMB2.framework` verified, `Manifold` + `Clipper2` notices verified in `ThirdPartyNotices.txt`, SHA-256 `429445ca0bea23fc4cc8a126312e8175f861bca7547865c60da4e16eaa056b8f`).
  - **Physical device check (next step)**: Install `Newexplorer-v0.16.24-unsigned.ipa` via KravaSigner on iPhone 17 Pro Max (iOS 27.2.1) and verify `.scad` opening time on the same model tested on `0.16.23`, **Parameters** responsiveness, and **Export STEP (`.step`) / STP (`.stp`) / STL (`.stl`)**. Keep PRs #21 and #22 in draft until approved.

### Build 23 (`0.16.23`, superseded by build 24) — OpenSCAD (`.scad`) 3D viewer, Customizer & STEP/STP/STL export (`dev/v0.16.0`)

- **Approved scope**: Amine requested OpenSCAD (`.scad`) support with **3D rendering**, a **3D | Code** switch, in-place text editing, **Customizer parameter controls**, and **Export to `.stl`, `.step`, and `.stp`**. Implemented on stacked milestone branch `dev/v0.16.0` (based on `dev/v0.15.0` at `5945d06` so draft PR [#21](https://github.com/amine-builds/Newexplorer/pull/21) stays untouched until merged).
- **Architecture & changes**:
  - **Open CASCADE B-Rep CSG & STEP/STP exporter (`App/SCADShape.h`, `App/SCADShape.cpp`, `App/CADInternal.h`, `App/CADMesh.cpp`, `App/Model3D.swift`)**:
    - Reuses the existing cached `Vendor/occt` 7.9.3 static toolkits (`Scripts/build_occt.sh` unchanged — zero OCCT rebuild required) and shares `CADGate()` + `CADTriangulateShape()` with `CADMeshRead`.
    - Builds analytical B-Rep solids (`BRepPrimAPI_MakeBox`, `MakeSphere`, `MakeCylinder`, `MakeCone`, `MakePrism`, `MakeRevol`, `GC_MakeCircle`) for smooth CAD surfaces and exact faceted solids when low-poly `$fn` (`3...24`, such as `$fn = 6` hex sockets) is specified.
    - Supports multi-contour 2D polygons with holes, analytical circular/miter 2D `offset`, `projection(cut = true/false)`, twisted/scaled `linear_extrude`, multi-tool fuzzy CSG (`BRepAlgoAPI_Fuse` / `Cut` / `Common` + `ShapeUpgrade_UnifySameDomain`), 2D & 3D `hull`, `minkowski`, `polyhedron`, and `import` of sibling `.stl`/`.3mf`/`.step`/`.iges` files.
    - Exports ISO-10303-21 AP214 `.step` and `.stp` files via `STEPCAFControl_Writer` preserving module part names (`TDataStd_Name`) and RGB surface colors (`XCAFDoc_ColorSurf`).
  - **OpenSCAD parser, evaluator, CoreText `text()` & Customizer (`App/SCAD.swift`)**:
    - Evaluates OpenSCAD expressions, list comprehensions (`for`, `if`, `let`, `each`), user `function` and `module` closures with `children()` and dynamic `$`-variables, CoreText glyph outlines for `text(...)`, sibling `include <...>` / `use <...>` (blocking `../` traversal outside the granted folder), `#`/`%`/`*`/`!` modifiers, and step/recursion cancellation guards.
    - Discovers OpenSCAD Customizer parameters (`/* [Section] */`, `/* [Hidden] */`, `[min:step:max]` sliders, choice lists, toggles, numbers, strings and vectors), recomputes dependent top-level formulas on override, rewrites `.scad` parameter defaults on save, and streams binary `.stl` exports with error propagation and `.NX-` atomic staging.
  - **Viewer & browser UI (`App/SCADView.swift`, `App/Viewer.swift`, `App/TextFile.swift`, `App/Thumbnails.swift`, `App/Browser.swift`)**:
    - `SCADViewController` embeds `Model3DViewController` (including `CADInspector` assembly tree, dimensions and surface point measurement) and `TextPreviewController` beneath a dedicated control bar with **Parameters**, **Export** (`.step`, `.stp`, `.stl`) and **3D | Code**, plus row context-menu **Export 3D model** on local `.scad` files.
  - **Regression coverage (`Tests/SCADTests.swift`)**: Added 5 end-to-end test suites covering `.scad` routing/icons, parametric booleans/extrusions/hull/Customizer overrides & source rewriting, `.step`/`.stp`/`.stl` round-trip verification + non-overwriting unique naming, `include`/`use` + path-traversal blocking, and `SCADViewController` 3D loading (**84 total tests**).
- **Build 23 (`0.16.23`) verification**:
  - **Candidate source**: `4ba2000` on `dev/v0.16.0` ([draft PR #22](https://github.com/amine-builds/Newexplorer/pull/22), stacked on [draft PR #21](https://github.com/amine-builds/Newexplorer/pull/21)).
  - **Native Linux OCCT C++ check**: `App/CADMesh.cpp` + `App/SCADShape.cpp` compiled cleanly under `g++ -std=c++17 -Wall -Wextra -Werror` against Linux OCCT 7.6; verified `Tests/ColoredAssembly.step`, filleted `offset` + `linear_extrude` + `difference` + `$fn=6` hex socket + `rotate_extrude` torus + `hull` + twisted extrusion (`3,340` triangles, `4` assembly parts, `3` RGB color spans), and verified byte-exact triangle/part/color round-trip through `.step` and `.stp` (`SCADSceneExportSTEP` → `CADMeshRead`).
  - **Simulator results**: Both [PR run 46421220837](https://github.com/amine-builds/Newexplorer/actions/runs/46421220837) (Attempt 1) and [branch run 46421133474](https://github.com/amine-builds/Newexplorer/actions/runs/46421133474) (Attempt 2, after a transient simulator Files-picker delivery drop in `testFolderPickerReturnsExternalDownloadsToPaneBAndReopensAfterRelaunch()` on Attempt 1 while all 80 unit tests passed on Attempt 1) succeeded across all **84 tests** (`0` skipped): **83 passed** and **1 expected failure** (`testSystemFilesPickerDeliversSingleFile()`).
  - **Package validation**: `Newexplorer-v0.16.23-unsigned.ipa` ([artifact 15384466484](https://github.com/amine-builds/Newexplorer/actions/runs/46421133474/artifacts/15384466484), `15,598,692` bytes, version `0.16.23`, build `23`, custom `BUNDLE_ID` embedded, `AMSMB2.framework` verified, SHA-256 `4a55e5f2434ce8de42ad63602e0acb93a7fb3fdbd625885c55fe3b2d0296d73e`).
  - **Physical device check (next step)**: Install `Newexplorer-v0.16.23-unsigned.ipa` via KravaSigner on iPhone 17 Pro Max (iOS 27.2.1) and verify `.scad` 3D preview, **3D | Code** toggle, **Parameters** sheet, and **Export STEP (`.step`) / STP (`.stp`) / STL (`.stl`)** (as well as `0.15.22` multi-root Storage review + batch duplicate deletion included in this stacked build). Keep PRs #21 and #22 in draft until approved.

## Prior v0.15 work (`dev/v0.15.0`, draft PR #21)

Amine approved merging stacked PRs [#18](https://github.com/amine-builds/Newexplorer/pull/18) (`0.12.0`), [#19](https://github.com/amine-builds/Newexplorer/pull/19) (`0.13.0`) and [#20](https://github.com/amine-builds/Newexplorer/pull/20) (`0.14.0` build 20) into `main` (`d468d68`) after confirming build 20 fixed the RAR issue on iPhone 17 Pro Max, and selected the **Everyday File-Manager Polish & Bug Sweep** scope for `v0.15.0` on `dev/v0.15.0`.

### Build 21 — Everyday file-manager polish & bug sweep (`dev/v0.15.0`)

- **Preview now & Browse archive (`App/PaneSpot.swift`, `App/Views.swift`, `App/Browser.swift`)**:
  - `SaveToView` (`onOpenURL`) now offers **Preview now** (for incoming files) and **Browse archive** (for a single browsable `.zip`/`.rar`/`.tar`/`.tgz`/`.iso`) without forcing a folder copy first.
  - `Documents/Inbox` temporary copies are discarded only after the viewer closes (or moved into `NX-` temporary workspace when browsing an Inbox archive), while files opened in place from Files retain their `FolderGrant` untouched.
- **Built-in plain-text, config and G-code viewer & editor (`App/TextFile.swift`, `App/Viewer.swift`, `App/Browser.swift`, `App/FileActions.swift`)**:
  - `PlainTextFile` handles `.txt`, `.md`, `.log`, `.cfg`, `.conf`, `.ini`, `.toml`, `.yaml`, `.yml`, `.env`, `.json`, `.jsonl`, `.xml`, `.plist` (XML; binary `bplist00` falls back to Quick Look in the viewer and is rejected before editing), `.csv`, `.tsv`, `.gcode`, `.gco`, `.nc`, `.cnc`, `.scad` and source files up to 10 MB, plus **Edit text** for `.html`/`.htm`/`.svg`.
  - Detects and preserves UTF-8, UTF-8 BOM, UTF-16 LE/BE and ISO-8859-1 (upgrading Latin-1 to UTF-8 if characters outside Latin-1 are added) as well as dominant line endings (`LF`, `CRLF`, `CR`).
  - Saves atomically via `.NX-` staging and `Files.place(..., replacing: true)` inside `Files.write`, preserving the existing file on failure or cancellation. Blocks in-place editing of ephemeral `Documents/Inbox` copies. Adds **New text file** in the pane `⋯` menu and **Edit text** in both `ViewerView` and row context menus.
- **Interactive Storage review (`App/Files.swift`, `App/Views.swift`, `App/Browser.swift`)**:
  - `ScanReport` now ranks the top 25 `largestFiles` and records `groupSizes` alongside `groups`, `emptyFolders` and `reclaimable` (skipping `.NX-` staging items and symbolic links).
  - `ReportView` lets the user tap any duplicate copy or largest file to preview it in `ViewerView`, or confirm deletion of individual files and still-empty folders (`ScanReport.deleteFile` / `ScanReport.deleteEmptyFolder` verify `PaneSpot.path` containment, non-symlink status and directory emptiness before removal, then rescan and reload affected panes).
- **SHA-256 and MD5 checksums (`App/Info.swift`)**:
  - `MediaInfo.checksums(_:)` streams a file once in 1 MB chunks through both `SHA256` and `Insecure.MD5` with `Task.checkCancellation()`.
  - `InfoView` renders `File`/`Image`/`Video` metadata immediately, auto-computes checksums in the background for files up to 64 MB, and offers an on-demand **Calculate SHA-256 and MD5** button above 64 MB, with text selection and context-menu Copy.
- **Bug sweep (`App/FileActions.swift`, `App/ShareRecovery.swift`, `App/Browser.swift`, `App/Locations.swift`, `App/Transfer.swift`)**:
  - **Case-only renames (`readme.txt` → `README.txt`)**: Local `.folder` checks `fileResourceIdentifierKey` to distinguish the same underlying file on case-insensitive APFS from a distinct sibling on case-sensitive volumes, applying atomic `Darwin.rename` (with staged rollback fallback). SMB `.share` checks sibling collisions excluding `entry.name` and runs case-only renames through durable `ShareRecovery.renameCaseOnly` so a mid-rename disconnect restores the original filename. `ShareRecovery.records()` also skips corrupt `.json` files via `compactMap`.
  - **Non-destructive row `Delete…`**: Context-menu **Delete…** uses `Pane.deleteTargets(forContextRow:)` (`[row]`) without overwriting `pane.marked`, preserving active multi-selections across confirmation or cancellation.
  - **`DeepSearch` viewer grouping & same-SMB-folder `Send` guard**: `Pane.viewerSiblings(for:)` groups swipeable subfolder-search files by `Location.sameContainer(as:)` on `homes[id]` rather than `row.note`, and `SendRule.allows` skips offering **Send to** when both panes show the same SMB folder.
  - **1× SMB staging progress**: `Transfer.toShare` stages non-disk sources (archives, Photos, cross-share) with `hooks.meter.cancellationOnly()` so Cancel still aborts staging immediately without double-counting progress bytes before `upload`.
- **Regression coverage (`Tests/DailyPolishTests.swift`)**: Added 8 unit/integration tests in `66b532e` and refined simulator container/disconnect handling in `a11eb92` (cleaning up any test-created `Documents/Inbox` directory so UI tests start with an empty `App files` pane, and exercising both transient single-drop in-line rollback and persistent disconnect + relaunched `ShareRecovery` reconciliation on SMB case-only renames).

### Build 22 (`0.15.22`) — Multi-root Storage review, batch duplicate deletion & build-number version suffix (`dev/v0.15.0`)

- **Physical-device feedback on build 21**: Amine tested build 21 on iPhone 17 Pro Max (iOS 27.2.1, signed with KravaSigner) and confirmed **Preview now / Browse archive**, the **plain-text / config / G-code editor**, **SHA-256 / MD5 checksums**, local **case-only renames**, and **multi-selection preservation on Delete…** all worked (Windows share checks are still pending). He reported two Storage review gaps:
  1. **Find duplicates and empty folders** was unavailable on **On My iPhone** and **iCloud Drive** roots (`.place`), requiring opening an inner folder such as `Downloads` first.
  2. Deleting duplicates one by one was inconvenient when many duplicate files were found; multi-selection with a single **Delete selected** action was requested.
- **Versioning rule (`<major>.<minor>.<build>`)**: Amine requested appending the build number to the end of every app and IPA version (so build `22` is **`0.15.22`**, packaged as `Newexplorer-v0.15.22-unsigned.ipa` in artifact `Newexplorer-v0.15.22-unsigned`). Enforced in `Scripts/generate_project.py`, `Scripts/package_ipa.py`, `.github/workflows/simulator.yml`, `AGENTS.md`, and `DailyPolishTests.testAppVersionEndsWithBuildNumber`.
- **Changes in build 22 (`App/Places.swift`, `App/Files.swift`, `App/Views.swift`, `App/Browser.swift`, `Tests/DailyPolishTests.swift`)**:
  - **Scanning `On My iPhone` and `iCloud Drive` roots**: Added `Places.scanRoots(for:)` and multi-root `ScanReport.scan(_ roots: [ScanRoot])`, enabled **Find duplicates and empty folders** in the `⋯` menu on `.place` locations as well as `.folder`, deduplicated overlapping grants by canonical resolved path so a single file reachable through two grants is never reported as a duplicate of itself, and skipped `.name.icloud` stubs / `.notDownloaded` ubiquitous items (reporting `notDownloaded` separately so `iCloud Drive` scans never trigger unwanted cloud downloads or group stub files).
  - **Multi-select batch deletion in `ReportView`**: Added per-row selection checkboxes across **Identical file contents**, **Largest files** and **Empty folders** alongside tap-to-preview, one-tap **Select extra copies** (`ScanReport.recommendedExtraCopies()`, which keeps one preferred clean original per duplicate group unselected and ticks numbered/copy extras), **Select all empty folders**, an orange warning when all copies in a duplicate group are ticked (`fullySelectedGroupCount`), and a sticky bottom **Delete selected…** bar executing `ScanReport.deleteSelection(files:emptyFolders:in:)` followed by a single rescan and subtree pane reload (`reloadScannedPanes`).
  - **Regression coverage**: Added `testPlaceRootsScanFindsCrossFolderDuplicatesDeduplicatesOverlapsAndSkipsCloudStubs`, `testBatchDeleteSelectionHandlesManyDuplicatesAndNestedEmptyFolders`, and `testAppVersionEndsWithBuildNumber` in `Tests/DailyPolishTests.swift` (**79 total tests**), plus a retry guard on the post-sheet Photos tap in `UITests/LocationChoiceTests.swift`.
- **Build 22 (`0.15.22`) verification**:
  - **Candidate source**: `530bce1` on `dev/v0.15.0` ([draft PR #21](https://github.com/amine-builds/Newexplorer/pull/21)).
  - **Simulator results**: Both [PR run 46402041922](https://github.com/amine-builds/Newexplorer/actions/runs/46402041922) (`78` passed, `1` expected failure) and [branch run 46402034893](https://github.com/amine-builds/Newexplorer/actions/runs/46402034893) (`77` passed, `1` expected failure in `testSystemFilesPickerDeliversSingleFile()`, `1` reported non-blocking simulator warning in `testPhotoFoldersViewerSwipeInfoSendAndArchives()`) succeeded on Attempt 1 across all **79 tests** (`0` skipped).
  - **Package validation**: `Newexplorer-v0.15.22-unsigned.ipa` ([artifact 15374010676](https://github.com/amine-builds/Newexplorer/actions/runs/46402034893/artifacts/15374010676), `13,597,657` bytes, version `0.15.22`, build `22`, custom `BUNDLE_ID` embedded, `AMSMB2.framework` verified, SHA-256 `62f820474dc1aa54d0a912481ad3de39f7f19cbe34357bae4490122c504f11d1`). Supersedes the pre-rename `0.15.0 (22)` run on `f782c60` ([branch run 46389317675](https://github.com/amine-builds/Newexplorer/actions/runs/46389317675)).
  - **Physical device check (next step)**: Install `Newexplorer-v0.15.22-unsigned.ipa` via KravaSigner on iPhone 17 Pro Max (iOS 27.2.1) and verify `Version 0.15.22` in `⚙︎`, **Find duplicates and empty folders** directly on **On My iPhone** and **iCloud Drive** roots, **Select extra copies** + **Delete selected…**, and Windows share checks when convenient. Keep PR #21 in draft until approved.

### Build 21 verification (superseded by build 22)

- **Candidate source**: `a11eb92` on `dev/v0.15.0` ([draft PR #21](https://github.com/amine-builds/Newexplorer/pull/21)).
- **Simulator results**: Both [branch run 46307508860](https://github.com/amine-builds/Newexplorer/actions/runs/46307508860) and [PR run 46307514914](https://github.com/amine-builds/Newexplorer/actions/runs/46307514914) succeeded across all **76 tests** (0 skipped): **74 passed**, **1 expected failure** (`testSystemFilesPickerDeliversSingleFile()`), and **1 reported non-blocking simulator warning** (`testPhotoFoldersViewerSwipeInfoSendAndArchives()`).
- **Package validation**: `Newexplorer-v0.15.0-unsigned.ipa` (`13,564,239` bytes, version `0.15.0`, build `21`, SHA-256 `41009c21bca4718adfd8c87eb44e5ff5344665b7f714c019ffae3dc08d7d8506`).
- **Physical device results**: Amine confirmed on iPhone 17 Pro Max (iOS 27.2.1) that incoming preview/archive browsing, text editor, checksums, local case-only rename, and multi-selection delete worked; Windows share was not tested yet; Storage review needed Place-root support and multi-select batch deletion (addressed in build 22).

## Prior milestones

Builds 1 to 18 are recorded only as short README entries. The problems Amine found and their causes weren't written down then and can't be confirmed now.

### v0.14.0 (merged to `main` at `d468d68`, build 20)

- **Build 20 RAR / non-ASCII archive fix (`ee10231`)**: Replaced `LibArchive.ArchiveReader` wrapper calls with direct `CArchive` readers (`ensureUTF8Locale()` + `archive_entry_pathname_utf8`), single-pass `.NX-` streaming and purgeable-aware APFS free-space checks.
  - **Simulator results**: Both [branch run 46298939624](https://github.com/amine-builds/Newexplorer/actions/runs/46298939624) and [PR run 46298944286](https://github.com/amine-builds/Newexplorer/actions/runs/46298944286) passed all **68 tests**.
  - **Package validation**: `Newexplorer-v0.14.0-unsigned.ipa` (`13,399,748` bytes, build 20, SHA-256 `562a375db66f2087383e0506cd296802c4115aedbfb796813e0200c00442afd4`).
  - **Physical device results**: Amine confirmed on iPhone 17 Pro Max (iOS 27.2.1, signed with KravaSigner) that build 20 fixes opening `SuperMarioMaker2-BASE-NSP-Romsim.com.rar`.
  - **Known limits**: Encrypted RAR headers/entries and multi-volume `.part01.rar` sets remain unsupported by libarchive and surface readable `ExplorerError` messages.
- **Build 19 (`d813b9f`)**: Added persistent favorites, extra tabs, session transfer queue, plain and encrypted 7z/ZIP extraction, and SFTP browser (`Scripts/citadel-sftp-v3.patch`). Superseded by build 20 after physical-device RAR testing.

Development branch `dev/v0.13.0`, candidate build 18, based on build 17 at `73a6234`. STEP uses XDE occurrence labels, inherited colors and model-space coordinates. Tests/ColoredAssembly.step is a synthetic nested assembly with three placed boxes. Check component picking, hide/isolate, Show all, dimensions and surface measurement on iPhone. Device testing is pending.

Previous milestone: v0.12.0 candidate build 17. Baseline is v0.11.0 build 16 at `ca2c62f`. The README contains the release history. AGENTS.md has the shared development rules.

## Verification on the intended device

Install with KravaSigner. Compare the same representative STEP and IGES files on builds 16 and 17, including peak memory, shape counts and appearance. Close a complex CAD load, open another file and confirm the viewer responds. Disconnect Wi-Fi during Replace on a disposable Windows share, reconnect using the same address and account, then verify destination and source contents. Pick a Files folder, relaunch, and export a picture from Photos. Record the device, build, files and results here.

## Engineering evidence

- Five fixtures (STEP box, IGES box, IGES wire, 500-sphere STEP and IGES assemblies) produced byte-identical coordinate buffers against build 16. Assembly counts were 324,000 and 220,000 triangles respectively. Native Linux OCCT 7.8.1 test, separate from the iOS build's OCCT 7.9.3.
- A Swift 5.10.1 Linux harness compared the old and new coordinate lifetimes through CPU-side geometry buffer preparation. Five fresh processes per format and version, alternating order. Median peak RSS was 106.3 to 94.8 MiB for STEP and 93.3 to 86.2 MiB for IGES. SceneKit, GPU and iPhone memory are outside these measurements.
- In-flight native STEP reads returned cancellation when requested at 10, 80 and 150 ms, and the following box opened successfully. OCCT's initial ReadFile call checks the token on return. Do not promise instantaneous interruption in that phase.
- Recovery records are written under Application Support before remote changes. Reconciliation runs on listing the same host, account, share and folder. An ambiguous publication preserves the old item under a visible recovery name. Records from installations before build 17 do not exist.
- Device validation, comparison of rendered output on iPhone and live Windows disconnect checks are pending. Simulator and IPA evidence belongs to the candidate's GitHub Actions run.

First-launch correction: create the recovery directory before enumerating its records. Regression coverage now starts with a missing directory. The previous candidate's PR simulator run passed; its branch run stopped at the system Files folder picker before packaging. Keep both results visible.

## December 13, 2026 — Build 56 prerelease and project site

1.0.56 is an approved **prerelease**. I’ve tested it successfully so far and I’m still testing. The statement above about no device testing was accurate at merge time. No per-feature device test matrix has been supplied. Keep the simulator findings separate from the user report.

- [Run 278](https://github.com/amine-builds/Newexplorer/actions/runs/49145847365) used the commit tagged `build56` (`e68624ba5d4ab6fb0683020ccda1852503992305`). Windows setup ran against a loopback phone fixture. The simulator recorded 281 passes, an expected Files picker failure and a Photos timeout while waiting for a second item in Others. Both jobs succeeded.
- [Published downloads](https://github.com/amine-builds/Newexplorer/releases/tag/build56) reuse the unsigned IPA and the complete Windows setup program from that run. The installer was renamed for clarity. Public bytes matched the original checksums. The separate engine is also inside the IPA and is not the desktop installer.
- The README keeps the current downloads and recent highlights first. Add new build history to CHANGELOG.md and update the README summary. The Pages source is `main/docs`, with static files and `.nojekyll`. Keep links under the case-sensitive `/Newexplorer/` path. The iPhone view is a frame from the build 56 simulator recording. Windows images are from its installed Companion with demo data.
- For a new release, verify the tag, run, per-platform versions and checksums. Publish assets named `NewExplorer-vX.Y.Z-unsigned.ipa` and/or `NewExplorer-Companion-vX.Y.Z-Setup.exe`. The site reads up to 100 public releases, separately selects the highest numeric stable and prerelease versions for each platform, and links additional versions with their own notes. Keep the static buttons, status, dated notes, metadata, installation requirements, screenshots and fallback threshold in docs/site.js aligned with the featured build. Review the README and CHANGELOG links too.
- For documentation-only updates, recheck all workflow events first. The current simulator workflow includes both app jobs on unfiltered pushes and pull requests. Use `[skip ci]` for an approved docs-only push. Never rely on filenames to skip CI. Request a native Pages build separately if needed, then verify the live site, assets, mobile and desktop layouts, dark and light themes, and the no-JavaScript and rate-limit fallbacks. Check the Actions history afterward.

### Public descriptions of Companion and testing

Use first person for my testing notes and development plans. Companion is a standalone Windows file manager. Local operations in **This PC** run without a paired iPhone. Build 56 opens local files, including ZIP, in the associated Windows app. This PC runs Compress to ZIP and Extract here locally. Pairing is relevant for access to iPhone content. Keep SCAD, STEP, STP, RAR and the other supported formats visible in the short product descriptions. Milestone 2 is planned to bring the iPhone file viewer and archive browsing to Companion. Keep the later specialized viewer milestones separate. The next device check is to verify the supported formats inside Companion when that viewer ships.

File access clarification for release notes and support. Keep the IPA filename, display name, version and signed bundle ID distinct. In 0.2.2 (`83d3011`) error 257 affected some Files selections, so file picks temporarily imported copies. In 0.3.0 (`488fc23`) matching the signing profile restored opening originals. App files can remain available even when the picker fails. Test individual files, folder grants and reopening separately. Preserve the per-platform format tables in the README and website when viewers change.
