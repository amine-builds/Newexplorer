import Foundation

/// A bounded, local record of transitions. Only constant labels and numeric values are accepted.
/// User text, free-form errors, server addresses and filenames never enter the recorder.
final class NXDiagnostics: @unchecked Sendable {
    /// Build 85: the tests have a folder of their own, because the errors they make on purpose don't belong in a report.
    static let shared = NXDiagnostics(directory: isInTests
        ? FileManager.default.temporaryDirectory.appendingPathComponent("Diagnostics-of-tests", isDirectory: true) : nil)
    private static var isInTests: Bool {
        NSClassFromString("XCTestCase") != nil || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
    @TaskLocal static var operation = ""
    /// Build 75 (B74-7): `Task.detached` drops task-local values, so events from file work done off the
    /// caller's task lost their operation ID. This starts the detached task with the caller's ID.
    static func detached<T: Sendable>(priority: TaskPriority? = nil,
                                      _ body: @escaping @Sendable () throws -> T) -> Task<T, Error> {
        let id = operation
        return Task.detached(priority: priority) { try $operation.withValue(id) { try body() } }
    }
    static func newID() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
    static func validID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }
    }

    private let queue = DispatchQueue(label: "NewExplorer.Diagnostics", qos: .utility)
    private let slots = DispatchSemaphore(value: 256)
    private let lock = NSLock()
    private var lost = 0
    private var seq: Int64 = 0
    private let start = ProcessInfo.processInfo.systemUptime
    private let dir: URL
    private let limit: Int
    private let build = CompanionBundle.appName
    init(directory: URL? = nil, limit: Int = 512 * 1024) {
        dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Diagnostics", isDirectory: true)
        self.limit = limit
    }
    private var active: URL { dir.appendingPathComponent("recent.jsonl") }
    private var previous: URL { dir.appendingPathComponent("previous.jsonl") }
    /// Build 83 (section 5, rule 6): separate incident file (last 20, <= 16 KB each) so normal logs cannot push incidents out.
    private var incidentsURL: URL { dir.appendingPathComponent("incidents.jsonl") }
    /// Build 85: the last problems have a file of their own, so that a long copy doesn't push them out.
    private var problemsURL: URL { dir.appendingPathComponent("problems.jsonl") }
    static let maxProblems = 200
    /// One kind of problem takes at most this many of them.
    static let maxSameProblem = 40
    private static let problemFileBytes = 192 * 1024
    static let maxIncidents = 20
    static let maxIncidentBytes = 16 * 1024
    /// Build 83 (repair 2.3): at most one incident per copy within 60 seconds (the first one).
    static let incidentCooldownMs: Int64 = 60_000
    private static let ringCapacity = 60
    private var lastIncidentAt: [String: Int64] = [:]

    private struct RingTick {
        let utcMs: Int64
        let op: String
        let bytes: Int64
        let handedBytes: Int64
        let inFlight: Int
        let oldestMs: Int64
        let pieceBytes: Int
        let connections: Int
    }
    private var ring: [RingTick] = []

    func event(_ stage: StaticString, id: String = NXDiagnostics.operation, bytes: Int64 = -1,
               total: Int64 = -1, item: Int = 0, code: Int = 0, elapsed: Double = 0) {
        write(stage, id: id, fields: ["bytes": bytes, "total": total, "item": item, "code": code,
                                      "elapsed_ms": Int64(elapsed * 1000)])
    }

    /// Build 83 (section 5, rule 4): richer 5-second progress event with transport and in-flight piece metrics.
    func progress(id: String = NXDiagnostics.operation, bytes: Int64, total: Int64, item: Int,
                  handedBytes: Int64, inFlight: Int, oldestMs: Int64, timeoutMs: Int64,
                  pieceBytes: Int, connections: Int) {
        write("progress", id: id, fields: [
            "bytes": bytes, "total": total, "item": item, "code": 0, "elapsed_ms": Int64(0),
            "handed_bytes": handedBytes, "in_flight": inFlight, "oldest_ms": oldestMs,
            "timeout_ms": timeoutMs, "piece_bytes": pieceBytes, "connections": connections,
        ])
    }

    /// Build 83 (section 5 + repairs 2.5 & 2.6): records a failed or repeated piece.
    /// Unknown `received` (e.g. uploads) is omitted; HTTP answers record `code` without `reason`.
    func pieceFailed(offset: Int64, length: Int64, received: Int64? = nil, durationMs: Int64,
                     attempt: Int, reason: String? = nil, code: Int? = nil,
                     id: String = NXDiagnostics.operation) {
        var fields: [String: Any] = [
            "offset": offset, "length": length, "duration_ms": durationMs, "attempt": attempt,
        ]
        if let received {
            fields["received"] = max(received, 0)
        }
        let allowed = ["timed_out", "body_ended", "disk", "route_lost", "cancelled"]
        var incidentReason = "http_error"
        if let reason, allowed.contains(reason) {
            fields["reason"] = reason
            incidentReason = reason
        }
        if let code {
            fields["code"] = code
        }
        write("piece_failed", id: id, fields: fields)
        recordIncident(incidentReason, id: id)
    }

    /// Build 83 (section 5, rule 6): records at most one 1-second snapshot into the 60-second in-memory ring buffer.
    func recordTick(id: String = NXDiagnostics.operation, bytes: Int64, handedBytes: Int64,
                    inFlight: Int, oldestMs: Int64, pieceBytes: Int, connections: Int,
                    nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        let cleanOp = Self.validID(id) ? id : ""
        lock.withLock {
            if let last = ring.last, last.op == cleanOp, nowMs - last.utcMs < 950 { return }
            ring.append(RingTick(utcMs: nowMs, op: cleanOp, bytes: bytes, handedBytes: handedBytes,
                                 inFlight: inFlight, oldestMs: oldestMs, pieceBytes: pieceBytes,
                                 connections: connections))
            if ring.count > Self.ringCapacity {
                ring.removeFirst(ring.count - Self.ringCapacity)
            }
        }
    }

    /// Build 83 (section 5 + repair 2.3): flushes the last 60 s of 1/s snapshots into `incidents.jsonl`
    /// (max 20, <= 16 KB each). Deduplicates to at most one incident per copy within 60 seconds (the first one).
    @discardableResult
    func recordIncident(_ reason: String, id: String = NXDiagnostics.operation,
                        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Bool {
        let cleanOp = Self.validID(id) ? id : ""
        let safeReason = reason.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 95 } && reason.utf8.count <= 32 ? reason : "error"
        let timestamp = nowMs
        let uptime = Int64((ProcessInfo.processInfo.systemUptime - start) * 1000)
        let cutoff = timestamp - 60_000
        let capturedOpt: [[Int64]]? = lock.withLock {
            if let prev = lastIncidentAt[cleanOp], timestamp >= prev, timestamp - prev < Self.incidentCooldownMs {
                return nil
            }
            if lastIncidentAt.count > 128 {
                lastIncidentAt = lastIncidentAt.filter { timestamp - $0.value < Self.incidentCooldownMs * 5 }
            }
            lastIncidentAt[cleanOp] = timestamp
            return ring.filter { $0.utcMs >= cutoff && (cleanOp.isEmpty || $0.op.isEmpty || $0.op == cleanOp) }
                .map { [$0.utcMs, $0.bytes, $0.handedBytes, Int64($0.inFlight), $0.oldestMs, Int64($0.pieceBytes), Int64($0.connections)] }
        }
        guard let captured = capturedOpt else { return false }
        queue.async { [self] in
            seq += 1
            var samples = captured
            func serialize(_ list: [[Int64]]) -> Data? {
                let row: [String: Any] = [
                    "schema": 72, "component": "iphone", "build": build, "utc_ms": timestamp, "uptime_ms": uptime,
                    "pid": ProcessInfo.processInfo.processIdentifier, "seq": seq, "dropped": lock.withLock { lost },
                    "operation": cleanOp, "stage": "incident", "reason": safeReason,
                    "samples_count": list.count, "samples": list,
                ]
                return try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            }
            var payload = serialize(samples)
            while let d = payload, d.count >= Self.maxIncidentBytes, !samples.isEmpty {
                samples.removeFirst()
                payload = serialize(samples)
            }
            guard let line = payload, line.count < Self.maxIncidentBytes else { return }
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                var lines: [Data] = []
                if fm.fileExists(atPath: incidentsURL.path), let existing = try? Data(contentsOf: incidentsURL) {
                    for part in existing.split(separator: 10) where !part.isEmpty && part.count <= Self.maxIncidentBytes {
                        lines.append(Data(part))
                    }
                }
                lines.append(line)
                if lines.count > Self.maxIncidents {
                    lines.removeFirst(lines.count - Self.maxIncidents)
                }
                var out = Data()
                for item in lines {
                    out.append(item)
                    out.append(10)
                }
                try out.write(to: incidentsURL, options: .atomic)
            } catch {
                lock.withLock { lost += 1 }
            }
        }
        return true
    }

    /// Build 75 (NX075-09): one record per transfer for the benchmark: the time to the first payload byte,
    /// the copy, the final commit and the total, the bytes, the route, route waits and the heat state
    /// (`ProcessInfo.ThermalState` 0 to 3) at the start and the end. Numbers and fixed words only.
    /// Build 76 (NX076-01): version 2 of the record adds the context the parser groups by (engine, who
    /// started it, the whole route history, retries, settings, the PC's build) and says whether every file
    /// was checked by hash. `switches` is the number of route changes, never the reconnect waits.
    func timing(_ t: NXTransferTiming, id: String) {
        var fields: [String: Any] = [
            "timing_v": 2,
            "kind": t.kind.rawValue, "outcome": t.outcome.rawValue, "transport": t.transport.rawValue,
            "prep_ms": t.prepMs, "xfer_ms": t.xferMs, "final_ms": t.finalMs, "total_ms": t.totalMs,
            "bytes": t.bytes, "switches": t.facts.routeChanges, "route_changes": t.facts.routeChanges,
            "waits": t.waits, "thermal_start": t.thermalStart, "thermal_end": t.thermalEnd,
            "engine": t.facts.engine, "initiator": "iphone", "route_seq": t.facts.routeSeq,
            "retries": t.facts.retries, "retry_bytes": t.facts.retryBytes, "files": t.facts.files,
            "verified": t.outcome == .done && t.facts.verified, "profile": t.facts.profile, "adaptive": t.facts.adaptive,
            // B76-13: asked for (0 = Build 75 value, shown as the value used) and used, apart. Build 83: used last.
            "chunk_req": t.facts.chunkReq == 0 ? t.facts.chunk : t.facts.chunkReq, "chunk_eff": t.facts.lastChunk ?? t.facts.chunk,
            "workers_req": t.facts.workersReq == 0 ? t.facts.workers : t.facts.workersReq, "workers_eff": t.facts.workers,
            // B76-05: the workload the parser groups by.
            "workload": t.facts.workload,
        ]
        if t.facts.adaptive { fields["adapt_changes"] = t.facts.adaptChanges }
        if t.facts.memPeak > 0 { fields["mem_peak"] = t.facts.memPeak }
        if let trial = t.facts.trial { fields["trial"] = trial }
        if Self.validID(id) { fields["run"] = id.lowercased() }
        if let peer = t.facts.peerBuild { fields["peer_build"] = peer }
        if let maxWait = t.maxWaitMs { fields["max_wait_ms"] = maxWait }
        if t.answerMs > 0 { fields["answer_ms"] = t.answerMs }
        write("transfer_timing", id: id, fields: fields)
    }

    /// Build 85: a problem, a hint, a crash or a stuck screen. Its line also goes into the file of the problems, hints aside.
    /// Text is kept only when it is a word.
    func problem(_ stage: StaticString, fields: [String: Any], id: String = NXDiagnostics.operation) {
        write(stage, id: id, fields: fields.filter { !($0.value is String) || ($0.value as? String).map(Self.isWord) == true },
              keep: "\(stage)" != "hint")
    }

    /// Build 85: something that a person did, in its order between the other lines.
    func step(fields: [String: Any], id: String = NXDiagnostics.operation) {
        write("step", id: id, fields: fields.filter { !($0.value is String) || ($0.value as? String).map(Self.isWord) == true })
    }

    /// Build 85: the start of the app, and how the last run ended when that is known.
    func launch(lastRun: NXDoing?) {
        var fields: [String: Any] = ["bytes": -1, "total": -1, "item": 0, "code": 0, "elapsed_ms": 0]
        if let lastRun { fields["state"] = lastRun.rawValue }
        // A run that ended in front stands with the problems too.
        write("launch", id: "", fields: fields, keep: lastRun == .front)
    }

    static func isWord(_ text: String) -> Bool {
        (1...32).contains(text.utf8.count) && text.utf8.allSatisfy { (97...122).contains($0) || (65...90).contains($0) || (48...57).contains($0) || $0 == 95 }
    }

    /// The lines among these that stand in the file of the problems too, see `problem` and `launch`.
    static func problems(in lines: [Data.SubSequence]) -> [Data.SubSequence] {
        let marks = ["problem", "crash", "stuck"].map { Data("\"stage\":\"\($0)\"".utf8) }
        let launch = Data("\"stage\":\"launch\"".utf8), front = Data("\"state\":\"\(NXDoing.front.rawValue)\"".utf8)
        return lines.filter { line in
            marks.contains { line.range(of: $0) != nil } || (line.range(of: launch) != nil && line.range(of: front) != nil)
        }
    }

    /// The newest problems that stay, oldest first: 200, and of one kind 40.
    static func keptProblems(_ lines: [Data.SubSequence]) -> [Data] {
        var seen: [String: Int] = [:], kept: [Data] = []
        for line in lines.reversed() {
            guard let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            let key = ["stage", "doing", "place", "error", "code", "status", "reason", "src_file", "src_line", "msg_line"]
                .map { row[$0].map { "\($0)" } ?? "" }.joined(separator: "|")
            guard seen[key, default: 0] < maxSameProblem else { continue }
            seen[key, default: 0] += 1
            kept.append(Data(line))
            if kept.count == maxProblems { break }
        }
        return kept.reversed()
    }

    private func appendProblem(_ data: Data) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: problemsURL.path) { return try data.write(to: problemsURL, options: .atomic) }
        let file = try FileHandle(forWritingTo: problemsURL)
        _ = try file.seekToEnd()
        try file.write(contentsOf: data)
        try file.close()
        guard ((try? fm.attributesOfItem(atPath: problemsURL.path)[.size] as? NSNumber)?.intValue ?? 0) > Self.problemFileBytes else { return }
        var out = Data()
        for line in Self.keptProblems(try Data(contentsOf: problemsURL).split(separator: 10)) { out.append(line); out.append(10) }
        try out.write(to: problemsURL, options: .atomic)
    }

    private func write(_ stage: StaticString, id: String, fields: [String: Any], keep: Bool = false) {
        guard slots.wait(timeout: .now()) == .success else {
            lock.withLock { lost += 1 }
            return
        }
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        let uptime = Int64((ProcessInfo.processInfo.systemUptime - start) * 1000)
        queue.async { [self] in
            defer { slots.signal() }
            seq += 1
            var row: [String: Any] = [
                "schema": 72, "component": "iphone", "build": build, "utc_ms": timestamp, "uptime_ms": uptime,
                "pid": ProcessInfo.processInfo.processIdentifier, "seq": seq, "dropped": lock.withLock { lost },
                "operation": Self.validID(id) ? id : "", "stage": stage.description
            ]
            row.merge(fields) { kept, _ in kept }
            do {
                var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
                data.append(10)
                let fm = FileManager.default
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let length = (try? active.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if length + data.count > limit {
                    if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
                    try fm.moveItem(at: active, to: previous)
                }
                if !fm.fileExists(atPath: active.path) { try data.write(to: active, options: .atomic) }
                else {
                    let file = try FileHandle(forWritingTo: active)
                    defer { try? file.close() }
                    _ = try file.seekToEnd()
                    try file.write(contentsOf: data)
                }
                if keep { try appendProblem(data) }
            } catch { lock.withLock { lost += 1 } }
        }
    }

    /// Build 74: the saved records (previous then recent), one JSON object per line. Empty when nothing is saved.
    func records() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    var output = Data()
                    // Build 85: the problems that the other files have lost already come first.
                    if let own = try? Data(contentsOf: problemsURL) {
                        var there = Set<Data>()
                        for url in [previous, active] { if let data = try? Data(contentsOf: url) { there.formUnion(data.split(separator: 10).map { Data($0) }) } }
                        for line in Self.keptProblems(own.split(separator: 10)) where !there.contains(line) { output.append(line); output.append(10) }
                    }
                    for url in [previous, active, incidentsURL] where FileManager.default.fileExists(atPath: url.path) {
                        let data = try Data(contentsOf: url)
                        for line in data.split(separator: 10) {
                            guard (try? JSONSerialization.jsonObject(with: Data(line))) != nil else { continue }
                            output.append(contentsOf: line)
                            output.append(10)
                        }
                    }
                    continuation.resume(returning: output)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Build 76 (NX076-03): the last transfer timing records, newest first, for the Logs page. Only the
    /// record's own fixed words and numbers are kept. Build 79 (NX079-09): only those written after `since`
    /// (milliseconds since 1970), and a failed one gets the code of its error as `error_code`.
    func recentTimings(limit: Int = 20, since: Int64 = 0) async -> [[String: Any]] {
        guard let data = try? await records() else { return [] }
        var out: [[String: Any]] = []
        // Read from the newest: the error of a transfer comes a few records before its timing.
        var open: [String: Int] = [:], more = 40
        for line in data.split(separator: 10).reversed() {
            guard let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let stage = row["stage"] as? String, stage == "transfer_timing" || stage == "transfer_error" else { continue }
            let id = row["operation"] as? String ?? ""
            if stage == "transfer_error" {
                if let index = open.removeValue(forKey: id) { out[index]["error_code"] = row["code"] }
                continue
            }
            if out.count >= limit {
                // The error of the last one that fits may still come.
                more -= 1
                if open.isEmpty || more < 0 { break }
                continue
            }
            guard ((row["utc_ms"] as? NSNumber)?.int64Value ?? 0) > since else { continue }
            if row["outcome"] as? String == "failed", !id.isEmpty { open[id] = out.count }
            out.append(row)
        }
        return out
    }

    /// Build 76 (NX076-03): removes the saved records. Build 79 (NX079-09): only by "Delete diagnostic records" on the
    /// Logs page, with the copy that an export may have left; the new file starts by saying that it was done.
    func clearHistory() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                lock.withLock { ring.removeAll(); lastIncidentAt.removeAll() }
                for url in [previous, active, exported, incidentsURL, problemsURL] { try? FileManager.default.removeItem(at: url) }
                continuation.resume()
            }
        }
        event("records_deleted")
    }

    private var exported: URL { dir.appendingPathComponent("NewExplorer-iPhone-Diagnostics.jsonl") }

    func export() async throws -> URL {
        let output = try await records()
        guard !output.isEmpty else { throw CocoaError(.fileReadUnknown) }
        let url = exported
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try output.write(to: url, options: .atomic)
        return url
    }
}

/// Build 75 (NX075-09): what the `transfer_timing` record holds. Fixed words only, never a name or address.
struct NXTransferTiming: Equatable {
    enum Kind: String { case toPC = "to_pc", toIPhone = "to_iphone", local, onPC = "on_pc" }
    enum Outcome: String { case done, cancelled, failed }
    enum Transport: String { case usb, wifi, away, smb, sftp, local }

    var kind: Kind
    var outcome: Outcome
    var transport: Transport
    var prepMs: Int64
    var xferMs: Int64
    var finalMs: Int64
    var totalMs: Int64
    var bytes: Int64
    /// Build 76 (NX076-01): how many times the transfer waited for its route to come back.
    var waits: Int
    var thermalStart: Int
    var thermalEnd: Int
    /// Build 83 (section 5, rule 4): longest wait without new confirmed bytes in milliseconds.
    var maxWaitMs: Int64? = nil
    /// Build 86: how long the questions of this copy were open. It isn't part of the total.
    var answerMs: Int64 = 0
    /// Build 76 (NX076-01): what the transfer did, collected while it ran.
    var facts: NXRunFacts.Facts = .init()

    /// Start to first byte, first to last byte, last byte to the end. With no byte it is all preparation.
    /// Pauses for a conflict question are left out of the total and taken from the copy time.
    /// `pauses`: a question or a paused batch, from when to when. Build 83: each one comes off the part it lies in.
    /// The answer to "Replace?" comes before the first byte, so it never makes the copying look faster.
    static func split(start: TimeInterval, first: TimeInterval?, last: TimeInterval?, end: TimeInterval,
                      pauses: [ClosedRange<TimeInterval>] = []) -> (prep: Int64, xfer: Int64, final: Int64, total: Int64) {
        func ms(_ from: TimeInterval, _ to: TimeInterval) -> Int64 {
            let paused = pauses.reduce(0) { $0 + max(min($1.upperBound, to) - max($1.lowerBound, from), 0) }
            return Int64((max(to - from - paused, 0) * 1000).rounded())
        }
        let total = ms(start, end)
        guard let first, let last else { return (total, 0, 0, total) }
        let prep = min(ms(start, first), total)
        let xfer = min(ms(first, last), total - prep)
        return (prep, xfer, total - prep - xfer, total)
    }
}

/// Build 76 (NX076-01): what one transfer did, collected while it runs, keyed by its operation ID, so the
/// timing record can say which engine moved the bytes, every route it used, what was sent twice and
/// whether every file was checked by hash. Fixed words and numbers only.
final class NXRunFacts: @unchecked Sendable {
    static let shared = NXRunFacts()

    enum Engine: String {
        case uploadChunked = "phone_upload_chunked", uploadSingle = "phone_upload_single"
        case downloadRanges = "phone_download_ranges", downloadSingle = "phone_download_single"
        case serverCopy = "pc_copy"
        case smb, sftp, local
    }

    struct Facts: Equatable {
        var engines: [String] = []
        var route: [String] = []
        var retries = 0
        var retryBytes: Int64 = 0
        var files = 0
        var checked = 0
        var unchecked = 0
        var chunk = 0
        /// Build 83 (NX083-03): the size used last by a copy in pieces. Nil: `chunk` counts.
        var lastChunk: Int?
        var workers = 0
        var peerBuild: Int?
        var profile = "default"
        /// B76-05: `one`, `batch` or a speed test's workload id (`screen_one` …). Fixed words only.
        var workload = "?"
        /// B76-13: what the setting asked for (0 = the Build 75 value), adaptive pieces, the speed test this
        /// run was, and the most memory its pieces held at once.
        var chunkReq = 0
        var workersReq = 0
        var adaptive = false
        var adaptChanges = 0
        var trial: String?
        var memPeak = 0
        /// A speed test checked every file against its manifest (length and SHA-256).
        var manifestVerified = false
        /// Build 83 (review repair 3, rule 6): true once the first byte or piece of this transfer has left.
        var hasBytes = false

        /// One engine name, or `mixed` when files of one job went different ways.
        var engine: String {
            let set = Set(engines)
            return set.count == 1 ? set.first! : (set.isEmpty ? "unknown" : "mixed")
        }
        /// Every route in order, joined with `_`; a long history ends in `more`.
        var routeSeq: String {
            route.count <= 6 ? route.joined(separator: "_") : (route.prefix(5) + ["more"]).joined(separator: "_")
        }
        var routeChanges: Int { max(route.count - 1, 0) }
        /// Every completed file was checked against its SHA-256 before it was kept.
        var verified: Bool { manifestVerified || (files > 0 && checked == files && unchecked == 0) }
    }

    /// The workload words a record may carry: `one`, `batch` and the speed tests' ids.
    static func validWorkload(_ word: String) -> Bool {
        (1...24).contains(word.utf8.count) && word.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
    }

    private let lock = NSLock()
    private var runs: [String: Facts] = [:]

    private func change(_ id: String, _ body: (inout Facts) -> Void) {
        guard NXDiagnostics.validID(id) else { return }
        lock.withLock {
            // A transfer that never called `begin` (a preview, a single read) isn't tracked.
            guard var facts = runs[id] else { return }
            body(&facts)
            runs[id] = facts
        }
    }

    func begin(_ id: String, route: String, peerBuild: Int?) {
        guard NXDiagnostics.validID(id) else { return }
        lock.withLock {
            if runs.count > 32 { runs.removeAll() }
            runs[id] = Facts(route: [route], peerBuild: peerBuild)
        }
    }

    func engine(_ engine: Engine, chunk: Int, workers: Int, id: String = NXDiagnostics.operation) {
        change(id) { f in
            f.engines.append(engine.rawValue)
            if f.engines.count > 64 { f.engines.removeFirst() }
            f.chunk = chunk
            f.lastChunk = nil
            f.workers = workers
        }
    }

    /// Build 83 (NX083-03): the size used last. `engine` isn't called again for it, because it also adds an engine to the list.
    func lastChunk(_ bytes: Int, id: String = NXDiagnostics.operation) {
        change(id) { f in f.lastChunk = bytes }
    }

    /// Build 76 (NX076-05): the transfer used a saved or tested setting ("manual", "optimized" or "trial")
    /// instead of the Build 75 values. B76-13: adaptive pieces are recorded apart (`requested`), so the
    /// source is never lost.
    func profile(_ word: String, id: String = NXDiagnostics.operation) {
        guard ["manual", "optimized", "trial"].contains(word) else { return }
        change(id) { f in f.profile = word }
    }

    /// B76-13: the setting asked for (0 = the Build 75 value) and whether its pieces are adaptive.
    func requested(chunk: Int, workers: Int, adaptive: Bool, trial: Bool, id: String = NXDiagnostics.operation) {
        change(id) { f in
            f.chunkReq = max(chunk, 0)
            f.workersReq = max(workers, 0)
            f.adaptive = f.adaptive || adaptive
        }
    }

    /// B76-05: which workload this transfer was.
    func workload(_ word: String, id: String = NXDiagnostics.operation) {
        guard Self.validWorkload(word) else { return }
        change(id) { f in f.workload = word }
    }

    /// B76-13: a speed test's own facts: its trial id, adaptive changes, the memory peak and whether the
    /// manifest check passed.
    func trialDone(trial: String?, adaptChanges: Int, memPeak: Int, verified: Bool, id: String) {
        change(id) { f in
            if let trial, NXDiagnostics.validID(trial) { f.trial = trial.lowercased() }
            f.adaptChanges = max(adaptChanges, 0)
            f.memPeak = max(f.memPeak, memPeak)
            f.manifestVerified = verified
        }
    }

    /// B76-13: the most memory this transfer's pieces held at once.
    func memory(peak: Int, id: String = NXDiagnostics.operation) {
        change(id) { f in f.memPeak = max(f.memPeak, peak) }
    }

    /// Build 83 (review repair 3, rule 6): marks that the first byte or piece of this transfer has begun moving.
    func firstByte(id: String = NXDiagnostics.operation) {
        change(id) { f in f.hasBytes = true }
    }

    /// The transfer moved to another route ("usb" or "wifi").
    /// Build 83 (review repair 3, rule 6): a route chosen before the first byte (`beforeFirstByte: true` while
    /// `!hasBytes`) becomes the starting route instead of counting as a route change or recording an incident.
    func route(_ to: String, beforeFirstByte: Bool = false, id: String = NXDiagnostics.operation, diagnostics: NXDiagnostics = .shared) {
        var changed = false
        change(id) { f in
            if beforeFirstByte && !f.hasBytes {
                f.route = [to]
            } else if f.route.last != to {
                f.route.append(to)
                changed = f.route.count > 1
            }
        }
        if changed {
            diagnostics.recordIncident("route_changed", id: id)
        }
    }

    /// A piece of `bytes` was asked for or sent again.
    func retried(bytes: Int64, id: String = NXDiagnostics.operation) {
        change(id) { f in f.retries += 1; f.retryBytes += max(bytes, 0) }
    }

    /// One file finished; `checked` when its SHA-256 was compared before it was kept.
    func fileDone(checked: Bool, id: String = NXDiagnostics.operation) {
        change(id) { f in
            f.files += 1
            if checked { f.checked += 1 } else { f.unchecked += 1 }
        }
    }

    /// What a transfer has collected so far, without ending it.
    func peek(_ id: String) -> Facts {
        lock.withLock { runs[id] ?? Facts() }
    }

    func finish(_ id: String) -> Facts {
        lock.withLock { runs.removeValue(forKey: id) ?? Facts() }
    }
}
