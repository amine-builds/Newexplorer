import Foundation

// Build 76 (NX076-03, 05): tuned copies between the iPhone and NewExplorer Companion.
//
// Nothing here changes a transfer unless the user turned on Advanced in Settings > Testing and saved a
// setting for that exact case, or a test on the Testing screen runs a trial. Otherwise every engine runs
// with the Build 75 values it computed itself, through the same code path.
//
// A setting is kept per PC (its peer id), route (cable or Wi-Fi), direction, engine and workload (one
// file or a batch). Each job takes a snapshot when its first file starts, so a change made while it runs
// counts from the next job. Only 1, 2 and 4 MiB pieces and 2 or 4 connections are offered, plus the
// engine's own value; the PC's 4 MiB range limit and its connection count are never exceeded.

enum NXTuneRoute: String, Codable, CaseIterable, Sendable {
    case usb, wifi
    var title: String { self == .usb ? "USB cable" : "Wi-Fi" }
}

enum NXTuneWorkload: String, Codable, CaseIterable, Sendable {
    case one, batch
    var title: String { self == .one ? "One file" : "Several files" }

    /// One file, or several files or a folder.
    static func of(_ items: [Entry]) -> NXTuneWorkload {
        items.count > 1 || items.contains(where: { $0.isFolder }) ? .batch : .one
    }
}

/// The two iPhone engines that send a file in pieces. The raw values are the engine names of the timing
/// record (`NXRunFacts.Engine`).
enum NXTuneEngine: String, Codable, CaseIterable, Sendable {
    case upload = "phone_upload_chunked"
    case download = "phone_download_ranges"
    var direction: String { self == .upload ? "to_pc" : "to_iphone" }
    var title: String { self == .upload ? "iPhone to PC" : "PC to iPhone" }
}

/// `chunk`: 0 the engine's own size, -1 Adaptive, otherwise bytes. `workers`: 0 the engine's own count.
struct NXTuneProfile: Codable, Equatable, Hashable, Sendable {
    static let adaptiveChunk = -1
    var chunk: Int
    var workers: Int

    static let standard = NXTuneProfile(chunk: 0, workers: 0)
    var isDefault: Bool { chunk == 0 && workers == 0 }
    var isAdaptive: Bool { chunk == Self.adaptiveChunk }

    var title: String {
        if isDefault { return "Build 75 default" }
        let piece: String
        switch chunk {
        case 0: piece = "Default pieces"
        case Self.adaptiveChunk: piece = "Adaptive pieces"
        default: piece = "\(chunk / NXTuneLimits.mib) MB pieces"
        }
        let lanes = workers == 0 ? "default connections" : "\(workers) connections"
        return "\(piece), \(lanes)"
    }
}

struct NXTuneScope: Hashable, Sendable {
    let peer: String
    let route: NXTuneRoute
    let engine: NXTuneEngine
    let workload: NXTuneWorkload

    var key: String { "\(peer)|\(route.rawValue)|\(engine.direction)|\(engine.rawValue)|\(workload.rawValue)" }

    /// An opaque peer id: the PC's certificate digest, never a name or a path.
    static func validPeer(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 64 && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 }
    }
}

/// What an engine may use with one PC.
struct NXTuneLimits: Equatable, Sendable {
    static let mib = 1_048_576
    static let offeredChunks = [1, 2, 4].map { $0 * mib }
    static let offeredWorkers = [2, 4]
    /// The most a set of tuned pieces may hold in memory at once, all transfers together.
    static let budgetBytes = 64 * mib

    var engine: NXTuneEngine
    var defaultChunk: Int
    var defaultWorkers: Int
    var chunks: [Int]
    var workers: [Int]
    /// Why nothing can be changed, when nothing can.
    var fixedReason: String?

    var tunable: Bool { fixedReason == nil && !chunks.isEmpty && !workers.isEmpty }

    /// The Build 75 values of each engine, computed the same way the engines compute them.
    static func defaults(engine: NXTuneEngine, chunkSize: Int, maxStreams: Int) -> (chunk: Int, workers: Int) {
        switch engine {
        case .download:
            return (max(1_048_576, min(chunkSize, 4_194_304)), max(2, min(maxStreams, 6)))
        case .upload:
            return (max(524_288, min(chunkSize, 8_388_608)), max(1, min(maxStreams, 6)))
        }
    }

    static func of(_ engine: NXTuneEngine, capabilities caps: WebDAVCapabilities) -> NXTuneLimits {
        let base = defaults(engine: engine, chunkSize: caps.chunkSize, maxStreams: caps.maxStreams)
        var limits = NXTuneLimits(engine: engine, defaultChunk: base.chunk, defaultWorkers: base.workers,
                                  chunks: offeredChunks, workers: offeredWorkers.filter { $0 <= caps.maxStreams },
                                  fixedReason: nil)
        if !caps.isCompanion {
            limits.fixedReason = "Only NewExplorer Companion transfers can be tuned."
        } else if engine == .download && !caps.supportsRangeDownload {
            limits.fixedReason = "This PC sends each file in one piece."
        } else if engine == .upload && !caps.supportsChunkedUpload {
            limits.fixedReason = "This PC takes each file in one piece."
        } else if limits.workers.isEmpty {
            limits.fixedReason = "This PC takes one connection at a time."
        }
        return limits
    }

    /// Why `profile` can't be used for `workload`, or nil when it can.
    func refusal(_ profile: NXTuneProfile, workload: NXTuneWorkload) -> String? {
        if profile.isDefault { return nil }
        if let fixedReason { return fixedReason }
        if profile.workers != 0 && !workers.contains(profile.workers) {
            return "\(profile.workers) connections isn't a choice for this PC."
        }
        switch profile.chunk {
        case 0: break
        case NXTuneProfile.adaptiveChunk:
            if workload == .one { return "Adaptive changes the size between files, so it needs several files." }
        default:
            if !chunks.contains(profile.chunk) { return "That piece size isn't a choice for this PC." }
        }
        let peak = Self.peak(chunk: resolvedChunk(profile, adaptiveTop: chunks.max() ?? defaultChunk),
                             workers: resolvedWorkers(profile))
        if peak > Self.budgetBytes { return "These settings need more memory than transfers may use." }
        return nil
    }

    /// Build 76 review (B76-15): the most a setting can hold at once. Each connection's piece and its copy
    /// on the way out, and the next piece being read: the same count as the Companion (`Limits::peak`).
    static func peak(chunk: Int, workers: Int) -> Int {
        chunk * (2 * workers + 1)
    }

    func resolvedWorkers(_ p: NXTuneProfile) -> Int { p.workers == 0 ? defaultWorkers : p.workers }

    func resolvedChunk(_ p: NXTuneProfile, adaptiveTop: Int) -> Int {
        switch p.chunk {
        case 0: return defaultChunk
        case NXTuneProfile.adaptiveChunk: return adaptiveTop
        default: return p.chunk
        }
    }
}

// MARK: - Saved settings

/// Advanced on or off and one setting per scope, in the app's preferences. Off and empty after install.
final class NXTuneStore: @unchecked Sendable {
    static let shared = NXTuneStore()
    static let key = "nx.transferTuning.v1"

    struct Entry: Codable, Equatable, Sendable {
        var profile: NXTuneProfile
        /// "manual" or "optimized".
        var source: String
        /// The PC's build and this app's version when it was saved: a change asks for a new test.
        var peerBuild: Int?
        var appVersion: String
    }

    struct Saved: Codable, Equatable, Sendable {
        var advanced = false
        var profiles: [String: Entry] = [:]
    }

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    func saved() -> Saved {
        lock.withLock {
            guard let data = defaults.data(forKey: Self.key),
                  let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return Saved() }
            return saved
        }
    }

    /// Writes the change as one value, so a setting is never half saved. A change that throws writes nothing.
    @discardableResult
    private func update(_ change: (inout Saved) throws -> Void) rethrows -> Saved {
        try lock.withLock {
            var saved = (defaults.data(forKey: Self.key)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
            try change(&saved)
            if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: Self.key) }
            return saved
        }
    }

    /// B76-14 (Amine's decision): Advanced off makes every copy use the Build 75 values and keeps the saved
    /// settings, which come back when Advanced is turned on again. Only Restore Build 75 defaults removes them.
    func setAdvanced(_ on: Bool) {
        update { $0.advanced = on }
    }

    /// B76-06 (iPhone): applies a recommendation in one write: the setting in use for `scope` must still be
    /// `baseline` (what the test compared against), then the profile is saved and Advanced turned on
    /// together. A refusal changes nothing.
    func applyAndEnable(_ profile: NXTuneProfile, baseline: NXTuneProfile, scope: NXTuneScope, limits: NXTuneLimits,
                        source: String, peerBuild: Int?) throws {
        guard NXTuneScope.validPeer(scope.peer) else { throw ExplorerError("This PC has no id to keep settings for.") }
        if let why = limits.refusal(profile, workload: scope.workload) { throw ExplorerError(why) }
        try update { s in
            guard Self.pick(s, scope, limits: limits, peerBuild: peerBuild).profile == baseline else {
                throw ExplorerError("The settings changed since the test. Run Auto optimize again.")
            }
            if profile.isDefault {
                s.profiles.removeValue(forKey: scope.key)
            } else {
                s.profiles[scope.key] = Entry(profile: profile, source: source == "optimized" ? "optimized" : "manual",
                                              peerBuild: peerBuild, appVersion: Self.appVersion)
            }
            s.advanced = true
        }
    }

    /// Saves `profile` for `scope` after checking it. The default profile removes the scope's setting.
    func apply(_ profile: NXTuneProfile, scope: NXTuneScope, limits: NXTuneLimits, source: String, peerBuild: Int?) throws {
        guard NXTuneScope.validPeer(scope.peer) else { throw ExplorerError("This PC has no id to keep settings for.") }
        if let why = limits.refusal(profile, workload: scope.workload) { throw ExplorerError(why) }
        update { s in
            if profile.isDefault {
                s.profiles.removeValue(forKey: scope.key)
            } else {
                s.profiles[scope.key] = Entry(profile: profile, source: source == "optimized" ? "optimized" : "manual",
                                              peerBuild: peerBuild, appVersion: Self.appVersion)
            }
        }
    }

    func reset(_ scope: NXTuneScope) {
        update { $0.profiles.removeValue(forKey: scope.key) }
    }

    /// Restore Build 75 defaults: Advanced off and every setting removed. Needs no connection.
    func restoreDefaults() {
        update { $0 = Saved() }
    }

    /// The setting a job in `scope` starts with, and why it fell back to the default when it did.
    func lookup(_ scope: NXTuneScope, limits: NXTuneLimits, peerBuild: Int?) -> (profile: NXTuneProfile, source: String, fellBack: String?) {
        Self.pick(saved(), scope, limits: limits, peerBuild: peerBuild)
    }

    static func pick(_ saved: Saved, _ scope: NXTuneScope, limits: NXTuneLimits, peerBuild: Int?) -> (profile: NXTuneProfile, source: String, fellBack: String?) {
        guard saved.advanced, let entry = saved.profiles[scope.key] else { return (.standard, "default", nil) }
        if entry.peerBuild != peerBuild || entry.appVersion != appVersion {
            return (.standard, "default", "Saved for another version. Test again to use it.")
        }
        if let why = limits.refusal(entry.profile, workload: scope.workload) {
            return (.standard, "default", why)
        }
        return (entry.profile, entry.source, nil)
    }
}

// MARK: - One memory budget for tuned pieces

/// Counts the bytes held in memory by pieces in flight. Build 75 values are counted and never wait;
/// tuned values wait for room, so a tuned job never adds to what the defaults already use.
final class NXByteBudget: @unchecked Sendable {
    static let shared = NXByteBudget(cap: NXTuneLimits.budgetBytes)

    private let lock = NSLock()
    let cap: Int
    private var used = 0
    private var high = 0
    private var waits = 0

    init(cap: Int) { self.cap = cap }

    func charge(_ bytes: Int) {
        lock.withLock {
            used += bytes
            high = max(high, used)
        }
    }

    /// Waits until `bytes` fits (or nothing else is held). True when it had to wait.
    func acquire(_ bytes: Int) async throws -> Bool {
        var waited = false
        while true {
            let ok: Bool = lock.withLock {
                guard used == 0 || used + bytes <= cap else { return false }
                used += bytes
                high = max(high, used)
                return true
            }
            if ok { return waited }
            if !waited { lock.withLock { waits += 1 } }
            waited = true
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func release(_ bytes: Int) {
        lock.withLock { used = max(0, used - bytes) }
    }

    var stats: (used: Int, high: Int, waits: Int) { lock.withLock { (used, high, waits) } }
}

// MARK: - Adaptive piece size

/// Changes the piece size only between files: slow to go up (three good files in a row), quick to come
/// down (one file with trouble or a wait for memory, or a file 25% slower than the recent average), with
/// a pause of two files after each change. The same rules as the PC's.
struct NXAdaptive: Sendable {
    static let upAfter = 3
    static let cooldownFiles = 2
    static let slower = 0.75

    private(set) var sizes: [Int]
    private var at: Int
    private var recent: Double?
    private var good = 0
    private var cooldown = 0
    private(set) var changes = 0

    /// B76-08: the size an adaptive job starts at, the middle of the offered sizes (2 MiB of 1, 2 and
    /// 4 MiB), so it can go up as well as down.
    static func start(for sizes: [Int]) -> Int {
        let s = Array(Set(sizes)).sorted()
        return s.isEmpty ? 0 : s[(s.count - 1) / 2]
    }

    init(sizes: [Int], start: Int) {
        var s = Array(Set(sizes)).sorted()
        if s.isEmpty { s = [max(start, 1)] }
        self.sizes = s
        self.at = s.lastIndex(where: { $0 <= start }) ?? 0
    }

    var current: Int { sizes[at] }

    /// Only a file of at least two pieces says anything about the piece size.
    func eligible(_ bytes: Int64) -> Bool { bytes >= Int64(2 * current) }

    mutating func observe(bytes: Int64, seconds: Double, trouble: Bool, pressure: Bool) -> Int? {
        if trouble || pressure {
            recent = nil
            good = 0
            cooldown = Self.cooldownFiles
            return step(-1)
        }
        guard eligible(bytes), seconds > 0 else { return nil }
        let rate = Double(bytes) / seconds
        guard let last = recent else {
            recent = rate
            return nil
        }
        recent = last * 0.7 + rate * 0.3
        if cooldown > 0 {
            cooldown -= 1
            return nil
        }
        if rate < last * Self.slower {
            good = 0
            cooldown = Self.cooldownFiles
            recent = nil
            return step(-1)
        }
        good += 1
        if good >= Self.upAfter {
            good = 0
            cooldown = Self.cooldownFiles
            recent = nil
            return step(1)
        }
        return nil
    }

    private mutating func step(_ by: Int) -> Int? {
        let to = min(max(at + by, 0), sizes.count - 1)
        guard to != at else { return nil }
        at = to
        changes += 1
        return current
    }
}

// MARK: - Plans for one file

/// The values one file is sent with. Reference type: the engine's piece tasks report memory waits on it.
final class NXTunePlan: @unchecked Sendable {
    let chunk: Int
    let workers: Int
    /// Tuned: pieces wait for room in the shared budget. Build 75 values are only counted.
    let budgeted: Bool
    let source: String
    private let job: NXTuneJob?
    private let engine: NXTuneEngine
    private let lock = NSLock()
    private var pressure = false

    init(chunk: Int, workers: Int, budgeted: Bool, source: String, job: NXTuneJob?, engine: NXTuneEngine) {
        self.chunk = chunk
        self.workers = workers
        self.budgeted = budgeted
        self.source = source
        self.job = job
        self.engine = engine
    }

    /// Build 83 (NX083-01): a size chosen in Advanced or by a speed test stays as it is, also over Wi-Fi.
    var hasFixedSize: Bool { source != "default" || job?.trial != nil }

    /// Holds `bytes` of memory for one piece; give the result to `release` when the piece is done.
    func hold(_ bytes: Int) async throws -> Int {
        if budgeted {
            if try await NXByteBudget.shared.acquire(bytes) { lock.withLock { pressure = true } }
        } else {
            NXByteBudget.shared.charge(bytes)
        }
        // B76-13: the job's own memory peak, for `mem_peak` in the timing record.
        if let peak = job?.held(bytes) { NXRunFacts.shared.memory(peak: peak) }
        return bytes
    }

    func release(_ bytes: Int) {
        NXByteBudget.shared.release(bytes)
        job?.released(bytes)
    }

    /// After a file arrived whole: feeds Adaptive and the job's facts.
    func finished(bytes: Int64, seconds: Double, trouble: Bool) {
        let waited = lock.withLock { pressure }
        job?.fileDone(engine: engine, bytes: bytes, seconds: seconds, trouble: trouble, pressure: waited)
    }
}

/// One job's tuning: its scope parts and, once its first file of an engine starts, the setting it keeps.
final class NXTuneJob: @unchecked Sendable {
    let peer: String?
    let route: NXTuneRoute
    let workload: NXTuneWorkload
    let peerBuild: Int?
    /// A test's trial: this setting, whatever Advanced says.
    let trial: NXTuneProfile?

    private let lock = NSLock()
    private var fixed: [NXTuneEngine: (profile: NXTuneProfile, source: String)] = [:]
    private var adaptive: [NXTuneEngine: NXAdaptive] = [:]
    private(set) var pressureFiles = 0
    private(set) var troubleFiles = 0
    private var holding = 0
    private(set) var memoryPeak = 0

    /// B76-13: `bytes` more are held by this job's pieces; returns the job's peak so far.
    func held(_ bytes: Int) -> Int {
        lock.withLock {
            holding += bytes
            memoryPeak = max(memoryPeak, holding)
            return memoryPeak
        }
    }

    func released(_ bytes: Int) {
        lock.withLock { holding = max(holding - bytes, 0) }
    }

    init(peer: String?, route: NXTuneRoute, workload: NXTuneWorkload, peerBuild: Int?, trial: NXTuneProfile?) {
        self.peer = peer
        self.route = route
        self.workload = workload
        self.peerBuild = peerBuild
        self.trial = trial
    }

    var adaptiveChanges: Int { lock.withLock { adaptive.values.reduce(0) { $0 + $1.changes } } }
    /// Build 80 (NX080-06 a): the files that waited for memory, read while the job runs.
    var pressureCount: Int { lock.withLock { pressureFiles } }

    func plan(_ engine: NXTuneEngine, limits: NXTuneLimits) -> NXTunePlan {
        let chosen: (profile: NXTuneProfile, source: String) = lock.withLock {
            if let kept = fixed[engine] { return kept }
            var pick: (NXTuneProfile, String) = (.standard, "default")
            if let trial {
                if limits.refusal(trial, workload: workload) == nil { pick = (trial, "trial") }
            } else if let peer {
                let found = NXTuneStore.shared.lookup(NXTuneScope(peer: peer, route: route, engine: engine, workload: workload),
                                                      limits: limits, peerBuild: peerBuild)
                pick = (found.profile, found.source)
            }
            fixed[engine] = pick
            return pick
        }
        let profile = chosen.profile
        guard !profile.isDefault else {
            return NXTunePlan(chunk: limits.defaultChunk, workers: limits.defaultWorkers, budgeted: false,
                              source: "default", job: self, engine: engine)
        }
        let chunk: Int
        if profile.isAdaptive {
            chunk = lock.withLock {
                if adaptive[engine] == nil {
                    adaptive[engine] = NXAdaptive(sizes: limits.chunks, start: NXAdaptive.start(for: limits.chunks))
                }
                return adaptive[engine]!.current
            }
        } else {
            chunk = limits.resolvedChunk(profile, adaptiveTop: limits.defaultChunk)
        }
        let plan = NXTunePlan(chunk: chunk, workers: limits.resolvedWorkers(profile), budgeted: true,
                              source: chosen.source, job: self, engine: engine)
        // B76-13: the source ("manual", "optimized", "trial") is kept; adaptive is recorded beside it, with
        // the setting asked for and the one used.
        NXRunFacts.shared.profile(chosen.source)
        NXRunFacts.shared.requested(chunk: profile.isAdaptive ? 0 : (profile.chunk == 0 ? limits.defaultChunk : profile.chunk),
                                    workers: limits.resolvedWorkers(profile), adaptive: profile.isAdaptive,
                                    trial: chosen.source == "trial")
        return plan
    }

    func fileDone(engine: NXTuneEngine, bytes: Int64, seconds: Double, trouble: Bool, pressure: Bool) {
        lock.withLock {
            if pressure { pressureFiles += 1 }
            if trouble { troubleFiles += 1 }
            if adaptive[engine] != nil {
                _ = adaptive[engine]!.observe(bytes: bytes, seconds: seconds, trouble: trouble, pressure: pressure)
            }
        }
    }
}

/// The jobs running now, by operation id (`NXDiagnostics.operation`).
enum NXTuning {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var jobs: [String: NXTuneJob] = [:]

    static func begin(_ id: String, job: NXTuneJob) {
        guard NXDiagnostics.validID(id) else { return }
        lock.withLock {
            if jobs.count > 32 { jobs.removeAll() }
            jobs[id] = job
        }
    }

    @discardableResult
    static func end(_ id: String) -> NXTuneJob? {
        lock.withLock { jobs.removeValue(forKey: id) }
    }

    static func job(_ id: String) -> NXTuneJob? {
        lock.withLock { jobs[id] }
    }

    /// The values one file of `engine` is sent with. Without a job (a preview, a single read) or with the
    /// Build 75 setting, exactly what the engine computed: `defaultChunk` and `defaultWorkers`.
    static func plan(_ engine: NXTuneEngine, defaultChunk: Int, defaultWorkers: Int, maxStreams: Int,
                     id: String = NXDiagnostics.operation) -> NXTunePlan {
        guard let job = job(id) else {
            return NXTunePlan(chunk: defaultChunk, workers: defaultWorkers, budgeted: false, source: "default",
                              job: nil, engine: engine)
        }
        let limits = NXTuneLimits(engine: engine, defaultChunk: defaultChunk, defaultWorkers: defaultWorkers,
                                  chunks: NXTuneLimits.offeredChunks,
                                  workers: NXTuneLimits.offeredWorkers.filter { $0 <= maxStreams }, fixedReason: nil)
        return job.plan(engine, limits: limits)
    }

    /// The scope parts of a transfer between this iPhone and a Companion PC.
    static func job(session: WebDAVSession, link: CompanionLink?, items: [Entry], trial: NXTuneProfile? = nil) -> NXTuneJob? {
        let caps = session.capabilities
        guard caps.isCompanion else { return nil }
        let route: NXTuneRoute = (link ?? session.activeLink) == .usb ? .usb : .wifi
        let workload = NXTuneWorkload.of(items)
        return NXTuneJob(peer: caps.peerID.flatMap { NXTuneScope.validPeer($0) ? $0 : nil }, route: route, workload: workload,
                         peerBuild: peerBuild(caps), trial: trial)
    }

    static func peerBuild(_ caps: WebDAVCapabilities) -> Int? {
        guard let version = caps.companionVersion, let last = version.split(separator: ".").last, last.count <= 6 else { return nil }
        return Int(last)
    }
}
