import XCTest
@testable import Newexplorer

/// Build 76 Pass 2: one test (or more) for each of Neon's findings fixed on the iPhone side.
final class Build76ReviewTests: XCTestCase {
    private let mib = 1_048_576

    // MARK: B76-12 bench byte checks never overflow

    func testB7612HugeAndNegativeSizesAreRefusedWithoutOverflow() {
        XCTAssertFalse(NXBench.fits(Int64.max, free: Int64.max), "bytes + keepFree would overflow")
        XCTAssertFalse(NXBench.fits(Int64.max - NXBench.keepFree + 1, free: Int64.max))
        XCTAssertTrue(NXBench.fits(Int64.max - NXBench.keepFree, free: Int64.max))
        XCTAssertFalse(NXBench.fits(-1, free: Int64.max))
        XCTAssertTrue(NXBench.fits(0, free: NXBench.keepFree))
        XCTAssertFalse(NXBench.fits(1, free: NXBench.keepFree))

        let limit = NXBench.maxSessionBytes
        XCTAssertTrue(NXUSBBench.withinLimit(limit, used: 0, limit: limit))
        XCTAssertFalse(NXUSBBench.withinLimit(1, used: limit, limit: limit))
        XCTAssertFalse(NXUSBBench.withinLimit(Int64.max, used: 1, limit: limit), "used + bytes would overflow")
        XCTAssertFalse(NXUSBBench.withinLimit(-5, used: 0, limit: limit))
        XCTAssertFalse(NXUSBBench.withinLimit(Int64.max, used: 0, limit: Int64.max), "never above the session cap")
    }

    // MARK: helpers

    private func limits(_ engine: NXTuneEngine = .upload) -> NXTuneLimits {
        NXTuneLimits(engine: engine, defaultChunk: 4 * mib, defaultWorkers: 4, chunks: NXTuneLimits.offeredChunks,
                     workers: [2, 4], fixedReason: nil)
    }

    private func freshStore() -> NXTuneStore {
        let name = "nx.review.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return NXTuneStore(defaults: defaults)
    }

    /// Runs the optimizer to its end, scoring each run with `outcome`.
    private func run(_ opt: inout NXOptimize.Optimizer, limit: Int = 200,
                     _ outcome: (NXOptimize.Step, Int) -> NXOptimize.Outcome) -> Int {
        var n = 0
        while let step = opt.next(), n < limit {
            opt.record(step, outcome(step, n))
            n += 1
        }
        return n
    }

    // MARK: B76-08 adaptive pieces

    func testB7608AdaptiveStartsInTheMiddleSoItCanGoBothWays() {
        XCTAssertEqual(NXAdaptive.start(for: [mib, 2 * mib, 4 * mib, 8 * mib]), 2 * mib)
        XCTAssertEqual(NXAdaptive.start(for: [4 * mib, mib, 2 * mib]), 2 * mib)
        XCTAssertEqual(NXAdaptive.start(for: [mib]), mib)
        XCTAssertEqual(NXAdaptive.start(for: []), 0)
        let start = NXAdaptive.start(for: NXTuneLimits.offeredChunks)
        let a = NXAdaptive(sizes: NXTuneLimits.offeredChunks, start: start)
        XCTAssertGreaterThan(a.current, NXTuneLimits.offeredChunks.min()!, "room to go down")
        XCTAssertLessThan(a.current, NXTuneLimits.offeredChunks.max()!, "room to go up")
    }

    func testB7608AdaptiveThatNeverAdaptedIsNotRecommended() {
        let adaptive = NXTuneProfile(chunk: NXTuneProfile.adaptiveChunk, workers: 4)
        var opt = NXOptimize.Optimizer(current: .standard, candidates: [.standard, adaptive])
        _ = run(&opt) { step, _ in
            .done(bytes: step.profile == adaptive ? 150_000 : 100_000, secs: 1, adapted: false)
        }
        guard case let .keep(why)? = opt.ending else { return XCTFail("expected keep") }
        XCTAssertFalse(why.isEmpty)
        XCTAssertEqual(opt.finals.first?.verdict?.why, NXOptimize.neverAdapted)
    }

    func testB7608AdaptiveThatAdaptedCanBeRecommended() {
        let adaptive = NXTuneProfile(chunk: NXTuneProfile.adaptiveChunk, workers: 4)
        var opt = NXOptimize.Optimizer(current: .standard, candidates: [.standard, adaptive])
        _ = run(&opt) { step, _ in
            .done(bytes: step.profile == adaptive ? 150_000 : 100_000, secs: 1, adapted: step.profile == adaptive)
        }
        guard case let .recommend(profile, _)? = opt.ending else { return XCTFail("expected a recommendation") }
        XCTAssertEqual(profile, adaptive)
    }

    func testB7608AdaptiveIsRefusedForOneFile() {
        let adaptive = NXTuneProfile(chunk: NXTuneProfile.adaptiveChunk, workers: 4)
        XCTAssertNotNil(limits().refusal(adaptive, workload: .one))
        XCTAssertNil(limits().refusal(adaptive, workload: .batch))
    }

    // MARK: B76-09 optimizer

    func testB7609BudgetIsATrueUpperBound() {
        XCTAssertEqual(NXOptimize.budget(1).max, 2, "only the current setting: no finalists")
        let n = 6
        let bound = NXOptimize.budget(n).max
        XCTAssertEqual(bound, n * 2 + NXOptimize.finalists * (2 * NXOptimize.maxPairs + 2 * NXOptimize.maxMisses))
        // Worst case: every quick run left out once, every confirming run alternating good and left out.
        let candidates = (0..<n).map { i in i == 0 ? NXTuneProfile.standard : NXTuneProfile(chunk: [mib, 2 * mib, 4 * mib, 8 * mib, 16 * mib][i - 1], workers: 2) }
        var opt = NXOptimize.Optimizer(current: .standard, candidates: candidates)
        var screenedOnce = Set<NXTuneProfile>()
        let runs = run(&opt, limit: 10_000) { step, i in
            if !step.confirm {
                if screenedOnce.insert(step.profile).inserted { return .excluded("The connection changed during the run.") }
                return .done(bytes: step.profile == .standard ? 100_000 : 101_000, secs: 1)
            }
            return i % 3 == 0 ? .excluded("The connection paused during the run.") : .done(bytes: 100_000 + Int64(i % 7) * 1_000, secs: 1)
        }
        XCTAssertNotNil(opt.ending)
        XCTAssertLessThanOrEqual(runs, bound)
        XCTAssertEqual(opt.runs, runs)
    }

    func testB7609ACandidateWithLeftOutRunsIsUnstable() {
        let fast = NXTuneProfile(chunk: 2 * mib, workers: 2)
        var opt = NXOptimize.Optimizer(current: .standard, candidates: [.standard, fast])
        _ = run(&opt) { step, _ in
            if step.confirm && step.profile == fast { return .excluded("The connection changed during the run.") }
            return .done(bytes: step.profile == fast ? 200_000 : 100_000, secs: 1)
        }
        guard case .keep? = opt.ending else { return XCTFail("expected keep") }
        XCTAssertEqual(opt.finals.first?.verdict?.why, NXOptimize.unstable)
        XCTAssertEqual(opt.finals.first?.candidateMisses, NXOptimize.unstableAfter)
        XCTAssertEqual(opt.finals.first?.baselineMisses, 0)
    }

    func testB7609AHiccupOfTheCurrentSettingDoesNotDisqualifyTheCandidate() {
        let fast = NXTuneProfile(chunk: 2 * mib, workers: 2)
        var opt = NXOptimize.Optimizer(current: .standard, candidates: [.standard, fast])
        var baselineHiccups = 0
        _ = run(&opt) { step, _ in
            if step.confirm && step.profile == .standard && baselineHiccups < 2 {
                baselineHiccups += 1
                return .excluded("The connection paused during the run.")
            }
            return .done(bytes: step.profile == fast ? 150_000 : 100_000, secs: 1)
        }
        guard case let .recommend(profile, verdict)? = opt.ending else { return XCTFail("expected a recommendation") }
        XCTAssertEqual(profile, fast)
        XCTAssertNil(verdict.why)
        XCTAssertEqual(opt.finals.first?.baselineMisses, 2)
        XCTAssertEqual(opt.finals.first?.candidateMisses, 0)
        XCTAssertTrue(opt.finals.first?.excluded.allSatisfy { $0.hasPrefix("Current setting: ") } ?? false)
    }

    func testB7609ARunWithNoTimeIsLeftOutWithAReason() {
        var opt = NXOptimize.Optimizer(current: .standard, candidates: [.standard])
        _ = run(&opt) { _, _ in .done(bytes: 100_000, secs: 0) }
        XCTAssertEqual(opt.screen.first?.excluded.first, NXOptimize.noTime)
        XCTAssertNil(opt.screen.first?.score)
    }

    func testB7609TrialsAreLeftOutWhenTheRunWasDisturbed() {
        let good = NXBenchVerdict(files: 1, bytes: 1_000_000)
        func judge(routeChanges: Int = 0, retries: Int = 0, pressure: Int = 0, waits: Int = 0, thermal: Int = 0,
                   secs: Double = 1, adapted: Bool = false, verdict: NXBenchVerdict? = nil) -> NXOptimize.Outcome {
            NXPhoneTesting.judgeTrial(verdict: verdict ?? good, routeChanges: routeChanges, retries: retries,
                                      pressure: pressure, waits: waits, thermal: thermal, secs: secs, adapted: adapted)
        }
        XCTAssertEqual(judge(), .done(bytes: 1_000_000, secs: 1, adapted: false))
        XCTAssertEqual(judge(adapted: true).adapted, true)
        XCTAssertNil(judge(waits: 1).score, "a reconnect wait")
        XCTAssertNil(judge(thermal: NXPhoneTesting.thermalSerious).score, "serious heat")
        XCTAssertNotNil(judge(thermal: NXPhoneTesting.thermalSerious - 1).score, "fair heat still counts")
        XCTAssertNil(judge(routeChanges: 1).score)
        XCTAssertNil(judge(retries: 1).score)
        XCTAssertNil(judge(pressure: 1).score)
        XCTAssertEqual(judge(secs: 0), .excluded(NXOptimize.noTime))
        XCTAssertEqual(judge(verdict: NXBenchVerdict(files: 1, bytes: 1, changed: 1)), .integrityFailed)
    }

    // MARK: B76-14 Apply checks the baseline and is one write; Advanced off keeps settings

    func testB7614ApplyRefusesWhenTheSettingChangedSinceTheTest() throws {
        let store = freshStore()
        let scope = NXTuneScope(peer: "PC-1", route: .usb, engine: .upload, workload: .batch)
        let best = NXTuneProfile(chunk: 2 * mib, workers: 2)
        try store.apply(NXTuneProfile(chunk: mib, workers: 2), scope: scope, limits: limits(), source: "manual", peerBuild: 76)
        store.setAdvanced(true)
        // The test compared against the Build 75 default, but a manual setting is in use now.
        XCTAssertThrowsError(try store.applyAndEnable(best, baseline: .standard, scope: scope, limits: limits(),
                                                      source: "optimized", peerBuild: 76))
        XCTAssertEqual(store.lookup(scope, limits: limits(), peerBuild: 76).profile, NXTuneProfile(chunk: mib, workers: 2), "unchanged")
    }

    func testB7614ApplySavesTheSettingAndTurnsAdvancedOnTogether() throws {
        let store = freshStore()
        let scope = NXTuneScope(peer: "PC-1", route: .usb, engine: .upload, workload: .batch)
        let best = NXTuneProfile(chunk: 2 * mib, workers: 2)
        XCTAssertFalse(store.saved().advanced)
        try store.applyAndEnable(best, baseline: .standard, scope: scope, limits: limits(), source: "optimized", peerBuild: 76)
        XCTAssertTrue(store.saved().advanced)
        let now = store.lookup(scope, limits: limits(), peerBuild: 76)
        XCTAssertEqual(now.profile, best)
        XCTAssertEqual(now.source, "optimized")
    }

    func testB7614ARefusedApplyChangesNothing() {
        let store = freshStore()
        let scope = NXTuneScope(peer: "PC-1", route: .usb, engine: .upload, workload: .one)
        let adaptive = NXTuneProfile(chunk: NXTuneProfile.adaptiveChunk, workers: 2)
        XCTAssertThrowsError(try store.applyAndEnable(adaptive, baseline: .standard, scope: scope, limits: limits(),
                                                      source: "optimized", peerBuild: 76))
        XCTAssertEqual(store.saved(), NXTuneStore.Saved(), "Advanced stays off and nothing is saved")
    }

    func testB7614OptimizeRunsAreKeptInTheHistory() {
        let verdict = NXOptimize.Verdict(pairs: 3, medianGain: 0.2, noise: 0.01, faster: 3, recommend: true)
        let rec = NXPhoneTesting.optimizeRecord(.recommend(NXTuneProfile(chunk: 2 * mib, workers: 2), verdict),
                                                engine: .upload, workload: .batch, route: .usb)
        XCTAssertEqual(rec?.workload, "optimize_batch")
        XCTAssertTrue(rec?.isOptimize ?? false)
        XCTAssertEqual(rec?.workloadTitle, NXTuneWorkload.batch.title)
        XCTAssertTrue(rec?.note.hasPrefix("Recommended") ?? false)
        XCTAssertEqual(NXPhoneTesting.optimizeRecord(.keep("x"), engine: .download, workload: .one, route: .wifi)?.note,
                       "Kept current setting")
        XCTAssertEqual(NXPhoneTesting.optimizeRecord(.failed("x"), engine: .upload, workload: .one, route: .usb)?.note, "Failed")
        XCTAssertNil(NXPhoneTesting.optimizeRecord(.stopped, engine: .upload, workload: .one, route: .usb))
        XCTAssertNil(NXPhoneTesting.optimizeRecord(nil, engine: .upload, workload: .one, route: .usb))
    }

    // MARK: B76-05 / B76-13 timing record

    func testB7605And13TheTimingRecordHasTheWorkloadAndTheSettingAskedFor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let diag = NXDiagnostics(directory: root, limit: 64 * 1024)
        let facts = NXRunFacts()
        let op = NXDiagnostics.newID()
        facts.begin(op, route: "usb", peerBuild: 76)
        facts.engine(.uploadChunked, chunk: 2 * mib, workers: 2, id: op)
        facts.profile("optimized", id: op)
        facts.requested(chunk: 0, workers: 2, adaptive: true, trial: false, id: op)
        facts.workload("batch", id: op)
        facts.workload("../bad", id: op) // refused: not a workload word
        facts.memory(peak: 12 * mib, id: op)
        facts.memory(peak: 3 * mib, id: op)
        facts.fileDone(checked: true, id: op)
        let done = facts.finish(op)
        XCTAssertEqual(done.profile, "optimized", "adaptive pieces no longer overwrite the source")
        XCTAssertTrue(done.adaptive)
        diag.timing(NXTransferTiming(kind: .toPC, outcome: .done, transport: .usb, prepMs: 1, xferMs: 2, finalMs: 3,
                                     totalMs: 6, bytes: 17, waits: 0, thermalStart: 0, thermalEnd: 0, facts: done), id: op)
        let data = try await diag.records()
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(data.split(separator: 10).first))) as? [String: Any])
        XCTAssertEqual(row["workload"] as? String, "batch")
        XCTAssertEqual(row["profile"] as? String, "optimized")
        XCTAssertEqual((row["adaptive"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((row["chunk_req"] as? NSNumber)?.intValue, 2 * mib, "adaptive: no fixed size asked, the one used is shown (as on the PC)")
        XCTAssertEqual((row["chunk_eff"] as? NSNumber)?.intValue, 2 * mib)
        XCTAssertEqual((row["workers_req"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((row["mem_peak"] as? NSNumber)?.intValue, 12 * mib)
    }

    func testB7613ResumeCountsTheRealBytesOfAShortLastPiece() {
        let ledger = RangeLedger()
        ledger.insert(0, length: Int64(4 * mib))
        ledger.insert(Int64(4 * mib), length: 10)
        ledger.insert(Int64(4 * mib), length: 10) // the same piece again counts once
        XCTAssertEqual(ledger.count, 2)
        XCTAssertEqual(ledger.bytes, Int64(4 * mib) + 10, "never 2 whole pieces, never above the file size")
    }
}
