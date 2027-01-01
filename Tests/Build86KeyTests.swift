import XCTest
@testable import Newexplorer

/// Build 86: the iPhone's key for the PC's door, the lock in front of it, and what the app itself refuses. The PC is made up here.
/// The Keychain, the certificates and a real PC can only be tried on an iPhone.
final class Build86KeyTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let pc = String(repeating: "A", count: 64), door = String(repeating: "D", count: 64)
    private var field: [String: Any] { ["allowed": true, "key": true, "open": true, "left": 43_200, "port": 28_431, "address": "203.0.113.7", "door": door.lowercased()] }

    @MainActor
    private func trusted(_ keys: MadeUpKeys, _ doors: AwayDoors = AwayDoors()) throws -> TrustedPCs {
        let name = "Build86KeyTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let one = #"{"fingerprint":"\#(pc)","name":"PC","pairingID":"pairing-0001","state":"trusted","disconnected":false,"pcPaused":false}"#
        defaults.set(Data("[\(one)]".utf8), forKey: TrustedPCs.listKey)
        return TrustedPCs(defaults: defaults, keys: NoSecrets(), doorKeys: keys, doors: doors)
    }

    // MARK: What the PC answers

    func testB86AnAnswerIsWholeOrItIsNone() throws {
        func answer(_ o: [String: Any]) throws -> AwayKeyAnswer? { AwayKeyAnswer(try JSONSerialization.data(withJSONObject: o), now: start) }
        XCTAssertEqual(try answer(["state": "waiting"])?.state, .waiting)
        XCTAssertEqual(try answer(["state": "no", "certificate": "AQID"])?.certificate, nil)
        let yes = try XCTUnwrap(try answer(["state": "yes", "certificate": "AQID", "away": field]))
        XCTAssertEqual(yes.certificate, Data([1, 2, 3]))
        XCTAssertEqual([yes.away?.door], [door])
        XCTAssertEqual([yes.away?.key], [true])
        // A yes that lacks something can't be used, and it isn't taken for half a one.
        XCTAssertNil(try answer(["state": "yes", "away": field]))
        XCTAssertNil(try answer(["state": "yes", "certificate": "", "away": field]))
        XCTAssertNil(try answer(["state": "yes", "certificate": "AQID"]))
        XCTAssertNil(try answer(["state": "yes", "certificate": "AQID", "away": field.merging(["door": "AB"]) { $1 }]))
        XCTAssertNil(try answer(["state": "maybe"]))
        XCTAssertNil(AwayKeyAnswer(Data("[]".utf8)))
        XCTAssertNil(AwayKeyAnswer(Data(repeating: 32, count: AwayKeyAnswer.mostBytes + 1)))
    }

    func testB86TheStepsAsThePCKnowsThem() {
        let steps: [AwayKeyStep] = [.ask("n", key: "04"), .look("n"), .done("n"), .cancel("n"), .turnOff]
        XCTAssertEqual(steps.map(\.method), ["POST", "GET", "POST", "DELETE", "DELETE"])
        XCTAssertEqual(steps.map(\.path), ["away-key", "away-key", "away-key/done", "away-key", "away-key"])
        XCTAssertEqual(steps.map(\.number), ["n", "n", "n", "n", nil], "without a number everything ends")
        // The PC takes 16 to 64 letters and digits.
        let number = AwayKey.newNumber()
        XCTAssertTrue(number.count == 32 && number.allSatisfy(\.isHexDigit), number)
        XCTAssertNotEqual(number, AwayKey.newNumber())
    }

    // MARK: Set up

    @MainActor
    func testB86SetUpAsksUntilSomebodyHasChosen() async throws {
        let keys = MadeUpKeys(), doors = AwayDoors(), trust = try trusted(keys, doors), made = MadeUpPC(field)
        let setUp = AwaySetUp(trust: trust, pause: 1_000_000)
        made.answers = [.waiting, .noAnswer, .waiting, .yes]
        let task = setUp.begin(pc) { try made.hears($0) }
        XCTAssertEqual(setUp.states[pc], .waiting)
        XCTAssertNil(setUp.begin(pc) { try made.hears($0) }, "one question at a time")
        await task?.value

        XCTAssertEqual(setUp.states[pc], .done)
        let key = try XCTUnwrap(trust.records[pc]?.awayKey)
        XCTAssertEqual(made.words, ["POST away-key", "GET away-key", "GET away-key", "GET away-key", "POST away-key/done"])
        XCTAssertEqual(Set(made.heard.compactMap(\.number)), [key.number], "the same number in all three steps")
        XCTAssertEqual(made.heard.first, .ask(key.number, key: MadeUpKeys.publicKey))
        XCTAssertEqual(keys.kept, [key.number: MadeUpPC.certificate])
        XCTAssertEqual(doors.door(to: pc), .init(certificate: MadeUpPC.certificate, address: "203.0.113.7", port: 28_431, pin: door))
        XCTAssertEqual(trust.records[pc]?.away?.allowed, true)
        setUp.seen(pc)
        XCTAssertNil(setUp.states[pc])
    }

    @MainActor
    func testB86ANoALostPCAndACancelLeaveNoKey() async throws {
        let keys = MadeUpKeys(), trust = try trusted(keys), made = MadeUpPC(field), setUp = AwaySetUp(trust: trust, pause: 100_000)
        // No on the PC.
        made.answers = [.waiting, .no]
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(setUp.states[pc], .failed(AwayWords.saidNo))
        // Nobody chose for 10 minutes.
        made.answers = [.waiting, .unknown]
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(setUp.states[pc], .failed(AwayWords.tryAgain))
        // The PC says that it has no Away: asked once.
        made.answers = [.status(404)]
        made.forget()
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(made.words, ["POST away-key", "DELETE away-key"])
        // Nobody answers any more. The question is asked again and again, and always the same one.
        made.answers = Array(repeating: .noAnswer, count: 40)
        made.forget()
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(made.heard.filter { $0.method == "POST" }.count, AwaySetUp.mostMisses)
        XCTAssertEqual(Set(made.heard.compactMap(\.number)).count, 1)
        // A certificate that isn't for this key.
        keys.takesNone = true
        made.answers = [.yes]
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(setUp.states[pc], .failed(AwayWords.tryAgain))
        keys.takesNone = false
        XCTAssertEqual(keys.numbers, [])
        XCTAssertNil(trust.records[pc]?.awayKey)

        // "Cancel": the PC's question goes too.
        made.answers = Array(repeating: .waiting, count: 100_000)
        made.forget()
        let waits = setUp.begin(pc) { try made.hears($0) }
        while made.heard.count < 3 { await Task.yield() }
        await setUp.cancel(pc)?.value
        await waits?.value
        XCTAssertNil(setUp.states[pc])
        XCTAssertEqual(made.words.last, "DELETE away-key")
        XCTAssertNotNil(made.heard.last?.number, "only this question, not a key that is there already")
        XCTAssertEqual(keys.numbers, [])
    }

    @MainActor
    func testB86ANewKeyTakesThePlaceOfTheOldOne() async throws {
        let keys = MadeUpKeys(), trust = try trusted(keys), made = MadeUpPC(field), setUp = AwaySetUp(trust: trust, pause: 100_000)
        keys.numbers = ["left-behind"]
        made.answers = [.yes]
        await setUp.begin(pc) { try made.hears($0) }?.value
        let first = try XCTUnwrap(trust.records[pc]?.awayKey)
        XCTAssertEqual(keys.numbers, [first.number], "what an app that was deleted has left goes")
        // While the second one is asked for, the first one still opens the door.
        made.answers = [.waiting, .no]
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(trust.records[pc]?.awayKey, first)
        XCTAssertEqual(keys.numbers, [first.number])
        made.answers = [.yes]
        await setUp.begin(pc) { try made.hears($0) }?.value
        let second = try XCTUnwrap(trust.records[pc]?.awayKey)
        XCTAssertNotEqual(first.number, second.number)
        XCTAssertEqual(keys.numbers, [second.number])
    }

    /// "Away is set up" comes when the PC itself says "done", and not because it has answered something.
    @MainActor
    func testB86SetUpIsDoneWhenThePCSaysSo() async throws {
        let keys = MadeUpKeys(), trust = try trusted(keys), made = MadeUpPC(field), setUp = AwaySetUp(trust: trust, pause: 100_000)
        // The answer gets lost twice.
        made.answers = [.yes]
        made.atTheEnd = [.noAnswer, .status(500)]
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(setUp.states[pc], .done)
        XCTAssertEqual(made.words, ["POST away-key", "POST away-key/done", "POST away-key/done", "POST away-key/done"])
        // Somebody has ended it on the PC in between, so the PC doesn't know the key. Then it isn't kept here either.
        made.answers = [.yes]
        made.atTheEnd = [.unknown]
        made.forget()
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(setUp.states[pc], .failed(AwayWords.tryAgain))
        XCTAssertNil(trust.records[pc]?.awayKey)
        XCTAssertEqual(keys.numbers, [])
        XCTAssertEqual(made.words.last, "DELETE away-key")
        // It stops answering. That is said, and the key stays, because the PC has it.
        made.answers = [.yes]
        made.atTheEnd = Array(repeating: .noAnswer, count: 40)
        made.forget()
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(setUp.states[pc], .failed(AwayWords.notSaidYet))
        XCTAssertEqual(made.words.filter { $0.hasSuffix("done") }.count, AwaySetUp.mostMisses)
        XCTAssertNotNil(trust.records[pc]?.awayKey)
    }

    /// "Turn off", "Disconnect" and "Revoke trust" call `cancel` first, and that alone is enough. Whatever the PC says after that, no key comes back.
    @MainActor
    func testB86WhatEndsAwayEndsASetUpToo() async throws {
        let keys = MadeUpKeys(), trust = try trusted(keys), made = MadeUpPC(field), setUp = AwaySetUp(trust: trust, pause: 100_000)
        // In the middle of the last step, when the key is there already.
        made.answers = [.yes]
        made.atTheEnd = Array(repeating: .noAnswer, count: 100_000)
        let ends = setUp.begin(pc) { try made.hears($0) }
        while trust.records[pc]?.awayKey == nil { await Task.yield() }
        let told = setUp.cancel(pc)
        await told?.value
        await ends?.value
        XCTAssertNil(trust.records[pc]?.awayKey)
        XCTAssertEqual(keys.numbers, [])
        XCTAssertNil(setUp.states[pc], "no word about it any more")
        XCTAssertEqual(made.words.last, "DELETE away-key")
        XCTAssertEqual(made.opens, [], "nor on the PC")
        // The yes of the PC is on its way while somebody presses Disconnect.
        made.answers = [.yes]
        made.atTheEnd = []
        made.forget()
        let server = SavedWebDAVServer(urlString: "https://192.168.1.50:8443", authKind: .token, username: "", pinnedCertSHA256: pc, isCompanion: true)
        let late = setUp.begin(pc) { step in
            if case .ask = step {
                setUp.cancel(self.pc)
                trust.setDisconnected(true, for: server)
            }
            return try made.hears(step)
        }
        await late?.value
        XCTAssertNil(trust.records[pc]?.awayKey)
        XCTAssertEqual(keys.numbers, [])
        XCTAssertFalse(made.words.contains("POST away-key/done"))
        XCTAssertFalse(trust.took(AwayKey(number: "m", certificate: Data([1]), at: start), try XCTUnwrap(PCAway(field, now: start)), of: pc), "disconnected here")
    }

    /// "Cancel" after somebody has chosen Allow: the network goes before the PC has said "done". Once the last question never arrives, and once
    /// the PC has done it and only its answer gets lost. Both times no key is left, neither here nor on the PC.
    @MainActor
    func testB86CancelAfterTheYesTakesTheKeyAway() async throws {
        for (lost, comesBack) in [(MadeUpPC.Answer.noAnswer, true), (.answerLost, true), (.noAnswer, false), (.answerLost, false)] {
            let keys = MadeUpKeys(), doors = AwayDoors(), trust = try trusted(keys, doors), made = MadeUpPC(field), setUp = AwaySetUp(trust: trust, pause: 100_000)
            let name = "\(lost), \(comesBack)"
            made.answers = [.waiting, .yes]
            made.atTheEnd = [lost] + Array(repeating: .noAnswer, count: 100_000)
            let task = setUp.begin(pc) { try made.hears($0) }
            XCTAssertEqual(setUp.state(of: pc)?.words, AwayWords.chooseAllow)
            for _ in 0..<1_000 where made.atTheEnd.count > 99_998 { try await Task.sleep(nanoseconds: 1_000_000) }
            // Nothing is to be chosen on the PC any more, and it isn't done yet.
            XCTAssertEqual(setUp.state(of: pc), .saidYes, name)
            XCTAssertEqual(setUp.state(of: pc)?.words, "The PC said yes. Waiting until it’s done…")
            XCTAssertEqual(made.opens, [try XCTUnwrap(trust.records[pc]?.awayKey).number], name)
            setUp.seen(pc)
            XCTAssertEqual(setUp.state(of: pc), .saidYes, "the page was left and opened again")

            made.isGone = !comesBack
            let told = setUp.cancel(pc)
            // Here at once, as with "Turn off".
            XCTAssertNil(trust.records[pc]?.awayKey, name)
            XCTAssertNil(doors.door(to: pc), name)
            XCTAssertEqual(keys.numbers, [], name)
            XCTAssertNil(setUp.state(of: pc), name)
            XCTAssertEqual(trust.records[pc]?.awayIsOff, true, name)
            await told?.value
            await task?.value
            XCTAssertNil(setUp.state(of: pc), name)
            XCTAssertEqual(made.opens.isEmpty, comesBack, name)
            if !comesBack {
                // It can't be reached now. It hears it at the next contact at home.
                made.isGone = false
                var row = PCRow(server: nil, fingerprint: pc, title: "Workshop PC", wifi: true)
                row.record = trust.records[pc]
                await AwayNews.round([row], ask: { _ in XCTFail("nothing to ask") }, tellOff: { if (try? made.hears(.turnOff)) != nil { trust.awayOffWasTold(to: $0) } })
            }
            XCTAssertEqual(made.opens, [], name)
            XCTAssertNil(trust.records[pc]?.awayIsOff, name)
        }
    }

    /// Before the yes a "Cancel" takes only the new question back. And a new "Set up" right after a "Cancel" isn't hurt by what the PC is still told.
    @MainActor
    func testB86CancelLeavesTheKeysBeforeAndAfterIt() async throws {
        let keys = MadeUpKeys(), trust = try trusted(keys), made = MadeUpPC(field), setUp = AwaySetUp(trust: trust, pause: 100_000)
        made.answers = [.yes]
        await setUp.begin(pc) { try made.hears($0) }?.value
        let first = try XCTUnwrap(trust.records[pc]?.awayKey)
        made.answers = Array(repeating: .waiting, count: 100_000)
        made.forget()
        let waits = setUp.begin(pc) { try made.hears($0) }
        for _ in 0..<1_000 where made.heard.count < 3 { try await Task.sleep(nanoseconds: 1_000_000) }
        await setUp.cancel(pc)?.value
        await waits?.value
        XCTAssertEqual(trust.records[pc]?.awayKey, first)
        XCTAssertEqual(made.opens, [first.number])
        XCTAssertEqual(keys.numbers, [first.number])
        XCTAssertNil(trust.records[pc]?.awayIsOff)

        // The yes is already on its way here. It comes too late.
        made.answers = [.yes]
        let late = setUp.begin(pc) { step in
            if case .ask = step { setUp.cancel(self.pc) }
            return try made.hears(step)
        }
        await late?.value
        for _ in 0..<1_000 where made.opens.count > 1 { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(trust.records[pc]?.awayKey, first)
        XCTAssertEqual(made.opens, [first.number])
        XCTAssertEqual(keys.numbers, [first.number])
        XCTAssertNil(setUp.state(of: pc))

        made.answers = [.yes]
        made.atTheEnd = Array(repeating: .noAnswer, count: 100_000)
        setUp.begin(pc) { step in
            // What it is told at the end needs its time to get there.
            if case .turnOff = step { for _ in 0..<200 { await Task.yield() } }
            return try made.hears(step)
        }
        for _ in 0..<1_000 where setUp.state(of: pc) != .saidYes { try await Task.sleep(nanoseconds: 1_000_000) }
        made.answers = [.yes]
        made.atTheEnd = []
        setUp.cancel(pc)
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(made.words.suffix(3), ["DELETE away-key", "POST away-key", "POST away-key/done"], "one after the other")
        let last = try XCTUnwrap(trust.records[pc]?.awayKey)
        XCTAssertEqual(setUp.state(of: pc), .done)
        XCTAssertEqual(made.opens, [last.number], "the PC has the new one, and not the one that was cancelled")
        XCTAssertFalse(setUp.isRunning(pc))
    }

    /// The words of a "Set up" that has ended go with Away, also on a page that stays open.
    @MainActor
    func testB86TheWordsGoWhenAwayEnds() async throws {
        let keys = MadeUpKeys(), trust = try trusted(keys), made = MadeUpPC(field), setUp = AwaySetUp(trust: trust, pause: 100_000)
        // "Turn off", as the page calls it.
        func turnOff() {
            setUp.cancel(pc)
            trust.turnOffAway(pc)
        }
        made.answers = [.yes]
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(setUp.state(of: pc)?.words, AwayWords.isSetUp)
        turnOff()
        XCTAssertNil(setUp.state(of: pc), "the green ones")
        // A second one fails, and the key of the first one is there.
        made.answers = [.yes]
        await setUp.begin(pc) { try made.hears($0) }?.value
        made.answers = [.no]
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(setUp.state(of: pc)?.words, AwayWords.saidNo)
        turnOff()
        XCTAssertNil(setUp.state(of: pc), "the red ones")
        // The PC takes it away while the page is open.
        made.answers = [.yes]
        await setUp.begin(pc) { try made.hears($0) }?.value
        XCTAssertEqual(setUp.state(of: pc), .done)
        trust.heard(PCAway(["allowed": false], now: Date().addingTimeInterval(61)), of: pc)
        XCTAssertNil(trust.records[pc]?.awayKey)
        XCTAssertNil(setUp.state(of: pc), "taken away on the PC")
    }

    // MARK: What ends it

    @MainActor
    func testB86EverythingThatEndsItTakesTheKeyAway() async throws {
        func ready(_ keys: MadeUpKeys, _ doors: AwayDoors) throws -> TrustedPCs {
            let trust = try trusted(keys, doors)
            keys.numbers = ["n"]
            XCTAssertTrue(trust.took(AwayKey(number: "n", certificate: Data([1]), at: start), try XCTUnwrap(PCAway(field, now: start)), of: pc))
            XCTAssertNotNil(doors.door(to: pc))
            return trust
        }
        // "Turn off Away on this iPhone": at once, and the PC is still to be told.
        var keys = MadeUpKeys(), doors = AwayDoors(), trust = try ready(keys, doors)
        trust.turnOffAway(pc)
        XCTAssertEqual(keys.numbers, [])
        XCTAssertNil(doors.door(to: pc))
        XCTAssertEqual(trust.records[pc]?.awayIsOff, true)
        trust.awayOffWasTold(to: pc)
        XCTAssertNil(trust.records[pc]?.awayIsOff)
        // The PC has taken the word or the key away.
        for gone in [["allowed": false], ["allowed": true, "open": false, "key": false]] as [[String: Any]] {
            (keys, doors) = (MadeUpKeys(), AwayDoors())
            trust = try ready(keys, doors)
            // An answer that was on its way when somebody chose Allow.
            trust.heard(PCAway(gone, now: start.addingTimeInterval(1)), of: pc)
            XCTAssertNotNil(trust.records[pc]?.awayKey)
            trust.heard(PCAway(gone, now: start.addingTimeInterval(61)), of: pc)
            XCTAssertNil(trust.records[pc]?.awayKey, "\(gone)")
            XCTAssertEqual(keys.numbers, [])
            XCTAssertNil(doors.door(to: pc))
        }
        // An older Companion in between says nothing about it, and the key stays for the newer one.
        (keys, doors) = (MadeUpKeys(), AwayDoors())
        trust = try ready(keys, doors)
        trust.heard(nil, of: pc)
        XCTAssertEqual(keys.numbers, ["n"])
        // It ends with the pairing.
        XCTAssertTrue(trust.apply(PairingAnswer(state: .revoked), fingerprint: pc, pairingID: "pairing-0001"))
        XCTAssertNil(trust.records[pc]?.awayKey)
        XCTAssertEqual(keys.numbers, [])
        XCTAssertNil(doors.door(to: pc))
        XCTAssertFalse(trust.took(AwayKey(number: "m", certificate: Data([1]), at: start), try XCTUnwrap(PCAway(field, now: start)), of: pc), "not trusted any more")
        // Disconnected on the PC: the door stays shut, and the key stays for later.
        (keys, doors) = (MadeUpKeys(), AwayDoors())
        trust = try ready(keys, doors)
        XCTAssertTrue(trust.apply(PairingAnswer(state: .approved, paused: true), fingerprint: pc, pairingID: "pairing-0001"))
        XCTAssertNil(doors.door(to: pc))
        XCTAssertEqual(keys.numbers, ["n"])
        XCTAssertTrue(trust.apply(PairingAnswer(state: .approved, paused: false), fingerprint: pc, pairingID: "pairing-0001"))
        XCTAssertNotNil(doors.door(to: pc.lowercased()))
    }

    @MainActor
    func testB86AKeyIsKeptWithThePCAndIsNothingSecret() throws {
        let name = "Build86KeyTests-" + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let one = #"{"fingerprint":"\#(pc)","name":"PC","pairingID":"pairing-0001","state":"trusted","disconnected":false,"pcPaused":false}"#
        defaults.set(Data("[\(one)]".utf8), forKey: TrustedPCs.listKey)
        let keys = MadeUpKeys(), trust = TrustedPCs(defaults: defaults, keys: NoSecrets(), doorKeys: keys, doors: AwayDoors())
        XCTAssertNil(trust.records[pc]?.awayKey, "a list of Build 85")
        XCTAssertTrue(trust.took(AwayKey(number: "n", certificate: Data([1]), at: start), try XCTUnwrap(PCAway(field, now: start)), of: pc))
        let doors = AwayDoors(), again = TrustedPCs(defaults: defaults, keys: NoSecrets(), doorKeys: keys, doors: doors)
        XCTAssertEqual(again.records[pc]?.awayKey, AwayKey(number: "n", certificate: Data([1]), at: start))
        XCTAssertEqual(doors.door(to: pc)?.pin, door, "ready at the start of the app")
        // A new address from the PC counts at once.
        again.heard(PCAway(field.merging(["address": "my-pc.example.net"]) { $1 }, now: start.addingTimeInterval(61)), of: pc)
        XCTAssertEqual(doors.door(to: pc)?.address, "my-pc.example.net")
    }

    // MARK: The page of a PC

    @MainActor
    func testB86ThePageOutside() throws {
        let trust = try trusted(MadeUpKeys()), now = start.addingTimeInterval(5), until = start.addingTimeInterval(43_200)
        let server = SavedWebDAVServer(urlString: "https://192.168.1.50:8443", authKind: .token, username: "", pinnedCertSHA256: pc, isCompanion: true)
        func row(_ change: (inout PCRow) -> Void = { _ in }) -> PCRow {
            var row = PCRow(server: server, fingerprint: pc, title: "Workshop PC")
            row.record = trust.records[pc]
            change(&row)
            return row
        }
        XCTAssertEqual(row().outside(built: true, now: now), .nothing, "never set up")
        XCTAssertTrue(trust.took(AwayKey(number: "n", certificate: Data([1]), at: start), try XCTUnwrap(PCAway(field, now: start)), of: pc))
        XCTAssertEqual(row().outside(built: true, now: now), .shows(until))
        XCTAssertEqual(row().outside(built: false, now: now), .nothing)
        XCTAssertEqual(row { $0.wifi = true }.outside(built: true, now: now), .nothing, "it is here")
        XCTAssertEqual(row { $0.record?.disconnected = true }.outside(built: true, now: now), .nothing)
        XCTAssertEqual(row().outside(built: true, now: until), .mayBeOpen, "its time is over, as far as this iPhone knows")
        trust.outside(.noAnswer, of: pc, now: now)
        XCTAssertEqual(row().outside(built: true, now: now), .didntAnswer)
        XCTAssertEqual(AwayRow(row().record?.away, inUse: false, built: true, now: now), .unanswered)
        trust.outside(.notLetIn, of: pc, now: now)
        XCTAssertEqual(row().outside(built: true, now: now), .turnedAway)
        let line = AwayRow(row().record?.away, inUse: false, built: true, now: now)
        XCTAssertEqual(line, .notSetUp)
        XCTAssertEqual(line.words(atHome: false), "Not set up. You need to be at home.")
        XCTAssertNotNil(trust.records[pc]?.awayKey, "at home the PC says how it really stands")
        // The next answer of the PC counts more, also when it says the same as before.
        trust.heard(PCAway(field, now: now), of: pc)
        XCTAssertEqual(row().outside(built: true, now: now), .shows(now.addingTimeInterval(43_200)))
        XCTAssertEqual(AwayRow(row().record?.away, hasKey: false, inUse: false, built: true, now: now), .notSetUp, "a new iPhone")

        // Open from outside.
        let open = row { $0.away = true }
        XCTAssertEqual(open.inUse, .away)
        XCTAssertTrue(open.here && !open.atHome && !open.canConnect)
        XCTAssertEqual(open.line(), "Away")
        XCTAssertEqual(row { $0.away = true; $0.wifi = true }.inUse, .wifi, "home again")
    }

    /// Somebody opens Away on the PC and leaves, and the iPhone has last heard that it's closed. The PC decides, so it can be tried.
    @MainActor
    func testB86ClosedWhenItWasHeardLastCanBeTried() throws {
        let trust = try trusted(MadeUpKeys()), now = start.addingTimeInterval(5), closed = field.merging(["open": false, "left": 0]) { $1 }
        let server = SavedWebDAVServer(urlString: "https://192.168.1.50:8443", authKind: .token, username: "", pinnedCertSHA256: pc, isCompanion: true)
        func outside() -> PCRow.Outside {
            var row = PCRow(server: server, fingerprint: pc, title: "Workshop PC")
            row.record = trust.records[pc]
            return row.outside(built: true, now: now)
        }
        trust.heard(PCAway(closed, now: start), of: pc)
        XCTAssertEqual(outside(), .nothing, "without a key")
        XCTAssertTrue(trust.took(AwayKey(number: "n", certificate: Data([1]), at: start), try XCTUnwrap(PCAway(closed, now: start)), of: pc))
        XCTAssertEqual(outside(), .mayBeOpen)
        trust.outside(.noAnswer, of: pc, now: now)
        XCTAssertEqual(outside(), .didntAnswer, "and again")
        trust.outside(.notLetIn, of: pc, now: now)
        XCTAssertEqual(outside(), .turnedAway)
        trust.turnOffAway(pc)
        trust.heard(PCAway(closed, now: now.addingTimeInterval(61)), of: pc)
        XCTAssertEqual(outside(), .nothing, "turned off here")
    }

    /// At home the PC is asked how its Away stands, also when nobody opens My devices. An Away that was turned off outside is told to it there.
    @MainActor
    func testB86AtHomeThePCIsAskedAndToldByItself() async throws {
        let trust = try trusted(MadeUpKeys())
        func row(_ change: (inout PCRow) -> Void = { _ in }) -> PCRow {
            var row = PCRow(server: nil, fingerprint: pc, title: "Workshop PC", wifi: true)
            row.record = trust.records[pc]
            change(&row)
            return row
        }
        func round(_ rows: [PCRow]) async -> [String] {
            var calls: [String] = []
            await AwayNews.round(rows, ask: { calls.append("ask " + $0.title) }, tellOff: { calls.append("off " + $0.prefix(1)) })
            return calls
        }
        var calls = await round([row()])
        XCTAssertEqual(calls, [], "never set up")
        XCTAssertTrue(trust.took(AwayKey(number: "n", certificate: Data([1]), at: start), try XCTUnwrap(PCAway(field, now: start)), of: pc))
        calls = await round([row(), row { $0.wifi = false; $0.cable = true }])
        XCTAssertEqual(calls, ["ask Workshop PC", "ask Workshop PC"], "over Wi-Fi and over the cable")
        calls = await round([row { $0.wifi = false }, row { $0.wifi = false; $0.away = true }, row { $0.record?.disconnected = true }])
        XCTAssertEqual(calls, [], "only at home, and only while it is connected")
        XCTAssertNil(row().awayCall(built: false))
        trust.turnOffAway(pc)
        calls = await round([row { $0.wifi = false }])
        XCTAssertEqual(calls, [], "outside nobody can be told")
        calls = await round([row()])
        XCTAssertEqual(calls, ["off A"])
        trust.awayOffWasTold(to: pc)
        calls = await round([row()])
        XCTAssertEqual(calls, [])
    }

    /// What the bar, the sign and My devices go by. An open folder alone doesn't count.
    @MainActor
    func testB86NothingShowsAwayAfterItsEnd() throws {
        let doors = AwayDoors(), trust = try trusted(MadeUpKeys(), doors), now = start.addingTimeInterval(5), until = start.addingTimeInterval(43_200)
        let server = SavedWebDAVServer(urlString: "https://192.168.1.50:8443", authKind: .token, username: "", pinnedCertSHA256: pc, isCompanion: true)
        func setUp(_ number: String) throws {
            XCTAssertTrue(trust.took(AwayKey(number: number, certificate: Data([1]), at: start), try XCTUnwrap(PCAway(field, now: start)), of: pc))
            XCTAssertEqual(trust.awayUntil(pc.lowercased(), now: now), until)
        }
        XCTAssertNil(trust.awayUntil(pc, now: now))
        XCTAssertNil(trust.awayUntil(nil, now: now))
        try setUp("1")
        XCTAssertNil(trust.awayUntil(pc, now: until), "its time is over")
        trust.turnOffAway(pc)
        XCTAssertNil(trust.awayUntil(pc, now: now), "Turn off")
        try setUp("2")
        trust.setDisconnected(true, for: server)
        XCTAssertNil(trust.awayUntil(pc, now: now), "Disconnect")
        trust.setDisconnected(false, for: server)
        XCTAssertEqual(trust.awayUntil(pc, now: now), until, "Connect")
        trust.revoke(server)
        XCTAssertNil(trust.awayUntil(pc, now: now), "Revoke trust")
    }

    /// A folder is open in pane A from outside, and the PC stops answering. Then the PC is opened in pane B too, and that goes wrong.
    @MainActor
    func testB86AFailedTryIsSaidBehindAnOpenPane() throws {
        let doors = AwayDoors(), trust = try trusted(MadeUpKeys(), doors), now = start.addingTimeInterval(5), until = start.addingTimeInterval(43_200)
        let server = SavedWebDAVServer(urlString: "https://192.168.1.50:8443", authKind: .token, username: "", pinnedCertSHA256: pc, isCompanion: true)
        XCTAssertTrue(trust.took(AwayKey(number: "n", certificate: Data([1]), at: start), try XCTUnwrap(PCAway(field, now: start)), of: pc))
        // As the main screen counts the panes. The folder in pane A stays open all the time.
        func row(wifi: Bool = false) throws -> PCRow {
            let away: Set<String> = trust.awayUntil(pc, now: now) == nil ? [] : [pc]
            return try XCTUnwrap(PCRow.list(servers: [server], records: trust.records, cable: nil, link: nil, panes: wifi ? [pc] : [], away: away,
                                            pages: [pc: .init(seen: start, way: "away")], wantsWiFi: { _ in false }).first)
        }
        func line(_ row: PCRow) -> AwayRow { AwayRow(row.record?.away, inUse: row.inUse == .away, built: true, now: now) }
        func asBefore(_ when: String) throws {
            let row = try row()
            XCTAssertEqual(row.inUse, .away, when)
            XCTAssertEqual(row.outside(built: true, now: now), .nothing, when)
            XCTAssertEqual(line(row), .inUse(until), when)
        }
        try asBefore("before")
        XCTAssertFalse(doors.isNews(207, over: .away, from: pc), "nothing new")

        for (no, outside, word) in [(AwayWay.No.noAnswer, PCRow.Outside.didntAnswer, AwayRow.unanswered), (.notLetIn, .turnedAway, .notSetUp)] {
            trust.outside(no, of: pc, now: now)
            let row = try row()
            // `inUse` is what "Connected away from home" and "last seen" go by.
            XCTAssertNil(row.inUse, "\(no)")
            XCTAssertEqual(row.outside(built: true, now: now), outside, "the words and the button")
            XCTAssertEqual(line(row), word)
            XCTAssertTrue(row.line(now: now).hasPrefix("Last seen"), row.line(now: now))
            XCTAssertEqual(AwayWords.again, "Try again away from home")
            // An answer at home, or one that says no, is none of this door.
            XCTAssertFalse(doors.isNews(207, over: .wifi, from: pc))
            XCTAssertFalse(doors.isNews(401, over: .away, from: pc))
            XCTAssertFalse(doors.isNews(207, over: .away, from: door), "another PC")
            // The folder in pane A, or a copy, gets an answer.
            XCTAssertTrue(doors.isNews(207, over: .away, from: pc.lowercased()))
            trust.answersAgain(pc.lowercased())
            try asBefore("\(no), and it answers again")
            XCTAssertFalse(doors.isNews(207, over: .away, from: pc))
        }
        // The same by the page's own question.
        trust.outside(.noAnswer, of: pc, now: now)
        trust.heard(PCAway(field.merging(["left": 43_195]) { $1 }, now: now), of: pc)
        try asBefore("the PC says how it stands")

        // What else can go wrong has its words beside an open folder too: Face ID said no, for example.
        let no = AwayProblem(pc: pc, words: AwayWords.locked), turned = AwayProblem(pc: pc, words: AwayWords.notLetIn, isFromThePC: true)
        XCTAssertTrue(no.shows(on: try row()))
        XCTAssertFalse(no.shows(on: try row(wifi: true)), "at home it doesn't matter")
        XCTAssertFalse(AwayProblem(pc: door, words: "x").shows(on: try row()), "another PC")
        XCTAssertFalse(turned.shows(on: try row()), "it answers, so that is over")
        trust.outside(.noAnswer, of: pc, now: now)
        let silent = try row()
        XCTAssertTrue(turned.shows(on: silent) && no.shows(on: silent))
    }

    // MARK: The lock

    func testB86FaceIDHoldsWhileTheAppIsInFrontAndFifteenMinutesLonger() async throws {
        let person = MadeUpPerson(), time = MadeUpClock()
        let lock = AwayLock(ask: { person.answers() }, clock: { time.now })
        XCTAssertFalse(lock.holds)
        try await lock.open()
        try await lock.open()
        XCTAssertEqual(person.asked, 1)
        time.pass(.seconds(10 * 3600))
        XCTAssertTrue(lock.holds, "in front")
        lock.wentBehind()
        time.pass(.seconds(15 * 60 - 1))
        XCTAssertTrue(lock.holds)
        lock.cameBack()
        lock.wentBehind()
        time.pass(.seconds(15 * 60))
        XCTAssertFalse(lock.holds)
        // Behind nobody can be asked.
        await fails(AwayWords.locked) { try await lock.open(byHand: true) }
        XCTAssertEqual(person.asked, 1)
        lock.cameBack()
        XCTAssertFalse(lock.holds, "coming back alone opens nothing")
        try await lock.open()
        XCTAssertEqual(person.asked, 2)
        lock.close()
        XCTAssertFalse(lock.holds)
    }

    func testB86ANoIsANoUntilSomebodyTapsAgain() async throws {
        let person = MadeUpPerson(), lock = AwayLock(ask: { person.answers() })
        person.answer = .no
        await fails(AwayWords.locked) { try await lock.open() }
        // The small pictures and the next folder don't ask again and again.
        await fails(AwayWords.locked) { try await lock.open() }
        XCTAssertEqual(person.asked, 1)
        person.answer = .noCode
        await fails(AwayWords.noCode) { try await lock.open(byHand: true) }
        person.answer = .yes
        try await lock.open(byHand: true)
        XCTAssertTrue(lock.holds)
        XCTAssertEqual(person.asked, 3)

        // iOS's own question lies over the app for a moment. When it goes, the no still counts.
        lock.close()
        person.answer = .no
        await fails(AwayWords.locked) { try await lock.open() }
        lock.cameBack()
        await fails(AwayWords.locked) { try await lock.open() }
        XCTAssertEqual(person.asked, 4)
        // Away from the app and back: it may ask again.
        lock.wentBehind()
        lock.cameBack()
        await fails(AwayWords.locked) { try await lock.open() }
        XCTAssertEqual(person.asked, 5)
    }

    func testB86ManyAtOnceAskOnce() async throws {
        let person = MadeUpPerson()
        let lock = AwayLock(ask: { try? await Task.sleep(nanoseconds: 50_000_000); return person.answers() })
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 { group.addTask { try await lock.open() } }
            try await group.waitForAll()
        }
        XCTAssertEqual(person.asked, 1)
    }

    /// A copy that began while it was open ends behind, however long it takes. It opens nothing for anybody else.
    func testB86ACopyMayEndBehind() async throws {
        let person = MadeUpPerson(), time = MadeUpClock(), lock = AwayLock(ask: { person.answers() }, clock: { time.now })
        let copy = Copy86(), film = Copy86()
        lock.uses(copy, true)
        XCTAssertFalse(lock.holds || copy.isLet(by: lock), "a copy opens nothing by itself")
        try await lock.open()
        lock.uses(copy, true)
        lock.wentBehind()
        time.pass(.seconds(3600))
        XCTAssertTrue(copy.isLet(by: lock))
        try await copy.opens(lock)
        XCTAssertFalse(lock.holds || film.isLet(by: lock), "only this copy")
        lock.uses(copy, false)
        XCTAssertFalse(copy.isLet(by: lock), "it has ended, and the next copy of the same bar is a new one")
        lock.cameBack()
        XCTAssertFalse(lock.holds)
        XCTAssertEqual(person.asked, 1)
    }

    /// The app comes back after more than 15 minutes while a copy still runs. The copy ends without Face ID. A folder, another PC, a new copy and
    /// a new film need it, and one yes is enough for all of them.
    func testB86AfterFifteenMinutesEverythingNewNeedsFaceID() async throws {
        let person = MadeUpPerson(), time = MadeUpClock(), lock = AwayLock(ask: { person.answers() }, clock: { time.now })
        let copy = Copy86(), new = Copy86()
        try await lock.open()
        lock.uses(copy, true)
        lock.wentBehind()
        time.pass(.seconds(15 * 60))
        lock.uses(new, true)
        XCTAssertFalse(new.isLet(by: lock), "one that begins when the time is over")
        // Behind nobody can be asked. The copy goes on.
        await fails(AwayWords.locked) { try await lock.open() }
        try await copy.opens(lock)
        lock.cameBack()
        XCTAssertFalse(lock.holds, "a folder")
        lock.uses(new, true)
        XCTAssertFalse(new.isLet(by: lock), "a new film")
        XCTAssertTrue(copy.isLet(by: lock))
        try await copy.opens(lock)
        XCTAssertEqual(person.asked, 1, "the copy asks nobody")
        // A no: everything new stays shut, and the copy still ends.
        person.answer = .no
        await fails(AwayWords.locked) { try await lock.open() }
        XCTAssertTrue(copy.isLet(by: lock))
        person.answer = .yes
        try await new.opens(lock, byHand: true)
        lock.uses(new, true)
        XCTAssertTrue(lock.holds && new.isLet(by: lock))
        XCTAssertEqual(person.asked, 3)
        // Shut by hand: for everybody.
        lock.close()
        XCTAssertFalse(lock.holds || copy.isLet(by: lock) || new.isLet(by: lock))
    }

    private func fails(_ words: String, line: UInt = #line, _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("it opened", line: line) } catch { XCTAssertEqual(error.localizedDescription, words, line: line) }
    }

    // MARK: Only look and copy

    func testB86FromOutsideNothingIsChangedOrTakenAway() throws {
        func changes(_ method: String, _ path: String, to: String? = nil, _ headers: [String: String] = [:]) -> Bool {
            var request = URLRequest(url: URL(string: "https://203.0.113.7:28431" + path)!)
            request.httpMethod = method
            if let to { request.setValue("https://203.0.113.7:28431" + to, forHTTPHeaderField: "Destination") }
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            return AwayWay.changes(request)
        }
        let free = ["Overwrite": "F"]
        XCTAssertTrue(changes("DELETE", "/a.txt"))
        XCTAssertTrue(changes("DELETE", "/Photos/.NX-put-x/a.txt"))
        XCTAssertTrue(changes("MOVE", "/a.txt", to: "/b.txt", free))
        XCTAssertTrue(changes("COPY", "/a.txt", to: "/b.txt", free))
        XCTAssertTrue(changes("PUT", "/a.txt", ["X-NX-Dest-Revision": "x"]))
        // A copy's own file that isn't finished gets its name, or it goes.
        XCTAssertFalse(changes("DELETE", "/Photos/.NX-put-1"))
        XCTAssertFalse(changes("MOVE", "/Photos/.NX-put-1", to: "/Photos/a.txt", free))
        XCTAssertTrue(changes("MOVE", "/Photos/.NX-put-1", to: "/Photos/a.txt"), "it would replace")
        XCTAssertTrue(changes("MOVE", "/Photos/.NX-put-1", to: "/Photos/a.txt", ["Overwrite": "F", "X-NX-Dest-Revision": "x"]))
        XCTAssertTrue(changes("MOVE", "/Photos/.NX-put-1", to: "/a.txt", free), "another folder")
        for call in ["clipboard", "companion/update", "phone-key", "pairing/revoke", "diagnostics/report"] { XCTAssertTrue(changes("POST", "/_nx/v1/" + call), call) }
        for (method, path) in [("GET", "/a.txt"), ("PROPFIND", "/"), ("PUT", "/.NX-put-1"), ("MKCOL", "/New"), ("GET", "/_nx/v1/list"), ("POST", "/_nx/v1/upload/init"),
                               ("PUT", "/_nx/v1/upload/1"), ("DELETE", "/_nx/v1/upload/1"), ("POST", "/_nx/v1/copy"), ("DELETE", "/_nx/v1/copy/1"), ("POST", "/_nx/v1/transfer/status")] {
            XCTAssertFalse(changes(method, path), method + " " + path)
        }
    }

    func testB86WhyItDidntWork() {
        func why(_ code: Int, shown: Bool = false, tls: Int? = nil) -> (no: AwayWay.No, isSure: Bool)? {
            AwayWay.meaning(of: NSError(domain: NSURLErrorDomain, code: code, userInfo: tls.map { [NSUnderlyingErrorKey: NSError(domain: "x", code: -1200, userInfo: ["_kCFStreamErrorCodeKey": $0])] } ?? [:]),
                            wasShown: shown)
        }
        // -1001 no answer in time, -1004 can't connect: the same with and without the key.
        for code in [-1001, -1004] { for shown in [false, true] { XCTAssertEqual(why(code, shown: shown)?.no, .noAnswer) } }
        XCTAssertNil(why(-1009), "this iPhone has no internet, and iOS has the words for that")
        // The PC doesn’t want this key.
        XCTAssertTrue(why(NSURLErrorClientCertificateRejected).map { $0.no == .notLetIn && $0.isSure } ?? false)
        XCTAssertTrue(why(-1200, shown: true, tls: -9832).map { $0.no == .notLetIn && $0.isSure } ?? false, "access denied")
        // The line breaks: before the key was shown nobody has said no, and after that it isn't sure.
        XCTAssertEqual(why(-1005)?.no, .noAnswer)
        XCTAssertTrue(why(-1005, shown: true).map { $0.no == .notLetIn && !$0.isSure } ?? false)
        XCTAssertTrue(why(-1200, shown: true, tls: -9802).map { !$0.isSure } ?? false)
        // Behind the lock.
        XCTAssertEqual(AwayWay.meaning(of: ExplorerError("x", status: 401, why: .wrongPassword), wasShown: true)?.no, .notLetIn)
        XCTAssertNil(AwayWay.meaning(of: ExplorerError("x", status: 500), wasShown: true))
        XCTAssertEqual(AwayWay.Refused(no: .noAnswer, isSure: true).localizedDescription, AwayWords.noAnswer)
        XCTAssertEqual(AwayWay.Refused(no: .notLetIn, isSure: true).localizedDescription, AwayWords.notLetIn)
    }

    // MARK: "http://"

    func testB86WhatIsAtHome() {
        for home in ["192.168.1.50", "10.0.0.1", "172.16.0.1", "172.31.255.255", "169.254.7.7", "127.0.0.1", "localhost", "100.64.0.1", "nas", "NAS", "my-pc.local", "my-pc.local.",
                     "[::1]", "::1", "[fe80::1%25en0]", "fe80::1%en0", "fd12:3456::1", "::ffff:192.168.1.50"] {
            XCTAssertTrue(PlainHTTP.isAtHome(home), home)
        }
        for away in ["203.0.113.7", "8.8.8.8", "172.32.0.1", "172.15.0.1", "192.167.1.1", "100.63.0.1", "100.128.0.1", "169.253.0.1", "11.0.0.1", "example.com", "my-pc.example.net",
                     "192.168.1.50.example.com", "10.example.com", "2001:db8::1", "[2001:db8::1]", "::ffff:8.8.8.8", "", ".", "nas..local",
                     // Other ways to write an address.
                     "3232235777", "0x8080808", "8.8", "010.0.0.1", "192.168.1.050", "0xC0.0xA8.1.1", "192.168.1.256"] {
            XCTAssertFalse(PlainHTTP.isAtHome(away), away)
        }
        XCTAssertFalse(PlainHTTP.isAtHome(nil))
    }

    func testB86HTTPGoesOnlyHome() {
        func may(_ text: String) -> Bool { PlainHTTP.mayGo(to: URL(string: text)) }
        XCTAssertTrue(may("http://192.168.1.50:8080/dav") && may("http://nas/dav") && may("https://203.0.113.7") && may("https://example.com/dav"))
        XCTAssertFalse(may("http://203.0.113.7:8080") || may("HTTP://example.com/dav") || may("http://user:secret@example.com"))
        XCTAssertFalse(PlainHTTP.refused.contains("ATS"), "words for a person")
    }
}

// MARK: - Made up

private final class NoSecrets: TrustKeyStoring {
    func set(_ secret: String, account: String) -> Bool { true }
    func get(account: String) -> String? { nil }
    func remove(account: String) {}
}

private final class MadeUpKeys: AwayKeyStoring, @unchecked Sendable {
    static let publicKey = "04" + String(repeating: "ab", count: 64)
    var numbers = Set<String>()
    var kept: [String: Data] = [:]
    var takesNone = false
    func make(_ number: String) throws -> String { numbers.insert(number); return Self.publicKey }
    func keep(_ certificate: Data, _ number: String) throws {
        guard !takesNone, numbers.contains(number) else { throw ExplorerError(AwayWords.tryAgain, why: .certificate) }
        kept[number] = certificate
    }
    func remove(_ number: String) { numbers.remove(number); kept[number] = nil }
    func keepOnly(_ list: Set<String>) { numbers.formIntersection(list) }
}

/// Answers in order. "done" works, unless `atTheEnd` says otherwise, and the ends always do.
@MainActor
private final class MadeUpPC {
    /// `noAnswer`: the question never arrives. `answerLost`: the PC hears it and does it, and only its answer gets lost.
    enum Answer { case waiting, no, yes, unknown, noAnswer, answerLost, status(Int) }
    static let certificate = Data([7, 7, 7])
    var answers: [Answer] = []
    /// The answers to "done".
    var atTheEnd: [Answer] = []
    private(set) var heard: [AwayKeyStep] = []
    /// The numbers of the keys that open this PC, as `Companion/src/trust.rs` keeps them: the new one from the yes on, the older one until "done".
    private(set) var opens: [String] = []
    /// Nobody can reach it now.
    var isGone = false
    private let field: [String: Any]
    init(_ field: [String: Any]) { self.field = field }
    var words: [String] { heard.map { $0.method + " " + $0.path } }
    func forget() { heard = [] }

    func hears(_ step: AwayKeyStep) throws -> AwayKeyAnswer {
        if isGone { throw URLError(.timedOut) }
        heard.append(step)
        switch step {
        case let .done(number):
            let one = atTheEnd.isEmpty ? nil : atTheEnd.removeFirst()
            switch one {
            case nil, .answerLost?: if opens.last == number { opens = [number] }
            default: break
            }
            return try one.map { try answer($0, number) } ?? AwayKeyAnswer(state: .done)
        case let .cancel(number):
            if opens.last == number { opens.removeLast() }
            return AwayKeyAnswer(state: .cancelled)
        case .turnOff:
            opens = []
            return AwayKeyAnswer(state: .off)
        case let .ask(number, _), let .look(number): return answers.isEmpty ? AwayKeyAnswer(state: .unknown) : try answer(answers.removeFirst(), number)
        }
    }
    private func answer(_ one: Answer, _ number: String) throws -> AwayKeyAnswer {
        switch one {
        case .waiting: return AwayKeyAnswer(state: .waiting)
        case .no: return AwayKeyAnswer(state: .no)
        case .unknown: return AwayKeyAnswer(state: .unknown)
        case .yes:
            if opens.last != number { opens.append(number) }
            return AwayKeyAnswer(state: .yes, certificate: Self.certificate, away: PCAway(field))
        case .noAnswer, .answerLost: throw URLError(.timedOut)
        case let .status(code): throw ExplorerError(AwayWords.tryAgain, status: code, why: .refused)
        }
    }
}

/// A copy or a film, as the lock knows it.
private final class Copy86: Sendable {
    func isLet(by lock: AwayLock) -> Bool { AwayLock.$user.withValue(ObjectIdentifier(self)) { lock.lets } }
    func opens(_ lock: AwayLock, byHand: Bool = false) async throws { try await AwayLock.$user.withValue(ObjectIdentifier(self)) { try await lock.open(byHand: byHand) } }
}

private final class MadeUpPerson: @unchecked Sendable {
    private let lock = NSLock()
    private var said = AwayLock.Answer.yes, times = 0
    var answer: AwayLock.Answer {
        get { lock.withLock { said } }
        set { lock.withLock { said = newValue } }
    }
    var asked: Int { lock.withLock { times } }
    func answers() -> AwayLock.Answer { lock.withLock { times += 1; return said } }
}

private final class MadeUpClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { time } }
    func pass(_ more: Duration) { lock.withLock { time = time.advanced(by: more) } }
}
