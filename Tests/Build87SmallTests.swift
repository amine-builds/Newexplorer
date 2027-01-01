import XCTest
@testable import Newexplorer

/// Build 87: the small ones.
@MainActor
final class Build87SmallTests: XCTestCase {
    func testB87TheBarHasOnlyWhatCanDoSomething() {
        for ticked in [false, true] { for canCut in [false, true] { for canSend in [false, true] { for waits in [false, true] { for takes in [false, true] {
            let bar = PaneBarButtons(ticked: ticked, canCut: canCut, canSend: canSend, waits: waits, takes: takes)
            let name = "ticked \(ticked), canCut \(canCut), canSend \(canSend), waits \(waits), takes \(takes)"
            XCTAssertEqual(bar.copy, ticked, name)
            XCTAssertEqual(bar.cut, ticked && canCut, name)
            XCTAssertEqual(bar.send, ticked && canSend, name)
            XCTAssertEqual(bar.paste, waits && takes, name)
            XCTAssertEqual(bar.isThere, ticked || waits && takes, name)
        } } } } }
    }

    /// Compare says A and B, and A is first, from whichever pane it was opened.
    func testB87CompareSaysAAndBAndAIsFirst() {
        let a = Pane(label: "A"), b = Pane(label: "B"), third = Pane(label: "extra.2"), tenth = Pane(label: "extra.9")
        XCTAssertEqual([a, b, third, tenth].map { PaneCompareRequest.letter($0.label) }, ["A", "B", "3", "10"])
        for (one, other, first) in [(a, b, a), (b, a, a), (third, a, a), (a, third, a), (third, b, b), (tenth, third, third), (third, tenth, third)] {
            let request = PaneCompareRequest(one, other)
            XCTAssertTrue(request.left === first, "\(one.label) with \(other.label)")
            XCTAssertTrue(request.right === (first === one ? other : one))
        }
        let all: [PaneCompareStatus] = [.onlyLeft, .onlyRight, .newerLeft, .newerRight, .differentSize, .identical]
        XCTAssertEqual(all.map { $0.badge("A", "3") }, ["Only in A", "Only in 3", "Newer in A", "Newer in 3", "Size differs", "Identical"])
    }
}
