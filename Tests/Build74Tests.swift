import Foundation
import XCTest
@testable import Newexplorer

// Build 74 (NX074-04 to 07): remote editor protection. A text file opened from a PC or a server is
// checked before Save; a file that changed or disappeared is not replaced and the edits can be saved
// as a copy. The PC-side changes (safe Send to iPhone, USB photo retries) are tested in Companion's cargo tests.

/// A remote file held in memory, standing in for a PC or a server.
private final class FakeRemote: @unchecked Sendable {
    let lock = NSLock()
    var files: [String: (text: String, revision: Int)] = [:]
    var replaced: [String] = []
    var copies: [String] = []
    var listFails = false
    /// Every write keeps the same date, like edits within one second on a server that lists whole seconds.
    var sameSecond = false
    /// The server lists no dates.
    var noDates = false
    /// Called after every probe, to change the file at a chosen moment.
    var afterProbe: (() -> Void)?

    func stamp(_ name: String, exact: Bool) throws -> RemoteFileStamp {
        let result: RemoteFileStamp = try lock.withLock {
            if listFails { throw ExplorerError("offline") }
            guard let file = files[name] else { return .missing }
            if exact { return .revision("r\(file.revision)") }
            let date = noDates ? nil : Date(timeIntervalSince1970: TimeInterval(1_000 + (sameSecond ? 0 : file.revision * 60)) + 0.25)
            return .listed(bytes: Int64(file.text.utf8.count), date: date)
        }
        let hook = lock.withLock { afterProbe }
        hook?()
        return result
    }
    func write(_ name: String, _ text: String) {
        lock.withLock {
            let next = (files[name]?.revision ?? 0) + 1
            files[name] = (text, next)
        }
    }
    func text(_ name: String) -> String? { lock.withLock { files[name]?.text } }

    func target(_ name: String, exact: Bool) -> RemoteTextTarget {
        RemoteTextTarget(
            name: name, folder: "/",
            probe: { try self.stamp(name, exact: exact) },
            replace: { url, now in
                // Like the Companion: the replace is refused if the revision moved after the check.
                if case let .revision(expected) = now, try self.stamp(name, exact: true) != .revision(expected) {
                    throw ReplaceRefused(name: name)
                }
                self.write(name, try String(contentsOf: url, encoding: .utf8))
                self.lock.withLock { self.replaced.append(name) }
            },
            listNames: { self.lock.withLock { Set(self.files.keys) } },
            uploadNew: { url, copy in
                if self.lock.withLock({ self.files[copy] != nil }) { throw ExplorerError("exists") }
                self.write(copy, try String(contentsOf: url, encoding: .utf8))
                self.lock.withLock { self.copies.append(copy) }
            },
            fetch: { url in
                guard let text = self.text(name) else { throw ExplorerError("missing") }
                try text.write(to: url, atomically: true, encoding: .utf8)
            })
    }

    /// Opens the way the app does: stamp, download, then note what was downloaded.
    func open(_ name: String, exact: Bool) async throws -> RemoteTextTarget {
        let target = self.target(name, exact: exact)
        await target.open()
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("b74-open-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: copy) }
        try (text(name) ?? "").write(to: copy, atomically: true, encoding: .utf8)
        await target.downloaded(copy)
        return target
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

final class Build74Tests: XCTestCase {
    private func edited(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("b74-\(UUID().uuidString).txt")
        try text.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: Stamp checks

    func testSameRevisionPasses() throws {
        XCTAssertNoThrow(try RemoteEdit.check(name: "a.txt", opened: .revision("r1"), now: .revision("r1")))
    }

    func testChangedRevisionIsRefused() {
        XCTAssertThrowsError(try RemoteEdit.check(name: "a.txt", opened: .revision("r1"), now: .revision("r2"))) {
            XCTAssertEqual($0 as? RemoteFileChanged, RemoteFileChanged(name: "a.txt", reason: .changed))
        }
    }

    func testDeletedFileIsRefused() {
        XCTAssertThrowsError(try RemoteEdit.check(name: "a.txt", opened: .revision("r1"), now: .missing)) {
            XCTAssertEqual(($0 as? RemoteFileChanged)?.reason, .deleted)
        }
    }

    /// Build 74 review, finding 4: dates must fall in the same whole second; a second apart is a change.
    func testListedStampNeedsTheSameSecond() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000.4)
        XCTAssertNoThrow(try RemoteEdit.check(name: "a", opened: .listed(bytes: 10, date: date),
                                              now: .listed(bytes: 10, date: Date(timeIntervalSince1970: 1_700_000_000.9))))
        XCTAssertThrowsError(try RemoteEdit.check(name: "a", opened: .listed(bytes: 10, date: date),
                                                  now: .listed(bytes: 10, date: date.addingTimeInterval(0.9))))
        XCTAssertThrowsError(try RemoteEdit.check(name: "a", opened: .listed(bytes: 10, date: date),
                                                  now: .listed(bytes: 10, date: date.addingTimeInterval(5))))
        XCTAssertThrowsError(try RemoteEdit.check(name: "a", opened: .listed(bytes: 10, date: date),
                                                  now: .listed(bytes: 11, date: date)))
    }

    func testUnknownOrEmptyStampIsNeverSavedOver() {
        XCTAssertThrowsError(try RemoteEdit.check(name: "a", opened: nil, now: .revision("r1"))) {
            XCTAssertEqual(($0 as? RemoteFileChanged)?.reason, .unknown)
        }
        XCTAssertThrowsError(try RemoteEdit.check(name: "a", opened: .listed(bytes: nil, date: nil),
                                                  now: .listed(bytes: nil, date: nil))) {
            XCTAssertEqual(($0 as? RemoteFileChanged)?.reason, .unknown)
        }
        // Build 74 review: a size alone, with no dates, no longer counts as the same file.
        XCTAssertThrowsError(try RemoteEdit.check(name: "a", opened: .listed(bytes: 10, date: nil),
                                                  now: .listed(bytes: 10, date: nil))) {
            XCTAssertEqual(($0 as? RemoteFileChanged)?.reason, .unknown)
        }
        XCTAssertThrowsError(try RemoteEdit.check(name: "a", opened: .listed(bytes: 10, date: Date()),
                                                  now: .listed(bytes: 10, date: nil))) {
            XCTAssertEqual(($0 as? RemoteFileChanged)?.reason, .unknown)
        }
    }

    func testStampFromListing() {
        let date = Date(timeIntervalSince1970: 5)
        let rows = [Entry(id: "a.txt", name: "a.txt", isFolder: false, bytes: 3, date: date),
                    Entry(id: "b", name: "b", isFolder: true, bytes: nil, date: nil)]
        XCTAssertEqual(RemoteEdit.stamp(of: "a.txt", in: rows), .listed(bytes: 3, date: date))
        XCTAssertEqual(RemoteEdit.stamp(of: "b", in: rows), .missing)
        XCTAssertEqual(RemoteEdit.stamp(of: "c.txt", in: rows), .missing)
    }

    func testCopyNamesAreFreeAndKeepTheExtension() {
        XCTAssertEqual(RemoteEdit.copyName(for: "notes.txt", taken: ["notes.txt"]), "notes (edited).txt")
        XCTAssertEqual(RemoteEdit.copyName(for: "notes.txt", taken: ["notes.txt", "Notes (Edited).txt"]), "notes (edited 2).txt")
        XCTAssertEqual(RemoteEdit.copyName(for: "Makefile", taken: []), "Makefile (edited)")
        XCTAssertEqual(RemoteEdit.copyName(for: "archive.tar.gz", taken: []), "archive.tar (edited).gz")
    }

    // MARK: Save flow

    func testUnchangedFileIsReplacedAndCanBeSavedAgain() async throws {
        for exact in [true, false] {
            let remote = FakeRemote()
            remote.write("a.txt", "one")
            let target = try await remote.open("a.txt", exact: exact)
            try await target.save(try edited("two"))
            try await target.save(try edited("three"))
            XCTAssertEqual(remote.files["a.txt"]?.text, "three", "exact: \(exact)")
            XCTAssertEqual(remote.replaced.count, 2)
        }
    }

    func testFileChangedOnThePCIsNotReplaced() async throws {
        for exact in [true, false] {
            let remote = FakeRemote()
            remote.write("a.txt", "one")
            let target = try await remote.open("a.txt", exact: exact)
            remote.write("a.txt", "someone else's change")
            do {
                try await target.save(try edited("mine"))
                XCTFail("saved over a changed file")
            } catch let changed as RemoteFileChanged {
                XCTAssertEqual(changed.reason, .changed)
            }
            XCTAssertEqual(remote.files["a.txt"]?.text, "someone else's change")
            XCTAssertTrue(remote.replaced.isEmpty)
        }
    }

    func testDeletedFileIsNotRecreated() async throws {
        let remote = FakeRemote()
        remote.write("a.txt", "one")
        let target = try await remote.open("a.txt", exact: true)
        remote.lock.withLock { remote.files["a.txt"] = nil }
        do {
            try await target.save(try edited("mine"))
            XCTFail("recreated a deleted file")
        } catch let changed as RemoteFileChanged {
            XCTAssertEqual(changed.reason, .deleted)
        }
        XCTAssertNil(remote.files["a.txt"])
    }

    func testStampThatCouldNotBeTakenOnlyAllowsACopy() async throws {
        let remote = FakeRemote()
        remote.write("a.txt", "one")
        remote.listFails = true
        let target = remote.target("a.txt", exact: false)
        await target.open()
        remote.listFails = false
        do {
            try await target.save(try edited("mine"))
            XCTFail("saved without a stamp")
        } catch let changed as RemoteFileChanged {
            XCTAssertEqual(changed.reason, .unknown)
        }
        let copy = try await target.saveCopy(try edited("mine"))
        XCTAssertEqual(copy, "a (edited).txt")
        XCTAssertEqual(remote.files["a.txt"]?.text, "one")
        XCTAssertEqual(remote.files[copy]?.text, "mine")
    }

    func testSaveACopyNeverOverwritesAnEarlierCopy() async throws {
        let remote = FakeRemote()
        remote.write("a.txt", "one")
        remote.write("a (edited).txt", "first copy")
        let target = try await remote.open("a.txt", exact: true)
        remote.write("a.txt", "changed")
        let copy = try await target.saveCopy(try edited("mine"))
        XCTAssertEqual(copy, "a (edited 2).txt")
        XCTAssertEqual(remote.files["a (edited).txt"]?.text, "first copy")
    }

    func testReplaceRefusedByThePCBecomesAChangedFile() async throws {
        // The file changes after the check and before the upload: the PC's refusal is shown the same way.
        let remote = FakeRemote()
        remote.write("a.txt", "one")
        let probes = Counter()
        let target = RemoteTextTarget(
            name: "a.txt", folder: "/",
            probe: { probes.add(); return .revision("r1") },
            replace: { _, _ in throw ReplaceRefused(name: "a.txt") },
            listNames: { [] }, uploadNew: { _, _ in })
        await target.open()
        do {
            try await target.save(try edited("mine"))
            XCTFail("expected a refusal")
        } catch let changed as RemoteFileChanged {
            XCTAssertEqual(changed.reason, .changed)
        }
        XCTAssertEqual(probes.value, 2)
    }

    // MARK: Build 74 review, finding 4

    /// Someone saves an edit of the same length within the same second: the listing can't tell, the
    /// contents can.
    func testAnEqualLengthEditInTheSameSecondIsNotSavedOver() async throws {
        let remote = FakeRemote()
        remote.sameSecond = true
        remote.write("a.txt", "abc")
        let target = try await remote.open("a.txt", exact: false)
        remote.write("a.txt", "xyz")
        do {
            try await target.save(try edited("mine"))
            XCTFail("saved over a changed file")
        } catch let changed as RemoteFileChanged {
            XCTAssertEqual(changed.reason, .changed)
        }
        XCTAssertEqual(remote.text("a.txt"), "xyz")
        let copy = try await target.saveCopy(try edited("mine"))
        XCTAssertEqual(remote.text(copy), "mine")
    }

    func testAServerWithoutDatesOnlyAllowsACopy() async throws {
        let remote = FakeRemote()
        remote.noDates = true
        remote.write("a.txt", "abc")
        let target = try await remote.open("a.txt", exact: false)
        do {
            try await target.save(try edited("mine"))
            XCTFail("saved on size alone")
        } catch let changed as RemoteFileChanged {
            XCTAssertEqual(changed.reason, .unknown)
        }
        XCTAssertEqual(remote.text("a.txt"), "abc")
    }

    func testADeletedAndRecreatedFileWithOtherContentsIsNotSavedOver() async throws {
        let remote = FakeRemote()
        remote.sameSecond = true
        remote.write("a.txt", "abc")
        let target = try await remote.open("a.txt", exact: false)
        remote.lock.withLock { remote.files["a.txt"] = nil }
        remote.write("a.txt", "def")
        do {
            try await target.save(try edited("mine"))
            XCTFail("saved over a recreated file")
        } catch let changed as RemoteFileChanged {
            XCTAssertEqual(changed.reason, .changed)
        }
        XCTAssertEqual(remote.text("a.txt"), "def")
    }

    /// The file changes while it downloads: the editor never had a trustworthy starting point.
    func testAFileThatChangedDuringTheDownloadOnlyAllowsACopy() async throws {
        let remote = FakeRemote()
        remote.write("a.txt", "abc")
        let target = remote.target("a.txt", exact: false)
        await target.open()
        remote.write("a.txt", "abcd")
        await target.downloaded(try edited("abc"))
        do {
            try await target.save(try edited("mine"))
            XCTFail("saved without a trustworthy start")
        } catch let changed as RemoteFileChanged {
            XCTAssertEqual(changed.reason, .unknown)
        }
    }

    /// A write that lands while the contents are compared is caught by the stamp taken after the compare.
    func testAChangeWhileTheContentsAreComparedIsNotSavedOver() async throws {
        let remote = FakeRemote()
        remote.write("a.txt", "abc")
        let target = try await remote.open("a.txt", exact: false)
        let probes = Counter()
        remote.lock.withLock {
            remote.afterProbe = {
                probes.add()
                if probes.value == 1 { remote.write("a.txt", "abcdef") }
            }
        }
        do {
            try await target.save(try edited("mine"))
            XCTFail("saved over a change made during the check")
        } catch let changed as RemoteFileChanged {
            XCTAssertEqual(changed.reason, .changed)
        }
        XCTAssertEqual(remote.text("a.txt"), "abcdef")
    }

    func testEditorRequestCarriesTheCopyAction() {
        let target = FakeRemote().target("a.txt", exact: true)
        let request = TextEditorRequest(url: URL(fileURLWithPath: "/tmp/a.txt"), displayName: "a.txt", remote: target) {}
        XCTAssertNotNil(request.remoteSave)
        XCTAssertNotNil(request.remoteSaveCopy)
        XCTAssertNil(TextEditorRequest(url: URL(fileURLWithPath: "/tmp/a.txt"), keep: nil) {}.remoteSaveCopy)
    }

    // MARK: Safe Send to iPhone (NX074-05), iPhone side

    func testDigestHeaderIsOptionalButMustBeWellFormed() throws {
        XCTAssertNil(try USBUploadDigest.expected(nil))
        let good = String(repeating: "AB", count: 32)
        XCTAssertEqual(try USBUploadDigest.expected(" \(good) "), good.lowercased())
        XCTAssertThrowsError(try USBUploadDigest.expected("abc"))
        XCTAssertThrowsError(try USBUploadDigest.expected(String(repeating: "zz", count: 32)))
    }

    func testStagedCopyIsPublishedOnlyWithTheAnnouncedBytes() throws {
        let staged = try edited("hello")
        // SHA-256 of "hello".
        let right = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        XCTAssertEqual(try USBUploadDigest.sha256Hex(of: staged), right)
        XCTAssertNil(USBUploadDigest.failure(expected: right, staged: staged))
        XCTAssertNil(USBUploadDigest.failure(expected: nil, staged: staged))
        let wrong = String(repeating: "0", count: 64)
        XCTAssertEqual(USBUploadDigest.failure(expected: wrong, staged: staged)?.status, 422)
    }

    // MARK: USB photo retries (NX074-06), iPhone side

    func testPhotoVersionNamesTheExactBytes() throws {
        let a = try edited("photo bytes")
        let b = try edited("photo bytes")
        let c = try edited("photo bytez")
        XCTAssertEqual(try USBPhotoVersion.of(a), try USBPhotoVersion.of(b))
        XCTAssertNotEqual(try USBPhotoVersion.of(a), try USBPhotoVersion.of(c))
        XCTAssertEqual(try USBPhotoVersion.of(a).count, 32)
    }
}
