import XCTest
@testable import Newexplorer

/// Build 84: names that begin with “.NX-” belong to the app, and only a clear yes of a WebDAV server is a yes.
final class HiddenNamesTests: XCTestCase {
    private let spellings = [".NX-notes.txt", ".nx-notes.txt", ".Nx-notes.txt", ".nX-"]

    private func with(_ body: (PlainWebDAVServer, WebDAVSession, URL) async throws -> Void) async throws {
        let server = try PlainWebDAVServer(), local = try Files.workspace()
        defer { server.stop(); try? Files.fm.removeItem(at: local) }
        let session = try await server.start()
        server.forget()
        try await body(server, session, local)
    }
    private func row(_ name: String, isFolder: Bool = false, bytes: Int64? = nil) -> Entry {
        Entry(id: name, name: name, isFolder: isFolder, bytes: bytes, date: nil)
    }
    private func write(_ text: String, _ path: String, in local: URL) throws {
        let file = local.appendingPathComponent(path)
        try Files.fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    private func isRefused(_ what: String, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("\(what) went through")
        } catch { XCTAssertEqual(error.localizedDescription, ReplaceWords.hiddenName, what) }
    }
    private func changes(_ server: PlainWebDAVServer) -> [String] {
        server.requests.map(\.method).filter { !["PROPFIND", "OPTIONS", "GET", "HEAD"].contains($0) }
    }

    func testTheTwoQuestions() {
        for name in spellings { XCTAssertThrowsError(try HiddenNames.refuse(name), name) }
        for name in ["NX-notes.txt", ".NXnotes", "a.NX-notes", "notes.txt", ".", ""] { XCTAssertNoThrow(try HiddenNames.refuse(name), name) }
        XCTAssertEqual(spellings.filter(HiddenNames.isLeftOut), [".NX-notes.txt"], "inside a folder only the app's own spelling")
        XCTAssertEqual(ReplaceWords.hiddenName, "Names that begin with “.NX-” belong to NewExplorer. Please choose another one.")
    }

    // MARK: Typed, and copied to a server

    /// The hidden file of this name is there, and no list shows it.
    func testAHiddenFileOnAServerKeepsItsContents() async throws {
        try await with { server, session, local in
            server.write("/.NX-notes.txt", "keep me")
            server.write("/a.txt", "a")
            server.write("/Other", nil)
            server.write("/Other/.nx-notes.txt", "elsewhere")
            let before = server.files, here = Location.webdav(session, "/")
            let shown = try await session.entries("/").map(\.name).sorted()
            XCTAssertEqual(shown, ["Other", "a.txt"])
            let a = try await session.entries("/").first { $0.name == "a.txt" }!
            for name in spellings {
                try write("mine", name, in: local)
                await isRefused("New folder \(name)") { try await FileActions.perform(.createFolder(name), at: here) }
                await isRefused("New text file \(name)") { try await FileActions.perform(.createFile(name), at: here) }
                await isRefused("Rename \(name)") { try await FileActions.perform(.rename(a, name), at: here) }
                await isRefused("Several at once \(name)") { _ = try await BatchRenameExecutor.execute([(a, name)], at: here) }
                await isRefused("Copy \(name)") {
                    _ = try await Transfer.run(row(name, bytes: 4), from: .local(local), to: here, move: false, hooks: TransferHooks(resolve: { _ in .replace }))
                }
                await isRefused("Move \(name)") {
                    _ = try await Transfer.run(row(name, bytes: 4), from: .local(local), to: here, move: true, hooks: TransferHooks(resolve: { _ in .replace }))
                }
                XCTAssertTrue(Files.fm.fileExists(atPath: local.appendingPathComponent(name).path))
            }
            let other = try await session.entries("/Other").first
            await isRefused("Move on the server") {
                _ = try await Transfer.run(try XCTUnwrap(other), from: .webdav(session, "/Other"), to: here, move: true, hooks: TransferHooks())
            }
            XCTAssertEqual(server.files, before)
            XCTAssertEqual(changes(server), [], "nothing is sent")
        }
    }

    func testTheOtherServersRefuseThemToo() async throws {
        let local = try Files.workspace()
        defer { try? Files.fm.removeItem(at: local) }
        let disk = FATDisk(["/.NX-notes.txt": (Data("keep me".utf8), 100), "/a.txt": (Data("a".utf8), 100)])
        let share = try Share(host: "names-\(UUID().uuidString)", share: "Stick", user: "tester", password: "", backend: disk)
        let a = try await share.entries("/").first { $0.name == "a.txt" }!
        for name in spellings {
            try write("mine", name, in: local)
            await isRefused("New folder \(name)") { try await FileActions.perform(.createFolder(name), at: .share(share, "/")) }
            await isRefused("Rename \(name)") { try await FileActions.perform(.rename(a, name), at: .share(share, "/")) }
            await isRefused("Copy \(name)") {
                _ = try await Transfer.run(row(name, bytes: 4), from: .local(local), to: .share(share, "/"), move: false, hooks: TransferHooks(resolve: { _ in .replace }))
            }
        }
        XCTAssertEqual(disk.contents["/.NX-notes.txt"], Data("keep me".utf8))
        XCTAssertEqual(disk.changes, [])
    }

    func testOnTheIPhone() async throws {
        let local = try Files.workspace()
        defer { try? Files.fm.removeItem(at: local) }
        for name in [".nx-old.txt", "a.txt", "b.txt"] { try write(name, name, in: local) }
        let here = Location.local(local)
        for name in spellings {
            await isRefused("New folder \(name)") { try await FileActions.perform(.createFolder(name), at: here) }
            await isRefused("New text file \(name)") { try await FileActions.perform(.createFile(name), at: here) }
            await isRefused("New text file \(name), with its editor") { _ = try await FileActions.createTextFile(named: name, at: here) }
            await isRefused("Rename \(name)") { try await FileActions.perform(.rename(row("a.txt", bytes: 5), name), at: here) }
            await isRefused("Several at once \(name)") {
                _ = try await BatchRenameExecutor.execute([(row("b.txt", bytes: 5), "c.txt"), (row("a.txt", bytes: 5), name)], at: here)
            }
        }
        func names() throws -> [String] { try Files.fm.contentsOfDirectory(atPath: local.path).sorted() }
        XCTAssertEqual(try names(), [".nx-old.txt", "a.txt", "b.txt"], "nothing has begun")

        var plan = BatchRenamePlan()
        plan.prefix = ".nx-"
        let preview = plan.preview(for: [row("a.txt")], allSiblings: ["a.txt"])
        XCTAssertTrue(preview.hasConflicts)
        XCTAssertEqual(preview.items.first?.conflict, ReplaceWords.hiddenName)

        // Something that has such a name already can get another one, and Undo gives it back. The app's own hidden steps go on.
        _ = try await BatchRenameExecutor.execute([(row("a.txt", bytes: 5), "b.txt"), (row("b.txt", bytes: 5), "a.txt")], at: here)
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("a.txt"), encoding: .utf8), "b.txt")
        try await FileActions.perform(.rename(row(".nx-old.txt"), "old.txt"), at: here)
        let undo = try await FileActions.renameSnapshot(row("old.txt"), in: local, undo: true)
        try await FileActions.perform(.rename(row("old.txt"), ".nx-old.txt"), at: here, pending: undo)
        XCTAssertEqual(try names(), [".nx-old.txt", "a.txt", "b.txt"])
    }

    // MARK: Inside a folder

    /// The copy and the check before a move see it the same way: `.nx-notes.txt` is somebody's own file and arrives. With a `.NX-` thing
    /// in it a folder stays where it is.
    private func moveAFolder(to place: Location, _ kind: String, there: () async throws -> [String: String], changed: () -> Bool) async throws {
        let local = try Files.workspace()
        defer { try? Files.fm.removeItem(at: local) }
        for name in ["Good/.nx-notes.txt", "Good/deep/.Nx-b.txt", "Bad/a.txt", "Bad/deep/.NX-notes.txt"] { try write(name, name, in: local) }
        do {
            _ = try await Transfer.run(row("Bad", isFolder: true), from: .local(local), to: place, move: true, hooks: TransferHooks())
            XCTFail("\(kind): something would be left out")
        } catch { XCTAssertTrue(error.localizedDescription.contains("The original was kept"), "\(kind): \(error.localizedDescription)") }
        XCTAssertFalse(changed(), "\(kind): refused before the copy begins")
        for name in ["Bad/a.txt", "Bad/deep/.NX-notes.txt"] { XCTAssertEqual(try String(contentsOf: local.appendingPathComponent(name), encoding: .utf8), name) }

        _ = try await Transfer.run(row("Good", isFolder: true), from: .local(local), to: place, move: true, hooks: TransferHooks())
        let files = try await there()
        XCTAssertEqual(files, ["/Good/.nx-notes.txt": "Good/.nx-notes.txt", "/Good/deep/.Nx-b.txt": "Good/deep/.Nx-b.txt"], kind)
        XCTAssertFalse(Files.fm.fileExists(atPath: local.appendingPathComponent("Good").path), kind)
    }

    func testAFolderMovesToAnotherWebDAVServer() async throws {
        try await with { server, session, _ in
            try await moveAFolder(to: .webdav(session, "/"), "WebDAV", there: { server.files.filter { $0.value != "folder" } }, changed: { !changes(server).isEmpty })
        }
    }
    func testAFolderMovesToAWindowsShare() async throws {
        let disk = FATDisk([:])
        let share = try Share(host: "moves-\(UUID().uuidString)", share: "Stick", user: "tester", password: "", backend: disk)
        try await moveAFolder(to: .share(share, "/"), "SMB", there: { disk.contents.mapValues { String(decoding: $0, as: UTF8.self) } }, changed: { !disk.changes.isEmpty })
    }

    /// A move in the other direction deletes no folder on a server, so nothing in it is lost either way.
    func testAFolderThatComesFromAServerStaysThere() async throws {
        try await with { server, session, local in
            for name in ["/Photos/.NX-notes.txt", "/Photos/a.txt"] { server.write(name, name) }
            server.write("/Photos", nil)
            let folder = try await session.entries("/").first
            do {
                _ = try await Transfer.run(try XCTUnwrap(folder), from: .webdav(session, "/"), to: .local(local), move: true, hooks: TransferHooks())
                XCTFail("the original stays, and the app says so")
            } catch { XCTAssertTrue(error.localizedDescription.contains("The original was kept"), error.localizedDescription) }
            XCTAssertEqual(server.files["/Photos/.NX-notes.txt"], "/Photos/.NX-notes.txt")
            XCTAssertEqual(changes(server), [])
        }
    }

    // MARK: Which answers are a yes, for the person's own rename and deletion

    /// The folder is read again, and nothing goes out twice. What is there then decides, not the number of the answer.
    func testAnUnclearAnswerToMyOwnRename() async throws {
        let ways: [(way: PlainWebDAVServer.Way, applies: Bool, words: String?)] = [
            (.status(202, applies: false), false, ReplaceWords.renameNotDone("a.txt")), (.status(202, applies: true), true, nil),
            (.status(207, applies: false), false, ReplaceWords.renameNotDone("a.txt")), (.status(207, applies: true), true, nil),
            (.hangsUp(applies: false), false, ReplaceWords.renameNotDone("a.txt")), (.hangsUp(applies: true), true, nil),
            (.status(500, applies: false), false, nil), (.status(500, applies: true), true, nil), (.status(403, applies: false), false, nil)
        ]
        for (way, applies, words) in ways {
            try await with { server, session, _ in
                server.write("/a.txt", "text")
                server.way = { $0.method == "MOVE" ? way : nil }
                do {
                    try await FileActions.perform(.rename(row("a.txt"), "b.txt"), at: .webdav(session, "/"))
                    XCTAssertTrue(applies, "\(way)")
                } catch {
                    XCTAssertFalse(applies, "\(way): \(error.localizedDescription)")
                    if let words { XCTAssertEqual(error.localizedDescription, words, "\(way)") }
                }
                XCTAssertEqual(changes(server), ["MOVE"], "\(way)")
                XCTAssertEqual(server.sent("MOVE").first?.headers["overwrite"], "F")
                XCTAssertEqual(server.files, [applies ? "/b.txt" : "/a.txt": "text"], "\(way)")
            }
        }
        // Only a part of a folder has moved, and a folder that can't be read afterwards.
        try await with { server, session, _ in
            server.write("/Photos", nil)
            server.way = { [weak server] in
                guard $0.method == "MOVE" else { return nil }
                server?.write("/Pictures", nil)
                return .status(207, applies: false)
            }
            do {
                try await FileActions.perform(.rename(row("Photos", isFolder: true), "Pictures"), at: .webdav(session, "/"))
                XCTFail("in part is no yes")
            } catch { XCTAssertEqual(error.localizedDescription, ReplaceWords.renameInPart("Photos", "Pictures")) }
        }
        try await with { server, session, _ in
            server.write("/a.txt", "text")
            server.way = { [weak server] in
                $0.method == "MOVE" ? .status(202, applies: true) : server?.sent("MOVE").isEmpty == false ? .status(503, applies: false) : nil
            }
            do {
                try await FileActions.perform(.rename(row("a.txt"), "b.txt"), at: .webdav(session, "/"))
                XCTFail("nobody knows")
            } catch { XCTAssertEqual(error.localizedDescription, ReplaceWords.renameNotSure("a.txt")) }
            XCTAssertEqual(changes(server), ["MOVE"])
        }
    }

    func testAnUnclearAnswerToMyOwnDelete() async throws {
        let ways: [(way: PlainWebDAVServer.Way, applies: Bool, words: String?)] = [
            (.status(202, applies: false), false, ReplaceWords.stillThere("Photos", inPart: false)), (.status(202, applies: true), true, nil),
            (.status(207, applies: false), false, ReplaceWords.stillThere("Photos", inPart: true)), (.status(207, applies: true), true, nil),
            (.status(201, applies: false), false, ReplaceWords.stillThere("Photos", inPart: false)),
            (.hangsUp(applies: false), false, ReplaceWords.stillThere("Photos", inPart: false)), (.hangsUp(applies: true), true, nil),
            (.status(500, applies: false), false, nil), (.status(423, applies: false), false, nil)
        ]
        for (way, applies, words) in ways {
            try await with { server, session, _ in
                server.write("/Photos", nil)
                server.write("/Photos/a.txt", "text")
                server.write("/b.txt", "text")
                server.way = { $0.path == "/Photos" && $0.method == "DELETE" ? way : nil }
                let rows = try await session.entries("/").sorted { $0.name < $1.name }
                XCTAssertEqual(rows.map(\.name), ["Photos", "b.txt"])
                do {
                    try await FileActions.perform(.delete(rows), at: .webdav(session, "/"))
                    XCTAssertTrue(applies, "\(way)")
                } catch {
                    XCTAssertFalse(applies, "\(way): \(error.localizedDescription)")
                    if let words { XCTAssertEqual(error.localizedDescription, words, "\(way)") }
                }
                // After an item that is still there nothing more is deleted, as before.
                XCTAssertEqual(changes(server), applies ? ["DELETE", "DELETE"] : ["DELETE"], "\(way)")
                XCTAssertEqual(server.files.keys.contains("/Photos/a.txt"), !applies, "\(way)")
                XCTAssertEqual(server.files.keys.contains("/b.txt"), !applies, "\(way)")
            }
        }
    }

    /// Several at once go over hidden names, and those aren't in the list.
    func testSeveralAtOnceWithUnclearAnswers() async throws {
        try await with { server, session, _ in
            for name in ["a.txt", "b.txt"] { server.write("/" + name, name) }
            server.way = { $0.method == "MOVE" ? .status(202, applies: true) : nil }
            let rows = try await session.entries("/")
            _ = try await BatchRenameExecutor.execute(rows.map { ($0, $0.name == "a.txt" ? "b.txt" : "a.txt") }, at: .webdav(session, "/"))
            XCTAssertEqual(server.files, ["/a.txt": "b.txt", "/b.txt": "a.txt"])
            XCTAssertEqual(changes(server), Array(repeating: "MOVE", count: 4))
        }
    }

    /// A move into a free name on the same server.
    func testAMoveOnTheServerWithoutAClearYes() async throws {
        for (way, applies) in [(PlainWebDAVServer.Way.status(202, applies: false), false), (.status(207, applies: false), false), (.hangsUp(applies: false), false),
                               (.status(202, applies: true), true), (.status(201, applies: true), true)] {
            try await with { server, session, _ in
                server.write("/a.txt", "text")
                server.write("/Sub", nil)
                server.way = { $0.method == "MOVE" ? way : nil }
                let file = try await session.entries("/").first { $0.name == "a.txt" }!
                do {
                    _ = try await Transfer.run(file, from: .webdav(session, "/"), to: .webdav(session, "/Sub"), move: true, hooks: TransferHooks())
                    XCTAssertTrue(applies, "\(way)")
                } catch { XCTAssertTrue(error is TransferUncertain, "\(way): \(error)") }
                XCTAssertEqual(server.files[applies ? "/Sub/a.txt" : "/a.txt"], "text", "\(way)")
                XCTAssertEqual(server.files.count, 2)
                XCTAssertEqual(changes(server), ["MOVE"], "\(way)")
            }
        }
    }
}
