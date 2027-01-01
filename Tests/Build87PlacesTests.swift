import Network
import XCTest
@testable import Newexplorer

/// A made-up Companion of Build 87 with two folders. It writes down what it was asked.
final class PCWithFolders: @unchecked Sendable {
    struct Folder { var id: String; var name: String; var level: String; var home: String? = nil; var isThere = true }
    static let peer = String(repeating: "AB", count: 32)
    private let listener: NWListener
    private let lock = NSLock()
    private var all: [Folder]
    private var heads: [String] = []
    private var refusal: String?
    /// Its certificate. Another one: another PC is at this address now.
    private var pc = PCWithFolders.peer
    /// Its own mark of each folder, whatever their order is.
    private var marks: [String: Int] = [:]
    /// False: a Companion of before Build 87, which knows no folders.
    private let knowsFolders: Bool

    init(_ folders: [Folder] = [Folder(id: PCPlace.shared, name: "Shared", level: "all"), Folder(id: "0123456789abcdef", name: "Plans", level: "look")], knowsFolders: Bool = true) throws {
        all = folders
        for folder in folders { marks[folder.id] = marks.count }
        self.knowsFolders = knowsFolders
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() throws -> String {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                guard let self, let data else { return connection.cancel() }
                connection.send(content: self.answer(String(decoding: data, as: UTF8.self)), isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else { throw ExplorerError("listener did not start") }
        return "http://127.0.0.1:\(port)"
    }
    func stop() { listener.cancel() }

    /// Somebody changes something in the PC's window.
    func change(_ id: String, _ work: (inout Folder) -> Void) { lock.withLock { for n in all.indices where all[n].id == id { work(&all[n]) } } }
    /// Somebody removes a folder, adds one, or changes their order.
    func set(_ folders: [Folder]) { lock.withLock { all = folders; for folder in folders where marks[folder.id] == nil { marks[folder.id] = marks.count } } }
    /// The same name stands for another folder of the PC's disk now.
    func swap(_ id: String) { lock.withLock { marks[id] = 7 } }
    func become(_ other: String) { lock.withLock { pc = other } }
    /// The next change of a file is refused with this word.
    func refuse(_ word: String?) { lock.withLock { refusal = word } }
    /// The method, the path and the folder of each request since the last time.
    func asked() -> [(line: String, place: String?)] {
        lock.withLock { defer { heads = [] }; return heads }.map { head in
            let lines = head.components(separatedBy: "\r\n")
            return (lines[0].components(separatedBy: " ").prefix(2).joined(separator: " "),
                    lines.first { $0.lowercased().hasPrefix("x-nx-place:") }.map { $0.dropFirst(11).trimmingCharacters(in: .whitespaces) })
        }
    }

    private func answer(_ head: String) -> Data {
        let (folders, refused, marks, pc) = lock.withLock { heads.append(head); return (all, refusal, self.marks, self.pc) }
        let lines = head.components(separatedBy: "\r\n"), words = lines[0].components(separatedBy: " ")
        let name = lines.first { $0.lowercased().hasPrefix("x-nx-place:") }.map { $0.dropFirst(11).trimmingCharacters(in: .whitespaces) }
        let named = name.map { n in folders.first { $0.id == n } } ?? folders.first
        let here = named.flatMap { $0.isThere ? $0 : nil }
        func say(_ status: String, _ headers: [String] = [], _ text: String = "") -> Data {
            let root = knowsFolders ? here.flatMap { marks[$0.id] } ?? 9 : 0
            let own = ["X-NewExplorer-Companion: 1", "X-NewExplorer-Version: 2.0.87", "X-NewExplorer-Capabilities: fast-list,resumable-switch", "X-NX-Root: RUN-\(root)",
                       "X-NX-Peer-Id: " + pc, "X-NX-Root-Id: " + String(repeating: "C\(root)", count: 32)]
            return Data((["HTTP/1.1 " + status, "Content-Length: \(text.utf8.count)", "Connection: close"] + own + headers).joined(separator: "\r\n").appending("\r\n\r\n" + text).utf8)
        }
        let rules = #""level":"\#(here?.level ?? "nothing")","home":"\#(here?.home ?? here?.level ?? "nothing")""#
        if words[0] == "OPTIONS" { return say("200 OK") }
        if words[1].hasPrefix("/_nx/v1/caps") {
            guard knowsFolders else { return say("200 OK", [], #"{"protocol":1,"version":"2.0.86","features":["fast-list","resumable-switch"]}"#) }
            let list = folders.map { #"{"id":"\#($0.id)","name":"\#($0.name)","level":"\#($0.level)","home":"\#($0.home ?? $0.level)"}"# }.joined(separator: ",")
            return say("200 OK", [], #"{"protocol":1,"version":"2.0.87","features":["fast-list","resumable-switch","places"],"place":"\#(here?.id ?? "")",\#(rules),"places":[\#(list)]}"#)
        }
        if words[1].hasPrefix("/_nx/v1/list") { return say("200 OK", [], "{" + (knowsFolders ? rules + "," : "") + #""entries":[{"name":"a.txt","is_dir":false,"size":5,"mtime":0}]}"#) }
        if let refused { return say("403 Forbidden", ["X-NX-Refusal: " + refused], "The PC's own words.") }
        return say("204 No Content")
    }
}

/// Build 87: the folders of a PC, and what this iPhone may do in each.
final class Build87PlacesTests: MadeUpCableTestCase {
    private let plans = "0123456789abcdef"

    func testB87WhatALevelAllowsAndWhyNot() {
        XCTAssertEqual([PCLevel.all, .look, .nothing, .add].sorted(), [.nothing, .look, .add, .all])
        XCTAssertNil(PCRules().whyNot(.all))
        for (level, needs, words) in [(PCLevel.look, PCLevel.add, PCWords.looks), (.look, .all, PCWords.looks), (.add, .all, PCWords.adds), (.nothing, .look, PCWords.closed)] {
            XCTAssertEqual(PCRules(level: level, home: level).whyNot(needs), words)
            XCTAssertNil(PCRules(level: level, home: level).whyNot(level))
        }
        // From outside: because of the switch for outside, or because of the folder itself.
        XCTAssertEqual(PCRules(level: .add, home: .all).whyNot(.all), AwayWords.onlyLooks)
        XCTAssertEqual(PCRules(level: .look, home: .look).whyNot(.add), PCWords.looks)
        // A Companion of before Build 87 says nothing about it.
        XCTAssertEqual(PCRules.before87(.usb), PCRules(level: .all, home: .all))
        XCTAssertEqual(PCRules.before87(.away).whyNot(.all), AwayWords.onlyLooks)
        XCTAssertNil(PCRules(level: nil, home: "all"))
        XCTAssertEqual(PCRules(level: "a new word", home: nil), PCRules(level: .look, home: .look), "no more than looking")
        for word in [PCWords.looks, PCWords.adds, PCWords.closed, PCWords.gone] { XCTAssertFalse(word.contains("\u{2014}")) }
    }

    func testB87TheListOfPCsIsReadWithAndWithoutFolders() throws {
        let old = Data(#"{"fingerprint":"AA","name":"PC","pairingID":"one","state":"trusted","disconnected":false,"pcPaused":false}"#.utf8)
        var record = try JSONDecoder().decode(PCTrustRecord.self, from: old)
        XCTAssertNil(record.places)
        XCTAssertFalse(PCPlace.areWorthShowing(record.places))
        record.places = [PCPlace(id: PCPlace.shared, name: "Shared", level: .all), PCPlace(id: plans, name: "Plans", level: .look)]
        let again = try JSONDecoder().decode(PCTrustRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(again, record)
        // A level that only a later version knows doesn't make this app forget its PCs.
        let later = try XCTUnwrap(String(data: JSONEncoder().encode(record), encoding: .utf8)).replacingOccurrences(of: #""all""#, with: #""more""#)
        XCTAssertEqual(try JSONDecoder().decode(PCTrustRecord.self, from: Data(later.utf8)).places?.map(\.level), [.look, .look])
        record.state = .revokedHere
        XCTAssertNil(record.places, "it goes with the trust")
    }

    func testB87TheMenusAskOnlyWhenThereIsAChoice() {
        let shared = PCPlace(id: PCPlace.shared, name: "Shared", level: .all), look = PCPlace(id: PCPlace.shared, name: "Shared", level: .look), other = PCPlace(id: plans, name: "Plans", level: .look)
        XCTAssertEqual(PCPlace.toChoose(nil), [])
        XCTAssertEqual(PCPlace.toChoose([shared]), [])
        XCTAssertEqual(PCPlace.toChoose([shared, other]), [shared, other])
        XCTAssertEqual([nil, [shared], [look], [shared, other], []].map { PCPlace.areWorthShowing($0) }, [false, false, true, true, true])
    }

    /// A session stays in its folder: every request names it, also when it was opened without a name.
    func testB87EveryRequestNamesItsFolder() async throws {
        let pc = try PCWithFolders()
        let url = try pc.start()
        defer { pc.stop() }
        let first = try await WebDAVSession.connect(url: url, link: .usb, auth: .none, displayName: "MSI")
        defer { first.disconnect() }
        XCTAssertEqual(first.capabilities.placeID, PCPlace.shared)
        XCTAssertEqual(first.displayName, "MSI/Shared")
        XCTAssertEqual(first.rules, PCRules())
        XCTAssertEqual(pc.asked().map(\.place), [nil, nil])
        _ = try await first.entries("/")
        XCTAssertEqual(pc.asked().map(\.place), [PCPlace.shared])

        let second = try await WebDAVSession.connect(url: url, link: .usb, auth: .none, displayName: "MSI", place: plans)
        defer { second.disconnect() }
        XCTAssertEqual(second.displayName, "MSI/Plans")
        XCTAssertEqual(second.rules, PCRules(level: .look, home: .look))
        XCTAssertEqual(second.capabilities.places?.map(\.name), ["Shared", "Plans"])
        XCTAssertEqual(pc.asked().map(\.place), [plans, plans])
        _ = try await second.entries("/")
        try? await second.remove(atPath: "/a.txt")
        let places = pc.asked().map(\.place)
        XCTAssertGreaterThan(places.count, 1)
        XCTAssertEqual(Set(places), [plans])

        // Two folders of one PC are two places for everything that the app remembers.
        XCTAssertFalse(first.sameServer(as: second))
        XCTAssertNotEqual(OperationScope.webDAV(first, "/Work"), OperationScope.webDAV(second, "/Work"))
        XCTAssertEqual(Location.webdav(first, "/Work").navigationKey, "webdav:\(url)/Work", "as before Build 87")
        XCTAssertEqual(Location.webdav(second, "/Work").navigationKey, "webdav:\(url)#\(plans)/Work")
        let keys = await (Location.webdav(first, "/").spotKeys, Location.webdav(second, "/").spotKeys)
        XCTAssertTrue(keys.0.isDisjoint(with: keys.1))
    }

    /// What was changed on the PC shows with the next list, and at the latest when the PC says no.
    func testB87ANewRuleOnThePCShowsAtOnce() async throws {
        let pc = try PCWithFolders()
        let session = try await WebDAVSession.connect(url: try pc.start(), link: .usb, auth: .none)
        defer { session.disconnect(); pc.stop() }
        XCTAssertEqual(session.rules.level, .all)
        pc.change(PCPlace.shared) { $0.level = "add" }
        _ = try await session.entries("/")
        XCTAssertEqual(session.rules.level, .add)
        pc.change(PCPlace.shared) { $0.level = "look" }
        pc.refuse("level")
        do { try await session.createDirectory(atPath: "/New"); XCTFail("it was refused") } catch { XCTAssertEqual(error.localizedDescription, "The PC's own words.") }
        XCTAssertEqual(session.rules.level, .look)
        XCTAssertEqual(pc.asked().last?.line, "GET /_nx/v1/caps")
    }

    /// A folder that was saved with a pane. Another one never takes its place.
    func testB87AFolderThatIsClosedOrGoneOpensNoOther() async throws {
        let pc = try PCWithFolders(), older = try PCWithFolders(knowsFolders: false)
        let url = try pc.start(), olderURL = try older.start()
        defer { pc.stop(); older.stop() }
        func words(_ url: String, _ place: String) async -> String? {
            do { try await WebDAVSession.connect(url: url, link: .usb, auth: .none, place: place).disconnect(); return nil } catch { return error.localizedDescription }
        }
        let closed = await words(url, "fedcba9876543210")
        XCTAssertEqual(closed, PCWords.closed)
        pc.change(plans) { $0.isThere = false }
        let gone = await words(url, plans)
        XCTAssertEqual(gone, PCWords.gone)
        let old = await words(olderURL, plans)
        XCTAssertEqual(old, PCWords.closed, "an older Companion has only the shared folder")
        // That one can be asked for by its name, and it stays named when the Companion is a newer one.
        let named = try await WebDAVSession.connect(url: olderURL, link: .usb, auth: .none, place: PCPlace.shared)
        defer { named.disconnect() }
        _ = older.asked()
        _ = try await named.entries("/")
        XCTAssertEqual(Set(older.asked().map(\.place)), [PCPlace.shared])
        pc.set([])
        let none = await words(url, PCPlace.shared)
        XCTAssertEqual(none, PCWords.closed, "a newer one says that it doesn't open it")
        let session = try await WebDAVSession.connect(url: olderURL, link: .usb, auth: .none, displayName: "MSI")
        defer { session.disconnect() }
        XCTAssertEqual(session.displayName, "MSI")
        XCTAssertEqual(session.rules, PCRules())
        _ = try await session.entries("/")
        XCTAssertEqual(session.rules, PCRules())
        XCTAssertEqual(Set(older.asked().suffix(2).map(\.place)), [nil])
    }

    /// Grey or missing in the app, and a copy says it before anything is sent.
    @MainActor
    func testB87WhatIsNotAllowedIsGreyAndNothingIsSent() async throws {
        let pc = try PCWithFolders()
        let session = try await WebDAVSession.connect(url: try pc.start(), link: .usb, auth: .none, place: plans)
        defer { session.disconnect(); pc.stop() }
        let here = Location.webdav(session, "/"), disk = FileManager.default.temporaryDirectory, row = Entry(id: "a.txt", name: "a.txt", isFolder: false, bytes: 5, date: nil)
        let pane = Pane(label: "Build87-" + UUID().uuidString)
        await pane.open(here)
        for (level, adds, all) in [("look", false, false), ("add", true, false), ("all", true, true)] {
            pc.change(plans) { $0.level = level }
            await pane.reload()
            XCTAssertEqual(here.allows.rawValue, level)
            XCTAssertEqual(SendRule.allows(here, sourceFolder: disk), adds, level)
            XCTAssertEqual(Transfer.canMove(from: here), all, level)
            let plan = pane.selectionMenuPlan(for: row)
            XCTAssertTrue(plan.canCopy && plan.canShare, level)
            XCTAssertEqual([plan.canCut, plan.canDelete, plan.showsIndividualRename], [all, all, all], level)
        }
        pc.change(plans) { $0.level = "look" }
        await pane.reload()
        _ = pc.asked()
        let file = disk.appendingPathComponent("b87-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let own = Entry(id: file.lastPathComponent, name: file.lastPathComponent, isFolder: false, bytes: 1, date: nil)
        do { try await Transfer.copy(own, from: .local(disk), to: here); XCTFail("it only looks") } catch { XCTAssertEqual(error.localizedDescription, PCWords.looks) }
        do { _ = try await Transfer.run(row, from: here, to: .local(disk), move: true, hooks: TransferHooks()); XCTFail("it only looks") } catch { XCTAssertEqual(error.localizedDescription, PCWords.looks) }
        XCTAssertEqual(pc.asked().map(\.line), [])
        XCTAssertEqual(Transfer.questionWithoutReplace("a.txt", PCRules(level: .add, home: .add)), ClashQuestion(name: "a.txt", replaceUnavailable: PCWords.adds))
    }

    /// From outside the app sends a change only when the PC has said that this iPhone may.
    func testB87ChangesFromOutsideNeedThePCsSwitch() {
        func changes(_ method: String, _ path: String, _ level: PCLevel) -> Bool {
            var request = URLRequest(url: URL(string: "https://203.0.113.7:28431" + path)!)
            request.httpMethod = method
            return AwayWay.changes(request, level: level)
        }
        for level in [PCLevel.nothing, .look, .add] { XCTAssertTrue(changes("DELETE", "/a.txt", level)) }
        XCTAssertFalse(changes("DELETE", "/a.txt", .all))
        for call in ["clipboard", "companion/update", "phone-key", "pairing/revoke", "diagnostics/report"] { XCTAssertTrue(changes("POST", "/_nx/v1/" + call, .all), call) }
    }
}
