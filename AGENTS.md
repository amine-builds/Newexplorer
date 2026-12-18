# Working on NewExplorer

For transfer changes run `node Scripts/test_file_batches.cjs` and the locked Companion tests before native CI. Keep diagnostic events free of paths, credentials and arbitrary error text. Check paired app versions when testing scope or revision changes.

For iPhone-to-Companion Replace, keep the revision captured before consent through publication. Test staged MOVE and chunked commit with the destination edited or deleted while the prompt is open. An unconfirmed final reply must preserve the source, even if Cancel arrives at the same time.

Read HANDOVER.md and inspect the current branch, main and open pull requests before editing. Describe the plan to Amine and wait for his OK before building. Make each build on its own `dev/buildNN` branch from `main`; merge only when Amine says so, then tag it `buildNN` and delete the branch. Record each build's problem, cause and fix in HANDOVER.md and a README version entry. Keep working UI and file behavior unless Amine approves a change. Review the diff and test results before merging.

Trace failures through the production entry point. Preserve files on failure or cancellation, including after relaunch. Use a regression test for each reproducible fix. Reuse Scripts/generate_project.py whenever Swift files or build settings change. End every app and IPA version with its build number (`<major>.<minor>.<build>`, such as `0.15.22` for build `22`), and keep the version, build number, packaging assertions, workflow artifact name and README release history in sync.

For visual changes, preserve SwiftUI pane identity, accessibility identifiers and companion dashboard event bindings. Check both appearances and narrow layouts.

Update HANDOVER.md with decisions, evidence, open issues and the next check. Report simulator, package validation, performance measurements and physical device results separately. Device target is iPhone 17 Pro Max, iOS 27.2.1, signed with KravaSigner. Keep signing material and credentials out of git.

For archive changes, exercise both wrong and correct passwords, inspect extracted bytes, read libarchive entry paths as UTF-8 (`archive_entry_pathname_utf8` with `LC_CTYPE` set to UTF-8) and test non-ASCII entry names under `LC_CTYPE = "C"`. For SFTP changes, verify host keys before sending credentials and preserve destination files on transfer failure.


For SMB benchmark changes, use random bounded payloads, measure directions separately, verify the round-trip digest, never replace user files, and keep cleanup recoverable after an interrupted session. Distinguish SMB throughput from raw LAN speed. App-folder naming must never change grants, physical folders or existing manual aliases.

For SMB timing changes, verify the pinned AMSMB2 patch and compare same-direction whole-run timings with the independent LAN peer.

For SMB read-size comparisons, use the same payload and session, verify each pass separately, and compare whole-download times. Record the actual returned size because SMB credits can shorten a read.

For transfer tuning (Build 76), keep the Build 75 values exactly when Advanced is off or a setting is the default, and keep each app the owner of the settings for the copies it starts. Benchmarks use only app-owned test folders with random files and SHA-256 manifests; never point them at a share or a user folder, never follow links, and leave a run that changed route, retried or waited for memory out of any recommendation.

Run `python3 Scripts/check_version.py` after any version change; it compares every version field and must pass before a review packet or a push.

For PC share access (Build 76), authorize each iPhone by its own share grant, never by the shared LAN password alone; the shared password reaches the share only when "Allow other WebDAV apps" is on. Check revocation inside long transfers, not only when a request starts. Match iPhones by phone id, never by name. Keep `from_loopback` only for PC-local endpoints such as self-update.
