import Foundation
import SwiftUI

// Build 76 (NX076-03, 04, 06): Settings > Testing on the iPhone. It owns the settings of the iPhone's own
// engines (copies the iPhone starts, to and from the PC). The PC's Testing tab owns the copies the PC
// starts. Advanced is off after install; "Restore Build 75 defaults" turns it off and removes every
// setting, with or without a connection. No test runs by itself and nothing is tuned in the background.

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
        let rate = ms > 0 ? String(format: " · %.1f MB/s", Double(bytes) / 1_048_576 / (ms / 1000)) : ""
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
    @Published private(set) var target: NXTestTarget?
    @Published private(set) var targetNote = "Looking for the PC…"
    @Published private(set) var saved = NXTuneStore.shared.saved()
    @Published private(set) var recent: [NXRecentRun] = []
    @Published private(set) var history: [NXBenchRecord] = []
    @Published private(set) var running = false
    @Published private(set) var runTitle = ""
    @Published private(set) var runDetail = ""
    @Published private(set) var lastResult = ""
    @Published private(set) var optimizer: NXOptimize.Optimizer?
    @Published private(set) var optimizeLimits: NXTuneLimits?
    @Published private(set) var optimizeLargest: Int64 = 0
    @Published private(set) var recommendation: (profile: NXTuneProfile, scope: NXTuneScope, peerBuild: Int?, gain: Double)?
    @Published var notice: String?

    private var task: Task<Void, Never>?
    private let historyKey = "nx.benchHistory.v1"
    private let findTarget: () async -> NXTestTarget?
    private let busy: () -> Bool

    init(findTarget: @escaping () async -> NXTestTarget?, busy: @escaping () -> Bool) {
        self.findTarget = findTarget
        self.busy = busy
        if let data = UserDefaults.standard.data(forKey: historyKey),
           let rows = try? JSONDecoder().decode([NXBenchRecord].self, from: data) {
            history = rows
        }
    }

    func refresh() async {
        saved = NXTuneStore.shared.saved()
        recent = await NXDiagnostics.shared.recentTimings().compactMap(NXRecentRun.init)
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

    func clearHistory() {
        Task {
            await NXDiagnostics.shared.clearHistory()
            history = []
            UserDefaults.standard.removeObject(forKey: historyKey)
            await refresh()
        }
    }

    private func remember(_ record: NXBenchRecord) {
        history.insert(record, at: 0)
        if history.count > 30 { history.removeLast(history.count - 30) }
        if let data = try? JSONEncoder().encode(history) { UserDefaults.standard.set(data, forKey: historyKey) }
    }

    // MARK: Runs

    func stop() {
        task?.cancel()
        runDetail = "Stopping and removing the test files…"
    }

    /// Why a run can't start now, or nil.
    private func startRefusal() -> String? {
        if running { return "A test is already running." }
        if busy() { return "Finish or stop the transfer first." }
        guard let target else { return targetNote }
        return target.refusal
    }

    /// One run of `spec` with `profile` (nil: the setting a job would use now).
    func benchmark(_ engine: NXTuneEngine, spec: NXBenchSpec, profile: NXTuneProfile?) {
        if let why = startRefusal() { notice = why; return }
        guard let target else { return }
        let limits = target.limits(engine)
        if let fixed = limits.fixedReason { notice = fixed; return }
        let setting = profile ?? current(engine, spec.workload).profile
        if let why = limits.refusal(setting, workload: spec.workload) { notice = why; return }
        running = true
        runTitle = "\(engine.title) · \(spec.title)"
        runDetail = "Preparing the test files…"
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.running = false; self.task = nil }
            var context: NXBenchContext?
            do {
                context = try await self.open(target, engine: engine, spec: spec)
                self.runDetail = "Copying with \(setting.title)…"
                let (outcome, _) = await self.trial(context!, target: target, profile: setting)
                self.lastResult = Self.describe(outcome, setting: setting)
                self.remember(NXBenchRecord(engine: engine, workload: spec.id, route: target.route, setting: setting.title,
                                            rate: outcome.score.map { $0 / 1_048_576 }, note: Self.note(outcome)))
            } catch {
                self.lastResult = Task.isCancelled ? "Stopped. The test files were removed." : Self.safe(error)
            }
            if let context { await self.close(context) }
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
        let screenSpec = NXBenchSpec.named(workload == .one ? "screen_one" : "screen_batch")!
        let confirmSpec = NXBenchSpec.confirm(for: screenSpec)
        let current = self.current(engine, workload).profile
        let largest = screenSpec.each
        let start = NXOptimize.Optimizer(current: current,
                                         candidates: NXOptimize.candidates(limits, current: current, largest: largest, files: screenSpec.files))
        optimizer = start
        optimizeLimits = limits
        optimizeLargest = largest
        recommendation = nil
        running = true
        runTitle = "Auto optimize · \(engine.title) · \(workload.title)"
        runDetail = "Preparing the test files…"
        let peerBuild = target.peerBuild
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.running = false; self.task = nil }
            var opt = start
            var screenCtx: NXBenchContext?
            var confirmCtx: NXBenchContext?
            do {
                while let step = opt.next() {
                    try Task.checkCancellation()
                    let context: NXBenchContext
                    if step.confirm {
                        if let open = screenCtx { await self.close(open); screenCtx = nil }
                        if confirmCtx == nil {
                            self.runDetail = "Preparing the confirmation files…"
                            confirmCtx = try await self.open(target, engine: engine, spec: confirmSpec)
                        }
                        context = confirmCtx!
                    } else {
                        if screenCtx == nil { screenCtx = try await self.open(target, engine: engine, spec: screenSpec) }
                        context = screenCtx!
                    }
                    self.runDetail = "Run \(opt.runs + 1) · \(step.confirm ? "confirming" : "quick") · \(step.profile.title)"
                    let (outcome, _) = await self.trial(context, target: target, profile: step.profile)
                    if Task.isCancelled { break }
                    opt.record(step, outcome)
                    self.optimizer = opt
                }
            } catch {
                if !Task.isCancelled { self.lastResult = Self.safe(error) }
            }
            if Task.isCancelled { opt.stop() }
            self.optimizer = opt
            switch opt.ending {
            case let .recommend(profile, verdict)?:
                self.recommendation = (profile, scope, peerBuild, verdict.medianGain)
                self.lastResult = String(format: "%@ was %.0f%% faster in %d of %d pairs. Nothing changed yet.",
                                         profile.title, verdict.medianGain * 100, verdict.faster, verdict.pairs)
            case let .keep(why)?: self.lastResult = why
            case let .failed(why)?: self.lastResult = why
            case .stopped?: self.lastResult = "Stopped. Your settings are unchanged and the test files were removed."
            case nil: if self.lastResult.isEmpty { self.lastResult = "Your settings are unchanged." }
            }
            for ctx in [screenCtx, confirmCtx].compactMap({ $0 }) { await self.close(ctx) }
            await self.refresh()
        }
    }

    /// Saves the recommendation, if it still belongs to this PC, route and version. Turns Advanced on.
    func applyRecommendation() {
        guard let rec = recommendation, let target else { return }
        guard target.scope(rec.scope.engine, rec.scope.workload) == rec.scope, target.peerBuild == rec.peerBuild else {
            notice = "This result is from another connection or version. Run it again."
            recommendation = nil
            return
        }
        do {
            try NXTuneStore.shared.apply(rec.profile, scope: rec.scope, limits: target.limits(rec.scope.engine),
                                         source: "optimized", peerBuild: rec.peerBuild)
            NXTuneStore.shared.setAdvanced(true)
            notice = "Applied. The next transfer uses it; a running one keeps its settings."
            recommendation = nil
        } catch {
            notice = error.localizedDescription
        }
        saved = NXTuneStore.shared.saved()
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

    private func close(_ context: NXBenchContext) async {
        await Self.closeOnPC(context.session, id: context.pcID)
        context.session.disconnect()
        try? FileManager.default.removeItem(at: context.local)
    }

    /// One copy of the test files with `profile`, checked file by file. A run with a route change, a
    /// piece sent again or a wait for memory is left out with its reason; a file that doesn't match stops
    /// the optimizer.
    private func trial(_ context: NXBenchContext, target: NXTestTarget, profile: NXTuneProfile) async -> (NXOptimize.Outcome, Double) {
        let n = context.nextTrial()
        let folder = "t\(n)"
        let session = context.session
        let op = NXDiagnostics.newID()
        let job = NXTuneJob(peer: target.peer, route: target.route, workload: context.spec.workload,
                            peerBuild: target.peerBuild, trial: profile)
        NXTuning.begin(op, job: job)
        NXRunFacts.shared.begin(op, route: target.route.rawValue, peerBuild: target.peerBuild)
        let thermalStart = ProcessInfo.processInfo.thermalState.rawValue
        let started = ProcessInfo.processInfo.systemUptime
        let trialDir = context.local.appendingPathComponent(folder, isDirectory: true)
        var failure: Error?
        do {
            try await NXDiagnostics.$operation.withValue(op) {
                if context.engine == .upload {
                    let src = context.local.appendingPathComponent("src", isDirectory: true)
                    try await session.createDirectory(atPath: "/" + folder)
                    for f in context.spec.folderNames { try await session.createDirectory(atPath: "/\(folder)/\(f)") }
                    for e in context.manifest {
                        try Task.checkCancellation()
                        try await session.uploadFile(at: src.appendingPathComponent(e.path), toPath: "/\(folder)/\(e.path)", replacing: false)
                    }
                } else {
                    try FileManager.default.createDirectory(at: trialDir, withIntermediateDirectories: true)
                    for f in context.spec.folderNames {
                        try FileManager.default.createDirectory(at: trialDir.appendingPathComponent(f), withIntermediateDirectories: false)
                    }
                    for e in context.manifest {
                        try Task.checkCancellation()
                        try await session.downloadFile(atPath: "/" + e.path, to: trialDir.appendingPathComponent(e.path), knownSize: e.len)
                    }
                }
            }
        } catch {
            failure = error
        }
        let secs = ProcessInfo.processInfo.systemUptime - started
        let facts = NXRunFacts.shared.finish(op)
        NXTuning.end(op)

        var outcome: NXOptimize.Outcome
        var checkedBytes: Int64 = 0
        if Task.isCancelled {
            outcome = .excluded("Stopped.")
        } else if failure != nil {
            outcome = .excluded(facts.routeChanges > 0 ? "The connection changed during the run." : "The copy didn't finish.")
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
                if !verdict.ok { outcome = .integrityFailed }
                else if facts.routeChanges > 0 { outcome = .excluded("The connection changed during the run.") }
                else if facts.retries > 0 { outcome = .excluded("Some pieces had to be sent again.") }
                else if job.pressureFiles > 0 { outcome = .excluded("It waited for memory.") }
                else { outcome = .done(bytes: verdict.bytes, secs: secs) }
            } else {
                outcome = .excluded("The copy couldn't be checked.")
            }
        }
        // The trial's files go before the next run starts.
        if context.engine == .upload {
            await WebDAVSession.cleanUp { _ = try? await session.benchControl("POST", "bench/\(context.pcID)/clear") }
        } else {
            try? FileManager.default.removeItem(at: trialDir)
        }
        let ms = Int64((secs * 1000).rounded())
        NXDiagnostics.shared.timing(NXTransferTiming(
            kind: context.engine == .upload ? .toPC : .toIPhone,
            outcome: outcome.score != nil ? .done : (Task.isCancelled ? .cancelled : .failed),
            transport: target.route == .usb ? .usb : .wifi, prepMs: 0, xferMs: ms, finalMs: 0, totalMs: ms,
            bytes: checkedBytes, waits: 0, thermalStart: thermalStart,
            thermalEnd: ProcessInfo.processInfo.thermalState.rawValue, facts: facts), id: op)
        return (outcome, secs)
    }

    /// Off the main thread, and stopped with the test (the same task, so Stop reaches it).
    nonisolated private static func makeFiles(_ spec: NXBenchSpec, in dir: URL) async throws -> [NXBenchEntry] {
        try NXBenchFiles.generate(spec, in: dir, stop: { Task.isCancelled })
    }

    nonisolated private static func scanFiles(_ dir: URL) async throws -> (files: [NXBenchEntry], other: Int) {
        try NXBenchFiles.scan(dir, stop: { Task.isCancelled })
    }

    // MARK: Words

    static func describe(_ outcome: NXOptimize.Outcome, setting: NXTuneProfile) -> String {
        switch outcome {
        case let .done(bytes, secs):
            return String(format: "%@: %.1f MB/s, %@ checked in %.1f s.", setting.title,
                          Double(bytes) / 1_048_576 / secs, NXBench.bytesText(bytes), secs)
        case let .excluded(why): return "Not counted: \(why)"
        case .integrityFailed: return "A copied test file didn't match. Nothing was changed."
        }
    }

    static func note(_ outcome: NXOptimize.Outcome) -> String {
        switch outcome {
        case .done: return "checked"
        case let .excluded(why): return why
        case .integrityFailed: return "a file didn't match"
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

struct NXTestingView: View {
    @StateObject private var model: NXPhoneTesting
    let shareDiagnostics: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var benchEngine: NXTuneEngine = .upload
    @State private var benchSpec = "screen_one"
    @State private var optEngine: NXTuneEngine = .upload
    @State private var optWorkload: NXTuneWorkload = .one
    @State private var confirmClear = false
    @State private var confirmFull = false

    init(model: @autoclosure @escaping () -> NXPhoneTesting, shareDiagnostics: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model())
        self.shareDiagnostics = shareDiagnostics
    }

    var body: some View {
        NavigationStack {
            Form {
                connectionSection
                Section {
                    Button("Restore Build 75 defaults", systemImage: "arrow.uturn.backward") { model.restoreDefaults() }
                        .disabled(model.running)
                        .accessibilityIdentifier("testing-restore-defaults")
                } footer: {
                    Text("Turns Advanced off and removes every saved setting on this iPhone. Works without a connection.")
                }
                logsSection
                benchmarkSection
                optimizeSection
                advancedSection
            }
            .navigationTitle("Testing")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(model.running) }
            }
            .task { await model.refresh() }
            .refreshable { await model.refresh() }
            .alert("Testing", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(model.notice ?? "") }
            .interactiveDismissDisabled(model.running)
        }
        .accessibilityIdentifier("testing-screen-sheet")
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
            if model.running {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.runTitle).font(.headline)
                    Text(model.runDetail).font(.footnote).foregroundStyle(.secondary)
                    ProgressView()
                }
                Button("Stop", systemImage: "stop.circle", role: .destructive) { model.stop() }
                    .accessibilityIdentifier("testing-stop")
            }
            if !model.lastResult.isEmpty { Text(model.lastResult).font(.footnote) }
        } header: {
            Text("Connection")
        } footer: {
            Text("These settings are for copies this iPhone starts. Copies started on the PC use the PC's own Testing tab.")
        }
    }

    // MARK: Logs & diagnostics

    private var logsSection: some View {
        Section("Logs & diagnostics") {
            if model.recent.isEmpty {
                Text("No transfers recorded yet.").foregroundStyle(.secondary)
            } else {
                ForEach(model.recent.prefix(10)) { run in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(run.line)
                        Text(run.detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Button("Share diagnostics report…", systemImage: "square.and.arrow.up") { shareDiagnostics() }
                .accessibilityIdentifier("testing-share-diagnostics")
            Button("Clear history", systemImage: "trash", role: .destructive) { confirmClear = true }
                .disabled(model.running)
                .confirmationDialog("Clear the transfer history on this iPhone?", isPresented: $confirmClear, titleVisibility: .visible) {
                    Button("Clear history", role: .destructive) { model.clearHistory() }
                }
        }
    }

    // MARK: Benchmarks

    private var spec: NXBenchSpec { NXBenchSpec.named(benchSpec) ?? NXBenchSpec.all[0] }

    private var benchmarkSection: some View {
        Section {
            Picker("Direction", selection: $benchEngine) {
                ForEach(NXTuneEngine.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Test files", selection: $benchSpec) {
                ForEach(NXBenchSpec.all) { Text($0.title).tag($0.id) }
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
            .confirmationDialog("This test copies \(NXBench.bytesText(spec.total)) and can take a long time.",
                                isPresented: $confirmFull, titleVisibility: .visible) {
                Button("Start the full test") { model.benchmark(benchEngine, spec: spec, profile: nil) }
            }
            ForEach(model.history.prefix(10)) { r in
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.rate.map { String(format: "%.1f MB/s", $0) } ?? "Not counted")
                    Text("\(r.engine.title) · \(NXBenchSpec.named(r.workload)?.title ?? r.workload) · \(r.route.title) · \(r.setting) · \(r.note)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Benchmarks")
        } footer: {
            Text("Test files are random data in folders this app owns, never in your shared folder. They are checked file by file and removed when the test ends or stops.")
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
            if let opt = model.optimizer, let limits = model.optimizeLimits {
                ForEach(Array(opt.screen.enumerated()), id: \.offset) { _, s in
                    LabeledContent(s.profile == opt.current ? "\(s.profile.title) (current)" : s.profile.title,
                                   value: s.score.map { String(format: "%.1f MB/s", $0 / 1_048_576) }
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
            Text("Settings are kept for this PC, route, direction and number of files. A new setting is used from the next transfer; a running one keeps its settings. Turning Advanced off restores the Build 75 defaults.")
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
        DisclosureGroup("\(engine.title) · \(workload.title)") {
            LabeledContent("Using", value: "\(now.profile.title) (\(now.source))")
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
                if let refusal { Text(refusal).font(.footnote).foregroundStyle(.orange) }
                Button("Test this setting", systemImage: "play.circle") {
                    let spec = NXBenchSpec.named(workload == .one ? "screen_one" : "screen_batch")!
                    model.benchmark(engine, spec: spec, profile: choice)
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
            chunk = now.profile.chunk
            workers = now.profile.workers
        }
    }
}
