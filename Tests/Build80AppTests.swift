import XCTest
@testable import Newexplorer

/// Build 80: the iPhone's parts of NX080-05 (Send report), NX080-06 (Find the best setting) and NX080-07.
@MainActor
final class Build80AppTests: XCTestCase {
    private final class CountingCenter: TransferNotificationCenter {
        var asked = 0
        func requestAuthorization() async -> Bool { asked += 1; return true }
        func isAuthorized() async -> Bool { true }
        func post(identifier: String, content: TransferNotificationContent) async {}
    }

    /// NX080-07: `startedAt` was set inside the task, so a batch paused right after its start looked very old and
    /// iOS asked about notifications at once.
    func testABatchPausedRightAfterItsStartDoesntAsk() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let target = base.appendingPathComponent("Target")
        try Files.fm.createDirectory(at: target, withIntermediateDirectories: false)
        try Data("one".utf8).write(to: base.appendingPathComponent("a.txt"))
        try Data("two".utf8).write(to: base.appendingPathComponent("b.txt"))
        let items = [Entry(id: "a.txt", name: "a.txt", isFolder: false, bytes: 3, date: nil),
                     Entry(id: "b.txt", name: "b.txt", isFolder: false, bytes: 3, date: nil)]
        let fake = CountingCenter()
        let defaults = UserDefaults(suiteName: "B80-ask-" + UUID().uuidString)!
        let center = TransferCenter(notifications: TransferNotifications(center: fake, defaults: defaults, inForeground: { true }))
        let done = expectation(description: "batch finished")
        center.start(items, from: .local(base), to: .local(target), move: false) { _ in done.fulfill() }
        XCTAssertNotNil(center.pauseLabel)
        center.pauseAfterItem()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(fake.asked, 0, "a copy that has just started isn't old")
        XCTAssertFalse(defaults.bool(forKey: TransferNotifications.askedKey))
        center.resumeBatch()
        center.cancel()
        await fulfillment(of: [done], timeout: 20)
        XCTAssertEqual(fake.asked, 0)
    }

    // MARK: NX080-05 Send report

    private func device() -> NXDeviceFacts {
        NXDeviceFacts(model: "iPhone18,2", system: "iOS 27.2.1", appVersion: "2.0.80", appBuild: "80", freeBytes: 12_000_000_000,
                      totalBytes: 256_000_000_000, memoryBytes: 8_000_000_000, batteryPercent: 81, batteryState: "charging",
                      thermalState: "nominal", lowPowerMode: false, systemUptimeSeconds: 100,
                      network: NXNetworkFacts(status: "online", interfaces: ["wifi"], expensive: false, constrained: false))
    }

    private func records(_ count: Int, size: Int = 200) -> Data {
        var data = Data()
        for i in 0..<count {
            let pad = String(repeating: "0", count: max(0, size - 120))
            data.append(Data(#"{"schema":72,"component":"iphone","utc_ms":\#(1_000 + i),"seq":\#(i),"stage":"progress","item":\#(i),"pad_\#(pad)":1}"#.utf8))
            data.append(10)
        }
        return data
    }

    func testTheSummaryComesFirstWithFixedFieldsOnly() throws {
        let connections = NXConnectionFacts(routes: [.usb], usbCable: true, wifiLink: false, pcBrowsing: false, companionVersions: ["2.0.80"])
        let summary = NXDiagnosticsReport.reportSummary(device: device(), connections: connections, advanced: true, savedSettings: 2,
                                                        crashReports: 3, now: Date(timeIntervalSince1970: 1_766_400_000), offsetSeconds: 3600)
        let body = NXDiagnosticsReport.body(summary: summary, records: records(5))
        let lines = body.split(separator: 10)
        XCTAssertEqual(lines.count, 6)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0])) as? [String: Any])
        XCTAssertEqual(first["kind"] as? String, "nx_report_summary")
        XCTAssertEqual(first["records"] as? Int, 5)
        XCTAssertEqual(first["records_left_out"] as? Int, 0)
        XCTAssertEqual(first["model"] as? String, "iPhone18,2")
        XCTAssertEqual(first["system"] as? String, "iOS 27.2.1")
        XCTAssertEqual(first["routes"] as? [String], ["usb"])
        XCTAssertEqual(first["advanced"] as? Bool, true)
        XCTAssertEqual(first["crash_reports"] as? Int, 3)
        XCTAssertEqual(first["utc_offset_min"] as? Int, 60)
        for value in first.values {
            if let text = value as? String { XCTAssertFalse(text.contains("/") || text.contains(" ") && !text.hasPrefix("iOS "), text) }
        }
    }

    func testTheBodyKeepsTheNewestRecordsWithin900000Bytes() throws {
        let summary = NXDiagnosticsReport.reportSummary(device: device(), connections: NXConnectionFacts(routes: [], usbCable: false, wifiLink: false,
                                                        pcBrowsing: false, companionVersions: []), advanced: false, savedSettings: 0, crashReports: 0)
        let all = records(8_000, size: 200)
        XCTAssertGreaterThan(all.count, NXDiagnosticsReport.reportLimit)
        let body = NXDiagnosticsReport.body(summary: summary, records: all)
        XCTAssertLessThanOrEqual(body.count, 900_000)
        XCTAssertGreaterThan(body.count, 880_000, "it fills the room")
        let lines = body.split(separator: 10)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0])) as? [String: Any])
        let kept = try XCTUnwrap(first["records"] as? Int)
        XCTAssertEqual(kept, lines.count - 1)
        XCTAssertEqual(first["records_left_out"] as? Int, 8_000 - kept)
        let last = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[lines.count - 1])) as? [String: Any])
        XCTAssertEqual(last["seq"] as? Int, 7_999, "the newest record is kept")
        let oldest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1])) as? [String: Any])
        XCTAssertEqual(oldest["seq"] as? Int, 8_000 - kept, "the oldest are left out, the rest stay in order")
    }

    /// Build 85, error on purpose 20: two folders of one PC on two ways, which only a person sees.
    func testTheReportSaysWhatItIsAboutAndWhatThePanesShow() {
        let none = NXConnectionFacts(routes: [], usbCable: false, wifiLink: false, pcBrowsing: false, companionVersions: [])
        let panes = [NXPaneFacts(place: .pc(.usb), icon: "usb", pc: "AA:11"), NXPaneFacts(place: .pc(.wifi), icon: "companion_wifi", pc: "AA:11")]
        let tap = NXReportScreen(panes: panes, routes: [.usb, .companionWiFi], copies: 1, at: Date(timeIntervalSince1970: 1_798_700_000))
        func summary(_ about: NXReportAbout?, isKnown: Bool = true) -> [String: Any] {
            NXDiagnosticsReport.reportSummary(device: device(), connections: none, advanced: false, savedSettings: 0, crashReports: 0,
                                              about: about, screen: isKnown ? tap : nil)
        }
        let wrong = summary(.looksWrong)
        XCTAssertEqual(wrong["sent_for"] as? String, "looks_wrong")
        XCTAssertEqual(wrong["pane_a_place"] as? String, "pc")
        XCTAssertEqual(wrong["pane_a_way"] as? String, "usb")
        XCTAssertEqual(wrong["pane_b_way"] as? String, "wifi")
        XCTAssertEqual(wrong["pane_b_icon"] as? String, "companion_wifi")
        XCTAssertEqual(wrong["same_pc"] as? Bool, true)
        XCTAssertEqual(wrong["running_copies"] as? Int, 1)
        XCTAssertEqual(wrong["screen_utc_ms"] as? Int64, 1_798_700_000_000)
        XCTAssertEqual(wrong["screen_routes"] as? [String], ["usb", "companion_wifi"])
        XCTAssertEqual(wrong["routes"] as? [String], [], "what is connected when it is sent")
        XCTAssertNil(wrong["screen_missing"])
        XCTAssertFalse("\(wrong)".contains("AA:11"), "which PC it is stays here")
        let unknown = summary(.looksWrong, isKnown: false)
        XCTAssertEqual(unknown["screen_missing"] as? Bool, true)
        XCTAssertNil(unknown["pane_a_place"])
        XCTAssertEqual(summary(.slow)["sent_for"] as? String, "slow")
        XCTAssertNil(summary(.slow)["pane_a_place"])
        XCTAssertNil(summary(.nothing)["sent_for"])
        XCTAssertNil(summary(nil)["sent_for"])
    }

    @MainActor
    func testSendReportAsksFirstAndAWaitingReportRemembersTheAnswer() async {
        let defaults = UserDefaults(suiteName: "B85-about-" + UUID().uuidString)!
        let sender = NXReportSender(defaults: defaults)
        var asked: [NXReportAbout] = []
        sender.makeBody = { about, _ in asked.append(about); return Data("{}".utf8) }
        sender.ask(from: .settings)
        XCTAssertTrue(sender.asking)
        XCTAssertFalse(sender.sending, "nothing goes before the answer")
        sender.asking = false
        sender.send(from: .settings, about: .slow)
        for _ in 0..<50 where sender.sending { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(sender.offerLater, "no PC in reach")
        sender.sendLater()
        XCTAssertEqual(NXSendReport.markAbout(defaults), .slow)
        sender.configure { _ in NXReportTarget(supportsReport: true, fromPane: false, send: { _ in .sent }) }
        sender.linkReady()
        for _ in 0..<50 where sender.sending { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(asked, [.slow])
        XCTAssertFalse(NXSendReport.markWaits(defaults))
        XCTAssertEqual(NXSendReport.markAbout(defaults), .nothing)
    }

    /// "Looks wrong" without a PC in reach: the report that goes later has the screen of the tap, also after a new start of the app.
    @MainActor
    func testB85AWaitingReportKeepsTheScreenOfTheTap() async {
        let defaults = UserDefaults(suiteName: "B85-screen-" + UUID().uuidString)!
        func screen(_ way: CompanionLink, _ copies: Int) -> NXReportScreen {
            NXReportScreen(panes: [NXPaneFacts(place: .pc(way), icon: way.rawValue, pc: "AA:11")], routes: [], copies: copies)
        }
        let then = screen(.usb, 1), later = screen(.wifi, 0)
        var now = then, sent: [NXReportScreen?] = []
        func sender() -> NXReportSender {
            let one = NXReportSender(defaults: defaults)
            one.screen = { now }
            one.makeBody = { _, screen in sent.append(screen); return Data("{}".utf8) }
            return one
        }
        let first = sender()
        first.send(from: .menu, about: .looksWrong)
        for _ in 0..<50 where first.sending { try? await Task.sleep(nanoseconds: 20_000_000) }
        now = later
        first.sendLater()
        XCTAssertEqual(NXSendReport.markScreen(defaults), then)
        let again = sender()
        again.configure { _ in NXReportTarget(supportsReport: true, fromPane: false, send: { _ in .sent }) }
        again.linkReady()
        for _ in 0..<50 where again.sending { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(sent, [then], "not the screen of now")
        XCTAssertNil(NXSendReport.markScreen(defaults))
        // Another reason needs no screen.
        again.send(from: .menu, about: .slow)
        for _ in 0..<50 where again.sending { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(sent, [then, nil])
    }

    func testB85TheReportCountsTheCopiesThatRun() throws {
        func one(_ id: String, _ state: String, started: Int = 1, send: Bool = false) throws -> USBPCTransferSnapshot {
            try XCTUnwrap(USBPCTransferSnapshot(query: ["id": id, "started": String(started), "name": "film.mov", "index": "1", "count": "1", "bytes": "5",
                                                        "speed": "1", "state": state, "direction": send ? "PC to iPhone" : "iPhone to PC"]))
        }
        func saves(_ list: [USBPCTransferSnapshot]) -> [USBPCSaves.Row] {
            let saves = USBPCSaves()
            for one in list { _ = saves.receive(one, at: 10) }
            return saves.rows(at: 10)
        }
        XCTAssertEqual(NXReportScreen.copies(own: false, pc: [], saves: saves([try one("a", "copying")])), 1, "a save of the PC")
        XCTAssertEqual(NXReportScreen.copies(own: true, pc: [], saves: saves([try one("a", "copying"), try one("b", "verifying")])), 3)
        XCTAssertEqual(NXReportScreen.copies(own: false, pc: [], saves: saves([try one("a", "copying"), try one("a", "copying")])), 1, "each once")
        XCTAssertEqual(NXReportScreen.copies(own: false, pc: [], saves: saves([try one("a", "done"), try one("b", "failed"), try one("c", "paused")])), 0, "its bar is still there")
        // A film and then a photo from the PC. The photo ends first: one still runs, and then none.
        var sends = USBPCCopies()
        for snapshot in [try one("film", "copying", send: true), try one("photo", "copying", started: 2, send: true)] { sends.receive(snapshot, at: 10) }
        XCTAssertEqual(NXReportScreen.copies(own: false, pc: sends.here(at: 10), saves: saves([try one("a", "copying")])), 3)
        sends.receive(try one("photo", "done", started: 2, send: true), at: 11)
        XCTAssertEqual(NXReportScreen.copies(own: false, pc: sends.here(at: 11), saves: []), 1, "the film")
        sends.receive(try one("film", "done", send: true), at: 12)
        XCTAssertEqual(NXReportScreen.copies(own: false, pc: sends.here(at: 12), saves: []), 0)
    }

    func testTheMarkLivesSevenDaysAndIsRemovedAfterSuccess() {
        let defaults = UserDefaults(suiteName: "B80-mark-" + UUID().uuidString)!
        let start = Date(timeIntervalSince1970: 1_766_400_000)
        XCTAssertFalse(NXSendReport.markWaits(defaults, now: start))
        NXSendReport.setMark(defaults, now: start)
        XCTAssertTrue(NXSendReport.markWaits(defaults, now: start.addingTimeInterval(6 * 24 * 3600)))
        XCTAssertFalse(NXSendReport.markWaits(defaults, now: start.addingTimeInterval(7 * 24 * 3600 + 1)), "gone after 7 days")
        XCTAssertNil(defaults.object(forKey: NXSendReport.markKey), "and removed")
        NXSendReport.setMark(defaults, now: start)
        NXSendReport.clearMark(defaults)
        XCTAssertFalse(NXSendReport.markWaits(defaults, now: start))
    }

    func testThePCsAnswersInWords() {
        let body = { (word: String) in Data(#"{"error":"\#(word)"}"#.utf8) }
        XCTAssertEqual(NXSendReport.outcome(status: 200, body: Data("{}".utf8)), .sent)
        XCTAssertEqual(NXSendReport.outcome(status: 409, body: body("no_folder")), .noFolder)
        XCTAssertEqual(NXSendReport.outcome(status: 409, body: body("folder_missing")), .folderMissing)
        XCTAssertEqual(NXSendReport.outcome(status: 429, body: body("too_soon")), .tooSoon)
        XCTAssertEqual(NXSendReport.outcome(status: 403, body: body("not_trusted")), .notTrusted)
        XCTAssertEqual(NXSendReport.outcome(status: 404, body: Data()), .olderCompanion)
        XCTAssertEqual(NXSendReport.outcome(status: 507, body: body("write_failed")), .failed(507))
        XCTAssertEqual(NXSendReport.Outcome.sent.text, "Report sent. It is in the report folder on your PC, and Google Drive uploads it from there.")
        XCTAssertEqual(NXSendReport.Outcome.folderMissing.text, "The report folder isn't there. Is Google Drive running on the PC?")
        XCTAssertEqual(NXSendReport.Outcome.notTrusted.text, "Trust this PC first, then send the report.")
        XCTAssertEqual(NXSendReport.Outcome.olderCompanion.text, "Update NewExplorer Companion on the PC, or share the report.")
    }

    // MARK: NX080-06 Find the best setting (the same cases as optimize.rs)

    private let mib = 1 << 20

    /// f: a piece's time without news at 0.5, 0.8, 4 and 50 MB/s, for tries 1 to 4. A normal link keeps 12 s.
    func testPiecesGetEnoughTimeOnASlowLink() {
        func secs(_ piece: Int64, _ connections: Int, _ mbs: Double?) -> [Double] {
            (1...4).map { NXPieceTimeout.seconds(pieceBytes: piece, connections: connections, speed: mbs.map { $0 * 1_000_000 }, attempt: $0) }
        }
        let piece = Int64(4 * mib)
        XCTAssertEqual(secs(piece, 4, nil), [12, 12, 12, 12], "no speed known")
        XCTAssertEqual(secs(piece, 4, 0.5), [60, 60, 60, 60])
        XCTAssertEqual(secs(piece, 4, 0.8), [60, 60, 60, 60])
        XCTAssertEqual(secs(piece, 4, 50), [12, 12, 12, 12])
        let four = secs(piece, 4, 4)
        let base = 3 * Double(piece) * 4 / 4_000_000
        XCTAssertEqual(four[0], base, accuracy: 0.001)
        XCTAssertEqual(four[1], 2 * base, accuracy: 0.001)
        XCTAssertEqual(four[2], 4 * base, accuracy: 0.001)
        XCTAssertEqual(four[3], 60)
        let small = secs(Int64(mib), 2, 0.5)
        XCTAssertEqual(small[0], 3 * Double(mib) * 2 / 500_000, accuracy: 0.001)
        XCTAssertEqual(small[3], 60)
        XCTAssertEqual(secs(Int64(mib), 2, 50), [12, 12, 12, 12])
    }
}
