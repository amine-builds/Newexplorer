import Darwin
import os
import CryptoKit
import Foundation
import Security

// Build 76 (NX076-04, 06): safe tests of the copy engines and the optimizer of the Testing screen.
//
// Every test copies random, incompressible test files that this app makes, into a hidden folder the app
// owns (Library/Caches/NXBench on the iPhone, a test folder the Companion owns on the PC), and checks
// every copied file against its manifest: the same paths, lengths and SHA-256, and nothing else. A test
// never touches the user's folders, never replaces or moves anything and never follows a link.

enum NXBench {
    static let kib: Int64 = 1 << 10
    static let mib: Int64 = 1 << 20
    static let gib: Int64 = 1 << 30
    /// Kept free on the iPhone besides a test's own bytes.
    static let keepFree: Int64 = 1 << 30
    /// The most one test session may hold.
    static let maxSessionBytes: Int64 = 4 * gib + 256 * mib
    static let maxSessions = 2
    static let idle: TimeInterval = 30 * 60

    /// Library/Caches/NXBench: not in Files, not backed up, removed at each start of the app.
    static var base: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NXBench", isDirectory: true)
    }

    /// At start: whatever a test left behind (a crash, a forced quit) is removed.
    static func sweepAtStart() {
        try? FileManager.default.removeItem(at: base)
    }

    static func newID() -> String { NXDiagnostics.newID() }

    static func validID(_ s: String) -> Bool {
        s.utf8.count == 32 && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    static func freeSpace(_ url: URL) -> Int64? {
        let probe = FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
        guard let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return free
    }

    static func roomFor(_ bytes: Int64) -> Bool {
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        guard let free = freeSpace(base) else { return false }
        return fits(bytes, free: free)
    }

    /// B76-12: `bytes` plus the space kept free fits in `free`, with no Int64 overflow for any value a
    /// request can carry (a negative or huge Content-Length is refused, never wrapped).
    static func fits(_ bytes: Int64, free: Int64) -> Bool {
        guard bytes >= 0 else { return false }
        let (need, overflow) = bytes.addingReportingOverflow(keepFree)
        return !overflow && free >= need
    }

    static func bytesText(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
}

/// One kind of test payload, the same list as the PC's.
struct NXBenchSpec: Equatable, Identifiable, Sendable {
    enum Stage: String, Sendable { case screen, confirm, full }
    let id: String
    let title: String
    let stage: Stage
    let files: Int
    let each: Int64
    let folders: Int

    var total: Int64 { Int64(files) * each }
    var workload: NXTuneWorkload { files > 1 ? .batch : .one }

    /// Relative paths and lengths, in order.
    var layout: [(path: String, len: Int64)] {
        (0..<files).map { i in
            let name = String(format: "f%04d.bin", i)
            return (folders == 0 ? name : String(format: "d%02d/", i % folders) + name, each)
        }
    }

    var folderNames: [String] { folders == 0 ? [] : (0..<min(folders, files)).map { String(format: "d%02d", $0) } }

    static let all: [NXBenchSpec] = [
        NXBenchSpec(id: "screen_one", title: "Quick · one 128 MB file", stage: .screen, files: 1, each: 128 * NXBench.mib, folders: 0),
        NXBenchSpec(id: "screen_batch", title: "Quick · 16 files of 16 MB", stage: .screen, files: 16, each: 16 * NXBench.mib, folders: 2),
        NXBenchSpec(id: "confirm_one", title: "Confirm · one 512 MB file", stage: .confirm, files: 1, each: 512 * NXBench.mib, folders: 0),
        NXBenchSpec(id: "confirm_batch", title: "Confirm · 32 files of 16 MB", stage: .confirm, files: 32, each: 16 * NXBench.mib, folders: 4),
        NXBenchSpec(id: "capacity_batch", title: "Capacity · 8 files of 64 MiB", stage: .full, files: 8, each: 64 * NXBench.mib, folders: 2),
        NXBenchSpec(id: "full_one", title: "Full · one 4 GB file", stage: .full, files: 1, each: 4 * NXBench.gib, folders: 0),
        NXBenchSpec(id: "full_small", title: "Full · 500 files of 128 KB in 10 folders", stage: .full, files: 500, each: 128 * NXBench.kib, folders: 10),
        // Build 80 (NX080-06 c): Auto optimize's own sizes, never offered for single tests. The speed check, then the
        // quick and confirmation runs for a link from 2 to below 10 MB/s. The same list as the PC's.
        NXBenchSpec(id: "speed_check", title: "Speed check · one 16 MB file", stage: .screen, files: 1, each: 16 * NXBench.mib, folders: 0),
        NXBenchSpec(id: "small_one", title: "Quick, slow link · one 32 MB file", stage: .screen, files: 1, each: 32 * NXBench.mib, folders: 0),
        NXBenchSpec(id: "small_batch", title: "Quick, slow link · 8 files of 4 MB", stage: .screen, files: 8, each: 4 * NXBench.mib, folders: 2),
        NXBenchSpec(id: "small_confirm_one", title: "Confirm, slow link · one 64 MB file", stage: .confirm, files: 1, each: 64 * NXBench.mib, folders: 0),
        NXBenchSpec(id: "small_confirm_batch", title: "Confirm, slow link · 16 files of 4 MB", stage: .confirm, files: 16, each: 4 * NXBench.mib, folders: 2),
    ]

    static func named(_ id: String) -> NXBenchSpec? { all.first { $0.id == id } }

    /// Build 80 (NX080-06 c): the workloads only Auto optimize uses; the single-test picker doesn't offer them.
    var optimizeOnly: Bool { id == "speed_check" || id.hasPrefix("small_") }

    /// The specs the single-test picker offers.
    static var offered: [NXBenchSpec] { all.filter { !$0.optimizeOnly } }

    /// Build 80 (NX080-06 c): the quick and confirmation workloads for one file or a batch, in the measured sizes.
    static func optimizeSpecs(_ workload: NXTuneWorkload, _ sizes: NXOptimize.Sizes) -> (quick: NXBenchSpec, confirm: NXBenchSpec) {
        switch (workload, sizes) {
        case (.one, .normal): return (named("screen_one")!, named("confirm_one")!)
        case (.batch, .normal): return (named("screen_batch")!, named("confirm_batch")!)
        case (.one, .small): return (named("small_one")!, named("small_confirm_one")!)
        case (.batch, .small): return (named("small_batch")!, named("small_confirm_batch")!)
        }
    }

    static func confirm(for screen: NXBenchSpec) -> NXBenchSpec {
        named(screen.workload == .one ? "confirm_one" : "confirm_batch")!
    }
}

// MARK: - Manifests

struct NXBenchEntry: Codable, Equatable, Comparable, Sendable {
    var path: String
    var len: Int64
    var sha256: String

    static func < (a: NXBenchEntry, b: NXBenchEntry) -> Bool { a.path < b.path }

    var json: [String: Any] { ["path": path, "len": len, "sha256": sha256] }

    init(path: String, len: Int64, sha256: String) {
        self.path = path
        self.len = len
        self.sha256 = sha256
    }

    init?(json v: [String: Any]) {
        guard let path = v["path"] as? String, Self.validRel(path),
              let len = (v["len"] as? NSNumber)?.int64Value, len >= 0,
              let sha = (v["sha256"] as? String)?.lowercased(), sha.utf8.count == 64,
              sha.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else { return nil }
        self.init(path: path, len: len, sha256: sha)
    }

    /// 1 to 4 parts of `[a-z0-9._-]`, none starting with a dot: the only names a test makes.
    static func validRel(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !path.isEmpty && parts.count <= 4 && parts.allSatisfy { p in
            !p.isEmpty && p.utf8.count <= 64 && !p.hasPrefix(".")
                && p.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 46 || $0 == 95 || $0 == 45 }
        }
    }

    /// A list read from JSON; nil when any entry is invalid or repeated.
    static func list(_ any: Any?) -> [NXBenchEntry]? {
        guard let rows = any as? [Any] else { return nil }
        var out: [NXBenchEntry] = []
        for row in rows {
            guard let dict = row as? [String: Any], let e = NXBenchEntry(json: dict) else { return nil }
            out.append(e)
        }
        out.sort()
        for i in out.indices.dropFirst() where out[i].path == out[i - 1].path { return nil }
        return out
    }
}

struct NXBenchVerdict: Equatable, Sendable {
    var files = 0
    var bytes: Int64 = 0
    var missing = 0
    var extra = 0
    var changed = 0
    var ok: Bool { missing == 0 && extra == 0 && changed == 0 }

    /// Exactly the expected files, each with its length and digest; anything else counts against it.
    static func verify(expected: [NXBenchEntry], got: [NXBenchEntry], stagingLeft: Int) -> NXBenchVerdict {
        let want = Dictionary(expected.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var v = NXBenchVerdict(extra: stagingLeft)
        var seen = Set<String>()
        for g in got {
            guard seen.insert(g.path).inserted else { v.extra += 1; continue }
            switch want[g.path] {
            case nil: v.extra += 1
            case let e? where e.len != g.len || e.sha256 != g.sha256: v.changed += 1
            default:
                v.files += 1
                v.bytes += g.len
            }
        }
        v.missing = expected.filter { !seen.contains($0.path) }.count
        return v
    }
}

enum NXBenchFiles {
    /// Reads every file under `dir`: relative paths, lengths and SHA-256. A link or anything that isn't a
    /// file or folder is an error and never followed. Names starting with a dot (staging left behind) and
    /// names a test can't make are counted apart, as extras.
    static func scan(_ dir: URL, stop: () -> Bool = { false }) throws -> (files: [NXBenchEntry], other: Int) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        var out: [NXBenchEntry] = []
        var other = 0
        var todo: [(URL, String, Int)] = [(dir, "", 0)]
        while let (folder, rel, depth) = todo.popLast() {
            for child in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: []) {
                if stop() { throw CancellationError() }
                let name = child.lastPathComponent
                let v = try child.resourceValues(forKeys: Set(keys))
                if v.isSymbolicLink == true { throw ExplorerError("A test folder holds a link.") }
                let path = rel.isEmpty ? name : rel + "/" + name
                if name.hasPrefix(".") || !NXBenchEntry.validRel(path) { other += 1; continue }
                if v.isDirectory == true {
                    guard depth < 3 else { other += 1; continue }
                    todo.append((child, path, depth + 1))
                } else if v.isRegularFile == true {
                    out.append(NXBenchEntry(path: path, len: Int64(v.fileSize ?? 0), sha256: try digest(child, stop: stop)))
                } else {
                    throw ExplorerError("A test folder holds something that isn't a file.")
                }
            }
        }
        return (out.sorted(), other)
    }

    static func digest(_ url: URL, stop: () -> Bool = { false }) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            if stop() { throw CancellationError() }
            let chunk = try autoreleasepool { try handle.read(upToCount: 1 << 20) ?? Data() }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Writes `spec`'s files of random bytes under `dir` and returns their manifest.
    static func generate(_ spec: NXBenchSpec, in dir: URL, stop: () -> Bool) throws -> [NXBenchEntry] {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in spec.folderNames { try fm.createDirectory(at: dir.appendingPathComponent(f), withIntermediateDirectories: false) }
        var out: [NXBenchEntry] = []
        var block = Data(count: 1 << 20)
        for (path, len) in spec.layout {
            let url = dir.appendingPathComponent(path)
            guard fm.createFile(atPath: url.path, contents: nil) else { throw ExplorerError("A test file couldn't be made.") }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            var left = len
            while left > 0 {
                if stop() { throw CancellationError() }
                let n = Int(min(left, Int64(block.count)))
                // B76-02: the closure's type is written out, so Swift picks the raw-buffer overload.
                let status = block.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Int32 in
                    SecRandomCopyBytes(kSecRandomDefault, n, raw.baseAddress!)
                }
                guard status == errSecSuccess else { throw ExplorerError("Random test data couldn't be made.") }
                let piece = block.prefix(n)
                hasher.update(data: piece)
                try handle.write(contentsOf: piece)
                left -= Int64(n)
            }
            try handle.synchronize()
            out.append(NXBenchEntry(path: path, len: len, sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined()))
        }
        return out.sorted()
    }
}

// MARK: - Tests the PC starts over the cable

/// The hidden test folders the PC's Testing tab copies into (`/_nx_usb/bench/*`). Each session has a
/// byte limit set when it opens, at most two are open, and one left idle for 30 minutes is removed.
final class NXUSBBench: @unchecked Sendable {
    static let shared = NXUSBBench()
    static let rootPrefix = "nx_bench_"

    private struct Session {
        var dir: URL
        var limit: Int64
        var used: Int64 = 0
        var touched = Date()
        var trials = 0
    }

    private let lock = NSLock()
    private var sessions: [String: Session] = [:]

    /// The session a share id like `nx_bench_<id>` names, or nil.
    static func session(ofRoot rootID: String) -> String? {
        guard rootID.hasPrefix(rootPrefix) else { return nil }
        let id = String(rootID.dropFirst(rootPrefix.count))
        return NXBench.validID(id) ? id : nil
    }

    private func sweepLocked() {
        let now = Date()
        for (id, s) in sessions where now.timeIntervalSince(s.touched) > NXBench.idle {
            try? FileManager.default.removeItem(at: s.dir)
            sessions.removeValue(forKey: id)
        }
    }

    func open(bytes: Int64) throws -> String {
        try lock.withLock {
            sweepLocked()
            guard sessions.count < NXBench.maxSessions else { throw ExplorerError("Another test is still open.") }
            guard bytes > 0, bytes <= NXBench.maxSessionBytes else { throw ExplorerError("That test is too large.") }
            guard NXBench.roomFor(bytes) else { throw ExplorerError("The iPhone doesn't have room for this test.") }
            let id = NXBench.newID()
            let dir = NXBench.base.appendingPathComponent("pc-" + id, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            sessions[id] = Session(dir: dir, limit: bytes)
            return id
        }
    }

    /// The folder a share id names while its session is open.
    func root(_ id: String) -> URL? {
        lock.withLock {
            sweepLocked()
            guard var s = sessions[id] else { return nil }
            s.touched = Date()
            sessions[id] = s
            return s.dir
        }
    }

    /// `bytes` still fits in a session of `limit` that has `used` already; safe for any Int64.
    static func withinLimit(_ bytes: Int64, used: Int64, limit: Int64) -> Bool {
        bytes >= 0 && bytes <= NXBench.maxSessionBytes && used >= 0 && used <= limit && bytes <= limit - used
    }

    /// Counts `bytes` against the session's limit and the iPhone's free space; false when they don't fit.
    func reserve(_ id: String, bytes: Int64) -> Bool {
        lock.withLock {
            // B76-12: compared as `limit - used` so a huge `bytes` can't overflow `used + bytes`.
            guard var s = sessions[id], NXUSBBench.withinLimit(bytes, used: s.used, limit: s.limit),
                  NXBench.roomFor(bytes) else { return false }
            s.used += bytes
            s.touched = Date()
            sessions[id] = s
            return true
        }
    }

    /// A new empty trial folder `/tN`.
    func trial(_ id: String) throws -> (folder: String, url: URL) {
        try lock.withLock {
            guard var s = sessions[id] else { throw ExplorerError("This test isn't open on the iPhone.") }
            s.trials += 1
            s.touched = Date()
            sessions[id] = s
            let name = "t\(s.trials)"
            let url = s.dir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return ("/" + name, url)
        }
    }

    static func validFolder(_ folder: String) -> Bool {
        folder.count > 2 && folder.count <= 16 && folder.hasPrefix("/t") && folder.dropFirst(2).allSatisfy { $0.isASCII && $0.isNumber }
    }

    func trialURL(_ id: String, folder: String) -> URL? {
        guard Self.validFolder(folder), let dir = root(id) else { return nil }
        return dir.appendingPathComponent(String(folder.dropFirst()), isDirectory: true)
    }

    /// Removes a trial's folder; its bytes no longer count.
    func removeTrial(_ id: String, folder: String) -> Bool {
        guard let url = trialURL(id, folder: folder) else { return false }
        try? FileManager.default.removeItem(at: url)
        lock.withLock {
            if var s = sessions[id] {
                s.used = 0
                sessions[id] = s
            }
        }
        return true
    }

    func close(_ id: String) {
        lock.withLock {
            if let s = sessions.removeValue(forKey: id) { try? FileManager.default.removeItem(at: s.dir) }
        }
    }
}

// MARK: - The optimizer (the same rules as the PC's)

enum NXOptimize {
    static let minGain = 0.05
    static let pairs = 3
    static let maxPairs = 5
    static let finalists = 2
    /// B76-09: left-out runs of a finalist's own setting after which it is unstable and not recommended.
    static let unstableAfter = 2
    /// Left-out confirmation runs, of either side, after which a finalist is judged on the pairs it has.
    static let maxMisses = maxPairs

    static let unstable = "Unstable: runs of this setting had to be left out, so it isn't recommended."
    static let neverAdapted = "Adaptive never changed the piece size in these runs, so it isn't recommended."
    static let noTime = "No time was measured for this run."

    // Build 80 (NX080-06): a search ends as soon as it can't succeed, and its runs fit the measured speed. The PC
    // (optimize.rs) decides the same way with the same words; a test there compares them.

    /// The current setting was left out twice in the quick runs (or in the speed check): nothing can be compared.
    static let currentNoGood = "The current setting had no good run in two tries, so nothing could be compared. Your settings are unchanged."
    /// Below this (bytes per second) the search ends at once; below `smallBelow` it uses small sizes. MB is 1,000,000 bytes.
    static let tooSlowBelow: Double = 2000000
    static let smallBelow: Double = 10000000
    /// Each run's own start and end, on top of its bytes, in the time left.
    static let secondsPerRun: Double = 2

    static func tooSlow(_ bytesPerSec: Double) -> String {
        "This connection is too slow for the test (" + String(format: "%.1f", bytesPerSec / 1_000_000)
            + " MB/s), and these settings can't make it faster. Use the USB cable or better Wi-Fi."
    }

    /// The sizes of the quick and confirmation runs: today's, or the small ones from 2 to below 10 MB/s.
    enum Sizes: String, Sendable { case normal, small }

    /// What the measured speed means: nil is too slow for the test.
    static func sizes(for bytesPerSec: Double) -> Sizes? {
        if bytesPerSec < tooSlowBelow { return nil }
        return bytesPerSec < smallBelow ? .small : .normal
    }

    /// Whole minutes left, rounded up: the runs still possible at the measured speed plus 2 s each, corrected by how
    /// long the runs so far really took against what was expected for them.
    static func minutesLeft(speed: Double, quickBytes: Int64, confirmBytes: Int64, left: (quick: Int, confirm: Int),
                            realSecs: Double, expectedSecs: Double) -> Int {
        guard speed > 0, left.quick + left.confirm > 0 else { return 0 }
        let bytes = Double(quickBytes) * Double(left.quick) + Double(confirmBytes) * Double(left.confirm)
        let secs = bytes / speed + secondsPerRun * Double(left.quick + left.confirm)
        let factor = realSecs > 0 && expectedSecs > 0 ? realSecs / expectedSecs : 1
        return max(Int((secs * factor / 60).rounded(.up)), 0)
    }

    /// The time one run of `bytes` is expected to take at the measured speed.
    static func expectedSecs(speed: Double, bytes: Int64) -> Double {
        speed <= 0 ? 0 : Double(bytes) / speed + secondsPerRun
    }

    /// The piece size and connections of a setting, as the status line says them: "2 MB × 4", "adaptive × 4".
    static func settingWords(_ limits: NXTuneLimits, _ p: NXTuneProfile) -> String {
        let workers = limits.resolvedWorkers(p)
        if p.isAdaptive { return "adaptive × \(workers)" }
        let piece = limits.resolvedChunk(p, adaptiveTop: limits.defaultChunk)
        let mib = NXTuneLimits.mib
        let size = piece >= mib && piece % mib == 0 ? "\(piece / mib) MB" : "\(piece / 1024) KB"
        return "\(size) × \(workers)"
    }

    /// "Run 3 of up to 15 · quick · 2 MB × 4 · about 6 min left". The speed check is no run.
    static func statusLine(_ step: Step, run: Int, upTo: Int, setting: String, minutes: Int?) -> String {
        let left = (minutes ?? 0) > 0 ? " · about \(minutes!) min left" : ""
        if step.measure { return "Measuring the speed · 16 MB · " + setting + left }
        return "Run \(run) of up to \(upTo)" + (step.confirm ? " · confirming" : " · quick") + " · " + setting + left
    }

    /// What a setting really does with this workload: the piece size each file is sent in ("whole" when
    /// every file fits in one piece) and the connections it really uses.
    static func effective(_ limits: NXTuneLimits, _ p: NXTuneProfile, largest: Int64) -> String {
        let workers = Int64(limits.resolvedWorkers(p))
        if p.isAdaptive { return "adaptive/\(workers)" }
        let piece = Int64(max(limits.resolvedChunk(p, adaptiveTop: limits.defaultChunk), 1))
        let pieces = max((largest + piece - 1) / piece, 1)
        return (pieces == 1 ? "whole" : String(piece)) + "/\(min(workers, pieces))"
    }

    /// Every distinct setting to screen, the current one first, then the default.
    static func candidates(_ limits: NXTuneLimits, current: NXTuneProfile, largest: Int64, files: Int) -> [NXTuneProfile] {
        var all = [current, .standard]
        for c in limits.chunks { for w in limits.workers { all.append(NXTuneProfile(chunk: c, workers: w)) } }
        if files > 1 { for w in limits.workers { all.append(NXTuneProfile(chunk: NXTuneProfile.adaptiveChunk, workers: w)) } }
        var seen = Set<String>()
        return all.filter { seen.insert(effective(limits, $0, largest: largest)).inserted }
    }

    /// The fewest and most runs an optimization can take (B76-09: a true upper bound, the same as the PC's).
    static func budget(_ candidates: Int) -> (min: Int, max: Int) {
        let finals = min(finalists, max(candidates - 1, 0))
        return (candidates, candidates * 2 + finals * (2 * maxPairs + 2 * maxMisses))
    }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    static func relativeMAD(_ v: [Double]) -> Double {
        let m = median(v)
        guard m > 0 else { return 0 }
        return median(v.map { abs($0 - m) }) / m
    }

    struct Verdict: Equatable, Sendable {
        var pairs: Int
        var medianGain: Double
        var noise: Double
        var faster: Int
        var recommend: Bool
        /// Why a setting was refused whatever its speed (unstable, or Adaptive that never adapted).
        var why: String? = nil
        var close: Bool { !recommend && medianGain > NXOptimize.minGain }

        func refused(_ reason: String) -> Verdict {
            var v = self
            v.recommend = false
            v.why = reason
            return v
        }
    }

    /// Pairs of (current score, candidate score).
    static func judge(_ pairs: [(Double, Double)]) -> Verdict {
        let gains = pairs.map { $0.1 / $0.0 - 1 }
        let noise = max(relativeMAD(pairs.map(\.0)), relativeMAD(pairs.map(\.1)))
        let gain = median(gains)
        let faster = pairs.filter { $0.1 > $0.0 }.count
        return Verdict(pairs: pairs.count, medianGain: gain, noise: noise, faster: faster,
                       recommend: pairs.count >= Self.pairs && gain > max(minGain, noise) && faster * 2 > pairs.count)
    }

    enum Outcome: Equatable, Sendable {
        /// `adapted`: an adaptive piece size changed at least once in this run (B76-08).
        case done(bytes: Int64, secs: Double, adapted: Bool = false)
        case excluded(String)
        case integrityFailed
        /// Build 79 (NX079-08): the other side refused the test itself (its folder, a file, the final name), with why.
        case refused(String)

        var score: Double? {
            if case let .done(bytes, secs, _) = self, secs > 0, bytes > 0 { return Double(bytes) / secs }
            return nil
        }

        var adapted: Bool {
            if case let .done(_, _, adapted) = self { return adapted }
            return false
        }
    }

    struct Step: Equatable, Sendable {
        var profile: NXTuneProfile
        var confirm: Bool
        /// Build 80 (NX080-06 c): the speed check before the quick runs, with the current setting.
        var measure = false
    }

    enum Ending: Equatable, Sendable {
        case recommend(NXTuneProfile, Verdict)
        case keep(String)
        case failed(String)
        case stopped
    }

    struct Screened: Sendable {
        var profile: NXTuneProfile
        var tries = 0
        var score: Double?
        var excluded: [String] = []
        var adapted = false
    }

    struct Finalist: Sendable {
        var profile: NXTuneProfile
        var pairs: [(Double, Double)] = []
        var half: (ranCurrent: Bool, score: Double)?
        var target = NXOptimize.pairs
        /// B76-09: left-out runs of the finalist's own setting, and of the current setting, counted apart,
        /// so a hiccup of the current setting never disqualifies the candidate.
        var candidateMisses = 0
        var baselineMisses = 0
        var excluded: [String] = []
        /// An adaptive piece size changed in at least one of this setting's runs.
        var adapted = false
        var verdict: Verdict?

        var misses: Int { candidateMisses + baselineMisses }

        /// The verdict on the pairs so far, refused when the setting was unstable or Adaptive never adapted.
        func decide() -> Verdict {
            let v = NXOptimize.judge(pairs)
            if candidateMisses >= NXOptimize.unstableAfter { return v.refused(NXOptimize.unstable) }
            if profile.isAdaptive && !adapted { return v.refused(NXOptimize.neverAdapted) }
            return v
        }
    }

    /// Ask `next` for a run, do it, give its outcome to `record`, until `next` returns nil; `ending` says
    /// what was found. Screening runs each setting once (a left-out run once more), the two best that
    /// beat the current one are confirmed in interleaved pairs against it.
    struct Optimizer: Sendable {
        let current: NXTuneProfile
        private(set) var screen: [Screened]
        private(set) var finals: [Finalist] = []
        private var confirming = false
        private(set) var ending: Ending?
        private(set) var runs = 0
        /// Build 80 (NX080-06 c): the speed check is still to come, with the candidates for small sizes.
        private var measuring: [NXTuneProfile]?
        private var measureTries = 0
        /// The measured speed in bytes per second, once the speed check is done.
        private(set) var speed: Double?
        private(set) var sizes = Sizes.normal

        init(current: NXTuneProfile, candidates: [NXTuneProfile]) {
            self.current = current
            screen = Self.screening(current, candidates)
        }

        /// Build 80 (NX080-06 c): measures the speed first with one 16 MiB copy of the current setting (twice at
        /// most), then runs with `normal` or, from 2 to below 10 MB/s, with `small`, the candidates for small sizes.
        static func withSpeedCheck(current: NXTuneProfile, normal: [NXTuneProfile], small: [NXTuneProfile]) -> Optimizer {
            var o = Optimizer(current: current, candidates: normal)
            o.measuring = small
            return o
        }

        private static func screening(_ current: NXTuneProfile, _ candidates: [NXTuneProfile]) -> [Screened] {
            var s = candidates.map { Screened(profile: $0) }
            if !s.contains(where: { $0.profile == current }) { s.insert(Screened(profile: current), at: 0) }
            return s
        }

        /// The most runs still possible: (quick, confirming). Zero once it has ended.
        var runsLeft: (quick: Int, confirm: Int) {
            guard ending == nil else { return (0, 0) }
            let perFinalist = 2 * NXOptimize.maxPairs + 2 * NXOptimize.maxMisses
            if !confirming {
                let quick = screen.filter { $0.score == nil }.reduce(0) { n, s in
                    n + (s.tries == 0 ? 2 : (s.tries == 1 && !s.excluded.isEmpty ? 1 : 0))
                }
                return (quick, min(NXOptimize.finalists, max(screen.count - 1, 0)) * perFinalist)
            }
            let confirm = finals.filter { $0.verdict == nil }.reduce(0) { n, f in
                let whole = 2 * max(NXOptimize.maxPairs - f.pairs.count, 0)
                let misses = 2 * max(NXOptimize.maxMisses - f.misses, 0)
                return n + max(whole + misses - (f.half == nil ? 0 : 1), 0)
            }
            return (0, confirm)
        }

        private var baseline: Double? { screen.first { $0.profile == current }?.score }

        private mutating func startConfirming() {
            confirming = true
            guard let base = baseline else {
                ending = .keep("The current setting had no good run, so nothing could be compared.")
                return
            }
            let better = screen.filter { $0.profile != current && ($0.score ?? 0) > base }
                .sorted { ($0.score ?? 0) > ($1.score ?? 0) }
            finals = better.prefix(NXOptimize.finalists).map { Finalist(profile: $0.profile) }
            if finals.isEmpty { ending = .keep("Nothing was faster than the current setting in the quick runs.") }
        }

        mutating func next() -> Step? {
            guard ending == nil else { return nil }
            if measuring != nil { return Step(profile: current, confirm: false, measure: true) }
            if !confirming {
                if let s = screen.first(where: { $0.score == nil && $0.tries < 2 && ($0.tries == 0 || !$0.excluded.isEmpty) }) {
                    return Step(profile: s.profile, confirm: false)
                }
                startConfirming()
                if ending != nil { return nil }
            }
            if let f = finals.first(where: { $0.verdict == nil }) {
                let currentFirst = f.pairs.count % 2 == 0
                let currentNow = f.half.map { !$0.ranCurrent } ?? currentFirst
                return Step(profile: currentNow ? current : f.profile, confirm: true)
            }
            finish()
            return nil
        }

        mutating func record(_ step: Step, _ outcome: Outcome) {
            if step.measure {
                recordSpeed(outcome)
                return
            }
            runs += 1
            // A finished run with no measured time can't be scored: left out, with its reason.
            var outcome = outcome
            if case .done = outcome, outcome.score == nil { outcome = .excluded(NXOptimize.noTime) }
            if outcome == .integrityFailed {
                ending = .failed("A copied test file didn't match, so nothing is recommended. Your settings are unchanged.")
                return
            }
            // Build 79 (NX079-08): every other setting would be refused the same way, so no more runs are made.
            if case let .refused(why) = outcome {
                ending = .failed("\(why) Nothing is recommended. Your settings are unchanged.")
                return
            }
            if !step.confirm {
                if let i = screen.firstIndex(where: { $0.profile == step.profile && $0.score == nil }) {
                    screen[i].tries += 1
                    if case let .excluded(why) = outcome {
                        screen[i].excluded.append(why)
                    } else {
                        screen[i].score = outcome.score
                        screen[i].adapted = screen[i].adapted || outcome.adapted
                    }
                    // Build 80 (NX080-06 b): the current setting left out twice can't be compared with anything.
                    if screen[i].profile == current && screen[i].score == nil && screen[i].tries >= 2 {
                        ending = .keep(NXOptimize.currentNoGood)
                    }
                }
                return
            }
            guard let i = finals.firstIndex(where: { $0.verdict == nil }) else { return }
            let isCurrent = step.profile == current
            guard let score = outcome.score else {
                // A pair with a left-out half is dropped and run again, a few times at most. Left-out runs of
                // the candidate's own setting make it unstable; the current setting's cost only that pair.
                if case let .excluded(why) = outcome { finals[i].excluded.append(isCurrent ? "Current setting: \(why)" : why) }
                finals[i].half = nil
                if isCurrent { finals[i].baselineMisses += 1 } else { finals[i].candidateMisses += 1 }
                if finals[i].candidateMisses >= NXOptimize.unstableAfter || finals[i].misses >= NXOptimize.maxMisses {
                    finals[i].verdict = finals[i].decide()
                }
                return
            }
            if !isCurrent { finals[i].adapted = finals[i].adapted || outcome.adapted }
            guard let half = finals[i].half else {
                finals[i].half = (isCurrent, score)
                return
            }
            finals[i].half = nil
            finals[i].pairs.append(half.ranCurrent ? (half.score, score) : (score, half.score))
            if finals[i].pairs.count >= finals[i].target {
                let v = finals[i].decide()
                if v.close && v.why == nil && finals[i].pairs.count < NXOptimize.maxPairs {
                    finals[i].target = finals[i].pairs.count + 1
                } else {
                    finals[i].verdict = v
                }
            }
        }

        /// The speed check's outcome. A good one sets the sizes, or ends the search below 2 MB/s; a second left-out
        /// one ends it under rule b. A failed check of the file or a refusal ends it as in any run.
        private mutating func recordSpeed(_ outcome: Outcome) {
            measureTries += 1
            switch outcome {
            case .integrityFailed:
                ending = .failed("A copied test file didn't match, so nothing is recommended. Your settings are unchanged.")
            case let .refused(why):
                ending = .failed("\(why) Nothing is recommended. Your settings are unchanged.")
            default:
                if let measured = outcome.score {
                    let small = measuring ?? []
                    measuring = nil
                    speed = measured
                    switch NXOptimize.sizes(for: measured) {
                    case nil: ending = .keep(NXOptimize.tooSlow(measured))
                    case .small?:
                        sizes = .small
                        if !small.isEmpty { screen = Self.screening(current, small) }
                    case .normal?: break
                    }
                } else if measureTries >= 2 {
                    measuring = nil
                    ending = .keep(NXOptimize.currentNoGood)
                }
            }
        }

        private mutating func finish() {
            let best = finals.compactMap { f in f.verdict.flatMap { $0.recommend ? (f.profile, $0) : nil } }
                .max { $0.1.medianGain < $1.1.medianGain }
            if let best {
                ending = .recommend(best.0, best.1)
            } else if finals.contains(where: { $0.pairs.count < NXOptimize.pairs }) {
                ending = .keep("There weren't enough good runs to be sure. Your settings are unchanged.")
            } else {
                ending = .keep("Nothing was clearly faster than the current setting. Your settings are unchanged.")
            }
        }

        mutating func stop() {
            if ending == nil { ending = .stopped }
        }
    }
}

/// Build 80 (NX080-06 a): the first reason a test run can't count, kept while the run is cancelled. The same reasons,
/// in the same words, as the PC's (`usb_bridge.rs`) and as `NXPhoneTesting.judgeTrial`.
final class NXLeftOut: @unchecked Sendable {
    private let lock = NSLock()
    private var first: String?

    var reason: String? { lock.withLock { first } }

    /// Keeps `why` unless a reason is kept already.
    func keep(_ why: String) {
        lock.withLock { if first == nil { first = why } }
    }

    /// Why a run in progress can't count any more, or nil.
    static func reason(routeChanges: Int, retries: Int, pressure: Int, waits: Int) -> String? {
        if routeChanges > 0 { return "The connection changed during the run." }
        if retries > 0 { return "Some pieces had to be sent again." }
        if pressure > 0 { return "It waited for memory." }
        if waits > 0 { return "The connection paused during the run." }
        return nil
    }
}

// Testing only. These phases run separately from verified transfers and are never scored.
enum NXCostProbe {
    static let size = 16 * NXBench.mib

    static var peakBytes: Int64 {
        var info = rusage()
        return getrusage(RUSAGE_SELF, &info) == 0 ? Int64(info.ru_maxrss) : -1
    }

    static func underPressure(thermal: Int, available: Int, simulator: Bool) -> Bool {
        // os/proc.h also specifies zero when an app exceeds its memory limit.
        // Only Simulator can lack the device's app budget in this target.
        thermal >= 2 || (available <= 64 << 20 && !(simulator && available == 0))
    }

    static var constrained: Bool {
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        return underPressure(thermal: ProcessInfo.processInfo.thermalState.rawValue,
                             available: os_proc_available_memory(), simulator: simulator)
    }

    static func check() throws {
        try Task.checkCancellation()
        guard !constrained else {
            throw ExplorerError("Stopped for heat or memory pressure.")
        }
    }

    static func noise(_ count: Int) throws -> Data {
        var block = Data(count: count)
        let result = block.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            SecRandomCopyBytes(kSecRandomDefault, count, raw.baseAddress!)
        }
        guard result == errSecSuccess else { throw ExplorerError("Could not make the test data.") }
        return block
    }

    static func storage() throws -> [Int] {
        try check()
        guard NXBench.roomFor(size) else { throw ExplorerError("Not enough free space for the test.") }
        let dir = NXBench.base.appendingPathComponent("local-" + NXBench.newID())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("block")
        let block = try noise(1 << 20)
        var reference = SHA256()
        for _ in 0..<16 { reference.update(data: block) }
        try Data().write(to: url, options: .withoutOverwriting)
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let clock = ProcessInfo.processInfo
        func us(_ start: Double) -> Int { Int((clock.systemUptime - start) * 1_000_000) }
        let start = clock.systemUptime
        for _ in 0..<16 { try check(); try file.write(contentsOf: block) }
        try file.synchronize()
        var times = [us(start)]
        var digest = SHA256()
        for pass in 0..<3 {
            try file.seek(toOffset: 0)
            let started = clock.systemUptime
            var bytes = 0
            while bytes < size {
                try check()
                guard let data = try file.read(upToCount: 1 << 20), !data.isEmpty else { throw ExplorerError("Short test read.") }
                bytes += data.count
                if pass == 2 { digest.update(data: data) }
            }
            times.append(us(started))
        }
        guard digest.finalize() == reference.finalize() else { throw ExplorerError("The storage check failed.") }
        return times
    }
}
