import XCTest
@testable import Newexplorer

/// Build 86, the last round: every case of Connect and of "Send report to PC", each in one table.
@MainActor
final class Build86LastRoundTests: XCTestCase {
    private let pc = String(repeating: "AB", count: 32), other = String(repeating: "CD", count: 32)

    // MARK: - Connect

    /// A made-up home. Nothing in it goes by the clock but the time that a link gets, so a slow Mac changes no result.
    private final class Home {
        /// `late`: it is plugged in while the Wi-Fi is asked. `later`: after the PC has answered there. `silent`: nothing answers over it.
        /// `lateSilent`: plugged in while the Wi-Fi is asked, and nothing answers. `another`: it goes to another PC.
        enum Cable: String { case ready, late, later, silent, lateSilent, none, another }
        /// `late`: the PC answers, and the link comes a moment later. `noLink`: it never comes. `busy`: with another PC's copy.
        enum WiFi: String { case ready, late, silent, noLink, busy, none }
        enum Outside: String { case ready, late, silent, none }

        static let noToken = "The PC didn't accept this iPhone's saved token. Add the PC again in NewExplorer."
        static let busyPC = "Living-room PC"
        let pc: String, other: String
        let cable: Cable, wifi: WiFi, away: Outside
        let chosen = ChosenWay()
        var tried: [String] = [], isPluggedIn: Bool, looks = 0, copyRuns = true, unanswered = false, over: CompanionLink?
        private(set) var ways: WaySwitch!

        @MainActor init(_ pc: String, _ other: String, cable: Cable, wifi: WiFi, away: Outside) {
            self.pc = pc
            self.other = other
            self.cable = cable
            self.wifi = wifi
            self.away = away
            isPluggedIn = [.ready, .silent, .another].contains(cable)
            ways = WaySwitch(chosen: chosen, showsNo: 60, looksAgain: 0.02, isOnWiFi: { wifi != .none },
                             reach: { [unowned self] in await reach($0) }, ready: { [unowned self] in await ready($0, begins: $1) })
        }
        /// Of this PC only, as the app asks for it.
        var hasCable: Bool { isPluggedIn && BestWay.isCable(to: cable == .another ? other : pc, of: pc) }
        private var cableAnswers: Bool { ![.silent, .lateSilent].contains(cable) }

        @MainActor private func reach(_ one: WaySwitch.Try) async -> Bool {
            tried.append(one.link == .usb ? "cable" : "Wi-Fi")
            if one.link == .usb { return cableAnswers }
            // Off Wi-Fi there is nothing to ask, so nothing comes meanwhile.
            if wifi == .none { return false }
            await Task.yield()
            if [.late, .lateSilent].contains(cable) { isPluggedIn = true }
            return wifi != .silent
        }
        @MainActor private func ready(_ one: WaySwitch.Try, begins: Bool) async -> WaySwitch.Ready {
            let end = one.link == .usb ? .yes(.usb) : await link(one)
            if case let .yes(link) = end { over = link }
            return end
        }
        @MainActor private func link(_ one: WaySwitch.Try) async -> WaySwitch.Ready {
            await BestWay.getsReady(one, within: wifi == .noLink ? 0.25 : 20, hasCable: { hasCable }, cableAnswers: { cableAnswers }, isLinked: {
                looks += 1
                if cable == .later, looks > 1 { isPluggedIn = true }
                return wifi == .ready || wifi == .late && looks > 3 || wifi == .busy && !copyRuns
            }, waits: { wifi == .busy && copyRuns ? LinkTurn.words(busy: Self.busyPC) : nil }, no: { wifi == .noLink ? Self.noToken : nil })
        }
        @MainActor private func goOutside() async -> BestWay.AwayEnd {
            tried.append("Away")
            if away == .late { try? await Task.sleep(nanoseconds: 50_000_000) }
            unanswered = away == .silent
            return unanswered ? .no(AwayWords.noAnswer) : .open
        }
        @MainActor func connect() async {
            let ways: WaySwitch = self.ways, isSetUp = away != .none
            let outside: @MainActor () async -> BestWay.AwayEnd = { await self.goOutside() }
            await BestWay.connect(to: pc, with: ways, cable: { self.hasCable }, onWiFi: { self.wifi != WiFi.none }, away: isSetUp ? outside : nil)
        }

        /// What stands under Connect, as the page asks for it.
        @MainActor func words() -> String {
            var record = PCTrustRecord(fingerprint: pc, name: "Fixture PC", pairingID: "one", state: .trusted)
            if away != .none {
                record.away = PCAway(["allowed": true])
                record.away?.until = Away.always
                record.away?.unanswered = unanswered ? Date() : nil
                record.awayKey = AwayKey(number: "one", certificate: Data([1]), at: Date())
            }
            let server = SavedWebDAVServer(urlString: "https://192.168.1.50:8443", authKind: .token, username: "", pinnedCertSHA256: pc, isCompanion: true)
            var row = PCRow(server: server, fingerprint: pc, title: "Fixture PC", record: record)
            row.waits = wifi == .busy && copyRuns && tried.contains("Wi-Fi")
            let (words, isRed) = row.underConnect(isOpening: false, ways: ways, problem: nil, busy: Self.busyPC, onWiFi: wifi != .none)
            if words == LinkTurn.words(busy: Self.busyPC) { return isRed ? "red" : "waits" }
            let names = ["A": WaySwitch.cableSaysNothing, "B": WaySwitch.notFound(onWiFi: true), "C": WaySwitch.notFound(onWiFi: false), "D": Self.noToken, "E": AwayWords.noAnswer]
            return (isRed ? "no, " : "grey, ") + (names.first { $0.value == words }?.key ?? words)
        }

        /// One cell of the table: connected over which way, with the sign for success, or the words.
        @MainActor func cell() async -> String {
            await connect()
            XCTAssertNil(ways.trying)
            if ways.switched > 0 {
                XCTAssertEqual([ways.switched, ways.failures], [1, 0])
                return await used()
            }
            if tried.last == "Away", !unanswered {
                XCTAssertEqual(ways.failures, 0)
                XCTAssertNil(ways.words(for: pc), "nothing of the tries at home stays under a PC that is open")
                return "Away"
            }
            let said = words()
            guard said == "waits" else {
                XCTAssertEqual(ways.failures, away == .none ? 1 : 0, "one no for one tap. Away has its own words")
                return said
            }
            // No sign for success yet. It comes when this PC is connected: after the copy, or over the cable.
            XCTAssertEqual([ways.switched, ways.failures], [0, 0])
            XCTAssertFalse(tried.contains("Away"))
            if cable != .later { copyRuns = false }
            for _ in 0..<500 where ways.switched == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertEqual([ways.switched, ways.failures], [1, 0])
            XCTAssertNil(ways.words(for: pc))
            return "waits, then " + (await used())
        }

        /// The way that has answered first, and then the one that the app really uses: the open folders go by the app's own router, and the page of
        /// the PC by its row. Nobody has chosen Wi-Fi by hand, so a cable that answers comes first.
        @MainActor private func used() async -> String {
            guard let first = over else { return "nothing" }
            XCTAssertFalse(chosen.wantsWiFi(pc))
            func facts(_ link: CompanionLink) -> CompanionRouteFacts {
                CompanionRouteFacts(link: link, supportsResumableSwitch: true, peerID: pc, rootID: other, rootStamp: "RUN-1", basePath: "/", pinnedCertSHA256: link == .wifi ? pc : nil, trustedWithToken: link == .wifi)
            }
            let folder = FakeRoute(facts(first))
            if hasCable, cableAnswers { folder.offer(.usb, facts(.usb)) }
            var target = folder.target
            target.wantsWiFi = { [chosen, pc] in chosen.wantsWiFi(pc) }
            await CompanionTransportRouter().preferCable(target)
            var row = PCRow(server: nil, fingerprint: pc, title: "Fixture PC", cable: hasCable && cableAnswers, wifi: first == .wifi)
            row.wantsWiFi = chosen.wantsWiFi(pc)
            XCTAssertEqual(row.inUse, folder.link, "the page says the same")
            func name(_ link: CompanionLink) -> String { link == .usb ? "cable" : "Wi-Fi" }
            return name(first) + (folder.link == first ? "" : ", then " + name(folder.link))
        }
    }

    /// Cable, Wi-Fi, what was tried at home, and then the result: where Away answers at once, answers late, doesn't answer, isn't set up.
    /// "cable" and "Wi-Fi": connected over it, with the sign for success, and nobody was asked for Face ID. "Away": its folders are open.
    /// "Wi-Fi, then cable": Wi-Fi has answered first, and the app uses the cable, because it is there too. One that doesn't answer isn't used.
    /// A: The cable didn’t answer. B: Not found on the cable or in this Wi-Fi. C: This iPhone isn’t on Wi-Fi. D: why the link gave up.
    /// E: Your PC doesn’t answer over Away.
    private static let connect = """
        ready      | ready  | cable             | cable | cable | cable | cable
        ready      | late   | cable             | cable | cable | cable | cable
        ready      | silent | cable             | cable | cable | cable | cable
        ready      | noLink | cable             | cable | cable | cable | cable
        ready      | busy   | cable             | cable | cable | cable | cable
        ready      | none   | cable             | cable | cable | cable | cable
        late       | ready  | Wi-Fi             | Wi-Fi, then cable | Wi-Fi, then cable | Wi-Fi, then cable | Wi-Fi, then cable
        late       | late   | Wi-Fi             | cable | cable | cable | cable
        late       | silent | Wi-Fi cable       | cable | cable | cable | cable
        late       | noLink | Wi-Fi             | cable | cable | cable | cable
        late       | busy   | Wi-Fi             | cable | cable | cable | cable
        late       | none   |                   | Away | Away | no, E | no, C
        later      | ready  | Wi-Fi             | Wi-Fi | Wi-Fi | Wi-Fi | Wi-Fi
        later      | late   | Wi-Fi             | cable | cable | cable | cable
        later      | silent | Wi-Fi             | Away | Away | no, E | no, B
        later      | noLink | Wi-Fi             | cable | cable | cable | cable
        later      | busy   | Wi-Fi             | waits, then cable | waits, then cable | waits, then cable | waits, then cable
        later      | none   |                   | Away | Away | no, E | no, C
        silent     | ready  | cable Wi-Fi       | Wi-Fi | Wi-Fi | Wi-Fi | Wi-Fi
        silent     | late   | cable Wi-Fi       | Wi-Fi | Wi-Fi | Wi-Fi | Wi-Fi
        silent     | silent | cable Wi-Fi cable | Away | Away | no, E | no, B
        silent     | noLink | cable Wi-Fi cable | Away | Away | no, E | no, D
        silent     | busy   | cable Wi-Fi       | waits, then Wi-Fi | waits, then Wi-Fi | waits, then Wi-Fi | waits, then Wi-Fi
        silent     | none   | cable             | Away | Away | no, E | no, A
        lateSilent | ready  | Wi-Fi             | Wi-Fi | Wi-Fi | Wi-Fi | Wi-Fi
        lateSilent | late   | Wi-Fi             | Wi-Fi | Wi-Fi | Wi-Fi | Wi-Fi
        lateSilent | silent | Wi-Fi cable       | Away | Away | no, E | no, B
        lateSilent | noLink | Wi-Fi cable       | Away | Away | no, E | no, A
        lateSilent | busy   | Wi-Fi             | waits, then Wi-Fi | waits, then Wi-Fi | waits, then Wi-Fi | waits, then Wi-Fi
        lateSilent | none   |                   | Away | Away | no, E | no, C
        none       | ready  | Wi-Fi             | Wi-Fi | Wi-Fi | Wi-Fi | Wi-Fi
        none       | late   | Wi-Fi             | Wi-Fi | Wi-Fi | Wi-Fi | Wi-Fi
        none       | silent | Wi-Fi             | Away | Away | no, E | no, B
        none       | noLink | Wi-Fi             | Away | Away | no, E | no, D
        none       | busy   | Wi-Fi             | waits, then Wi-Fi | waits, then Wi-Fi | waits, then Wi-Fi | waits, then Wi-Fi
        none       | none   |                   | Away | Away | no, E | no, C
        """

    func testB86TheTableOfConnect() async throws {
        let lines = Self.connect.split(separator: "\n").map { $0.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) } }
        XCTAssertEqual(lines.count, 36)
        XCTAssertEqual(Set(lines.map { $0[0] + $0[1] }).count, 36, "each case once")
        var homes: [(home: Home, line: [String], result: String)] = []
        for line in lines {
            for (away, result) in zip([Home.Outside.ready, .late, .silent, .none], line[3...]) {
                homes.append((Home(pc, other, cable: try XCTUnwrap(.init(rawValue: line[0])), wifi: try XCTUnwrap(.init(rawValue: line[1])), away: away), line, result))
                // A cable to another PC is no cable.
                if line[0] == "none" { homes.append((Home(pc, other, cable: .another, wifi: try XCTUnwrap(.init(rawValue: line[1])), away: away), line, result)) }
            }
        }
        // All at the same time, because some of them wait for a link.
        let cells = homes.map { one in Task { await one.home.cell() } }
        for (one, cell) in zip(homes, cells) {
            let got = await cell.value, name = "cable \(one.home.cable), Wi-Fi \(one.home.wifi), Away \(one.home.away)"
            XCTAssertEqual(got, one.result, name)
            // Off Wi-Fi and without anything else one look is made, only to say why.
            let tried = one.home.tried.filter { $0 != "Away" && !(one.home.wifi == .none && $0 == "Wi-Fi") }.joined(separator: " ")
            XCTAssertEqual(tried, one.line[2], name)
            XCTAssertEqual(one.home.tried.filter { $0 == "Away" }.count, ["Away", "no, E"].contains(one.result) ? 1 : 0, name)
        }
    }

    /// A no to Face ID has words of its own, and they stand there: the test below. Here Away was called off, as when another try is running. Then it
    /// hasn't failed, and the words are those of the last way that has.
    func testB86TheWordsAreThoseOfTheLastWayThatFailed() async {
        let why = Home.noToken
        func press(_ end: BestWay.AwayEnd?, cable: Bool = false) async -> WaySwitch {
            var comes = false
            let ways = WaySwitch(chosen: ChosenWay(), showsNo: 0.05, isOnWiFi: { true }, reach: { one in
                if one.link == .wifi { comes = cable }
                return one.link == .wifi
            }, ready: { _, _ in .no(why) })
            let outside: @MainActor () async -> BestWay.AwayEnd = { end ?? .stopped }
            await BestWay.connect(to: pc, with: ways, cable: { comes }, onWiFi: { true }, away: end == nil ? nil : outside)
            return ways
        }
        let noAnswer = await press(.no(AwayWords.noAnswer)), opened = await press(.open), stopped = await press(.stopped), home = await press(nil)
        XCTAssertNil(noAnswer.words(for: pc), "the page shows the words of Away at once, and not a minute later")
        XCTAssertNil(opened.words(for: pc))
        XCTAssertEqual(stopped.words(for: pc)?.0, why)
        XCTAssertEqual(home.words(for: pc)?.0, why)
        // The cable comes after the Wi-Fi and says nothing. Its words stay also when the red ones have gone from the sign.
        let cable = await press(nil, cable: true)
        XCTAssertEqual(cable.no?.words, WaySwitch.cableSaysNothing)
        for _ in 0..<300 where cable.no != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(cable.no)
        XCTAssertEqual(cable.words(for: pc)?.0, WaySwitch.cableSaysNothing)
        // A way in that the PC refuses has its own words, and they come before everything else.
        let row = PCRow(server: nil, fingerprint: pc, title: "Fixture PC")
        let (words, isRed) = row.underConnect(isOpening: false, ways: cable, problem: AwayProblem(pc: pc, words: "Away says why."), busy: nil, onWiFi: true)
        XCTAssertEqual(words, "Away says why.")
        XCTAssertTrue(isRed)
        // It waits for the copy of another PC, also when the last tap here was on something else.
        var waits = row
        waits.waits = true
        XCTAssertEqual(waits.underConnect(isOpening: false, ways: home, problem: nil, busy: "Living-room PC", onWiFi: true).0, LinkTurn.words(busy: "Living-room PC"))
    }

    /// Wi-Fi fails, and then somebody says no to Face ID. This is the app's own way through it: what to do about it stands under Connect, also when the
    /// PC has answered at home before.
    func testB86ANoToFaceIDSaysWhatHelps() async {
        for (answer, words) in [(AwayLock.Answer.no, AwayWords.locked), (.noCode, AwayWords.noCode)] {
            for found in [false, true] {
                let server = SavedWebDAVServer(urlString: "https://192.168.1.50:8443", authKind: .token, username: "", pinnedCertSHA256: pc, isCompanion: true)
                let row = PCRow(server: server, fingerprint: pc, title: "Fixture PC")
                let outside = AwayOpening(lock: AwayLock(ask: { answer }))
                let ways = WaySwitch(chosen: ChosenWay(), showsNo: 60, isOnWiFi: { true }, reach: { _ in found }, ready: { _, _ in .no("The link gave up.") })
                var end: BestWay.AwayEnd?
                await BestWay.connect(to: pc, with: ways, cable: { false }, onWiFi: { true }, away: { end = await outside.open(row); return end ?? .stopped })
                XCTAssertEqual(end, .no(words))
                XCTAssertNil(outside.opening)
                let (said, isRed) = row.underConnect(isOpening: false, ways: ways, problem: outside.problem, busy: nil, onWiFi: true)
                XCTAssertEqual(said, words)
                XCTAssertTrue(isRed)
                XCTAssertNil(ways.words(for: pc), "nothing of the Wi-Fi")
                XCTAssertEqual(ways.failures, 0)
            }
        }
    }

    // MARK: - Switch

    /// To which way, when the other one goes, and what the new one does. Then the words, the way that the app really uses, and whether Wi-Fi stays
    /// chosen when a cable comes afterwards. "waits": the link is busy with another PC's copy first.
    /// W: Wi-Fi didn’t answer. The cable stays in use. Copies go on. R: the same, and the link has said why. C: The cable didn’t answer. Wi-Fi
    /// stays in use. Copies go on. X: not connected any more, the cable is out, and Wi-Fi didn’t answer. Y: the same, and the link has said why.
    /// Z: not connected any more, Wi-Fi is gone, and the cable didn’t answer.
    private static let switches = """
        Wi-Fi | stays            | works        | - | Wi-Fi   | chosen
        Wi-Fi | stays            | silent       | W | cable   | -
        Wi-Fi | stays            | noLink       | R | cable   | -
        Wi-Fi | stays            | waits        | - | Wi-Fi   | chosen
        Wi-Fi | stays            | waits, no    | R | cable   | -
        Wi-Fi | while it asks    | works        | - | Wi-Fi   | -
        Wi-Fi | while it asks    | silent       | X | nothing | -
        Wi-Fi | while it asks    | noLink       | Y | nothing | -
        Wi-Fi | while it asks    | waits        | - | Wi-Fi   | -
        Wi-Fi | while it asks    | waits, no    | Y | nothing | -
        Wi-Fi | after the answer | works        | - | Wi-Fi   | -
        Wi-Fi | after the answer | noLink       | Y | nothing | -
        Wi-Fi | after the answer | waits        | - | Wi-Fi   | -
        Wi-Fi | after the answer | waits, no    | Y | nothing | -
        Wi-Fi | while it waits   | waits        | - | Wi-Fi   | -
        Wi-Fi | while it waits   | waits, no    | Y | nothing | -
        Wi-Fi | and comes back   | works        | - | cable   | -
        Wi-Fi | and comes back   | silent       | W | cable   | -
        Wi-Fi | and comes back   | noLink       | R | cable   | -
        Wi-Fi | and comes back   | waits        | - | cable   | -
        Wi-Fi | after the no     | silent       | X | nothing | -
        Wi-Fi | after the no     | noLink       | Y | nothing | -
        cable | stays            | works        | - | cable   | -
        cable | stays            | silent       | C | Wi-Fi   | chosen
        cable | while it asks    | works        | - | cable   | -
        cable | while it asks    | silent       | Z | nothing | -
        cable | and comes back   | silent       | C | Wi-Fi   | chosen
        cable | after the no     | silent       | Z | nothing | -
        """

    func testB86TheTableOfASwitch() async {
        let why = "The link gave up.", over = "Your PC isn’t connected any more. "
        let names = ["-": nil, "W": "Wi-Fi didn’t answer. The cable stays in use. Copies go on.", "R": "Wi-Fi didn’t get ready. \(why) The cable stays in use. Copies go on.",
                     "C": "The cable didn’t answer. Wi-Fi stays in use. Copies go on.", "X": over + "The cable is out, and Wi-Fi didn’t answer.",
                     "Y": over + "The cable is out. \(why)", "Z": over + "Wi-Fi is gone, and the cable didn’t answer."] as [String: String?]
        let lines = Self.switches.split(separator: "\n").map { $0.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) } }
        XCTAssertEqual(Set(lines.map { $0[0] + $0[1] + $0[2] }).count, 28, "each case once")
        for line in lines {
            let name = line[0...2].joined(separator: ", "), new: CompanionLink = line[0] == "Wi-Fi" ? .wifi : .usb, old: CompanionLink = new == .wifi ? .usb : .wifi
            let chosen = ChosenWay()
            // Of another PC, which uses the Wi-Fi link: its choice is its own matter.
            var here: Set<CompanionLink> = [old], copyRuns = line[2].hasPrefix("waits")
            if new == .usb { chosen.choose(.wifi, for: pc) }
            var ways: WaySwitch!
            /// As the app hears it.
            func goes() {
                here.remove(old)
                if old == .usb { chosen.cableIsOut() }
                ways.look()
            }
            func comes() { here.insert(old); ways.look() }
            func promises() -> Bool { [ways.trying, ways.no?.of, ways.waiting?.of].contains { $0?.otherStays == true } || ways.words(for: pc)?.0.contains("stays in use") == true }
            ways = WaySwitch(chosen: chosen, showsNo: 60, looksAgain: 0.01, isOnWiFi: { true }, isThere: { [pc] in $0 == pc && here.contains($1) }, reach: { _ in
                await Task.yield()
                if line[1] == "while it asks" || line[1] == "and comes back" {
                    XCTAssertTrue(promises(), name)
                    goes()
                    XCTAssertFalse(promises(), name)
                    XCTAssertEqual(ways.words(for: self.pc)?.0, WaySwitch.tryingWords(.init(pc: self.pc, link: new)), name)
                }
                if line[1] == "and comes back" { comes() }
                return line[2] != "silent"
            }, ready: { one, begins in
                if begins, line[1] == "after the answer" { goes() }
                if copyRuns { return .waits(LinkTurn.words(busy: "Living-room PC", cableStays: one.otherStays)) }
                if line[2] == "noLink" || line[2] == "waits, no" { return .no(why) }
                here.insert(new)
                return .yes(new)
            })
            let works = await ways.choose(.init(pc: pc, link: new, otherStays: true))
            if copyRuns {
                XCTAssertFalse(works, name)
                if line[1] == "while it waits" {
                    XCTAssertTrue(promises(), name)
                    goes()
                }
                for _ in 0..<300 where ways.words(for: pc)?.0.contains("stays in use") != here.contains(old) { try? await Task.sleep(nanoseconds: 5_000_000) }
                XCTAssertEqual(promises(), here.contains(old), name)
                copyRuns = false
                for _ in 0..<500 where ways.waiting != nil { try? await Task.sleep(nanoseconds: 5_000_000) }
            } else { XCTAssertEqual(works, line[2] == "works", name) }
            if line[1] == "after the no" {
                XCTAssertTrue(promises(), name)
                goes()
            }
            XCTAssertEqual(ways.no?.words, names[line[3]] ?? "?", name)
            XCTAssertEqual([ways.switched, ways.failures], line[3] == "-" ? [1, 0] : [0, 1], name)
            XCTAssertNil(ways.trying, name)
            // The sign says the same as the page.
            if let no = ways.no {
                let bubble = ConnectionIndicator.bubble([], no: no)
                XCTAssertEqual(bubble.lines.joined().contains("stays in use"), here.contains(old), name)
                XCTAssertEqual(bubble.title.contains("any more"), !here.contains(old), name)
            }
            func row() -> PCRow { PCRow(server: nil, fingerprint: pc, title: "Fixture PC", cable: here.contains(.usb), wifi: here.contains(.wifi), wantsWiFi: chosen.wantsWiFi(pc)) }
            XCTAssertEqual(row().inUse.map { $0 == .usb ? "cable" : "Wi-Fi" } ?? "nothing", line[4], name)
            // The next cable comes in.
            here.insert(.usb)
            if here.contains(.wifi) { XCTAssertEqual(row().inUse, line[5] == "chosen" ? .wifi : .usb, name) }
            XCTAssertEqual(chosen.wantsWiFi(pc), line[5] == "chosen", name)
            // It is connected again: then no red words stay, and nothing promises the old way.
            if line[4] == "nothing" {
                ways.isHere(pc)
                XCTAssertNil(ways.words(for: pc), name)
            }
        }
    }

    /// The cable goes and comes back while the Switch waits for another PC's copy. It counts first again, so nobody waits any more.
    func testB86TheCableThatComesBackEndsTheWait() async {
        var isIn = true
        let chosen = ChosenWay()
        let ways = WaySwitch(chosen: chosen, showsNo: 60, looksAgain: 0.01, isOnWiFi: { true }, isThere: { _, link in link == .wifi || isIn }, reach: { _ in true },
                             ready: { _, _ in .waits("waits") })
        await ways.choose(.init(pc: pc, link: .wifi, otherStays: true))
        XCTAssertNotNil(ways.waiting)
        isIn = false
        chosen.cableIsOut()
        ways.look()
        XCTAssertEqual(ways.waiting?.of.otherWent, true)
        isIn = true
        ways.look()
        XCTAssertNil(ways.waiting)
        XCTAssertNil(ways.words(for: pc))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual([ways.switched, ways.failures], [0, 0])
        XCTAssertFalse(chosen.wantsWiFi(pc))
    }

    /// The link goes on with the copy of the other PC. Until it comes here nothing says "connected", also when this PC waits beside its own cable.
    func testB86SuccessComesWhenTheOtherCopyHasEnded() async {
        for beside in [false, true] {
            var now: WaySwitch.Ready? = .waits("waits")
            var begun: [Bool] = []
            let chosen = ChosenWay()
            let ways = WaySwitch(chosen: chosen, showsNo: 60, looksAgain: 0.02, isOnWiFi: { true }, reach: { _ in true }, ready: { begun.append($1); return now })
            let works = await ways.choose(.init(pc: pc, link: .wifi, otherStays: beside))
            XCTAssertFalse(works)
            XCTAssertEqual([ways.switched, ways.failures], [0, 0])
            XCTAssertEqual(ways.words(for: pc)?.0, "waits")
            XCTAssertEqual(ways.words(for: pc)?.isRed, false)
            XCTAssertNil(ways.words(for: other))
            XCTAssertFalse(chosen.wantsWiFi(pc))
            XCTAssertEqual(ConnectionIndicator.bubble([], waiting: ways.waiting).lines.last == "waits", false, "nothing is connected, so the sign says that")
            now = .yes(.wifi)
            for _ in 0..<500 where ways.switched == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertEqual([ways.switched, ways.failures], [1, 0])
            XCTAssertNil(ways.words(for: pc))
            XCTAssertEqual(chosen.wantsWiFi(pc), beside, "a choice only beside the cable")
            XCTAssertEqual(begun.first, true)
            XCTAssertEqual(Set(begun.dropFirst()), [false], "after the first time it only looks")
        }
        // The link gives up after the copy: then that is said. Or nobody wants it there any more: then nothing is.
        for (then, words) in [(WaySwitch.Ready.no("gave up"), "gave up"), (nil, nil)] as [(WaySwitch.Ready?, String?)] {
            var now: WaySwitch.Ready? = .waits("waits")
            let ways = WaySwitch(chosen: ChosenWay(), showsNo: 60, looksAgain: 0.02, isOnWiFi: { true }, reach: { _ in true }, ready: { _, _ in now })
            await BestWay.connect(to: pc, with: ways, cable: { false }, onWiFi: { true }, away: nil)
            now = then
            for _ in 0..<500 where ways.waiting != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertEqual(ways.words(for: pc)?.0, words)
            XCTAssertEqual([ways.switched, ways.failures], [0, words == nil ? 0 : 1])
        }
        // The page sees it first that the PC is here. Another try ends the wait.
        let ways = WaySwitch(chosen: ChosenWay(), showsNo: 60, looksAgain: 60, isOnWiFi: { true }, reach: { $0.pc == self.pc }, ready: { _, _ in .waits("waits") })
        await ways.choose(.init(pc: pc, link: .wifi))
        ways.isHere(other)
        XCTAssertEqual(ways.switched, 0)
        ways.isHere(pc)
        ways.isHere(pc)
        XCTAssertEqual(ways.switched, 1)
        await ways.choose(.init(pc: pc, link: .wifi))
        await ways.choose(.init(pc: other, link: .wifi))
        XCTAssertNil(ways.waiting)
        XCTAssertEqual(ways.failures, 1)
        XCTAssertNotNil(ways.no)
        ways.isHere(other)
        XCTAssertNil(ways.no, "it is connected now, so the red words go")
    }

    func testB86OnlyTheCableToThisPCCounts() {
        XCTAssertTrue(BestWay.isCable(to: pc, of: pc))
        XCTAssertTrue(BestWay.isCable(to: pc.lowercased(), of: pc))
        XCTAssertFalse(BestWay.isCable(to: other, of: pc))
        XCTAssertFalse(BestWay.isCable(to: nil, of: pc))
        XCTAssertFalse(BestWay.isCable(to: nil, of: nil))
        // With the cable in use, "Switch" to Wi-Fi isn't done because the cable is there.
        XCTAssertFalse(WaySwitch.Try(pc: pc, link: .wifi, otherStays: true).takesCable)
        XCTAssertEqual(LinkTurn.words(busy: "Living-room PC", cableStays: true),
                       "Living-room PC is copying to or from this iPhone, and the Wi-Fi link goes to one PC at a time. The cable stays in use until that copy has ended.")
    }

    // MARK: - Send report to PC

    /// A PC that takes reports. It writes down what has come.
    private final class Takes {
        /// What it does with the next one: saves it and answers, when nothing stands here.
        enum Next { case saves, losesTheAnswer, isNotThere, says(NXSendReport.Outcome), appCloses(saved: Bool) }
        let pc: String, knowsAgain: Bool
        var saved: [String] = [], screens: [Int] = [], does: [Next] = [], isHere = true
        /// The app is closed in the middle of it.
        var closes: @MainActor () -> Void = {}
        /// While a report is on its way.
        var during: (@MainActor () -> Void)?
        init(_ pc: String, knowsAgain: Bool = true) { self.pc = pc; self.knowsAgain = knowsAgain }

        private func save(_ number: String, _ body: Data) {
            guard !knowsAgain || !saved.contains(number) else { return }
            saved.append(number)
            screens.append(Int(String(decoding: body, as: UTF8.self)) ?? -1)
        }
        @MainActor var target: NXReportTarget {
            NXReportTarget(supportsReport: true, fromPane: false, pc: pc, knowsAgain: knowsAgain, send: { [self] body, number in
                during?()
                switch does.isEmpty ? nil : does.removeFirst() {
                case .isNotThere?: throw URLError(.cannotConnectToHost)
                case let .says(no)?: return no
                case .losesTheAnswer?: save(number, body); throw URLError(.networkConnectionLost)
                case let .appCloses(saves)?:
                    if saves { save(number, body) }
                    closes()
                    throw CancellationError()
                case nil, .saves?: save(number, body); return .sent
                }
            })
        }
    }
    private func screen(_ copies: Int) -> NXReportScreen { NXReportScreen(panes: [], routes: [], copies: copies) }
    private func report(_ copies: Int, pc: String? = nil, why: NXSendReport.Outcome? = nil) -> NXSendReport.Kept { .init(screen: screen(copies), pc: pc, why: why) }
    private func store(_ kept: [NXSendReport.Kept] = []) -> UserDefaults {
        let name = "B86-last-" + UUID().uuidString, defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        NXSendReport.keep(kept, defaults)
        return defaults
    }
    /// The app, after a start. The body holds the number of copies on the screen, so that the PC sees which tap it is.
    private func app(_ defaults: UserDefaults, _ pcs: [Takes], now copies: Int = 0) -> NXReportSender {
        let one = NXReportSender(defaults: defaults)
        one.pause = 1_000_000
        one.hasTrustedPC = { _ in true }
        one.screen = { [screen = screen(copies)] in screen }
        one.makeBody = { Data("\($0?.copies ?? -1)".utf8) }
        one.nameOf = { [pc, other] in $0 == pc ? "PC A" : $0 == other ? "PC B" : nil }
        one.configure { _, only in pcs.first { $0.isHere && (only == nil || only == $0.pc) }?.target }
        return one
    }
    private func ended(_ one: NXReportSender) async {
        for _ in 0..<500 where one.sending { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(one.sending)
    }

    /// Which report, what happens, how often the PC and the other one have it then, what waits then, and the words.
    /// "now": the tap of now. "free": it waits and was nowhere yet. "for it": it waits, and the PC may have it already. The words name the PC, and they
    /// say whether it is the new report or an earlier one. After a new start of the app, the report of the last tap is an earlier one too.
    private static let reports = """
        now    | nobody is here         | 0 | 0 | free            | new, kept
        now    | the PC is here         | 1 | 0 | -               | new, on A
        now    | another PC is here     | 0 | 1 | -               | new, on B
        now    | the answer is lost     | 1 | 0 | for it          | new, not confirmed
        now    | it goes on the way     | 0 | 0 | free            | new, kept
        now    | the PC says no         | 0 | 0 | -               | new, no folder
        now    | closed, it has arrived | 1 | 0 | -               | earlier, on A
        now    | closed, it has not     | 1 | 0 | -               | earlier, on A
        now    | too soon               | 0 | 0 | -               | new, too soon
        free   | nobody is here         | 0 | 0 | free            | -
        free   | the PC is here         | 1 | 0 | -               | earlier, on A
        free   | another PC is here     | 0 | 1 | -               | earlier, on B
        free   | the answer is lost     | 1 | 0 | for it          | -
        free   | it goes on the way     | 0 | 0 | free            | -
        free   | the PC says no         | 0 | 0 | free, no folder | earlier, no folder
        free   | closed, it has arrived | 1 | 0 | -               | earlier, on A
        free   | closed, it has not     | 1 | 0 | -               | earlier, on A
        free   | too soon               | 1 | 0 | -               | earlier, on A
        for it | nobody is here         | 0 | 0 | for it          | -
        for it | the PC is here         | 1 | 0 | -               | earlier, on A
        for it | another PC is here     | 0 | 0 | for it          | -
        for it | the answer is lost     | 1 | 0 | for it          | -
        for it | it goes on the way     | 0 | 0 | for it          | -
        for it | the PC says no         | 0 | 0 | free, no folder | earlier, no folder
        for it | closed, it has arrived | 1 | 0 | -               | earlier, on A
        for it | closed, it has not     | 1 | 0 | -               | earlier, on A
        for it | too soon               | 1 | 0 | -               | earlier, on A
        """
    /// The same with a Companion that can't say whether it has a report already.
    private static let older = """
        now    | nobody is here         | 0 | 0 | free            | new, kept
        now    | the PC is here         | 1 | 0 | -               | new, on A
        now    | another PC is here     | 0 | 1 | -               | new, on B
        now    | the answer is lost     | 1 | 0 | -               | new, no reply
        now    | it goes on the way     | 0 | 0 | free            | new, kept
        now    | the PC says no         | 0 | 0 | -               | new, no folder
        now    | closed, it has arrived | 1 | 0 | -               | earlier, no reply
        now    | closed, it has not     | 0 | 0 | -               | earlier, no reply
        now    | too soon               | 0 | 0 | -               | new, too soon
        free   | nobody is here         | 0 | 0 | free            | -
        free   | the PC is here         | 1 | 0 | -               | earlier, on A
        free   | another PC is here     | 0 | 1 | -               | earlier, on B
        free   | the answer is lost     | 1 | 0 | -               | earlier, no reply
        free   | it goes on the way     | 0 | 0 | free            | -
        free   | the PC says no         | 0 | 0 | free, no folder | earlier, no folder
        free   | closed, it has arrived | 1 | 0 | -               | earlier, no reply
        free   | closed, it has not     | 0 | 0 | -               | earlier, no reply
        free   | too soon               | 1 | 0 | -               | earlier, on A
        for it | nobody is here         | 0 | 0 | for it          | -
        for it | the PC is here         | 0 | 0 | -               | earlier, no reply
        for it | another PC is here     | 0 | 0 | for it          | -
        for it | the answer is lost     | 0 | 0 | -               | earlier, no reply
        for it | it goes on the way     | 0 | 0 | -               | earlier, no reply
        for it | the PC says no         | 0 | 0 | -               | earlier, no reply
        for it | closed, it has arrived | 0 | 0 | -               | earlier, no reply
        for it | closed, it has not     | 0 | 0 | -               | earlier, no reply
        for it | too soon               | 0 | 0 | -               | earlier, no reply
        """

    private static let folder = "Choose a report folder on PC A first: NewExplorer Companion, Settings > About > Report folder.", again = "NewExplorer tries again when you open it at home."
    private static let said = [
        "new, on A": "New report saved in the report folder on PC A.",
        "new, on B": "New report saved in the report folder on PC B.",
        "new, kept": "New report not sent yet. \(again) It has the screen of this tap and the latest notes of the app.",
        "new, not confirmed": "New report not confirmed yet by PC A. \(again)",
        "new, no folder": "New report not sent. \(folder)",
        "new, too soon": "New report not sent. A report was sent a moment ago. Try again in a few seconds.",
        "new, no reply": "No reply to the new report from PC A. It may already be saved there, so look in its report folder before you send another one.",
        "earlier, on A": "One earlier report was saved on PC A.",
        "earlier, on B": "One earlier report was saved on PC B.",
        // The other one that waits, for a third PC, is told along with it.
        "earlier, no folder": "2 earlier reports wait. The report folder isn't there. Is Google Drive running on the PC? \(folder) \(again)",
        "earlier, no reply": "One earlier report got no reply from PC A. It may already be saved there, so look in its report folder.",
    ]

    func testB86TheTableOfAReport() async {
        for (table, knowsAgain) in [(Self.reports, true), (Self.older, false)] {
            let lines = table.split(separator: "\n").map { $0.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) } }
            XCTAssertEqual(Set(lines.map { $0[0] + $0[1] }).count, 27, "each case once")
            for line in lines {
                let it = Takes(pc, knowsAgain: knowsAgain), another = Takes(other, knowsAgain: knowsAgain)
                // One that waits for a third PC. Whatever happens, it stays as it is.
                let beside = report(7, pc: String(repeating: "EF", count: 32), why: .folderMissing)
                let mine = report(1, pc: line[0] == "for it" ? pc : nil)
                var defaults = store(line[0] == "now" ? [beside] : [beside, mine])
                it.isHere = !["nobody is here", "another PC is here"].contains(line[1])
                another.isHere = line[1] == "another PC is here"
                switch line[1] {
                case "the answer is lost": it.does = [.losesTheAnswer]
                case "it goes on the way": it.does = [.isNotThere]
                case "the PC says no": it.does = [.says(.noFolder)]
                case "closed, it has arrived": it.does = [.appCloses(saved: true)]
                case "closed, it has not": it.does = [.appCloses(saved: false)]
                case "too soon": it.does = [.says(.tooSoon)]
                default: break
                }
                var left: [NXSendReport.Kept]?
                it.closes = { left = NXSendReport.kept(defaults) }
                var one = app(defaults, [it, another], now: 1)
                if line[0] == "now" { one.send(from: .menu) } else { one.linkReady() }
                await ended(one)
                if let left {
                    // What was written down when it was closed, and a new start.
                    defaults = store(left)
                    one = app(defaults, [it, another])
                    one.linkReady()
                    await ended(one)
                }
                let name = line[0] + ", " + line[1] + (knowsAgain ? "" : ", older")
                XCTAssertEqual([it.saved.count, another.saved.count], [Int(line[2]), Int(line[3])], name)
                XCTAssertEqual(Set(it.screens + another.screens).subtracting([1]), [], "the screen of its own tap: " + name)
                let kept = NXSendReport.kept(defaults)
                XCTAssertEqual(kept, one.kept, name)
                XCTAssertEqual(kept.first, beside, "the other one stays as it was: " + name)
                let waits = kept.dropFirst().map { ($0.pc == nil ? "free" : $0.pc == pc ? "for it" : "for another") + ($0.why == nil ? "" : $0.why == .noFolder ? ", no folder" : ", ?") }
                XCTAssertEqual(waits, line[4] == "-" ? [] : [line[4]], name)
                if line[0] != "now" { XCTAssertEqual(kept.dropFirst().map(\.number), line[4] == "-" ? [] : [mine.number], name) }
                XCTAssertEqual(one.notice, line[5] == "-" ? nil : Self.said[line[5]] ?? "?", name)
            }
        }
    }

    /// Two taps away from home, with a new start of the app in between, and the second one while only the other PC is there.
    func testB86EachWaitingReportHasItsOwnAnswer() async {
        let first = Takes(pc), second = Takes(other), defaults = store()
        second.isHere = false
        first.does = [.losesTheAnswer]
        var one = app(defaults, [first, second], now: 1)
        one.send(from: .menu)
        XCTAssertEqual(NXSendReport.kept(defaults).map { $0.screen?.copies }, [1], "at once, because the search for the PC can take some seconds")
        XCTAssertNil(one.statusLine)
        await ended(one)
        first.isHere = false
        one = app(defaults, [first, second], now: 2)
        one.send(from: .menu)
        await ended(one)
        XCTAssertEqual(one.notice, Self.said["new, kept"])
        XCTAssertEqual(one.statusLine, "2 reports wait. NewExplorer tries again when you open it at home.")
        XCTAssertEqual(one.kept.map { $0.screen?.copies }, [1, 2])
        XCTAssertEqual(one.kept.map(\.pc), [pc, nil])
        // The other PC saves the one that is free. The number of the first one stays.
        let numbers = one.kept.map(\.number)
        second.isHere = true
        one.linkReady()
        await ended(one)
        XCTAssertEqual(second.screens, [2])
        XCTAssertEqual(second.saved, [numbers[1]])
        XCTAssertEqual(one.kept.map(\.number), [numbers[0]])
        // A tap that gets a no there doesn't write its reason under the first one.
        second.does = [.says(.noFolder)]
        one.send(from: .menu)
        await ended(one)
        // Nobody has read yet that the second one is saved there by now. So both stand there, the new one first.
        XCTAssertEqual(one.notice, "New report not sent. Choose a report folder on PC B first: NewExplorer Companion, Settings > About > Report folder.\n\nOne earlier report was saved on PC B.")
        XCTAssertEqual(one.kept.map(\.why), [nil])
        XCTAssertEqual(one.statusLine, "A report waits. NewExplorer tries again when you open it at home.")
        first.isHere = true
        one.linkReady()
        await ended(one)
        XCTAssertEqual(first.saved, [numbers[0]], "once, though its answer was lost")
        XCTAssertEqual(one.kept, [])
        XCTAssertNil(one.statusLine)
    }

    /// One after the other, the oldest first, and one message for all. Two PCs don't stand in each other's way, and a tap doesn't wait for them.
    func testB86TheReportsThatWaitGoOneAfterTheOther() async {
        let first = Takes(pc), second = Takes(other)
        let all = [report(1), report(2, pc: other), report(3), report(4, pc: pc, why: .folderMissing)], defaults = store(all)
        var one = app(defaults, [first, second])
        XCTAssertEqual(one.statusLine, "4 reports wait. " + NXSendReport.Outcome.folderMissing.text + " NewExplorer tries again when you open it at home.")
        // The second time it is ready a moment later, as the cable is after the Wi-Fi. Each goes once.
        one.linkReady()
        one.linkReady()
        await ended(one)
        XCTAssertEqual(first.screens, [1, 3, 4])
        XCTAssertEqual(second.screens, [2])
        XCTAssertEqual(one.notice, "Earlier reports: 3 saved on PC A, 1 saved on PC B.")
        XCTAssertEqual(NXSendReport.kept(defaults), [])
        // Nobody answers on the first PC: the others don't try it one by one, and the one for the second PC goes.
        NXSendReport.keep(all, defaults)
        first.screens = []
        first.saved = []
        second.screens = []
        second.saved = []
        first.does = [.isNotThere, .isNotThere, .isNotThere]
        one = app(defaults, [first, second])
        one.linkReady()
        await ended(one)
        XCTAssertEqual(first.does.count, 2, "asked once")
        XCTAssertEqual(second.screens, [2])
        XCTAssertEqual(one.kept.map { $0.screen?.copies }, [1, 3, 4])
        XCTAssertEqual(one.kept.map(\.pc), [nil, nil, pc])
        XCTAssertEqual(one.notice, "One earlier report was saved on PC B.")
        // No folder, and then there is one: the tap after that goes at once, and the older ones after it.
        first.does = [.says(.noFolder), .says(.noFolder), .says(.nameTaken)]
        second.isHere = false
        one.notice = nil
        one.linkReady()
        await ended(one)
        XCTAssertEqual(one.kept.map(\.why), [.noFolder, .noFolder, .nameTaken], "each has its own")
        let waits = "\(Self.folder) \(NXSendReport.Outcome.nameTaken.text(on: "PC A")) \(Self.again)"
        XCTAssertEqual(one.notice, "3 earlier reports wait. " + waits, "one message")
        XCTAssertEqual(one.statusLine, "3 reports wait. " + waits)
        one.screen = { [screen = screen(5)] in screen }
        one.send(from: .settings)
        XCTAssertEqual(one.tap, one.kept.last?.number)
        XCTAssertEqual(one.statusLine?.hasPrefix("3 reports wait."), true, "the one of now has its own sign")
        await ended(one)
        XCTAssertEqual(first.screens, [5, 1, 3, 4])
        XCTAssertEqual(one.kept, [])
        XCTAssertEqual(one.place, .settings)
        XCTAssertEqual(one.notice, "New report saved in the report folder on PC A.\n\n3 earlier reports were saved on PC A.")
    }

    /// Five at most, the last ones, and it is said when the oldest one goes. One that goes at once takes no place from another.
    func testB86TheLastFiveReportsWait() async {
        let it = Takes(pc), defaults = store()
        it.isHere = false
        for copies in 1...6 {
            let one = app(defaults, [it], now: copies)
            one.send(from: .menu)
            await ended(one)
            XCTAssertEqual(one.kept.count, min(copies, 5))
            XCTAssertEqual(one.notice, (Self.said["new, kept"] ?? "") + (copies > 5 ? "\n\nOnly the last 5 wait, so the oldest one is gone." : ""))
            one.notice = nil
        }
        XCTAssertEqual(NXSendReport.kept(defaults).map { $0.screen?.copies }, [2, 3, 4, 5, 6])
        it.isHere = true
        let one = app(defaults, [it], now: 7)
        one.send(from: .menu)
        await ended(one)
        XCTAssertEqual(it.screens, [7, 2, 3, 4, 5, 6])
        // Closed in the middle of a sixth one: then there are six for a moment, and the last five stay.
        let six = store((1...6).map { report($0) })
        XCTAssertEqual(NXSendReport.kept(six).map { $0.screen?.copies }, [2, 3, 4, 5, 6])
        XCTAssertEqual(NXSendReport.kept(six).count, 5)
    }

    /// Five wait, and the app is closed while the sixth one is on its way. After the new start the oldest one is gone, and the app says so, until
    /// somebody has read it.
    func testB86TheOldestReportIsGoneAlsoAfterANewStart() async {
        let it = Takes(pc), other = Takes(self.other), defaults = store((1...5).map { report($0, pc: pc) }), gone = "Only the last 5 wait, so the oldest one is gone."
        it.isHere = false
        other.does = [.appCloses(saved: false)]
        // What is written down at that moment, as it stands there.
        var left: Any?
        other.closes = { left = defaults.object(forKey: NXSendReport.keptKey) }
        let closed = app(defaults, [other, it], now: 6)
        closed.send(from: .menu)
        await ended(closed)
        let then = store()
        then.set(left, forKey: NXSendReport.keptKey)
        other.isHere = false
        // Closed again before anybody has read it.
        for _ in 1...2 {
            let one = app(then, [it, other])
            XCTAssertEqual(one.kept.map { $0.screen?.copies }, [2, 3, 4, 5, 6])
            XCTAssertEqual(one.notice, gone)
            XCTAssertEqual(one.place, .menu)
        }
        // At home it stands with what has become of the others.
        var one = app(then, [it, other])
        it.isHere = true
        one.linkReady()
        await ended(one)
        XCTAssertEqual(one.notice, "4 earlier reports were saved on PC A. " + gone)
        one.notice = nil
        one = app(then, [it, other])
        XCTAssertNil(one.notice, "read")
        XCTAssertEqual(one.kept.map { $0.screen?.copies }, [6], "it goes only to the PC that may have it")
        // Nobody reads it, and the next tap comes: it stands under its answer.
        then.set(true, forKey: NXSendReport.goneKey)
        one = app(then, [it, other], now: 7)
        XCTAssertEqual(one.notice, gone)
        one.send(from: .settings)
        XCTAssertNil(one.notice)
        await ended(one)
        XCTAssertEqual(one.notice, "New report saved in the report folder on PC A.\n\n" + gone)
    }

    /// A tap while an earlier report is on its way. The earlier one is for PC A, and the new one goes to B or to A. What the PC does with each, how
    /// the message begins, what comes after it, and which ones wait then ("1": the earlier one). After a no of A the earlier one is free, and when B
    /// takes the new one, it takes this one too.
    private static let overlap = """
        B | saved    | saved    | new, on B          | earlier, on A      |
        B | saved    | lost     | not confirmed by B | earlier, on A      | new
        B | saved    | no       | no folder on B     | earlier, on A      |
        B | saved    | gone     | new, kept          | earlier, on A      | new
        B | lost     | saved    | new, on B          | -                  | 1
        B | lost     | lost     | not confirmed by B | -                  | 1 new
        B | lost     | no       | no folder on B     | -                  | 1
        B | lost     | gone     | new, kept          | -                  | 1 new
        B | no       | saved    | new, on B          | earlier, on B      |
        B | no       | lost     | not confirmed by B | one, no folder     | 1 new
        B | no       | no       | no folder on B     | one, no folder     | 1
        B | no       | gone     | new, kept          | one, no folder     | 1 new
        A | saved    | saved    | new, on A          | earlier, on A      |
        A | saved    | lost     | new, not confirmed | earlier, on A      | new
        A | saved    | no       | new, no folder     | earlier, on A      |
        A | saved    | gone     | new, kept          | earlier, on A      | new
        A | lost     | saved    | new, on A          | -                  | 1
        A | lost     | lost     | new, not confirmed | -                  | 1 new
        A | lost     | no       | new, no folder     | -                  | 1
        A | lost     | gone     | new, kept          | -                  | 1 new
        A | no       | saved    | new, on A          | earlier, on A      |
        A | no       | lost     | new, not confirmed | one, no folder     | 1 new
        A | no       | no       | new, no folder     | one, no folder     | 1
        A | no       | gone     | new, kept          | one, no folder     | 1 new
        """

    func testB86ATapWhileAnEarlierReportIsOnItsWay() async {
        let lines = Self.overlap.split(separator: "\n").map { $0.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) } }
        XCTAssertEqual(Set(lines.map { $0[0] + $0[1] + $0[2] }).count, 24, "each case once")
        var said = Self.said
        said["not confirmed by B"] = "New report not confirmed yet by PC B. \(Self.again)"
        said["no folder on B"] = "New report not sent. Choose a report folder on PC B first: NewExplorer Companion, Settings > About > Report folder."
        said["one, no folder"] = "One earlier report waits. \(Self.folder) \(Self.again)"
        func next(_ word: String) -> Takes.Next { word == "saved" ? .saves : word == "lost" ? .losesTheAnswer : word == "no" ? .says(.noFolder) : .isNotThere }
        for line in lines {
            let name = "the new one to \(line[0]), the earlier one \(line[1]), the new one \(line[2])"
            let first = Takes(pc), second = Takes(other), defaults = store([report(1, pc: pc)])
            first.does = [next(line[1])]
            if line[0] == "A" { first.does.append(next(line[2])) } else { second.does = [next(line[2])] }
            second.isHere = line[0] == "B"
            // The cable goes to B.
            let one = app(defaults, [second, first], now: 2)
            first.during = {
                first.during = nil
                XCTAssertNil(one.tap)
                one.send(from: .settings)
                XCTAssertNotNil(one.tap, name)
            }
            // What stands on the screen at any time begins with the new report.
            one.linkReady()
            for _ in 0..<500 where one.sending {
                if let notice = one.notice { XCTAssertTrue(notice.hasPrefix("New report"), name + ": " + notice) }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            await ended(one)
            XCTAssertEqual(one.notice, (said[line[3]] ?? "?") + (line[4] == "-" ? "" : "\n\n" + (said[line[4]] ?? "?")), name)
            XCTAssertEqual(one.kept.map { $0.screen?.copies == 1 ? "1" : "new" }.joined(separator: " "), line[5], name)
            XCTAssertEqual(one.place, .settings, name)
            // Each PC has the screen of its own one, and never the other's.
            let there = line[0] == "A" ? first.screens : second.screens
            XCTAssertEqual(there.contains(2), ["saved", "lost"].contains(line[2]), name)
            XCTAssertEqual(first.screens.contains(1), line[1] != "no" || line[4] == "earlier, on A", name)
            if line[0] == "B" { XCTAssertFalse(first.screens.contains(2), name) }
            XCTAssertEqual(second.screens.contains(1), line[4] == "earlier, on B", name)
            // Read, and nothing of it comes a second time.
            one.notice = nil
            (first.isHere, second.isHere) = (false, false)
            one.linkReady()
            await ended(one)
            XCTAssertNil(one.notice, name)
        }
    }

    /// The number stands for each PC, also when the new report is among them, and only what nobody has read yet is counted.
    func testB86TheWordsHaveTheNumberForEachPC() async {
        let first = Takes(pc), second = Takes(other)
        let one = app(store([report(1), report(2, pc: other), report(3), report(4, pc: pc)]), [first, second], now: 5)
        // The fourth one is on its way when the tap comes.
        first.during = { if first.screens == [1, 3] { first.during = nil; one.send(from: .menu) } }
        one.linkReady()
        await ended(one)
        XCTAssertEqual(first.screens, [1, 3, 4, 5])
        XCTAssertEqual(one.notice, "New report saved in the report folder on PC A.\n\nEarlier reports: 3 saved on PC A, 1 saved on PC B.")
        // The answer to the tap is read before the older ones have gone: then they come in a message of their own.
        let other = app(store([report(1, pc: pc, why: .noFolder), report(2, pc: self.other, why: .noFolder)]), [first, second], now: 6)
        first.during = { if first.screens.last == 6 { first.during = nil; XCTAssertEqual(other.notice, "New report saved in the report folder on PC A."); other.notice = nil } }
        other.send(from: .menu)
        await ended(other)
        XCTAssertEqual(other.notice, "Earlier reports: 1 saved on PC A, 1 saved on PC B.")
        // The report of the tap waits, nobody has read that yet, and then it goes: it is still the new one.
        (first.isHere, second.isHere) = (false, false)
        let later = app(store(), [first], now: 7)
        later.send(from: .menu)
        await ended(later)
        XCTAssertEqual(later.notice, Self.said["new, kept"])
        first.isHere = true
        first.does = [.says(.noFolder)]
        later.linkReady()
        await ended(later)
        XCTAssertEqual(later.notice, "New report not sent yet. \(Self.folder) \(Self.again)")
        later.linkReady()
        await ended(later)
        XCTAssertEqual(later.notice, Self.said["new, on A"])
        // Two PCs, and the reasons of both.
        let whys = app(store(), [])
        XCTAssertEqual(NXReportSender.waits([report(1, why: .folderMissing), report(2, why: .folderMissing)], name: whys.nameOf),
                       "2 reports wait. The report folder isn't there. Is Google Drive running on the PC? \(Self.again)")
        var both = [report(1, why: .folderMissing), report(2, why: .folderMissing)]
        (both[0].by, both[1].by) = (pc, self.other)
        XCTAssertEqual(NXReportSender.waits(both, name: whys.nameOf), "2 reports wait. The report folder isn't there. Is Google Drive running on PC A? The report folder isn't there. Is Google Drive running on PC B? \(Self.again)")
    }

    /// The one that 1552910 has kept, with its number and its PC, and the one that earlier versions have, with the screen only.
    func testB86AReportOfAnEarlierVersionGoesToo() async throws {
        for hasNumber in [true, false] {
            let it = Takes(pc), defaults = store()
            let old = report(1, pc: pc, why: .noFolder)
            if hasNumber {
                defaults.set(try JSONEncoder().encode(old), forKey: NXSendReport.oneKey)
            } else {
                defaults.set(1_766_400_000.0, forKey: NXSendReport.markKey)
                defaults.set(try JSONEncoder().encode(screen(1)), forKey: NXSendReport.markScreenKey)
            }
            it.isHere = false
            var one = app(defaults, [it], now: 2)
            one.send(from: .menu)
            await ended(one)
            XCTAssertEqual(one.kept.map { $0.screen?.copies }, [1, 2])
            if hasNumber { XCTAssertEqual(one.kept.first, old) }
            for key in [NXSendReport.oneKey, NXSendReport.markKey, NXSendReport.markScreenKey] { XCTAssertNil(defaults.object(forKey: key)) }
            it.isHere = true
            one = app(defaults, [it])
            one.linkReady()
            await ended(one)
            XCTAssertEqual(it.screens, [1, 2])
            XCTAssertEqual(NXSendReport.kept(defaults), [])
        }
    }

    /// An older Companion says "too soon", and the app is closed in the pause before the second try. The PC has answered and saved nothing.
    func testB86TooSoonIsWrittenDownBeforeThePause() async {
        let it = Takes(pc, knowsAgain: false), defaults = store([report(1)])
        it.does = [.says(.tooSoon)]
        let one = app(defaults, [it])
        one.pause = 400_000_000
        one.linkReady()
        for _ in 0..<200 where !it.does.isEmpty { try? await Task.sleep(nanoseconds: 1_000_000) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        let left = NXSendReport.kept(defaults)
        XCTAssertEqual(left.map(\.pc), [nil])
        await ended(one)
        XCTAssertEqual(it.saved.count, 1, "after the pause it goes")
        let again = Takes(pc, knowsAgain: false), later = app(store(left), [again])
        later.linkReady()
        await ended(later)
        XCTAssertEqual(again.saved.count, 1, "and after a new start too")
        XCTAssertEqual(later.notice, Self.said["earlier, on A"])
    }

    /// Nothing is promised that the app can't know.
    func testB86TheWordsOfAReportPromiseNothing() {
        let whys: [NXSendReport.Outcome] = [.noFolder, .folderMissing, .nameTaken, .tooSoon, .notTrusted, .olderCompanion, .notMade, .failed(507)]
        let ends: [NXReportSender.News.End] = [.said(.sent), .said(.noReply), .kept, .unconfirmed, .nobody, .waits(.noFolder)] + whys.map { .said($0) }
        let new = ends.map { NXReportSender.words(new: $0, on: "PC A") }, earlier = NXReportSender.words(earlier: [(.said(.sent), "PC A"), (.said(.noReply), "PC A"), (.trustEnded, "PC A")])
        XCTAssertEqual(Set(new).count, new.count, "each has words of its own")
        for words in new { XCTAssertTrue(words.hasPrefix("New report ") || words.hasPrefix("No reply to the new report "), words) }
        XCTAssertEqual(earlier.count, 3)
        for words in earlier { XCTAssertTrue(words.hasPrefix("One earlier report "), words) }
        // Only the first one says "saved" as a fact.
        XCTAssertEqual(new.filter { $0.contains("saved in the report folder") }.count, 1)
        for end in [NXReportSender.News.End.said(.sent), .said(.noReply), .trustEnded] {
            XCTAssertTrue(NXReportSender.words(earlier: [(end, "PC A"), (end, "PC A")]).first?.hasPrefix("2 earlier reports ") == true)
        }
        let words = new + earlier + [NXReportSender.oldestIsGone, NXReportSender.waits([report(1)]) ?? "", NXReportSender.waits([report(1, why: .noFolder)], earlier: true) ?? ""]
        for word in ["everything", "goes", "by itself", "next time"] { XCTAssertFalse(words.contains { $0.contains(word) }, word) }
        XCTAssertNil(NXReportSender.waits([]))
        XCTAssertNil(NXReportSender.waits([], earlier: true))
    }
}
