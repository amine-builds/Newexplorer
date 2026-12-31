import Combine
import CryptoKit
import Foundation
import XCTest
@testable import Newexplorer

/// Build 75 (NX075-08): screen lock, phases and ETA, notifications and background diagnostics.
@MainActor
final class Build75LifecycleTests: XCTestCase {
    private func wakeLock() -> ScreenWakeLock {
        let defaults = UserDefaults(suiteName: "B75-wake-" + UUID().uuidString)!
        return ScreenWakeLock(defaults: defaults, applyIdleTimer: { _ in })
    }

    private func snapshot(_ state: String) -> USBPCTransferSnapshot {
        USBPCTransferSnapshot(query: ["id": "job1", "started": "1", "index": "1", "count": "1", "bytes": "10",
                                     "speed": "5", "state": state])!
    }

    func testListenerRecoversRepeatedlyAndDiscardsOldProbeResults() async throws {
        let listener = try USBHTTPListener(port: 0) { fd in Darwin.close(fd) }
        defer { listener.stop() }
        let port = listener.port
        for _ in 0..<4 {
            let ticket = try XCTUnwrap(listener.generation)
            listener.invalidate(ticket)
            for _ in 0..<100 where listener.generation == nil {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let next = try XCTUnwrap(listener.generation)
            XCTAssertGreaterThan(next, ticket)
            listener.invalidate(ticket)
            XCTAssertEqual(listener.generation, next)
            XCTAssertEqual(listener.port, port)
        }
        listener.invalidate(try XCTUnwrap(listener.generation))
        listener.stop()
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNil(listener.generation)
        let replacement = try USBHTTPListener(port: port) { fd in Darwin.close(fd) }
        replacement.stop()
    }

    func testRebindPublishesReadinessAndPreservesOutboundWiFi() async throws {
        let bridge = USBBridgeService(wakeLock: wakeLock())
        let settings = USBSettings.shared
        let original = settings.wifiLink
        settings.wifiLink = false
        defer { bridge.stopAll(); settings.wifiLink = original }
        try bridge.start(iphonePort: 0, reversePort: 0)
        let port = bridge.iphonePort
        let pin = bridge.pairingPin
        let down = expectation(description: "lost the HTTP listener")
        let up = expectation(description: "serving on the original port")
        let observation = bridge.$isServing.dropFirst().prefix(2).sink { ready in
            if ready { up.fulfill() } else { down.fulfill() }
        }
        defer { observation.cancel() }
        bridge.receiveTransferStatusForTests(snapshot("copying"))
        bridge.simulateStaleListenerForTests()
        await fulfillment(of: [down], timeout: 5)
        XCTAssertFalse(bridge.wifiLinkReady)
        XCTAssertEqual(bridge.inboundWiFiState, .connecting)
        XCTAssertTrue(bridge.wifiOutboundReady)
        XCTAssertTrue(bridge.reverseReady)
        await fulfillment(of: [up], timeout: 5)
        XCTAssertTrue(bridge.isServing && bridge.wifiLinkReady)
        XCTAssertTrue(bridge.holdsWakeToken)
        XCTAssertEqual(bridge.iphonePort, port)
        XCTAssertEqual(bridge.pairingPin, pin)
        bridge.stopAll()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(bridge.isServing || bridge.reverseReady)
    }

    func testAuthenticatedResumableUploadCrossesAListenerRebind() async throws {
        let bridge = USBBridgeService(wakeLock: wakeLock())
        let settings = USBSettings.shared
        let original = (settings.wifiLink, settings.shareAppFiles)
        settings.wifiLink = false
        settings.shareAppFiles = true
        defer {
            bridge.stopAll()
            settings.wifiLink = original.0
            settings.shareAppFiles = original.1
        }
        try bridge.start(iphonePort: 0, reversePort: 0)
        let base = "http://127.0.0.1:\(bridge.iphonePort)/_nx_usb/upload/"
        let pin = bridge.pairingPin
        let name = "wake-\(UUID().uuidString).bin"
        let file = Location.documents.appendingPathComponent(name)
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        let bytes = Data("abcdef".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

        @discardableResult
        func call(_ method: String, _ route: String, _ code: Int, piece: Data? = nil,
                  sha: String? = nil) async throws -> [String: Any] {
            var request = URLRequest(url: try XCTUnwrap(URL(string: base + route)))
            request.httpMethod = method
            request.httpBody = piece
            request.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
            if let sha { request.setValue(sha, forHTTPHeaderField: USBUploadDigest.header) }
            let (data, response) = try await client.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, code)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        let start = try await call("POST", "init?root=app_files&path=/\(name)&size=6", 201)
        let id = try XCTUnwrap(start["id"] as? String)
        try await call("PUT", "\(id)?offset=0", 200, piece: bytes.prefix(3))
        let rebound = expectation(description: "listener restarted")
        let observation = bridge.$isServing.dropFirst().filter { $0 }.prefix(1).sink { _ in rebound.fulfill() }
        defer { observation.cancel() }
        bridge.simulateStaleListenerForTests()
        await fulfillment(of: [rebound], timeout: 5)
        let status = try await call("GET", "\(id)/status", 200)
        XCTAssertEqual(status["confirmed_bytes"] as? Int, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try await call("PUT", "\(id)?offset=3", 200, piece: bytes.suffix(3))
        try await call("POST", "\(id)/commit", 201, sha: digest)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testWakeKeepsAuthenticatedServerSessionAndActiveCopy() async throws {
        let bridge = USBBridgeService(wakeLock: wakeLock())
        let settings = USBSettings.shared
        let original = settings.wifiLink
        settings.wifiLink = false
        defer { bridge.stopAll(); settings.wifiLink = original }
        try bridge.start(iphonePort: 0, reversePort: 0)
        let pin = bridge.pairingPin
        let base = URL(string: "http://127.0.0.1:\(bridge.iphonePort)/_nx_usb/")!
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        func epoch() async throws -> String {
            let (data, _) = try await client.data(from: base.appendingPathComponent("ping"))
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try XCTUnwrap(body["server_epoch"] as? String)
        }
        let originalEpoch = try await epoch()
        for busy in [false, true, false, true] {
            bridge.receiveTransferStatusForTests(busy ? snapshot("copying") : nil)
            bridge.enterBackground(busy: busy)
            bridge.enterForeground()
            let current = try await epoch()
            XCTAssertEqual(current, originalEpoch)
            XCTAssertEqual(bridge.pairingPin, pin)
            XCTAssertEqual(bridge.holdsWakeToken, busy)
            var request = URLRequest(url: base.appendingPathComponent("roots"))
            request.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
            let (_, response) = try await client.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }
    }

    // MARK: Screen lock

    func testAnIdleBridgeLetsTheScreenLockAndACopyKeepsItAwake() {
        let lock = wakeLock()
        let bridge = USBBridgeService(wakeLock: lock)
        XCTAssertEqual(lock.activeCount, 0, "an idle link holds no wake token")
        XCTAssertFalse(lock.isKeepingAwake)

        bridge.receiveTransferStatusForTests(snapshot("preparing"))
        XCTAssertEqual(lock.activeCount, 1)
        bridge.receiveTransferStatusForTests(snapshot("copying"))
        bridge.receiveTransferStatusForTests(snapshot("reconnecting"))
        bridge.receiveTransferStatusForTests(snapshot("verifying"))
        XCTAssertEqual(lock.activeCount, 1, "one token for the whole copy, whatever its phase")
        XCTAssertTrue(lock.isKeepingAwake)

        bridge.receiveTransferStatusForTests(snapshot("done"))
        XCTAssertEqual(lock.activeCount, 0, "released as soon as the copy ends")
        bridge.receiveTransferStatusForTests(snapshot("copying"))
        bridge.receiveTransferStatusForTests(nil)
        XCTAssertEqual(lock.activeCount, 0, "released when the report expires")
        XCTAssertFalse(bridge.holdsWakeToken)
    }

    /// Two sends of a PC at the same time have one bar, and the newer one gets it. The screen stays on until both have ended, whichever ends first,
    /// and the app may go to the background without a pause of the Wi-Fi link.
    func testB85TheScreenStaysAwakeUntilTheLastCopyHasEnded() throws {
        func send(_ id: String, _ started: Int, _ state: String, _ bytes: Int) throws -> USBPCTransferSnapshot {
            try XCTUnwrap(USBPCTransferSnapshot(query: ["id": id, "started": String(started), "index": "1", "count": "1", "bytes": String(bytes),
                                                        "total": "100", "speed": "5", "state": state, "direction": "PC to iPhone"]))
        }
        for (first, second) in [("film", "photo"), ("photo", "film")] {
            let lock = wakeLock(), bridge = USBBridgeService(wakeLock: lock), starts = ["film": 1, "photo": 2]
            func now(_ id: String, _ state: String, _ bytes: Int) throws { bridge.receiveTransferStatusForTests(try send(id, starts[id]!, state, bytes)) }
            try now("film", "copying", 10)
            try now("photo", "copying", 10)
            XCTAssertEqual(lock.activeCount, 1, "one token for both")
            try now(first, "done", 100)
            XCTAssertTrue(bridge.pcCopying, "the \(second) still runs")
            XCTAssertEqual(lock.activeCount, 1)
            try now(second, "copying", 60)
            XCTAssertTrue(bridge.pcCopying && bridge.holdsWakeToken)
            try now(second, "done", 100)
            XCTAssertFalse(bridge.pcCopying)
            XCTAssertEqual(lock.activeCount, 0, "released with the last one")
            bridge.receiveTransferStatusForTests(nil)
        }
    }

    func testTheWakeHolderNeverHoldsMoreThanOneToken() {
        let lock = wakeLock()
        let holder = TransferWakeHolder(lock: lock)
        holder.update(active: true)
        holder.update(active: true)
        XCTAssertEqual(lock.activeCount, 1)
        holder.update(active: false)
        holder.update(active: false)
        XCTAssertEqual(lock.activeCount, 0)
    }

    func testTheNewPhasesAreRunningStatesWithTheirOwnText() {
        for state in ["preparing", "copying", "reconnecting", "verifying"] {
            XCTAssertTrue(snapshot(state).active, state)
        }
        XCTAssertEqual(snapshot("reconnecting").phaseText, "Reconnecting…")
        XCTAssertEqual(snapshot("verifying").phaseText, "Verifying…")
        XCTAssertNil(snapshot("copying").phaseText)
        XCTAssertFalse(snapshot("done").active)
        XCTAssertNil(USBPCTransferSnapshot(query: ["id": "x", "started": "1", "index": "1", "count": "1", "bytes": "0",
                                                   "speed": "0", "state": "paused-by-someone"]))
    }

    // MARK: Phases and ETA

    func testPhaseTextAndOrder() {
        XCTAssertEqual(TransferPhase.of(bytes: 0, reconnecting: false, verifying: false, link: .usb), .preparing)
        XCTAssertEqual(TransferPhase.of(bytes: 5, reconnecting: false, verifying: false, link: .usb).text, "USB · Companion")
        XCTAssertEqual(TransferPhase.of(bytes: 5, reconnecting: false, verifying: false, link: .wifi).text, "Wi-Fi · Companion")
        XCTAssertEqual(TransferPhase.of(bytes: 5, reconnecting: false, verifying: false, link: nil).text, "Transferring")
        XCTAssertEqual(TransferPhase.of(bytes: 5, reconnecting: true, verifying: true, link: .usb), .reconnecting)
        XCTAssertEqual(TransferPhase.of(bytes: 5, reconnecting: false, verifying: true, link: .usb).text, "Verifying…")
        XCTAssertEqual(TransferPhase.preparing.text, "Preparing…")
    }

    func testTheRateStartsAfreshAfterAReconnectPause() {
        var rate = TransferRate()
        rate.reset(bytes: 0, now: 0)
        var phase = TransferPhase.transferring(.wifi)
        // 10 MB/s for 4 seconds.
        for second in 1...4 {
            phase = TransferCenter.advance(from: phase, to: .transferring(.wifi), rate: &rate,
                                           bytes: Int64(second) * 10_000_000, now: TimeInterval(second))
            rate.observe(bytes: Int64(second) * 10_000_000, now: TimeInterval(second))
        }
        XCTAssertEqual(rate.bytesPerSecond ?? 0, 10_000_000, accuracy: 1)
        // The cable is pulled: 30 seconds of Reconnecting…, no bytes.
        phase = TransferCenter.advance(from: phase, to: .reconnecting, rate: &rate, bytes: 40_000_000, now: 5)
        rate.reset(bytes: 40_000_000, now: 34)
        // Bytes flow again over Wi-Fi at 10 MB/s: the speed isn't dragged down by the pause.
        phase = TransferCenter.advance(from: phase, to: .transferring(.wifi), rate: &rate, bytes: 40_000_000, now: 35)
        XCTAssertNil(rate.bytesPerSecond, "measured afresh after Reconnecting…")
        for second in 1...3 {
            rate.observe(bytes: 40_000_000 + Int64(second) * 10_000_000, now: 35 + TimeInterval(second))
        }
        XCTAssertEqual(rate.bytesPerSecond ?? 0, 10_000_000, accuracy: 1)
        let eta = rate.remaining(bytes: 70_000_000, total: 100_000_000) ?? 0
        XCTAssertEqual(eta, 3, accuracy: 0.5)
        XCTAssertEqual(phase, .transferring(.wifi))
    }

    func testTheMeterSaysVerifyingToItsParent() {
        let parent = TransferMeter()
        let child = TransferMeter(parent: parent)
        child.setVerifying(true)
        XCTAssertTrue(parent.isVerifying)
        child.setVerifying(false)
        XCTAssertFalse(parent.isVerifying)
    }

    // MARK: Notifications

    private final class FakeCenter: TransferNotificationCenter {
        var allowed = true
        var asked = 0
        var posted: [TransferNotificationContent] = []
        func requestAuthorization() async -> Bool { asked += 1; return allowed }
        func isAuthorized() async -> Bool { allowed }
        func post(identifier: String, content: TransferNotificationContent) async { posted.append(content) }
    }

    private func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    func testNotificationsCarryNoNamesAndNeverPostInTheApp() async {
        let center = FakeCenter()
        let defaults = UserDefaults(suiteName: "B75-notify-" + UUID().uuidString)!
        var foreground = true
        let notifications = TransferNotifications(center: center, defaults: defaults, inForeground: { foreground })

        notifications.transferEnded(.done, move: false, finished: 3, count: 3, bytes: 1_000_000)
        await settle()
        XCTAssertTrue(center.posted.isEmpty, "nothing is posted while NewExplorer is open")

        foreground = false
        notifications.transferEnded(.done, move: true, finished: 3, count: 3, bytes: 1_000_000)
        notifications.transferEnded(.cancelled, move: false, finished: 1, count: 3, bytes: 10)
        await settle()
        XCTAssertEqual(center.posted.count, 1, "a cancel the person made isn't posted")
        XCTAssertEqual(center.posted.first?.title, "Move finished")

        center.allowed = false
        notifications.transferEnded(.failed, move: false, finished: 1, count: 3, bytes: 10)
        await settle()
        XCTAssertEqual(center.posted.count, 1, "a refused permission posts nothing")

        let outcomes: [TransferNotificationOutcome] = [.done, .failed, .uncertain, .backgroundStopped, .backgroundPaused]
        for outcome in outcomes {
            for move in [false, true] {
                let content = TransferNotifications.content(outcome, move: move, finished: 1, count: 2, bytes: 5_000)
                let text = (content?.title ?? "") + " " + (content?.body ?? "")
                XCTAssertNotNil(content)
                for leak in ["/", "\\", ".jpg", "Holiday", "DESKTOP", "192.168", "smb:", "sftp:"] {
                    XCTAssertFalse(text.contains(leak), "\(outcome) shows \(leak)")
                }
            }
        }
    }

    func testPermissionIsAskedOnceOnlyAfterAFewSecondsInTheApp() async {
        let center = FakeCenter()
        let defaults = UserDefaults(suiteName: "B75-ask-" + UUID().uuidString)!
        var foreground = false
        let notifications = TransferNotifications(center: center, defaults: defaults, inForeground: { foreground })
        notifications.transferRunning(for: 10)
        await settle()
        XCTAssertEqual(center.asked, 0, "never asked from the background")
        foreground = true
        notifications.transferRunning(for: 1)
        await settle()
        XCTAssertEqual(center.asked, 0, "a short transfer doesn't ask")
        notifications.transferRunning(for: 4)
        notifications.transferRunning(for: 5)
        await settle()
        XCTAssertEqual(center.asked, 1)
        let again = TransferNotifications(center: center, defaults: defaults, inForeground: { true })
        again.transferRunning(for: 60)
        await settle()
        XCTAssertEqual(center.asked, 1, "asked once, ever")
    }

    func testHowAFinishedTransferIsTold() {
        var report = TransferCenter.Report()
        XCTAssertEqual(TransferCenter.notificationOutcome(report, stoppedBy: nil), .done)
        report.cancelled = true
        XCTAssertEqual(TransferCenter.notificationOutcome(report, stoppedBy: .user), .cancelled)
        XCTAssertEqual(TransferCenter.notificationOutcome(report, stoppedBy: .system), .backgroundStopped)
        report = TransferCenter.Report()
        report.failure = "x"
        XCTAssertEqual(TransferCenter.notificationOutcome(report, stoppedBy: nil), .failed)
        report.uncertain = true
        XCTAssertEqual(TransferCenter.notificationOutcome(report, stoppedBy: nil), .uncertain)
    }

    // MARK: Background diagnostics

    func testABuildThatCantAskForAContinuedTaskSaysSo() async throws {
        let background = BackgroundTransfer(identifierPrefix: nil, useGracePeriod: false)
        var told = 0
        background.begin(title: "Copying…", onExpire: {}, onGraceEnd: { told += 1 })
        XCTAssertFalse(background.isHoldingTask)
        // With no continued task, the end of the grace period is told once.
        background.graceRanOut()
        background.graceRanOut()
        XCTAssertEqual(told, 1)
        background.end(success: true)
        try await Task.sleep(nanoseconds: 300_000_000)
        let records = String(decoding: try await NXDiagnostics.shared.records(), as: UTF8.self)
        XCTAssertTrue(records.contains("\"stage\":\"background_unavailable\""))
        XCTAssertTrue(records.contains("\"stage\":\"background_expired\""))
    }

    // Build 75 review (MED-09): the ended grace period is held until the notification is posted, 1.5 s at most.
    func testTheGracePeriodWaitsForTheNotificationOnlyBriefly() async {
        var ends = 0
        let quick = Task<Void, Never> { }
        BackgroundTransfer.whenPosted(quick, hold: 5) { ends += 1 }
        for _ in 0..<100 where ends == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(ends, 1, "a posted notification lets the grace period end at once")

        ends = 0
        let stuck = Task<Void, Never> { try? await Task.sleep(nanoseconds: 30_000_000_000) }
        let started = Date()
        BackgroundTransfer.whenPosted(stuck, hold: 0.2) { ends += 1 }
        for _ in 0..<200 where ends == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(ends, 1, "a notification that never posts does not keep the app awake")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(ends, 1, "the grace period is ended once only")
        stuck.cancel()

        ends = 0
        BackgroundTransfer.whenPosted(nil, hold: 5) { ends += 1 }
        XCTAssertEqual(ends, 1)
        XCTAssertEqual(BackgroundTransfer.notificationHold, 1.5)
    }
}
