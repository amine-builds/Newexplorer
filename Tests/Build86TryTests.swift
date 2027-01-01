import XCTest
@testable import Newexplorer

/// Build 86: what the first try with the real app and the real PC has found, and the wishes that came with it.
@MainActor
final class Build86TryTests: XCTestCase {
    private let pc = String(repeating: "AB", count: 32), other = String(repeating: "CD", count: 32)

    // MARK: 1. Send report to PC

    private func sender(_ name: String, _ defaults: UserDefaults? = nil) -> (NXReportSender, UserDefaults) {
        let defaults = defaults ?? UserDefaults(suiteName: "B86-" + name + UUID().uuidString)!
        let one = NXReportSender(defaults: defaults)
        one.hasTrustedPC = { true }
        return (one, defaults)
    }
    private func screen(_ way: CompanionLink) -> NXReportScreen {
        NXReportScreen(panes: [NXPaneFacts(place: .pc(way), icon: way.rawValue, pc: "AA:11")], routes: [], copies: 0)
    }
    private func ended(_ sender: NXReportSender) async {
        for _ in 0..<200 where sender.sending { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    /// One tap, and it goes. From outside, and when no PC is at hand, it is kept with the screen of the tap, and goes by itself at home. Once.
    func testB86OneTapSendsTheReportOrKeepsItForHome() async {
        let (first, defaults) = sender("report")
        let then = screen(.away)
        var now = then, sent: [NXReportScreen?] = []
        func prepare(_ one: NXReportSender) {
            one.screen = { now }
            one.makeBody = { sent.append($0); return Data("{}".utf8) }
        }
        prepare(first)
        first.send(from: .menu)
        XCTAssertTrue(first.sending, "nobody is asked first")
        await ended(first)
        XCTAssertEqual(first.notice, NXReportSender.kept)
        XCTAssertNotNil(first.statusLine)
        XCTAssertEqual(NXSendReport.markScreen(defaults), then)
        XCTAssertEqual(sent, [], "nothing has left the iPhone")
        // At home, after a new start of the app.
        now = screen(.wifi)
        let (again, _) = sender("report", defaults)
        prepare(again)
        again.configure { _ in NXReportTarget(supportsReport: true, fromPane: false, send: { _ in .sent }) }
        again.linkReady()
        await ended(again)
        XCTAssertEqual(sent, [then], "what the screen showed at the tap")
        XCTAssertEqual(again.notice, NXSendReport.Outcome.sent.text)
        XCTAssertFalse(NXSendReport.markWaits(defaults))
        XCTAssertNil(again.statusLine)
        again.linkReady()
        await ended(again)
        XCTAssertEqual(sent.count, 1, "never without a new tap")
    }

    /// The PC goes in the middle of it: kept too. What the PC itself says to a report is told, and isn't kept.
    func testB86AReportWithoutAnAnswerIsKept() async {
        let (one, defaults) = sender("lost")
        one.screen = { nil }
        one.makeBody = { _ in Data("{}".utf8) }
        one.configure { fresh in fresh ? nil : NXReportTarget(supportsReport: true, fromPane: true, send: { _ in throw URLError(.timedOut) }) }
        one.send(from: .settings)
        await ended(one)
        XCTAssertEqual(one.notice, NXReportSender.kept)
        XCTAssertTrue(NXSendReport.markWaits(defaults))
        // Still no answer at the next contact: it goes on waiting, without a word.
        one.notice = nil
        one.linkReady()
        await ended(one)
        XCTAssertNil(one.notice)
        XCTAssertTrue(NXSendReport.markWaits(defaults))
        let (two, others) = sender("folder")
        two.screen = { nil }
        two.makeBody = { _ in Data("{}".utf8) }
        two.configure { _ in NXReportTarget(supportsReport: true, fromPane: true, send: { _ in .noFolder }) }
        two.send(from: .settings)
        await ended(two)
        XCTAssertEqual(two.notice, NXSendReport.Outcome.noFolder.text)
        XCTAssertFalse(NXSendReport.markWaits(others))
        // Nobody would ever take it.
        let (three, none) = sender("nobody")
        three.hasTrustedPC = { false }
        three.screen = { nil }
        three.send(from: .menu)
        await ended(three)
        XCTAssertEqual(three.notice, NXReportSender.nobody)
        XCTAssertFalse(NXSendReport.markWaits(none))
    }

    /// Never through a pane that is open from outside, and only to a PC that both sides trust.
    func testB86AReportGoesOnlyToATrustedPCAtHome() throws {
        let trust = try trusted([pc])
        func goes(_ panes: [(CompanionLink, String?)]) -> [Int] {
            NXReportTarget.panes(Array(panes.indices), way: { panes[$0].0 }, pc: { panes[$0].1 }, trust: trust)
        }
        XCTAssertEqual(goes([(.away, pc)]), [])
        XCTAssertEqual(goes([(.away, pc), (.wifi, pc), (.usb, pc)]), [2, 1], "the cable first")
        XCTAssertEqual(goes([(.usb, other), (.wifi, nil), (.wifi, pc)]), [2])
        trust.setDisconnected(true, for: server(pc))
        XCTAssertEqual(goes([(.wifi, pc)]), [])
    }

    // MARK: 3. The seconds before the first byte

    /// The copies that began "late" had waited for an answer. Now the records say so, and how long.
    func testB86TheWaitForAnAnswerIsInTheRecords() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let target = base.appendingPathComponent("Target")
        try Files.fm.createDirectory(at: target, withIntermediateDirectories: false)
        try Data("new".utf8).write(to: base.appendingPathComponent("a.txt"))
        try Data("old".utf8).write(to: target.appendingPathComponent("a.txt"))
        let center = TransferCenter(), done = expectation(description: "copied")
        let before = Int64(Date().timeIntervalSince1970 * 1000)
        center.start([Entry(id: "a.txt", name: "a.txt", isFolder: false, bytes: 3, date: nil)], from: .local(base), to: .local(target), move: false) { _ in done.fulfill() }
        for _ in 0..<500 where center.prompt == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNotNil(center.prompt)
        try await Task.sleep(nanoseconds: 300_000_000)
        center.choose(.keepBoth, forAll: false)
        await fulfillment(of: [done], timeout: 20)
        let rows = try await NXDiagnostics.shared.records().split(separator: 10)
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
            .filter { ($0["utc_ms"] as? NSNumber)?.int64Value ?? 0 >= before }
        let answered = try XCTUnwrap(rows.last { $0["stage"] as? String == "question_answered" })
        XCTAssertGreaterThanOrEqual((answered["elapsed_ms"] as? NSNumber)?.intValue ?? 0, 290)
        let copy = try XCTUnwrap(rows.last { $0["stage"] as? String == "transfer_timing" && $0["operation"] as? String == answered["operation"] as? String })
        XCTAssertGreaterThanOrEqual((copy["answer_ms"] as? NSNumber)?.intValue ?? 0, 290)
    }

    // MARK: 4. The start without Wi-Fi

    /// The last folder was one of the PC. Without Wi-Fi nothing is tried for 15 seconds: the pane says at once that the PC isn't here, and the
    /// place stays saved for the next start.
    func testB86TheStartWithoutWiFiSaysAtOnceThatThePCIsNotHere() async throws {
        let label = "B86OffWiFi", key = "savedFolder." + label + ".spot"
        let one = SavedWebDAVServer(urlString: "https://192.0.2.1:8443", authKind: .token, username: "", displayName: "Fixture PC", pinnedCertSHA256: pc, isCompanion: true)
        XCTAssertTrue(SavedWebDAVServers.shared.remember(one, auth: .token("fixture-token-0123456789")))
        defer {
            SavedWebDAVServers.shared.forget(one)
            for end in [".spot", ".active", ".place"] { UserDefaults.standard.removeObject(forKey: "savedFolder." + label + end) }
        }
        let spot = PaneSpot(kind: .webdav, id: one.id, path: ["Photos"])
        UserDefaults.standard.set(try JSONEncoder().encode(spot), forKey: key)
        let pane = Pane(label: label)
        pane.isOffWiFi = { true }
        let began = ProcessInfo.processInfo.systemUptime
        await pane.start()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 3)
        XCTAssertEqual(pane.info, AwayWords.notHere("Fixture PC", opens: false), "Away isn't set up for it")
        XCTAssertEqual(pane.notHere, pc)
        XCTAssertEqual(UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(PaneSpot.self, from: $0) }, spot)
        await pane.open(.appFiles)
        XCTAssertNil(pane.notHere, "the button goes with the next folder")
    }

    /// The button is there when Away is set up, and only then.
    func testB86ThePaneOffersTheWayFromOutside() {
        XCTAssertEqual(PCRow.Outside.shows(Date()).button, AwayWords.open)
        XCTAssertEqual(PCRow.Outside.mayBeOpen.button, AwayWords.open)
        XCTAssertEqual(PCRow.Outside.didntAnswer.button, AwayWords.again)
        XCTAssertNil(PCRow.Outside.nothing.button)
        XCTAssertNil(PCRow.Outside.turnedAway.button)
        XCTAssertEqual(AwayWords.notHere("My PC", opens: true), "My PC isn’t here. This iPhone isn’t on Wi-Fi.")
        XCTAssertEqual(AwayWords.notHere("My PC", opens: false), "My PC isn’t here. This iPhone isn’t on Wi-Fi. At home, choose it again from the location menu.")
    }

    // MARK: 5. Connect without Wi-Fi

    func testB86ConnectSaysThatThisIPhoneIsNotOnWiFi() async {
        let alone = WaySwitch.Try(pc: pc, link: .wifi), beside = WaySwitch.Try(pc: pc, link: .wifi, otherStays: true)
        XCTAssertEqual(WaySwitch.noWords(alone, onWiFi: false), "This iPhone isn’t on Wi-Fi. Join the Wi-Fi of the PC, or connect the cable.")
        XCTAssertEqual(WaySwitch.noWords(alone, onWiFi: true), "Not found on the cable or in this Wi-Fi. Is the PC on, and is the Companion open?")
        XCTAssertEqual(WaySwitch.noWords(beside, onWiFi: true), "Wi-Fi didn’t answer. The cable stays in use. Copies go on.")
        // The bubble under the sign says the same as the page.
        for onWiFi in [true, false] {
            let words = WaySwitch.noWords(alone, onWiFi: onWiFi)
            XCTAssertEqual(ConnectionIndicator.bubble([], no: .init(of: alone, words: words)), .init(title: "Not connected", lines: [words], failed: true))
        }
    }

    func testB86AConnectThatFailsKnowsWhetherThereWasWiFi() async {
        for onWiFi in [true, false] {
            let ways = WaySwitch(chosen: ChosenWay(), showsNo: 5, isOnWiFi: { onWiFi }, reach: { _ in false })
            await ways.choose(.init(pc: pc, link: .wifi))
            XCTAssertEqual(ways.no?.words, WaySwitch.notFound(onWiFi: onWiFi))
        }
    }

    // MARK: 9. One Connect for every way

    /// The cable, then Wi-Fi at home, then Away. Without Wi-Fi it is Away at once, and where Away is a way too, home gets 3 seconds at most.
    func testB86ConnectKnowsTheWaysAndTheirOrder() {
        func ways(cable: Bool, onWiFi: Bool, away: Bool) -> [BestWay.Way] { BestWay.ways(to: pc, cable: cable, onWiFi: onWiFi, away: away) }
        func usb(goesOn: Bool) -> BestWay.Way { .home(.init(pc: pc, link: .usb, goesOn: goesOn)) }
        XCTAssertEqual(ways(cable: false, onWiFi: false, away: true), [.away])
        XCTAssertEqual(ways(cable: false, onWiFi: true, away: true), [.home(.init(pc: pc, link: .wifi, goesOn: true, seconds: 3)), .away])
        XCTAssertEqual(ways(cable: true, onWiFi: true, away: true), [usb(goesOn: true), .home(.init(pc: pc, link: .wifi, goesOn: true, seconds: 3)), .away])
        XCTAssertEqual(ways(cable: true, onWiFi: false, away: true), [usb(goesOn: true), .away])
        // Away isn't set up, or the PC doesn't let this iPhone in: home gets the time that it needs, and says what it has to say.
        XCTAssertEqual(ways(cable: false, onWiFi: true, away: false), [.home(.init(pc: pc, link: .wifi))])
        XCTAssertEqual(ways(cable: false, onWiFi: false, away: false), [.home(.init(pc: pc, link: .wifi))])
        XCTAssertEqual(ways(cable: true, onWiFi: true, away: false), [usb(goesOn: true), .home(.init(pc: pc, link: .wifi))])
        XCTAssertEqual(ways(cable: true, onWiFi: false, away: false), [usb(goesOn: false)])
    }

    /// The first way that works ends it. Red words come only after the last one, and they are its own.
    func testB86ConnectIsRedOnlyWhenNoWayIsLeft() async {
        func press(cable: Bool = false, onWiFi: Bool, away: Bool, works: CompanionLink? = nil) async -> (asked: [String], ways: WaySwitch) {
            var asked: [String] = []
            let ways = WaySwitch(chosen: ChosenWay(), showsNo: 60, isOnWiFi: { onWiFi }, reach: { asked.append($0.link.rawValue); return $0.link == works })
            await BestWay.connect(BestWay.ways(to: pc, cable: cable, onWiFi: onWiFi, away: away), home: { await ways.choose($0) }, away: { asked.append("away") })
            return (asked, ways)
        }
        var (asked, ways) = await press(onWiFi: false, away: true)
        XCTAssertEqual(asked, ["away"], "nobody looks at home off Wi-Fi")
        XCTAssertNil(ways.no)
        (asked, ways) = await press(cable: true, onWiFi: true, away: true)
        XCTAssertEqual(asked, ["usb", "wifi", "away"])
        XCTAssertNil(ways.no, "Away says itself how it went")
        XCTAssertEqual(ways.failures, 0)
        (asked, ways) = await press(onWiFi: true, away: true, works: .wifi)
        XCTAssertEqual(asked, ["wifi"], "at home nobody is asked for Face ID")
        XCTAssertEqual(ways.switched, 1)
        (asked, ways) = await press(cable: true, onWiFi: true, away: false)
        XCTAssertEqual(asked, ["usb", "wifi"])
        XCTAssertEqual(ways.no?.words, "Not found on the cable or in this Wi-Fi. Is the PC on, and is the Companion open?")
        XCTAssertEqual(ways.failures, 1)
        (asked, ways) = await press(cable: true, onWiFi: false, away: false)
        XCTAssertEqual(ways.no?.words, "The cable didn’t answer. Is the Companion open on the PC?")
        (asked, ways) = await press(onWiFi: false, away: false)
        XCTAssertEqual(ways.no?.words, "This iPhone isn’t on Wi-Fi. Join the Wi-Fi of the PC, or connect the cable.")
    }

    /// In the Wi-Fi of a café nothing answers, also not with a no. The look at home ends all the same.
    func testB86TheLookAtHomeHasAnEnd() async {
        let ways = WaySwitch(chosen: ChosenWay(), showsNo: 60, isOnWiFi: { true }, reach: { _ in
            // Deaf to its end, as a call to a strange router can be.
            await withCheckedContinuation { go in DispatchQueue.global().asyncAfter(deadline: .now() + 2) { go.resume() } }
            return true
        })
        let began = ProcessInfo.processInfo.systemUptime
        let works = await ways.choose(.init(pc: pc, link: .wifi, goesOn: true, seconds: 0.2))
        XCTAssertFalse(works)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 1.5)
        XCTAssertNil(ways.trying)
        XCTAssertEqual(ways.switched, 0)
    }

    /// "Check that both are on the same network" leads nowhere while Away is open and the PC isn't at hand.
    func testB86NoWordsAboutTheWiFiWhileAwayIsOpen() {
        func row(until: Date?, key: Bool = true) -> PCRow {
            var record = PCTrustRecord(fingerprint: pc, name: "Fixture PC", pairingID: "one", state: .trusted)
            record.away = PCAway(["allowed": true])
            record.away?.until = until
            if key { record.awayKey = AwayKey(number: "one", certificate: Data([1]), at: Date()) }
            return PCRow(server: server(pc), fingerprint: pc, title: "Fixture PC", record: record)
        }
        let later = Date().addingTimeInterval(3600)
        XCTAssertFalse(row(until: later).saysWhyNoWiFi())
        XCTAssertFalse(row(until: Away.always).saysWhyNoWiFi())
        XCTAssertTrue(row(until: nil).saysWhyNoWiFi(), "Away is closed")
        XCTAssertTrue(row(until: Date().addingTimeInterval(-1)).saysWhyNoWiFi(), "its time is over")
        XCTAssertTrue(row(until: later, key: false).saysWhyNoWiFi(), "this iPhone has no key")
        var here = row(until: later)
        here.cable = true
        XCTAssertTrue(here.saysWhyNoWiFi(), "at home, over the cable")
        here.wifi = true
        XCTAssertFalse(here.saysWhyNoWiFi(), "it works")
    }

    /// The word in the row Away is a button only when it is "Open".
    func testB86OnlyTheWordOpenConnects() {
        XCTAssertTrue(AwayRow.open(Away.always).opens)
        for row in [AwayRow.comes, .older, .notSetUp, .closed, .inUse(Away.always), .unanswered] { XCTAssertFalse(row.opens) }
        XCTAssertEqual(AwayWords.noAnswer, "Your PC doesn’t answer over Away. It may be off, asleep, Away is closed, or your internet address at home has changed.")
    }

    // MARK: 7. Away, always open

    /// The PC says that it is open without an end. Then nothing in the app names a time, and it stays open for this iPhone too.
    func testB86AlwaysOpenIsSaidWithoutAnEnd() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000), week = 7 * 24 * 3600, year: TimeInterval = 365 * 24 * 3600
        let field: [String: Any] = ["allowed": true, "key": true, "open": true, "left": week, "always": true, "port": 28431, "address": "203.0.113.7", "door": other]
        let away = try XCTUnwrap(PCAway(field, now: start))
        XCTAssertTrue(away.isOpen(now: start.addingTimeInterval(5 * year)))
        let row = AwayRow(away, inUse: false, built: true, now: start)
        XCTAssertEqual(row.word, "Open")
        XCTAssertEqual(row.words(now: start), "Until you close it on the PC")
        XCTAssertEqual(AwayRow(away, inUse: true, built: true, now: start).words(now: start), "Until you close it on the PC")
        XCTAssertEqual(AwayWords.nothingAtHome(until: try XCTUnwrap(away.until), now: start), "Nothing answers at home. Away is open.")
        let used = ConnectionIndicator.Detail(route: .away, peers: ["My PC"], inUse: true)
        XCTAssertEqual(ConnectionIndicator.bubble([used], awayUntil: ["My PC": Away.always], now: start).lines, ["Away, in use now. Open."])
        // Kept and read again it is still without an end, and hearing it again is no news.
        let kept = try JSONDecoder().decode(PCAway.self, from: JSONEncoder().encode(away))
        XCTAssertEqual(kept.until, Away.always)
        XCTAssertTrue(try XCTUnwrap(PCAway(field, now: start.addingTimeInterval(20))).isOldNews(after: kept))
        // The PC has changed it to 7 days: that is news. Closed is closed, whatever else it says.
        var now = field
        now["always"] = false
        let days = try XCTUnwrap(PCAway(now, now: start.addingTimeInterval(20)))
        XCTAssertFalse(days.isOldNews(after: kept))
        XCTAssertEqual(days.until, start.addingTimeInterval(20 + Double(week)))
        now = field
        now["open"] = false
        XCTAssertNil(try XCTUnwrap(PCAway(now, now: start)).until)
    }

    /// The PC names the next certificate of its door at home. The iPhone looks for the old one first, then for that one, and for no other.
    func testB86TheNextCertificateOfTheDoorIsKnownInTime() throws {
        let first = String(repeating: "11", count: 32), next = String(repeating: "22", count: 32), doors = AwayDoors()
        let trust = try trusted([pc], doors)
        var field: [String: Any] = ["allowed": true, "key": true, "open": true, "always": true, "port": 28431, "address": "203.0.113.7", "door": first]
        XCTAssertTrue(trust.took(AwayKey(number: "n", certificate: Data([1]), at: Date()), try XCTUnwrap(PCAway(field)), of: pc))
        XCTAssertNil(doors.door(to: pc)?.nextPin)
        field["door_next"] = next
        trust.heard(PCAway(field, now: Date().addingTimeInterval(1)), of: pc)
        XCTAssertEqual(doors.door(to: pc)?.pin, first)
        XCTAssertEqual(doors.door(to: pc)?.nextPin, next, "it is news at once")
        var pins = [first, next]
        XCTAssertFalse(AwayWay.takesNext(&pins, after: URLError(.timedOut)))
        XCTAssertEqual(pins, [first, next])
        XCTAssertTrue(AwayWay.takesNext(&pins, after: aStranger))
        XCTAssertEqual(pins, [next])
        XCTAssertFalse(AwayWay.takesNext(&pins, after: aStranger), "somebody else has this address")
    }

    // MARK: What they need

    private var aStranger: WebDAVCertificateChallenge {
        WebDAVCertificateChallenge(host: "203.0.113.7", port: 28431, fingerprint: "33", previousFingerprint: nil)
    }

    private func server(_ pc: String) -> SavedWebDAVServer {
        SavedWebDAVServer(urlString: "https://192.168.1.50:8443", authKind: .token, username: "", pinnedCertSHA256: pc, isCompanion: true)
    }
    private func trusted(_ pcs: [String], _ doors: AwayDoors = AwayDoors()) throws -> TrustedPCs {
        let name = "Build86TryTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let list = pcs.map { #"{"fingerprint":"\#($0)","name":"PC","pairingID":"pairing-0001","state":"trusted","disconnected":false,"pcPaused":false}"# }
        defaults.set(Data("[\(list.joined(separator: ","))]".utf8), forKey: TrustedPCs.listKey)
        return TrustedPCs(defaults: defaults, keys: NoSecrets(), doorKeys: NoDoorKeys(), doors: doors)
    }
}

private struct NoSecrets: TrustKeyStoring {
    func get(account: String) -> String? { nil }
    func set(_ s: String, account: String) -> Bool { true }
    func remove(account: String) {}
}
private struct NoDoorKeys: AwayKeyStoring {
    func make(_ number: String) throws -> String { "" }
    func keep(_ certificate: Data, _ number: String) throws {}
    func remove(_ number: String) {}
    func keepOnly(_ numbers: Set<String>) {}
}
