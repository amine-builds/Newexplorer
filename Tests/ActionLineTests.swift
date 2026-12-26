import XCTest
@testable import Newexplorer

// Fix 12 (build 49): file actions wait their turn and start in the order they came.
@MainActor final class ActionLineTests: XCTestCase {
    @MainActor private final class Board {
        var busy = true
        var order: [String] = []
        var looks: [String] = []
    }

    /// Gives everybody a turn, and waits up to 5 seconds until it is so.
    private func settle(until done: () -> Bool = { true }) async {
        for _ in 0..<20 { await Task.yield() }
        for _ in 0..<500 where !done() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    func testNothingRunningStartsAtOnce() async {
        let line = ActionLine()
        await line.turn { false }
        XCTAssertEqual(line.waiting, 0)
    }

    func testWaitingActionsStartInOrder() async {
        let line = ActionLine()
        let board = Board()
        var tasks: [Task<Void, Never>] = []
        for name in ["1", "2", "3", "4"] {
            tasks.append(Task { @MainActor in
                await line.turn { board.busy }
                board.busy = true
                board.order.append(name)
            })
            await settle { line.waiting == tasks.count }
        }
        XCTAssertEqual(line.waiting, 4)
        XCTAssertEqual(board.order, [])
        // Each finished action frees the app and wakes the next one; extra wakes don't let anyone overtake.
        for count in 1...4 {
            board.busy = false
            line.wake()
            line.wake()
            await settle { board.order.count >= count }
            XCTAssertEqual(board.order, Array(["1", "2", "3", "4"].prefix(count)))
        }
        for task in tasks { await task.value }
        XCTAssertEqual(line.waiting, 0)
    }

    /// The app can wake the line twice after an action: at its end and when `working` changes. Two woken actions could go on
    /// in the wrong order, so the second wake wakes nobody.
    func testTwoWakesInARowWakeOnlyTheFirst() async {
        let line = ActionLine()
        let board = Board()
        let a = Task { @MainActor in
            await line.turn { board.looks.append("a"); return board.busy }
            board.busy = true
        }
        await settle { line.waiting == 1 }
        let b = Task { @MainActor in await line.turn { board.looks.append("b"); return board.busy } }
        await settle { line.waiting == 2 }
        board.looks = []
        board.busy = false
        line.wake()
        line.wake()
        await settle { !board.looks.isEmpty }
        XCTAssertEqual(board.looks, ["a"])
        board.busy = false
        line.wake()
        await a.value
        await b.value
        XCTAssertEqual(board.looks.last, "b")
    }

    func testWokenTooEarlyKeepsItsPlace() async {
        let line = ActionLine()
        let board = Board()
        let a = Task { @MainActor in await line.turn { board.busy }; board.order.append("a") }
        await settle()
        let b = Task { @MainActor in await line.turn { board.busy }; board.order.append("b") }
        await settle()
        // Woken while still busy: "a" checks, finds the app busy and goes back to the front.
        line.wake()
        await settle()
        XCTAssertEqual(board.order, [])
        board.busy = false
        line.wake()
        await settle()
        XCTAssertEqual(board.order.first, "a")
        line.wake()
        await a.value
        await b.value
        XCTAssertEqual(board.order, ["a", "b"])
    }
}
