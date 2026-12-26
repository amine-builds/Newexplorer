import Foundation
import SwiftUI
import UIKit

// Build 76 (NX076-03, 04, 06): Settings > Testing on the iPhone. It owns the settings of the iPhone's own
// engines (copies the iPhone starts, to and from the PC). The PC's Testing tab owns the copies the PC
// starts. Advanced is off after install; "Restore Build 75 defaults" turns it off and removes every
// setting, with or without a connection. No test runs by itself and nothing is tuned in the background.
// Build 79 (NX079-08, 09): Testing and Logs are two pages of Settings. The app owns the test, so moving between
// the pages neither stops it nor starts another one.

/// One finished test run, kept for the history list. Fixed words and numbers only.
struct NXBenchRecord: Codable, Identifiable, Equatable {
    var id = UUID()
    var at = Date()
    var engine: NXTuneEngine
    var workload: String
    var route: NXTuneRoute
    var setting: String
    /// MB/s of checked bytes over the whole run, when it counted.
    var rate: Double?
    var note: String

    /// B76-14: Auto optimize runs are kept in the same list.
    var isOptimize: Bool { workload == "optimize_one" || workload == "optimize_batch" }
    var workloadTitle: String {
        switch workload {
        case "optimize_one": return NXTuneWorkload.one.title
        case "optimize_batch": return NXTuneWorkload.batch.title
        default: return NXBenchSpec.named(workload)?.title ?? workload
        }
    }
}

/// A row of the recent transfers list, read from the timing records.
struct NXRecentRun: Identifiable {
    let id = UUID()
    let line: String
    let detail: String

    init?(_ row: [String: Any]) {
        guard let kind = row["kind"] as? String, let outcome = row["outcome"] as? String else { return nil }
        let bytes = (row["bytes"] as? NSNumber)?.int64Value ?? 0
        let ms = (row["total_ms"] as? NSNumber)?.doubleValue ?? 0
        let direction = kind == "to_pc" ? "To PC" : (kind == "to_iphone" ? "To iPhone" : "On iPhone")
        let rate = ms > 0 ? String(format: " · %.1f MB/s", Double(bytes) / 1_000_000 / (ms / 1000)) : ""
        line = "\(direction) · \(outcome)\(rate)"
        let route = row["route_seq"] as? String ?? (row["transport"] as? String ?? "")
        let engine = row["engine"] as? String ?? ""
        let profile = row["profile"] as? String ?? "default"
        let build = row["build"].map { "\($0)" } ?? ""
        let peer = (row["peer_build"] as? NSNumber).map { " · PC \($0)" } ?? ""
        let phases = String(format: "prep %.1fs, copy %.1fs, final %.1fs",
                            ((row["prep_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000,
                            ((row["xfer_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000,
                            ((row["final_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000)
        let failure = outcome == "done" ? "" : " · \(outcome)"
        detail = "\(NXBench.bytesText(bytes)) · \(engine) · \(route) · \(profile) · \(phases) · iPhone \(build)\(peer)\(failure)"
        reason = (row["error_code"] as? NSNumber).map { Self.words(forError: $0.intValue) }
    }

    /// Build 79 (NX079-09): why it failed, when its record says so.
    let reason: String?

    /// A recorded error code in words. The code is all that is recorded, never the text of an error.
    static func words(forError code: Int) -> String {
        switch code {
        case -1001: return "It timed out."
        case -1003, -1004: return "The other device couldn’t be reached."
        case -1005: return "The connection was lost."
        case -1009: return "There was no network."
        case 28, 640: return "There wasn’t enough space."
        case 1, 13, 257, 513: return "It was stopped by a check or a missing permission."
        case 2, 4, 260: return "The file wasn’t there any more."
        case 17, 516: return "The name was already taken."
        default: return "Error \(code)."
        }
    }
}

/// Who the tests run against: the PC this iPhone reaches now, on the route it reaches it by.
struct NXTestTarget {
    let name: String
    let peer: String?
    let route: NXTuneRoute
    let peerBuild: Int?
    let version: String?
    let capabilities: WebDAVCapabilities
    let connect: () async throws -> WebDAVSession

    func limits(_ engine: NXTuneEngine) -> NXTuneLimits { NXTuneLimits.of(engine, capabilities: capabilities) }

    func scope(_ engine: NXTuneEngine, _ workload: NXTuneWorkload) -> NXTuneScope? {
        peer.map { NXTuneScope(peer: $0, route: route, engine: engine, workload: workload) }
    }

    /// Why tests can't run with this PC, or nil.
    var refusal: String? {
        if !capabilities.isCompanion { return "Tests need NewExplorer Companion on the PC." }
        if !capabilities.supportsBench { return "Update NewExplorer Companion on the PC to run tests from this iPhone." }
        if peer == nil { return "This PC has no id to keep settings for." }
        return nil
    }
}

/// One open test with the PC: a session that reaches only the test's folder there, and the files.
private final class NXBenchContext {
    let session: WebDAVSession
    let pcID: String
    let spec: NXBenchSpec
    let engine: NXTuneEngine
    let local: URL
    /// The files every trial must deliver.
    let manifest: [NXBenchEntry]
    private(set) var trials = 0

    init(session: WebDAVSession, pcID: String, spec: NXBenchSpec, engine: NXTuneEngine, local: URL, manifest: [NXBenchEntry]) {
        self.session = session
        self.pcID = pcID
        self.spec = spec
        self.engine = engine
        self.local = local
        self.manifest = manifest
    }

    func nextTrial() -> Int {
        trials += 1
        return trials
    }
}

@MainActor
final class NXPhoneTesting: ObservableObject {
    /// Build 79 (NX079-08): the part of the Testing page a run was started from. What it does, its Stop and how it
    /// ended are shown there, right under its button.
    enum Place { case costs, benchmark, optimize, advanced }
    @Published private(set) var place = Place.benchmark
    /// The last run didn't end with a result; the Logs page may say more.
    @Published private(set) var lastFailed = false
    /// Build 79 (NX079-08, F11): a test keeps the screen awake like any transfer. Before, a long one ended when the
    /// iPhone locked itself.
    private let wake = TransferWakeHolder(lock: .shared)

    @Published private(set) var target: NXTestTarget?
    @Published private(set) var targetNote = "Looking for the PC…"
    @Published private(set) var saved = NXTuneStore.shared.saved()
    @Published private(set) var recent: [NXRecentRun] = []
    @Published private(set) var history: [NXBenchRecord] = []
    @Published private(set) var running = false {
        didSet {
            wake.update(active: running)
            // Build 80 (NX080-06 e): the time iOS gave to remove the test files ends with the run.
            if !running { endCleanupTime() }
        }
    }
    @Published private(set) var runTitle = ""
    @Published private(set) var runDetail = ""
    @Published private(set) var lastResult = ""
    @Published private(set) var optimizer: NXOptimize.Optimizer?
    @Published private(set) var optimizeLimits: NXTuneLimits?
    @Published private(set) var optimizeLargest: Int64 = 0
    /// B76-14: `baseline` is the setting the test compared against. Apply refuses if it changed since.
    @Published private(set) var recommendation: (profile: NXTuneProfile, baseline: NXTuneProfile, scope: NXTuneScope, peerBuild: Int?, gain: Double)?
    @Published var notice: String?

    private var task: Task<Void, Never>?
    /// Build 80 (NX080-06 e): NewExplorer was left while a test ran; it ends with `leftAppText`.
    private var leftApp = false
    private var cleanupTime = UIBackgroundTaskIdentifier.invalid
    static let leftAppText = "Stopped, because NewExplorer was left. iOS pauses the app then, so the run couldn't count."
    private let historyKey = "nx.benchHistory.v1"
    private let clearedKey = "nx.resultsCleared.v1"
    private let defaults: UserDefaults
    private var findTarget: @MainActor () async -> NXTestTarget? = { nil }
    /// Why nothing may be started or deleted now (a copy, a save, a search…), or nil.
    private var blocker: @MainActor () -> String? = { nil }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: historyKey),
           let rows = try? JSONDecoder().decode([NXBenchRecord].self, from: data) {
            history = rows
        }
    }

    /// Build 79 (NX079-09): the main screen owns this model and says what a test runs against and what stands in its way.
    func connect(findTarget: @escaping @MainActor () async -> NXTestTarget?, blocker: @escaping @MainActor () -> String?) {
        self.findTarget = findTarget
        self.blocker = blocker
    }

    func refresh() async {
        saved = NXTuneStore.shared.saved()
        let cleared = (defaults.object(forKey: clearedKey) as? NSNumber)?.int64Value ?? 0
        recent = await NXDiagnostics.shared.recentTimings(since: cleared).compactMap(NXRecentRun.init)
        if !running {
            target = await findTarget()
            targetNote = target == nil ? "Connect to NewExplorer Companion over the cable or Wi-Fi to run tests." : ""
        }
    }

    // MARK: Settings

    var advanced: Bool { saved.advanced }

    func setAdvanced(_ on: Bool) {
        NXTuneStore.shared.setAdvanced(on)
        saved = NXTuneStore.shared.saved()
    }

    func restoreDefaults() {
        NXTuneStore.shared.restoreDefaults()
        saved = NXTuneStore.shared.saved()
        recommendation = nil
        notice = "Build 75 defaults restored. The next transfer uses them."
    }

    /// The setting a new job in this scope would start with now, where it came from and why it fell back.
    func current(_ engine: NXTuneEngine, _ workload: NXTuneWorkload) -> (profile: NXTuneProfile, source: String, fellBack: String?) {
        guard let target, let scope = target.scope(engine, workload) else { return (.standard, "default", nil) }
        return NXTuneStore.shared.lookup(scope, limits: target.limits(engine), peerBuild: target.peerBuild)
    }

    func apply(_ profile: NXTuneProfile, _ engine: NXTuneEngine, _ workload: NXTuneWorkload) {
        guard let target, let scope = target.scope(engine, workload) else { return }
        do {
            try NXTuneStore.shared.apply(profile, scope: scope, limits: target.limits(engine), source: "manual",
                                         peerBuild: target.peerBuild)
            notice = "Saved. The next transfer uses it; a running one keeps its settings."
        } catch {
            notice = error.localizedDescription
        }
        saved = NXTuneStore.shared.saved()
    }

    func reset(_ engine: NXTuneEngine, _ workload: NXTuneWorkload) {
        guard let target, let scope = target.scope(engine, workload) else { return }
        NXTuneStore.shared.reset(scope)
        saved = NXTuneStore.shared.saved()
    }

    /// Build 79 (NX079-09): empties the two lists of the Logs page. The diagnostic records are left as they are, so the
    /// report still holds everything.
    func clearResults() async {
        guard !running else { notice = "A test is running. Clear the results when it has ended."; return }
        history = []
        lastResult = ""
        defaults.removeObject(forKey: historyKey)
        defaults.set(NSNumber(value: Int64(Date().timeIntervalSince1970 * 1000)), forKey: clearedKey)
        await refresh()
    }

    /// Build 79 (NX079-09): deletes what the diagnostics report is made from. Not while something runs or is paused:
    /// its records would be cut in half.
    func deleteRecords(_ records: NXDiagnostics = .shared) async {
        if let why = deleteRefusal() { notice = why; return }
        await records.clearHistory()
        await refresh()
    }
    func deleteRefusal() -> String? { running ? "A test is running. Stop it first." : blocker() }

    private func remember(_ record: NXBenchRecord) {
        history.insert(record, at: 0)
        if history.count > 30 { history.removeLast(history.count - 30) }
        if let data = try? JSONEncoder().encode(history) { defaults.set(data, forKey: historyKey) }
    }

    /// Build 79 (NX079-08): a run starts; what the last one said goes.
    private func begin(_ place: Place, title: String, detail: String) {
        self.place = place
        lastResult = ""
        lastFailed = false
        leftApp = false
        runTitle = title
        runDetail = detail
        running = true
    }
    private func ended(_ text: String, failed: Bool = false) {
        // Build 80 (NX080-06 e): whatever the stopped run says, it stopped because the app was left.
        lastResult = leftApp ? Self.leftAppText : text
        lastFailed = leftApp ? false : failed
    }

    // MARK: Runs

    func stop() {
        task?.cancel()
        runDetail = "Stopping and removing the test files…"
    }

    /// Build 80 (NX080-06 e): NewExplorer went to the background while a test ran. iOS pauses the app then, so the run
    /// couldn't count: it stops, with time asked from iOS to remove the test files on both sides.
    func appLeft() {
        guard running, let task else { return }
        leftApp = true
        if cleanupTime == .invalid {
            cleanupTime = UIApplication.shared.beginBackgroundTask(withName: "NewExplorer test clean-up") { [weak self] in
                // iOS calls this on the main thread when the time runs out.
                MainActor.assumeIsolated { self?.endCleanupTime() }
            }
        }
        task.cancel()
        runDetail = "Stopping and removing the test files…"
    }

    private func endCleanupTime() {
        guard cleanupTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(cleanupTime)
        cleanupTime = .invalid
    }

    /// Why a run can't start now, or nil.
    private func startRefusal() -> String? {
        if running { return "A test is already running." }
        if let why = blocker() { return why }
        guard let target else { return targetNote }
        return target.refusal
    }

    func isolateCosts() {
        if let reason = startRefusal() { notice = reason; return }
        guard let target else { return }
        begin(.costs, title: "Storage and authenticated transport", detail: "Measuring local storage…")
        task = Task {
            defer { running = false; task = nil }
            var connection: WebDAVSession?
            var opened: String?
            do {
                let local = Task.detached(priority: .utility) { try NXCostProbe.storage() }
                let phone = try await withTaskCancellationHandler { try await local.value } onCancel: { local.cancel() }
                try NXCostProbe.check()
                let session = try await target.connect()
                connection = session
                guard session.capabilities.peerID == target.peer, Self.route(of: session) == target.route,
                      session.capabilities.supportsBench else { throw ExplorerError("The test connection changed.") }
                let (code, response) = try await session.benchControl("POST", "bench/open", json: ["direction":"send", "bytes":262144])
                guard code == 201, let reply = try JSONSerialization.jsonObject(with: response) as? [String:Any],
                      let id = reply["id"] as? String, NXBench.validID(id) else { throw ExplorerError("Could not open the test.") }
                opened = id
                runDetail = "Measuring PC storage…"
                let (status, result) = try await session.benchControl("POST", "bench/\(id)/storage")
                guard status == 200, let info = try JSONSerialization.jsonObject(with: result) as? [String:Any],
                      let pc = info["times_us"] as? [Int], pc.count == 4, pc.allSatisfy({ $0 >= 0 }) else {
                    throw ExplorerError("PC storage test failed. Check both versions.")
                }
                runDetail = "Checking memory round trips…"
                let block = try NXCostProbe.noise(262144)
                let start = ProcessInfo.processInfo.systemUptime
                for _ in 0..<64 {
                    try NXCostProbe.check()
                    try await session.memoryProbe(id, block: block)
                    guard Self.route(of: session) == target.route else { throw ExplorerError("Route changed.") }
                }
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                let peak = (info["peak_working_set"] as? NSNumber)?.int64Value ?? -1
                let op = NXDiagnostics.newID()
                NXDiagnostics.shared.event("probe_round_trip", id: op, bytes: 2 * NXCostProbe.size, item: 64, elapsed: elapsed)
                for i in 0..<4 {
                    NXDiagnostics.shared.event("probe_phone_storage", id: op, bytes: NXCostProbe.size, total: NXCostProbe.peakBytes,
                                               item: i, elapsed: Double(phone[i]) / 1e6)
                    NXDiagnostics.shared.event("probe_pc_storage", id: op, bytes: NXCostProbe.size, total: peak,
                                               item: i, elapsed: Double(pc[i]) / 1e6)
                }
                ended("16 MiB each. Write, first read, repeat, read with SHA-256 (µs)\niPhone \(phone)\nPC \(pc)\n" +
                    String(format: "64 authenticated round trips of 256 KiB each way including protocol and verification, %.3f s. ", elapsed) +
                    "Process peaks in bytes, iPhone \(NXCostProbe.peakBytes), PC \(peak).")
            } catch { ended(Task.isCancelled ? "Stopped." : Self.safe(error), failed: !Task.isCancelled) }
            if let connection, let opened { await Self.closeOnPC(connection, id: opened) }
            connection?.disconnect()
        }
    }

    /// One run of `spec` with `profile` (nil: the setting a job would use now).
    func benchmark(_ engine: NXTuneEngine, spec: NXBenchSpec, profile: NXTuneProfile?, from place: Place = .benchmark) {
        if let why = startRefusal() { notice = why; return }
        guard let target else { return }
        let limits = target.limits(engine)
        if let fixed = limits.fixedReason { notice = fixed; return }
        let setting = profile ?? current(engine, spec.workload).profile
        if let why = limits.refusal(setting, workload: spec.workload) { notice = why; return }
        begin(place, title: "\(engine.title) · \(spec.title)", detail: "Preparing the test files…")
        let action = ProcessInfo.processInfo.systemUptime
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.running = false; self.task = nil }
            var context: NXBenchContext?
            var text = ""
            var failed = false
            do {
                context = try await self.open(target, engine: engine, spec: spec)
                self.runDetail = "Copying with \(setting.title)…"
                let (outcome, _) = await self.trial(context!, target: target, profile: setting, action: action)
                text = Self.describe(outcome, setting: setting)
                failed = outcome.score == nil && !Task.isCancelled
                self.remember(NXBenchRecord(engine: engine, workload: spec.id, route: target.route, setting: setting.title,
                                            rate: outcome.score.map { $0 / 1_000_000 }, note: Self.note(outcome)))
            } catch {
                text = Task.isCancelled ? "Stopped. The test files were removed." : Self.safe(error)
                failed = !Task.isCancelled
            }
            // Build 80 (R1-09): the test is closed first, then the result is shown.
            var cleaned = true
            if let context { cleaned = await self.close(context) }
            self.ended(Self.cleanupWords(text, cleaned: cleaned), failed: failed)
            await self.refresh()
        }
    }

    /// The optimizer: quick runs of every distinct setting, then interleaved confirmation pairs of the best
    /// two against the current one. Nothing changes until Apply.
    func optimize(_ engine: NXTuneEngine, workload: NXTuneWorkload) {
        if let why = startRefusal() { notice = why; return }
        guard let target, let scope = target.scope(engine, workload) else { return }
        let limits = target.limits(engine)
        if let fixed = limits.fixedReason { notice = fixed; return }
        // Build 80 (NX080-06 c): the speed is measured first; from 2 to below 10 MB/s the small sizes are used.
        let normal = NXBenchSpec.optimizeSpecs(workload, .normal)
        let small = NXBenchSpec.optimizeSpecs(workload, .small)
        let speedSpec = NXBenchSpec.named("speed_check")!
        let current = self.current(engine, workload).profile
        let largest = normal.quick.each
        let start = NXOptimize.Optimizer.withSpeedCheck(
            current: current,
            normal: NXOptimize.candidates(limits, current: current, largest: largest, files: normal.quick.files),
            small: NXOptimize.candidates(limits, current: current, largest: small.quick.each, files: small.quick.files))
        optimizer = start
        optimizeLimits = limits
        optimizeLargest = largest
        recommendation = nil
        begin(.optimize, title: "Auto optimize · \(engine.title) · \(workload.title)", detail: "Preparing the test files…")
        let peerBuild = target.peerBuild
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.running = false; self.task = nil }
            var opt = start
            var speedCtx: NXBenchContext?
            var screenCtx: NXBenchContext?
            var confirmCtx: NXBenchContext?
            // Build 80 (NX080-06 d): how long the runs really took against what the measured speed expected.
            var realSecs = 0.0
            var expectedSecs = 0.0
            // Build 80 (R1-09): whether every test closed so far left nothing behind.
            var cleaned = true
            do {
                while let step = opt.next() {
                    try NXCostProbe.check()
                    let sizes = opt.sizes == .small ? small : normal
                    let context: NXBenchContext
                    if step.measure {
                        if speedCtx == nil { speedCtx = try await self.open(target, engine: engine, spec: speedSpec) }
                        context = speedCtx!
                    } else if step.confirm {
                        if let open = screenCtx { if !(await self.close(open)) { cleaned = false }; screenCtx = nil }
                        if confirmCtx == nil {
                            self.runDetail = "Preparing the confirmation files…"
                            confirmCtx = try await self.open(target, engine: engine, spec: sizes.confirm)
                        }
                        context = confirmCtx!
                    } else {
                        if let open = speedCtx { if !(await self.close(open)) { cleaned = false }; speedCtx = nil }
                        if screenCtx == nil { screenCtx = try await self.open(target, engine: engine, spec: sizes.quick) }
                        context = screenCtx!
                    }
                    let left = opt.runsLeft
                    let minutes = opt.speed.map {
                        NXOptimize.minutesLeft(speed: $0, quickBytes: sizes.quick.total, confirmBytes: sizes.confirm.total,
                                               left: left, realSecs: realSecs, expectedSecs: expectedSecs)
                    }
                    self.runDetail = NXOptimize.statusLine(step, run: opt.runs + 1, upTo: opt.runs + left.quick + left.confirm,
                                                           setting: NXOptimize.settingWords(limits, step.profile), minutes: minutes)
                    let runStart = ProcessInfo.processInfo.systemUptime
                    let (outcome, _) = await self.trial(context, target: target, profile: step.profile)
                    if Task.isCancelled { break }
                    if !step.measure, let speed = opt.speed {
                        realSecs += ProcessInfo.processInfo.systemUptime - runStart
                        expectedSecs += NXOptimize.expectedSecs(speed: speed, bytes: context.spec.total)
                    }
                    opt.record(step, outcome)
                    if NXCostProbe.constrained { opt.stop(); break }
                    self.optimizer = opt
                }
            } catch {
                if !Task.isCancelled { self.ended(Self.safe(error), failed: true) }
            }
            if Task.isCancelled { opt.stop() }
            // Build 80 (R1-09): the tests are closed first, then the result is shown.
            for ctx in [speedCtx, screenCtx, confirmCtx].compactMap({ $0 }) {
                if !(await self.close(ctx)) { cleaned = false }
            }
            self.optimizer = opt
            // Build 80 (R1-04): the recommended setting, right before the end, for the report's last search: piece size in
            // bytes (0 = default), connections (0 = default), code 1 for Adaptive.
            if case let .recommend(profile, _)? = opt.ending {
                NXDiagnostics.shared.event("optimize_choice", bytes: profile.isAdaptive ? 0 : Int64(max(profile.chunk, 0)),
                                           item: profile.workers, code: profile.isAdaptive ? 1 : 0)
            }
            // Build 80 (NX080-06): how the search ended, as a fixed code, with its runs and the measured speed.
            NXDiagnostics.shared.event("optimize_end", bytes: Int64(opt.speed ?? 0), item: opt.runs,
                                       code: Self.endCode(opt.ending, leftApp: self.leftApp))
            switch opt.ending {
            case let .recommend(profile, verdict)?:
                self.recommendation = (profile, current, scope, peerBuild, verdict.medianGain)
                self.ended(String(format: "%@ was %.0f%% faster in %d of %d pairs. Nothing changed yet.",
                                  profile.title, verdict.medianGain * 100, verdict.faster, verdict.pairs))
            case let .keep(why)?: self.ended(why)
            case let .failed(why)?: self.ended(why, failed: true)
            case .stopped?: self.ended(Self.cleanupWords("Stopped. Your settings are unchanged and the test files were removed.",
                                                         cleaned: cleaned))
            case nil: if self.lastResult.isEmpty { self.ended("Your settings are unchanged.") }
            }
            // B76-14: an Auto optimize run is kept in the history too, with its outcome in fixed words.
            if let record = Self.optimizeRecord(opt.ending, engine: engine, workload: workload, route: target.route) {
                self.remember(record)
            }
            await self.refresh()
        }
    }

    /// Saves the recommendation, if it still belongs to this PC, route and version and the setting in use is
    /// still the one it was compared against. The profile and Advanced are saved together (B76-14).
    func applyRecommendation() {
        guard let rec = recommendation, let target else { return }
        guard target.scope(rec.scope.engine, rec.scope.workload) == rec.scope, target.peerBuild == rec.peerBuild else {
            notice = "This result is from another connection or version. Run it again."
            recommendation = nil
            return
        }
        do {
            try NXTuneStore.shared.applyAndEnable(rec.profile, baseline: rec.baseline, scope: rec.scope,
                                                  limits: target.limits(rec.scope.engine), source: "optimized",
                                                  peerBuild: rec.peerBuild)
            notice = "Applied and Advanced turned on. The next transfer uses it; a running one keeps its settings."
            recommendation = nil
        } catch {
            notice = error.localizedDescription
            recommendation = nil
        }
        saved = NXTuneStore.shared.saved()
    }

    /// The history row for an Auto optimize run. A stopped run or one that never started leaves none.
    nonisolated static func optimizeRecord(_ ending: NXOptimize.Ending?, engine: NXTuneEngine, workload: NXTuneWorkload,
                                           route: NXTuneRoute) -> NXBenchRecord? {
        let kind = workload == .one ? "optimize_one" : "optimize_batch"
        switch ending {
        case let .recommend(profile, verdict)?:
            return NXBenchRecord(engine: engine, workload: kind, route: route, setting: profile.title, rate: nil,
                                 note: String(format: "Recommended, %.0f%% faster in %d of %d pairs",
                                              verdict.medianGain * 100, verdict.faster, verdict.pairs))
        case .keep?:
            return NXBenchRecord(engine: engine, workload: kind, route: route, setting: "Current setting", rate: nil,
                                 note: "Kept current setting")
        case .failed?:
            return NXBenchRecord(engine: engine, workload: kind, route: route, setting: "Current setting", rate: nil,
                                 note: "Failed")
        case .stopped?, nil:
            return nil
        }
    }

    func discardRecommendation() {
        recommendation = nil
    }

    // MARK: Test sessions

    /// Opens a test on the PC and makes the test files: the PC's for a copy to the iPhone, this iPhone's
    /// for a copy to the PC. Checks the free space on the iPhone first.
    private func open(_ target: NXTestTarget, engine: NXTuneEngine, spec: NXBenchSpec) async throws -> NXBenchContext {
        guard NXBench.roomFor(spec.total) else {
            throw ExplorerError("The iPhone needs \(NXBench.bytesText(spec.total + NXBench.keepFree)) free for this test.")
        }
        let session = try await target.connect()
        guard session.capabilities.supportsBench, session.capabilities.peerID == target.peer,
              NXPhoneTesting.route(of: session) == target.route else {
            session.disconnect()
            throw ExplorerError("The PC or the connection changed. Open Testing again.")
        }
        let local = NXBench.base.appendingPathComponent("local-" + NXBench.newID(), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
            let body: [String: Any] = engine == .download ? ["direction": "receive", "workload": spec.id]
                                                          : ["direction": "send", "bytes": spec.total]
            var manifest: [NXBenchEntry] = []
            if engine == .upload {
                let made = local.appendingPathComponent("src", isDirectory: true)
                manifest = try await Self.makeFiles(spec, in: made)
            }
            let (status, data) = try await session.benchControl("POST", "bench/open", json: body)
            let opened = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            guard status == 201, let id = opened["id"] as? String, NXBench.validID(id) else {
                throw ExplorerError(Self.pcReason(opened) ?? "The PC couldn't start the test.")
            }
            let context: NXBenchContext
            if engine == .download {
                manifest = try await waitForPayload(session, id: id)
            }
            context = NXBenchContext(session: session, pcID: id, spec: spec, engine: engine, local: local, manifest: manifest)
            session.serveBench(id)
            // A test runs only on the route it was opened on; a session that moved meanwhile isn't used.
            guard NXPhoneTesting.route(of: session) == target.route else {
                await NXPhoneTesting.closeOnPC(session, id: id)
                throw ExplorerError("The connection changed while the test was starting. Try again.")
            }
            return context
        } catch {
            try? FileManager.default.removeItem(at: local)
            session.disconnect()
            throw error
        }
    }

    /// Waits while the PC writes its test files, then takes their manifest.
    private func waitForPayload(_ session: WebDAVSession, id: String) async throws -> [NXBenchEntry] {
        do {
            for _ in 0..<1800 {
                try Task.checkCancellation()
                let (status, data) = try await session.benchControl("GET", "bench/\(id)")
                let state = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                guard status == 200 else { throw ExplorerError("The PC closed the test.") }
                switch state["state"] as? String {
                case "ready":
                    guard let list = NXBenchEntry.list(state["manifest"]), !list.isEmpty else {
                        throw ExplorerError("The PC's test files couldn't be read.")
                    }
                    return list
                case "failed":
                    throw ExplorerError(Self.pcReason(state) ?? "The PC couldn't make the test files.")
                default:
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            throw ExplorerError("The PC took too long to make the test files.")
        } catch {
            await NXPhoneTesting.closeOnPC(session, id: id)
            throw error
        }
    }

    private static func closeOnPC(_ session: WebDAVSession, id: String) async {
        await WebDAVSession.cleanUp { _ = try? await session.benchControl("DELETE", "bench/\(id)") }
    }

    /// Build 80 (R1-09): true only if the PC answered `cleaned: true` and the iPhone's test folder is gone. The PC is
    /// asked and its answer awaited even after Stop, so the words shown afterwards are true.
    @discardableResult
    private func close(_ context: NXBenchContext) async -> Bool {
        let session = context.session, id = context.pcID
        let ask = Task.detached { () -> Bool in
            guard let answer = try? await session.benchControl("DELETE", "bench/\(id)") else { return false }
            return NXPhoneTesting.pcCleaned(status: answer.0, data: answer.1)
        }
        let pc = await ask.value
        context.session.disconnect()
        try? FileManager.default.removeItem(at: context.local)
        return pc && !FileManager.default.fileExists(atPath: context.local.path)
    }

    /// Build 80 (R1-09): the PC's answer to closing a test.
    nonisolated static func pcCleaned(status: Int, data: Data) -> Bool {
        guard status == 200, let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return answer["cleaned"] as? Bool == true
    }

    /// Build 80 (R1-09): the words about the test files, said only when they were removed.
    nonisolated static let filesLeftText = "Some test files are still there. They are removed the next time NewExplorer and the Companion start."
    nonisolated static func cleanupWords(_ text: String, cleaned: Bool) -> String {
        guard !cleaned else { return text }
        return text
            .replacingOccurrences(of: " and the test files were removed.", with: ". " + filesLeftText)
            .replacingOccurrences(of: "The test files were removed.", with: filesLeftText)
    }

    /// One copy of the test files with `profile`, checked file by file. A run with a route change, a
    /// piece sent again or a wait for memory is left out with its reason; a file that doesn't match stops
    /// the optimizer.
    private func trial(_ context: NXBenchContext, target: NXTestTarget, profile: NXTuneProfile, action: Double? = nil) async -> (NXOptimize.Outcome, Double) {
        do { try NXCostProbe.check() } catch { return (.excluded("Stopped for heat, memory pressure or cancellation."), 0) }
        let n = context.nextTrial()
        let folder = "t\(n)"
        let session = context.session
        let op = NXDiagnostics.newID()
        let job = NXTuneJob(peer: target.peer, route: target.route, workload: context.spec.workload,
                            peerBuild: target.peerBuild, trial: profile)
        NXTuning.begin(op, job: job)
        NXRunFacts.shared.begin(op, route: target.route.rawValue, peerBuild: target.peerBuild)
        // B76-05: the speed test's workload id, the word the benchmark parser groups by.
        NXRunFacts.shared.workload(context.spec.id, id: op)
        let thermalStart = ProcessInfo.processInfo.thermalState.rawValue
        let started = ProcessInfo.processInfo.systemUptime
        let trialDir = context.local.appendingPathComponent(folder, isDirectory: true)
        // B76-09/13: one meter for the whole trial, so its route waits and first/last byte are known.
        let meter = TransferMeter()
        // Build 80 (NX080-06 a): a run that can't count ends at once, with the first reason it can't.
        let leftOut = NXLeftOut()
        // Testing only. A single sustained file can stay inside the transport for minutes.
        let monitor = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                let facts = NXRunFacts.shared.peek(op)
                if let why = NXLeftOut.reason(routeChanges: facts.routeChanges, retries: facts.retries,
                                              pressure: job.pressureCount, waits: meter.byteTimes.waits) {
                    leftOut.keep(why)
                    meter.cancel()
                    return
                }
                if NXCostProbe.constrained { meter.cancel(); return }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        defer { monitor.cancel() }
        var failure: Error?
        do {
            try await NXDiagnostics.$operation.withValue(op) {
                if context.engine == .upload {
                    let src = context.local.appendingPathComponent("src", isDirectory: true)
                    try await session.createDirectory(atPath: "/" + folder)
                    for f in context.spec.folderNames { try await session.createDirectory(atPath: "/\(folder)/\(f)") }
                    for e in context.manifest {
                        try Task.checkCancellation()
                        try await session.uploadFile(at: src.appendingPathComponent(e.path), toPath: "/\(folder)/\(e.path)", replacing: false,
                                                     meter: meter)
                    }
                } else {
                    try FileManager.default.createDirectory(at: trialDir, withIntermediateDirectories: true)
                    for f in context.spec.folderNames {
                        try FileManager.default.createDirectory(at: trialDir.appendingPathComponent(f), withIntermediateDirectories: false)
                    }
                    for e in context.manifest {
                        try Task.checkCancellation()
                        try await session.downloadFile(atPath: "/" + e.path, to: trialDir.appendingPathComponent(e.path), knownSize: e.len,
                                                       meter: meter)
                    }
                }
            }
        } catch {
            failure = error
        }
        let ended = ProcessInfo.processInfo.systemUptime
        // Preserve the B76 comparison interval. The independent manifest audit is timed separately.
        let secs = ended - started
        let times = meter.byteTimes
        let thermalEnd = ProcessInfo.processInfo.thermalState.rawValue
        NXTuning.end(op)

        var outcome: NXOptimize.Outcome
        var checkedBytes: Int64 = 0
        var verifiedOK = false
        let peek = NXRunFacts.shared.peek(op)
        if Task.isCancelled {
            outcome = .excluded("Stopped.")
        } else if let why = leftOut.reason {
            outcome = .excluded(why)
        } else if meter.isCancelled || NXCostProbe.constrained {
            outcome = .excluded("Stopped for heat or memory pressure.")
        } else if let failure {
            outcome = Self.unfinished(failure, routeChanges: peek.routeChanges)
            if case .refused = outcome {
                NXDiagnostics.shared.event("trial_refused", id: op, item: n, code: Self.status(of: failure) ?? 0)
            }
        } else {
            // Exactly the expected files, each with its length and SHA-256.
            var verdict: NXBenchVerdict?
            if context.engine == .upload {
                if let (status, data) = try? await session.benchControl("GET", "bench/\(context.pcID)/manifest",
                                                                         query: [URLQueryItem(name: "folder", value: folder)]),
                   status == 200,
                   let listed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let files = NXBenchEntry.list(listed["files"]) {
                    verdict = NXBenchVerdict.verify(expected: context.manifest, got: files,
                                                    stagingLeft: (listed["staging"] as? NSNumber)?.intValue ?? 0)
                } else {
                    verdict = nil
                }
            } else {
                let scanned = try? await Self.scanFiles(trialDir)
                verdict = scanned.map { NXBenchVerdict.verify(expected: context.manifest, got: $0.files, stagingLeft: $0.other) }
            }
            if let verdict {
                checkedBytes = verdict.bytes
                verifiedOK = verdict.ok
                outcome = Self.judgeTrial(verdict: verdict, routeChanges: peek.routeChanges, retries: peek.retries,
                                          pressure: job.pressureFiles, waits: times.waits,
                                          thermal: max(thermalStart, thermalEnd), secs: secs,
                                          adapted: job.adaptiveChanges > 0)
            } else {
                outcome = .excluded("The copy couldn't be checked.")
            }
        }
        let audited = ProcessInfo.processInfo.systemUptime
        outcome = Self.finalOutcome(outcome, cancelled: Task.isCancelled,
                                    pressured: leftOut.reason == nil && (meter.isCancelled || NXCostProbe.constrained))
        NXDiagnostics.shared.event("trial_verification", id: op, bytes: checkedBytes, total: NXCostProbe.peakBytes,
                                   item: n, code: thermalEnd, elapsed: audited - ended)
        if let action, outcome.score != nil {
            // Includes disposable fixture setup. Never combine with overlapping engine phase totals.
            NXDiagnostics.shared.event("trial_action_verified", id: op, bytes: checkedBytes, item: n, elapsed: audited - action)
        }
        NXRunFacts.shared.trialDone(trial: context.pcID, adaptChanges: job.adaptiveChanges, memPeak: job.memoryPeak,
                                    verified: verifiedOK, id: op)
        let facts = NXRunFacts.shared.finish(op)
        // The trial's files go before the next run starts.
        if context.engine == .upload {
            await WebDAVSession.cleanUp { _ = try? await session.benchControl("POST", "bench/\(context.pcID)/clear") }
        } else {
            try? FileManager.default.removeItem(at: trialDir)
        }
        // B76-13: the real phases (to the first byte, the copy, the check and clean-up after the last byte).
        let phases = NXTransferTiming.split(start: started, first: times.first, last: times.last, end: ended)
        NXDiagnostics.shared.timing(NXTransferTiming(
            kind: context.engine == .upload ? .toPC : .toIPhone,
            outcome: outcome.score != nil ? .done : (Task.isCancelled ? .cancelled : .failed),
            transport: target.route == .usb ? .usb : .wifi, prepMs: phases.prep, xferMs: phases.xfer,
            finalMs: phases.final, totalMs: phases.total,
            bytes: checkedBytes, waits: times.waits, thermalStart: thermalStart,
            thermalEnd: thermalEnd, facts: facts), id: op)
        return (outcome, secs)
    }

    /// Build 80 (NX080-06): the `optimize_end` record's code. 1 recommend, 2 keep, 3 too slow, 4 the current setting
    /// had no good run, 5 failed, 6 stopped, 7 NewExplorer was left, 0 never started.
    nonisolated static func endCode(_ ending: NXOptimize.Ending?, leftApp: Bool) -> Int {
        switch ending {
        case .recommend?: return 1
        case let .keep(why)?:
            if why == NXOptimize.currentNoGood { return 4 }
            return why.hasPrefix("This connection is too slow for the test") ? 3 : 2
        case .failed?: return 5
        case .stopped?: return leftApp ? 7 : 6
        case nil: return 0
        }
    }

    /// iOS `ProcessInfo.ThermalState.serious`: the iPhone slows itself down from here (B76-09).
    nonisolated static let thermalSerious = 2

    nonisolated static func finalOutcome(_ result: NXOptimize.Outcome, cancelled: Bool,
                                         pressured: Bool) -> NXOptimize.Outcome {
        guard result != .integrityFailed else { return result }
        if cancelled { return .excluded("Stopped.") }
        if case .refused = result { return result }
        if pressured { return .excluded("Stopped for heat or memory pressure.") }
        return result
    }

    /// Build 79 (NX079-08): the status the PC refused a request with, if that is what the error is.
    nonisolated static func status(of error: Error) -> Int? {
        if error is NameTakenOnServer { return 409 }
        if error is ReplaceRefused { return 412 }
        return (error as? ExplorerError)?.status
    }

    /// Build 79 (NX079-08): what a test copy that didn't finish means. A refusal by the PC (its status says the request
    /// was wrong or doesn't fit) ends the test with that reason; anything else leaves only this run out.
    nonisolated static func unfinished(_ error: Error, routeChanges: Int) -> NXOptimize.Outcome {
        if routeChanges > 0 { return .excluded("The connection changed during the run.") }
        guard let code = status(of: error) else { return .excluded("The copy didn't finish.") }
        if (400..<500).contains(code) || code == 507 { return .refused("The PC refused the test copy (HTTP \(code)).") }
        return .excluded("The copy didn't finish (the PC answered \(code)).")
    }

    /// B76-09: how a checked trial counts. A file that doesn't match stops the optimizer; a run that
    /// changed route, sent pieces again, waited for memory or for its route, ran hot or has no time is
    /// left out with its reason.
    nonisolated static func judgeTrial(verdict: NXBenchVerdict, routeChanges: Int, retries: Int, pressure: Int, waits: Int,
                           thermal: Int, secs: Double, adapted: Bool) -> NXOptimize.Outcome {
        if !verdict.ok { return .integrityFailed }
        if routeChanges > 0 { return .excluded("The connection changed during the run.") }
        if retries > 0 { return .excluded("Some pieces had to be sent again.") }
        if pressure > 0 { return .excluded("It waited for memory.") }
        if waits > 0 { return .excluded("The connection paused during the run.") }
        if thermal >= thermalSerious { return .excluded("The iPhone was hot, so it may have slowed itself down.") }
        if !(secs > 0) { return .excluded(NXOptimize.noTime) }
        return .done(bytes: verdict.bytes, secs: secs, adapted: adapted)
    }

    /// Off the main thread, and stopped with the test (the same task, so Stop reaches it).
    nonisolated private static func makeFiles(_ spec: NXBenchSpec, in dir: URL) async throws -> [NXBenchEntry] {
        try NXBenchFiles.generate(spec, in: dir, stop: { Task.isCancelled || NXCostProbe.constrained })
    }

    nonisolated private static func scanFiles(_ dir: URL) async throws -> (files: [NXBenchEntry], other: Int) {
        try NXBenchFiles.scan(dir, stop: { Task.isCancelled || NXCostProbe.constrained })
    }

    // MARK: Words

    static func describe(_ outcome: NXOptimize.Outcome, setting: NXTuneProfile) -> String {
        switch outcome {
        case let .done(bytes, secs, _):
            // B76-14: MB/s is 1,000,000 bytes a second everywhere (the PC, the history, here); no time, no speed.
            guard secs > 0 else { return "\(setting.title): \(NXBench.bytesText(bytes)) checked, no time measured." }
            return String(format: "%@: %.1f MB/s, %@ checked in %.1f s.", setting.title,
                          Double(bytes) / 1_000_000 / secs, NXBench.bytesText(bytes), secs)
        case let .excluded(why): return "Not counted: \(why)"
        case .integrityFailed: return "A copied test file didn't match. Nothing was changed."
        case let .refused(why): return "\(why) Nothing was measured."
        }
    }

    static func note(_ outcome: NXOptimize.Outcome) -> String {
        switch outcome {
        case .done: return "checked"
        case let .excluded(why): return why
        case .integrityFailed: return "a file didn't match"
        case let .refused(why): return why
        }
    }

    /// The PC's own short reason, never anything that looks like a path.
    static func pcReason(_ v: [String: Any]) -> String? {
        guard let why = v["error"] as? String, why.count <= 160, !why.contains("/"), !why.contains("\\") else { return nil }
        return why
    }

    static func safe(_ error: Error) -> String {
        if let e = error as? ExplorerError, let text = e.errorDescription, !text.contains("/") { return text }
        return "The test couldn't finish."
    }
}

// MARK: - Finding the PC

extension NXPhoneTesting {
    static func route(of session: WebDAVSession) -> NXTuneRoute {
        session.activeLink == .usb ? .usb : .wifi
    }

    /// The PC to test against: the cable when it is connected, then the paired Wi-Fi link, then a PC open
    /// in a pane. Each test makes its own session from the same source and closes it at the end.
    static func findTarget(usb: (() async throws -> WebDAVSession)?, wifiLink: (() async throws -> WebDAVSession)?,
                           panes: [WebDAVSession]) async -> NXTestTarget? {
        var makers: [() async throws -> WebDAVSession] = []
        if let usb { makers.append(usb) }
        if let wifiLink { makers.append(wifiLink) }
        for s in panes where s.capabilities.isCompanion {
            makers.append {
                try await WebDAVSession.connect(url: s.baseURLString, auth: s.auth, pinnedCertSHA256: s.pinnedCertSHA256,
                                                displayName: s.displayName)
            }
        }
        for make in makers {
            guard let probe = try? await make() else { continue }
            defer { probe.disconnect() }
            let caps = probe.capabilities
            guard caps.isCompanion else { continue }
            return NXTestTarget(name: caps.serverHostname ?? "PC",
                                peer: caps.peerID.flatMap { NXTuneScope.validPeer($0) ? $0 : nil },
                                route: route(of: probe), peerBuild: NXTuning.peerBuild(caps),
                                version: caps.companionVersion, capabilities: caps, connect: make)
        }
        return nil
    }
}

// MARK: - The Testing screen

/// Settings > Testing. Build 79 (NX079-09): a page of Settings; the model belongs to the app, so a test goes on while
/// the pages change.
struct NXTestingView: View {
    @ObservedObject var model: NXPhoneTesting
    let makeReport: @MainActor () async throws -> URL

    @State private var benchEngine: NXTuneEngine = .upload
    @State private var benchSpec = "screen_one"
    @State private var optEngine: NXTuneEngine = .upload
    @State private var optWorkload: NXTuneWorkload = .one
    @State private var confirmFull = false

    var body: some View {
        Form {
            connectionSection
            benchmarkSection
            costsSection
            optimizeSection
            advancedSection
            Section {
                Button("Restore Build 75 defaults", systemImage: "arrow.uturn.backward") { model.restoreDefaults() }
                    .disabled(model.running)
                    .accessibilityIdentifier("testing-restore-defaults")
            } footer: {
                Text("Turns Advanced off and removes every saved setting on this iPhone. Works without a connection.")
            }
            Section {
                logsLink("Logs", id: "testing-open-logs")
            } footer: {
                Text("Earlier tests, recent transfers and the diagnostics report.")
            }
        }
        .greyWhileOff()
        .navigationTitle("Testing")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.refresh() }
        .refreshable { await model.refresh() }
        .accessibilityIdentifier("testing-screen-sheet")
    }

    private func logsLink(_ title: String, id: String) -> some View {
        NavigationLink { NXLogsView(model: model, makeReport: makeReport) } label: {
            Label(title, systemImage: "list.bullet.rectangle")
        }
        .accessibilityIdentifier(id)
    }

    /// Build 79 (NX079-08): what the run that was started here does, its Stop and how it ended, right under its button.
    @ViewBuilder private func status(_ place: NXPhoneTesting.Place) -> some View {
        if model.place == place {
            if model.running {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.runTitle).font(.headline)
                    Text(model.runDetail).font(.footnote).foregroundStyle(.secondary)
                    ProgressView()
                }
                Button(role: .destructive) { model.stop() } label: {
                    Label { Text("Stop").redWord() } icon: { Image(systemName: "stop.circle") }
                }
                    .accessibilityIdentifier("testing-stop")
            } else if !model.lastResult.isEmpty {
                Text(model.lastResult).font(.footnote).accessibilityIdentifier("testing-result")
                if model.lastFailed { logsLink("See the logs", id: "testing-result-logs") }
            }
        }
    }

    // MARK: Connection

    private var connectionSection: some View {
        Section {
            if let target = model.target {
                LabeledContent("PC", value: target.name)
                LabeledContent("Route", value: target.route.title)
                LabeledContent("Versions", value: "iPhone \(NXTuneStore.appVersion) · PC \(target.version ?? "unknown")")
                if let why = target.refusal { Text(why).foregroundStyle(.secondary) }
            } else {
                Text(model.targetNote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Connection")
        } footer: {
            Text("These settings are for copies this iPhone starts. Copies started on the PC use the PC's own Testing tab.")
        }
    }

    // MARK: Benchmarks

    private var spec: NXBenchSpec { NXBenchSpec.offered.first { $0.id == benchSpec } ?? NXBenchSpec.offered[0] }

    private var benchmarkSection: some View {
        Section {
            Picker("Direction", selection: $benchEngine) {
                ForEach(NXTuneEngine.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Test files", selection: $benchSpec) {
                ForEach(NXBenchSpec.offered) { Text($0.title).tag($0.id) }
            }
            LabeledContent("Data each run", value: NXBench.bytesText(spec.total))
            LabeledContent("Free space needed", value: "\(NXBench.bytesText(spec.total + NXBench.keepFree)) on the iPhone, \(NXBench.bytesText(spec.total)) on the PC")
            if let target = model.target {
                LabeledContent("Setting", value: model.current(benchEngine, spec.workload).profile.title)
                if let fixed = target.limits(benchEngine).fixedReason { Text(fixed).foregroundStyle(.secondary) }
            }
            Button("Start test", systemImage: "play.circle") {
                if spec.stage == .full { confirmFull = true } else { model.benchmark(benchEngine, spec: spec, profile: nil) }
            }
            .disabled(model.running || model.target == nil)
            .accessibilityIdentifier("testing-start-benchmark")
            .accentOnEveryPage()
            .confirmationDialog("This test copies \(NXBench.bytesText(spec.total)) and can take a long time.",
                                isPresented: $confirmFull, titleVisibility: .visible) {
                Button("Start the full test") { model.benchmark(benchEngine, spec: spec, profile: nil) }
            }
            .questionWords()
            status(.benchmark)
        } header: {
            Text("Benchmarks")
        } footer: {
            Text("Test files are random data in folders this app owns, never in your shared folder. They are checked file by file and removed when the test ends or stops.")
        }
    }

    private var costsSection: some View {
        Section {
            Button("Compare storage and transport") { model.isolateCosts() }
                .disabled(model.running || model.target == nil)
                .accessibilityIdentifier("testing-isolate-costs")
            status(.costs)
        } footer: {
            Text("Measures the storage of both devices and the connection separately, with 16 MiB of test data each. It isn’t compared with the benchmarks.")
        }
    }

    // MARK: Auto optimize

    private var optimizeSection: some View {
        Section {
            Picker("Direction", selection: $optEngine) {
                ForEach(NXTuneEngine.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Files", selection: $optWorkload) {
                ForEach(NXTuneWorkload.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if let target = model.target, target.limits(optEngine).fixedReason == nil {
                let limits = target.limits(optEngine)
                let screen = NXBenchSpec.named(optWorkload == .one ? "screen_one" : "screen_batch")!
                let current = model.current(optEngine, optWorkload).profile
                let candidates = NXOptimize.candidates(limits, current: current, largest: screen.each, files: screen.files)
                let budget = NXOptimize.budget(candidates.count)
                LabeledContent("Settings to try", value: "\(candidates.count)")
                LabeledContent("Runs", value: "\(budget.min) to \(budget.max)")
                LabeledContent("Data", value: "\(NXBench.bytesText(screen.total)) quick, \(NXBench.bytesText(NXBenchSpec.confirm(for: screen).total)) per confirmation run")
                LabeledContent("Current", value: current.title)
                LabeledContent("Build 75 default", value: "\(NXBench.bytesText(Int64(limits.defaultChunk))) pieces, \(limits.defaultWorkers) connections")
            } else if let target = model.target, let fixed = target.limits(optEngine).fixedReason {
                Text(fixed).foregroundStyle(.secondary)
            }
            Button("Find the best setting", systemImage: "wand.and.stars") { model.optimize(optEngine, workload: optWorkload) }
                .disabled(model.running || model.target == nil)
                .accessibilityIdentifier("testing-start-optimize")
            status(.optimize)
            if let opt = model.optimizer, let limits = model.optimizeLimits {
                ForEach(Array(opt.screen.enumerated()), id: \.offset) { _, s in
                    LabeledContent(s.profile == opt.current ? "\(s.profile.title) (current)" : s.profile.title,
                                   value: s.score.map { String(format: "%.1f MB/s", $0 / 1_000_000) }
                                       ?? (s.excluded.last.map { "Not counted: \($0)" } ?? (s.tries == 0 ? "Waiting" : "No result")))
                        .font(.footnote)
                }
                ForEach(Array(opt.finals.enumerated()), id: \.offset) { _, f in
                    LabeledContent("Confirming \(f.profile.title)",
                                   value: f.verdict.map { String(format: "%+.0f%%, %d of %d pairs faster", $0.medianGain * 100, $0.faster, $0.pairs) }
                                       ?? "\(f.pairs.count) of \(f.target) pairs")
                        .font(.footnote)
                }
                Text("Effective: \(NXOptimize.effective(limits, opt.current, largest: model.optimizeLargest))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let rec = model.recommendation {
                Text(String(format: "Recommended: %@ (%.0f%% faster).", rec.profile.title, rec.gain * 100))
                Text("Apply saves it and turns Advanced on. Other settings you applied before are used again too.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Apply", systemImage: "checkmark.circle") { model.applyRecommendation() }
                    .accessibilityIdentifier("testing-apply-recommendation")
                Button("Keep my settings") { model.discardRecommendation() }
            }
        } header: {
            Text("Auto optimize")
        } footer: {
            Text("Quick runs of each setting, then pairs against the current one. A setting is recommended only when it is more than 5% faster and faster in most pairs. Nothing changes until you press Apply.")
        }
    }

    // MARK: Advanced

    private var advancedSection: some View {
        Section {
            Toggle("Advanced", isOn: Binding(get: { model.advanced }, set: { model.setAdvanced($0) }))
                .disabled(model.running)
                .accessibilityIdentifier("testing-advanced-toggle")
            if model.advanced {
                status(.advanced)
                if let target = model.target {
                    ForEach(NXTuneEngine.allCases, id: \.self) { engine in
                        ForEach(NXTuneWorkload.allCases, id: \.self) { workload in
                            NXManualRow(model: model, target: target, engine: engine, workload: workload)
                        }
                    }
                } else {
                    Text("Connect to the PC to change settings for it.").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Advanced")
        } footer: {
            Text("Settings are kept for this PC, route, direction and number of files. A new setting is used from the next transfer; a running one keeps its settings. Turning Advanced off uses the Build 75 defaults and keeps your saved settings for later. \"Restore Build 75 defaults\" removes them.")
        }
    }
}

/// One direction and number of files on the Advanced list: what it uses now and the choices.
private struct NXManualRow: View {
    @ObservedObject var model: NXPhoneTesting
    let target: NXTestTarget
    let engine: NXTuneEngine
    let workload: NXTuneWorkload
    @State private var chunk = 0
    @State private var workers = 0
    @State private var loaded = false

    var body: some View {
        let limits = target.limits(engine)
        let now = model.current(engine, workload)
        let choice = NXTuneProfile(chunk: chunk, workers: workers)
        let refusal = limits.refusal(choice, workload: workload)
        let preview = model.recommendation.flatMap { rec -> NXTuneProfile? in
            rec.scope.engine == engine && rec.scope.workload == workload ? rec.profile : nil
        }
        DisclosureGroup("\(engine.title) · \(workload.title)") {
            LabeledContent("Using", value: "\(now.profile.title) (\(now.source))")
            if let preview {
                Text("Preview: \(preview.title) from Auto optimize, not applied yet.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let fell = now.fellBack { Text(fell).font(.footnote).foregroundStyle(.secondary) }
            LabeledContent("Build 75 default", value: "\(NXBench.bytesText(Int64(limits.defaultChunk))) pieces, \(limits.defaultWorkers) connections")
            LabeledContent("Memory for pieces", value: NXBench.bytesText(Int64(NXTuneLimits.budgetBytes)))
            if let fixed = limits.fixedReason {
                Text(fixed).foregroundStyle(.secondary)
            } else {
                Picker("Piece size", selection: $chunk) {
                    Text("Default").tag(0)
                    ForEach(limits.chunks, id: \.self) { Text("Fixed \(NXBench.bytesText(Int64($0)))").tag($0) }
                    Text(workload == .one ? "Adaptive (needs several files)" : "Adaptive").tag(NXTuneProfile.adaptiveChunk)
                }
                Picker("Connections", selection: $workers) {
                    Text("Default").tag(0)
                    ForEach(NXTuneLimits.offeredWorkers, id: \.self) { w in
                        Text(limits.workers.contains(w) ? "Fixed \(w)" : "\(w) (not offered by this PC)").tag(w)
                    }
                }
                if let refusal { Text(refusal).font(.footnote).foregroundStyle(Seaglass.orange) }
                Button("Test this setting", systemImage: "play.circle") {
                    let spec = NXBenchSpec.named(workload == .one ? "screen_one" : "screen_batch")!
                    model.benchmark(engine, spec: spec, profile: choice, from: .advanced)
                }
                .disabled(refusal != nil || model.running)
                Button("Apply", systemImage: "checkmark.circle") { model.apply(choice, engine, workload) }
                    .disabled(refusal != nil || model.running)
                Button("Reset", systemImage: "arrow.uturn.backward") {
                    model.reset(engine, workload)
                    chunk = 0
                    workers = 0
                }
                .disabled(model.running)
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            let start = preview ?? now.profile
            chunk = start.chunk
            workers = start.workers
        }
        // B76-14: the pickers follow what is saved after Apply, Reset or Restore, and preselect a recommendation.
        .onChange(of: now.profile) { _, profile in
            chunk = profile.chunk
            workers = profile.workers
        }
        .onChange(of: preview) { _, profile in
            guard let profile else { return }
            chunk = profile.chunk
            workers = profile.workers
        }
    }
}

#if DEBUG
extension NXPhoneTesting {
    /// For the pictures of every screen: Auto optimize has ended with a recommendation.
    func showResultForScreens(_ target: NXTestTarget) {
        guard let scope = target.scope(.upload, .one) else { return }
        let limits = target.limits(.upload)
        let faster = NXTuneProfile(chunk: 4 * NXTuneLimits.mib, workers: 4)
        let all = NXOptimize.candidates(limits, current: .standard, largest: 128 * NXBench.mib, files: 1)
        var run = NXOptimize.Optimizer.withSpeedCheck(current: .standard, normal: all, small: all)
        var speed = 58_000_000.0
        // The same steps a real run takes, with made-up times.
        for _ in 0..<200 {
            guard let step = run.next() else { break }
            speed += 150_000
            let gain = step.profile == faster ? 1.21 : 1.0
            run.record(step, .done(bytes: 512 * NXBench.mib, secs: Double(512 * NXBench.mib) / (speed * gain)))
        }
        place = .optimize
        optimizer = run
        optimizeLimits = limits
        optimizeLargest = 128 * NXBench.mib
        recommendation = (faster, .standard, scope, target.peerBuild, 0.21)
        lastResult = "\(faster.title) was 21% faster in 6 of 6 pairs. Nothing changed yet."
    }
}
#endif
