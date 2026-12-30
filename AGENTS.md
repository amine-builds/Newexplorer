# NewExplorer engineering rules

Read [HANDOVER.md](HANDOVER.md) for current evidence and [CONTRIBUTING.md](CONTRIBUTING.md) for checks. These rules apply to both apps, shared protocols and tooling.

## Start from the right code

1. Inspect the remote default branch, active development branch, open pull requests, relevant tags and local changes. Record the approved base as a full commit SHA. Resolve a mismatch before editing. Preserve unrelated work.
2. Describe scope, risks, acceptance checks and exclusions to the maintainer. Obtain approval before implementation or building. A roadmap entry, old assignment, successful check or review alone grants no authority to publish.
3. Use one `dev/buildNN` branch per build. Start from `main` unless the maintainer selects a specific unmerged predecessor. Pin that exception and check ancestry to avoid dropping work. Never silently rebase a reviewed change onto another base.
4. Keep one implementation owner per task. Have an independent reviewer inspect the diff, affected callers and tests. Recheck subsequent fixes and their consequences. Expand scope only where the evidence leads.

   Plan the work, implement and check it locally, then have the maintainer test the exact build on the phone. Independent review follows passing device tests. Resolve findings and record the decision before any approved release run. Nobody reviews their own change. The maintainer's private records name who does each step.

5. Preserve current behavior, layout and controls outside approved changes. Prioritize file safety, reliability and throughput on iPhone and Windows. When options perform equally well on both, prefer the more portable one. Accept adapters later when the better current implementation is platform-specific. Additional platforms require a separate decision.

## Protect files and device access

- Trace the production entry point through transport, staging, verification, publication and cleanup. Preserve the source on failure, cancellation or uncertain completion, including after relaunch. Never delete the only recoverable copy. Add a regression test for each reproducible defect.
- Capture the PC destination revision before consent and carry it to publication. Test edits and deletion during Replace and Replace All for staged MOVE and chunked commit. Cover a lost final reply racing Cancel.
- Bind resumption to the same peer, authorized root and file revision. Check replies and content before finalizing. Retain integrity checks when optimizing reads.
- Identify iPhones by stable ID. Require the device’s grant for its PC share access and recheck revocation during long operations. The separate shared WebDAV password works only with the explicit compatibility option. Decide the way of a connection once (`Road`), never from an address later. The cable session and self-update need `Road::Cable`.
- Verify SFTP host keys before credentials. Keep the original destination on failure. Renaming a displayed app folder must preserve the grant, physical folder and manual aliases.
- Every error that reaches the screen writes its line: through `NXProblem` in the app, through `fail()` or `why()` in the window's page. Each kind of error that the app makes itself has a fixed word (`NXOwnError`), and a new one gets a reason (`NXWhy`) where the code knows it. `Scripts/check_problem.py` checks all three.
- Keep secrets, signing material and private records out of git. Log allowlisted diagnostic fields only. Exclude arbitrary error text, paths, filenames, pairing codes, tokens and credentials.

## Preserve transfer behavior

- With Advanced off or a default value selected, preserve the relevant Build 75 engine behavior. The initiating app owns each setting. Check both versions, peer, direction, route, engine and single-file or batch scope. Invalidate mismatches. Apply only to subsequent work.
- Use bounded random data in disposable app-owned benchmark directories. Never follow links or overwrite user files. Check SHA-256 manifests and make interrupted cleanup recoverable. Exclude runs with retries, route changes or memory waits from recommendations. Report exclusions.
- For SMB, verify the pinned AMSMB2 patch. Compare each direction with the independent LAN peer. For read-size comparisons, use the same session and payload, verify each pass and record requested and returned sizes. SMB credits can shorten reads. Report whole-file throughput separately from transport speed.

## Review and publish

- Preserve SwiftUI pane identity, accessibility identifiers and dashboard event bindings. Check light and dark appearances, narrow windows and gestures. For archives, verify correct and wrong passwords and extracted bytes. Use `archive_entry_pathname_utf8` with UTF-8 `LC_CTYPE`. Include non-ASCII entry names with an initial `LC_CTYPE=C`.
- Use `Scripts/generate_project.py` for Swift file membership or build-setting changes. Keep versions ending in the build number, packaging assertions, artifact names and both apps synchronized. Run `python3 Scripts/check_version.py` after version edits and before review or push.
- Run the affected checks in [CONTRIBUTING.md](CONTRIBUTING.md) before pushing. Record skipped checks and why. Keep compilation, automated tests, packaging, measurements and physical observations separate.
- Update the short README row, detailed changelog, tests and handover together. Record cause, fix, risks and next check. Keep public version history focused on what changed for users.
- Review the final diff against the approved base. Push only within the approved scope. Merge, tag, release and branch deletion need explicit maintainer authority. Keep existing recovery tags fixed. Before any approved branch deletion verify the complete tip is in `main` and recoverable. Never force-push shared history.
