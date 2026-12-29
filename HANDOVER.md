# NewExplorer engineering handover

Updated 29 December 2026. Read [project rules](AGENTS.md) and [verification steps](CONTRIBUTING.md) before editing. See [version history](CHANGELOG.md) for user-visible changes.

## Build 83, local development

Branch `dev/build83`, on top of Build 82, part B (`fc7a6a3`). Part 1 is about copies in pieces between the iPhone and a Companion over slow Wi-Fi (Companion code unchanged). Part 2 updates both apps with eight follow-up repairs on top of `c06aa9a`.

**Problem.** Over Wi-Fi of about 0.5 MB/s the bar stood still for up to half a minute, jumped by 8 MB and said "Waiting for data…" in between. Some pieces were given up after 12 seconds and sent again.

**Cause.** Four pieces of 4 MiB were on their way at once, and the bar counts a piece only when the PC has confirmed it. The first pieces of a copy have 12 seconds, too little for this size on such a link. The speed was measured against the clock, so it fell between two pieces.

| Fix | Where | What to know before changing it |
| --- | --- | --- |
| Pieces that fit the Wi-Fi | `App/PieceSizes.swift` (`NXPieceSizes`, `NXPieceMemory`) | From 128 KiB, always double, up to the plan's size. As many full pieces in a row as there are connections, each answered in under 0.75 s: one size up. One over 2.5 s or no answer in time: 128 KiB. Only the first try of pieces with the current size counts. The next file in the same direction to the same PC starts with the last size for a minute, at most 1 MiB. The size stays fixed over the cable, with a size from Advanced and in a speed test. |
| Upload | `App/WebDAVBackend.swift` (`uploadChunkedParallel`, `sendPieces`, `walkPieces`) | It looks for the cable before it cuts a piece, because the size depends on the route. A piece without an answer that is larger than the current size leaves the memory (`PieceTooLarge`), and `sendPieces` reads its range from the file again. The hash is still made in order. |
| Download | `App/WebDAVBackend.swift` (`downloadParallel`, `RangeLedger`), `NXPieceQueue` | The queue holds the missing ranges, and each connection cuts its next piece when it is free. A piece that is too large goes back to the front. After a break `RangeLedger.missing` names the exact gaps. |
| Speed in the bar | `App/TransferCenter.swift` (`TransferRate`) | A sample only when bytes were added, over 8 s. Between two pieces the speed stays. "Waiting for data…" after 5 s without new bytes. Don't count sent bytes: iOS takes several MB at once for sending, so the bar would run ahead and then stand still. |
| Words in the bar | `App/TransferCenter.swift` (`TransferWay`, `TransferPhase`) | What the copy runs through, the destination first, then the source. "Preparing…" ends when the first piece leaves. |
| Log | `App/Diagnostics.swift`, `App/WebDAVBackend.swift` (`cutPiece`, `endPieces`) | `piece_size` has the size in `bytes` and the connections in `item`: for the first piece of a file, then after a change, at most every 5 s. `retry_io` has the piece's `bytes`. In `transfer_timing`, `chunk_eff` is the size used last, and `chunk_req` stays the plan's. |

Tested on Linux with Swift 6.1, where stand-ins replace Apple's frameworks: the unit tests in `Tests/Build83Tests.swift`, except `testTheDestinationCountsFirstThenTheSource`, and the three older tests with new values. The upload and download functions also ran against a small server with a limited speed:

| Speed of the server | Size it stayed at | Longest pause between two pieces |
| --- | --- | --- |
| 0.2 MB/s | 128 KiB | 2.4 s |
| 0.45 MB/s | 128 KiB | 1.1 s |
| 0.9 MB/s | 256 KiB | 0.6 s |
| 5 MB/s | 1 MiB | 0.5 s |
| 12 MB/s | 4 MiB | 0.8 s |
| 40 MB/s | 4 MiB | 0.3 s |

At these steady speeds no piece was given up. The size of before, 4 MiB, reached 0.12 MB/s for an upload at 0.45 MB/s, because every piece was sent three times. When the server fell from 40 to 0.45 MB/s in the middle, there were several pauses of up to 12 s, not one, because pieces answered late first make the size smaller step by step. Files arrived whole after a held back answer, a dropped connection and a resumed copy.

Not tested: anything on an iPhone, on the simulator or over real Wi-Fi, the speed over the cable, moving between the cable and Wi-Fi during a copy, the longer words in a narrow bar and in the Live Activity. The app and its tests were compiled for iOS, but the tests were not run there, also not the two that go through the real copy functions (`testUploadPiecesGrowOnAQuickLinkAndShrinkOnASlowOne`, `testOverWiFiAFrozenPieceComesAgainInSmallPieces`).

Check first on devices: a video of about 100 MB over slow Wi-Fi in both directions and once over the cable. The bar should move within 3 s and then at least every 3 s, no piece should be given up on a steady link, and the cable should be as fast as with Build 82.

### Part 2

**Problem.** Eight regressions and rough edges found after Build 82B and Build 83, part 1: (1) automatic USB Cable Mode could stop itself and sever an active USB copy when the iPhone locked during trust sync or when a PC paused/ended trust; (2) one unreadable nested folder, a file disappearing mid-walk, or >50,000 folders broke **Info** on a Companion folder; (3) restarting the PC left an open iPhone session answering "Shared folder changed. Reconnect to the PC." to every action even when the shared folder was unchanged; (4) two panes restoring the same moved PC concurrently could fail in the second pane once the first pane replaced the saved entry; (5) Windows Wi-Fi discovery silently rejected PC names with non-ASCII letters/digits without logging; (6) scanning a PC's QR code left older unencrypted HTTP Companion entries for the same host behind; (7) slow Wi-Fi piece answers stepped down one size at a time instead of dropping straight to 128 KiB; (8) "Sent again" counted bytes leaving for the first time after a break, parallel downloads did not recheck `written.missing(size:)` before `fsync`, and `README.md` still said the iPhone does not find a PC at a new address by itself.

**Cause.** (1) `reconcileUSB` stopped automatically whenever `shouldStartUSB` returned false, without checking `connectedPeer`, `pcCopying`, `inBackground`, or separating locked-Keychain absence from disallowed trust; (2) `measure_directory` aborted on nested errors and >50,000 folders without reporting completeness separately; (3) `WebDAVSession` kept an immutable `X-NX-Root` process stamp even though `X-NX-Root-Id` stays stable across restarts; (4) `PCRefinder.reconnect` and `Pane.restore` looked up only the original `SavedWebDAVServer` instance/ID; (5) `discovery::names` allowed only ASCII alphanumerics and `discovery::start` returned silently on `None`; (6) `CompanionPairing.pair` relied solely on certificate-matching cleanup in `rememberConnection`; (7) `NXPieceSizes.answered` called `move(to: at - 1)` on slow answers; (8) `sendPieces` called `NXRunFacts.shared.retried` unconditionally on every missing piece after a break.

| Fix | Where | What to know before changing it |
| --- | --- | --- |
| Automatic USB safety | `App/USBBridge.swift` (`shouldStopAutomaticUSB`, `reconcileUSB`, `reconcileAutomaticStop`) | Stops automatically only when started automatically with `automaticUSB` on, `connectedPeer == nil`, `!pcCopying`, `!inBackground`, and no saved PC has `allowsRoute`. Locked Keychain (`key == nil`) prevents auto-start only, never auto-stop. Deferred stop rechecks when `connectedPeer` clears, `pcCopying` ends, or the app returns to foreground. Manual Stop and the switch work as before. |
| Partial folder measurement | `Companion/src/fs_ops.rs` (`DirMeasure`, `measure_directory`), `Companion/src/server.rs`, `App/Files.swift`, `App/WebDAVBackend.swift`, `App/Transfer.swift` | `/_nx/v1/measure` returns `"complete": true/false` while counting readable items up to 50,000 folders (unreadable target root stays an error). Info displays counts as in 2.0.81; `Transfer.plannedBytes` requires `size.complete` (omitted `complete` from older Companions defaults to `true`). |
| PC restart recovery | `App/WebDAVBackend.swift` (`activeRootStamp`, `refreshedRootStamp`, `refreshRootStamp`, `sameServer`), `App/CompanionRouter.swift` | On `root-changed`, probes the same address with the same certificate and credentials once (coalescing concurrent requests). Accepts the new `X-NX-Root` only for the same Companion PC and same `rootID`; different folder, different PC, or missing `rootID` keeps the refusal message. Running copies pin their starting stamp and pass `refreshRoot: false` on chunks/ranges/commit/MOVE/verification so mid-copy restarts stop safely with no replacement and no partial file under the real name. `sameServer` compares `rootID` + `peerID` when present; `CompanionRouteFacts` reads `activeRootStamp` (or the copy's pinned stamp). |
| Two panes on moved PC | `App/CompanionTrust.swift` (`PCRefinder.currentEntry`, `reconnect`), `App/WebDAVBackend.swift` (`SavedWebDAVServers.entry(forID:)`), `App/Browser.swift` | Follows a moved Companion entry with the same certificate and base path when another pane already updated the address, while preserving forget/revoke checks. |
| Unicode PC names in discovery | `Companion/src/discovery.rs` (`names`, `resolve_names_or_log`, `start`) | Allows any Unicode letter/digit (`is_alphanumeric`), `-`, and `_` up to 63 UTF-8 bytes; refuses dots, slashes, spaces, and control characters; logs one privacy-safe line without the PC name when skipped. |
| QR pairing cleanup | `App/CompanionPairing.swift` (`savePaired`) | After saving succeeds, forgets older Companion entries on the same host that have no pinned certificate; entries pinned to another certificate stay untouched. |
| Fast drop on slow Wi-Fi | `App/PieceSizes.swift` (`answered`), `Tests/Build83Tests.swift` | Slow answers (> 2.5 s) call `move(to: 0)` straight to 128 KiB. |
| Retry bytes, download net, README | `App/USBResumableUploads.swift` (`overlap`, `recordSend`), `App/WebDAVBackend.swift` (`SentRanges`, `verifyDownloadComplete`), `README.md` | `sendPieces` counts only bytes overlapping ranges that already left before; `downloadParallel` checks `written.missing(size:).isEmpty` before `fsync`; `README.md` notes automatic Wi-Fi rediscovery. |

**Open points (not changed in part 2).**

- Windows DNS-SD registration (`Companion/src/discovery.rs`) registers once when Share over Wi-Fi is enabled without re-registering on Windows network/IP changes, and frees Windows' returned `DNS_SERVICE_INSTANCE` copy on completion instead of keeping a collision-renamed instance for deregistration.
- `WebDAVDiscovery.start()` (`App/WebDAVBackend.swift`) deduplicates unordered `NWBrowser.Result` items by `name.lowercased()`, so two services advertising `_newexplorer._tcp` with the same name on a LAN (or one PC on two interfaces) can hide one endpoint from **PCs on this Wi-Fi** and `PCRefinder`. Credentials and saved entries stay protected by TLS certificate pinning.

**Tested (laptop, before device tests).** `check.sh` passed after every commit (iOS Release + Debug Swift compile across 169 files, C++ syntax check, RustSMB tests, Companion web tests, Companion Linux Rust tests, and Companion Windows Rust tests including the new `fs_ops` and `discovery` tests). Pure-Swift unit logic for repairs 2.1, 2.2, 3.1, 3.2, 3.4, 3.5, and 3.6 was also executed red-then-green on Linux Swift.

**Not tested yet.** Live iPhone execution of the new `XCTest` cases (`NX Tests`), real iOS locked-screen Keychain behavior, real PC restart recovery and mid-copy restarts over Wi-Fi/USB, two-pane restore after an IP change on a real network, live Windows DNS-SD with non-ASCII hostnames, narrow/Dynamic Island/Live Activity layouts, and GitHub CI / older iOS simulator runs.

## Build 82, local development

Base c24eda5. The RustSMB lock now participates in both workflow cache keys. Keep the numeric protocol version separate from the commit suffix. NX_BUILD_SUFFIX names the packaged Companion. Only a user action can select a different build at the same version. A hash identifies a build, without implying order. Verify the packaged pair and the exact build after USB reconnection. The release workflow selects artifacts by the run commit and restores the public filenames. CI, device checks and release approval remain separate.

### Part B candidate

Based on local 82A at 3db2a05. Check the exact matching Windows build and phone together. Toggle Share over Wi-Fi, change IP and port, and repeat discovery with two PCs of the same name. Check trust revocation, an old address now occupied by another PC, and cable disconnect during a verified copy. Test mixed selections from Companion with and without folder measurement. Exercise all three animation settings with Reduce Motion, light and dark appearances and narrow layouts. The published Build 81 notes below describe the earlier behavior.

## Build 81, published as 2.0.81

Merged into `main` from `dev/build81-app2`, which began on top of Build 80. The published files come from run 370, see [current evidence](#current-evidence). It is made with Xcode 27.2 for iOS 18.0 and later. The tests run on an iPhone 17 Pro with iOS 27.2, and with `[older ios]` in the message of a push also on iOS 26.5 and iOS 18.6. In the Windows Companion only **Pair over Wi-Fi** in Settings has changed since Build 80.

| Area | Where | What to know before changing it |
| --- | --- | --- |
| 7z with a password | `App/ArchivePassword.swift`, `App/ArchiveTools.swift` (`ArchiveRef`) | The password belongs to the open `ArchiveRef` and is set by `unlock`, which proves it first: with locked names by opening the list, otherwise by unpacking the smallest wanted file into a temporary folder. `ArchiveQuestion` keeps the archive and what comes after it. Never make a second `ArchiveRef` for the password: the end of the first one deletes the copy of an archive from another app. Every way in goes through `Pane.openArchive`, every action on locked files through `Pane.withPassword`. Every way of Send from a list, also a drop and Compare & Sync, goes through `Pane.send`, which settles the folder before it asks for the password. The viewer's own Send doesn't: it refuses a locked file. A tap on a file goes through `Pane.view`, and Copy, Cut and Share go through `Pane.take`: they settle what was tapped in the same way. If another page still lies over the list 3 seconds after the right password, a file or the share sheet doesn't open any more. A copy goes on. |
| Results that come too late | `App/ArchivePassword.swift` (`dropOpening`), `Pane.open` | `opening` changes whenever something opens in the pane, so an archive that was still being read doesn't open over it. A question waits until the page before it has closed, and it goes when a page stays open. |
| Previews of locked pictures | `App/Thumbnails.swift` (`FetchedThumbnailSource`, `forgetOldPictures`) | They live in `ArchiveRef.pictures` and never in `ThumbnailCache` or on the disk. The folder `picture-thumbnails` of earlier builds is deleted once. |
| Name already exists | `App/TransferCenter.swift` (`QuestionTurn`, `QuestionPlace`, `ConflictQuestion`) | The bar looks every 0.1 s what lies over it. It knows its question by the title or the choice "Keep both", asks again at most three times, and only a question that was on the screen counts as Stop. While a viewer is open, only the viewer's bar asks. A new iOS can show questions in another way: run `[older ios]` and the newest one. |
| Questions at their place | `App/Browser.swift` (`deleteQuestion`) | Since iOS 26 a question points to the view it is attached to and hides a choice with the role "cancel". |
| A password stays with its server | `App/Views.swift`, `App/WebDAVBackend.swift` (`SecretOwner`, `applyFound`, `Attempt`, `firstRequest`), `App/SFTPBackend.swift` (`SFTPConnector`) | A tap on a saved or found server empties the secret fields when they were for another address. `SecretOwner` remembers that address, also when its field was emptied. An address that is changed by hand keeps the secret, because a server can get a new address. `SFTPConnector` repeats exactly the try that was refused, with the new key, and never reads the form for it. `Attempt` does the same for "Trust and connect". A token never goes over the network in plain HTTP: `firstRequest` leaves it out there, and the Companion answers "use https" (`refuse_plain`) before it looks at what is in the request. |
| Lists | `App/Browser.swift` (rows, `.id(pane.generation)`), `App/Locations.swift` (`listKeys`) | Rows have no `.id` of their own, every listing has a list of its own, and iOS is asked for the iCloud state only of files that aren't on the iPhone. |
| Pages over a pane | `App/Browser.swift` (`framedPane`, `.disabled(off)`) | SwiftUI switches a page off together with the view it belongs to, so the panes are switched off below their pages. |
| File actions in line | `App/Browser.swift` (`inLine`) | New text file, batch rename, Create ZIP and Extract wait their turn. A deletion that begins while a ZIP is made doesn't wait. |
| iOS 18 to 25 | `Scripts/swift_compatibility.py`, `Scripts/package_ipa.py` | Since Xcode 26 a program for iOS 18 needs `libswiftCompatibilitySpan.dylib` in the app, or it ends at its start there. iOS 26 and later have the library, so newer iPhones never show that it is missing. The script adds it when Xcode didn't, and the packaging step checks it. |
| Words that can be read | `App/Seaglass.swift` | Changes for iOS 27 only. iOS 18 and 26 keep what they had. `greyWhileOff()` belongs to every list whose buttons have symbols. `QuestionRed` colours the red words on all of iOS's questions from one place. It uses `titleTextColor`, a name of UIKit's that isn't official, and looks first whether it is there: if not, iOS's own red stays. In the dark look a question at its button also gets the darker glass of "Increase Contrast" through `traitOverrides`, because no red can be read on the usual one. A new iOS needs a look at one question. |
| Saved passwords | `App/ArchivePassword.swift`, `App/Browser.swift` ("Extract archive") | `.textContentType(.oneTimeCode)` keeps iOS's bubble with a saved password away. It got the first tap on "Open". A simulator has no saved passwords, so only an iPhone shows this. The fields for servers keep iOS's offer. |
| GitHub | `.github/workflows/simulator.yml`, `Scripts/older_ios_tests.py`, `release-assets.yml` | The tests get a Mac first, pictures only with `[pictures]`. On older iOS only the tests of the questions are required, the others warn. The classes with a finger run in the order of the alphabet: `LocationChoiceTests` needs the app as it was installed, so a new class gets a name after it, like `UnpackTouchTests`. On GitHub's Mac XCTest waits a minute after every long press and before the tap in the menu that it opens, and a wait of the app can end a tenth late. So a test looks at the app and doesn't count seconds. On GitHub's simulator a list glides on after a test's finger has left, also when the finger rested before, and not always equally far. So a drag towards a row is short and slow, and the third one goes back. When only one test was red in a complete run, `[only Class/test after <commit>]` in the message of the next push runs this test alone and then makes the app. That run stops when more is new than the test, the documents and this workflow. **Release assets** only tries unless its switch is off, and it never replaces a file. It stops unless the run is a green "iPhone simulator" run with the same files as the tag. Only `docs/`, the `.md` files at the top and this workflow may differ. |

Test helpers, only in Debug builds: `NX_FILES` brings files along, `NX_FOUND` shows found servers, `NX_SLOW_WORK` slows a deletion and the question of a copy down (its value is the seconds before that question, at least 8, and before a deletion, at least 15), and `NX_SCREEN` shows a page for the pictures.

Known limits: the library for 7z can't tell a damaged archive from one with locked names, so both ask for a password. Files with different passwords in one archive: the first right password counts while the archive is open, and the others say so. An archive that is replaced while it is open keeps its old list until it is opened again. When the app is ended while a file from an archive or a server is open, its copy stays in the app's temporary folder until "Clear temporary transfer files" in Settings, and when it is ended during a copy, a hidden unfinished folder stays at the destination. The last drag keeps its tab in memory until the next drag, and with it the password of an open archive. If a later iOS forbids the app to set the red of the questions, such a question could end the app. The Companion doesn't announce itself on the Wi-Fi, so **PCs on this Wi-Fi** stays empty, and a saved PC with a new address isn't found again (`PCRefinder`): its QR code has to be scanned once more.

## Build 80 development build

The 2.0.80 branch `dev/build80` starts at the unmerged [Build 79 tip](https://github.com/amine-builds/Newexplorer/commit/9467870215364c320739da0be5ed1d6e134e6d73), with the maintainer's authority for that branch only. Rust, dashboard and script checks ran on Linux with Rust 1.100.1, and the Companion was typechecked for Windows there. The Swift code was not compiled before the push: it is first compiled by the workflow run. Nothing ran on Windows itself, in Xcode or on a device before the push. Read the result of the push's workflow runs before using their artifacts.

| Area | Where | What to know before changing it |
| --- | --- | --- |
| Starting programs on Windows | `Companion/src/launch.rs`, `Scripts/windows_launch_check.ps1` | The engine forgets the console's handles when it lets go of the console. Before, Windows gave their numbers to later files and sockets, so starting the window could be refused (os error 50 or 6) and the tray opened the old window. Programs start without the engine's handles. |
| One window | `usb_bridge.rs`, `desktop_window.rs`, `windows_tray.rs` | The old backup window and its page are gone. `/` and `/index.html` send the browser to `/app/` without a cookie. Its routes that no window calls now stay in place. |
| Switching to two panes | `App/Browser.swift`, `.github/workflows/pane-switch.yml` | On iOS 27.2 a pane that slides in keeps its native parts (menus, address, search text, rows) blank until the spring settles, 0.917 s. Panes move through `PaneSlide`, an animatable modifier that SwiftUI asks for every step of the spring, so a pane's native parts move with it. This version wasn't measured (the filming run got no Mac); a test on an iPhone decides. If the lag comes back, only its commit is reverted, which brings back the version that puts a pane coming from beside the screen in place at once. |
| Sorting iPhone files in the Companion | `Companion/ui/app.js` (`fiSort`, `fiSetSort`, `sortMenuHTML`) | The order is kept in `UIS.filesSort`, apart from `UIS.files`, which goes when another iPhone connects. A new order sorts what is shown without asking the iPhone. Search results stay limited to 500. |
| Send report | `Companion/src/report.rs`, `nxlog.rs` (`clean_phone_line`), `App/SendReport.swift` | Only fixed fields and words go into the files. The iPhone's `detail` text is dropped. The chosen folder is never created; `LATEST-REPORT.md` is rewritten in place so that Drive keeps one file, and only when it is missing, empty or starts with `# NewExplorer report`. Another file with that name keeps every byte and the answer is 409 `name_taken`. At most 30 dated pairs a day and 150 KB of text. |
| Find the best setting | `optimize.rs`, `testing.rs`, `usb_bridge.rs` (`LeftOut`), `App/TransferBench.swift`, `App/TransferTesting.swift` | Both apps decide the same way with the same words, and a Rust test compares the texts. A speed check comes first and is no run. A run with a piece sent again, a route change, a pause or a wait for memory is cancelled at once. |
| Deleting duplicates | `App/Files.swift` (`ScanReport.fileRevisions`, `isUnchanged`) | The revision of each file (`LocalRevision`, not deep) is noted when it is listed; a file is deleted, or kept as the chosen copy, only if its size, date and revision are still the ones found. No revision means it stays. |
| Save to PC on Windows | `Companion/src/usb_bridge/save_run.rs` (`open_stage`) | The hidden copy is opened with `share_mode(1)`: other programs may read it, but opening it for writing or renaming it fails with os error 32 while the copy runs or is paused. |
| Piece time on slow links | `App/PieceTimeout.swift`, `App/WebDAVBackend.swift` | `base = clamp(3 × piece × connections ÷ speed, 12 … 60)`, doubled for each try only when it is above 12 s, so a normal link keeps the 12 s of before. The media player's `readRange` keeps 12 s. |

How the lag is measured: the `Pane switch` workflow builds the app with a probe that switches between tabs and two panes by itself (`Scripts/pane_switch_probe.py`), films the simulator at 60 frames a second (`Scripts/pane_switch_record.sh`), and `Scripts/pane_switch_measure.py` counts the sharp edges (text and icons) in the lower part of the screen after each switch. The lag is the time until 80 % of the edges of the settled picture are back for good. 0.35 s or less is good, 0.60 s or more means the files were blank.

Check first on devices: the tray opens the window five times in a row, Export diagnostics with File Explorer closed, switching from tabs to two panes on iOS 27.2 in a screen recording, Send report into a Google Drive folder from both apps, and Find the best setting over slow Wi-Fi and over the cable.

Known limits: the timeout on slow links is measured per copy, so the first piece of a copy can still give up after 12 s when no speed is known yet. Send report waits for the PC only while the iPhone app is in front.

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

The 2.0.77 candidate starts at the unmerged [Build 76 documentation tip](https://github.com/amine-builds/Newexplorer/commit/2e44d28eb3338482533a64c3f0409236715548bd). No Build 77 binaries or CI results are implied.

Review the full delta for selection and navigation races, local identity checks at publication and undo, session changes during a preview, and transfer status after interrupted responses. The Windows control reproduced connection resets. Instrumented failures included complete HTTP messages followed by resets. Recheck both denied writes and bodyless reads under parallel load. Verify grant readiness and cold launch with pane B on a signed device.

Use disposable data for sleep, cancellation, revocation, a changed destination and recovery. In Testing, the storage probe reports synchronized write, first read, repeated read and SHA-256 read separately. The transport probe includes round-trip protocol overhead. Keep both separate from verified copy speed. No speed recommendation is available. Profile scrolling before changing rendering.

## Current evidence

| State | Reference | Meaning |
| --- | --- | --- |
| Published | [v2.0.81](https://github.com/amine-builds/Newexplorer/releases/tag/v2.0.81) | A full release, not a prerelease (Amine, 27 December 2026). IPA, Windows installer and checksums. **Release assets** checks that the tag has the same files as the run, apart from documents. Before it: [v2.0.71](https://github.com/amine-builds/Newexplorer/releases/tag/v2.0.71). |
| Files and Companion | [Run 370](https://github.com/amine-builds/Newexplorer/actions/runs/52014142841) at `58c085bf227ec5e908bd95d4596182e9058e3470` | Green. The app, the installer, 343 Companion tests and the one app test that was red in run 369. |
| Complete app tests | [Run 369](https://github.com/amine-builds/Newexplorer/actions/runs/51994424785) at `4aa6ad34bfccd37998078f7800590ae4ab61c9d0`, with the same app code | 734 tests on iOS 27.2, 731 passed. Two of the red ones use Apple's file picker and only warn. The third had a mistake in its own drag, was repaired and passed in run 370. |
| iOS 18.6 and 26.5 | [Run 368](https://github.com/amine-builds/Newexplorer/actions/runs/51976432318) at `5774b6b9198461fe3f2248bc8b88b6f6417fc28d`, before the last small changes to **Add a PC** and the Companion's settings | On each, 688 code tests and 6 with a finger passed. 14 were skipped: 11 need GitHub's test servers, 3 need iOS 27. |
| On an iPhone | iPhone 17 Pro Max, iOS 27.2.1 | 690 code tests passed at `b8f7005`, and all 28 tests with a finger at `4cfba7b`. Later repairs were tried one by one. With Companion 2.0.80 on a Windows PC, 2 GB and 200 small files each way over the cable arrived identical. The published files themselves haven't been tried on devices yet. |

The website's pictures show demo files. The iPhone pages come from the simulator at `dc6be96`, the 3D and 3MF pages from run 370, and **Photos** and **iPhone Files** from the Companion at `58c085b` with the stand-in phone. **This PC** and **Compact** are still from 2.0.71 and look the same in 2.0.81. In run 370 they say **Reconnecting…**, because `Scripts/mock_iphone.py` sends no `phone_id` and no `server_epoch`. With both in its answer to `/_nx_usb/ping` the pages connect. That change to the script is open.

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
