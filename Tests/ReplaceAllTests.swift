import XCTest
@testable import Newexplorer

/// Build 84: "Replace all" on a network drive counts only for what was there at the tap and is completely the same.
final class ReplaceAllTests: XCTestCase {
    /// A folder on a server, and somebody else who works in it.
    private struct Place {
        let location: Location
        let tellsNoDates: Bool
        /// Without a text it is a folder. The last value: a file that the server names no date for.
        let write: (String, String?, Bool) async throws -> Void
        let read: () async throws -> [String: String]
    }

    @MainActor private func nextQuestion(_ center: TransferCenter, after last: UUID?) async throws -> TransferCenter.Prompt? {
        for _ in 0..<1000 {
            if let prompt = center.prompt, prompt.id != last { return prompt }
            if !center.running { return nil }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw ExplorerError("no question and no end")
    }

    /// Two folders on the iPhone, so that a second item can have a name that this copy has just written.
    private func local(_ names: [String]) throws -> (URL, [Entry], [String: Location]) {
        let base = try Files.workspace()
        var items: [Entry] = [], homes: [String: Location] = [:]
        for name in names {
            let folder = base.appendingPathComponent((name as NSString).deletingLastPathComponent)
            try Files.fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("from \(name)".utf8).write(to: base.appendingPathComponent(name))
            items.append(Entry(id: name, name: (name as NSString).lastPathComponent, isFolder: false, bytes: Int64("from \(name)".count), date: nil))
            homes[name] = .local(folder)
        }
        return (base, items, homes)
    }

    @MainActor private func play(_ place: Place, _ kind: String) async throws {
        // This copy writes early.txt before the tap, so it stands in the list and is the same later. It isn't what the tap was about.
        var names = ["1/early.txt", "1/a.txt", "1/same.txt", "1/changed.txt", "1/new.txt", "1/folder.txt", "2/a.txt", "2/same.txt", "2/early.txt",
                     "1/free.txt", "2/free.txt"]
        if place.tellsNoDates { names.append("1/nodate.txt") }
        let (base, items, homes) = try local(names)
        defer { try? Files.fm.removeItem(at: base) }
        for name in ["a.txt", "same.txt", "changed.txt", "folder.txt"] { try await place.write(name, "old", false) }
        if place.tellsNoDates { try await place.write("nodate.txt", "old", true) }

        let center = TransferCenter()
        var report: TransferCenter.Report?
        center.start(items, from: .local(base), homes: homes, to: place.location, move: false) { report = $0 }
        let asked = try await nextQuestion(center, after: nil)
        let first = try XCTUnwrap(asked)
        XCTAssertEqual(first.name, "a.txt")
        XCTAssertTrue(first.canReplaceAll)
        let open = try await place.read()
        XCTAssertEqual(open.values.filter { $0 == "old" }.count, place.tellsNoDates ? 5 : 4, "\(kind): nothing changes while the question is open")
        XCTAssertEqual(open.count, place.tellsNoDates ? 6 : 5, kind)

        // Somebody else works in the folder. Then the tap.
        try await place.write("changed.txt", "their words", false)
        try await place.write("new.txt", "their words", false)
        try await place.write("folder.txt", nil, false)
        center.choose(.replace, forAll: true)
        var questions: [String] = [], last = first.id
        while let prompt = try await nextQuestion(center, after: last) {
            questions.append(prompt.name)
            last = prompt.id
            center.choose(.skip, forAll: false)
        }
        XCTAssertEqual(questions, ["changed.txt", "new.txt", "folder.txt", "a.txt", "same.txt", "early.txt", "free.txt"] + (place.tellsNoDates ? ["nodate.txt"] : []), kind)
        var expected = ["a.txt": "from 1/a.txt", "same.txt": "from 1/same.txt", "changed.txt": "their words", "new.txt": "their words",
                        "folder.txt": "folder", "free.txt": "from 1/free.txt", "early.txt": "from 1/early.txt"]
        if place.tellsNoDates { expected["nodate.txt"] = "old" }
        let now = try await place.read()
        XCTAssertEqual(now, expected, kind)
        XCTAssertEqual(report?.done, 4, kind)
        XCTAssertEqual(report?.skipped, questions.count, kind)
        XCTAssertNil(report?.failure, kind)
    }

    @MainActor func testAnotherWebDAVServer() async throws {
        let server = try PlainWebDAVServer()
        defer { server.stop() }
        let session = try await server.start()
        try await play(Place(location: .webdav(session, "/"), tellsNoDates: true,
                             write: { server.write("/" + $0, $1, date: $2 ? -1 : 1_700_000_000) },
                             read: { Dictionary(uniqueKeysWithValues: server.files.map { (String($0.key.dropFirst()), $0.value) }) }), "WebDAV")
    }

    @MainActor func testAWindowsShare() async throws {
        let disk = FATDisk([:])
        let share = try Share(host: "all-\(UUID().uuidString)", share: "Stick", user: "tester", password: "", backend: disk)
        try await play(Place(location: .share(share, "/"), tellsNoDates: true, write: { disk.write("/" + $0, $1, date: $2 ? -1 : 500) }, read: {
            let rows = try await share.entries("/")
            return Dictionary(uniqueKeysWithValues: rows.map { ($0.name, $0.isFolder ? "folder" : String(decoding: disk.contents["/" + $0.name] ?? Data(), as: UTF8.self)) })
        }), "SMB")
    }

    @MainActor func testAnSFTPServer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["NX_SFTP_PORT"].flatMap(Int.init), let key = env["NX_SFTP_KEY"] else {
            throw XCTSkip("Requires the loopback SFTP fixture from Scripts/sftp_test_server.py")
        }
        let session = try await SFTPSession.connect(host: "127.0.0.1", port: port, user: "fixture", auth: .password("simulator-only"), pinnedHostKey: key)
        let folder = "/All-" + UUID().uuidString, local = try Files.workspace()
        defer { try? Files.fm.removeItem(at: local) }
        try await session.createDirectory(atPath: folder)
        try await play(Place(location: .sftp(session, folder), tellsNoDates: false, write: { name, text, _ in
            let path = folder + "/" + name
            if try await session.entries(folder).contains(where: { $0.name == name }) { try await session.removeRecursive(atPath: path, isFolder: false) }
            guard let text else { return try await session.createDirectory(atPath: path) }
            let file = local.appendingPathComponent(name)
            try Data(text.utf8).write(to: file)
            try await session.uploadFile(at: file, toPath: path, replacing: false)
        }, read: {
            var all: [String: String] = [:]
            for row in try await session.entries(folder) {
                let file = local.appendingPathComponent(UUID().uuidString)
                if !row.isFolder { try await session.downloadFile(atPath: folder + "/" + row.name, to: file) }
                all[row.name] = row.isFolder ? "folder" : try String(contentsOf: file, encoding: .utf8)
            }
            return all
        }), "SFTP")
        try? await session.removeRecursive(atPath: folder, isFolder: true)
        await session.disconnect()
    }

    // MARK: Skip, Stop, and a second tap

    @MainActor func testSkipAndStopChangeNothing() async throws {
        for choice in [ConflictChoice.skip, .stop] {
            let server = try PlainWebDAVServer()
            defer { server.stop() }
            let session = try await server.start()
            for name in ["/a.txt", "/b.txt"] { server.write(name, "old") }
            let (base, items, homes) = try local(["1/a.txt", "1/b.txt"])
            defer { try? Files.fm.removeItem(at: base) }
            let center = TransferCenter()
            center.start(items, from: .local(base), homes: homes, to: .webdav(session, "/"), move: true) { _ in }
            _ = try await nextQuestion(center, after: nil)
            center.choose(choice, forAll: true)
            let more = try await nextQuestion(center, after: center.prompt?.id)
            XCTAssertNil(more, "\(choice) counts for all of them, as before")
            XCTAssertEqual(server.files, ["/a.txt": "old", "/b.txt": "old"])
            XCTAssertTrue(server.requests.allSatisfy { ["PROPFIND", "OPTIONS"].contains($0.method) })
            XCTAssertTrue(items.allSatisfy { Files.fm.fileExists(atPath: base.appendingPathComponent($0.id).path) })
        }
    }

    /// A second "Replace all" counts for what is there at the second tap. Nothing more is sent for it: one list before each item, as before.
    @MainActor func testASecondTapCountsForItsOwnList() async throws {
        let server = try PlainWebDAVServer()
        defer { server.stop() }
        let session = try await server.start()
        for name in ["/a.txt", "/b.txt", "/c.txt", "/d.txt"] { server.write(name, "old") }
        let (base, items, homes) = try local(["1/a.txt", "1/b.txt", "1/c.txt", "1/d.txt"])
        defer { try? Files.fm.removeItem(at: base) }
        let center = TransferCenter()
        center.start(items, from: .local(base), homes: homes, to: .webdav(session, "/"), move: false) { _ in }
        let first = try await nextQuestion(center, after: nil)
        for name in ["/b.txt", "/c.txt", "/d.txt"] { server.write(name, "their words") }
        server.forget()
        center.choose(.replace, forAll: true)
        let second = try await nextQuestion(center, after: first?.id)
        XCTAssertEqual(second?.name, "b.txt")
        server.write("/d.txt", "their words", date: 1_700_009_999)
        center.choose(.replace, forAll: true)
        let third = try await nextQuestion(center, after: second?.id)
        XCTAssertEqual(third?.name, "d.txt", "c.txt was the same at the second tap")
        XCTAssertEqual(server.sent("PROPFIND").filter { $0.headers["depth"] == "1" }.count, 3, "one list before each item")
        center.choose(.stop, forAll: false)
        while try await nextQuestion(center, after: third?.id) != nil {}
        XCTAssertEqual(server.files, ["/a.txt": "from 1/a.txt", "/b.txt": "from 1/b.txt", "/c.txt": "from 1/c.txt", "/d.txt": "their words"])
    }

    /// A folder with the same date and another version isn't the one from the tap any more.
    @MainActor func testB84AFolderWithAnotherVersionIsAskedAbout() async throws {
        let server = try PlainWebDAVServer()
        defer { server.stop() }
        let session = try await server.start()
        for name in ["/A", "/B", "/C"] { server.write(name, nil) }
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let items = try ["A", "B", "C"].map { name -> Entry in
            try Files.fm.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true)
            return Entry(id: name, name: name, isFolder: true, bytes: nil, date: nil)
        }
        let center = TransferCenter()
        center.start(items, from: .local(base), to: .webdav(session, "/"), move: false) { _ in }
        let first = try await nextQuestion(center, after: nil)
        XCTAssertEqual(first?.name, "A")
        center.choose(.replace, forAll: false)
        let second = try await nextQuestion(center, after: first?.id)
        XCTAssertEqual(second?.name, "B")
        server.way = { [weak server] in
            // Somebody changes something in C while B is copied.
            if $0.method == "MOVE", $0.path == "/B" { server?.write("/C", nil) }
            return nil
        }
        center.choose(.replace, forAll: true)
        let third = try await nextQuestion(center, after: second?.id)
        XCTAssertEqual(third?.name, "C")
        center.choose(.stop, forAll: false)
        while try await nextQuestion(center, after: third?.id) != nil {}
    }

    // MARK: What is the same

    func testOnlyWhatIsCertainlyTheSameIsCovered() {
        func covered(_ then: ServerLook?, _ now: ServerLook?, _ name: String = "a.txt", item isFolder: Bool = false, ignoresCase: Bool = false) -> Bool {
            func clash(_ rowName: String, _ look: ServerLook?) -> ListedClash {
                ListedClash(name: name, isFolder: isFolder, rows: [ListedName(name: rowName, isFolder: look?.kind == .folder, look: look)], ignoresCase: ignoresCase)
            }
            return clash(name, now).isCovered(by: clash("a.txt", then))
        }
        let file = ServerLook(kind: .file, size: 3, date: 100, number: 7, version: "\"1\"")
        XCTAssertTrue(covered(file, file))
        XCTAssertTrue(covered(file, ServerLook(kind: .file, size: 3, date: 100, number: 8, version: "\"1\"")), "the number doesn't count over time")
        for other in [ServerLook(kind: .file, size: 4, date: 100, version: "\"1\""), ServerLook(kind: .file, size: 3, date: 100.5, version: "\"1\""),
                      ServerLook(kind: .file, size: 3, date: 100, version: "\"2\""), ServerLook(kind: .file, size: 3, date: 100),
                      ServerLook(kind: .folder, size: 3, date: 100, version: "\"1\"")] {
            XCTAssertFalse(covered(file, other), "\(other)")
            XCTAssertFalse(covered(other, file), "\(other)")
        }
        for untold in [ServerLook(kind: .file, size: 3), ServerLook(kind: .file, date: 100), ServerLook(kind: .folder), ServerLook(kind: .link, size: 3, date: 100), nil] {
            XCTAssertFalse(covered(untold, untold), "\(String(describing: untold))")
        }
        let folder = ServerLook(kind: .folder, date: 100)
        XCTAssertTrue(covered(folder, folder, item: true))
        XCTAssertFalse(covered(folder, folder), "a file can't replace a folder, so it is asked for")
        XCTAssertFalse(covered(file, file, item: true))
        XCTAssertTrue(covered(file, file, "A.TXT", ignoresCase: true))
        XCTAssertFalse(covered(file, file, "A.TXT"))
    }

    func testNamesThatThisCopyHasWritten() {
        let written = WrittenNames()
        written.add("Letter.pdf", ignoresCase: true)
        XCTAssertTrue(written.contains("letter.PDF", ignoresCase: true))
        written.add("a.txt", ignoresCase: false)
        XCTAssertTrue(written.contains("a.txt", ignoresCase: false))
        XCTAssertFalse(written.contains("A.txt", ignoresCase: false))
    }
}
