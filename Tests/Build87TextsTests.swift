import XCTest
@testable import Newexplorer

/// Build 87: the last texts of both directions. Ten in each, one hour, only in memory.
@MainActor
final class Build87TextsTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func number(_ n: Int) -> String { "0123456789abcd\(100 + n)" }

    func testB87ElevenTextsLeaveTheLastTenInEachDirection() {
        let texts = TextsFromPCs()
        for n in 0..<11 { texts.receive(number(n), text: "in \(n)", from: n % 2 == 0 ? "A" : "B", now: start.addingTimeInterval(Double(n))) }
        for n in 20..<31 { texts.sent(number(n), text: "out \(n)", to: "A", now: start.addingTimeInterval(Double(n))) }
        XCTAssertEqual(texts.list.filter { !$0.isMine }.map(\.text), (1...10).reversed().map { "in \($0)" })
        XCTAssertEqual(texts.list.filter(\.isMine).map(\.text), (21...30).reversed().map { "out \($0)" })
        XCTAssertEqual(texts.list.first?.text, "out 30", "the newest one first")
        // Two PCs: each one's newest is new, and nothing that this iPhone sent is.
        XCTAssertEqual(texts.items.mapValues(\.text), ["A": "in 10", "B": "in 9"])
        texts.sent(number(30), text: "out 30", to: "A", now: start)
        XCTAssertEqual(texts.list.count, 20, "sent once")
    }

    func testB87ATextStaysForOneHourAlsoAfterCopy() {
        let texts = TextsFromPCs()
        texts.receive(number(1), text: "one", from: "A", now: start)
        texts.sent(number(2), text: "two", to: "A", now: start.addingTimeInterval(60))
        XCTAssertTrue(texts.hasNews)
        texts.taken(number(1))
        XCTAssertFalse(texts.hasNews)
        XCTAssertEqual(texts.list.count, 2, "it can be copied again")
        texts.expire(now: start.addingTimeInterval(3599))
        XCTAssertEqual(texts.list.count, 2)
        texts.expire(now: start.addingTimeInterval(3600))
        XCTAssertEqual(texts.list.map(\.text), ["two"])
        // A clock that was set back doesn't keep one for longer.
        texts.expire(now: start.addingTimeInterval(-3600))
        XCTAssertTrue(texts.list.isEmpty)
    }

    func testB87AnOlderTextDoesntComeIntoTheBarAfterCopy() {
        let texts = TextsFromPCs()
        for n in 1...3 { texts.receive(number(n), text: "A \(n)", from: "A", now: start.addingTimeInterval(Double(n))) }
        texts.receive(number(4), text: "B 4", from: "B", now: start.addingTimeInterval(4))
        // An older one that was copied in the list takes nothing from the newest one.
        texts.taken(number(2))
        XCTAssertEqual(texts.items.mapValues(\.text), ["A": "A 3", "B": "B 4"])
        texts.taken(number(3))
        XCTAssertEqual(texts.items.mapValues(\.text), ["B": "B 4"], "each PC for itself")
        // What this iPhone sends changes nothing about it.
        texts.sent(number(5), text: "mine", to: "B", now: start.addingTimeInterval(5))
        XCTAssertEqual(texts.items.mapValues(\.text), ["B": "B 4"])
        texts.taken(number(4))
        XCTAssertTrue(texts.items.isEmpty)
        XCTAssertEqual(texts.list.map(\.text), ["mine", "B 4", "A 3", "A 2", "A 1"], "all of them can still be copied there")
        XCTAssertTrue(texts.hasNews, "the sign stays: nobody has seen A 1")
        // The next one comes as always.
        texts.receive(number(6), text: "A 6", from: "A", now: start.addingTimeInterval(6))
        XCTAssertEqual(texts.items.mapValues(\.text), ["A": "A 6"])
        texts.seen()
        XCTAssertTrue(texts.items.isEmpty && !texts.hasNews)
    }

    func testB87ClearAndTheEndOfTheTrustTakeThemAtOnce() {
        let texts = TextsFromPCs()
        texts.receive(number(1), text: "from A", from: "A", now: start)
        texts.receive(number(2), text: "from B", from: "B", now: start)
        texts.sent(number(3), text: "to A", to: "A", now: start)
        texts.keep(["B"])
        XCTAssertEqual(texts.list.map(\.text), ["from B"], "both directions of the PC that isn't trusted any more")
        texts.seen()
        XCTAssertFalse(texts.hasNews)
        texts.clear()
        XCTAssertTrue(texts.list.isEmpty)
        XCTAssertFalse(texts.receive(number(2), text: "from B", from: "B", now: start), "the PC tries again after a lost answer")
        XCTAssertTrue(texts.list.isEmpty)
    }

    func testB87OnePCIsChosenAlreadyAndWithSeveralSomebodyChooses() {
        XCTAssertNil(TextTarget.chosen(nil, asked: nil, here: []))
        XCTAssertEqual(TextTarget.chosen(nil, asked: nil, here: ["A"]), "A")
        XCTAssertNil(TextTarget.chosen(nil, asked: nil, here: ["A", "B"]))
        XCTAssertEqual(TextTarget.chosen("B", asked: nil, here: ["A", "B"]), "B")
        // The chosen one has gone: nobody else gets the text by that, also not the only one that is left.
        XCTAssertNil(TextTarget.chosen("B", asked: nil, here: ["A"]))
        XCTAssertNil(TextTarget.chosen("B", asked: nil, here: ["A", "C"]))
        // From the page of a PC only that one, also while another one is here.
        XCTAssertEqual(TextTarget.chosen(nil, asked: "B", here: ["A", "B"]), "B")
        XCTAssertNil(TextTarget.chosen(nil, asked: "B", here: ["A"]))
    }
}
