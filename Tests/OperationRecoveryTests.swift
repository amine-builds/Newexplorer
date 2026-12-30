import CryptoKit
import XCTest
@testable import Newexplorer

// Build 74 (NX074-01): crash recovery for hidden backups, replacements and batch renames.
// An interruption is simulated by throwing `OperationRecovery.Interrupted` from a checkpoint:
// the operation stops with no rollback, as if the app had been terminated. A new
// `OperationRecovery` on the same record folder stands for the next launch.
final class OperationRecoveryTests: XCTestCase {
    private var cleanup: [URL] = []

    override func tearDown() {
        for url in cleanup { try? FileManager.default.removeItem(at: url) }
        cleanup = []
        super.tearDown()
    }

    private func folder() throws -> URL {
        let url = try Files.workspace()
        cleanup.append(url)
        return url
    }

    private func relaunch(_ journal: URL) -> OperationRecovery { OperationRecovery(directory: journal) }

    private func interrupting(_ journal: URL, at point: String) -> OperationRecovery {
        let recovery = OperationRecovery(directory: journal)
        recovery.checkpoint = { if $0 == point { throw OperationRecovery.Interrupted() } }
        return recovery
    }

    private func digest(_ url: URL) throws -> String {
        var isFolder: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), url.lastPathComponent)
        if !isFolder.boolValue {
            return SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        }
        var parts: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
            parts.append(name + "=" + (try digest(url.appendingPathComponent(name))))
        }
        return SHA256.hash(data: Data(parts.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func names(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    private func records(_ journal: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: journal.path)) ?? []).filter { $0.hasSuffix(".json") }
    }

    private func entry(_ name: String) -> Entry { Entry(id: name, name: name, isFolder: false, bytes: nil, date: nil) }

    // MARK: Replace on this iPhone

    func testLocalReplaceIsFinishedOrUndoneAfterAnInterruptionAtEveryStep() throws {
        let points = ["replace.before-backup", "replace.after-backup", "replace.before-publish", "replace.after-publish",
                      "replace.after-commit", "replace.before-cleanup", "replace.after-cleanup"]
        let published: Set<String> = ["replace.after-publish", "replace.after-commit", "replace.before-cleanup", "replace.after-cleanup"]
        for asFolder in [false, true] {
            for point in points {
                let root = try folder(), elsewhere = try folder(), journal = try folder()
                let final = root.appendingPathComponent(asFolder ? "Pack" : "report.txt")
                let item = elsewhere.appendingPathComponent(asFolder ? "Pack" : "report.txt")
                if asFolder {
                    for url in [final, item] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
                    try Data("old inside".utf8).write(to: final.appendingPathComponent("a.txt"))
                    try Data("new inside!".utf8).write(to: item.appendingPathComponent("a.txt"))
                } else {
                    try Data("old version".utf8).write(to: final)
                    try Data("new version, longer".utf8).write(to: item)
                }
                let oldDigest = try digest(final), newDigest = try digest(item)

                XCTAssertThrowsError(try Files.place(item, at: final, replacing: true, recovery: interrupting(journal, at: point)),
                                     point) { XCTAssertTrue($0 is OperationRecovery.Interrupted, point) }
                // Relaunch, then reopen the folder again.
                for _ in 0..<2 { try relaunch(journal).recoverLocal(in: root) }

                XCTAssertEqual(try names(root), [final.lastPathComponent], point)
                if published.contains(point) {
                    XCTAssertEqual(try digest(final), newDigest, point)
                } else {
                    XCTAssertEqual(try digest(final), oldDigest, point)
                    // The incoming item was never published, so it is still where it was.
                    XCTAssertEqual(try digest(item), newDigest, point)
                }
                XCTAssertEqual(records(journal), [], point)
            }
        }
    }

    /// Build 74 review, finding 1: a folder keeps its file number when something inside it changes, for
    /// example a file still open in another app that is saved after the backup was made. That backup must
    /// not be deleted as the untouched original, on the first recovery or on a later one.
    func testALocalFolderBackupEditedAfterTheMoveIsKeptOverTwoRecoveryPasses() throws {
        for point in ["replace.after-publish", "replace.after-commit", "replace.before-cleanup"] {
            let root = try folder(), elsewhere = try folder(), journal = try folder()
            let final = root.appendingPathComponent("Pack"), item = elsewhere.appendingPathComponent("Pack")
            for url in [final, item] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
            try Data("old inside".utf8).write(to: final.appendingPathComponent("a.txt"))
            try Data("new inside!".utf8).write(to: item.appendingPathComponent("a.txt"))
            // A handle opened on the original child before the replace, like an app editing it.
            let handle = try FileHandle(forWritingTo: final.appendingPathComponent("a.txt"))
            defer { try? handle.close() }

            XCTAssertThrowsError(try Files.place(item, at: final, replacing: true, recovery: interrupting(journal, at: point)),
                                 point) { XCTAssertTrue($0 is OperationRecovery.Interrupted, point) }
            // The edit lands in the hidden backup through the handle, after the move.
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(" and edited later".utf8))
            try handle.close()

            for _ in 0..<2 { try relaunch(journal).recoverLocal(in: root) }

            let kept = try names(root).filter { $0.hasPrefix("Recovered-") }
            XCTAssertEqual(kept.count, 1, point)
            XCTAssertEqual(Set(try names(root)), Set(["Pack"] + kept), point)
            XCTAssertEqual(try String(contentsOf: final.appendingPathComponent("a.txt")), "new inside!", point)
            if let name = kept.first {
                XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(name).appendingPathComponent("a.txt")),
                               "old inside and edited later", point)
            }
            XCTAssertEqual(records(journal), [], point)
        }
    }

    func testAnUnchangedLocalFolderBackupIsStillRemoved() throws {
        let root = try folder()
        let pack = root.appendingPathComponent("Pack")
        try FileManager.default.createDirectory(at: pack.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: pack.appendingPathComponent("inner/b.txt"))
        let before = try ItemIdentity.local(pack)
        XCTAssertNotNil(before.contents)
        XCTAssertTrue(before.proves(try ItemIdentity.local(pack)))
        // A change two levels down is seen.
        try Data("xy".utf8).write(to: pack.appendingPathComponent("inner/b.txt"))
        XCTAssertFalse(before.proves(try ItemIdentity.local(pack)))
    }

    func testLocalReplaceWithoutRoomForTheRecordChangesNothing() throws {
        let root = try folder(), elsewhere = try folder(), journal = try folder()
        let final = root.appendingPathComponent("report.txt"), item = elsewhere.appendingPathComponent("report.txt")
        try Data("old".utf8).write(to: final)
        try Data("new!".utf8).write(to: item)
        let recovery = relaunch(journal)
        recovery.writer = { _, _ in throw POSIXError(.ENOSPC) }

        XCTAssertThrowsError(try Files.place(item, at: final, replacing: true, recovery: recovery)) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC)
        }
        XCTAssertEqual(try names(root), ["report.txt"])
        XCTAssertEqual(try Data(contentsOf: final), Data("old".utf8))
        XCTAssertEqual(try Data(contentsOf: item), Data("new!".utf8))
        XCTAssertEqual(records(journal), [])
    }

    func testLocalReplaceThatRunsOutOfSpaceWhilePublishingKeepsTheOriginal() throws {
        let root = try folder(), elsewhere = try folder(), journal = try folder()
        let final = root.appendingPathComponent("report.txt"), item = elsewhere.appendingPathComponent("report.txt")
        try Data("old".utf8).write(to: final)
        try Data("new!".utf8).write(to: item)
        let recovery = relaunch(journal)
        recovery.checkpoint = { if $0 == "replace.before-publish" { throw POSIXError(.ENOSPC) } }

        XCTAssertThrowsError(try Files.place(item, at: final, replacing: true, recovery: recovery))
        XCTAssertEqual(try names(root), ["report.txt"])
        XCTAssertEqual(try Data(contentsOf: final), Data("old".utf8))
        XCTAssertEqual(try Data(contentsOf: item), Data("new!".utf8))
        XCTAssertEqual(records(journal), [])
    }

    // MARK: Batch rename on this iPhone

    func testBatchRenameIsUndoneOrKeptAfterAnInterruptionBeforeAndAfterEveryRename() async throws {
        let pairs: [(entry: Entry, target: String)] = [(entry("a.txt"), "b.txt"), (entry("b.txt"), "a.txt"), (entry("c.txt"), "d.txt")]
        let contents = ["a.txt": "alpha", "b.txt": "beta, longer", "c.txt": "gamma!"]
        var points: [String] = []
        for index in 0..<3 {
            points += ["rename.before-hide.\(index)", "rename.after-hide.\(index)",
                       "rename.before-publish.\(index)", "rename.after-publish.\(index)"]
        }
        for point in points {
            let root = try folder(), journal = try folder()
            var digests: [String: String] = [:]
            for (name, text) in contents {
                try Data(text.utf8).write(to: root.appendingPathComponent(name))
                digests[name] = try digest(root.appendingPathComponent(name))
            }
            do {
                _ = try await BatchRenameExecutor.execute(pairs, at: .local(root), recovery: interrupting(journal, at: point))
                XCTFail("Not interrupted at \(point)")
            } catch {
                XCTAssertTrue(error is OperationRecovery.Interrupted, point)
            }
            for _ in 0..<2 { try relaunch(journal).recoverLocal(in: root) }

            if point == "rename.after-publish.2" {
                // Every item was published; only the record's last write was lost.
                XCTAssertEqual(try names(root), ["a.txt", "b.txt", "d.txt"], point)
                XCTAssertEqual(try digest(root.appendingPathComponent("b.txt")), digests["a.txt"], point)
                XCTAssertEqual(try digest(root.appendingPathComponent("a.txt")), digests["b.txt"], point)
                XCTAssertEqual(try digest(root.appendingPathComponent("d.txt")), digests["c.txt"], point)
            } else {
                XCTAssertEqual(try names(root), ["a.txt", "b.txt", "c.txt"], point)
                for (name, value) in digests { XCTAssertEqual(try digest(root.appendingPathComponent(name)), value, point) }
            }
            XCTAssertEqual(records(journal), [], point)
        }
    }

    func testBatchRenameWithoutRoomForTheRecordRenamesNothing() async throws {
        let root = try folder(), journal = try folder()
        try Data("alpha".utf8).write(to: root.appendingPathComponent("a.txt"))
        let recovery = relaunch(journal)
        recovery.writer = { _, _ in throw POSIXError(.ENOSPC) }
        do {
            _ = try await BatchRenameExecutor.execute([(entry("a.txt"), "b.txt")], at: .local(root), recovery: recovery)
            XCTFail("Renamed without a record")
        } catch {
            XCTAssertEqual((error as? POSIXError)?.code, .ENOSPC)
        }
        XCTAssertEqual(try names(root), ["a.txt"])
        XCTAssertEqual(records(journal), [])
    }

    func testBatchRenameThatFailsWhilePublishingPutsEveryNameBack() async throws {
        let root = try folder(), journal = try folder()
        try Data("alpha".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("beta!".utf8).write(to: root.appendingPathComponent("b.txt"))
        let recovery = relaunch(journal)
        recovery.checkpoint = { if $0 == "rename.before-publish.1" { throw POSIXError(.ENOSPC) } }
        do {
            _ = try await BatchRenameExecutor.execute([(entry("a.txt"), "b.txt"), (entry("b.txt"), "a.txt")],
                                                      at: .local(root), recovery: recovery)
            XCTFail("Not stopped")
        } catch {
            XCTAssertEqual((error as? POSIXError)?.code, .ENOSPC)
        }
        XCTAssertEqual(try names(root), ["a.txt", "b.txt"])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("a.txt")), Data("alpha".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("b.txt")), Data("beta!".utf8))
        XCTAssertEqual(records(journal), [])
    }

    // MARK: Live operations, unidentified and ambiguous backups, changed destinations

    func testALiveOperationIsNeverRecoveredUnderIt() throws {
        let root = try folder(), journal = try folder()
        let final = root.appendingPathComponent("report.txt")
        try Data("old".utf8).write(to: final)
        let recovery = relaunch(journal)
        let record = OperationRecord.replace(in: .local(root), name: "report.txt", backupPrefix: ".NX-old-",
                                             original: try ItemIdentity.local(final), incoming: nil, launch: recovery.launch)
        try recovery.begin(record)
        try FileManager.default.moveItem(at: final, to: root.appendingPathComponent(record.backup))

        // A listing or another change in the same folder while it runs.
        XCTAssertEqual(try recovery.recoverLocal(in: root), [])
        recovery.sweepLocalOnce()
        XCTAssertEqual(try names(root), [record.backup])
        XCTAssertTrue(recovery.isPending(record.id))

        // Once it stops without finishing, the same launch can settle it.
        recovery.release(record.id)
        XCTAssertEqual(try recovery.recoverLocal(in: root), [.restored("report.txt")])
        XCTAssertEqual(try names(root), ["report.txt"])
        XCTAssertEqual(try Data(contentsOf: final), Data("old".utf8))
    }

    func testUnidentifiedHiddenItemsAndUnreadableRecordsAreLeftAlone() throws {
        let root = try folder(), journal = try folder()
        let strays = [".NX-old-" + UUID().uuidString, ".NX-bak-" + UUID().uuidString, ".NX-rename-" + UUID().uuidString]
        for name in strays { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        try Data("{ not a record".utf8).write(to: journal.appendingPathComponent("broken.json"))
        // A record for an older, unrelated operation in another folder.
        let other = try folder()
        let recovery = relaunch(journal)
        let unrelated = OperationRecord.replace(in: .local(other), name: "x", backupPrefix: ".NX-old-",
                                                original: nil, incoming: nil, launch: UUID())
        try recovery.begin(unrelated)
        recovery.release(unrelated.id)

        for _ in 0..<2 {
            let next = relaunch(journal)
            XCTAssertEqual(try next.recoverLocal(in: root), [])
            next.sweepLocalOnce()
        }
        XCTAssertEqual(try names(root), strays.sorted())
        for name in strays { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), Data(name.utf8)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.appendingPathComponent("broken.json").path))
    }

    func testAChangedDestinationKeepsTheBackupVisible() throws {
        let root = try folder(), elsewhere = try folder(), journal = try folder()
        let final = root.appendingPathComponent("report.txt"), item = elsewhere.appendingPathComponent("report.txt")
        try Data("old".utf8).write(to: final)
        try Data("new!".utf8).write(to: item)
        XCTAssertThrowsError(try Files.place(item, at: final, replacing: true,
                                             recovery: interrupting(journal, at: "replace.before-publish")))
        // Before the next launch, something else is saved under the name.
        try Data("someone else's file".utf8).write(to: final)

        for _ in 0..<2 { try relaunch(journal).recoverLocal(in: root) }
        let listed = try names(root)
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(try Data(contentsOf: final), Data("someone else's file".utf8))
        let recovered = try XCTUnwrap(listed.first { $0.hasPrefix("Recovered-") && $0.hasSuffix("-report.txt") })
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(recovered)), Data("old".utf8))
        XCTAssertFalse(listed.contains { $0.hasPrefix(".NX-") })
        XCTAssertEqual(records(journal), [])
    }

    func testCaseOnlyRenameLeftHiddenIsPutBackUnderAName() throws {
        // APFS usually renames "readme" to "README" in one step; the recorded two-step path runs only
        // when that fails, so this rebuilds what an interruption there leaves behind.
        for published in [false, true] {
            let root = try folder(), journal = try folder()
            let old = root.appendingPathComponent("readme.txt")
            try Data("notes".utf8).write(to: old)
            let step = OperationRecord.RenameStep(original: "readme.txt", hidden: ".NX-rename-" + UUID().uuidString,
                                                  target: "README.txt", identity: try ItemIdentity.local(old))
            try pending(journal, OperationRecord.rename(in: .local(root), steps: [step], launch: UUID()))
            try FileManager.default.moveItem(at: old, to: root.appendingPathComponent(step.hidden))
            if published {
                try FileManager.default.moveItem(at: root.appendingPathComponent(step.hidden),
                                                 to: root.appendingPathComponent("README.txt"))
            }
            for _ in 0..<2 { try relaunch(journal).recoverLocal(in: root) }
            let listed = try names(root)
            XCTAssertEqual(listed, [published ? "README.txt" : "readme.txt"], "\(published)")
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(listed[0])), Data("notes".utf8))
            XCTAssertEqual(records(journal), [])
        }
    }

    // MARK: Remote folders (SFTP and SMB listings show hidden names, but without file numbers)

    private final class FakeFolder: OperationDirectory, @unchecked Sendable {
        struct Down: Error {}
        var files: [String: (identity: ItemIdentity, text: String)]
        var reachable = true
        let caseSensitive: Bool
        init(_ files: [String: (identity: ItemIdentity, text: String)], caseSensitive: Bool = true) {
            self.files = files
            self.caseSensitive = caseSensitive
        }
        func items() async throws -> [OperationItem] {
            guard reachable else { throw Down() }
            return files.map { OperationItem(name: $0.key, identity: $0.value.identity) }
        }
        func rename(_ from: String, to: String) async throws {
            guard reachable, files[to] == nil, let value = files.removeValue(forKey: from) else { throw Down() }
            files[to] = value
        }
        func remove(_ name: String, isFolder: Bool) async throws {
            guard reachable, files.removeValue(forKey: name) != nil else { throw Down() }
        }
        var texts: [String] { files.values.map { $0.text }.sorted() }
    }

    private let scope = OperationScope(kind: "sftp", host: "pc", port: 22, user: "amine", path: "/Docs")
    /// Build 74 review: a WebDAV or Companion listing hides `.NX-` names; only a lookup by name sees them.
    private final class HidingFolder: OperationDirectory, @unchecked Sendable {
        let inner: FakeFolder
        var lookups: [String] = []
        init(_ inner: FakeFolder) { self.inner = inner }
        var caseSensitive: Bool { true }
        func items() async throws -> [OperationItem] { try await inner.items().filter { !$0.name.hasPrefix(".NX-") } }
        func items(naming names: Set<String>) async throws -> [OperationItem] {
            let all = try await inner.items()
            lookups += names.filter { $0.hasPrefix(".NX-") }.sorted()
            return all.filter { !$0.name.hasPrefix(".NX-") || names.contains($0.name) }
        }
        func rename(_ from: String, to: String) async throws { try await inner.rename(from, to: to) }
        func remove(_ name: String, isFolder: Bool) async throws { try await inner.remove(name, isFolder: isFolder) }
    }
    private let davScope = OperationScope(kind: "webdav", host: "https://192.168.1.20:8443/", port: 0, user: "root-a", path: "/Docs")

    func testAWebDAVBackupHiddenFromTheListingIsRestoredByName() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: false, size: 3, modified: 100), new = ItemIdentity(isFolder: false, size: 5, modified: 200)
        let record = OperationRecord.replace(in: davScope, name: "a.txt", backupPrefix: ".NX-bak-", original: old, incoming: new,
                                             launch: UUID())
        try pending(journal, record)
        // Terminated between the two MOVEs: the original is only under its hidden name.
        let remote = HidingFolder(FakeFolder([record.backup: (old, "old"), "b.txt": (new, "other")]))
        let first = try await relaunch(journal).recover(in: davScope, directory: remote)
        let second = try await relaunch(journal).recover(in: davScope, directory: remote)
        XCTAssertEqual(first, [.restored("a.txt")])
        XCTAssertEqual(second, [])
        XCTAssertEqual(remote.inner.files["a.txt"]?.text, "old")
        XCTAssertTrue(remote.lookups.contains(record.backup))
        XCTAssertEqual(records(journal), [])
    }

    func testAWebDAVFolderBackupAfterPublishIsKeptBecauseADateCantProveIt() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: true, modified: 100), new = ItemIdentity(isFolder: true, modified: 200)
        var record = OperationRecord.replace(in: davScope, name: "Pack", backupPrefix: ".NX-bak-", stage: ".NX-dir-1",
                                             original: old, incoming: new, launch: UUID())
        record.committed = true
        try pending(journal, record)
        let remote = HidingFolder(FakeFolder([record.backup: remoteFolder(date: 100, child: "old"),
                                              "Pack": remoteFolder(date: 200, child: "new")]))
        let first = try await relaunch(journal).recover(in: davScope, directory: remote)
        let second = try await relaunch(journal).recover(in: davScope, directory: remote)
        XCTAssertEqual(second, [])
        guard case let .kept(name, recovered)? = first.first, first.count == 1 else { return XCTFail("\(first)") }
        XCTAssertEqual(name, "Pack")
        XCTAssertEqual(remote.inner.files[recovered]?.text, "child.txt=old")
        XCTAssertEqual(remote.inner.files["Pack"]?.text, "child.txt=new")
    }

    func testARecordIsOnlySettledInTheFolderAndServerItWasMadeIn() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: false, size: 3, modified: 100)
        let record = OperationRecord.replace(in: davScope, name: "a.txt", backupPrefix: ".NX-bak-", original: old, incoming: nil,
                                             launch: UUID())
        try pending(journal, record)
        let remote = HidingFolder(FakeFolder([record.backup: (old, "old")]))
        let elsewhere = [
            OperationScope(kind: "webdav", host: "https://192.168.1.21:8443/", port: 0, user: "root-a", path: "/Docs"),
            OperationScope(kind: "webdav", host: "https://192.168.1.20:8443/", port: 0, user: "root-b", path: "/Docs"),
            OperationScope(kind: "webdav", host: "https://192.168.1.20:8443/", port: 0, user: "root-a", path: "/Docs/Sub"),
            OperationScope(kind: "sftp", host: "https://192.168.1.20:8443/", port: 0, user: "root-a", path: "/Docs"),
        ]
        for other in elsewhere {
            let outcome = try await relaunch(journal).recover(in: other, directory: remote)
            XCTAssertEqual(outcome, [], "\(other)")
        }
        XCTAssertEqual(records(journal).count, 1)
        XCTAssertNil(remote.inner.files["a.txt"])
        let home = try await relaunch(journal).recover(in: davScope, directory: remote)
        XCTAssertEqual(home, [.restored("a.txt")])
    }


    private func pending(_ journal: URL, _ record: OperationRecord) throws {
        let recovery = relaunch(journal)
        try recovery.begin(record)
        recovery.release(record.id)
    }

    func testRemoteRenameWithIdenticalLookingItemsLosesNothing() async throws {
        let journal = try folder()
        let same = ItemIdentity(isFolder: false, size: 5, modified: 1_000)
        let record = OperationRecord.rename(in: scope, steps: [
            .init(original: "a", hidden: ".NX-rename-1", target: "b", identity: same),
            .init(original: "b", hidden: ".NX-rename-2", target: "a", identity: same)
        ], launch: UUID())
        try pending(journal, record)
        // Interrupted after the first publish: "a" now stands at "b", "b" is still hidden.
        let remote = FakeFolder(["b": (same, "alpha"), ".NX-rename-2": (same, "bravo")])

        let first = try await relaunch(journal).recover(in: scope, directory: remote)
        let second = try await relaunch(journal).recover(in: scope, directory: remote)
        XCTAssertEqual(second, [])
        XCTAssertEqual(remote.texts, ["alpha", "bravo"])
        XCTAssertFalse(remote.files.keys.contains { $0.hasPrefix(".NX-") })
        guard case let .kept(name, recovered)? = first.first, first.count == 1 else { return XCTFail("\(first)") }
        XCTAssertEqual(name, "b")
        XCTAssertEqual(remote.files[recovered]?.text, "bravo")
        XCTAssertEqual(records(journal), [])
    }

    func testRemoteRenameWithDistinctItemsIsUndone() async throws {
        let journal = try folder()
        let a = ItemIdentity(isFolder: false, size: 5, modified: 1_000), b = ItemIdentity(isFolder: false, size: 6, modified: 1_000)
        let record = OperationRecord.rename(in: scope, steps: [
            .init(original: "a", hidden: ".NX-rename-1", target: "b", identity: a),
            .init(original: "b", hidden: ".NX-rename-2", target: "a", identity: b)
        ], launch: UUID())
        try pending(journal, record)
        let remote = FakeFolder(["b": (a, "alpha"), ".NX-rename-2": (b, "bravo!")])
        for _ in 0..<2 { _ = try await relaunch(journal).recover(in: scope, directory: remote) }
        XCTAssertEqual(remote.files["a"]?.text, "alpha")
        XCTAssertEqual(remote.files["b"]?.text, "bravo!")
        XCTAssertEqual(remote.files.count, 2)
    }

    func testRemoteReplaceThatCannotBeConfirmedKeepsBothVersions() async throws {
        let journal = try folder()
        let same = ItemIdentity(isFolder: false, size: 3, modified: 100)
        var record = OperationRecord.replace(in: scope, name: "report.txt", backupPrefix: ".NX-bak-",
                                             original: same, incoming: same, launch: UUID())
        record.committed = false
        try pending(journal, record)
        let remote = FakeFolder([record.backup: (same, "old"), "report.txt": (same, "new")])
        let outcomes = try await relaunch(journal).recover(in: scope, directory: remote)
        guard case let .kept(_, recovered)? = outcomes.first else { return XCTFail("\(outcomes)") }
        XCTAssertEqual(remote.files["report.txt"]?.text, "new")
        XCTAssertEqual(remote.files[recovered]?.text, "old")
        let again = try await relaunch(journal).recover(in: scope, directory: remote)
        XCTAssertEqual(again, [])
    }

    func testRemoteFolderReplaceKeepsTheStageAndRestoresTheBackup() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: true, modified: 100), staged = ItemIdentity(isFolder: true, modified: 200)
        let record = OperationRecord.replace(in: scope, name: "Pack", backupPrefix: ".NX-bak-", stage: ".NX-dir-1",
                                             original: old, incoming: staged, launch: UUID())
        try pending(journal, record)
        // Interrupted after the old folder moved aside and before the stage took its name.
        // Revision 3: a remote folder's date can't prove its contents, so the stage is kept, not deleted.
        let remote = FakeFolder([record.backup: (old, "old folder"), ".NX-dir-1": (staged, "partial copy")])
        let outcomes = try await relaunch(journal).recover(in: scope, directory: remote)
        guard case let .kept(name, recovered)? = outcomes.first, outcomes.count == 2 else { return XCTFail("\(outcomes)") }
        XCTAssertEqual(name, "Pack")
        XCTAssertEqual(outcomes.last, .restored("Pack"))
        XCTAssertEqual(remote.files.count, 2)
        XCTAssertEqual(remote.files[recovered]?.text, "partial copy")
        XCTAssertEqual(remote.files["Pack"]?.text, "old folder")
        let again = try await relaunch(journal).recover(in: scope, directory: remote)
        XCTAssertEqual(again, [])
    }

    /// Build 84: a later look deletes nothing on a server any more. The old one gets a visible name.
    func testRemoteReplaceCommittedBeforeTheBackupWasRemovedKeepsTheOldOne() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: false, size: 3, modified: 100), new = ItemIdentity(isFolder: false, size: 4, modified: 200)
        var record = OperationRecord.replace(in: scope, name: "report.txt", backupPrefix: ".NX-bak-",
                                             original: old, incoming: new, launch: UUID())
        record.committed = true
        try pending(journal, record)
        let remote = FakeFolder([record.backup: (old, "old"), "report.txt": (new, "new!")])
        let outcomes = try await relaunch(journal).recover(in: scope, directory: remote)
        guard case let .kept(name, recovered)? = outcomes.first, outcomes.count == 1 else { return XCTFail("\(outcomes)") }
        XCTAssertEqual(name, "report.txt")
        XCTAssertEqual(remote.files[recovered]?.text, "old")
        XCTAssertEqual(remote.files["report.txt"]?.text, "new!")
        XCTAssertEqual(remote.files.count, 2)
    }

    func testAnUnavailableFolderKeepsTheRecordForTheNextTry() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: false, size: 3, modified: 100)
        let record = OperationRecord.replace(in: scope, name: "report.txt", backupPrefix: ".NX-bak-",
                                             original: old, incoming: nil, launch: UUID())
        try pending(journal, record)
        let remote = FakeFolder([record.backup: (old, "old")])
        remote.reachable = false
        do {
            _ = try await relaunch(journal).recover(in: scope, directory: remote)
            XCTFail("Recovered an unreachable folder")
        } catch {}
        XCTAssertEqual(records(journal).count, 1)
        remote.reachable = true
        let outcomes = try await relaunch(journal).recover(in: scope, directory: remote)
        XCTAssertEqual(outcomes, [.restored("report.txt")])
        XCTAssertEqual(remote.files["report.txt"]?.text, "old")
        XCTAssertEqual(records(journal), [])
    }

    // MARK: Revision 2 (CX validation findings)

    func testAChangedStagingFolderIsKeptOverTwoRecoveryPasses() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: true, modified: 100), staged = ItemIdentity(isFolder: true, modified: 200)
        let record = OperationRecord.replace(in: scope, name: "Pack", backupPrefix: ".NX-bak-", stage: ".NX-dir-1",
                                             original: old, incoming: staged, launch: UUID())
        try pending(journal, record)
        // Something changed the staging folder after it was recorded.
        let changed = ItemIdentity(isFolder: true, modified: 999)
        let remote = FakeFolder([record.backup: (old, "old folder"), ".NX-dir-1": (changed, "changed copy")])
        let first = try await relaunch(journal).recover(in: scope, directory: remote)
        let second = try await relaunch(journal).recover(in: scope, directory: remote)
        XCTAssertEqual(second, [])
        guard case let .kept(name, recovered)? = first.first else { return XCTFail("\(first)") }
        XCTAssertEqual(name, "Pack")
        XCTAssertEqual(first.last, .restored("Pack"))
        XCTAssertFalse(first.contains { if case .discardedStage = $0 { return true } else { return false } })
        XCTAssertEqual(remote.files[recovered]?.text, "changed copy")
        XCTAssertEqual(remote.files["Pack"]?.text, "old folder")
        XCTAssertEqual(remote.files.count, 2)
        XCTAssertEqual(records(journal), [])
    }

    func testAStagingFolderThatWasNeverIdentifiedIsKept() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: true, modified: 100)
        // Interrupted while uploading: the stage exists but its identity was never recorded.
        let record = OperationRecord.replace(in: scope, name: "Pack", backupPrefix: ".NX-bak-", stage: ".NX-dir-1",
                                             original: old, incoming: nil, launch: UUID())
        try pending(journal, record)
        let remote = FakeFolder(["Pack": (old, "old folder"), ".NX-dir-1": (ItemIdentity(isFolder: true), "partial copy")])
        for _ in 0..<2 { _ = try await relaunch(journal).recover(in: scope, directory: remote) }
        XCTAssertEqual(remote.texts, ["old folder", "partial copy"])
        XCTAssertEqual(remote.files["Pack"]?.text, "old folder")
        XCTAssertTrue(remote.files.keys.contains { $0.hasPrefix("Recovered-") && $0.hasSuffix("-Pack") })
        XCTAssertFalse(remote.files.keys.contains { $0.hasPrefix(".NX-") })
        XCTAssertEqual(records(journal), [])
    }

    func testASizeOnlyMatchNeverRemovesTheOriginalBackup() async throws {
        // The CX case: the item at the name has the incoming size but no date, so the publish is unproven.
        for finalSize in [Int64(4), 10] {
            let journal = try folder()
            let old = ItemIdentity(isFolder: false, size: 3, modified: 100)
            let new = ItemIdentity(isFolder: false, size: 4, modified: 200)
            let record = OperationRecord.replace(in: scope, name: "report.txt", backupPrefix: ".NX-bak-",
                                                 original: old, incoming: new, launch: UUID())
            try pending(journal, record)
            let remote = FakeFolder([record.backup: (old, "old"),
                                     "report.txt": (ItemIdentity(isFolder: false, size: finalSize), "at the name")])
            let first = try await relaunch(journal).recover(in: scope, directory: remote)
            let second = try await relaunch(journal).recover(in: scope, directory: remote)
            XCTAssertEqual(second, [], "\(finalSize)")
            guard case let .kept(_, recovered)? = first.first, first.count == 1 else { return XCTFail("\(first)") }
            XCTAssertEqual(remote.files[recovered]?.text, "old", "\(finalSize)")
            XCTAssertEqual(remote.files["report.txt"]?.text, "at the name", "\(finalSize)")
            XCTAssertEqual(remote.files.count, 2, "\(finalSize)")
            XCTAssertEqual(records(journal), [], "\(finalSize)")
        }
    }

    func testACommittedReplaceKeepsABackupThatMatchesOnlyBySize() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: false, size: 3, modified: 100), new = ItemIdentity(isFolder: false, size: 4, modified: 200)
        var record = OperationRecord.replace(in: scope, name: "report.txt", backupPrefix: ".NX-bak-",
                                             original: old, incoming: new, launch: UUID())
        record.committed = true
        try pending(journal, record)
        let remote = FakeFolder([record.backup: (ItemIdentity(isFolder: false, size: 3), "old?"), "report.txt": (new, "new!")])
        for _ in 0..<2 { _ = try await relaunch(journal).recover(in: scope, directory: remote) }
        XCTAssertEqual(remote.texts, ["new!", "old?"])
        XCTAssertEqual(remote.files["report.txt"]?.text, "new!")
        XCTAssertFalse(remote.files.keys.contains { $0.hasPrefix(".NX-") })
    }

    func testIdentityProofNeedsMoreThanOneMatchingDetail() {
        let file = ItemIdentity(isFolder: false, size: 4, modified: 200)
        XCTAssertTrue(file.proves(file))
        XCTAssertFalse(ItemIdentity(isFolder: false, size: 4).proves(file))
        XCTAssertFalse(file.proves(ItemIdentity(isFolder: false, size: 4)))
        XCTAssertFalse(ItemIdentity(isFolder: false, modified: 200).proves(file))
        XCTAssertFalse(ItemIdentity(isFolder: false, size: 5, modified: 200).proves(file))
        XCTAssertTrue(ItemIdentity(isFolder: false, inode: 7).proves(ItemIdentity(isFolder: false, size: 9, inode: 7)))
        XCTAssertFalse(ItemIdentity(isFolder: false, size: 4, modified: 200, inode: 7).proves(
            ItemIdentity(isFolder: false, size: 4, modified: 200, inode: 8)))
        // Revision 3: a folder's date alone never proves it is unchanged.
        XCTAssertFalse(ItemIdentity(isFolder: true, modified: 200).proves(ItemIdentity(isFolder: true, modified: 200)))
        XCTAssertFalse(ItemIdentity(isFolder: true).proves(ItemIdentity(isFolder: true)))
        // Build 74 review: a folder's file number alone no longer proves it; its contents must match too.
        XCTAssertFalse(ItemIdentity(isFolder: true, inode: 7).proves(ItemIdentity(isFolder: true, inode: 7)))
        XCTAssertTrue(ItemIdentity(isFolder: true, inode: 7, contents: "a").proves(ItemIdentity(isFolder: true, inode: 7, contents: "a")))
        XCTAssertFalse(ItemIdentity(isFolder: true, inode: 7, contents: "a").proves(ItemIdentity(isFolder: true, inode: 7, contents: "b")))
        XCTAssertFalse(ItemIdentity(isFolder: true, inode: 7, contents: "a").proves(ItemIdentity(isFolder: true, inode: 7)))
    }

    func testALostReplyAfterTheServerMovedTheOriginalKeepsTheRecord() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: false, size: 3, modified: 100), new = ItemIdentity(isFolder: false, size: 4, modified: 200)
        let recovery = relaunch(journal)
        let record = OperationRecord.replace(in: scope, name: "report.txt", backupPrefix: ".NX-bak-",
                                             original: old, incoming: new, launch: recovery.launch)
        try recovery.begin(record)
        // The server renamed the original to the backup name, then the connection dropped before the reply.
        let remote = FakeFolder(["report.txt": (old, "old"), "moved.txt": (new, "new!")])
        try await remote.rename("report.txt", to: record.backup)
        remote.reachable = false
        // What Transfer does when that rename throws: settle from a listing, which can't be read now.
        let settled = await recovery.settle(record, directory: remote)
        XCTAssertFalse(settled)
        XCTAssertTrue(recovery.isPending(record.id))
        XCTAssertEqual(records(journal).count, 1)

        // Relaunch with the server back, then reopen the folder again.
        remote.reachable = true
        let first = try await relaunch(journal).recover(in: scope, directory: remote)
        let second = try await relaunch(journal).recover(in: scope, directory: remote)
        XCTAssertEqual(first, [.restored("report.txt")])
        XCTAssertEqual(second, [])
        XCTAssertEqual(remote.files["report.txt"]?.text, "old")
        XCTAssertEqual(remote.files["moved.txt"]?.text, "new!")
        XCTAssertEqual(remote.files.count, 2)
        XCTAssertEqual(records(journal), [])
    }

    func testALostReplyIsSettledAtOnceWhenTheFolderCanBeRead() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: false, size: 3, modified: 100)
        let recovery = relaunch(journal)
        let record = OperationRecord.replace(in: scope, name: "report.txt", backupPrefix: ".NX-bak-",
                                             original: old, incoming: nil, launch: recovery.launch)
        try recovery.begin(record)
        let remote = FakeFolder(["report.txt": (old, "old")])
        try await remote.rename("report.txt", to: record.backup)
        let settled = await recovery.settle(record, directory: remote)
        XCTAssertTrue(settled)
        XCTAssertEqual(remote.files["report.txt"]?.text, "old")
        XCTAssertEqual(remote.files.count, 1)
        XCTAssertEqual(records(journal), [])
        let again = try await relaunch(journal).recover(in: scope, directory: remote)
        XCTAssertEqual(again, [])
    }

    // MARK: Revision 3 (CX validation r2: a folder's date doesn't change when a file inside it is edited)

    /// One remote folder: its own date, and the bytes of the file inside it.
    private func remoteFolder(date: Double, child: String) -> (identity: ItemIdentity, text: String) {
        (ItemIdentity(isFolder: true, modified: date), "child.txt=" + child)
    }

    func testAStageWithAnEditedChildAndTheSameFolderDateIsKept() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: true, modified: 100), staged = ItemIdentity(isFolder: true, modified: 200)
        let record = OperationRecord.replace(in: scope, name: "Pack", backupPrefix: ".NX-bak-", stage: ".NX-dir-1",
                                             original: old, incoming: staged, launch: UUID())
        try pending(journal, record)
        // The stage's child was edited in place after it was recorded; the stage's own date stayed 200.
        let remote = FakeFolder([record.backup: remoteFolder(date: 100, child: "original"),
                                 ".NX-dir-1": remoteFolder(date: 200, child: "edited bytes")])
        let first = try await relaunch(journal).recover(in: scope, directory: remote)
        let second = try await relaunch(journal).recover(in: scope, directory: remote)
        XCTAssertEqual(second, [])
        XCTAssertFalse(first.contains { if case .discardedStage = $0 { return true } else { return false } })
        guard case let .kept(_, recovered)? = first.first else { return XCTFail("\(first)") }
        XCTAssertEqual(remote.files[recovered]?.text, "child.txt=edited bytes")
        XCTAssertEqual(remote.files["Pack"]?.text, "child.txt=original")
        XCTAssertEqual(remote.files.count, 2)
        XCTAssertFalse(remote.files.keys.contains { $0.hasPrefix(".NX-") })
        XCTAssertEqual(records(journal), [])
    }

    func testACommittedFolderBackupWithAnEditedChildIsKept() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: true, modified: 100), new = ItemIdentity(isFolder: true, modified: 200)
        var record = OperationRecord.replace(in: scope, name: "Pack", backupPrefix: ".NX-bak-", stage: ".NX-dir-1",
                                             original: old, incoming: new, launch: UUID())
        record.committed = true
        try pending(journal, record)
        // Published and acknowledged, but the backup's child changed while its date stayed 100.
        let remote = FakeFolder([record.backup: remoteFolder(date: 100, child: "edited original"),
                                 "Pack": remoteFolder(date: 200, child: "new")])
        let first = try await relaunch(journal).recover(in: scope, directory: remote)
        let second = try await relaunch(journal).recover(in: scope, directory: remote)
        XCTAssertEqual(second, [])
        guard case let .kept(name, recovered)? = first.first, first.count == 1 else { return XCTFail("\(first)") }
        XCTAssertEqual(name, "Pack")
        XCTAssertEqual(remote.files[recovered]?.text, "child.txt=edited original")
        XCTAssertEqual(remote.files["Pack"]?.text, "child.txt=new")
        XCTAssertEqual(remote.files.count, 2)
        XCTAssertEqual(records(journal), [])
    }

    func testAnUncommittedFolderReplaceWithMatchingDatesKeepsBothFolders() async throws {
        let journal = try folder()
        let old = ItemIdentity(isFolder: true, modified: 100), new = ItemIdentity(isFolder: true, modified: 200)
        let record = OperationRecord.replace(in: scope, name: "Pack", backupPrefix: ".NX-bak-", stage: ".NX-dir-1",
                                             original: old, incoming: new, launch: UUID())
        try pending(journal, record)
        // The stage took the name (its reply may have been lost); both dates match the record.
        let remote = FakeFolder([record.backup: remoteFolder(date: 100, child: "original"),
                                 "Pack": remoteFolder(date: 200, child: "edited new")])
        for _ in 0..<2 { _ = try await relaunch(journal).recover(in: scope, directory: remote) }
        XCTAssertEqual(remote.texts, ["child.txt=edited new", "child.txt=original"])
        XCTAssertEqual(remote.files["Pack"]?.text, "child.txt=edited new")
        XCTAssertFalse(remote.files.keys.contains { $0.hasPrefix(".NX-") })
        XCTAssertEqual(records(journal), [])
    }

    func testAnUncertainUploadFailureKeepsTheStageAndTheOriginal() async throws {
        // What Transfer.swift now does when a folder upload or the move of the original fails:
        // no direct deletion, only a settle from a fresh listing.
        for originalMoved in [false, true] {
            let journal = try folder()
            let recovery = relaunch(journal)
            let old = ItemIdentity(isFolder: true, modified: 100)
            var record = OperationRecord.replace(in: scope, name: "Pack", backupPrefix: ".NX-bak-", stage: ".NX-dir-1",
                                                 original: old, incoming: nil, launch: recovery.launch)
            try recovery.begin(record)
            record.incoming = ItemIdentity(isFolder: true, modified: 200)
            try recovery.update(record)
            let remote = FakeFolder(["Pack": remoteFolder(date: 100, child: "original"),
                                     ".NX-dir-1": remoteFolder(date: 200, child: "edited upload")])
            // The server may have moved the original even though the reply was lost.
            if originalMoved { try await remote.rename("Pack", to: record.backup) }
            let settled = await recovery.settle(record, directory: remote)
            XCTAssertTrue(settled, "\(originalMoved)")
            let again = try await relaunch(journal).recover(in: scope, directory: remote)
            XCTAssertEqual(again, [], "\(originalMoved)")
            XCTAssertEqual(remote.files["Pack"]?.text, "child.txt=original", "\(originalMoved)")
            XCTAssertEqual(remote.texts, ["child.txt=edited upload", "child.txt=original"], "\(originalMoved)")
            XCTAssertFalse(remote.files.keys.contains { $0.hasPrefix(".NX-") }, "\(originalMoved)")
            XCTAssertEqual(records(journal), [], "\(originalMoved)")
        }
    }

    func testRecordsInTheAppContainerSurviveAChangedContainerPath() {
        let documents = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/Inbox")
        let scope = OperationScope.local(documents)
        XCTAssertTrue(scope.path.hasPrefix("~/"), scope.path)
        XCTAssertEqual(scope.localURL?.standardizedFileURL.resolvingSymlinksInPath().path,
                       documents.standardizedFileURL.resolvingSymlinksInPath().path)
    }
}
