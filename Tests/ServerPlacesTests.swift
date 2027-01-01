import Citadel
import Network
import XCTest
@testable import Newexplorer

/// A folder on a made-up server, in memory. `onRequest` can answer one request in another way.
private final class MadeUpFolder: ServerFolder, @unchecked Sendable {
    struct Thing: Equatable { var look: ServerLook; var text: String }
    enum Way { case refused, lost(done: Bool), ends }

    let kind: ServerKind
    let scope: OperationScope
    var olderScope: OperationScope?
    func path(of name: ServerName) -> String {
        switch name { case let .here(name): return scope.path + "/" + name; case let .path(path): return path }
    }
    func scope(of folder: ServerName) -> OperationScope {
        OperationScope(kind: scope.kind, host: scope.host, port: scope.port, user: scope.user, path: path(of: folder))
    }
    var lastNo: String? { "Access denied." }
    var ignoresCase: Bool { kind == .smb }
    var caseSensitive: Bool { !ignoresCase }
    private let lock = NSLock()
    private var things: [String: Thing]
    private var said: [String] = []
    var onRequest: (@Sendable (String) async -> Way?)?

    init(_ kind: ServerKind = .smb, _ things: [String: Thing] = [:], at path: String = "/" + UUID().uuidString, host: String = "server") {
        self.kind = kind
        self.things = things
        scope = OperationScope(kind: "made-up", host: host, port: 0, user: "", path: path)
    }

    static func file(_ text: String, _ date: Double = 100) -> Thing {
        Thing(look: ServerLook(kind: .file, size: Int64(text.utf8.count), date: date), text: text)
    }
    static func folder(_ text: String, version: String? = nil) -> Thing { Thing(look: ServerLook(kind: .folder, date: 100, version: version), text: text) }

    var texts: [String: String] { lock.withLock { things.mapValues(\.text) } }
    var requests: [String] { lock.withLock { said } }
    func put(_ name: String, _ thing: Thing?) { lock.withLock { things[name] = thing } }
    func thing(_ name: String) -> Thing? { lock.withLock { things[name] } }

    private func name(_ name: ServerName) -> String {
        let path = path(of: name), own = scope.path + "/"
        return path.hasPrefix(own) ? String(path.dropFirst(own.count)) : path
    }
    private func way(_ request: String) async throws -> Way? {
        lock.withLock { said.append(request) }
        let way = await onRequest?(request)
        if case .ends? = way { throw OperationRecovery.Interrupted() }
        return way
    }

    func look(at place: ServerName) async throws -> ServerSight {
        let name = name(place)
        if try await way("look " + name) != nil { return .noAnswer }
        return thing(name).map { .thing($0.look) } ?? .nothing
    }
    func rename(_ from: ServerName, to: String) async throws -> ServerAnswer {
        let from = name(from), way = try await way("rename " + from + " > " + to)
        if case .refused? = way { return .refused }
        if case .lost(done: false)? = way { return .noAnswer(inPart: false) }
        guard let there = thing(from), thing(to) == nil else { return .refused }
        put(from, nil)
        put(to, there)
        return way == nil ? .done : .noAnswer(inPart: false)
    }
    func delete(_ name: String, like seen: ServerLook) async throws -> ServerDeletion {
        let way = try await way("delete " + name)
        if case .refused? = way { return .refused }
        if case .lost(done: false)? = way { return .noAnswer }
        guard let there = thing(name) else { return .gone }
        guard there.look.kind == .file, there.look.isSame(as: seen) else { return .changed }
        put(name, nil)
        return way == nil ? .deleted : .noAnswer
    }

    // What records of older versions use.
    func items() async throws -> [OperationItem] {
        lock.withLock { things.map { OperationItem(name: $0.key, identity: ItemIdentity(isFolder: $0.value.look.kind == .folder, size: $0.value.look.size, modified: $0.value.look.date)) } }
    }
    func rename(_ from: String, to: String) async throws { XCTFail("Only the rename that is sent once") }
    func remove(_ name: String, isFolder: Bool) async throws { XCTFail("Nothing is deleted on a server by a later clean-up") }
}

private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var ends: [ReplaceEnd] = []
    var all: [ReplaceEnd] { lock.withLock { ends } }
    func add(_ end: ReplaceEnd) { lock.withLock { ends.append(end) } }
}

/// What a copy, a move and a later look do with the five steps, and what they leave in the journal.
final class ServerPlacesTests: XCTestCase {
    private var journal: URL!
    private var recovery: OperationRecovery!

    override func setUpWithError() throws {
        journal = try Files.workspace().appendingPathComponent("Journal")
        recovery = OperationRecovery(directory: journal)
    }
    override func tearDownWithError() throws { try? Files.fm.removeItem(at: journal.deletingLastPathComponent()) }

    private struct Broken: Error {}
    private let new = MadeUpFolder.file("new!!", 500)

    /// A copy of "new!!" to `name`.
    private func copy(_ name: String, over asked: ServerLook?, to folder: MadeUpFolder, tell: ((ReplaceEnd) -> Void)? = nil) async throws {
        try await recovery.arrive(name, replacing: asked, in: folder, tell: tell) { hidden, _ in folder.put(hidden, self.new) }
    }
    private func hidden(_ folder: MadeUpFolder) -> [String] { folder.texts.keys.filter(ReplaceRecord.isHidden) }

    // MARK: Copy and move

    func testACopyReplacesAFileAndLeavesNothing() async throws {
        for kind in [ServerKind.smb, .sftp, .webdav] {
            let folder = MadeUpFolder(kind, ["a.txt": MadeUpFolder.file("old")]), told = Told()
            try await copy("a.txt", over: folder.thing("a.txt")!.look, to: folder, tell: told.add)
            XCTAssertEqual(folder.texts, ["a.txt": "new!!"])
            XCTAssertEqual(told.all, [])
            XCTAssertEqual(recovery.records(), [])
        }
    }

    func testSomethingNewNeverOverwrites() async throws {
        let folder = MadeUpFolder()
        try await copy("a.txt", over: nil, to: folder)
        XCTAssertEqual(folder.texts, ["a.txt": "new!!"])
        do {
            try await copy("a.txt", over: nil, to: folder)
            XCTFail("a.txt was there")
        } catch let stopped as ReplaceStopped {
            XCTAssertEqual(stopped.end.how, .changedMeanwhile)
            XCTAssertTrue(stopped.localizedDescription.contains("already exists"), stopped.localizedDescription)
        }
        XCTAssertEqual(folder.texts, ["a.txt": "new!!", "a 2.txt": "new!!"])
    }

    func testAReplacedFolderStaysAndIsTold() async throws {
        let folder = MadeUpFolder(.smb, ["Photos": MadeUpFolder.folder("old")]), told = Told()
        try await recovery.arrive("Photos", replacing: folder.thing("Photos")!.look, in: folder, prefix: ".NX-dir-", tell: told.add) { hidden, _ in
            XCTAssertTrue(hidden.hasPrefix(".NX-dir-"))
            folder.put(hidden, MadeUpFolder.folder("new"))
        }
        let old = try XCTUnwrap(told.all.first?.old)
        XCTAssertTrue(old.hasPrefix("Photos (replaced "), old)
        XCTAssertEqual(folder.texts, ["Photos": "new", old: "old"])
        XCTAssertEqual(recovery.records(), [])
    }

    /// Nobody asks for the names: the record keeps them for the app's own notice.
    func testNamesThatNobodyTellsStayInTheRecord() async throws {
        let folder = MadeUpFolder(.smb, ["Photos": MadeUpFolder.folder("old")])
        try await recovery.arrive("Photos", replacing: folder.thing("Photos")!.look, in: folder) { hidden, _ in
            folder.put(hidden, MadeUpFolder.folder("new"))
        }
        let notice = try XCTUnwrap(recovery.records().first?.server?.notice)
        XCTAssertEqual(notice.name, "Photos")
        XCTAssertEqual(notice.old.flatMap { folder.texts[$0] }, "old")
    }

    /// The app's own notice says them until OK was tapped, also after a restart of the app.
    func testTheNoticeIsSaidUntilItWasSeen() async throws {
        let folder = MadeUpFolder(.smb, ["Photos": MadeUpFolder.folder("old")], at: "/Backup")
        let posted = expectation(description: "the page hears of it"), recovery = recovery!
        let token = NotificationCenter.default.addObserver(forName: OperationRecovery.itemsKept, object: nil, queue: nil) { note in
            if note.object as? OperationRecovery === recovery { posted.fulfill() }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try await recovery.arrive("Photos", replacing: folder.thing("Photos")!.look, in: folder) { hidden, _ in
            folder.put(hidden, MadeUpFolder.folder("new"))
        }
        await fulfillment(of: [posted], timeout: 5)
        let old = try XCTUnwrap(folder.texts.first { $0.value == "old" }?.key), words = "The old “Photos” is kept as “\(old)”."
        XCTAssertEqual(recovery.unseen().map(\.words), [words])
        let next = OperationRecovery(directory: journal)
        XCTAssertEqual(next.unseen().map(\.words), [words])
        next.saw(next.unseen())
        XCTAssertEqual(next.unseen(), [])
        XCTAssertEqual(next.records(), [], "nothing else keeps the record")
        XCTAssertEqual(OperationRecovery(directory: journal).unseen(), [])
    }

    /// OK while the folder is being looked at: the look saves its record at the end, and the notice must not come back with it.
    func testOKDuringALook() async throws {
        let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old")])
        // The app ends right after the old one has made room.
        folder.onRequest = { $0.hasPrefix("rename .NX-") ? .ends : nil }
        try? await copy("a.txt", over: folder.thing("a.txt")!.look, to: folder)
        folder.onRequest = nil
        folder.put("a.txt", MadeUpFolder.file("theirs", 700))
        let next = OperationRecovery(directory: journal)
        try await next.recover(in: folder.scope, directory: folder)
        let first = next.unseen()
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(first.first?.words.contains("was interrupted. The old one is “a (replaced ") == true, first.first?.words ?? "")
        folder.onRequest = { [next] request in
            if request.hasPrefix("look .NX-") { next.saw(first) }
            return nil
        }
        try await next.recover(in: folder.scope, directory: folder)
        XCTAssertEqual(next.unseen(), [])
        XCTAssertEqual(OperationRecovery(directory: journal).unseen(), [], "also after a restart")
        let record = try XCTUnwrap(next.records().first?.server)
        XCTAssertNil(record.notice)
        XCTAssertFalse(record.hiddenNames.isEmpty, "the app still looks for its hidden names")
    }

    func testWhatChangedAfterTheQuestionIsNotReplaced() async throws {
        let folder = MadeUpFolder(.sftp, ["a.txt": MadeUpFolder.file("old")])
        let asked = folder.thing("a.txt")!.look
        do {
            try await recovery.arrive("a.txt", replacing: asked, in: folder) { hidden, _ in
                folder.put(hidden, self.new)
                folder.put("a.txt", MadeUpFolder.file("theirs", 300))
            }
            XCTFail("replaced")
        } catch let stopped as ReplaceStopped {
            XCTAssertEqual(stopped.end.how, .changedMeanwhile)
            let name = try XCTUnwrap(stopped.end.new)
            XCTAssertTrue(stopped.localizedDescription.contains(name), "the words name the place of the new one")
            XCTAssertEqual(folder.texts, ["a.txt": "theirs", name: "new!!"])
        }
        XCTAssertEqual(recovery.records(), [])
    }

    func testAClearNoHasTheServersOwnWords() async throws {
        let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old")])
        folder.onRequest = { $0.hasPrefix("rename a.txt") ? .refused : nil }
        do {
            try await copy("a.txt", over: folder.thing("a.txt")!.look, to: folder)
            XCTFail("replaced")
        } catch let stopped as ReplaceStopped {
            XCTAssertEqual(stopped.end.how, .refused)
            XCTAssertTrue(stopped.localizedDescription.contains("Access denied."), stopped.localizedDescription)
        }
        XCTAssertEqual(folder.texts["a.txt"], "old")
        XCTAssertEqual(hidden(folder), [])
    }

    func testAMoveOnTheServerKeepsItsSourceUntilTheOldOneHasMadeRoom() async throws {
        for fails in [false, true] {
            let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old"), "/other/a.txt": new])
            if fails { folder.onRequest = { $0.hasPrefix("rename a.txt") ? .refused : nil } }
            do {
                try await recovery.move("/other/a.txt", to: "a.txt", replacing: folder.thing("a.txt")!.look, in: folder)
                XCTAssertFalse(fails)
            } catch { XCTAssertTrue(fails && error is ReplaceStopped, "\(error)") }
            XCTAssertEqual(folder.texts, fails ? ["a.txt": "old", "/other/a.txt": "new!!"] : ["a.txt": "new!!"])
        }
    }

    // MARK: No answer

    /// The answer to one request is missing. Nothing gets lost, nothing stays hidden, and nothing is said to be done.
    /// The notice has come only with this very look, and OK is tapped while the look at the next record is still going on.
    func testB84OKOnANoticeThatHasJustCome() async throws {
        let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old"), "b.txt": MadeUpFolder.file("old")])
        folder.onRequest = { $0.hasPrefix("rename .NX-") ? .ends : nil }
        // Both at the same time, so neither looks at the other one's record.
        try? await recovery.arrive("a.txt", replacing: folder.thing("a.txt")!.look, in: folder) { hidden, _ in
            try? await self.copy("b.txt", over: folder.thing("b.txt")!.look, to: folder)
            folder.put(hidden, self.new)
        }
        for name in ["a.txt", "b.txt"] { folder.put(name, MadeUpFolder.file("theirs", 700)) }
        let next = OperationRecovery(directory: journal)
        XCTAssertEqual(next.records().count, 2)
        XCTAssertEqual(next.unseen().count, 0)
        folder.onRequest = { [next] _ in
            let first = next.unseen()
            if first.count == 1 { next.saw(first) }
            return nil
        }
        try await next.recover(in: folder.scope, directory: folder)
        XCTAssertEqual(next.unseen().count, 1, "the second one")
        XCTAssertEqual(OperationRecovery(directory: journal).unseen().count, 1, "the first one doesn't come back after a restart")
    }

    /// A clear no to the first rename, and the same name works a moment later: the copy has worked, and nobody is told anything else.
    func testB84ANameThatWorksTheSecondTime() async throws {
        for way in [MadeUpFolder.Way.refused, .lost(done: false)] {
            let folder = MadeUpFolder(.webdav), once = Told(), told = Told()
            folder.onRequest = { request in
                guard request.hasPrefix("rename"), once.all.isEmpty else { return nil }
                once.add(ReplaceEnd(how: .refused))
                return way
            }
            do { try await copy("Child.txt", over: nil, to: folder, tell: told.add) } catch { XCTFail("\(way): \(error.localizedDescription)") }
            XCTAssertEqual(folder.texts, ["Child.txt": "new!!"], "\(way)")
            XCTAssertEqual(told.all, [], "\(way)")
        }
    }

    /// Somebody else takes the dated name in the very moment before the rename, and moves the old one away. Their folder keeps its name.
    func testB84ANameThatWasRefusedBelongsToSomebodyElse() async throws {
        let folder = MadeUpFolder(.smb, ["Photos": MadeUpFolder.folder("old")])
        folder.onRequest = { [weak folder] request in
            guard request.hasPrefix("rename Photos > "), let dated = request.components(separatedBy: " > ").last else { return nil }
            folder?.put(dated, MadeUpFolder.folder("theirs"))
            folder?.put("Photos", nil)
            return .refused
        }
        try? await recovery.arrive("Photos", replacing: folder.thing("Photos")!.look, in: folder, prefix: ".NX-dir-", tell: { _ in }) { hidden, _ in
            folder.put(hidden, MadeUpFolder.folder("new"))
        }
        let theirs = try XCTUnwrap(folder.texts.first { $0.value == "theirs" }?.key)
        XCTAssertTrue(theirs.hasPrefix("Photos (replaced "), theirs)
        XCTAssertEqual(folder.texts["Photos"], "new")
        XCTAssertEqual(folder.texts.count, 2)
    }

    func testAMissingAnswerIsNeverAYesAndNeverANo() async throws {
        for isDone in [false, true] {
            for step in ["rename a.txt", "rename .NX-", "delete .NX-"] {
                let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old")]), once = Told()
                folder.onRequest = { request in
                    guard request.hasPrefix(step), once.all.isEmpty else { return nil }
                    once.add(ReplaceEnd(how: .notSure))
                    return .lost(done: isDone)
                }
                let context = "\(step), done: \(isDone)"
                do {
                    try await copy("a.txt", over: folder.thing("a.txt")!.look, to: folder)
                    XCTFail(context)
                } catch let unclear as TransferUncertain {
                    for name in folder.texts.keys where name != "a.txt" {
                        XCTAssertTrue(unclear.localizedDescription.contains(name), context + ": " + unclear.localizedDescription)
                    }
                }
                XCTAssertEqual(hidden(folder), [], context)
                XCTAssertTrue(folder.texts.values.contains("new!!"), context)
                if step != "delete .NX-" || !isDone { XCTAssertTrue(folder.texts.values.contains("old"), context) }
                // The server can still carry it out, so the record stays. A look after a new start changes nothing any more.
                XCTAssertEqual(recovery.records().count, 1, context)
                let before = folder.texts
                try await OperationRecovery(directory: journal).recover(in: folder.scope, directory: folder)
                XCTAssertEqual(folder.texts, before, context)
                recovery.records().forEach { recovery.finish($0.id) }
            }
        }
    }

    /// One old record that isn't settled, and a copy of many files. The copy looks for its names once, not before each file. Who opens
    /// the folder always looks.
    func testACopyOfManyFilesLooksOnceForAnOldRecord() async throws {
        let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old")]), once = Told()
        folder.onRequest = { request in
            guard request.hasPrefix("rename a.txt"), once.all.isEmpty else { return nil }
            once.add(ReplaceEnd(how: .notSure))
            return .lost(done: false)
        }
        do {
            try await copy("a.txt", over: folder.thing("a.txt")!.look, to: folder)
            XCTFail("The answer is missing")
        } catch { XCTAssertTrue(error is TransferUncertain, "\(error)") }
        let aside = try XCTUnwrap(recovery.records().first?.server?.aside)
        func looks() -> Int { folder.requests.filter { $0 == "look " + aside }.count }
        var before = looks()
        for number in 1...5 { try await copy("\(number).txt", over: nil, to: folder) }
        XCTAssertEqual(looks() - before, 1)
        for _ in 1...2 {
            before = looks()
            try await recovery.recover(in: folder.scope, directory: folder)
            XCTAssertEqual(looks() - before, 1)
        }
        // Without an answer the next file asks again.
        let next = OperationRecovery(directory: journal), silent = Told()
        folder.onRequest = { request in
            guard request == "look " + aside, silent.all.count < 2 else { return nil }
            silent.add(ReplaceEnd(how: .notSure))
            return .lost(done: false)
        }
        before = looks()
        for number in 6...9 { try await next.arrive("\(number).txt", replacing: nil, in: folder) { hidden, _ in folder.put(hidden, self.new) } }
        XCTAssertEqual(looks() - before, 3)
    }

    /// The upload breaks off. Only when the server certainly hasn't got everything the unfinished file goes, at once.
    func testAnUploadThatBreaksOff() async throws {
        for (sent, all, refused) in [(Int64(5), false, false), (5, true, true), (5, true, false), (2, false, false)] {
            let folder = MadeUpFolder(.sftp, ["a.txt": MadeUpFolder.file("old")]), told = Told()
            do {
                try await recovery.arrive("a.txt", replacing: folder.thing("a.txt")!.look, in: folder, tell: told.add) { hidden, bytes in
                    folder.put(hidden, self.new)
                    bytes.set(sent, all: all, refused: refused)
                    throw Broken()
                }
                XCTFail("The upload has its own words")
            } catch { XCTAssertTrue(error is Broken) }
            XCTAssertEqual(folder.texts["a.txt"], "old")
            XCTAssertEqual(hidden(folder), [])
            // More bytes on the server than have gone out, or perhaps everything: it stays, with a visible name that is told.
            let stays = !refused && all || sent < 5
            XCTAssertEqual(folder.texts.count, stays ? 2 : 1, "\(sent) \(all) \(refused)")
            XCTAssertEqual(told.all.compactMap(\.new), folder.texts.keys.filter { $0 != "a.txt" })
        }
    }

    /// The app ends in the middle. The next look finds everything, deletes nothing and says the names.
    func testAfterAnEndOfTheAppEverythingIsVisible() async throws {
        for step in ["look a.txt", "rename a.txt", "look .NX-bak", "rename .NX-", "delete .NX-bak"] {
            let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old")])
            folder.onRequest = { $0.hasPrefix(step) ? .ends : nil }
            do {
                try await copy("a.txt", over: folder.thing("a.txt")!.look, to: folder)
                XCTFail(step)
            } catch { XCTAssertTrue(error is OperationRecovery.Interrupted, step) }
            folder.onRequest = { $0.hasPrefix("delete") ? .refused : nil }
            let next = OperationRecovery(directory: journal)
            let said = Told()
            let watch = NotificationCenter.default.addObserver(forName: OperationRecovery.itemsKept, object: nil, queue: nil) { note in
                if note.object as? OperationRecovery === next { said.add(ReplaceEnd(how: .done)) }
            }
            defer { NotificationCenter.default.removeObserver(watch) }
            try await next.recover(in: folder.scope, directory: folder)
            XCTAssertEqual(said.all.count, 1, step)
            XCTAssertEqual(hidden(folder), [], step)
            XCTAssertEqual(Set(folder.texts.values), ["old", "new!!"], step)
            XCTAssertFalse(folder.requests.dropFirst().contains { $0.hasPrefix("delete") && step != "delete .NX-bak" }, step)
            let notice = try XCTUnwrap(next.records().first?.server?.notice, step)
            for name in folder.texts.keys where name != "a.txt" { XCTAssertTrue(notice.new.contains(name) || notice.old == name, step) }
            next.records().forEach { next.finish($0.id) }
        }
    }

    /// Holds each answer to `step` back until `letGo` is signalled, once for each.
    private func hold(_ step: String, in folder: MadeUpFolder, _ isWaiting: XCTestExpectation, _ letGo: DispatchSemaphore) {
        let once = Told()
        folder.onRequest = { request in
            guard request.hasPrefix(step), once.all.isEmpty else { return nil }
            once.add(ReplaceEnd(how: .notSure))
            isWaiting.fulfill()
            await withCheckedContinuation { goOn in DispatchQueue.global().async { letGo.wait(); goOn.resume() } }
            return nil
        }
    }

    /// Stop doesn't cut the end off between two steps, and the copy waits two seconds for it at most. Then it doesn't say "cancelled",
    /// because the first change was already on its way, and the app's own notice says how it has ended.
    func testStopWaitsForTheEndTwoSecondsAtMost() async throws {
        for isMove in [false, true] {
            let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old"), "/from/a.txt": new], at: "/Backup"), answers = DispatchSemaphore(value: 0)
            let isWaiting = expectation(description: "the server doesn't answer")
            hold("rename a.txt", in: folder, isWaiting, answers)
            let asked = folder.thing("a.txt")!.look
            let work = Task {
                if isMove { try await self.recovery.move("/from/a.txt", to: "a.txt", replacing: asked, in: folder, tell: { _ in }) } else {
                    folder.put("/from/a.txt", nil)
                    try await self.copy("a.txt", over: asked, to: folder) { _ in }
                }
            }
            await fulfillment(of: [isWaiting], timeout: 5)
            let stopped = Date()
            work.cancel()
            do { try await work.value; XCTFail("Stop was pressed") } catch {
                XCTAssertTrue(error is TransferUncertain, "\(error)")
                XCTAssertTrue(error.localizedDescription.hasPrefix("“a.txt” was already on its way when the transfer was stopped."), error.localizedDescription)
            }
            XCTAssertLessThan(Date().timeIntervalSince(stopped), 4)
            XCTAssertEqual(recovery.unseen(), [], "nobody knows yet")
            // The server answers at last: the work goes on to its end, and the app says so.
            answers.signal()
            for _ in 0..<100 where recovery.unseen().isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertEqual(folder.texts, ["a.txt": "new!!"])
            XCTAssertEqual(recovery.unseen().map(\.words), ["“a.txt” was already on its way when the transfer was stopped. It has arrived in “Backup”."])
            recovery.saw(recovery.unseen())
            XCTAssertEqual(recovery.records(), [])
        }
    }

    /// Stop while the app still looks what is there: nothing has changed, so nothing changes any more, however late the answer comes.
    func testB84StopBeforeTheFirstChange() async throws {
        for (isMove, isThere) in [(true, true), (true, false), (false, true)] {
            let context = "move: \(isMove), something is there: \(isThere)"
            let folder = MadeUpFolder(.smb, ["/from/a.txt": new]), answers = DispatchSemaphore(value: 0), told = Told()
            if isThere { folder.put("a.txt", MadeUpFolder.file("old")) }
            let asked = folder.thing("a.txt")?.look, isWaiting = expectation(description: "the server doesn't answer")
            hold("look a.txt", in: folder, isWaiting, answers)
            let work = Task {
                if isMove { try await self.recovery.move("/from/a.txt", to: "a.txt", replacing: asked, in: folder, tell: told.add) } else {
                    try await self.copy("a.txt", over: asked, to: folder, tell: told.add)
                }
            }
            await fulfillment(of: [isWaiting], timeout: 5)
            work.cancel()
            do { try await work.value; XCTFail(context) } catch { XCTAssertTrue(error is CancellationError, "\(context): \(error)") }
            answers.signal()
            for _ in 0..<100 where recovery.records().contains(where: { $0.server?.isRunning == true }) { try await Task.sleep(nanoseconds: 50_000_000) }
            var expected = ["/from/a.txt": "new!!"]
            if isThere { expected["a.txt"] = "old" }
            if isMove {
                XCTAssertEqual(folder.requests.filter { !$0.hasPrefix("look") }, [], context)
                for _ in 0..<100 where !recovery.records().isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
                XCTAssertEqual(recovery.records(), [], context)
            } else {
                // Everything had arrived. It gets a name of its own, and the app says it.
                expected["a 2.txt"] = "new!!"
                for _ in 0..<100 where recovery.unseen().isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
                XCTAssertTrue(recovery.unseen().first?.words.hasSuffix("The new one is “a 2.txt”.") == true, "\(recovery.unseen())")
                recovery.saw(recovery.unseen())
            }
            XCTAssertEqual(folder.texts, expected, context)
            XCTAssertEqual(told.all, [], context)
        }
    }

    /// The same, and the server answers in time: the copy itself says the name of what has arrived.
    func testB84StopBeforeTheFirstChangeIsHeard() async throws {
        let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old")]), answers = DispatchSemaphore(value: 0), told = Told()
        let asked = folder.thing("a.txt")!.look, isWaiting = expectation(description: "the server takes a moment")
        hold("look a.txt", in: folder, isWaiting, answers)
        let work = Task { try await self.copy("a.txt", over: asked, to: folder, tell: told.add) }
        await fulfillment(of: [isWaiting], timeout: 5)
        work.cancel()
        answers.signal()
        do { try await work.value; XCTFail("Stop was pressed") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(folder.texts, ["a.txt": "old", "a 2.txt": "new!!"])
        XCTAssertEqual(told.all.compactMap(\.new), ["a 2.txt"])
        XCTAssertEqual(recovery.unseen(), [])
        XCTAssertEqual(recovery.records(), [])
    }

    // MARK: Two at once, and folders that the copy has made

    func testTwoCopiesDontWorkOnOneName() async throws {
        let folder = MadeUpFolder(.smb)
        try await recovery.arrive("a.txt", replacing: nil, in: folder) { hidden, _ in
            folder.put(hidden, self.new)
            do {
                try await self.copy("A.TXT", over: nil, to: folder)
                XCTFail("A second copy of the same name")
            } catch { XCTAssertTrue(error.localizedDescription.contains("Another transfer"), "\(error)") }
        }
        XCTAssertEqual(folder.texts, ["a.txt": "new!!"])
        try await copy("b.txt", over: nil, to: folder)
        XCTAssertEqual(folder.texts.count, 2)
    }

    /// While a record is open, its names are promised.
    func testKeepBothLeavesPromisedNamesAlone() async throws {
        let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old")])
        folder.onRequest = { $0.hasPrefix("rename .NX-") && $0.hasSuffix("> a.txt") ? .lost(done: false) : nil }
        do { try await copy("a.txt", over: folder.thing("a.txt")!.look, to: folder) } catch { XCTAssertTrue(error is TransferUncertain) }
        let given = try XCTUnwrap(recovery.records().first?.server?.takenNames.first { !ReplaceRecord.isHidden($0) })
        XCTAssertTrue(recovery.isPromised(given, in: folder))
        XCTAssertTrue(recovery.isPromised(given.uppercased(), in: folder), "SMB ignores the case")
        XCTAssertFalse(recovery.isPromised("else.txt", in: folder))
    }

    /// Nothing can be there in a folder that the copy has just made: no look. The record knows the hidden name until the end.
    func testInItsOwnNewFolderACopyAsksNothing() async throws {
        let folder = MadeUpFolder(.webdav)
        try await recovery.arrive("a.txt", replacing: nil, in: folder, inNewFolder: true) { hidden, _ in
            folder.put(hidden, self.new)
            XCTAssertEqual(self.recovery.records().first?.server?.hidden, hidden)
        }
        XCTAssertEqual(folder.requests.count, 1, "\(folder.requests)")
        XCTAssertEqual(folder.texts, ["a.txt": "new!!"])
        XCTAssertEqual(recovery.records(), [])
    }

    /// Everything has arrived in a new folder, and the connection breaks before the last rename. The next look makes it visible.
    func testB84AFileInANewFolderIsFoundAgain() async throws {
        let folder = MadeUpFolder(.webdav, at: "/Backup/Photos")
        do {
            try await recovery.arrive("Child.txt", replacing: nil, in: folder, inNewFolder: true, tell: { _ in }) { hidden, _ in
                folder.put(hidden, self.new)
                folder.onRequest = { _ in .lost(done: false) }
            }
            XCTFail("The answer is missing")
        } catch { XCTAssertTrue(error is TransferUncertain, "\(error)") }
        XCTAssertEqual(hidden(folder).count, 1)
        folder.onRequest = nil
        let next = OperationRecovery(directory: journal)
        try await next.recover(in: folder.scope, directory: folder)
        XCTAssertEqual(folder.texts, ["Child.txt": "new!!"])
        XCTAssertEqual(next.unseen().map(\.words), ["A copy into “Photos” was interrupted. The new one is “Child.txt”."])
    }

    /// The same in a folder that replaces another one. It arrives under a hidden name itself, and its file goes along with its name:
    /// at the end of the copy, after an error, and after a restart of the app.
    func testB84AFileGoesAlongWithItsFolder() async throws {
        for end in ["the end", "an error", "a restart"] {
            let folder = MadeUpFolder(.webdav, ["Photos": MadeUpFolder.folder("old")], at: "/Backup"), told = Told()
            let inside = Told()                                                         // keeps the name of the hidden folder
            if end == "a restart" { folder.onRequest = { $0.hasPrefix("rename Photos") ? .ends : nil } }
            try? await recovery.arrive("Photos", replacing: folder.thing("Photos")!.look, in: folder, prefix: ".NX-dir-", tell: told.add) { hidden, _ in
                folder.put(hidden, MadeUpFolder.folder("new"))
                inside.add(ReplaceEnd(how: .done, new: hidden))
                for path in ["", "/Sub"] {
                    let child = MadeUpFolder(.webdav, at: "/Backup/" + hidden + path)
                    child.onRequest = { _ in .lost(done: false) }
                    try? await self.recovery.arrive("Child.txt", replacing: nil, in: child, inNewFolder: true, tell: { _ in }) { name, _ in child.put(name, self.new) }
                }
                if end == "an error" { throw Broken() }
            }
            let name = try XCTUnwrap(inside.all.first?.new)
            if end == "a restart" {
                XCTAssertNotNil(folder.thing(name))
                folder.onRequest = nil
                recovery = OperationRecovery(directory: journal)
                try await recovery.recover(in: folder.scope, directory: folder)
            }
            let visible = try XCTUnwrap(folder.texts.first { $0.value == "new" }?.key)
            XCTAssertFalse(ReplaceRecord.isHidden(visible), end)
            XCTAssertEqual(recovery.records().map(\.scope.path).filter { $0 != "/Backup" }.sorted(), ["/Backup/" + visible, "/Backup/" + visible + "/Sub"], end)
            recovery.records().forEach { recovery.finish($0.id) }
        }
    }

    /// Stop while the last answer about a file in it is still missing: the folder gets its visible name only after that file has its own.
    func testB84AFolderWaitsForItsLastFile() async throws {
        let folder = MadeUpFolder(.webdav, ["Photos": MadeUpFolder.folder("old")], at: "/Backup"), answers = DispatchSemaphore(value: 0)
        let isWaiting = expectation(description: "the server doesn't answer"), asked = folder.thing("Photos")!.look, inside = Told()
        let work = Task {
            try await self.recovery.arrive("Photos", replacing: asked, in: folder, prefix: ".NX-dir-", tell: { _ in }) { hidden, _ in
                folder.put(hidden, MadeUpFolder.folder("new"))
                let child = MadeUpFolder(.webdav, at: "/Backup/" + hidden)
                self.hold("rename .NX-", in: child, isWaiting, answers)
                defer { inside.add(ReplaceEnd(how: .notSure)) }
                try await self.recovery.arrive("Child.txt", replacing: nil, in: child, inNewFolder: true, tell: { _ in }) { name, _ in child.put(name, self.new) }
            }
        }
        await fulfillment(of: [isWaiting], timeout: 5)
        work.cancel()
        do { try await work.value; XCTFail("Stop was pressed") } catch { XCTAssertTrue(error is TransferUncertain, "\(error)") }
        XCTAssertEqual(inside.all.count, 1)
        XCTAssertEqual(folder.requests, [], "the file is still on its way")
        answers.signal()
        for _ in 0..<100 where recovery.unseen().count < 2 { try await Task.sleep(nanoseconds: 50_000_000) }
        let visible = try XCTUnwrap(folder.texts.first { $0.value == "new" }?.key)
        XCTAssertTrue(visible.hasPrefix("Photos (incomplete "), visible)
        XCTAssertEqual(Set(recovery.unseen().map(\.words)), ["“Child.txt” was already on its way when the transfer was stopped. It has arrived in “\(visible)”.",
                                                             "A copy into “Backup” was interrupted. The new one is “\(visible)”."])
    }

    /// Something has arrived in `/Backup/<path>`, and the connection breaks before its last rename.
    private func breaksOff(in path: String) async -> OperationScope {
        let place = MadeUpFolder(.webdav, at: "/Backup/" + path)
        place.onRequest = { _ in .lost(done: false) }
        try? await recovery.arrive("Child.txt", replacing: nil, in: place, inNewFolder: true, tell: { _ in }) { name, _ in place.put(name, self.new) }
        return place.scope
    }

    /// A folder copy has broken off, and the second try replaces the folder. The records of the files in the old one go along with it,
    /// wherever it ends, and those of the new one stay with the new one.
    func testB84TheFilesOfAnOldFolderGoAlong() async throws {
        enum End: CaseIterable { case ok, endsAfterRoom, endsAfterTheName, refused, wayBackIsLost, nameIsLost }
        for end in End.allCases {
            let folder = MadeUpFolder(.webdav, ["Photos": MadeUpFolder.folder("old")], at: "/Backup"), once = Told()
            for path in ["Photos", "Photos/Trip"] { _ = await breaksOff(in: path) }
            XCTAssertEqual(recovery.records().count, 2)
            folder.onRequest = { [weak folder] request in
                let isName = request.hasPrefix("rename .NX-dir-") && request.hasSuffix("> Photos")
                switch end {
                case .ok: return nil
                case .endsAfterRoom: return isName ? .ends : nil
                case .endsAfterTheName:
                    guard isName, let from = request.dropFirst("rename ".count).components(separatedBy: " > ").first else { return nil }
                    folder?.put("Photos", folder?.thing(from))                         // it is done, and the app has ended
                    folder?.put(from, nil)
                    return .ends
                case .refused: return isName ? .refused : nil
                case .wayBackIsLost:
                    if request.hasPrefix("rename Photos (replaced"), once.all.isEmpty {
                        once.add(ReplaceEnd(how: .notSure))
                        return .lost(done: true)
                    }
                    return isName ? .refused : nil
                case .nameIsLost: return isName ? .lost(done: true) : nil
                }
            }
            try? await recovery.arrive("Photos", replacing: folder.thing("Photos")!.look, in: folder, prefix: ".NX-dir-", tell: { _ in }) { hidden, _ in
                folder.put(hidden, MadeUpFolder.folder("new"))
            }
            folder.onRequest = nil
            if end == .endsAfterRoom || end == .endsAfterTheName { recovery = OperationRecovery(directory: journal) }
            try await recovery.recover(in: folder.scope, directory: folder)
            func paths() -> [String] { recovery.records().map(\.scope.path).filter { $0 != "/Backup" }.sorted() }
            let old = try XCTUnwrap(folder.texts.first { $0.value == "old" }?.key)
            XCTAssertEqual(old == "Photos", [.endsAfterRoom, .refused, .wayBackIsLost].contains(end), "\(end)")
            XCTAssertEqual(paths(), ["/Backup/" + old, "/Backup/" + old + "/Trip"], "\(end)")

            // Later the server doesn't answer once where the old one is, and a copy into the new one breaks off too. Nothing gets mixed up.
            folder.onRequest = { $0 == "look " + old ? .lost(done: false) : nil }
            try await recovery.recover(in: folder.scope, directory: folder)
            folder.onRequest = nil
            _ = await breaksOff(in: "Photos/New")
            for _ in 1...2 { try await recovery.recover(in: folder.scope, directory: folder) }
            XCTAssertEqual(paths(), ["/Backup/" + old, "/Backup/" + old + "/Trip", "/Backup/Photos/New"].sorted(), "\(end)")
            recovery.records().forEach { recovery.finish($0.id) }
        }
    }

    /// Stop, and at once a second try that replaces the folder, while the last answer about a file in the old one is still missing.
    func testB84AnOldFolderWaitsForItsLastFile() async throws {
        let folder = MadeUpFolder(.webdav, ["Photos": MadeUpFolder.folder("old")], at: "/Backup"), answers = DispatchSemaphore(value: 0)
        let child = MadeUpFolder(.webdav, at: "/Backup/Photos"), isWaiting = expectation(description: "the server doesn't answer")
        hold("rename .NX-", in: child, isWaiting, answers)
        let first = Task {
            try await self.recovery.arrive("Child.txt", replacing: nil, in: child, inNewFolder: true, tell: { _ in }) { name, _ in child.put(name, self.new) }
        }
        await fulfillment(of: [isWaiting], timeout: 5)
        first.cancel()
        do { try await first.value; XCTFail("Stop was pressed") } catch { XCTAssertTrue(error is TransferUncertain, "\(error)") }
        let second = Task {
            try await self.recovery.arrive("Photos", replacing: folder.thing("Photos")!.look, in: folder, prefix: ".NX-dir-", tell: { _ in }) { hidden, _ in
                folder.put(hidden, MadeUpFolder.folder("new"))
            }
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(folder.requests, [], "a file in the old one is still on its way")
        answers.signal()
        try await second.value
        let old = try XCTUnwrap(folder.texts.first { $0.value == "old" }?.key)
        XCTAssertEqual(folder.texts, ["Photos": "new", old: "old"])
        XCTAssertEqual(child.texts, ["Child.txt": "new!!"])
        XCTAssertEqual(recovery.unseen().map(\.words), ["“Child.txt” was already on its way when the transfer was stopped. It has arrived in “\(old)”."])
    }

    // MARK: The person gives a folder another name or another place

    private func paths() -> [String] { recovery.records().map(\.scope.path).sorted() }

    /// The records of the files in it go along, and wherever it ends, also with the app, the next look at the folder around it finds them.
    func testB84ARenamedFolderTakesItsFilesAlong() async throws {
        enum End: CaseIterable { case ok, refused, lost, lostButDone, endsBefore, endsAfter }
        for end in End.allCases {
            for from in ["Photos", "/Other/Photos"] {
                let folder = MadeUpFolder(.sftp, [from: MadeUpFolder.folder("old")], at: "/Backup"), name = from.hasPrefix("/") ? ServerName.path(from) : .here(from)
                let old = folder.path(of: name), new = "/Backup/Photos 2026", context = "\(end) \(from)"
                for path in ["", "/Trip", " of others"] {
                    let place = MadeUpFolder(.sftp, at: old + path)
                    place.onRequest = { _ in .lost(done: false) }
                    try? await recovery.arrive("Child.txt", replacing: nil, in: place, inNewFolder: true, tell: { _ in }) { name, _ in place.put(name, self.new) }
                }
                folder.onRequest = { [weak folder] _ in
                    switch end {
                    case .ok: return nil
                    case .refused: return .refused
                    case .lost: return .lost(done: false)
                    case .lostButDone: return .lost(done: true)
                    case .endsBefore: return .ends
                    case .endsAfter:
                        folder?.put("Photos 2026", folder?.thing(from))
                        folder?.put(from, nil)
                        return .ends
                    }
                }
                do {
                    try await recovery.takeAlong(name, to: "Photos 2026", in: folder) {
                        guard try await folder.rename(name, to: "Photos 2026") == .done else { throw Broken() }
                    }
                    XCTAssertEqual(end, .ok)
                } catch { XCTAssertNotEqual(end, .ok, "\(error)") }
                XCTAssertEqual(folder.requests.count, 1, "\(folder.requests)")
                if end == .endsBefore || end == .endsAfter { recovery = OperationRecovery(directory: journal) }
                // The first look gets no answer.
                folder.onRequest = { _ in .lost(done: false) }
                try await recovery.recover(in: folder.scope, directory: folder)
                folder.onRequest = nil
                for _ in 1...2 { try await recovery.recover(in: folder.scope, directory: folder) }
                let now = [.ok, .lostButDone, .endsAfter].contains(end) ? new : old
                XCTAssertEqual(paths().filter { $0 != "/Backup" }, [now, now + "/Trip", old + " of others"].sorted(), context)
                XCTAssertEqual(recovery.unseen().map(\.words), [], context)
                recovery.records().forEach { recovery.finish($0.id) }

                // Without a record in it nothing is written down and nobody asks where it is.
                let empty = MadeUpFolder(.sftp, ["Photos": MadeUpFolder.folder("old")], at: "/Backup")
                empty.onRequest = { _ in .refused }
                try? await recovery.takeAlong(.here("Photos"), to: "Photos 2026", in: empty) {
                    XCTAssertEqual(self.recovery.records(), [])
                    guard try await empty.rename(.here("Photos"), to: "Photos 2026") == .done else { throw Broken() }
                }
                try await recovery.recover(in: empty.scope, directory: empty)
                XCTAssertEqual(empty.requests.count, 1, "\(empty.requests)")
            }
        }
    }

    /// A move inside the server, to a free name and in the place of another folder. Wherever it ends, also with the app, each file is
    /// looked for in its own folder.
    func testB84AMovedFolderTakesItsFilesAlong() async throws {
        enum End: CaseIterable { case ok, refused, nameIsLost, nothingAnswers, endsBefore, endsAfter, takenAway }
        for end in End.allCases {
            for replaces in [false, true] {
                let context = "\(end) \(replaces)", folder = MadeUpFolder(.webdav, ["/Other/Photos": MadeUpFolder.folder("new")], at: "/Backup"), once = Told()
                if replaces {
                    folder.put("Photos", MadeUpFolder.folder("old"))
                    _ = await breaksOff(in: "Photos/Old")
                }
                let place = MadeUpFolder(.webdav, at: "/Other/Photos/Trip")
                place.onRequest = { _ in .lost(done: false) }
                try? await recovery.arrive("Child.txt", replacing: nil, in: place, inNewFolder: true, tell: { _ in }) { name, _ in place.put(name, self.new) }
                folder.onRequest = { [weak folder] request in
                    let isName = request == "rename /Other/Photos > Photos"
                    if isName { once.add(ReplaceEnd(how: .notSure)) }
                    switch end {
                    case .ok: return nil
                    case .refused: return isName ? .refused : nil
                    case .nameIsLost: return isName ? .lost(done: true) : nil
                    case .nothingAnswers: return once.all.isEmpty ? nil : .lost(done: true)
                    case .endsBefore: return isName ? .ends : nil
                    case .takenAway: return request.hasPrefix("rename") ? .ends : nil
                    case .endsAfter:
                        guard isName else { return nil }
                        folder?.put("Photos", folder?.thing("/Other/Photos"))          // it is done, and the app has ended
                        folder?.put("/Other/Photos", nil)
                        return .ends
                    }
                }
                try? await recovery.move("/Other/Photos", to: "Photos", replacing: folder.thing("Photos")?.look, in: folder, tell: { _ in })
                if end == .nothingAnswers { try? await recovery.recover(in: folder.scope, directory: folder) }
                folder.onRequest = nil
                if [.endsBefore, .endsAfter, .takenAway].contains(end) { recovery = OperationRecovery(directory: journal) }
                if end == .takenAway { folder.put("/Other/Photos", nil) }                // by somebody else
                for _ in 1...2 { try await recovery.recover(in: folder.scope, directory: folder) }
                let new = folder.texts.first { $0.value == "new" }?.key ?? "/Other/Photos"
                XCTAssertEqual(new, [.refused, .endsBefore, .takenAway].contains(end) ? "/Other/Photos" : "Photos", context)
                var wanted = [(new.hasPrefix("/") ? new : "/Backup/" + new) + "/Trip"]
                if replaces { wanted.append("/Backup/" + (try XCTUnwrap(folder.texts.first { $0.value == "old" }?.key)) + "/Old") }
                XCTAssertEqual(paths().filter { $0 != "/Backup" }, wanted.sorted(), context)
                recovery.records().forEach { recovery.finish($0.id) }
            }
        }
    }

    /// The app has ended right after the last clear yes, and the first look gets no answer. The move is kept in mind until one does.
    func testB84AMovedFolderIsKeptInMindWithoutAnAnswer() async throws {
        let folder = MadeUpFolder(.webdav, ["Other": MadeUpFolder.folder("new")], at: "/Backup")
        _ = await breaksOff(in: "Photos")
        var move = ReplaceRecord.moving("Other", replacing: nil, from: "/Backup/Photos")
        move.state = .done
        move.isRunning = false
        let record = OperationRecord(id: UUID(), scope: folder.scope, launch: UUID(), created: Date(), replace: move)
        try recovery.begin(record)
        recovery.release(record.id)
        folder.onRequest = { _ in .lost(done: false) }
        try await recovery.recover(in: folder.scope, directory: folder)
        XCTAssertEqual(paths(), ["/Backup", "/Backup/Photos"])
        folder.onRequest = nil
        try await recovery.recover(in: folder.scope, directory: folder)
        XCTAssertEqual(paths(), ["/Backup/Other"])
    }

    /// Stop, and at once a move of the folder, while the last answer about a file in it is still missing.
    func testB84AMovedFolderWaitsForItsLastFile() async throws {
        let folder = MadeUpFolder(.webdav, ["/Backup/Photos": MadeUpFolder.folder("new")], at: "/Other"), answers = DispatchSemaphore(value: 0)
        let child = MadeUpFolder(.webdav, at: "/Backup/Photos"), isWaiting = expectation(description: "the server doesn't answer")
        hold("rename .NX-", in: child, isWaiting, answers)
        let first = Task {
            try await self.recovery.arrive("Child.txt", replacing: nil, in: child, inNewFolder: true, tell: { _ in }) { name, _ in child.put(name, self.new) }
        }
        await fulfillment(of: [isWaiting], timeout: 5)
        first.cancel()
        do { try await first.value; XCTFail("Stop was pressed") } catch { XCTAssertTrue(error is TransferUncertain, "\(error)") }
        let second = Task { try await self.recovery.move("/Backup/Photos", to: "Photos", replacing: nil, in: folder) }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(folder.requests, [], "a file in it is still on its way")
        answers.signal()
        try await second.value
        XCTAssertEqual(folder.texts, ["Photos": "new"])
        XCTAssertEqual(child.texts, ["Child.txt": "new!!"])
        XCTAssertEqual(recovery.unseen().map(\.words), ["“Child.txt” was already on its way when the transfer was stopped. It has arrived in “Photos”."])
    }

    /// The new name has to wait as long as a copy is at work in the folder, for two seconds at most. On its way nobody begins in there.
    func testB84ARenameWaitsForTheFilesInAFolder() async throws {
        for answersSoon in [true, false] {
            let folder = MadeUpFolder(.webdav, ["Photos": MadeUpFolder.folder("old")], at: "/Backup"), answers = DispatchSemaphore(value: 0)
            let child = MadeUpFolder(.webdav, at: "/Backup/Photos"), isWaiting = expectation(description: "the server doesn't answer")
            hold("rename .NX-", in: child, isWaiting, answers)
            let first = Task {
                try await self.recovery.arrive("Child.txt", replacing: nil, in: child, inNewFolder: true, tell: { _ in }) { name, _ in child.put(name, self.new) }
            }
            await fulfillment(of: [isWaiting], timeout: 5)
            if answersSoon { DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { answers.signal() } }
            do {
                try await recovery.takeAlong(.here("Photos"), to: "Photos 2026", in: folder) {
                    do {
                        try await self.recovery.arrive("b.txt", replacing: nil, in: child, inNewFolder: true, tell: { _ in }) { _, _ in }
                        XCTFail("the folder is on its way")
                    } catch { XCTAssertEqual(error.localizedDescription, "Another transfer is updating “b.txt”.") }
                    _ = try await folder.rename(.here("Photos"), to: "Photos 2026")
                }
                XCTAssertTrue(answersSoon)
            } catch {
                XCTAssertFalse(answersSoon, "\(error)")
                XCTAssertEqual(error.localizedDescription, "NewExplorer is still at work in “Photos”. Rename or move it when that has ended.")
                answers.signal()
            }
            try await first.value
            XCTAssertEqual(folder.texts, [answersSoon ? "Photos 2026" : "Photos": "old"])
            XCTAssertEqual(child.texts, ["Child.txt": "new!!"])
            XCTAssertEqual(recovery.records(), [])
            // Afterwards everything goes on.
            try await recovery.arrive("b.txt", replacing: nil, in: child, inNewFolder: true, tell: { _ in }) { name, _ in child.put(name, self.new) }
            XCTAssertEqual(child.texts, ["Child.txt": "new!!", "b.txt": "new!!"])
        }
    }

    /// A look at a file in there counts too: at its end it saves the place that it has begun with.
    func testB84ARenameWaitsForALook() async throws {
        let folder = MadeUpFolder(.webdav, ["Photos": MadeUpFolder.folder("old")], at: "/Backup"), answers = DispatchSemaphore(value: 0)
        let scope = await breaksOff(in: "Photos"), child = MadeUpFolder(.webdav, at: scope.path)
        let isWaiting = expectation(description: "the server doesn't answer")
        hold("look ", in: child, isWaiting, answers)
        let look = Task { _ = try await self.recovery.recover(in: scope, directory: child) }
        await fulfillment(of: [isWaiting], timeout: 5)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { answers.signal() }
        try await recovery.takeAlong(.here("Photos"), to: "Photos 2026", in: folder) {
            let before = child.requests.count
            try await self.recovery.recover(in: scope, directory: child)
            XCTAssertEqual(child.requests.count, before, "nobody looks while the folder is on its way")
            _ = try await folder.rename(.here("Photos"), to: "Photos 2026")
        }
        try await look.value
        XCTAssertEqual(paths(), ["/Backup/Photos 2026"])
    }

    /// The app has ended while several folders were getting new names, and one of them has a hidden name. It gets its own one back, and
    /// the records of the files in it come along.
    func testB84AnInterruptedRenameOfFoldersTakesTheirFilesAlong() async throws {
        let folder = MadeUpFolder(.sftp, [".NX-rename-1": MadeUpFolder.folder("old")], at: "/Backup")
        _ = await breaksOff(in: ".NX-rename-1/Trip")
        let step = OperationRecord.RenameStep(original: "Photos", hidden: ".NX-rename-1", target: "Photos 2026", identity: nil)
        try recovery.begin(.rename(in: folder.scope, steps: [step], launch: recovery.launch))
        let next = OperationRecovery(directory: journal)
        try await next.recover(in: folder.scope, directory: folder)
        XCTAssertEqual(folder.texts, ["Photos": "old"])
        XCTAssertEqual(next.records().map(\.scope.path), ["/Backup/Photos/Trip"])
    }

    // MARK: Build 85: what was left of Build 84

    /// 4.25: Stop during the rename of the old file, and the server refuses it at once. Both files stay, and the new one's name is said.
    func testB85AfterStopTheNameOfTheNewFileIsSaid() async throws {
        let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old")]), asked = folder.thing("a.txt")!.look
        let isWaiting = expectation(description: "the rename is on its way"), answers = DispatchSemaphore(value: 0)
        folder.onRequest = { request in
            guard request.hasPrefix("rename a.txt") else { return nil }
            isWaiting.fulfill()
            await withCheckedContinuation { goOn in DispatchQueue.global().async { answers.wait(); goOn.resume() } }
            return .refused
        }
        let work = Task { try await self.copy("a.txt", over: asked, to: folder) { _ in } }
        await fulfillment(of: [isWaiting], timeout: 5)
        work.cancel()
        answers.signal()
        do {
            try await work.value
            XCTFail("nothing was replaced")
        } catch {
            XCTAssertTrue(TransferCenter.isSaidAfterStop(error), "\(error)")
            XCTAssertTrue(error.localizedDescription.contains("The new one is “a 2.txt”."), error.localizedDescription)
        }
        XCTAssertEqual(folder.texts, ["a.txt": "old", "a 2.txt": "new!!"])
        XCTAssertFalse(TransferCenter.isSaidAfterStop(ReplaceStopped(end: ReplaceEnd(how: .refused), errorDescription: "no")), "no name is left")
        XCTAssertFalse(TransferCenter.isSaidAfterStop(CancellationError()))
    }

    /// 4.26: a notice about a file waits until the folder that it arrives in has its own name.
    func testB85ANoticeWaitsForTheNameOfItsFolder() async throws {
        let folder = MadeUpFolder(.sftp, at: "/Backup"), told = Told()
        let watch = NotificationCenter.default.addObserver(forName: OperationRecovery.itemsKept, object: nil, queue: nil) { [recovery] note in
            if note.object as? OperationRecovery === recovery { told.add(ReplaceEnd(how: .done)) }
        }
        defer { NotificationCenter.default.removeObserver(watch) }
        try await recovery.arrive("Photos", replacing: nil, in: folder, prefix: ".NX-dir-", tell: { _ in }) { hidden, _ in
            let child = MadeUpFolder(.sftp, ["a.txt": MadeUpFolder.file("old")], at: "/Backup/" + hidden)
            child.onRequest = { $0.hasPrefix("delete") ? .refused : nil }
            // Nobody listens, so it stays in the record for the app's own notice.
            try await self.copy("a.txt", over: child.thing("a.txt")!.look, to: child)
            XCTAssertEqual(self.recovery.records().compactMap(\.server?.notice).count, 1)
            XCTAssertEqual(self.recovery.unseen(), [], "its folder has no name yet")
            folder.put(hidden, MadeUpFolder.folder("new"))
        }
        XCTAssertEqual(recovery.unseen().count, 1)
        XCTAssertEqual(paths(), ["/Backup/Photos"])
        XCTAssertEqual(told.all.count, 2, "the main screen looks again when the folder has its name")
    }

    /// 4.26: OK is tapped in the moment in which the records go along with their folder. The notice doesn't come back.
    func testB85AnOKWhileAFolderIsRenamedCounts() async throws {
        let folder = MadeUpFolder(.sftp, ["Photos": MadeUpFolder.folder("old")], at: "/Backup")
        let child = MadeUpFolder(.sftp, ["a.txt": MadeUpFolder.file("old")], at: "/Backup/Photos")
        child.onRequest = { $0.hasPrefix("delete") ? .refused : nil }
        try await copy("a.txt", over: child.thing("a.txt")!.look, to: child)
        let unseen = recovery.unseen(), once = Told(), tapped = expectation(description: "OK")
        XCTAssertEqual(unseen.count, 1)
        recovery.writer = { [recovery] data, url in
            // The write that gives the file's record its new place.
            if String(decoding: data, as: UTF8.self).contains("Photos 2026"), url.lastPathComponent.hasPrefix(self.recordOf(unseen, in: "/Backup/Photos") ?? "none"), once.all.isEmpty {
                once.add(ReplaceEnd(how: .done))
                Thread.detachNewThread {
                    recovery?.saw(unseen)
                    tapped.fulfill()
                }
                Thread.sleep(forTimeInterval: 0.3)
            }
            try data.write(to: url, options: .atomic)
        }
        try await recovery.takeAlong(.here("Photos"), to: "Photos 2026", in: folder) { _ = try await folder.rename(.here("Photos"), to: "Photos 2026") }
        await fulfillment(of: [tapped], timeout: 5)
        XCTAssertEqual(once.all.count, 1)
        XCTAssertEqual(recovery.unseen(), [])
        XCTAssertEqual(OperationRecovery(directory: journal).unseen(), [], "also not after a restart of the app")
    }
    private func recordOf(_ unseen: [OperationRecovery.Unseen], in path: String) -> String? {
        recovery.records().first { $0.scope.path == path }?.id.uuidString
    }

    /// 4.27: stopped before the first change, and somebody deletes the old file before the clean-up. The new one gets the name after all,
    /// and that is said.
    func testB85WhatArrivesAfterStopIsSaid() async throws {
        let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old")], at: "/Backup"), asked = folder.thing("a.txt")!.look
        let isWaiting = expectation(description: "the server doesn't answer"), answers = DispatchSemaphore(value: 0)
        let work = Task {
            try await self.recovery.arrive("a.txt", replacing: asked, in: folder, tell: { _ in }) { hidden, _ in
                folder.put(hidden, self.new)
                self.hold("look a.txt", in: folder, isWaiting, answers)
            }
        }
        await fulfillment(of: [isWaiting], timeout: 5)
        work.cancel()
        do {
            try await work.value
            XCTFail("it was stopped")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(recovery.unseen(), [])
        folder.put("a.txt", nil)
        let told = expectation(description: "the main screen hears it")
        let watch = NotificationCenter.default.addObserver(forName: OperationRecovery.itemsKept, object: nil, queue: nil) { [recovery] note in
            if note.object as? OperationRecovery === recovery { told.fulfill() }
        }
        defer { NotificationCenter.default.removeObserver(watch) }
        answers.signal()
        await fulfillment(of: [told], timeout: 5)
        XCTAssertEqual(folder.texts, ["a.txt": "new!!"])
        XCTAssertEqual(recovery.unseen().map(\.words), ["“a.txt” was already on its way when the transfer was stopped. It has arrived in “Backup”."])
    }

    /// 4.28: folder A waits for the last answer about a file. It is moved into B, stopped, and then B is moved into A.
    func testB85TwoMovesDoNotWaitForEachOther() async throws {
        let inA = MadeUpFolder(.sftp, ["/Backup/B": MadeUpFolder.folder("b")], at: "/Backup/A")
        let inB = MadeUpFolder(.sftp, ["/Backup/A": MadeUpFolder.folder("a")], at: "/Backup/B")
        let isWaiting = expectation(description: "the server doesn't answer"), answers = DispatchSemaphore(value: 0)
        hold("rename .NX-", in: inA, isWaiting, answers)
        let file = Task { try await self.recovery.arrive("Child.txt", replacing: nil, in: inA, inNewFolder: true, tell: { _ in }) { name, _ in inA.put(name, self.new) } }
        await fulfillment(of: [isWaiting], timeout: 5)
        let first = Task { try await self.recovery.move("/Backup/A", to: "A", replacing: nil, in: inB, tell: { _ in }) }
        try await Task.sleep(nanoseconds: 200_000_000)
        first.cancel()
        do {
            try await first.value
            XCTFail("it was stopped")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let ended = expectation(description: "the second move ends")
        let second = Task {
            defer { ended.fulfill() }
            try await self.recovery.move("/Backup/B", to: "B", replacing: nil, in: inA, tell: { _ in })
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        answers.signal()
        try await file.value
        await fulfillment(of: [ended], timeout: 5)
        second.cancel()
        try await second.value
        XCTAssertEqual(inA.texts["B"], "b")
        XCTAssertEqual(inB.texts, ["/Backup/A": "a"], "the first one has moved nothing")
        XCTAssertEqual(recovery.records(), [])
    }

    /// Without the records of the folders' own moves.
    private func placesOfFiles() -> [String] { recovery.records().filter { $0.server?.source == nil }.map(\.scope.path).sorted() }

    /// 4.29: the inner folder's new name was never confirmed, and then the outer one gets a new name too.
    func testB85TwoRenamesOneAfterTheOtherKeepTheirFiles() async throws {
        let scope = await breaksOff(in: "Trip/Photos"), top = MadeUpFolder(.webdav, ["Trip": MadeUpFolder.folder("trip")], at: "/Backup")
        XCTAssertEqual(scope.path, "/Backup/Trip/Photos")
        let trip = MadeUpFolder(.webdav, ["Photos": MadeUpFolder.folder("old")], at: "/Backup/Trip")
        trip.onRequest = { _ in .lost(done: true) }
        do {
            try await recovery.takeAlong(.here("Photos"), to: "Photos 2026", in: trip) {
                guard try await trip.rename(.here("Photos"), to: "Photos 2026") == .done else { throw Broken() }
            }
            XCTFail("no answer has come")
        } catch {}
        try await recovery.takeAlong(.here("Trip"), to: "Trip to the sea", in: top) { _ = try await top.rename(.here("Trip"), to: "Trip to the sea") }
        // The folder with its new name is opened.
        let now = MadeUpFolder(.webdav, ["Photos 2026": MadeUpFolder.folder("old")], at: "/Backup/Trip to the sea")
        try await recovery.recover(in: now.scope, directory: now)
        XCTAssertEqual(placesOfFiles(), ["/Backup/Trip to the sea/Photos 2026"])
    }

    /// The inner folder's new name was never confirmed on one server. Then a folder with the same path gets a new name on another server: the
    /// record of the first one stays as it is.
    func testB85ARenameOnAnotherServerChangesNothingHere() async throws {
        _ = await breaksOff(in: "Trip/Photos")
        let trip = MadeUpFolder(.webdav, ["Photos": MadeUpFolder.folder("old")], at: "/Backup/Trip")
        trip.onRequest = { _ in .lost(done: true) }
        try? await recovery.takeAlong(.here("Photos"), to: "Photos 2026", in: trip) {
            guard try await trip.rename(.here("Photos"), to: "Photos 2026") == .done else { throw Broken() }
        }
        let before = recovery.records()
        XCTAssertEqual(before.compactMap { $0.server?.source }, ["/Backup/Trip/Photos"])
        let other = MadeUpFolder(.webdav, ["Trip": MadeUpFolder.folder("trip")], at: "/Backup", host: "other")
        try await recovery.takeAlong(.here("Trip"), to: "Trip to the sea", in: other) { _ = try await other.rename(.here("Trip"), to: "Trip to the sea") }
        XCTAssertEqual(recovery.records(), before)
        // The folder on the first server is opened: its file is found below the new name.
        trip.onRequest = nil
        try await recovery.recover(in: trip.scope, directory: trip)
        XCTAssertEqual(placesOfFiles(), ["/Backup/Trip/Photos 2026"])
    }

    func testB85OnlyTheSameServerAccountAndShareAreOnePlace() {
        func place(_ kind: String = "smb", host: String = "nas", port: Int = 445, user: String = "me", _ path: String = "photos:2026") -> OperationScope {
            OperationScope(kind: kind, host: host, port: port, user: user, path: path)
        }
        XCTAssertTrue(place("smb", "photos:2026/december").isOnServer(of: place()))
        for other in [place(host: "pc"), place(port: 4450), place(user: "guest"), place("smb", "films:2026"), place("sftp", "photos:2026")] {
            XCTAssertFalse(other.isOnServer(of: place()), "\(other)")
        }
        XCTAssertTrue(place("webdav", "/a:b").isOnServer(of: place("webdav", "/c")), "a : is part of a name there")
    }

    /// 4.30: the iPhone is full. Either nothing is renamed, or the next look finds the files.
    func testB85ARenameOnAFullIPhoneLosesNothing() async throws {
        struct Full: Error {}
        for isFullAtOnce in [true, false] {
            let folder = MadeUpFolder(.webdav, ["Photos": MadeUpFolder.folder("old")], at: "/Backup"), context = "at once: \(isFullAtOnce)"
            _ = await breaksOff(in: "Photos")
            let written = Told()
            recovery.writer = { data, url in
                written.add(ReplaceEnd(how: .done))
                if isFullAtOnce || written.all.count > 1 { throw Full() }
                try data.write(to: url, options: .atomic)
            }
            do {
                try await recovery.takeAlong(.here("Photos"), to: "Photos 2026", in: folder) { _ = try await folder.rename(.here("Photos"), to: "Photos 2026") }
                XCTAssertFalse(isFullAtOnce)
            } catch {
                XCTAssertTrue(isFullAtOnce, "\(error)")
                XCTAssertEqual((error as? ExplorerError)?.why, .phoneFull)
                XCTAssertEqual(error.localizedDescription, ReplaceWords.cantRemember("Photos"))
            }
            XCTAssertEqual(folder.texts, [isFullAtOnce ? "Photos" : "Photos 2026": "old"], context)
            recovery.writer = { data, url in try data.write(to: url, options: .atomic) }
            // The folder around it is opened again, once with a restart of the app in between.
            if !isFullAtOnce { recovery = OperationRecovery(directory: journal) }
            try await recovery.recover(in: folder.scope, directory: folder)
            XCTAssertEqual(placesOfFiles(), ["/Backup/" + (isFullAtOnce ? "Photos" : "Photos 2026")], context)
            recovery.records().forEach { recovery.finish($0.id) }
        }
    }

    /// The server names a strong version for the folder, and it is another one than in the question. Then the folder stays. After its
    /// rename a version says nothing.
    func testB84AFolderWithAnotherVersionStays() async throws {
        for (then, now, stays) in [("\"1\"", "\"2\"", true), ("\"1\"", "\"1\"", false), (nil, "\"2\"", false), ("\"1\"", nil, false), (nil, nil, false)] as [(String?, String?, Bool)] {
            let folder = MadeUpFolder(.webdav, ["Photos": MadeUpFolder.folder("old", version: then)]), context = "\(then ?? "none") \(now ?? "none")"
            folder.onRequest = { [weak folder] request in
                if request.hasPrefix("look Photos (replaced"), folder?.thing(String(request.dropFirst(5))) != nil {
                    folder?.put(String(request.dropFirst(5)), MadeUpFolder.folder("theirs", version: "\"9\""))
                }
                return nil
            }
            do {
                try await recovery.arrive("Photos", replacing: folder.thing("Photos")!.look, in: folder, prefix: ".NX-dir-", tell: { _ in }) { hidden, _ in
                    folder.put(hidden, MadeUpFolder.folder("new"))
                    folder.put("Photos", MadeUpFolder.folder("theirs", version: now))
                }
                XCTAssertFalse(stays, context)
            } catch let stopped as ReplaceStopped {
                XCTAssertTrue(stays, context)
                XCTAssertEqual(stopped.end, ReplaceEnd(how: .changedMeanwhile, new: "Photos 2"))
                XCTAssertEqual(stopped.localizedDescription, "“Photos” was changed on the server meanwhile, so it wasn’t replaced. The new one is “Photos 2”.")
            }
            XCTAssertEqual(folder.texts["Photos"], stays ? "theirs" : "new", context)
            XCTAssertEqual(folder.requests.contains { $0.hasPrefix("rename Photos") }, !stays, context)
            if stays { XCTAssertEqual(folder.texts, ["Photos": "theirs", "Photos 2": "new"]) }
            XCTAssertEqual(recovery.records(), [], context)
        }
    }

    func testNothingIsReplacedWhenTheRecordCantBeSaved() async throws {
        let folder = MadeUpFolder(.smb, ["a.txt": MadeUpFolder.file("old")])
        recovery.writer = { _, _ in throw POSIXError(.ENOSPC) }
        do {
            try await copy("a.txt", over: folder.thing("a.txt")!.look, to: folder)
            XCTFail("No record")
        } catch { XCTAssertEqual((error as? POSIXError)?.code, .ENOSPC) }
        XCTAssertEqual(folder.texts, ["a.txt": "old"])
        XCTAssertEqual(folder.requests, [])
    }

    // MARK: Records of Build 83

    private func save(_ scope: OperationScope, version: Int?, backup: String, stage: String?, committed: Bool) throws -> OperationRecord {
        // A record of Build 83 has no version and no `server`. This is its JSON as it stands on the iPhone.
        var json: [String: Any] = [
            "id": UUID().uuidString, "kind": "replace", "launch": UUID().uuidString, "created": 1000.0, "committed": committed,
            "scope": ["kind": scope.kind, "host": scope.host, "port": scope.port, "user": scope.user, "path": scope.path],
            "name": "a.txt", "backup": backup, "steps": [[String: Any]](),
            "original": ["isFolder": false, "size": 3, "modified": 100.0], "incoming": ["isFolder": false, "size": 5, "modified": 500.0]
        ]
        if let stage { json["stage"] = stage }
        if let version { json["version"] = version }
        try Files.fm.createDirectory(at: journal, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: journal.appendingPathComponent(json["id"] as! String + ".json"))
        return try XCTUnwrap(recovery.records().first)
    }

    func testARecordOfBuild83DeletesNothingOnAServer() async throws {
        for committed in [false, true] {
            let folder = MadeUpFolder(.sftp, ["a.txt": new, ".NX-bak-1": MadeUpFolder.file("old"), ".NX-put-1": MadeUpFolder.file("part!", 500)])
            let record = try save(folder.scope, version: nil, backup: ".NX-bak-1", stage: ".NX-put-1", committed: committed)
            XCTAssertNil(record.version)
            XCTAssertNil(record.server)
            try await recovery.recover(in: folder.scope, directory: folder)
            XCTAssertEqual(Set(folder.texts.values), ["new!!", "old", "part!"])
            XCTAssertEqual(hidden(folder), [])
            XCTAssertEqual(folder.texts.keys.filter { $0.hasPrefix("Recovered-") }.count, 2)
            XCTAssertEqual(recovery.records(), [])
        }
    }

    /// Until Build 83 the base path wasn't in the record of a PC. So a record whose files aren't here may belong to another place.
    func testARecordOfBuild83StaysUntilItsFilesTurnUp() async throws {
        let older = OperationScope(kind: "made-up", host: "server", port: 0, user: "", path: "/x")
        let folder = MadeUpFolder(.webdav, ["a.txt": new])
        folder.olderScope = older
        _ = try save(older, version: nil, backup: ".NX-bak-1", stage: nil, committed: false)
        try await recovery.recover(in: folder.scope, directory: folder)
        XCTAssertEqual(recovery.records().count, 1)
        folder.put(".NX-bak-1", MadeUpFolder.file("old"))
        try await recovery.recover(in: folder.scope, directory: folder)
        XCTAssertEqual(recovery.records(), [])
        XCTAssertEqual(Set(folder.texts.values), ["new!!", "old"])
    }

    func testTheBasePathOfAPCIsPartOfTheRecord() {
        var pc = WebDAVCapabilities()
        pc.isCompanion = true
        pc.peerID = String(repeating: "a", count: 64)
        pc.rootID = String(repeating: "b", count: 64)
        let one = OperationScope.webDAV(baseURLString: "https://pc.local:8443/one", capabilities: pc, path: "/Photos")
        let two = OperationScope.webDAV(baseURLString: "https://pc.local:8443/two", capabilities: pc, path: "/Photos")
        let wifi = OperationScope.webDAV(baseURLString: "https://192.168.1.5:9000/one/", capabilities: pc, path: "/Photos")
        XCTAssertNotEqual(one, two)
        XCTAssertEqual(one, wifi, "the way to the PC doesn't count")
        XCTAssertEqual(one.path, "/one/Photos")
        XCTAssertEqual(OperationScope.webDAV(baseURLString: "https://pc.local:8443", capabilities: pc, path: "/Photos").path, "/Photos")
    }

    // MARK: SFTP and SMB

    func testWhatSFTPTellsAboutAName() {
        func look(_ mode: UInt32?) -> ServerLook {
            var all = SFTPFileAttributes(size: 7, accessModificationTime: .init(accessTime: Date(timeIntervalSince1970: 1), modificationTime: Date(timeIntervalSince1970: 1_700_000_000)))
            all.permissions = mode
            return SFTPSession.look(of: all)
        }
        XCTAssertEqual(look(0o100644), ServerLook(kind: .file, size: 7, date: 1_700_000_000))
        XCTAssertEqual(look(nil), ServerLook(kind: .file, size: 7, date: 1_700_000_000), "a server that doesn't tell the kind")
        XCTAssertEqual(look(0o040755), ServerLook(kind: .folder, date: 1_700_000_000))
        XCTAssertEqual(look(0o120777).kind, .link)
        XCTAssertEqual(look(0o140755).kind, .link, "a socket: nothing here touches it")
        XCTAssertFalse(SFTPSession.look(of: SFTPFileAttributes()).isTold, "without a size and a date nobody can say that it is unchanged")
    }

    /// The number counts only from the look right before the deletion. It can be larger than an `Int64`.
    func testReplaceAndMoveOnADiskWithoutLastingNumbers() async throws {
        let local = try Files.workspace()
        defer { try? Files.fm.removeItem(at: local) }
        try Data("new!!".utf8).write(to: local.appendingPathComponent("a.txt"))
        let disk = FATDisk(["/a.txt": (Data("old".utf8), 100), "/b.txt": (Data("bee".utf8), 200)])
        let share = try Share(host: "fat-\(UUID().uuidString)", share: "Stick", user: "tester", password: "", backend: disk)
        _ = try await Transfer.run(Entry(id: "a.txt", name: "a.txt", isFolder: false, bytes: 5, date: nil), from: .local(local),
                                   to: .share(share, "/"), move: false, hooks: TransferHooks(resolve: { _ in .replace }))
        XCTAssertEqual(disk.contents, ["/a.txt": Data("new!!".utf8), "/b.txt": Data("bee".utf8)])
        let row = try await share.entries("/").first { $0.name == "b.txt" }
        _ = try await Transfer.run(try XCTUnwrap(row), from: .share(share, "/"), to: .local(local), move: true, hooks: TransferHooks())
        XCTAssertEqual(disk.contents, ["/a.txt": Data("new!!".utf8)])
        XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent("b.txt")), Data("bee".utf8))
        XCTAssertEqual(disk.deletions.count, 2)
        for number in disk.deletions { XCTAssertGreaterThan(try XCTUnwrap(number), UInt64(Int64.max)) }
    }

    /// The person renames and moves a folder with something hidden in it. Also when only the capital letters change, on the way over a
    /// hidden name. Then it is found where the folder is now.
    func testB84AHiddenFileIsFoundAfterARenameOnANetworkDrive() async throws {
        let disk = FATDisk([:], folders: ["/Photos", "/Photos/Trip", "/Other"]), recovery = OperationRecovery.shared
        let share = try Share(host: "fat-\(UUID().uuidString)", share: "Stick", user: "tester", password: "", backend: disk)
        func folder(_ name: String) -> Entry { Entry(id: name, name: name, isFolder: true, bytes: nil, date: nil) }
        var path = "/Photos"
        for (number, next) in ["/Photos 2026", "/PHOTOS 2026", "/Other/PHOTOS 2026"].enumerated() {
            let record = OperationRecord(id: UUID(), scope: .share(share, path + "/Trip"), launch: UUID(), created: Date(),
                                         replace: .arriving("\(number).txt", replacing: nil, hidden: ".NX-put-\(number)"))
            try recovery.begin(record)
            recovery.release(record.id)
            disk.write(path + "/Trip/.NX-put-\(number)", "new!!")
            if next.hasPrefix("/Other") {
                _ = try await Transfer.run(folder("PHOTOS 2026"), from: .share(share, "/"), to: .share(share, "/Other"), move: true, hooks: TransferHooks())
            } else {
                try await FileActions.perform(.rename(folder(String(path.dropFirst())), String(next.dropFirst())), at: .share(share, "/"))
            }
            path = next
            _ = try await share.entries(path + "/Trip")
            XCTAssertEqual(disk.contents.count, number + 1)
            for (name, _) in disk.contents { XCTAssertTrue(name.hasPrefix(path + "/Trip/\(number)") || !name.contains(".NX-"), "\(disk.contents.keys)") }
        }
        XCTAssertEqual(disk.contents.count, 3)
        recovery.saw(recovery.unseen())
    }

    func testTheNumberComesWholeOutOfTheEnginesAnswer() throws {
        func sight(_ json: String) throws -> ServerSight { try RustSMB2Backend.sight(Data(json.utf8)) }
        XCTAssertEqual(try sight(#"{"kind":"file","size":7,"mtime":1700000000.123,"number":18446744073709551614}"#),
                       .thing(ServerLook(kind: .file, size: 7, date: Date(timeIntervalSince1970: 1700000000.123).timeIntervalSince1970, number: UInt64.max - 1)))
        XCTAssertEqual(try sight(#"{"kind":"folder","size":0,"mtime":null,"number":null}"#), .thing(ServerLook(kind: .folder)))
        XCTAssertEqual(try sight("null"), .nothing)
        XCTAssertThrowsError(try sight("{}"))
    }

    /// A folder has got the name after the person's tap on Delete, or the file has changed.
    func testSMBDeletesOnlyTheVeryFile() async {
        let disk = FATDisk(["/a.txt": (Data("old".utf8), 100)])
        let seen = ServerLook(kind: .file, size: 3, date: 100)
        for other in [ServerLook(kind: .file, size: 3, date: 101), ServerLook(kind: .file, size: 4, date: 100), ServerLook(kind: .folder)] {
            let end = await disk.deleteFile(atPath: "/a.txt", like: other)
            XCTAssertEqual(end, .changed)
        }
        XCTAssertEqual(disk.deletions.count, 0, "nothing is sent")
        let first = await disk.deleteFile(atPath: "/a.txt", like: seen), second = await disk.deleteFile(atPath: "/a.txt", like: seen)
        XCTAssertEqual(first, .deleted)
        XCTAssertEqual(second, .gone)
    }
}

/// An SMB server on a disk with FAT, made up: each rename and each while gives a file another number. It takes `A.TXT` and `a.txt` for
/// the same name.
final class FATDisk: SMBBackend, @unchecked Sendable {
    typealias File = (data: Data, date: Double)
    private struct Thing { var name: String; var data: Data?; var date: Double }
    private let lock = NSLock()
    private var things: [String: Thing] = [:]
    private var number = UInt64(Int64.max) + 7
    private var log: [String] = []
    var deletions: [UInt64?] = []
    init(_ files: [String: File], folders: [String] = []) {
        for (path, file) in files { things[path.lowercased()] = Thing(name: path, data: file.data, date: file.date) }
        for path in folders { things[path.lowercased()] = Thing(name: path, data: nil, date: 50) }
    }
    var contents: [String: Data] { lock.withLock { Dictionary(uniqueKeysWithValues: things.values.compactMap { thing in thing.data.map { (thing.name, $0) } }) } }
    /// Somebody else's change. Without `text` it is a folder, and with a date below zero the server doesn't name one.
    func write(_ path: String, _ text: String?, date: Double = 500) {
        lock.withLock { things[path.lowercased()] = Thing(name: path, data: text.map { Data($0.utf8) }, date: date) }
    }
    /// Every request that changes something.
    var changes: [String] { lock.withLock { log } }

    var activeEngine: SMBEngine { .rust }
    var deletesOnlyFiles: Bool { true }
    func connect(share: String) async throws {}
    func disconnect() async throws {}
    func listShares() async throws -> [String] { [] }
    func contentsOfDirectory(atPath path: String) async throws -> [SMBRemoteEntry] {
        let inside = (path == "/" ? "" : path.lowercased()) + "/"
        return lock.withLock {
            things.filter { $0.key.hasPrefix(inside) && !$0.key.dropFirst(inside.count).contains("/") }.values.sorted { $0.name < $1.name }.map {
                SMBRemoteEntry(name: ($0.name as NSString).lastPathComponent, isDirectory: $0.data == nil, size: $0.data.map { Int64($0.count) },
                               modified: $0.date < 0 ? nil : Date(timeIntervalSince1970: $0.date))
            }
        }
    }
    func fileSize(atPath path: String) async throws -> Int64? { lock.withLock { things[path.lowercased()]?.data.map { Int64($0.count) } } }
    func createDirectory(atPath path: String) async throws {
        try lock.withLock {
            log.append("new folder \(path)")
            guard things[path.lowercased()] == nil else { throw ExplorerError("taken") }
            things[path.lowercased()] = Thing(name: path, data: nil, date: 60)
        }
    }
    func moveItem(atPath source: String, toPath destination: String) async throws {
        let reply = await renameOnce(atPath: source, toPath: destination)
        if reply.answer != .done { throw ExplorerError("taken") }
    }
    func removeItem(atPath path: String) async throws { XCTFail("Only the deletion of one file") }
    func downloadItem(atPath path: String, to localURL: URL, maximumReadSize: Int?, trace: (@Sendable (String) -> Void)?,
                      progress: @Sendable @escaping (_ bytes: Int64, _ total: Int64) -> Bool) async throws {
        let data = try XCTUnwrap(lock.withLock { things[path.lowercased()]?.data })
        try data.write(to: localURL)
        _ = progress(Int64(data.count), Int64(data.count))
    }
    func uploadItem(at localURL: URL, toPath path: String, trace: (@Sendable (String) -> Void)?,
                    progress: @Sendable @escaping (_ bytes: Int64) -> Bool) async throws {
        let data = try Data(contentsOf: localURL)
        lock.withLock {
            log.append("upload \(path)")
            things[path.lowercased()] = Thing(name: path, data: data, date: 900)
        }
        _ = progress(Int64(data.count))
    }
    func look(atPath path: String) async -> ServerSight {
        lock.withLock {
            number += 1
            guard let thing = things[path.lowercased()] else { return .nothing }
            return .thing(ServerLook(kind: thing.data == nil ? .folder : .file, size: thing.data.map { Int64($0.count) },
                                     date: thing.date < 0 ? nil : thing.date, number: number))
        }
    }
    func renameOnce(atPath source: String, toPath destination: String) async -> ServerReply {
        lock.withLock {
            log.append("rename \(source)")
            let from = source.lowercased(), to = destination.lowercased()
            guard things[to] == nil || from == to, var thing = things.removeValue(forKey: from) else { return ServerReply(.refused) }
            thing.name = destination
            things[to] = thing
            for (key, inside) in things where key.hasPrefix(from + "/") {
                things[key] = nil
                let rest = String(inside.name.dropFirst(source.count))
                things[(destination + rest).lowercased()] = Thing(name: destination + rest, data: inside.data, date: inside.date)
            }
            return ServerReply(.done)
        }
    }
    func deleteFile(atPath path: String, exactly seen: ServerLook) async -> ServerDeletion {
        lock.withLock {
            log.append("delete \(path)")
            deletions.append(seen.number)
            guard let thing = things[path.lowercased()] else { return .gone }
            guard let data = thing.data, seen.number == number, seen.size == Int64(data.count), seen.date == (thing.date < 0 ? nil : thing.date) else { return .changed }
            things[path.lowercased()] = nil
            return .deleted
        }
    }
}

/// Another WebDAV server than the PC, made up. It writes down every request and can answer one with any status, or not at all.
final class PlainWebDAVServer: @unchecked Sendable {
    struct Item { var data: Data?; var date = 1_700_000_000.0; var version = 1 }
    struct Request { var method: String, path: String, headers: [String: String], body: Data }
    enum Way { case status(Int, applies: Bool), hangsUp(applies: Bool), xml(String), sendsTo(String), says([String], String) }
    enum Versions { case strong, weak, none }

    private let listener: NWListener
    private let lock = NSLock()
    private var items: [String: Item] = ["/": Item()]
    private var seen: [Request] = []
    private let versions: Versions
    var way: (@Sendable (Request) -> Way?)?

    init(_ versions: Versions = .strong) throws {
        self.versions = versions
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }
    func start() async throws -> WebDAVSession {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            self?.read(connection, Data())
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else { throw ExplorerError("listener did not start") }
        return try await WebDAVSession.connect(url: "http://127.0.0.1:\(port)", link: .wifi, auth: .none)
    }
    func stop() { listener.cancel() }

    var files: [String: String] { lock.withLock { items.filter { $0.key != "/" }.mapValues { $0.data.map { String(decoding: $0, as: UTF8.self) } ?? "folder" } } }
    var requests: [Request] { lock.withLock { seen } }
    func sent(_ method: String) -> [Request] { requests.filter { $0.method == method } }
    func forget() { lock.withLock { seen = [] } }
    func write(_ path: String, _ text: String?, date: Double = 1_700_000_000) {
        lock.withLock { items[path] = Item(data: text.map { Data($0.utf8) }, date: date, version: (items[path]?.version ?? 0) + 1) }
    }

    private func read(_ connection: NWConnection, _ before: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isOver, _ in
            guard let self else { return connection.cancel() }
            let all = before + (data ?? Data())
            guard let request = Self.request(all) else { return isOver ? connection.cancel() : self.read(connection, all) }
            guard let answer = self.answer(request) else { return connection.cancel() }
            connection.send(content: answer, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
    private static func request(_ data: Data) -> Request? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let words = lines[0].components(separatedBy: " ")
        guard words.count > 1 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = data[end.upperBound...]
        guard body.count >= Int(headers["content-length"] ?? "0") ?? 0 else { return nil }
        return Request(method: words[0], path: path(words[1]), headers: headers, body: Data(body))
    }
    private static func path(_ raw: String) -> String {
        let path = URL(string: raw)?.path ?? raw
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path.isEmpty ? "/" : path
    }

    private func answer(_ request: Request) -> Data? {
        let way = self.way?(request)
        return lock.withLock {
            seen.append(request)
            switch way {
            case let .status(status, applies)?:
                if applies { _ = apply(request) }
                return Self.http(status)
            case let .hangsUp(applies)?:
                if applies { _ = apply(request) }
                return nil
            case let .xml(text)?: return Self.http(207, text)
            case let .sendsTo(address)?: return Self.http(302, headers: ["Location: " + address])
            case let .says(headers, text)?: return Self.http(200, text, headers: headers)
            case nil: return apply(request)
            }
        }
    }
    private func etag(_ item: Item) -> String {
        switch versions {
        case .strong: return "\"v\(item.version)\""
        case .weak: return "W/\"v\(item.version)\""
        case .none: return ""
        }
    }
    private func apply(_ request: Request) -> Data {
        let path = request.path
        switch request.method {
        case "OPTIONS": return Self.http(200, headers: ["DAV: 1, 2", "Allow: OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, MOVE, MKCOL"])
        case "PROPFIND":
            guard items[path] != nil else { return Self.http(404) }
            let inside = path == "/" ? "/" : path + "/"
            let rows = [path] + (request.headers["depth"] == "0" ? [] : items.keys.filter {
                $0 != "/" && $0 != path && $0.hasPrefix(inside) && !$0.dropFirst(inside.count).contains("/")
            }.sorted())
            let text = rows.map { name -> String in
                let item = items[name]!
                let version = etag(item)
                let date = DateFormatter()
                date.locale = Locale(identifier: "en_US_POSIX")
                date.timeZone = TimeZone(identifier: "GMT")
                date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
                return "<D:response><D:href>\(name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!)</D:href><D:propstat><D:prop>"
                    + (item.data == nil ? "<D:resourcetype><D:collection/></D:resourcetype>" : "<D:resourcetype/><D:getcontentlength>\(item.data!.count)</D:getcontentlength>")
                    + (item.date < 0 ? "" : "<D:getlastmodified>\(date.string(from: Date(timeIntervalSince1970: item.date)))</D:getlastmodified>")
                    + (version.isEmpty ? "" : "<D:getetag>\(version.replacingOccurrences(of: "\"", with: "&quot;"))</D:getetag>")
                    + "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
            }.joined()
            return Self.http(207, "<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\">\(text)</D:multistatus>")
        case "GET", "HEAD":
            guard let data = items[path]?.data else { return Self.http(404) }
            return Self.http(200, String(decoding: data, as: UTF8.self))
        case "PUT":
            items[path] = Item(data: request.body, date: 1_700_000_500, version: (items[path]?.version ?? 0) + 1)
            return Self.http(201)
        case "MOVE":
            let to = Self.path(request.headers["destination"] ?? "")
            guard let item = items[path] else { return Self.http(404) }
            guard items[to] == nil || request.headers["overwrite"] == "T" else { return Self.http(412) }
            items[path] = nil
            items[to] = item
            for (key, inside) in items where key.hasPrefix(path + "/") {
                items[key] = nil
                items[to + key.dropFirst(path.count)] = inside
            }
            return Self.http(201)
        case "MKCOL":
            guard items[path] == nil else { return Self.http(405) }
            items[path] = Item()
            return Self.http(201)
        case "DELETE":
            guard let item = items[path] else { return Self.http(404) }
            if let version = request.headers["if-match"], version != etag(item) { return Self.http(412) }
            items = items.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
            return Self.http(204)
        default: return Self.http(405)
        }
    }
    private static func http(_ status: Int, _ body: String = "", headers: [String] = []) -> Data {
        let lines = ["HTTP/1.1 \(status) X", "Content-Length: \(body.utf8.count)", "Connection: close"] + headers
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }
}

/// The five steps on another WebDAV server, and which of its answers count as a yes.
final class ServerPlacesWebDAVTests: XCTestCase {
    private func with(_ versions: PlainWebDAVServer.Versions = .strong, _ body: (PlainWebDAVServer, WebDAVSession, URL) async throws -> Void) async throws {
        let server = try PlainWebDAVServer(versions), local = try Files.workspace()
        defer { server.stop(); try? Files.fm.removeItem(at: local) }
        let session = try await server.start()
        XCTAssertFalse(session.capabilities.isCompanion)
        server.forget()
        try await body(server, session, local)
    }
    private func copy(_ text: String, _ name: String, _ local: URL, to session: WebDAVSession, tell: ((ReplaceEnd) -> Void)? = nil) async throws {
        let file = local.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        try await session.uploadFile(at: file, toPath: "/" + name, replacing: true, tell: tell)
    }

    /// 202 "will be done", 207 "in part", every other 2xx and every 5xx are no yes and no no. Each request goes out once.
    func testOnlyAClearYesIsAYes() async throws {
        let table: [(status: Int, move: ServerAnswer, deletion: ServerAnswer)] = [
            (200, .done, .done), (201, .done, .noAnswer(inPart: false)), (202, .noAnswer(inPart: false), .noAnswer(inPart: false)),
            (204, .done, .done), (206, .noAnswer(inPart: false), .noAnswer(inPart: false)), (207, .noAnswer(inPart: true), .noAnswer(inPart: true)),
            (400, .refused, .refused), (403, .refused, .refused), (404, .refused, .refused), (409, .refused, .refused), (412, .refused, .refused),
            (423, .refused, .refused), (500, .noAnswer(inPart: false), .noAnswer(inPart: false)), (503, .noAnswer(inPart: false), .noAnswer(inPart: false)),
            (507, .noAnswer(inPart: false), .noAnswer(inPart: false))
        ]
        try await with { server, session, _ in
            server.write("/a.txt", "old")
            for row in table {
                server.way = { $0.method == "MOVE" || $0.method == "DELETE" ? .status(row.status, applies: false) : nil }
                server.forget()
                let move = await session.moveOnce(from: "/a.txt", to: "/b.txt", mark: nil)
                let deletion = await session.deleteOnce(atPath: "/a.txt", version: nil, mark: nil)
                XCTAssertEqual(move.answer, row.move, "MOVE \(row.status)")
                XCTAssertEqual(deletion.reply.answer, row.deletion, "DELETE \(row.status)")
                XCTAssertEqual(server.requests.map(\.method), ["MOVE", "DELETE"], "\(row.status)")
                XCTAssertEqual(server.requests.first?.headers["overwrite"], "F")
            }
            server.way = { $0.method == "MOVE" ? .hangsUp(applies: true) : nil }
            let lost = await session.moveOnce(from: "/a.txt", to: "/b.txt", mark: nil)
            XCTAssertEqual(lost.answer, .noAnswer(inPart: false))
        }
    }

    /// 404 is the only way to say that nothing is there.
    func testALookThatCantBeReadIsNoAnswer() async throws {
        try await with { server, session, _ in
            server.write("/a.txt", "old")
            server.write("/Photos", nil)
            let file = await session.look(atPath: "/a.txt"), folder = await session.look(atPath: "/Photos"), nothing = await session.look(atPath: "/b.txt")
            XCTAssertEqual(file, .thing(ServerLook(kind: .file, size: 3, date: 1_700_000_000, version: "\"v1\"")))
            guard case let .thing(there) = folder else { return XCTFail("\(folder)") }
            XCTAssertEqual(there.kind, .folder)
            XCTAssertEqual(nothing, .nothing)
            let inside = "<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/a.txt</D:href><D:status>HTTP/1.1 404 Not Found</D:status></D:response></D:multistatus>"
            for (way, sight) in [(PlainWebDAVServer.Way.status(500, applies: false), ServerSight.noAnswer), (.status(403, applies: false), .noAnswer),
                                 (.hangsUp(applies: false), .noAnswer), (.xml("<D:multistatus"), .noAnswer), (.xml(inside), .nothing),
                                 (.xml("<D:multistatus xmlns:D=\"DAV:\"></D:multistatus>"), .noAnswer)] {
                server.way = { $0.method == "PROPFIND" ? way : nil }
                let look = await session.look(atPath: "/a.txt")
                XCTAssertEqual(look, sight, "\(way)")
            }
        }
    }

    func testOnlyAStrongVersionCounts() {
        XCTAssertEqual(WebDAVXMLParser.strongVersion(" \"abc\" "), "\"abc\"")
        for weak in ["W/\"abc\"", "w/\"abc\"", "abc", "\"\"", "\"", ""] { XCTAssertNil(WebDAVXMLParser.strongVersion(weak), weak) }
    }

    /// Nothing is ever overwritten: the old one goes only after the new one has its name, and only this very version of it.
    func testACopyReplacesAFile() async throws {
        for versions in [PlainWebDAVServer.Versions.strong, .weak, .none] {
            try await with(versions) { server, session, local in
                server.write("/a.txt", "old")
                try await copy("new!!", "a.txt", local, to: session)
                XCTAssertEqual(server.files, ["/a.txt": "new!!"], "\(versions)")
                XCTAssertEqual(server.requests.map(\.method).filter { $0 != "PROPFIND" }, ["PUT", "MOVE", "MOVE", "DELETE"])
                XCTAssertTrue(server.sent("MOVE").allSatisfy { $0.headers["overwrite"] == "F" })
                XCTAssertTrue(server.sent("PUT")[0].path.hasPrefix("/.NX-put-"))
                XCTAssertTrue(server.sent("DELETE")[0].path.hasPrefix("/.NX-bak-"))
                XCTAssertEqual(server.sent("DELETE")[0].headers["if-match"] != nil, versions == .strong)
            }
        }
    }

    func testSomebodyWritesDuringTheUpload() async throws {
        try await with { server, session, local in
            server.write("/a.txt", "old")
            server.way = { [weak server] in
                if $0.method == "PUT" { server?.write("/a.txt", "their") }                // the same day, another version
                return nil
            }
            do {
                try await copy("new!!", "a.txt", local, to: session)
                XCTFail("replaced")
            } catch let stopped as ReplaceStopped {
                XCTAssertEqual(stopped.end.how, .changedMeanwhile)
                XCTAssertEqual(server.files, ["/a.txt": "their", "/" + (stopped.end.new ?? ""): "new!!"])
            }
            XCTAssertEqual(server.sent("DELETE").count, 0)
        }
    }

    /// A whole folder with one file two levels down, as the person copies it.
    private func copyFolder(_ text: String, _ local: URL, to session: WebDAVSession, _ left: ReplacedNames) async throws {
        let trip = local.appendingPathComponent("Photos/Trip")
        try Files.fm.createDirectory(at: trip, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: trip.appendingPathComponent("Child.txt"))
        _ = try await Transfer.run(Entry(id: "Photos", name: "Photos", isFolder: true, bytes: nil, date: nil), from: .local(local), to: .webdav(session, "/"),
                                   move: false, hooks: TransferHooks(resolve: { _ in .replace }, replaced: { left.add($0, $1) }))
    }

    /// The connection breaks after a file has arrived, and the second try replaces the folder before anybody has opened it. Both files
    /// can be found, each one in its own folder.
    func testB84ASecondTryAfterABreak() async throws {
        try await with { server, session, local in
            let broken = Told(), left = ReplacedNames()
            server.way = { request in
                if request.method == "MOVE" { broken.add(ReplaceEnd(how: .notSure)) }
                return broken.all.isEmpty ? nil : .hangsUp(applies: false)
            }
            do {
                try await copyFolder("first", local, to: session, left)
                XCTFail("the connection is broken")
            } catch { XCTAssertTrue(error is TransferUncertain, "\(error)") }
            XCTAssertTrue(server.files.keys.contains { $0.hasPrefix("/Photos/Trip/.NX-put-") }, "\(server.files)")
            server.way = nil
            try await copyFolder("second", local, to: session, left)
            let old = try XCTUnwrap(server.files.keys.first { $0.hasPrefix("/Photos (replaced ") && !$0.dropFirst().contains("/") })
            for folder in ["/", old, old + "/Trip", "/Photos", "/Photos/Trip"] { _ = try await Directory.list(.webdav(session, folder)) }
            XCTAssertEqual(server.files, ["/Photos": "folder", "/Photos/Trip": "folder", "/Photos/Trip/Child.txt": "second",
                                          old: "folder", old + "/Trip": "folder", old + "/Trip/Child.txt": "first"])
            let said = OperationRecovery.shared.unseen().filter { $0.words.contains("Child.txt") }
            XCTAssertEqual(said.map(\.words), ["A copy into “Trip” was interrupted. The new one is “Child.txt”."])
            OperationRecovery.shared.saw(OperationRecovery.shared.unseen())
        }
    }

    /// The connection breaks after a file has arrived, and then the person renames the folder, moves it, or gives it one of several new
    /// names, before anybody has opened it. The file is found where the folder is now, also when the answer to that got lost.
    func testB84AHiddenFileIsFoundAfterARenameAndAMove() async throws {
        for isLost in [false, true] {
            for (way, now) in [("rename", "/Photos 2026"), ("several", "/Photos 2026"), ("move", "/Other/Photos")] {
                try await with { server, session, local in
                    let left = ReplacedNames()
                    server.write("/Other", nil)
                    server.way = { $0.method == "MOVE" ? .status(503, applies: false) : nil }
                    do {
                        try await copyFolder("first", local, to: session, left)
                        XCTFail("the server doesn't answer")
                    } catch { XCTAssertTrue(error is TransferUncertain, "\(error)") }
                    server.way = { isLost && $0.method == "MOVE" ? .hangsUp(applies: true) : nil }
                    let photos = Entry(id: "Photos", name: "Photos", isFolder: true, bytes: nil, date: nil)
                    do {
                        switch way {
                        case "rename": try await FileActions.perform(.rename(photos, "Photos 2026"), at: .webdav(session, "/"))
                        case "several": _ = try await BatchRenameExecutor.execute([(photos, "Photos 2026")], at: .webdav(session, "/"))
                        default: _ = try await Transfer.run(photos, from: .webdav(session, "/"), to: .webdav(session, "/Other"), move: true, hooks: TransferHooks())
                        }
                    } catch { XCTAssertTrue(isLost && way == "move", "\(way): \(error)") }
                    server.way = nil
                    for folder in ["/", "/Other", now, now + "/Trip"] { _ = try await Directory.list(.webdav(session, folder)) }
                    XCTAssertEqual(server.files, ["/Other": "folder", now: "folder", now + "/Trip": "folder", now + "/Trip/Child.txt": "first"], "\(way) \(isLost)")
                    let said = OperationRecovery.shared.unseen().filter { $0.words.contains("Child.txt") }
                    XCTAssertEqual(said.map(\.words), ["A copy into “Trip” was interrupted. The new one is “Child.txt”."], way)
                    OperationRecovery.shared.saw(OperationRecovery.shared.unseen())
                }
            }
        }
    }

    /// Somebody else changes something in the folder while the new one is on its way. The date stays the same.
    func testB84SomebodyChangesAFolderDuringTheUpload() async throws {
        for versions in [PlainWebDAVServer.Versions.strong, .weak, .none] {
            try await with(versions) { server, session, local in
                let left = ReplacedNames()
                server.write("/Photos", nil)
                server.write("/Photos/theirs.txt", "before")
                server.way = { [weak server] in
                    if $0.method == "PUT" {
                        server?.write("/Photos/theirs.txt", "their edit")
                        server?.write("/Photos", nil)
                    }
                    return nil
                }
                do {
                    try await copyFolder("new", local, to: session, left)
                    XCTAssertNotEqual(versions, .strong)
                    let old = try XCTUnwrap(left.all.first?.end.old)
                    XCTAssertEqual(server.files["/" + old + "/theirs.txt"], "their edit", "\(versions): both stay, as before")
                    XCTAssertEqual(server.files["/Photos/Trip/Child.txt"], "new")
                } catch let stopped as ReplaceStopped {
                    XCTAssertEqual(versions, .strong)
                    XCTAssertEqual(stopped.end, ReplaceEnd(how: .changedMeanwhile, new: "Photos 2"))
                    XCTAssertEqual(server.files, ["/Photos": "folder", "/Photos/theirs.txt": "their edit",
                                                  "/Photos 2": "folder", "/Photos 2/Trip": "folder", "/Photos 2/Trip/Child.txt": "new"])
                }
            }
        }
    }

    /// The upload itself: a clear no takes the unfinished file away, "will be done later" and no answer leave it, with a visible name.
    func testAnUploadWithoutAClearYes() async throws {
        for (way, isUnclear) in [(PlainWebDAVServer.Way.status(507, applies: true), true), (.status(202, applies: true), true),
                                 (.status(413, applies: true), false), (.status(403, applies: false), false)] {
            try await with { server, session, local in
                server.write("/a.txt", "old")
                server.way = { $0.method == "PUT" ? way : nil }
                var ends: [ReplaceEnd] = []
                do {
                    try await copy("new!!", "a.txt", local, to: session) { ends.append($0) }
                    XCTFail("\(way)")
                } catch {
                    XCTAssertFalse(error is ReplaceStopped, "the upload has its own words")
                }
                let others = server.files.filter { $0.key != "/a.txt" }
                XCTAssertEqual(server.files["/a.txt"], "old")
                XCTAssertEqual(others.count, isUnclear ? 1 : 0, "\(way) \(others)")
                XCTAssertFalse(others.keys.contains { $0.contains("/.NX-") })
                XCTAssertEqual(ends.compactMap(\.new).map { "/" + $0 }, Array(others.keys), "\(way)")
            }
        }
    }

    /// A move away from the server deletes its source only with a strong version, and says so when the answer is missing.
    func testTheSourceOfAMove() async throws {
        for (versions, status, stays) in [(PlainWebDAVServer.Versions.strong, nil, false), (.weak, nil, true), (.none, nil, true),
                                          (.strong, 500, true), (.strong, 403, true)] as [(PlainWebDAVServer.Versions, Int?, Bool)] {
            try await with(versions) { server, session, local in
                server.write("/a.txt", "old")
                if let status { server.way = { $0.method == "DELETE" ? .status(status, applies: false) : nil } }
                let row = try await session.entries("/").first
                do {
                    _ = try await Transfer.run(try XCTUnwrap(row), from: .webdav(session, "/"), to: .local(local), move: true, hooks: TransferHooks())
                    XCTAssertFalse(stays)
                } catch let unclear as TransferUncertain {
                    XCTAssertEqual(status, 500)
                    XCTAssertTrue(unclear.localizedDescription.contains("may still be there"), unclear.localizedDescription)
                } catch {
                    XCTAssertNotEqual(status, 500)
                    XCTAssertTrue(error.localizedDescription.contains("The original was kept"), error.localizedDescription)
                }
                XCTAssertEqual(server.files, stays ? ["/a.txt": "old"] : [:])
                XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("a.txt"), encoding: .utf8), "old")
                XCTAssertEqual(server.sent("DELETE").count, versions == .strong ? 1 : 0)
            }
        }
    }

    // MARK: The text editor

    func testTheEditorSavesOnlyWhatItHasOpened() async throws {
        for isChanged in [false, true] {
            try await with { server, session, local in
                server.write("/a.txt", "old")
                let target = RemoteTextTarget.webDAV(session: session, folder: "/", name: "a.txt")
                let opened = local.appendingPathComponent("opened"), edited = local.appendingPathComponent("edited")
                await target.open()
                try await session.downloadFile(atPath: "/a.txt", to: opened)
                await target.downloaded(opened)
                try Data("edited".utf8).write(to: edited)
                if isChanged { server.write("/a.txt", "odd") }                             // the same size and day, another version
                do {
                    try await target.save(edited)
                    XCTAssertFalse(isChanged)
                    XCTAssertEqual(server.files, ["/a.txt": "edited"])
                    // Once more: the editor goes on from what it has saved.
                    try Data("again".utf8).write(to: edited)
                    try await target.save(edited)
                    XCTAssertEqual(server.files, ["/a.txt": "again"])
                } catch let changed as RemoteFileChanged {
                    XCTAssertTrue(isChanged)
                    XCTAssertEqual(changed.reason, .changed)
                    XCTAssertEqual(server.files, ["/a.txt": "odd"])
                }
            }
        }
    }

    /// The file changes between the editor's own look and the Replace: the words name the place of the edits.
    func testTheEditorNamesThePlaceOfTheEdits() async throws {
        try await with { server, session, local in
            server.write("/a.txt", "old")
            let target = RemoteTextTarget.webDAV(session: session, folder: "/", name: "a.txt")
            let opened = local.appendingPathComponent("opened"), edited = local.appendingPathComponent("edited")
            await target.open()
            try await session.downloadFile(atPath: "/a.txt", to: opened)
            await target.downloaded(opened)
            try Data("edited".utf8).write(to: edited)
            server.way = { [weak server] in
                if $0.method == "PUT" { server?.write("/a.txt", "their") }
                return nil
            }
            do {
                try await target.save(edited)
                XCTFail("replaced")
            } catch let changed as RemoteFileChanged {
                let name = try XCTUnwrap(server.files.first { $0.value == "edited" }?.key.dropFirst())
                XCTAssertTrue(changed.localizedDescription.contains(name), changed.localizedDescription)
                XCTAssertEqual(server.files["/a.txt"], "their")
            }
        }
    }

    /// Some servers name a strong version only a second after the last change.
    func testAWeakVersionThatBecomesAStrongOneIsNoChange() {
        let weak = ServerLook(kind: .file, size: 3, date: 100), strong = ServerLook(kind: .file, size: 3, date: 100, version: "\"1\"")
        XCTAssertTrue(RemoteFileStamp.seen(strong).isStill(.seen(weak)))
        XCTAssertTrue(RemoteFileStamp.seen(weak).isStill(.seen(strong)))
        XCTAssertFalse(RemoteFileStamp.seen(strong).isStill(.seen(ServerLook(kind: .file, size: 3, date: 100, version: "\"2\""))))
        XCTAssertFalse(RemoteFileStamp.seen(ServerLook(kind: .file, size: 3, date: 101)).isStill(.seen(weak)))
    }
}

/// Passes everything on to the real server. The first connection breaks after so many bytes from the app.
private final class BreakingRelay: @unchecked Sendable {
    private let listener: NWListener
    private let server: NWEndpoint
    private let limit: Int
    private let lock = NSLock()
    private var count = 0
    var connections: Int { lock.withLock { count } }

    init(to port: Int, breaksAfter limit: Int) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        server = .hostPort(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(port))))
        self.limit = limit
    }
    func start() throws -> Int {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] app in
            guard let self else { return app.cancel() }
            let isFirst = self.lock.withLock { () -> Bool in self.count += 1; return self.count == 1 }
            let server = NWConnection(to: self.server, using: .tcp)
            app.start(queue: .global())
            server.start(queue: .global())
            self.pass(app, to: server, left: isFirst ? self.limit : .max)
            self.pass(server, to: app, left: .max)
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else { throw ExplorerError("listener did not start") }
        return Int(port)
    }
    func stop() { listener.cancel() }

    private func pass(_ from: NWConnection, to: NWConnection, left: Int) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, _, _ in
            guard let data, !data.isEmpty, data.count <= left else {
                from.cancel()
                to.cancel()
                return
            }
            to.send(content: data, completion: .contentProcessed { _ in self.pass(from, to: to, left: left - data.count) })
        }
    }
}

/// The five steps on a real SFTP server, the one from Scripts/sftp_test_server.py.
final class ServerPlacesSFTPTests: XCTestCase {
    private var session: SFTPSession!
    private var local: URL!
    private var folder = ""

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["NX_SFTP_PORT"].flatMap(Int.init), let key = env["NX_SFTP_KEY"] else {
            throw XCTSkip("Requires the loopback SFTP fixture from Scripts/sftp_test_server.py")
        }
        session = try await SFTPSession.connect(host: "127.0.0.1", port: port, user: "fixture", auth: .password("simulator-only"), pinnedHostKey: key)
        local = try Files.workspace()
        folder = "/Replace-" + UUID().uuidString
        try await session.createDirectory(atPath: folder)
    }
    override func tearDown() async throws {
        guard let session else { return }
        try? await session.removeRecursive(atPath: folder, isFolder: true)
        await session.disconnect()
        try? Files.fm.removeItem(at: local)
    }

    private func names() async throws -> [String] { try await session.entries(folder).map(\.name).sorted() }
    private func text(_ name: String) async throws -> String {
        let file = local.appendingPathComponent(UUID().uuidString)
        try await session.downloadFile(atPath: folder + "/" + name, to: file)
        return try String(contentsOf: file, encoding: .utf8)
    }
    private func write(_ text: String, _ name: String) throws -> URL {
        let file = local.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        return file
    }

    func testACopyReplacesAFileAndMovesOneBack() async throws {
        try await session.uploadFile(at: try write("old", "a.txt"), toPath: folder + "/a.txt", replacing: false)
        try await session.uploadFile(at: try write("new!!", "a.txt"), toPath: folder + "/a.txt", replacing: true)
        var now = try await names(), read = try await text("a.txt")
        XCTAssertEqual(now, ["a.txt"])
        XCTAssertEqual(read, "new!!")
        do {
            try await session.uploadFile(at: try write("other", "a.txt"), toPath: folder + "/a.txt", replacing: false)
            XCTFail("a.txt was there")
        } catch { XCTAssertTrue(error is ReplaceStopped, "\(error)") }
        now = try await names()
        XCTAssertEqual(now, ["a 2.txt", "a.txt"])
        do {
            try await session.uploadFile(at: try write("more", "a.txt"), toPath: folder + "/a.txt", replacing: true,
                                         asked: ServerLook(kind: .file, size: 3, date: 100))
            XCTFail("It isn't the one from the question")
        } catch let stopped as ReplaceStopped { XCTAssertEqual(stopped.end.how, .changedMeanwhile) }
        read = try await text("a.txt")
        XCTAssertEqual(read, "new!!")

        let row = try await session.entries(folder).first { $0.name == "a.txt" }
        let home = local.appendingPathComponent("home")
        try Files.fm.createDirectory(at: home, withIntermediateDirectories: false)
        _ = try await Transfer.run(try XCTUnwrap(row), from: .sftp(session, folder), to: .local(home), move: true, hooks: TransferHooks())
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent("a.txt"), encoding: .utf8), "new!!")
        now = try await names()
        XCTAssertEqual(now, ["a 2.txt", "a 3.txt"])
    }

    /// The connection breaks in the middle of an upload. After a new one the file begins again under its own hidden name, and no byte
    /// counts twice.
    func testAnUploadBeginsAgainAfterTheConnectionHasBroken() async throws {
        let env = ProcessInfo.processInfo.environment
        let port = try XCTUnwrap(env["NX_SFTP_PORT"].flatMap(Int.init)), key = try XCTUnwrap(env["NX_SFTP_KEY"])
        let relay = try BreakingRelay(to: port, breaksAfter: 1_000_000)
        defer { relay.stop() }
        let other = try await SFTPSession.connect(host: "127.0.0.1", port: try relay.start(), user: "fixture", auth: .password("simulator-only"),
                                                  pinnedHostKey: key)
        let long = String(repeating: "0123456789abcdef", count: 1 << 17), meter = TransferMeter()
        try await other.uploadFile(at: try write(long, "a.txt"), toPath: folder + "/a.txt", replacing: false, meter: meter)
        await other.disconnect()
        let now = try await names(), read = try await text("a.txt")
        XCTAssertEqual(now, ["a.txt"])
        XCTAssertTrue(read == long)
        XCTAssertEqual(meter.bytes, Int64(long.utf8.count))
        XCTAssertEqual(relay.connections, 2)
    }

    func testAReplacedFolderStays() async throws {
        let photos = local.appendingPathComponent("Photos/inside")
        try Files.fm.createDirectory(at: photos, withIntermediateDirectories: true)
        let left = ReplacedNames()
        for text in ["one", "two"] {
            try Data(text.utf8).write(to: photos.appendingPathComponent("p.txt"))
            _ = try await Transfer.run(Entry(id: "Photos", name: "Photos", isFolder: true, bytes: nil, date: nil), from: .local(local),
                                       to: .sftp(session, folder), move: false,
                                       hooks: TransferHooks(resolve: { _ in .replace }, replaced: { left.add($0, $1) }))
        }
        let now = try await names()
        XCTAssertEqual(now.count, 2, "\(now)")
        let old = try XCTUnwrap(now.first { $0.hasPrefix("Photos (replaced ") })
        XCTAssertEqual(left.all.map { $0.end.old }, [old], "the copy tells it, so the app's own message doesn't")
        let first = try await text(old + "/inside/p.txt"), second = try await text("Photos/inside/p.txt")
        XCTAssertEqual([first, second], ["one", "two"])
    }

    /// Inside a folder only the app's own spelling is left out, and then the folder doesn't move at all.
    func testAFolderWithSomebodysNxFileArrivesAndOneWithTheAppsStays() async throws {
        for name in ["Good/.nx-notes.txt", "Bad/.NX-notes.txt"] {
            try Files.fm.createDirectory(at: local.appendingPathComponent(name).deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try write(name, name)
        }
        func move(_ name: String) async throws {
            _ = try await Transfer.run(Entry(id: name, name: name, isFolder: true, bytes: nil, date: nil), from: .local(local), to: .sftp(session, folder),
                                       move: true, hooks: TransferHooks())
        }
        do {
            try await move("Bad")
            XCTFail("something would be left out")
        } catch { XCTAssertTrue(error.localizedDescription.contains("The original was kept"), error.localizedDescription) }
        try await move("Good")
        let now = try await names(), read = try await text("Good/.nx-notes.txt")
        XCTAssertEqual(now, ["Good"])
        XCTAssertEqual(read, "Good/.nx-notes.txt")
        XCTAssertTrue(Files.fm.fileExists(atPath: local.appendingPathComponent("Bad/.NX-notes.txt").path))
        XCTAssertFalse(Files.fm.fileExists(atPath: local.appendingPathComponent("Good").path))
        do {
            try await FileActions.perform(.createFolder(".nx-Photos"), at: .sftp(session, folder))
            XCTFail("the name belongs to the app")
        } catch { XCTAssertEqual(error.localizedDescription, ReplaceWords.hiddenName) }
    }

    /// The person renames a folder with something hidden in it, and then moves it. It is found where the folder is now.
    func testB84AHiddenFileIsFoundAfterARenameAndAMove() async throws {
        let recovery = OperationRecovery.shared, folder = self.folder, session = self.session!
        for name in ["/Photos", "/Photos/Trip", "/Other"] { try await session.createDirectory(atPath: folder + name) }
        func entry(_ name: String) -> Entry { Entry(id: name, name: name, isFolder: true, bytes: nil, date: nil) }
        var now = "/Photos"
        for next in ["/Photos 2026", "/Other/Photos 2026"] {
            let name = next.hasPrefix("/Other") ? "b.txt" : "a.txt", hidden = ".NX-put-" + name
            let record = OperationRecord(id: UUID(), scope: .sftp(session, folder + now + "/Trip"), launch: UUID(), created: Date(),
                                         replace: .arriving(name, replacing: nil, hidden: hidden))
            try recovery.begin(record)
            recovery.release(record.id)
            try await session.uploadFile(at: try write(name, "local"), toPath: folder + now + "/Trip/x.txt", replacing: false)
            try await session.rename(at: folder + now + "/Trip/x.txt", to: folder + now + "/Trip/" + hidden)
            if name == "a.txt" {
                try await FileActions.perform(.rename(entry("Photos"), "Photos 2026"), at: .sftp(session, folder))
            } else {
                _ = try await Transfer.run(entry("Photos 2026"), from: .sftp(session, folder), to: .sftp(session, folder + "/Other"), move: true, hooks: TransferHooks())
            }
            now = next
            _ = try await Directory.list(.sftp(session, folder + now + "/Trip"))
            let left = try await session.entries(folder + now + "/Trip").map(\.name)
            XCTAssertFalse(left.contains(hidden), "\(left)")
            XCTAssertEqual(left.count, name == "a.txt" ? 1 : 2, "\(left)")
        }
        recovery.saw(recovery.unseen())
    }

    func testARenameDoesntOverwriteAndADeletionLeavesAFolder() async throws {
        for name in ["a.txt", "b.txt"] { try await session.uploadFile(at: try write(name, name), toPath: folder + "/" + name, replacing: false) }
        let taken = await session.renameOnce(at: folder + "/a.txt", to: folder + "/b.txt")
        XCTAssertEqual(taken.answer, .refused)
        let gone = await session.renameOnce(at: folder + "/c.txt", to: folder + "/d.txt")
        XCTAssertEqual(gone.answer, .refused)
        try await session.createDirectory(atPath: folder + "/Photos")
        let folderStays = await session.removeFileOnce(at: folder + "/Photos")
        XCTAssertEqual(folderStays.answer, .refused)
        let there = await session.look(atPath: folder + "/Photos"), free = await session.look(atPath: folder + "/c.txt")
        guard case let .thing(look) = there else { return XCTFail("\(there)") }
        XCTAssertEqual(look.kind, .folder)
        XCTAssertEqual(free, .nothing)
        let row = try await session.entries(folder).first { $0.name == "a.txt" }, single = await session.look(atPath: folder + "/a.txt")
        XCTAssertEqual(single, .thing(try XCTUnwrap(row?.look)), "a look at one name tells the same as the list")
    }
}
