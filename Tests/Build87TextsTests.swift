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
