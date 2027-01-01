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
        one.hasTrustedPC = { _ in true }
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
        XCTAssertEqual(first.notice, "New report not sent yet. NewExplorer tries again when you open it at home. It has the screen of this tap and the latest notes of the app.")
        XCTAssertNotNil(first.statusLine)
        XCTAssertEqual(NXSendReport.kept(defaults).map(\.screen), [then])
        XCTAssertEqual(sent, [], "nothing has left the iPhone")
        // At home, after a new start of the app.
        now = screen(.wifi)
        let (again, _) = sender("report", defaults)
        prepare(again)
        again.configure { _, _ in NXReportTarget(supportsReport: true, fromPane: false, send: { _, _ in .sent }) }
        again.linkReady()
        await ended(again)
        XCTAssertEqual(sent, [then], "what the screen showed at the tap")
        XCTAssertEqual(again.notice, "One earlier report was saved on your PC.")
        XCTAssertEqual(NXSendReport.kept(defaults), [])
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
        one.configure { fresh, _ in fresh ? nil : NXReportTarget(supportsReport: true, fromPane: true, send: { _, _ in throw URLError(.timedOut) }) }
        one.send(from: .settings)
        await ended(one)
        XCTAssertEqual(one.notice, NXReportSender.words(new: .kept, on: nil))
        XCTAssertEqual(NXSendReport.kept(defaults).count, 1)
        // Still no answer at the next contact: it goes on waiting, without a word.
        one.notice = nil
        one.linkReady()
        await ended(one)
        XCTAssertNil(one.notice)
        XCTAssertEqual(NXSendReport.kept(defaults).count, 1)
        let (two, others) = sender("folder")
        two.screen = { nil }
        two.makeBody = { _ in Data("{}".utf8) }
        two.configure { _, _ in NXReportTarget(supportsReport: true, fromPane: true, send: { _, _ in .noFolder }) }
        two.send(from: .settings)
        await ended(two)
        XCTAssertEqual(two.notice, "New report not sent. " + NXSendReport.Outcome.noFolder.text)
        XCTAssertEqual(NXSendReport.kept(others), [])
        // Nobody would ever take it.
        let (three, none) = sender("nobody")
        three.hasTrustedPC = { _ in false }
        three.screen = { nil }
        three.send(from: .menu)
        await ended(three)
        XCTAssertEqual(three.notice, "New report not sent. No PC is trusted yet. Pair yours in My devices first, then send it again.")
        XCTAssertEqual(NXSendReport.kept(none), [])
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
        let spot = PaneSpot(kind: .webdav, place: "0123456789abcdef", id: one.id, path: ["Photos"], pc: pc, root: "its own mark")
        UserDefaults.standard.set(try JSONEncoder().encode(spot), forKey: key)
        let pane = Pane(label: label)
        pane.isOffWiFi = { true }
        let began = ProcessInfo.processInfo.systemUptime
        await pane.start()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 3)
        XCTAssertEqual(pane.info, AwayWords.notHere("Fixture PC", opens: false), "Away isn't set up for it")
        XCTAssertEqual(pane.notHere, pc)
        XCTAssertEqual(pane.notHereFolder?.folder, PCFolder(place: "0123456789abcdef", root: "its own mark", path: "/Photos"), "the way from outside opens this one")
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
    func testB86ConnectKnowsTheWaysAndTheirOrder() async {
        func ways(cable: Bool, onWiFi: Bool, away: Bool) async -> [String] {
            var asked: [String] = []
            let ways = WaySwitch(chosen: ChosenWay(), showsNo: 60, isOnWiFi: { onWiFi }, reach: { one in
                asked.append(one.link.rawValue + (one.seconds.map { " \(Int($0))" } ?? ""))
                return false
            })
            await BestWay.connect(to: pc, with: ways, cable: { cable }, onWiFi: { onWiFi }, away: away ? { asked.append("away"); return .open } : nil)
            return asked
        }
        let outside = await [ways(cable: false, onWiFi: false, away: true), ways(cable: false, onWiFi: true, away: true), ways(cable: true, onWiFi: false, away: true)]
        XCTAssertEqual(outside, [["away"], ["wifi 3", "away"], ["usb", "away"]])
        // A cable that hasn't answered gets one more short look before Face ID.
        let all = await ways(cable: true, onWiFi: true, away: true)
        XCTAssertEqual(all, ["usb", "wifi 3", "usb 3", "away"])
        // Away isn't set up, or the PC doesn't let this iPhone in: home gets the time that it needs, and says what it has to say.
        let home = await [ways(cable: false, onWiFi: true, away: false), ways(cable: false, onWiFi: false, away: false), ways(cable: true, onWiFi: true, away: false),
                          ways(cable: true, onWiFi: false, away: false)]
        XCTAssertEqual(home, [["wifi"], ["wifi"], ["usb", "wifi", "usb 3"], ["usb"]])
    }

    /// The first way that works ends it. Red words come only after the last one, and they are its own.
    func testB86ConnectIsRedOnlyWhenNoWayIsLeft() async {
        func press(cable: Bool = false, onWiFi: Bool, away: Bool, works: CompanionLink? = nil) async -> (asked: [String], ways: WaySwitch) {
            var asked: [String] = []
            let ways = WaySwitch(chosen: ChosenWay(), showsNo: 60, isOnWiFi: { onWiFi }, reach: { asked.append($0.link.rawValue); return $0.link == works })
            await BestWay.connect(to: pc, with: ways, cable: { cable }, onWiFi: { onWiFi }, away: away ? { asked.append("away"); return .no("no") } : nil)
            return (asked, ways)
        }
        var (asked, ways) = await press(onWiFi: false, away: true)
        XCTAssertEqual(asked, ["away"], "nobody looks at home off Wi-Fi")
        XCTAssertNil(ways.no)
        (asked, ways) = await press(cable: true, onWiFi: true, away: true)
        XCTAssertEqual(asked, ["usb", "wifi", "usb", "away"])
        XCTAssertNil(ways.no, "Away says itself how it went")
        XCTAssertEqual(ways.failures, 0)
        (asked, ways) = await press(onWiFi: true, away: true, works: .wifi)
        XCTAssertEqual(asked, ["wifi"], "at home nobody is asked for Face ID")
        XCTAssertEqual(ways.switched, 1)
        (asked, ways) = await press(cable: true, onWiFi: true, away: false)
        XCTAssertEqual(asked, ["usb", "wifi", "usb"])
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
        let works = await ways.choose(.init(pc: pc, link: .wifi, seconds: 0.2))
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

    // MARK: After the fourth look: one tap is one report

    /// A PC that takes reports, as the sender sees it. It writes down what has come.
    private final class Takes {
        let pc: String, knowsAgain: Bool
        var saved: [String] = [], asked: [String] = []
        /// What it does next: nil saves and answers.
        var does: [Next] = []
        enum Next { case losesTheAnswer, isNotThere, says(NXSendReport.Outcome) }
        init(_ pc: String, knowsAgain: Bool = true) { self.pc = pc; self.knowsAgain = knowsAgain }

        @MainActor func target(fromPane: Bool) -> NXReportTarget {
            NXReportTarget(supportsReport: true, fromPane: fromPane, pc: pc, knowsAgain: knowsAgain, send: { [self] _, number in
                asked.append(number)
                switch does.isEmpty ? nil : does.removeFirst() {
                case .isNotThere?: throw URLError(.cannotConnectToHost)
                case let .says(no)?: return no
                case .losesTheAnswer?: save(number); throw URLError(.networkConnectionLost)
                case nil: save(number); return .sent
                }
            })
        }
        /// As the Companion does: only an older one saves the same number twice.
        private func save(_ number: String) { if !knowsAgain || !saved.contains(number) { saved.append(number) } }
    }

    /// The PC saves the report, and its answer is lost. The next try has the same number, and it goes to the same PC, also when another one is at
    /// hand, now and after a new start of the app.
    func testB86OneTapIsOneReportAlsoWhenTheAnswerIsLost() async {
        let first = Takes(pc), second = Takes(other)
        var isHere = true, looks: [String?] = []
        func prepare(_ one: NXReportSender) {
            one.screen = { nil }
            one.makeBody = { _ in Data("{}".utf8) }
            // The folder of the first PC is open in a pane. The second one is on the cable.
            one.configure { fresh, only in
                looks.append(only)
                if only != nil, only != first.pc { return nil }
                if !fresh, isHere { return first.target(fromPane: true) }
                return only == nil ? second.target(fromPane: false) : isHere ? first.target(fromPane: false) : nil
            }
        }
        let (one, defaults) = sender("once")
        prepare(one)
        first.does = [.losesTheAnswer]
        one.send(from: .menu)
        await ended(one)
        XCTAssertEqual(first.asked.count, 2)
        XCTAssertEqual(Set(first.asked).count, 1, "the number of the tap")
        XCTAssertNotNil(PassedText.number(first.asked.first))
        XCTAssertEqual(first.saved.count, 1)
        XCTAssertEqual(second.asked, [], "it can't know that the first one has it")
        XCTAssertEqual(looks, [nil, pc])
        XCTAssertEqual(one.notice, "New report saved in the report folder on your PC.")
        XCTAssertEqual(one.kept, [])

        // Now the PC goes with the answer. The report waits for this PC, not for any.
        one.notice = nil
        first.does = [.losesTheAnswer, .isNotThere]
        one.send(from: .menu)
        await ended(one)
        XCTAssertEqual(one.notice, "New report not confirmed yet by your PC. NewExplorer tries again when you open it at home.")
        XCTAssertEqual(NXSendReport.kept(defaults).map(\.pc), [pc])
        XCTAssertEqual(NXSendReport.kept(defaults).first?.number, first.asked.last)
        isHere = false
        one.linkReady()
        await ended(one)
        XCTAssertEqual(second.asked, [])
        XCTAssertEqual(NXSendReport.kept(defaults).count, 1)
        isHere = true
        let (again, _) = sender("once", defaults)
        prepare(again)
        again.linkReady()
        await ended(again)
        XCTAssertEqual(again.notice, "One earlier report was saved on your PC.")
        XCTAssertEqual(first.saved.count, 2, "two taps, two reports")
        XCTAssertEqual(second.saved, [])
        XCTAssertEqual(NXSendReport.kept(defaults), [])
        XCTAssertEqual(Set(first.asked).count, 2)
    }

    /// Nothing has left the iPhone: then another PC can have it, with the same number.
    func testB86AReportThatNeverLeftGoesToAnyPC() async {
        let first = Takes(pc), second = Takes(other), (one, _) = sender("free")
        one.screen = { nil }
        one.makeBody = { _ in Data("{}".utf8) }
        one.nameOf = { [pc, other] in $0 == pc ? "PC A" : $0 == other ? "PC B" : nil }
        one.configure { fresh, only in only != nil ? nil : fresh ? second.target(fromPane: false) : first.target(fromPane: true) }
        first.does = [.isNotThere]
        one.send(from: .menu)
        await ended(one)
        XCTAssertEqual(first.saved, [])
        XCTAssertEqual(second.saved, first.asked)
        XCTAssertEqual(one.notice, "New report saved in the report folder on PC B.", "the one that has it, not the one that was asked first")
        for code in [URLError.Code.timedOut, .networkConnectionLost, .badServerResponse, .cancelled] { XCTAssertFalse(NXSendReport.neverArrived(URLError(code)), "\(code)") }
    }

    /// An older Companion can't say whether it has the report. So nobody sends it again, and the iPhone says how it is.
    func testB86AnOlderCompanionMayHaveItAlready() async {
        let words = "No reply to the new report from your PC. It may already be saved there, so look in its report folder before you send another one."
        let earlier = "One earlier report got no reply from your PC. It may already be saved there, so look in its report folder."
        let old = Takes(pc, knowsAgain: false), (one, defaults) = sender("older")
        func prepare(_ one: NXReportSender) {
            one.screen = { nil }
            one.makeBody = { _ in Data("{}".utf8) }
            one.configure { fresh, _ in old.target(fromPane: !fresh) }
        }
        prepare(one)
        old.does = [.losesTheAnswer]
        one.send(from: .menu)
        await ended(one)
        XCTAssertEqual(old.saved.count, 1)
        XCTAssertEqual(one.notice, words)
        XCTAssertEqual(one.kept, [], "it doesn't go by itself")
        // Over the cable or the link there is no second try, and it doesn't wait for one.
        one.configure { _, _ in old.target(fromPane: false) }
        one.notice = nil
        old.does = [.losesTheAnswer]
        one.send(from: .menu)
        await ended(one)
        XCTAssertEqual(one.notice, words)
        XCTAssertEqual(one.kept, [])
        // The same for one that has waited, and for one that was on its way when the app was closed.
        NXSendReport.keep([.init()], defaults)
        let (next, _) = sender("older", defaults)
        prepare(next)
        old.does = [.losesTheAnswer]
        next.linkReady()
        await ended(next)
        XCTAssertEqual(next.notice, earlier)
        XCTAssertEqual(NXSendReport.kept(defaults), [])
        NXSendReport.keep([.init(pc: pc)], defaults)
        let (later, _) = sender("older", defaults)
        prepare(later)
        later.linkReady()
        await ended(later)
        XCTAssertEqual(old.saved.count, 3)
        XCTAssertEqual(later.notice, earlier)
        XCTAssertEqual(NXSendReport.kept(defaults), [])
    }

    /// While one that has waited is on its way, its PC is written down already.
    func testB86ThePCIsWrittenDownBeforeTheReportGoes() async {
        let (one, defaults) = sender("before")
        var then: [NXSendReport.Kept] = []
        func prepare(_ one: NXReportSender) {
            one.screen = { nil }
            one.makeBody = { _ in Data("{}".utf8) }
            one.configure { [pc] _, _ in NXReportTarget(supportsReport: true, fromPane: false, pc: pc, send: { _, _ in then = NXSendReport.kept(defaults); return .sent }) }
        }
        // Also for the tap of now, because the app can be closed in the middle of it.
        prepare(one)
        one.send(from: .menu)
        await ended(one)
        XCTAssertEqual(then.map(\.pc), [pc])
        XCTAssertEqual(NXSendReport.kept(defaults), [])
        NXSendReport.keep([.init()], defaults)
        let (two, _) = sender("before", defaults)
        prepare(two)
        then = []
        two.linkReady()
        await ended(two)
        XCTAssertEqual(then.map(\.pc), [pc])
        // The trust in this PC has ended: no other one gets it, and it is said.
        NXSendReport.keep([.init(pc: pc)], defaults)
        let (three, _) = sender("before", defaults)
        prepare(three)
        three.hasTrustedPC = { $0 == nil }
        three.linkReady()
        await ended(three)
        XCTAssertEqual(three.notice, "One earlier report waited for a PC that isn't trusted any more, so it is gone.")
        XCTAssertEqual(NXSendReport.kept(defaults), [])
    }

    // MARK: A report that waits says why

    func testB86AReportThatWaitsSaysWhyItCannotGo() async {
        let takes = Takes(pc), (one, defaults) = sender("why")
        one.pause = 1_000_000
        one.screen = { nil }
        one.makeBody = { _ in Data("{}".utf8) }
        var atHome = false
        func prepare(_ one: NXReportSender) { one.configure { _, _ in atHome ? takes.target(fromPane: false) : nil } }
        prepare(one)
        one.send(from: .menu)
        await ended(one)
        XCTAssertEqual(one.statusLine, "A report waits. NewExplorer tries again when you open it at home.")
        XCTAssertEqual(one.notice, NXReportSender.words(new: .kept, on: nil))
        // At home, and nobody has chosen a folder on the PC.
        atHome = true
        one.notice = nil
        func come(_ one: NXReportSender, _ next: [Takes.Next]) async { takes.does = next; one.notice = nil; one.linkReady(); await ended(one) }
        await come(one, [.says(.noFolder)])
        let words = " report waits. Choose a report folder on the PC first: NewExplorer Companion, Settings > About > Report folder. NewExplorer tries again when you open it at home."
        XCTAssertEqual(one.notice, "One earlier" + words)
        XCTAssertEqual(one.statusLine, "A" + words)
        // The same again is no news. Another reason is.
        await come(one, [.says(.noFolder)])
        XCTAssertNil(one.notice)
        XCTAssertEqual(one.statusLine, "A" + words)
        await come(one, [.says(.folderMissing)])
        XCTAssertEqual(one.notice, NXReportSender.waits([.init(why: .folderMissing)], earlier: true))
        for no in [NXSendReport.Outcome.nameTaken, .notTrusted, .olderCompanion, .failed(507)] {
            await come(one, [.says(no)])
            XCTAssertTrue(one.notice?.contains(no.text) == true, "\(no)")
        }
        // It is still there after a new start of the app. A tap that gets the same no says it at once, and the other one goes on waiting.
        let (again, _) = sender("why", defaults)
        again.pause = 1_000_000
        again.screen = { nil }
        again.makeBody = { _ in Data("{}".utf8) }
        prepare(again)
        XCTAssertEqual(again.statusLine, NXReportSender.waits([.init(why: .failed(507))]))
        takes.does = [.says(.noFolder)]
        again.send(from: .settings)
        await ended(again)
        XCTAssertEqual(again.notice, "New report not sent. " + NXSendReport.Outcome.noFolder.text)
        XCTAssertEqual(again.statusLine, NXReportSender.waits([.init(why: .failed(507))]), "its own answer, not the one to the tap")
        // Too soon after another one needs nobody: it comes again. Then it goes.
        await come(again, [.says(.tooSoon)])
        XCTAssertEqual(takes.saved.count, 1)
        XCTAssertEqual(again.notice, "One earlier report was saved on your PC.")
        XCTAssertNil(again.statusLine)
    }

    // MARK: Connect is over when the connection is ready

    /// The PC answers, and the link to it doesn't come up. That isn't connected: Away is tried when it is set up, and the last no is said.
    func testB86ConnectIsOverOnlyWhenTheConnectionIsReady() async {
        let why = "The PC didn't accept this iPhone's saved token. Add the PC again in NewExplorer."
        func press(away: Bool, link: String?) async -> (asked: [String], said: [String], ways: WaySwitch) {
            var asked: [String] = [], said: [String] = []
            weak var here: WaySwitch?
            let ways = WaySwitch(chosen: ChosenWay(), showsNo: 60, isOnWiFi: { true }, reach: { _ in
                asked.append("wifi")
                said.append(here?.trying.map(WaySwitch.tryingTitle) ?? "")
                return true
            }, ready: { _, _ in
                said.append(here?.trying.map(WaySwitch.tryingTitle) ?? "")
                return link.map(WaySwitch.Ready.no) ?? .yes(.wifi)
            })
            here = ways
            await BestWay.connect(to: pc, with: ways, cable: { false }, onWiFi: { true }, away: away ? { asked.append("away"); return .stopped } : nil)
            return (asked, said, ways)
        }
        var (asked, said, ways) = await press(away: true, link: nil)
        XCTAssertEqual(asked, ["wifi"])
        XCTAssertEqual(said, ["Connecting over Wi-Fi…", "PC found. Connecting…"])
        XCTAssertEqual(ways.switched, 1)
        XCTAssertNil(ways.words(for: pc))

        (asked, said, ways) = await press(away: true, link: why)
        XCTAssertEqual(asked, ["wifi", "away"])
        XCTAssertEqual(ways.switched, 0)
        XCTAssertNil(ways.no, "Away was the last way, and somebody stopped it at Face ID")
        // It was asked and said nothing. Then the page doesn't say that nothing answers at home.
        XCTAssertEqual(ways.words(for: pc)?.0, why)
        XCTAssertNil(ways.words(for: other))
        ways.isHere(other)
        XCTAssertNotNil(ways.notReady)
        ways.isHere(pc)
        XCTAssertNil(ways.words(for: pc))

        (asked, said, ways) = await press(away: false, link: why)
        XCTAssertEqual(asked, ["wifi"])
        XCTAssertEqual(ways.no?.words, why)
        XCTAssertEqual(ways.failures, 1)
        // With the cable in use it stays, and a new try begins without the old words.
        let beside = WaySwitch(chosen: ChosenWay(), showsNo: 60, isOnWiFi: { true }, reach: { _ in true }, ready: { _, _ in .no(why) })
        await beside.choose(.init(pc: pc, link: .wifi, otherStays: true))
        XCTAssertEqual(beside.no?.words, "Wi-Fi didn’t get ready. " + why + " The cable stays in use. Copies go on.")
        XCTAssertNil(beside.notReady)
    }

    // MARK: A PC that doesn't answer any more

    /// Always open, and somebody presses Close now at home. The folder in the pane stays open, and the page doesn't say "Connected away from home"
    /// or "In use", and "Last seen" stays at the last answer. The next answer brings it back.
    func testB86APCThatDoesNotAnswerIsNotConnected() throws {
        let trust = try trusted([pc]), pages = PCPages(defaults: try XCTUnwrap(UserDefaults(suiteName: "B86-silent-" + UUID().uuidString)))
        let field: [String: Any] = ["allowed": true, "key": true, "open": true, "left": 604_800, "always": true, "port": 28431, "address": "203.0.113.7", "door": other]
        XCTAssertTrue(trust.took(AwayKey(number: "n", certificate: Data([1]), at: Date()), try XCTUnwrap(PCAway(field)), of: pc))
        let last = Date(timeIntervalSinceNow: -7200)
        pages.here(pc, way: "away", now: last)
        // As the main screen counts its panes.
        func row() throws -> PCRow {
            try XCTUnwrap(PCRow.list(servers: [server(pc)], records: trust.records, cable: nil, link: nil, panes: [], away: trust.awayUntil(pc) == nil ? [] : [pc],
                                     foldersOutside: [pc], pages: pages.pages, wantsWiFi: { _ in false }).first)
        }
        func line(_ row: PCRow) -> String? { AwayRow(row.record?.away, inUse: row.inUse == .away, built: true).word }
        XCTAssertEqual(try row().inUse, .away)
        XCTAssertEqual(line(try row()), "In use")
        XCTAssertFalse(try row().saysItself, "only an answer of the PC moves \"Last seen\", not the open folder")

        MyDevices.shared.isSilent(pc, over: .away, trust: trust)
        var now = try row()
        XCTAssertNil(now.inUse)
        XCTAssertFalse(now.here)
        XCTAssertTrue(now.hasFolderOutside, "the folder stays open, and the page goes on asking")
        XCTAssertEqual(line(now), "Didn’t answer")
        XCTAssertEqual(now.outside(built: true), .didntAnswer)
        XCTAssertEqual(now.line(), "Last seen " + DeviceWords.time(last))
        let noted = trust.records[pc]
        MyDevices.shared.isSilent(pc, over: .away, trust: trust)
        XCTAssertEqual(trust.records[pc], noted, "the same again isn't written down")

        MyDevices.shared.answered(pc.lowercased(), over: .away, trust: trust, pages: pages)
        now = try row()
        XCTAssertEqual(now.inUse, .away)
        XCTAssertEqual(line(now), "In use")
        XCTAssertLessThan(Date().timeIntervalSince(try XCTUnwrap(now.last.seen)), 5)
        // Its door turns this iPhone away: not connected either.
        MyDevices.shared.isSilent(pc, over: .away, .notLetIn, trust: trust)
        XCTAssertEqual(try row().outside(built: true), .turnedAway)
    }

    /// The same for a PC that only a pane has open over Wi-Fi, because the link goes to another one.
    func testB86WhoAnswersIsRemembered() throws {
        let answers = PCAnswers()
        XCTAssertFalse(answers.isSilent(pc, over: .wifi))
        XCTAssertTrue(answers.heard(pc, over: .wifi, now: 100).isDue)
        XCTAssertFalse(answers.heard(pc, over: .wifi, now: 110).isDue, "not each answer is written down")
        XCTAssertFalse(answers.noAnswer(pc, over: .wifi, since: 105), "another request has had its answer since")
        XCTAssertTrue(answers.noAnswer(pc, over: .wifi, since: 111))
        XCTAssertTrue(answers.isSilent(pc.lowercased(), over: .wifi))
        XCTAssertFalse(answers.isSilent(pc, over: .away), "each way for itself")
        XCTAssertFalse(answers.isSilent(other, over: .wifi))
        XCTAssertFalse(answers.noAnswer(pc, over: .wifi, since: 112), "known already")
        let (isNews, isDue) = answers.heard(pc, over: .wifi, now: 113)
        XCTAssertTrue(isNews && isDue)
        XCTAssertFalse(answers.isSilent(pc, over: .wifi))
        // The cable says itself when it is out.
        XCTAssertFalse(answers.noAnswer(pc, over: .usb, since: 200))
        XCTAssertFalse(answers.noAnswer(nil, over: .wifi, since: 200))
        for code in [URLError.Code.timedOut, .cannotConnectToHost, .cannotFindHost, .notConnectedToInternet] { XCTAssertTrue(PCAnswers.isNoAnswer(URLError(code)), "\(code)") }
        for code in [URLError.Code.networkConnectionLost, .cancelled, .badServerResponse] { XCTAssertFalse(PCAnswers.isNoAnswer(URLError(code)), "\(code)") }
        let silent = PCRow.list(servers: [server(pc)], records: try trusted([pc]).records, cable: nil, link: nil, panes: [], pages: [:], wantsWiFi: { _ in false })
        XCTAssertEqual(silent.first?.here, false)
        let linked = try XCTUnwrap(PCRow.list(servers: [server(pc)], records: try trusted([pc]).records, cable: nil, link: server(pc).id, panes: [], pages: [:], wantsWiFi: { _ in false }).first)
        XCTAssertTrue(linked.wifi && linked.saysItself)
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
