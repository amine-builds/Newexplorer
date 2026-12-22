import XCTest
@testable import Newexplorer

/// Build 80: the iPhone's parts of NX080-05 (Send report), NX080-06 (Find the best setting) and NX080-07.
@MainActor
final class Build80AppTests: XCTestCase {
    private final class CountingCenter: TransferNotificationCenter {
        var asked = 0
        func requestAuthorization() async -> Bool { asked += 1; return true }
        func isAuthorized() async -> Bool { true }
        func post(identifier: String, content: TransferNotificationContent) async {}
    }

    /// NX080-07: `startedAt` was set inside the task, so a batch paused right after its start looked very old and
    /// iOS asked about notifications at once.
    func testABatchPausedRightAfterItsStartDoesntAsk() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let target = base.appendingPathComponent("Target")
        try Files.fm.createDirectory(at: target, withIntermediateDirectories: false)
        try Data("one".utf8).write(to: base.appendingPathComponent("a.txt"))
        try Data("two".utf8).write(to: base.appendingPathComponent("b.txt"))
        let items = [Entry(id: "a.txt", name: "a.txt", isFolder: false, bytes: 3, date: nil),
                     Entry(id: "b.txt", name: "b.txt", isFolder: false, bytes: 3, date: nil)]
        let fake = CountingCenter()
        let defaults = UserDefaults(suiteName: "B80-ask-" + UUID().uuidString)!
        let center = TransferCenter(notifications: TransferNotifications(center: fake, defaults: defaults, inForeground: { true }))
        let done = expectation(description: "batch finished")
        center.start(items, from: .local(base), to: .local(target), move: false) { _ in done.fulfill() }
        XCTAssertNotNil(center.pauseLabel)
        center.pauseAfterItem()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(fake.asked, 0, "a copy that has just started isn't old")
        XCTAssertFalse(defaults.bool(forKey: TransferNotifications.askedKey))
        center.resumeBatch()
        center.cancel()
        await fulfillment(of: [done], timeout: 20)
        XCTAssertEqual(fake.asked, 0)
    }
}
