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

    // MARK: NX080-05 Send report

    private func device() -> NXDeviceFacts {
        NXDeviceFacts(model: "iPhone18,2", system: "iOS 27.2.1", appVersion: "2.0.80", appBuild: "80", freeBytes: 12_000_000_000,
                      totalBytes: 256_000_000_000, memoryBytes: 8_000_000_000, batteryPercent: 81, batteryState: "charging",
                      thermalState: "nominal", lowPowerMode: false, systemUptimeSeconds: 100,
                      network: NXNetworkFacts(status: "online", interfaces: ["wifi"], expensive: false, constrained: false))
    }

    private func records(_ count: Int, size: Int = 200) -> Data {
        var data = Data()
        for i in 0..<count {
            let pad = String(repeating: "0", count: max(0, size - 120))
            data.append(Data(#"{"schema":72,"component":"iphone","utc_ms":\#(1_000 + i),"seq":\#(i),"stage":"progress","item":\#(i),"pad_\#(pad)":1}"#.utf8))
            data.append(10)
        }
        return data
    }

    func testTheSummaryComesFirstWithFixedFieldsOnly() throws {
        let connections = NXConnectionFacts(routes: [.usb], usbCable: true, wifiLink: false, pcBrowsing: false, companionVersions: ["2.0.80"])
        let summary = NXDiagnosticsReport.reportSummary(device: device(), connections: connections, advanced: true, savedSettings: 2,
                                                        crashReports: 3, now: Date(timeIntervalSince1970: 1_766_400_000), offsetSeconds: 3600)
        let body = NXDiagnosticsReport.body(summary: summary, records: records(5))
        let lines = body.split(separator: 10)
        XCTAssertEqual(lines.count, 6)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0])) as? [String: Any])
        XCTAssertEqual(first["kind"] as? String, "nx_report_summary")
        XCTAssertEqual(first["records"] as? Int, 5)
        XCTAssertEqual(first["records_left_out"] as? Int, 0)
        XCTAssertEqual(first["model"] as? String, "iPhone18,2")
        XCTAssertEqual(first["system"] as? String, "iOS 27.2.1")
        XCTAssertEqual(first["routes"] as? [String], ["usb"])
        XCTAssertEqual(first["advanced"] as? Bool, true)
        XCTAssertEqual(first["crash_reports"] as? Int, 3)
        XCTAssertEqual(first["utc_offset_min"] as? Int, 60)
        for value in first.values {
            if let text = value as? String { XCTAssertFalse(text.contains("/") || text.contains(" ") && !text.hasPrefix("iOS "), text) }
        }
    }

    func testTheBodyKeepsTheNewestRecordsWithin900000Bytes() throws {
        let summary = NXDiagnosticsReport.reportSummary(device: device(), connections: NXConnectionFacts(routes: [], usbCable: false, wifiLink: false,
                                                        pcBrowsing: false, companionVersions: []), advanced: false, savedSettings: 0, crashReports: 0)
        let all = records(8_000, size: 200)
        XCTAssertGreaterThan(all.count, NXDiagnosticsReport.reportLimit)
        let body = NXDiagnosticsReport.body(summary: summary, records: all)
        XCTAssertLessThanOrEqual(body.count, 900_000)
        XCTAssertGreaterThan(body.count, 880_000, "it fills the room")
        let lines = body.split(separator: 10)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0])) as? [String: Any])
        let kept = try XCTUnwrap(first["records"] as? Int)
        XCTAssertEqual(kept, lines.count - 1)
        XCTAssertEqual(first["records_left_out"] as? Int, 8_000 - kept)
        let last = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[lines.count - 1])) as? [String: Any])
        XCTAssertEqual(last["seq"] as? Int, 7_999, "the newest record is kept")
        let oldest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1])) as? [String: Any])
        XCTAssertEqual(oldest["seq"] as? Int, 8_000 - kept, "the oldest are left out, the rest stay in order")
    }

    func testTheMarkLivesSevenDaysAndIsRemovedAfterSuccess() {
        let defaults = UserDefaults(suiteName: "B80-mark-" + UUID().uuidString)!
        let start = Date(timeIntervalSince1970: 1_766_400_000)
        XCTAssertFalse(NXSendReport.markWaits(defaults, now: start))
        NXSendReport.setMark(defaults, now: start)
        XCTAssertTrue(NXSendReport.markWaits(defaults, now: start.addingTimeInterval(6 * 24 * 3600)))
        XCTAssertFalse(NXSendReport.markWaits(defaults, now: start.addingTimeInterval(7 * 24 * 3600 + 1)), "gone after 7 days")
        XCTAssertNil(defaults.object(forKey: NXSendReport.markKey), "and removed")
        NXSendReport.setMark(defaults, now: start)
        NXSendReport.clearMark(defaults)
        XCTAssertFalse(NXSendReport.markWaits(defaults, now: start))
    }

    func testThePCsAnswersInWords() {
        let body = { (word: String) in Data(#"{"error":"\#(word)"}"#.utf8) }
        XCTAssertEqual(NXSendReport.outcome(status: 200, body: Data("{}".utf8)), .sent)
        XCTAssertEqual(NXSendReport.outcome(status: 409, body: body("no_folder")), .noFolder)
        XCTAssertEqual(NXSendReport.outcome(status: 409, body: body("folder_missing")), .folderMissing)
        XCTAssertEqual(NXSendReport.outcome(status: 429, body: body("too_soon")), .tooSoon)
        XCTAssertEqual(NXSendReport.outcome(status: 403, body: body("not_trusted")), .notTrusted)
        XCTAssertEqual(NXSendReport.outcome(status: 404, body: Data()), .olderCompanion)
        XCTAssertEqual(NXSendReport.outcome(status: 507, body: body("write_failed")), .failed(507))
        XCTAssertEqual(NXSendReport.Outcome.sent.text, "Report sent. It is in the report folder on your PC, and Google Drive uploads it from there.")
        XCTAssertEqual(NXSendReport.Outcome.folderMissing.text, "The report folder isn't there. Is Google Drive running on the PC?")
        XCTAssertEqual(NXSendReport.Outcome.notTrusted.text, "Trust this PC first, then send the report.")
        XCTAssertEqual(NXSendReport.Outcome.olderCompanion.text, "Update NewExplorer Companion on the PC, or share the report.")
    }

    // MARK: NX080-06 Find the best setting (the same cases as optimize.rs)

    private let mib = NXTuneLimits.mib

    private func tuneLimits() -> NXTuneLimits {
        NXTuneLimits(engine: .upload, defaultChunk: 4 * mib, defaultWorkers: 4, chunks: NXTuneLimits.offeredChunks,
                     workers: [2, 4], fixedReason: nil)
    }

    private let leftOut = NXOptimize.Outcome.excluded("Some pieces had to be sent again.")

    /// Runs the optimizer to its end; `outcome` gets the step and how many runs of that setting came before it.
    private func drive(_ opt: inout NXOptimize.Optimizer, _ outcome: (NXOptimize.Step, Int) -> NXOptimize.Outcome) -> Int {
        var n = 0
        var seen: [NXTuneProfile: Int] = [:]
        while let step = opt.next(), n < 500 {
            let before = seen[step.profile, default: 0]
            seen[step.profile] = before + 1
            opt.record(step, outcome(step, before))
            n += 1
        }
        return n
    }

    private func at(_ mbs: Double) -> NXOptimize.Outcome {
        .done(bytes: 16 * NXBench.mib, secs: Double(16 * NXBench.mib) / (mbs * 1_000_000))
    }

    /// b: two left-out runs of the current setting end it after 2 runs; one left out and one good carry on.
    func testTwoLeftOutRunsOfTheCurrentSettingEndIt() {
        let l = tuneLimits()
        let candidates = NXOptimize.candidates(l, current: .standard, largest: 16 * NXBench.mib, files: 16)
        var opt = NXOptimize.Optimizer(current: .standard, candidates: candidates)
        let n = drive(&opt) { step, _ in step.profile == .standard ? self.leftOut : .done(bytes: 40_000_000, secs: 1) }
        XCTAssertEqual(n, 2)
        XCTAssertEqual(opt.runs, 2)
        XCTAssertEqual(opt.ending, .keep(NXOptimize.currentNoGood))
        XCTAssertEqual(opt.runsLeft.quick + opt.runsLeft.confirm, 0)
        var other = NXOptimize.Optimizer(current: .standard, candidates: candidates)
        let m = drive(&other) { step, before in step.profile == .standard && before == 0 ? self.leftOut : .done(bytes: 40_000_000, secs: 1) }
        XCTAssertGreaterThan(m, 2, "one left out and one good carry on")
        XCTAssertNotEqual(other.ending, .keep(NXOptimize.currentNoGood))
    }

    /// c: the speed check comes first, isn't a run and sets the sizes; the edges of the three ranges.
    func testTheSpeedCheckPicksTheSizes() {
        XCTAssertNil(NXOptimize.sizes(for: 1_999_999))
        XCTAssertEqual(NXOptimize.sizes(for: 2_000_000), .small)
        XCTAssertEqual(NXOptimize.sizes(for: 9_999_999), .small)
        XCTAssertEqual(NXOptimize.sizes(for: 10_000_000), .normal)
        let l = tuneLimits()
        let normal = NXOptimize.candidates(l, current: .standard, largest: 16 * NXBench.mib, files: 16)
        let small = NXOptimize.candidates(l, current: .standard, largest: 4 * NXBench.mib, files: 8)
        XCTAssertLessThan(small.count, normal.count)

        var slow = NXOptimize.Optimizer.withSpeedCheck(current: .standard, normal: normal, small: small)
        let first = slow.next()!
        XCTAssertTrue(first.measure && !first.confirm && first.profile == .standard)
        slow.record(first, at(0.8))
        XCTAssertNil(slow.next())
        XCTAssertEqual(slow.runs, 0, "the speed check isn't a run")
        XCTAssertEqual(slow.ending, .keep(NXOptimize.tooSlow(800_000)))
        XCTAssertEqual(NXOptimize.tooSlow(800_000), "This connection is too slow for the test (0.8 MB/s), and these settings can't make it faster. Use the USB cable or better Wi-Fi.")

        var mid = NXOptimize.Optimizer.withSpeedCheck(current: .standard, normal: normal, small: small)
        mid.record(mid.next()!, at(5))
        XCTAssertEqual(mid.sizes, .small)
        XCTAssertEqual(mid.runsLeft.quick, 2 * small.count)
        XCTAssertFalse(mid.next()!.measure)

        var fast = NXOptimize.Optimizer.withSpeedCheck(current: .standard, normal: normal, small: small)
        fast.record(fast.next()!, at(50))
        XCTAssertEqual(fast.sizes, .normal)
        XCTAssertEqual(fast.runsLeft.quick, 2 * normal.count)

        var twice = NXOptimize.Optimizer.withSpeedCheck(current: .standard, normal: normal, small: small)
        for _ in 0..<2 {
            let check = twice.next()!
            XCTAssertTrue(check.measure)
            twice.record(check, leftOut)
        }
        XCTAssertNil(twice.next())
        XCTAssertEqual(twice.runs, 0)
        XCTAssertEqual(twice.ending, .keep(NXOptimize.currentNoGood))

        XCTAssertEqual(NXBenchSpec.named("small_batch")?.total, 8 * 4 * NXBench.mib)
        XCTAssertEqual(NXBenchSpec.optimizeSpecs(.batch, .small).confirm.id, "small_confirm_batch")
        XCTAssertEqual(NXBenchSpec.optimizeSpecs(.one, .normal).quick.id, "screen_one")
        XCTAssertFalse(NXBenchSpec.offered.contains { $0.id == "speed_check" || $0.id.hasPrefix("small_") })
        for spec in NXBenchSpec.all where spec.optimizeOnly {
            XCTAssertTrue(NXRunFacts.validWorkload(spec.id), spec.id)
        }
    }

    /// d: the time left falls to zero over a search of equal runs, and the status line says what runs.
    func testTheTimeLeftFallsToZero() {
        let l = tuneLimits()
        let normal = NXOptimize.candidates(l, current: .standard, largest: 16 * NXBench.mib, files: 16)
        var opt = NXOptimize.Optimizer.withSpeedCheck(current: .standard, normal: normal, small: normal)
        let quick = 256 * NXBench.mib, long = 512 * NXBench.mib
        let speed = 40_000_000.0
        var real = 0.0, expected = 0.0, last = Int.max
        var lines: [String] = []
        while let step = opt.next() {
            let left = opt.runsLeft
            let minutes = opt.speed.map {
                NXOptimize.minutesLeft(speed: $0, quickBytes: quick, confirmBytes: long, left: left, realSecs: real, expectedSecs: expected)
            }
            lines.append(NXOptimize.statusLine(step, run: opt.runs + 1, upTo: opt.runs + left.quick + left.confirm,
                                               setting: NXOptimize.settingWords(l, step.profile), minutes: minutes))
            if let minutes {
                XCTAssertLessThanOrEqual(minutes, last)
                last = minutes
            }
            let bytes = step.measure ? 16 * NXBench.mib : (step.confirm ? long : quick)
            if !step.measure {
                real += Double(bytes) / speed + 2
                expected += NXOptimize.expectedSecs(speed: speed, bytes: bytes)
            }
            opt.record(step, .done(bytes: bytes, secs: Double(bytes) / speed))
        }
        XCTAssertEqual(opt.runsLeft.quick + opt.runsLeft.confirm, 0)
        XCTAssertEqual(NXOptimize.minutesLeft(speed: speed, quickBytes: quick, confirmBytes: long, left: opt.runsLeft,
                                              realSecs: real, expectedSecs: expected), 0)
        guard case .keep? = opt.ending else { return XCTFail("equal runs: nothing is faster") }
        XCTAssertEqual(lines[0], "Measuring the speed · 16 MB · 4 MB × 4")
        XCTAssertTrue(lines[1].hasPrefix("Run 1 of up to ") && lines[1].contains(" · quick · 4 MB × 4 · about "), lines[1])
        XCTAssertEqual(NXOptimize.minutesLeft(speed: 1_000_000, quickBytes: 60_000_000, confirmBytes: 0, left: (1, 0), realSecs: 0, expectedSecs: 0), 2)
        XCTAssertEqual(NXOptimize.minutesLeft(speed: 1_000_000, quickBytes: 60_000_000, confirmBytes: 0, left: (1, 0), realSecs: 20, expectedSecs: 10), 3)
        XCTAssertEqual(NXOptimize.settingWords(l, NXTuneProfile(chunk: 2 * mib, workers: 4)), "2 MB × 4")
        XCTAssertEqual(NXOptimize.settingWords(l, NXTuneProfile(chunk: NXTuneProfile.adaptiveChunk, workers: 2)), "adaptive × 2")
    }

    /// a: the first reason a run can't count is kept, in the PC's words.
    func testARunKeepsItsFirstReason() {
        XCTAssertNil(NXLeftOut.reason(routeChanges: 0, retries: 0, pressure: 0, waits: 0))
        XCTAssertEqual(NXLeftOut.reason(routeChanges: 0, retries: 1, pressure: 0, waits: 1), "Some pieces had to be sent again.")
        XCTAssertEqual(NXLeftOut.reason(routeChanges: 1, retries: 1, pressure: 1, waits: 1), "The connection changed during the run.")
        let box = NXLeftOut()
        box.keep("It waited for memory.")
        box.keep("The connection paused during the run.")
        XCTAssertEqual(box.reason, "It waited for memory.")
        XCTAssertEqual(NXPhoneTesting.finalOutcome(.excluded("Some pieces had to be sent again."), cancelled: false, pressured: false),
                       .excluded("Some pieces had to be sent again."))
        XCTAssertEqual(NXPhoneTesting.endCode(.keep(NXOptimize.currentNoGood), leftApp: false), 4)
        XCTAssertEqual(NXPhoneTesting.endCode(.keep(NXOptimize.tooSlow(500_000)), leftApp: false), 3)
        XCTAssertEqual(NXPhoneTesting.endCode(.stopped, leftApp: true), 7)
        XCTAssertEqual(NXPhoneTesting.leftAppText, "Stopped, because NewExplorer was left. iOS pauses the app then, so the run couldn't count.")
    }

    /// f: a piece's time without news at 0.5, 0.8, 4 and 50 MB/s, for tries 1 to 4. A normal link keeps 12 s.
    func testPiecesGetEnoughTimeOnASlowLink() {
        func secs(_ piece: Int64, _ connections: Int, _ mbs: Double?) -> [Double] {
            (1...4).map { NXPieceTimeout.seconds(pieceBytes: piece, connections: connections, speed: mbs.map { $0 * 1_000_000 }, attempt: $0) }
        }
        let piece = Int64(4 * mib)
        XCTAssertEqual(secs(piece, 4, nil), [12, 12, 12, 12], "no speed known")
        XCTAssertEqual(secs(piece, 4, 0.5), [60, 60, 60, 60])
        XCTAssertEqual(secs(piece, 4, 0.8), [60, 60, 60, 60])
        XCTAssertEqual(secs(piece, 4, 50), [12, 12, 12, 12])
        let four = secs(piece, 4, 4)
        let base = 3 * Double(piece) * 4 / 4_000_000
        XCTAssertEqual(four[0], base, accuracy: 0.001)
        XCTAssertEqual(four[1], 2 * base, accuracy: 0.001)
        XCTAssertEqual(four[2], 4 * base, accuracy: 0.001)
        XCTAssertEqual(four[3], 60)
        let small = secs(Int64(mib), 2, 0.5)
        XCTAssertEqual(small[0], 3 * Double(mib) * 2 / 500_000, accuracy: 0.001)
        XCTAssertEqual(small[3], 60)
        XCTAssertEqual(secs(Int64(mib), 2, 50), [12, 12, 12, 12])
    }
}
