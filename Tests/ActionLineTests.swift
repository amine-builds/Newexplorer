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

    func testNestedDeleteWaitsForZIP() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let folder = base.appendingPathComponent("Folder"), nested = folder.appendingPathComponent("Inside")
        try Files.fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("note.txt"), bytes = Data("inside".utf8)
        try bytes.write(to: file)
        let row = Entry(id: "note.txt", name: "note.txt", isFolder: false, bytes: Int64(bytes.count), date: nil)
        let line = ActionLine(), center = BackgroundOpCenter(), board = Board()
        let (gate, release) = AsyncStream<Void>.makeStream()
        center.start(title: "Compressing", doing: .zip, reportsCommit: true, zipLine: line, work: {
            for await _ in gate {}
            _ = try Files.zip([folder], named: "Saved", in: base)
        }, onSuccess: { board.order.append("zip") }, onFailure: { _ in board.order.append("failed") })
        let deletion = Task { @MainActor in
            await line.turn { false }
            defer { board.order.append("delete") }
            try await FileActions.perform(.delete([row]), at: .local(nested))
        }
        // The reader has not enumerated the subfolder yet. Even an unrelated wake must leave the file there.
        await settle { line.waiting == 1 || !board.order.isEmpty }
        line.wake()
        await settle()
        XCTAssertEqual(line.waiting, 1)
        XCTAssertTrue(Files.fm.fileExists(atPath: file.path))
        release.finish()
        try await deletion.value
        await settle { !center.running }
        XCTAssertEqual(board.order, ["zip", "delete"])
        XCTAssertFalse(Files.fm.fileExists(atPath: file.path))
        let output = try ArchiveTools.extract(base.appendingPathComponent("Saved.zip"))
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Folder/Inside/note.txt")), bytes)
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
