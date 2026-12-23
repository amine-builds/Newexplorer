import XCTest
@testable import Newexplorer

/// Build 76 (NX076-03 to 06): the iPhone's settings, adaptive pieces, test files and optimizer follow the
/// same rules as the PC's, and the Build 75 values stay exactly what they were.
final class Build76TuningTests: XCTestCase {
    private let mib = 1_048_576

    private func limits(_ engine: NXTuneEngine = .upload, workers: [Int] = [2, 4]) -> NXTuneLimits {
        NXTuneLimits(engine: engine, defaultChunk: 4 * mib, defaultWorkers: 4, chunks: NXTuneLimits.offeredChunks,
                     workers: workers, fixedReason: nil)
    }

    private func freshStore() -> NXTuneStore {
        let name = "nx.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return NXTuneStore(defaults: defaults)
    }

    // MARK: Build 75 values

    func testDefaultsAreTheBuild75Formulas() {
        XCTAssertTrue(NXTuneLimits.defaults(engine: .download, chunkSize: 8 * mib, maxStreams: 4) == (4 * mib, 4))
        XCTAssertTrue(NXTuneLimits.defaults(engine: .download, chunkSize: 512 * 1024, maxStreams: 1) == (mib, 2))
        XCTAssertTrue(NXTuneLimits.defaults(engine: .download, chunkSize: 4 * mib, maxStreams: 16) == (4 * mib, 6))
        XCTAssertTrue(NXTuneLimits.defaults(engine: .upload, chunkSize: 256 * 1024, maxStreams: 1) == (512 * 1024, 1))
        XCTAssertTrue(NXTuneLimits.defaults(engine: .upload, chunkSize: 16 * mib, maxStreams: 4) == (8 * mib, 4))
    }

    func testWithoutAJobTheEnginesGetTheirOwnValues() {
        let plan = NXTuning.plan(.download, defaultChunk: 3 * mib, defaultWorkers: 5, maxStreams: 5, id: NXDiagnostics.newID())
        XCTAssertEqual(plan.chunk, 3 * mib)
        XCTAssertEqual(plan.workers, 5)
        XCTAssertFalse(plan.budgeted)
        XCTAssertEqual(plan.source, "default")
    }

    // MARK: Choices

    func testOnlyOfferedChoicesAreAccepted() {
        let l = limits()
        XCTAssertNil(l.refusal(.standard, workload: .one))
        XCTAssertNil(l.refusal(NXTuneProfile(chunk: 2 * mib, workers: 2), workload: .one))
        XCTAssertNotNil(l.refusal(NXTuneProfile(chunk: 8 * mib, workers: 2), workload: .one), "the 4 MiB cap stays")
        XCTAssertNotNil(l.refusal(NXTuneProfile(chunk: 0, workers: 3), workload: .one))
        XCTAssertNotNil(l.refusal(NXTuneProfile(chunk: NXTuneProfile.adaptiveChunk, workers: 0), workload: .one),
                        "adaptive needs several files")
        XCTAssertNil(l.refusal(NXTuneProfile(chunk: NXTuneProfile.adaptiveChunk, workers: 0), workload: .batch))
        XCTAssertNotNil(limits(workers: [2]).refusal(NXTuneProfile(chunk: 0, workers: 4), workload: .one),
                        "a PC that takes 2 connections isn't sent 4")
    }

    func testAFixedEngineRefusesEverythingButTheDefault() {
        var l = limits()
        l.fixedReason = "This PC takes each file in one piece."
        XCTAssertFalse(l.tunable)
        XCTAssertNil(l.refusal(.standard, workload: .one))
        XCTAssertNotNil(l.refusal(NXTuneProfile(chunk: mib, workers: 0), workload: .one))
    }

    // MARK: Saved settings

    func testSettingsAreUsedOnlyWithAdvancedOnAndForTheSameVersions() throws {
        let store = freshStore()
        let scope = NXTuneScope(peer: String(repeating: "A", count: 64), route: .usb, engine: .upload, workload: .batch)
        let profile = NXTuneProfile(chunk: 2 * mib, workers: 2)
        try store.apply(profile, scope: scope, limits: limits(), source: "manual", peerBuild: 76)
        XCTAssertEqual(store.lookup(scope, limits: limits(), peerBuild: 76).profile, .standard, "Advanced is off")
        store.setAdvanced(true)
        XCTAssertEqual(store.lookup(scope, limits: limits(), peerBuild: 76).profile, profile)
        XCTAssertEqual(store.lookup(scope, limits: limits(), peerBuild: 76).source, "manual")
        let other = store.lookup(scope, limits: limits(), peerBuild: 77)
        XCTAssertEqual(other.profile, .standard, "another PC version tests again")
        XCTAssertNotNil(other.fellBack)
        let wifi = NXTuneScope(peer: scope.peer, route: .wifi, engine: .upload, workload: .batch)
        XCTAssertEqual(store.lookup(wifi, limits: limits(), peerBuild: 76).profile, .standard, "kept per route")
    }

    /// B76-14 (Amine's decision): Advanced off keeps the saved settings for later; only Restore removes them.
    func testTurningAdvancedOffKeepsSettingsAndRestoreRemovesEverything() throws {
        let store = freshStore()
        let scope = NXTuneScope(peer: "PC-1", route: .wifi, engine: .download, workload: .one)
        let profile = NXTuneProfile(chunk: mib, workers: 2)
        store.setAdvanced(true)
        try store.apply(profile, scope: scope, limits: limits(.download), source: "optimized", peerBuild: 76)
        XCTAssertEqual(store.saved().profiles.count, 1)
        store.setAdvanced(false)
        XCTAssertFalse(store.saved().advanced)
        XCTAssertEqual(store.saved().profiles.count, 1, "kept while Advanced is off")
        XCTAssertEqual(store.lookup(scope, limits: limits(.download), peerBuild: 76).profile, .standard, "but not used")
        store.setAdvanced(true)
        XCTAssertEqual(store.lookup(scope, limits: limits(.download), peerBuild: 76).profile, profile, "used again")
        store.restoreDefaults()
        XCTAssertEqual(store.saved(), NXTuneStore.Saved())
    }

    func testARefusedSettingIsNotSaved() {
        let store = freshStore()
        let scope = NXTuneScope(peer: "PC-1", route: .usb, engine: .upload, workload: .one)
        XCTAssertThrowsError(try store.apply(NXTuneProfile(chunk: NXTuneProfile.adaptiveChunk, workers: 2), scope: scope,
                                             limits: limits(), source: "manual", peerBuild: 76))
        let bad = NXTuneScope(peer: "../x", route: .usb, engine: .upload, workload: .one)
        XCTAssertThrowsError(try store.apply(NXTuneProfile(chunk: mib, workers: 2), scope: bad, limits: limits(),
                                             source: "manual", peerBuild: 76))
        XCTAssertTrue(store.saved().profiles.isEmpty)
    }

    // MARK: Adaptive pieces

    func testAdaptiveGoesUpSlowlyAndDownAtOnce() {
        var a = NXAdaptive(sizes: NXTuneLimits.offeredChunks, start: mib)
        XCTAssertEqual(a.current, mib)
        XCTAssertNil(a.observe(bytes: Int64(8 * mib), seconds: 1, trouble: false, pressure: false), "first file sets the pace")
        XCTAssertNil(a.observe(bytes: Int64(8 * mib), seconds: 1, trouble: false, pressure: false))
        XCTAssertNil(a.observe(bytes: Int64(8 * mib), seconds: 1, trouble: false, pressure: false))
        XCTAssertEqual(a.observe(bytes: Int64(8 * mib), seconds: 1, trouble: false, pressure: false), 2 * mib)
        XCTAssertEqual(a.observe(bytes: Int64(8 * mib), seconds: 1, trouble: true, pressure: false), mib, "trouble steps down")
        XCTAssertNil(a.observe(bytes: Int64(8 * mib), seconds: 1, trouble: true, pressure: false), "never below the smallest")
        XCTAssertEqual(a.changes, 2)
    }

    func testSmallFilesDoNotMoveTheSize() {
        var a = NXAdaptive(sizes: NXTuneLimits.offeredChunks, start: 4 * mib)
        XCTAssertFalse(a.eligible(Int64(4 * mib)))
        for _ in 0..<10 { XCTAssertNil(a.observe(bytes: Int64(mib), seconds: 0.01, trouble: false, pressure: false)) }
        XCTAssertEqual(a.current, 4 * mib)
    }

    // MARK: Test files

    func testTestFileLayoutMatchesThePC() {
        let capacity = NXBenchSpec.named("capacity_batch")!
        XCTAssertEqual(capacity.files, 8)
        XCTAssertEqual(capacity.each, 64 * NXBench.mib)
        XCTAssertEqual(capacity.total, 512 * NXBench.mib)
        let batch = NXBenchSpec.named("screen_batch")!
        XCTAssertEqual(batch.layout.count, 16)
        XCTAssertEqual(batch.layout[0].path, "d00/f0000.bin")
        XCTAssertEqual(batch.layout[1].path, "d01/f0001.bin")
        XCTAssertEqual(batch.folderNames, ["d00", "d01"])
        XCTAssertEqual(batch.total, 256 * Int64(mib))
        XCTAssertEqual(NXBenchSpec.named("screen_one")!.layout.map(\.path), ["f0000.bin"])
        XCTAssertEqual(NXBenchSpec.confirm(for: batch).id, "confirm_batch")
    }

    func testOnlyPlainRelativePathsAreAccepted() {
        XCTAssertTrue(NXBenchEntry.validRel("d00/f0000.bin"))
        XCTAssertFalse(NXBenchEntry.validRel("../f0000.bin"))
        XCTAssertFalse(NXBenchEntry.validRel("/f0000.bin"))
        XCTAssertFalse(NXBenchEntry.validRel("d00/.NX-stage"))
        XCTAssertFalse(NXBenchEntry.validRel(""))
    }

    func testVerificationRejectsMissingChangedAndExtraFiles() {
        let a = NXBenchEntry(path: "f0000.bin", len: 4, sha256: String(repeating: "a", count: 64))
        let b = NXBenchEntry(path: "f0001.bin", len: 4, sha256: String(repeating: "b", count: 64))
        XCTAssertTrue(NXBenchVerdict.verify(expected: [a, b], got: [b, a], stagingLeft: 0).ok)
        XCTAssertEqual(NXBenchVerdict.verify(expected: [a, b], got: [a], stagingLeft: 0).missing, 1)
        var changed = b
        changed.sha256 = String(repeating: "c", count: 64)
        XCTAssertEqual(NXBenchVerdict.verify(expected: [a, b], got: [a, changed], stagingLeft: 0).changed, 1)
        let extra = NXBenchEntry(path: "f0002.bin", len: 4, sha256: String(repeating: "d", count: 64))
        XCTAssertFalse(NXBenchVerdict.verify(expected: [a, b], got: [a, b, extra], stagingLeft: 0).ok)
        XCTAssertFalse(NXBenchVerdict.verify(expected: [a, b], got: [a, b], stagingLeft: 1).ok, "a leftover part file fails")
    }

    func testScanAndGenerateAgree() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nx-bench-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let spec = NXBenchSpec(id: "t", title: "t", stage: .screen, files: 3, each: 70_000, folders: 2)
        let made = try NXBenchFiles.generate(spec, in: dir, stop: { false })
        let scanned = try NXBenchFiles.scan(dir)
        XCTAssertEqual(scanned.files, made)
        XCTAssertEqual(scanned.other, 0)
        XCTAssertTrue(NXBenchVerdict.verify(expected: made, got: scanned.files, stagingLeft: scanned.other).ok)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link"), withDestinationURL: dir)
        XCTAssertThrowsError(try NXBenchFiles.scan(dir), "a link is never followed")
    }

    // MARK: Optimizer

    func testCandidatesAreDeduplicatedByWhatTheyDo() {
        let l = limits()
        let c = NXOptimize.candidates(l, current: .standard, largest: Int64(16 * mib), files: 16)
        let effective = c.map { NXOptimize.effective(l, $0, largest: Int64(16 * mib)) }
        XCTAssertEqual(Set(effective).count, c.count)
        XCTAssertEqual(c.first, .standard)
        XCTAssertFalse(c.contains(NXTuneProfile(chunk: 4 * mib, workers: 4)), "the same as the default")
        let one = NXOptimize.candidates(l, current: .standard, largest: Int64(128 * mib), files: 1)
        XCTAssertFalse(one.contains(where: \.isAdaptive))
    }

    func testRecommendationNeedsAClearMajorityGain() {
        XCTAssertTrue(NXOptimize.judge([(100, 120), (100, 118), (100, 121)]).recommend)
        XCTAssertFalse(NXOptimize.judge([(100, 103), (100, 104), (100, 102)]).recommend, "under 5%")
        XCTAssertFalse(NXOptimize.judge([(100, 120), (100, 118)]).recommend, "too few pairs")
        XCTAssertFalse(NXOptimize.judge([(100, 140), (100, 95), (100, 96)]).recommend, "faster in only one pair")
        XCTAssertFalse(NXOptimize.judge([(100, 120), (60, 130), (140, 150)]).recommend, "within the noise")
    }

    func testOptimizerScreensThenConfirmsInInterleavedPairs() {
        let fast = NXTuneProfile(chunk: 2 * mib, workers: 2)
        let slow = NXTuneProfile(chunk: mib, workers: 2)
        var opt = NXOptimize.Optimizer(current: .standard, candidates: [.standard, fast, slow])
        let rate: [NXTuneProfile: Double] = [.standard: 100, fast: 130, slow: 90]
        var order: [NXTuneProfile] = []
        var steps = 0
        while let step = opt.next(), steps < 40 {
            steps += 1
            if step.confirm { order.append(step.profile) }
            opt.record(step, .done(bytes: Int64(rate[step.profile]! * 1000), secs: 1))
        }
        XCTAssertEqual(Array(order.prefix(4)), [.standard, fast, fast, .standard], "pairs alternate which runs first")
        guard case let .recommend(profile, verdict)? = opt.ending else { return XCTFail("expected a recommendation") }
        XCTAssertEqual(profile, fast)
        XCTAssertGreaterThanOrEqual(verdict.pairs, NXOptimize.pairs)
    }

    func testAMismatchStopsTheOptimizer() {
        var opt = NXOptimize.Optimizer(current: .standard, candidates: [.standard, NXTuneProfile(chunk: mib, workers: 2)])
        let step = opt.next()!
        opt.record(step, .integrityFailed)
        XCTAssertNil(opt.next())
        guard case .failed? = opt.ending else { return XCTFail("expected failed") }
    }

    func testLeftOutRunsAreNeverScored() {
        var opt = NXOptimize.Optimizer(current: .standard, candidates: [.standard])
        while let step = opt.next() { opt.record(step, .excluded("The connection changed during the run.")) }
        guard case .keep? = opt.ending else { return XCTFail("expected keep") }
        XCTAssertEqual(opt.screen.first?.excluded.count, 2, "one retry, then left out")
    }

    func testStopKeepsTheSettings() {
        var opt = NXOptimize.Optimizer(current: .standard, candidates: [.standard, NXTuneProfile(chunk: mib, workers: 2)])
        _ = opt.next()
        opt.stop()
        XCTAssertNil(opt.next())
        XCTAssertEqual(opt.ending, .stopped)
    }

    // MARK: Build 76 review (B76-15): memory

    func testPeakCountsEveryPieceInFlightLikeThePC() {
        XCTAssertEqual(NXTuneLimits.peak(chunk: 4 * mib, workers: 4), 36 * mib, "same as Limits::peak on the PC")
        // An engine default of 8 MiB with 4 connections fits chunk × workers (32 MiB) but not the real peak (72 MiB).
        let l = NXTuneLimits(engine: .upload, defaultChunk: 8 * mib, defaultWorkers: 6, chunks: NXTuneLimits.offeredChunks,
                             workers: [2, 4], fixedReason: nil)
        XCTAssertNotNil(l.refusal(NXTuneProfile(chunk: 0, workers: 4), workload: .one))
        XCTAssertNil(l.refusal(NXTuneProfile(chunk: 4 * mib, workers: 4), workload: .one), "36 MiB fits in 64 MiB")
        XCTAssertNil(l.refusal(.standard, workload: .one), "the Build 75 values are never refused")
    }

    func testReadingTheRestForTheHashAfterABreakIsHeldInTheBudget() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b7615-\(UUID().uuidString).bin")
        try Data(repeating: 7, count: 3 * mib + 5).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let fd = open(url.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        _ = lseek(fd, off_t(mib), SEEK_SET)

        let job = NXTuneJob(peer: nil, route: .usb, workload: .one, peerBuild: nil, trial: nil)
        let plan = NXTunePlan(chunk: mib, workers: 2, budgeted: false, source: "default", job: job, engine: .upload)
        let before = NXByteBudget.shared.stats.used
        var hashed = 0
        let end = try await WebDAVSession.hashRest(fd: fd, from: Int64(mib), size: Int64(3 * mib + 5), chunk: mib, plan: plan,
                                                   check: {}, update: { hashed += $0.count })
        XCTAssertEqual(end, Int64(3 * mib + 5))
        XCTAssertEqual(hashed, 2 * mib + 5)
        XCTAssertEqual(job.memoryPeak, mib, "each piece was held while it was read, one at a time")
        XCTAssertEqual(NXByteBudget.shared.stats.used, before, "and given back")
    }
}

extension Build76TuningTests {
    func testBudgetUnavailableOnlyOnSimulatorAndFinalTrialEligibility() {
        XCTAssertFalse(NXCostProbe.underPressure(thermal: 0, available: 0, simulator: true))
        XCTAssertTrue(NXCostProbe.underPressure(thermal: 0, available: 0, simulator: false))
        for simulator in [true, false] {
            XCTAssertTrue(NXCostProbe.underPressure(thermal: 2, available: 0, simulator: simulator))
            XCTAssertTrue(NXCostProbe.underPressure(thermal: 3, available: 128 << 20, simulator: simulator))
            XCTAssertTrue(NXCostProbe.underPressure(thermal: 0, available: 64 << 20, simulator: simulator))
            XCTAssertFalse(NXCostProbe.underPressure(thermal: 1, available: (64 << 20) + 1, simulator: simulator))
        }
        let run = NXOptimize.Outcome.done(bytes: 100, secs: 2)
        XCTAssertNil(NXPhoneTesting.finalOutcome(run, cancelled: true, pressured: false).score)
        XCTAssertNil(NXPhoneTesting.finalOutcome(run, cancelled: false, pressured: true).score)
        XCTAssertEqual(NXPhoneTesting.finalOutcome(run, cancelled: false, pressured: false).score, 50)
        XCTAssertEqual(NXPhoneTesting.finalOutcome(.integrityFailed, cancelled: true, pressured: true), .integrityFailed)
    }
}
