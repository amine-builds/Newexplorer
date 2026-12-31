import XCTest
@testable import Newexplorer

/// Build 85: the Wi-Fi link while the app is in the background. It stays as long as a copy of a PC can go on, or this iPhone itself has something to
/// do. After the last one it pauses, and the PC gets its last answer first. The number of copies in the report goes along.
///
/// Each case has a link of its own to a saved PC where nobody answers, and a list of what happens at which second. The cases of one test run at the
/// same time. A copy that isn't heard any more keeps the link for 6 minutes, here for 11 seconds.
@MainActor
final class LinkInBackgroundTests: XCTestCase {
    private let pc = String(repeating: "AB", count: 32), other = String(repeating: "CD", count: 32)
    private let patience: TimeInterval = 11
    private var servers: [SavedWebDAVServer] = []
    private var before = (false, "")

    override func setUp() async throws {
        let settings = USBSettings.shared
        before = (settings.wifiLink, settings.wifiLinkServerID)
        servers = [("Fixture one", pc, 9), ("Fixture two", other, 19)].map { name, pin, port in
            SavedWebDAVServer(urlString: "https://127.0.0.1:\(port)", authKind: .token, username: "", displayName: name, pinnedCertSHA256: pin, isCompanion: true)
        }
        for one in servers { XCTAssertTrue(SavedWebDAVServers.shared.remember(one, auth: .token("fixture-token-0123456789"))) }
        settings.wifiLinkServerID = servers[0].id
        settings.wifiLink = true
    }

    override func tearDown() async throws {
        for one in servers { SavedWebDAVServers.shared.forget(one) }
        (USBSettings.shared.wifiLink, USBSettings.shared.wifiLinkServerID) = before
    }

    private func made() throws -> USBBridgeService {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "B85-link-" + UUID().uuidString))
        let bridge = USBBridgeService(wakeLock: ScreenWakeLock(defaults: defaults, applyIdleTimer: { _ in }))
        try bridge.start(iphonePort: 0, reversePort: 0)
        bridge.refreshWiFiLink()
        XCTAssertEqual(bridge.linkedServerID, servers[0].id)
        return bridge
    }

    private enum Step {
        /// A report of a copy: its name, its state and whether it is a Save to PC.
        case send(String, String), save(String)
        case cancel, hide, leave, busy(Bool), secondPC
        /// What has to be true now.
        case runs(Int), kept, paused, linked(Int)
    }
    private static let save = String(repeating: "5", count: 32)

    /// Runs the cases at the same time.
    private func all(_ cases: [@MainActor () async throws -> Void]) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for one in cases { group.addTask { try await one() } }
            try await group.waitForAll()
        }
    }

    /// The steps with their seconds. `end`: when the last copy is over. The link pauses three seconds later (`wait`), not before, and within a moment.
    private func run(_ name: String, _ steps: [(TimeInterval, Step)], end: TimeInterval, wait: TimeInterval = 3) async throws {
        let bridge = try made(), started = Date()
        var own = false, report = 0
        bridge.copyPatience = patience
        bridge.isBusy = { own }
        defer { bridge.stopAll() }
        func now() -> TimeInterval { Date().timeIntervalSince(started) }
        func until(_ second: TimeInterval) async throws {
            let left = second - now()
            if left > 0 { try await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)) }
        }
        func snapshot(_ id: String, _ state: String, save: Bool) throws -> USBPCTransferSnapshot {
            report += 1
            var one = try XCTUnwrap(USBPCTransferSnapshot(query: [
                "id": id, "started": id == "photo" ? "2" : "1", "name": id, "index": "1", "count": "1", "bytes": state == "done" ? "10" : "5", "total": "10",
                "speed": "1", "state": state, "attempt": "0", "report": String(report), "control": save ? "1" : "0",
                "direction": save ? "iPhone to PC" : "PC to iPhone"]))
            one.pc = pc
            return one
        }
        let checks: [(TimeInterval, Step)] = [(end + wait - 0.4, .kept), (end + wait + 2.5, .paused), (end + wait + 2.6, .runs(0))]
        for (second, step) in (steps + checks).sorted(by: { $0.0 < $1.0 }) {
            try await until(second)
            let place = "\(name), second \(second)"
            switch step {
            case let .send(id, state): bridge.receiveTransferStatusForTests(try snapshot(id, state, save: false))
            case let .save(state): bridge.receiveTransferStatusForTests(try snapshot(Self.save, state, save: true))
            case .cancel: bridge.cancelPCSave(Self.save)
            case .hide:
                bridge.hidePCSave(Self.save)
                XCTAssertTrue(bridge.pcSaves.isEmpty, place)
            case .leave: bridge.enterBackground()
            case let .busy(on): own = on
            case .secondPC:
                USBSettings.shared.wifiLinkServerID = servers[1].id
                bridge.refreshWiFiLink()
                XCTAssertEqual(bridge.linkWaitsFor, servers[1].id, place)
            case let .runs(number):
                XCTAssertEqual(NXReportScreen.copies(own: false, pc: bridge.pcCopies, saves: bridge.pcSaves), number, place)
                XCTAssertEqual(bridge.pcCopying, number > 0, place)
            case .kept: XCTAssertFalse(bridge.isWiFiLinkPaused, place)
            case .paused: XCTAssertTrue(bridge.isWiFiLinkPaused, place)
            case let .linked(number): XCTAssertEqual(bridge.linkedServerID, servers[number].id, place)
            }
        }
        bridge.enterForeground()
        XCTAssertFalse(bridge.isWiFiLinkPaused, name)
    }

    func testB85TheLinkPausesInTheBackgroundAfterTheLastSend() async throws {
        try await all([
            { try await self.run("the photo ends last", [
                (0, .send("film", "copying")), (0, .send("photo", "copying")), (0.3, .runs(2)), (0.5, .leave), (0.6, .kept),
                (1, .send("film", "done")), (1.5, .send("photo", "copying")), (4.5, .kept), (4.6, .runs(1)), (5, .send("photo", "done"))], end: 5) },
            { try await self.run("the film ends last", [
                (0, .send("film", "copying")), (0, .send("photo", "copying")), (0.5, .leave),
                (1, .send("photo", "done")), (1.5, .send("film", "copying")), (4.5, .kept), (4.6, .runs(1)), (5, .send("film", "done"))], end: 5) },
            { try await self.run("a send fails", [
                (0, .send("film", "copying")), (0.5, .leave), (0.8, .runs(1)), (1, .send("film", "failed")), (1.2, .runs(0))], end: 1) },
            { try await self.run("a send is cancelled", [
                (0, .send("film", "copying")), (0.5, .leave), (0.8, .runs(1)), (1, .send("film", "cancelled")), (1.2, .runs(0))], end: 1) },
            { try await self.run("one fails and the last one is cancelled", [
                (0, .send("film", "copying")), (0, .send("photo", "copying")), (0.5, .leave),
                (1, .send("film", "failed")), (1.2, .runs(1)), (3, .send("photo", "cancelled"))], end: 3) },
            { try await self.run("a send ends just before the app goes there", [
                (0, .send("film", "copying")), (0.5, .send("film", "done")), (0.9, .leave), (1, .kept), (1.1, .runs(0))], end: 0.5) },
            { try await self.run("a late report after the end", [
                (0, .send("film", "copying")), (0.5, .leave), (1, .send("film", "done")), (2, .send("film", "copying")), (2.2, .runs(0))], end: 1) },
            { try await self.run("this iPhone copies too", [
                (0, .busy(true)), (0, .send("film", "copying")), (0.5, .leave), (1, .send("film", "done")), (6, .kept), (6.1, .runs(0)), (6.2, .busy(false))],
                                 end: 3.2) },
        ])
    }

    func testB85TheLinkPausesInTheBackgroundAfterTheLastSave() async throws {
        try await all([
            { try await self.run("a save", [
                (0, .save("copying")), (0.3, .runs(1)), (0.5, .leave), (1, .save("done")), (1.2, .runs(0))], end: 1) },
            { try await self.run("a save ends just before the app goes there", [
                (0, .save("copying")), (0.5, .save("done")), (0.9, .leave), (1, .kept)], end: 0.5) },
            { try await self.run("the save ends first, then the send", [
                (0, .save("copying")), (0, .send("film", "copying")), (0.3, .runs(2)), (0.5, .leave),
                (1, .save("done")), (1.2, .runs(1)), (3, .send("film", "copying")), (4.8, .kept), (5, .send("film", "done")), (5.2, .runs(0))], end: 5) },
            { try await self.run("the send ends first, then the save", [
                (0, .save("copying")), (0, .send("film", "copying")), (0.5, .leave),
                (1, .send("film", "done")), (1.2, .runs(1)), (3, .save("copying")), (4.8, .kept), (5, .save("done")), (5.2, .runs(0))], end: 5) },
            { try await self.run("paused on the PC, then resumed", [
                (0, .save("copying")), (0.5, .leave), (1, .save("paused")), (1.2, .runs(0)), (5, .save("paused")), (6, .kept),
                (7, .save("copying")), (7.2, .runs(1)), (8, .save("done")), (8.2, .runs(0))], end: 8) },
            { try await self.run("paused before the app goes there, then cancelled", [
                (0, .save("copying")), (0.3, .save("paused")), (0.5, .leave), (0.6, .kept), (0.7, .runs(0)), (4, .save("paused")), (5, .kept),
                (6, .save("cancelled")), (6.2, .runs(0))], end: 6) },
            { try await self.run("nothing is heard, without a Cancel", [
                (0, .save("copying")), (0.5, .leave), (7, .runs(1)), (9.2, .runs(0))], end: 0, wait: self.patience) },
            { try await self.run("nothing is heard, with Cancel and Hide", [
                (0, .save("copying")), (0.5, .leave), (1, .cancel), (7, .runs(1)), (9.2, .runs(0)), (9.5, .hide), (9.6, .runs(0))], end: 0, wait: self.patience) },
        ])
    }

    /// Wi-Fi was away for longer than the 8 seconds after which a copy isn't counted any more. The PC goes on by itself then, and it needs the link.
    func testB85ACopyThatCanGoOnKeepsItsLinkInTheBackground() async throws {
        try await all([
            { try await self.run("a send goes on after 9.5 seconds", [
                (0, .send("film", "copying")), (0.5, .leave), (9, .runs(0)), (9.4, .kept), (9.5, .send("film", "copying")), (9.7, .runs(1)),
                (10, .send("film", "done"))], end: 10) },
            { try await self.run("a save goes on after 9.5 seconds", [
                (0, .save("copying")), (0.5, .leave), (9, .runs(0)), (9.4, .kept), (9.5, .save("copying")), (9.7, .runs(1)), (10, .save("done"))], end: 10) },
            { try await self.run("Wi-Fi goes before the app does", [
                (0, .send("film", "copying")), (8.5, .runs(0)), (8.7, .leave), (9.2, .kept), (9.5, .send("film", "copying")), (9.7, .runs(1)),
                (10, .send("film", "done"))], end: 10) },
            { try await self.run("the PC stays away", [
                (0, .send("film", "copying")), (0.5, .leave), (7, .runs(1)), (9, .runs(0))], end: 0, wait: self.patience) },
            { try await self.run("the PC stays away, and a second one waits", [
                (0, .send("film", "copying")), (0.3, .secondPC), (0.5, .leave), (9, .runs(0)), (10.4, .linked(0)), (13.4, .linked(1))], end: 0, wait: self.patience) },
            { try await self.run("the copy ends, and a second one waits", [
                (0, .send("film", "copying")), (0.3, .secondPC), (0.5, .leave), (1, .send("film", "done")), (3.5, .linked(0)), (6.4, .linked(1))], end: 1) },
        ])
    }
}
