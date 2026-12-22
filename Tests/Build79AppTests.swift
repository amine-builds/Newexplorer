import Foundation
import XCTest
@testable import Newexplorer

/// Build 79: a batch that pauses between its items, the screen kept awake by hand, a PC save that is cancelled here, where
/// browsing starts, and tests that say why they ended.
@MainActor
final class Build79AppTests: XCTestCase {
    private func wakeLock() -> ScreenWakeLock {
        ScreenWakeLock(defaults: UserDefaults(suiteName: "B79-wake-" + UUID().uuidString)!, applyIdleTimer: { _ in })
    }
    private func until(_ what: String, seconds: TimeInterval = 15, _ ready: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !ready() && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(ready(), what)
    }

    // MARK: 10: Keep screen awake

    func testKeepingAwakeByHandAndByATransferAreApart() throws {
        let suite = "B79-manual-" + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var applied: [Bool] = []
        let lock = ScreenWakeLock(defaults: defaults) { applied.append($0) }
        XCTAssertFalse(lock.manual, "off at every start")
        lock.manual = true
        XCTAssertTrue(lock.isKeepingAwake && applied.last == true)
        // Turning the automatic part off doesn't take it away.
        lock.enabled = false
        XCTAssertTrue(lock.isKeepingAwake)
        // Turned off by hand while a transfer runs: the transfer still keeps the screen on.
        lock.enabled = true
        let token = lock.acquire()
        lock.manual = false
        XCTAssertTrue(lock.isKeepingAwake)
        lock.release(token)
        XCTAssertFalse(lock.isKeepingAwake)
        XCTAssertEqual(applied.last, false)
        // Leaving the app ends it, and the transfer's part stays.
        lock.manual = true
        let other = lock.acquire()
        lock.leftScreen()
        XCTAssertFalse(lock.manual)
        XCTAssertTrue(lock.isKeepingAwake)
        lock.release(other)
        XCTAssertFalse(lock.isKeepingAwake)
        lock.manual = true
        XCTAssertFalse(ScreenWakeLock(defaults: defaults, applyIdleTimer: { _ in }).manual, "never saved")
    }

    // MARK: 06: a batch pauses between its items

    /// Three small files and an empty folder to copy them to.
    private func batch() throws -> (base: URL, target: URL, items: [Entry]) {
        let base = try Files.workspace(), target = base.appendingPathComponent("Target")
        try Files.fm.createDirectory(at: target, withIntermediateDirectories: false)
        let items = try ["a.txt", "b.txt", "c.txt"].map { name -> Entry in
            try Data(name.utf8).write(to: base.appendingPathComponent(name))
            return Entry(id: name, name: name, isFolder: false, bytes: 5, date: nil)
        }
        return (base, target, items)
    }
    private func names(_ folder: URL) -> Set<String> { Set((try? Files.fm.contentsOfDirectory(atPath: folder.path)) ?? []) }

    func testAPausedBatchStartsNothingAndGoesOnFromTheNextItem() async throws {
        let (base, target, items) = try batch()
        defer { try? Files.fm.removeItem(at: base) }
        let center = TransferCenter(), awake = ScreenWakeLock.shared.activeCount
        let done = expectation(description: "the batch ended"), started = Date()
        var report: TransferCenter.Report?
        center.start(items, from: .local(base), to: .local(target), move: false) { report = $0; done.fulfill() }
        XCTAssertEqual(center.pauseLabel, "Pause after this item")
        XCTAssertEqual(ScreenWakeLock.shared.activeCount, awake + 1)
        center.pauseAfterItem()
        XCTAssertEqual(center.batchPause, .asked)
        XCTAssertNil(center.pauseLabel)
        await until("it pauses") { center.batchPause == .paused }
        // The item that ran is finished, and nothing of the next one has begun.
        XCTAssertEqual(names(target), ["a.txt"])
        XCTAssertTrue(center.running && !center.moving)
        XCTAssertEqual(ScreenWakeLock.shared.activeCount, awake, "the screen may lock")
        XCTAssertTrue(center.title.hasPrefix("Paused · 1 of 3"), center.title)
        XCTAssertTrue(center.timing.contains("Closing NewExplorer ends it"), center.timing)
        // iOS running out of time has nothing to stop.
        center.cancel(origin: .system)
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(center.batchPause, .paused)
        XCTAssertEqual(names(target), ["a.txt"])
        center.resumeBatch()
        await fulfillment(of: [done], timeout: 20)
        XCTAssertEqual(report?.done, 3)
        XCTAssertEqual(report?.cancelled, false)
        XCTAssertLessThan(try XCTUnwrap(report?.elapsed), Date().timeIntervalSince(started) - 0.6, "the pause counts for no speed")
        XCTAssertEqual(names(target), ["a.txt", "b.txt", "c.txt"])
        XCTAssertEqual(center.batchPause, .none)
        await until("the wake token is let go") { ScreenWakeLock.shared.activeCount == awake }
    }

    func testCancellingAPausedMoveKeepsWhatIsLeftWhereItWas() async throws {
        let (base, target, items) = try batch()
        defer { try? Files.fm.removeItem(at: base) }
        let center = TransferCenter(), done = expectation(description: "the batch ended")
        var report: TransferCenter.Report?
        center.start(items, from: .local(base), to: .local(target), move: true) { report = $0; done.fulfill() }
        center.pauseAfterItem()
        await until("it pauses") { center.batchPause == .paused }
        center.cancel()
        await fulfillment(of: [done], timeout: 20)
        XCTAssertEqual(report?.cancelled, true)
        XCTAssertEqual(report?.finished, 1)
        XCTAssertEqual(names(target), ["a.txt"])
        XCTAssertEqual(names(base), ["Target", "b.txt", "c.txt"])
        XCTAssertFalse(center.running)
    }

    func testAPauseCanBeTakenBackAndTheLastItemOffersNone() async throws {
        let (base, target, items) = try batch()
        defer { try? Files.fm.removeItem(at: base) }
        let center = TransferCenter(), done = expectation(description: "the batch ended")
        center.start(items, from: .local(base), to: .local(target), move: false) { _ in done.fulfill() }
        center.pauseAfterItem()
        center.resumeBatch()
        XCTAssertEqual(center.batchPause, .none)
        await fulfillment(of: [done], timeout: 20)
        XCTAssertEqual(names(target).count, 3)

        let single = expectation(description: "one item"), other = base.appendingPathComponent("Other")
        try Files.fm.createDirectory(at: other, withIntermediateDirectories: false)
        center.start([items[0]], from: .local(base), to: .local(other), move: false) { _ in single.fulfill() }
        XCTAssertNil(center.pauseLabel, "there is no next item to wait before")
        center.pauseAfterItem()
        XCTAssertEqual(center.batchPause, .none)
        center.cancel()
        await fulfillment(of: [single], timeout: 20)
    }

    private final class FakeTask: ContinuedTransferTask {
        var titles: [String] = [], finished: [Bool] = []
        func report(completed: Int64, total: Int64) {}
        func retitle(_ title: String, subtitle: String) { titles.append(title) }
        func finish(success: Bool) { finished.append(success) }
    }
    private final class FakeScheduler: ContinuedTaskScheduler {
        var launch: [@MainActor (ContinuedTransferTask) -> Void] = [], expire: [@MainActor () -> Void] = [], cancelled = 0
        func submit(id: String, title: String, subtitle: String, launched: @escaping @MainActor (ContinuedTransferTask) -> Void,
                    expired: @escaping @MainActor () -> Void) -> Bool {
            launch.append(launched)
            expire.append(expired)
            return true
        }
        func cancel(id: String) { cancelled += 1 }
    }

    func testAPauseGivesTheBackgroundTimeBackAndAsksAgain() {
        let scheduler = FakeScheduler(), task = FakeTask()
        let background = BackgroundTransfer(scheduler: scheduler, identifierPrefix: "com.example.app.transfer", useGracePeriod: false)
        var stops = 0
        background.begin(title: "Copying…", onExpire: { stops += 1 })
        scheduler.launch[0](task)
        background.pause(title: "Paused", subtitle: "Open NewExplorer to resume")
        XCTAssertEqual(task.titles.last, "Paused")
        XCTAssertEqual(task.finished, [true])
        XCTAssertFalse(background.isHoldingTask)
        scheduler.expire[0]()
        XCTAssertEqual(stops, 0, "its time running out ends nothing now")
        background.begin(title: "Copying…", onExpire: { stops += 1 })
        XCTAssertEqual(scheduler.launch.count, 2)
        scheduler.expire[1]()
        XCTAssertEqual(stops, 1)
        // Paused before iOS started it: the request is taken back.
        background.begin(title: "Copying…", onExpire: {})
        background.pause(title: "Paused", subtitle: "")
        XCTAssertEqual(scheduler.cancelled, 1)
    }

    // MARK: 01: the one place every search runs

    func testTheSearchCanBeCancelledAndStopsWhenTheAppIsLeft() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        for name in ["one.bin", "two.bin"] {
            let url = base.appendingPathComponent(name)
            try Data([1]).write(to: url)
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: 1 << 30)
            try file.close()
        }
        let center = BackgroundOpCenter()
        var found = 0, messages: [String] = []
        center.search([ScanRoot(url: base)], title: "Checking…", onSuccess: { _ in found += 1 }, onFailure: { messages.append($0) })
        XCTAssertNotNil(center.status, "it says what it does from the start")
        center.cancel()
        await until("the worker ended") { !center.running }
        XCTAssertEqual(found, 0)
        XCTAssertTrue(messages.isEmpty, "a Cancel is no error")

        center.search([ScanRoot(url: base)], title: "Checking…", onSuccess: { _ in found += 1 }, onFailure: { messages.append($0) })
        center.leftApp()
        await until("the worker ended") { !center.running }
        XCTAssertEqual(found, 0)
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages.first?.contains("interrupted") == true, messages.first ?? "")
        XCTAssertNil(center.status)
        // Other work goes on outside the app, as before.
        var ended = false
        center.start(title: "Zip", work: { try await Task.sleep(nanoseconds: 50_000_000) }, onSuccess: { ended = true })
        center.leftApp()
        await until("it finished") { ended }
    }

    // MARK: 04: a Save to PC is cancelled on the iPhone

    func testASaveKeepsItsCancelWhenASendStartsAndIsAnswered() async throws {
        let lock = wakeLock(), bridge = USBBridgeService(wakeLock: lock)
        let settings = USBSettings.shared, original = settings.wifiLink
        settings.wifiLink = false
        defer { bridge.stopAll(); settings.wifiLink = original }
        try bridge.start(iphonePort: 0, reversePort: 0)
        let base = "http://127.0.0.1:\(bridge.iphonePort)/_nx_usb/", pin = bridge.pairingPin
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        let job = NXDiagnostics.newID()
        func call(_ method: String, _ path: String, _ query: [String: String] = [:]) async throws -> (Int, [String: Any]) {
            var parts = try XCTUnwrap(URLComponents(string: base + path))
            if !query.isEmpty { parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
            var request = URLRequest(url: try XCTUnwrap(parts.url))
            request.httpMethod = method
            request.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
            let (data, response) = try await client.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
        }
        func save(_ number: Int, _ state: String, reason: String = "") -> [String: String] {
            ["id": job, "started": "5", "name": "film.mov", "index": "1", "count": "1", "bytes": "10", "total": "100", "speed": "1",
             "state": state, "attempt": "0", "report": String(number), "control": "1", "saved": "0", "reason": reason, "cancel": ""]
        }
        let caps = try await call("GET", "caps").1
        XCTAssertTrue((caps["features"] as? [String])?.contains("save-control-v1") == true, "\(caps)")

        var answer = try await call("POST", "transfer-status", save(1, "copying"))
        XCTAssertEqual(answer.0, 200)
        XCTAssertEqual(answer.1["job"] as? String, job)
        XCTAssertNil(answer.1["cancel"])
        await until("its bar") { bridge.pcSaves.first?.canCancel == true }
        XCTAssertTrue(bridge.holdsWakeToken && bridge.pcCopying)
        XCTAssertNil(bridge.pcTransfer, "it has a bar of its own")

        // A send to this iPhone starts and ends meanwhile. Before Build 79 that took the save's bar away for good.
        let send = ["id": "send1", "started": "1", "name": "b", "index": "1", "count": "1", "bytes": "1", "total": "1", "speed": "1",
                    "direction": "PC to iPhone"]
        _ = try await call("POST", "transfer-status", send.merging(["state": "copying"]) { $1 })
        _ = try await call("POST", "transfer-status", send.merging(["state": "done"]) { $1 })
        _ = try await call("POST", "transfer-status", save(2, "copying"))
        await until("the send's bar") { bridge.pcTransfer != nil }
        XCTAssertEqual(bridge.pcSaves.count, 1)

        bridge.cancelPCSave(job)
        XCTAssertEqual(bridge.pcSaves.first?.line, "Cancelling…")
        answer = try await call("POST", "transfer-status", save(3, "copying"))
        let id = try XCTUnwrap(answer.1["cancel"] as? String)
        XCTAssertTrue(NXDiagnostics.validID(id))
        // Another job never gets it.
        var other = save(1, "copying")
        other["id"] = NXDiagnostics.newID()
        let stranger = try await call("POST", "transfer-status", other).1
        XCTAssertNil(stranger["cancel"])
        answer = try await call("POST", "transfer-status", save(4, "cancelled"))
        XCTAssertEqual(answer.1["last"] as? Bool, true)
        await until("how it ended") { bridge.pcSaves.first { $0.id == job }?.line == "Cancelled" }
        bridge.stopAll()
        XCTAssertTrue(bridge.pcSaves.isEmpty)
        XCTAssertEqual(lock.activeCount, 0)
    }

    // MARK: 05: where browsing starts

    func testBrowsingStartsInOnMyIPhoneOnlyOnceAFolderWasAdded() async throws {
        let base = try Files.workspace(), folder = base.appendingPathComponent("Game app/Documents")
        try Files.fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let settings = USBSettings.shared, original = (settings.wifiLink, settings.shareOnMyIPhone, settings.shareAppFiles)
        settings.wifiLink = false
        settings.shareOnMyIPhone = true
        settings.shareAppFiles = true
        let bridge = USBBridgeService(wakeLock: wakeLock())
        let labels = ["B79-start-" + UUID().uuidString, "B79-start-" + UUID().uuidString]
        Places.shared.clearForTesting(.onMyIPhone)
        defer {
            bridge.stopAll()
            (settings.wifiLink, settings.shareOnMyIPhone, settings.shareAppFiles) = original
            Places.shared.clearForTesting(.onMyIPhone)
            UserDefaults.standard.removeObject(forKey: Places.storeKey)
            for label in labels { for key in ["spot", "place", "active"] { UserDefaults.standard.removeObject(forKey: "savedFolder.\(label).\(key)") } }
            try? Files.fm.removeItem(at: base)
        }
        try bridge.start(iphonePort: 0, reversePort: 0)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(bridge.iphonePort)/_nx_usb/roots")))
        request.setValue(bridge.pairingPin, forHTTPHeaderField: "X-NX-Pin")
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        func starts() async throws -> [String] {
            let (data, _) = try await client.data(for: request)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let roots = try XCTUnwrap(body["roots"] as? [[String: Any]])
            XCTAssertTrue(roots.contains { $0["id"] as? String == "app_files" })
            return roots.filter { $0["start"] as? Bool == true }.compactMap { $0["id"] as? String }
        }

        // Nothing was added: App files, on the iPhone and for the PC.
        let first = Pane(label: labels[0])
        await first.start()
        XCTAssertTrue(first.location.isAppFiles)
        let before = try await starts()
        XCTAssertEqual(before, [])

        _ = await Places.shared.add([folder], to: .onMyIPhone)
        let second = Pane(label: labels[1])
        await second.start()
        guard case .place(.onMyIPhone) = second.location else { return XCTFail("a new pane starts in On My iPhone") }
        let after = try await starts()
        XCTAssertEqual(after, ["on_my_iphone"])

        // A pane that was left in App files goes back there.
        await second.open(.appFiles)
        let again = Pane(label: labels[1])
        await again.start()
        XCTAssertTrue(again.location.isAppFiles)
    }

    // MARK: 08: a refused test says so and ends

    func testARefusalEndsTheSeriesAfterOneRunWithItsReason() {
        let fast = NXTuneProfile(chunk: 2 << 20, workers: 4)
        var optimizer = NXOptimize.Optimizer(current: .standard, candidates: [.standard, fast])
        var runs = 0
        while let step = optimizer.next() {
            runs += 1
            optimizer.record(step, .refused("The PC refused the test copy (HTTP 403)."))
        }
        XCTAssertEqual(runs, 1)
        guard case let .failed(why)? = optimizer.ending else { return XCTFail("nothing is recommended") }
        XCTAssertTrue(why.hasPrefix("The PC refused the test copy (HTTP 403).") && why.contains("Nothing is recommended"), why)
    }

    func testOnlyARefusalByThePCIsTakenForOne() {
        let refused = NXPhoneTesting.unfinished(ExplorerError("Not allowed", status: 403), routeChanges: 0)
        XCTAssertEqual(refused, .refused("The PC refused the test copy (HTTP 403)."))
        XCTAssertNil(refused.score)
        XCTAssertEqual(NXPhoneTesting.unfinished(NameTakenOnServer(), routeChanges: 0), .refused("The PC refused the test copy (HTTP 409)."))
        XCTAssertEqual(NXPhoneTesting.unfinished(ExplorerError("full", status: 507), routeChanges: 0), .refused("The PC refused the test copy (HTTP 507)."))
        XCTAssertEqual(NXPhoneTesting.unfinished(ExplorerError("busy", status: 503), routeChanges: 0), .excluded("The copy didn't finish (the PC answered 503)."))
        XCTAssertEqual(NXPhoneTesting.unfinished(URLError(.timedOut), routeChanges: 0), .excluded("The copy didn't finish."))
        // A route that changed on the way explains it better than the status that came of it.
        XCTAssertEqual(NXPhoneTesting.unfinished(ExplorerError("x", status: 404), routeChanges: 1), .excluded("The connection changed during the run."))
        // Stop still means stopped; heat doesn't hide a refusal.
        XCTAssertEqual(NXPhoneTesting.finalOutcome(refused, cancelled: true, pressured: false), .excluded("Stopped."))
        XCTAssertEqual(NXPhoneTesting.finalOutcome(refused, cancelled: false, pressured: true), refused)
        XCTAssertTrue(NXPhoneTesting.describe(refused, setting: .standard).contains("Nothing was measured"))
        let response = HTTPURLResponse(url: URL(string: "http://pc/x")!, statusCode: 403, httpVersion: nil, headerFields: nil)!
        XCTAssertEqual(NXPhoneTesting.status(of: WebDAVSession.httpError(for: response, data: Data("Not in this test.".utf8))), 403)
    }

    // MARK: 09: two kinds of clearing

    func testClearingResultsLeavesTheRecordsAndDeletingWaitsForWork() async throws {
        let suite = "B79-tests-" + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let row = NXBenchRecord(engine: .upload, workload: "screen_one", route: .usb, setting: "Default", rate: 40, note: "checked")
        defaults.set(try JSONEncoder().encode([row]), forKey: "nx.benchHistory.v1")
        let records = NXDiagnostics(directory: folder)
        records.event("done", bytes: 5)
        let before = try await records.records()

        let model = NXPhoneTesting(defaults: defaults)
        XCTAssertEqual(model.history.count, 1)
        await model.clearResults()
        XCTAssertTrue(model.history.isEmpty && model.recent.isEmpty)
        XCTAssertNil(defaults.data(forKey: "nx.benchHistory.v1"))
        let kept = try await records.records()
        XCTAssertEqual(kept, before, "the report still has everything")

        var blocker: String? = "A copy is paused. Resume or cancel it first."
        model.connect(findTarget: { nil }, blocker: { blocker })
        await model.deleteRecords(records)
        XCTAssertEqual(model.notice, blocker)
        let untouched = try await records.records()
        XCTAssertEqual(untouched, before)
        blocker = nil
        await model.deleteRecords(records)
        let after = String(decoding: try await records.records(), as: UTF8.self)
        XCTAssertFalse(after.contains("\"stage\":\"done\""))
        XCTAssertTrue(after.contains("\"stage\":\"records_deleted\""), "the new file says that they were deleted")
    }

    func testAFailedTransferIsShownWithItsReason() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("B79-recent-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let records = NXDiagnostics(directory: folder)
        func timing(_ outcome: NXTransferTiming.Outcome, _ id: String) {
            records.timing(NXTransferTiming(kind: .toPC, outcome: outcome, transport: .wifi, prepMs: 1, xferMs: 2, finalMs: 3, totalMs: 6,
                                            bytes: 7, waits: 0, thermalStart: 0, thermalEnd: 0), id: id)
        }
        let good = NXDiagnostics.newID(), bad = NXDiagnostics.newID()
        timing(.done, good)
        records.event("transfer_error", id: bad, code: -1005)
        records.event("failed", id: bad)
        timing(.failed, bad)
        let rows = await records.recentTimings().compactMap(NXRecentRun.init)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?.reason, "The connection was lost.")
        XCTAssertNil(rows.last?.reason)
        let later = await records.recentTimings(since: Int64(Date().timeIntervalSince1970 * 1000) + 60_000)
        XCTAssertTrue(later.isEmpty, "cleared results stay away")
    }
}
