import XCTest
@testable import Newexplorer

/// Build 86, Away: what the app remembers of a PC's Away, what it says, and the question of a copy that began at home.
/// The ways are made up here. The key is in Build86KeyTests.swift, the way in in Build86WayTests.swift.
final class Build86Tests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func heard(_ field: [String: Any]?, at now: Date? = nil) -> PCAway? { PCAway(field, now: now ?? start) }
    private let open: [String: Any] = ["allowed": true, "open": true, "left": 43_200, "port": 28_431, "address": "203.0.113.7"]

    // MARK: The switch

    func testB86AwayIsSwitchedOnAndAPCThatNobodyKnowsIsntOpenFromOutside() async {
        XCTAssertTrue(Away.isBuilt)
        XCTAssertEqual(AwayRow(heard(open), inUse: false, built: false, now: start), .comes, "switched off, whatever the PC says")
        XCTAssertEqual(AwayRow.comes.words(), "Comes with Build 86")
        XCTAssertNil(AwayRow.comes.word)
        let source = USBCompanionRouteSource(cableStandbyLive: { false }), peer = String(repeating: "AB", count: 32)
        let isOpen = await source.isOpenFromOutside(peer), session = await source.session(.away, peerID: peer)
        XCTAssertFalse(isOpen)
        XCTAssertNil(session)
    }

    // MARK: What the PC says

    func testB86WhatThePCSaysIsCheckedFieldByField() throws {
        let away = try XCTUnwrap(heard(open))
        XCTAssertEqual([away.allowed, away.isOpen(now: start)], [true, true])
        XCTAssertEqual(away.until, start.addingTimeInterval(43_200))
        XCTAssertEqual([away.address], ["203.0.113.7"])
        XCTAssertEqual([away.port], [28_431])
        // The time runs out on the iPhone by itself.
        XCTAssertTrue(away.isOpen(now: start.addingTimeInterval(43_199)))
        XCTAssertFalse(away.isOpen(now: start.addingTimeInterval(43_200)))

        XCTAssertNil(heard(nil), "a Companion without Away")
        XCTAssertNil(PCAway("open"))
        XCTAssertNil(heard(["open": true, "left": 5]), "it doesn't say whether this iPhone may")
        let no = try XCTUnwrap(heard(["allowed": false, "open": true, "left": 5, "address": "203.0.113.7", "port": 28_431]))
        XCTAssertNil(no.until)
        XCTAssertNil(no.address, "an iPhone that isn't allowed keeps no address")
        XCTAssertNil(no.port)

        func with(_ key: String, _ value: Any) -> PCAway? { heard(open.merging([key: value]) { $1 }) }
        for left in [0, -5, 7 * 24 * 3600 + 1, 0.5, "43200"] as [Any] { XCTAssertNil(with("left", left)?.until, "\(left)") }
        XCTAssertNil(with("open", false)?.until)
        for port in [0, 80, 65_536, "28431"] as [Any] { XCTAssertNil(with("port", port)?.port, "\(port)") }
        for address in ["", "a b.example.net", "http://203.0.113.7", "203.0.113.7:443", "my-pc.example.net/x", "user@example.net", String(repeating: "a", count: 254)] {
            XCTAssertNil(with("address", address)?.address, address)
        }
        XCTAssertEqual([with("address", "my-pc.example.net")?.address], ["my-pc.example.net"])
    }

    func testB86TheAddressIsntKeptWithTheDetails() throws {
        let answer: [String: Any] = ["system": "windows", "kind": "laptop", "companion": "2.0.86", "away": open]
        let details = try XCTUnwrap(PCDetails(try JSONSerialization.data(withJSONObject: answer)))
        XCTAssertEqual([details.away?.address], ["203.0.113.7"])
        let written = try JSONEncoder().encode(details)
        XCTAssertFalse(String(decoding: written, as: UTF8.self).contains("203.0.113.7"))
        let read = try JSONDecoder().decode(PCDetails.self, from: written)
        XCTAssertEqual([read.companion], ["2.0.86"])
        XCTAssertNil(read.away)
        XCTAssertNil(PCDetails(Data(#"{"kind":"desktop"}"#.utf8))?.away)
    }

    /// A list that Build 85 has saved. With a new field that has to be there, all PCs would be forgotten after the update.
    @MainActor
    func testB86AListOfAnEarlierVersionStaysAndAwayGoesWithTheTrust() throws {
        let name = "Build86Tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let a = String(repeating: "A", count: 64), b = String(repeating: "B", count: 64)
        let old = [a, b].map { #"{"fingerprint":"\#($0)","name":"PC","pairingID":"pairing-\#($0.prefix(8))-0001","state":"trusted","disconnected":false,"pcPaused":false}"# }
        defaults.set(Data("[\(old.joined(separator: ","))]".utf8), forKey: TrustedPCs.listKey)
        let trusted = TrustedPCs(defaults: defaults, keys: NoKeys())
        XCTAssertEqual(Set(trusted.records.keys), [a, b])
        XCTAssertNil(trusted.records[a]?.away)

        trusted.heard(heard(open), of: a)
        trusted.heard(heard(open), of: String(repeating: "C", count: 64))
        XCTAssertEqual(trusted.records.count, 2, "a PC that isn't known stays unknown")
        let again = TrustedPCs(defaults: defaults, keys: NoKeys())
        XCTAssertEqual([again.records[a]?.away?.port], [28_431])
        XCTAssertNil(again.records[b]?.away)
        // The same words every 30 seconds aren't written each time. Another end is, and so is a Companion that says nothing about it.
        let soon = start.addingTimeInterval(30)
        again.heard(heard(open.merging(["left": 43_170]) { $1 }, at: soon), of: a)
        XCTAssertEqual([again.records[a]?.away?.heard], [start])
        again.heard(heard(["allowed": true, "open": false, "left": 0, "port": 28_431, "address": "203.0.113.7"], at: soon), of: a)
        XCTAssertEqual([again.records[a]?.away?.heard], [soon])
        again.heard(heard(open), of: b)
        again.heard(nil, of: b)
        XCTAssertNil(again.records[b]?.away)

        // It ends with the trust.
        var record = try XCTUnwrap(again.records[a])
        record.state = .revokedHere
        XCTAssertNil(record.away)
    }

    // MARK: The row

    func testB86TheRowSaysHowAwayStands() throws {
        func row(_ field: [String: Any]?, inUse: Bool = false, after: TimeInterval = 0, unanswered: Bool = false) -> AwayRow {
            var away = heard(field)
            if unanswered { away?.unanswered = start }
            return AwayRow(away, inUse: inUse, built: true, now: start.addingTimeInterval(after))
        }
        let until = start.addingTimeInterval(43_200)
        XCTAssertEqual(row(nil), .older)
        XCTAssertEqual(row(["allowed": false]), .notSetUp)
        XCTAssertEqual(row(["allowed": true, "open": false]), .closed)
        XCTAssertEqual(row(open), .open(until))
        XCTAssertEqual(row(open, after: 43_200), .closed, "by itself")
        XCTAssertEqual(row(open, inUse: true), .inUse(until))
        XCTAssertEqual(row(open, inUse: true, after: 43_200), .closed, "its time is over, also while a folder of it is still open")
        XCTAssertEqual(row(open, unanswered: true), .unanswered)
        XCTAssertEqual(row(open, after: 43_200, unanswered: true), .closed, "its time is over, so nobody has to answer")
        XCTAssertEqual([AwayRow.older, .notSetUp, .closed, .open(until), .inUse(until), .unanswered].map(\.word),
                       [nil, nil, "Closed", "Open", "In use", "Didn’t answer"])
        XCTAssertEqual([AwayRow.closed, .open(until), .inUse(until), .unanswered].map(\.isGreen), [false, true, true, false])
        XCTAssertEqual(AwayRow.notSetUp.words(), "Reach this PC from outside")
        XCTAssertEqual(AwayRow.closed.words(), "You open it on the PC")
        XCTAssertTrue(AwayRow.open(until).words(now: start).hasPrefix("Until t"), "today or tomorrow")
    }

    func testB86TheEndInWords() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        func at(_ day: Int, _ hour: Int) -> Date { calendar.date(from: DateComponents(year: 2027, month: 1, day: day, hour: hour, minute: 40))! }
        XCTAssertTrue(Away.time(at(5, 23), now: at(5, 18), calendar: calendar).hasPrefix("today, "))
        XCTAssertTrue(Away.time(at(6, 6), now: at(5, 23), calendar: calendar).hasPrefix("tomorrow, "), "seven hours, but tomorrow")
        let week = Away.time(at(12, 18), now: at(5, 18), calendar: calendar)
        XCTAssertTrue(week.contains("12") && !week.contains("2027") && !week.hasPrefix("to"), week)
    }

    /// One word, never an address, and nothing from a version without Away.
    func testB86TheReportHasOneWord() throws {
        let rows: [AwayRow] = [.closed, .open(start), .notSetUp, .unanswered]
        XCTAssertEqual([AwayRow.reportWord(rows)], ["open"])
        XCTAssertEqual([AwayRow.reportWord([.notSetUp, .inUse(start)])], ["in_use"])
        XCTAssertNil(AwayRow.reportWord([.comes, .older]))
        XCTAssertNil(AwayRow.reportWord([]))
        for word in rows.compactMap(\.reportWord) { XCTAssertTrue(word.utf8.allSatisfy { (97...122).contains($0) || $0 == 95 }, word) }
        let facts = NXConnectionFacts(routes: [.away], usbCable: false, wifiLink: false, pcBrowsing: false, companionVersions: [], away: "in_use")
        XCTAssertEqual(facts.routes, ["away"])
        XCTAssertEqual([facts.away], ["in_use"])
    }

    // MARK: The sign and the bar

    func testB86TheSignAndTheBarSayAway() {
        XCTAssertEqual(ConnectionIndicator.route(companionLink: .away), .away)
        XCTAssertEqual(ConnectionIndicator.glyph([.away]).asset, "conn-away")
        XCTAssertEqual([ConnectionRoute.sftp, .away, .usb, .smb, .companionWiFi].sorted(), [.usb, .companionWiFi, .away, .smb, .sftp])
        let details = ConnectionIndicator.details([.away], active: [.away], panePeers: [(.away, "Workshop PC")])
        let until = start.addingTimeInterval(3600)
        XCTAssertEqual(ConnectionIndicator.bubble(details, awayUntil: ["Workshop PC": until], now: start),
                       .init(title: "Workshop PC", lines: ["Away, in use now. Open until \(Away.time(until, now: start))."]))
        XCTAssertEqual(ConnectionIndicator.bubble(details, now: start).lines, ["Away, in use now."])
        XCTAssertEqual(TransferWay(.away).text, "Away")
        XCTAssertEqual(TransferPhase.transferring(TransferWay(.away)).text, "Away")
    }

    /// Two PCs are open from outside. Each one has its own time, and one whose time isn't known says none.
    func testB86TwoPCsOutsideEachWithItsOwnTime() {
        let first = start.addingTimeInterval(3600), second = start.addingTimeInterval(7200)
        let details = ConnectionIndicator.details([.away], active: [.away], panePeers: [(.away, "Workshop PC"), (.away, "Office PC"), (.away, "Old PC")])
        XCTAssertEqual(ConnectionIndicator.bubble(details, awayUntil: ["Office PC": second, "Workshop PC": first], now: start),
                       .init(title: "Connected", lines: ["Workshop PC: Away, in use now. Open until \(Away.time(first, now: start)).",
                                                         "Office PC: Away, in use now. Open until \(Away.time(second, now: start)).",
                                                         "Old PC: Away, in use now."]))
    }

    /// A folder with the same name is there on the PC. From outside the question offers Keep both, Skip and Stop, as for a file, and no Replace.
    func testB86AFolderWithTheSameNameOutside() {
        XCTAssertEqual(Transfer.questionWithoutReplace("Photos", .before87(.away)), ClashQuestion(name: "Photos", replaceUnavailable: AwayWords.onlyLooks))
        for link in [CompanionLink.usb, .wifi] { XCTAssertNil(Transfer.questionWithoutReplace("Photos", .before87(link)), "at home as before") }
    }

    func testB86NoSmallPicturesByThemselvesOnMobileData() {
        XCTAssertFalse(Away.loadsPictures(over: .away, costly: true))
        XCTAssertTrue(Away.loadsPictures(over: .away, costly: false), "a Wi-Fi elsewhere")
        XCTAssertTrue(Away.loadsPictures(over: .wifi, costly: true) && Away.loadsPictures(over: .usb, costly: true), "at home nothing changes")
    }

    func testB86ThePiecesOfAwayAreRememberedApart() {
        let memory = NXPieceMemory(), peer = String(repeating: "AB", count: 32)
        memory.keep(1 << 20, for: NXPieceMemory.key(peer: peer, link: .wifi, direction: "up"), now: 10)
        XCTAssertNil(memory.size(for: NXPieceMemory.key(peer: peer, link: .away, direction: "up"), now: 11))
    }

    // MARK: A copy that began at home

    func testB86WhenTheIPhoneHasLeftItsNetwork() {
        let home = WiFiStatus.place(wifi: true, gateways: ["192.0.2.1:0"]), cafe = WiFiStatus.place(wifi: true, gateways: ["198.51.100.1:0"])
        XCTAssertFalse(WiFiStatus.hasLeft(home, now: home, onWiFi: true))
        XCTAssertTrue(WiFiStatus.hasLeft(home, now: cafe, onWiFi: true), "another Wi-Fi")
        XCTAssertTrue(WiFiStatus.hasLeft(home, now: WiFiStatus.place(wifi: false, gateways: []), onWiFi: false), "mobile data")
        XCTAssertFalse(WiFiStatus.hasLeft(nil, now: cafe, onWiFi: true), "nobody knows where it began")
        XCTAssertEqual(WiFiStatus.place(wifi: true, gateways: ["b", "a"]), WiFiStatus.place(wifi: true, gateways: ["a", "b"]))
    }

    func testB86TheQuestionComesOnceForACopy() {
        let copy = AwayChoice(began: nil)
        XCTAssertFalse(copy.mayGoOn())
        XCTAssertTrue(copy.isAsking && copy.isWaiting)
        copy.isOver()
        XCTAssertFalse(copy.isWaiting, "at home again before anybody answered")
        XCTAssertFalse(copy.mayGoOn())
        XCTAssertTrue(copy.isAsking, "so it is asked the next time")
        copy.answer(goOn: false)
        XCTAssertTrue(copy.isWaiting && !copy.isAsking)
        copy.isOver()
        XCTAssertFalse(copy.mayGoOn())
        XCTAssertTrue(copy.isWaiting && !copy.isAsking, "it waits again, without another question")
        copy.answer(goOn: true)
        XCTAssertTrue(copy.mayGoOn())
        XCTAssertFalse(copy.isWaiting)
        copy.isOver()
        XCTAssertTrue(copy.mayGoOn(), "for the rest of this copy")
        XCTAssertFalse(copy.isWaiting)
    }

    private let peer = String(repeating: "AB", count: 32)
    private func facts(_ link: CompanionLink) -> CompanionRouteFacts {
        CompanionRouteFacts(link: link, supportsResumableSwitch: true, peerID: peer, rootID: String(repeating: "CD", count: 32), rootStamp: "RUN-1",
                            basePath: "/", pinnedCertSHA256: link == .usb ? nil : peer, trustedWithToken: link != .usb)
    }
    /// Times for tests: nothing waits longer than 0.2 seconds, except for a person.
    private func router() -> CompanionTransportRouter { CompanionTransportRouter(grace: 0.02, wait: 0.2, pause: 5_000_000, patience: 0.05) }
    private func outside(_ fake: FakeRoute, _ isOutside: @escaping @Sendable () -> Bool = { true }) -> CompanionRouteTarget {
        var target = fake.target
        target.canGoOutside = { _ in isOutside() }
        return target
    }
    private func fromHome() -> TransferMeter {
        let meter = TransferMeter()
        meter.away = AwayChoice(began: nil)
        return meter
    }
    private func wait(_ what: String, _ ok: @escaping () -> Bool) async throws {
        for _ in 0..<600 { if ok() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail(what)
    }

    /// Nothing goes from outside before somebody has said so, however long that takes. Then it goes on there.
    func testB86ACopyFromHomeWaitsForAYes() async throws {
        let fake = FakeRoute(facts(.wifi)), meter = fromHome(), router = router()
        fake.offer(.away, facts(.away))
        let target = outside(fake), going = Task { try await router.settle(target, meter: meter.cancellationOnly()) }
        try await wait("it asks") { meter.away?.isAsking == true }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(fake.adopted, [], "longer than the 60 seconds of the test's clock")
        XCTAssertTrue(meter.away?.isAsking == true)
        meter.away?.answer(goOn: true)
        try await going.value
        XCTAssertEqual(fake.adopted, [.away])
        XCTAssertFalse(meter.away?.isWaiting == true)
        // The next break outside asks nothing.
        try await router.settle(target, meter: meter)
        XCTAssertEqual(fake.adopted, [.away, .away])
    }

    /// "Wait for my Wi-Fi": it stands still until a way at home answers, and goes on by itself.
    func testB86WaitForMyWiFiGoesOnAtHomeByItself() async throws {
        let fake = FakeRoute(facts(.usb)), meter = fromHome(), router = router()
        fake.offer(.away, facts(.away))
        let target = outside(fake), going = Task { try await router.settle(target, meter: meter) }
        try await wait("it asks") { meter.away?.isAsking == true }
        meter.away?.answer(goOn: false)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(fake.adopted, [])
        XCTAssertTrue(meter.away?.isWaiting == true)
        fake.offer(.wifi, facts(.wifi))
        try await going.value
        XCTAssertEqual(fake.adopted, [.wifi])
        XCTAssertFalse(meter.away?.isWaiting == true)
    }

    /// Still at home, or a PC that can't be reached from outside: as before, 60 seconds and then the error.
    func testB86AtHomeNothingIsAsked() async throws {
        let fake = FakeRoute(facts(.wifi)), meter = fromHome()
        fake.offer(.away, facts(.away))
        do {
            try await router().settle(outside(fake) { false }, meter: meter)
            XCTFail("nothing answers")
        } catch { XCTAssertEqual(error.localizedDescription, CompanionTransportRouter.lostMessage) }
        XCTAssertEqual(meter.away?.state, .notAsked)
        XCTAssertEqual(fake.adopted, [])
        // Without a question of its own (a folder, a film) nothing goes outside either.
        do {
            try await router().settle(outside(fake), meter: nil)
            XCTFail("nothing answers")
        } catch { XCTAssertEqual(fake.adopted, []) }
    }

    /// Cancel works while it waits. A folder beside the copy doesn't wait for the answer, and home again ends the question.
    func testB86CancelAndAFolderBesideIt() async throws {
        let fake = FakeRoute(facts(.wifi)), meter = fromHome(), one = router()
        let target = outside(fake), going = Task { try await one.settle(target, meter: meter) }
        try await wait("it asks") { meter.away?.isAsking == true }
        do {
            try await one.settle(target, meter: nil)
            XCTFail("the folder waits along")
        } catch { XCTAssertEqual(error.localizedDescription, CompanionTransportRouter.lostMessage) }
        XCTAssertTrue(meter.away?.isAsking == true, "the copy still waits")
        meter.cancel()
        let result = await going.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }

        let left = Flag86(), second = fromHome(), other = FakeRoute(facts(.wifi))
        left.set(true)
        let back = outside(other) { left.value }, two = router(), waiting = Task { try await two.settle(back, meter: second) }
        try await wait("it asks") { second.away?.isAsking == true }
        // The time that it has waited for a person doesn't count: at home the PC has its 60 seconds again.
        try await Task.sleep(nanoseconds: 400_000_000)
        left.set(false)
        try await wait("in the Wi-Fi at home the question goes") { second.away?.isAsking == false }
        XCTAssertEqual(second.away?.state, .notAsked)
        other.offer(.wifi, facts(.wifi))
        try await waiting.value
        XCTAssertEqual(other.adopted, [.wifi])
    }

    /// The way broke for a folder first, and the copy came a moment later. It asks all the same, and it isn't the folder's error.
    func testB86ACopyThatComesLaterAsksToo() async throws {
        let fake = FakeRoute(facts(.wifi)), meter = fromHome(), router = router()
        fake.offer(.away, facts(.away))
        let target = outside(fake), folder = Task { try await router.settle(target, meter: nil) }
        try await Task.sleep(nanoseconds: 60_000_000)
        let going = Task { try await router.settle(target, meter: meter) }
        try await wait("it asks") { meter.away?.isAsking == true }
        let result = await folder.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0.localizedDescription, CompanionTransportRouter.lostMessage) }
        meter.away?.answer(goOn: true)
        try await going.value
        XCTAssertEqual(fake.adopted, [.away])
    }

    /// Two copies go the same way, so each one has to say yes.
    func testB86TwoCopiesEachAsk() async throws {
        let fake = FakeRoute(facts(.wifi)), a = fromHome(), b = fromHome(), router = router()
        fake.offer(.away, facts(.away))
        let target = outside(fake)
        let one = Task { try await router.settle(target, meter: a) }, two = Task { try await router.settle(target, meter: b) }
        try await wait("both ask") { a.away?.isAsking == true && b.away?.isAsking == true }
        a.away?.answer(goOn: true)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(fake.adopted, [])
        b.cancel()
        try await one.value
        XCTAssertEqual(fake.adopted, [.away], "the other one is cancelled")
        XCTAssertFalse(b.away?.isWaiting == true)
        _ = await two.result
    }

    /// "Wait for my Wi-Fi" goes on waiting when Away's time is over. Back at home it goes on, and "Go on now" is there only while it leads anywhere.
    func testB86WaitForMyWiFiGoesOnWaitingWhenTheTimeIsOver() async throws {
        let fake = FakeRoute(facts(.wifi)), meter = fromHome(), router = router(), isOpen = Flag86(), isHome = Flag86()
        isOpen.set()
        var target = outside(fake) { isOpen.value && !isHome.value }
        target.hasLeft = { _ in !isHome.value }
        let going = Task { [target] in try await router.settle(target, meter: meter) }
        try await wait("it asks") { meter.away?.isAsking == true }
        meter.away?.answer(goOn: false)
        XCTAssertTrue(meter.away?.canGoOn == true)
        isOpen.set(false)
        // Three times as long as the 60 seconds of the test's clock.
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(meter.away?.isWaiting == true)
        XCTAssertFalse(meter.away?.canGoOn == true)
        isOpen.set()
        try await wait("somebody has opened it again") { meter.away?.canGoOn == true }
        XCTAssertTrue(meter.away?.isWaiting == true && meter.away?.isAsking == false, "and it doesn't ask again")
        isHome.set()
        fake.offer(.wifi, facts(.wifi))
        try await going.value
        XCTAssertEqual(fake.adopted, [.wifi])
        // Nobody has chosen to wait: then it ends, as before.
        let other = fromHome()
        do {
            try await self.router().settle({ var one = FakeRoute(facts(.wifi)).target; one.hasLeft = { _ in true }; return one }(), meter: other)
            XCTFail("nothing answers")
        } catch { XCTAssertEqual(error.localizedDescription, CompanionTransportRouter.lostMessage) }
        // At home, and the PC is off: no waiting without an end.
        let atHome = fromHome()
        atHome.away?.answer(goOn: false)
        do { try await self.router().settle(FakeRoute(facts(.wifi)).target, meter: atHome); XCTFail("nothing answers") }
        catch { XCTAssertEqual(error.localizedDescription, CompanionTransportRouter.lostMessage) }
    }

    /// After 15 minutes behind, the way outside is looked for in the name of the copy that ran already, and never in that of a folder beside it.
    func testB86TheWayOutsideIsLookedForInTheNameOfTheCopy() async throws {
        final class Copy: Sendable {}
        let fake = FakeRoute(facts(.away)), meter = fromHome(), router = router(), copy = Copy(), film = Copy(), runs = ObjectIdentifier(copy)
        meter.away?.answer(goOn: true)
        fake.offer(.away, facts(.away))
        var target = fake.target
        let candidate = target.candidate
        target.lets = { $0 == runs }
        target.candidate = { AwayLock.user == runs ? await candidate($0) : nil }
        // A folder and a new film alone get no way.
        do { try await router.settle(target, meter: nil); XCTFail("a folder") } catch { XCTAssertEqual(error.localizedDescription, AwayWords.noAnswer) }
        do { try await AwayLock.$user.withValue(ObjectIdentifier(film)) { try await router.settle(target, meter: nil) }; XCTFail("a new film") }
        catch { XCTAssertEqual(error.localizedDescription, AwayWords.noAnswer) }
        XCTAssertEqual(fake.adopted, [])
        // The folder came first, and the copy waits beside it.
        let folder = Task { [target] in try await router.settle(target, meter: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        try await AwayLock.$user.withValue(runs) { try await router.settle(target, meter: meter) }
        XCTAssertEqual(fake.adopted, [.away])
        _ = await folder.result
    }

    /// Back at home a copy leaves Away by itself, for the cable first.
    func testB86FromAwayItGoesHomeByItself() async throws {
        let fake = FakeRoute(facts(.away)), one = router()
        await one.preferCable(fake.target)
        XCTAssertEqual(fake.link, .away, "nothing at home yet")
        fake.offer(.wifi, facts(.wifi))
        await one.preferCable(fake.target)
        XCTAssertEqual(fake.link, .wifi)
        fake.offer(.usb, facts(.usb))
        await one.preferCable(fake.target)
        XCTAssertEqual(fake.adopted, [.wifi, .usb])
        // In the Wi-Fi of another place only the cable is tried.
        let cafe = FakeRoute(facts(.away))
        cafe.offer(.wifi, facts(.wifi))
        var target = cafe.target
        target.mayBeHome = { false }
        await one.preferCable(target)
        XCTAssertEqual(cafe.adopted, [])
        cafe.offer(.usb, facts(.usb))
        await one.preferCable(target)
        XCTAssertEqual(cafe.adopted, [.usb])
        // Another PC at home isn't taken.
        let away = FakeRoute(facts(.away))
        var stranger = facts(.wifi)
        stranger.rootID = String(repeating: "EF", count: 32)
        away.offer(.wifi, stranger)
        await one.preferCable(away.target)
        XCTAssertEqual(away.adopted, [])
        XCTAssertEqual(away.dropped, [.wifi])
    }

    /// An open folder that nothing uses goes home too, when the Wi-Fi there is back.
    func testB86AnOpenFolderGoesHomeByItself() async throws {
        let fake = FakeRoute(facts(.away)), busy = FakeRoute(facts(.away))
        for one in [fake, busy] { one.offer(.wifi, facts(.wifi)) }
        func item(_ one: FakeRoute, isBusy: Bool) -> CompanionTransportRouter.RouteSyncItem {
            .init(router: router(), peerID: peer, isBusy: { isBusy }, activeLink: { one.link }, makeTarget: { one.target })
        }
        await CompanionTransportRouter.syncTargets([item(fake, isBusy: false), item(busy, isBusy: true)], cableReady: false, cablePeerID: nil)
        XCTAssertEqual(fake.adopted, [.wifi])
        XCTAssertEqual(busy.adopted, [], "a copy goes home between two pieces")
    }

    /// Mobile data after a Wi-Fi elsewhere: the way outside is made anew, without a question, and the missing pieces follow.
    func testB86AnotherNetworkOutsideIsAShortBreak() async throws {
        let fake = FakeRoute(facts(.away)), meter = fromHome()
        meter.away?.answer(goOn: true)
        var target = fake.target
        target.mayBeHome = { false }
        let going = Task { [target] in try await router().settle(target, meter: meter) }
        try await Task.sleep(nanoseconds: 60_000_000)
        fake.offer(.away, facts(.away))
        try await going.value
        XCTAssertEqual(fake.adopted, [.away])
        XCTAssertFalse(meter.away?.isWaiting == true)
        // Nothing answers any more: the words are about outside, not about the cable.
        do { try await router().settle(FakeRoute(facts(.away)).target, meter: meter); XCTFail("nothing answers") }
        catch { XCTAssertEqual(error.localizedDescription, AwayWords.noAnswer) }
        // Another run of NewExplorer Companion doesn't carry it on.
        let other = FakeRoute(facts(.away))
        var restarted = facts(.away)
        restarted.rootStamp = "RUN-2"
        other.offer(.away, restarted)
        do { try await router().settle(other.target, meter: meter); XCTFail("another run") }
        catch { XCTAssertEqual(error.localizedDescription, WebDAVSession.restartStoppedCopyMessage) }
        XCTAssertEqual(other.adopted, [])
    }

    func testB86TheWordsOfTheQuestion() {
        XCTAssertEqual(AwayWords.question(left: "640 MB"), "You left home, so the copy waits. 640 MB are still to copy. This may use mobile data.")
        XCTAssertEqual(AwayWords.question(left: nil), "You left home, so the copy waits. This may use mobile data.")
        XCTAssertEqual(AwayWords.paused(finished: 4, of: 12, name: "x"), "Paused · 4 of 12 finished")
        XCTAssertEqual(AwayWords.paused(finished: 0, of: 1, name: "Film.mov"), "Paused · Film.mov")
    }
}

private final class NoKeys: TrustKeyStoring {
    func set(_ secret: String, account: String) -> Bool { true }
    func get(account: String) -> String? { nil }
    func remove(account: String) {}
}

private final class Flag86: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var value: Bool { lock.withLock { on } }
    func set(_ new: Bool = true) { lock.withLock { on = new } }
}
