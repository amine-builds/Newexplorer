import Foundation

/// What a background job says about itself while it runs: a line of text and, when it is known, how far it is.
struct BackgroundOpStatus: Equatable, Sendable {
    var line: String
    var fraction: Double?
}

/// Build 79 (NX079-01): one duplicate search, from the tap to its result. Cancel and leaving the app both stop it
/// here, so the worker that reads the files hears it (before, only the task that waited for it did), and a search
/// that was stopped never looks like a finished one with a few files skipped.
final class ScanControl: @unchecked Sendable {
    /// What the search is doing. The numbers go into the diagnostic records.
    enum Phase: Int, Sendable { case folders = 1, contents = 2, sorting = 3 }
    enum Stop: Int, Sendable { case cancelled = 1, interrupted = 2 }

    /// NewExplorer left the screen, or iOS ended a wait because it was about to suspend the app.
    struct Interrupted: LocalizedError, Equatable {
        var errorDescription: String? {
            "The search was interrupted because NewExplorer left the screen. Nothing was changed. Start it again to finish it."
        }
    }

    struct Counts: Equatable, Sendable {
        var phase = Phase.folders
        var folders = 0
        var files = 0
        /// Files that have the size of another one, so they have to be read to compare them.
        var toCompare = 0
        var compared = 0
        var bytesToCompare: Int64 = 0
        var bytesCompared: Int64 = 0
        /// Waits of a second or more for a folder or file that something else held, and how long in all.
        var waits = 0
        var waited: TimeInterval = 0
    }

    private struct Wait {
        let id: Int
        let since: TimeInterval
        let cancel: () -> Void
    }

    private let lock = NSLock()
    private let clock: @Sendable () -> TimeInterval
    private let started: TimeInterval
    private var held = Counts()
    private var stopped: (reason: Stop, at: TimeInterval)?
    private var wait: Wait?
    private var waitCount = 0

    init(clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
        started = clock()
    }

    var counts: Counts { lock.withLock { held } }
    var stopReason: Stop? { lock.withLock { stopped?.reason } }
    var elapsed: TimeInterval { max(clock() - started, 0) }
    /// How long ago it was asked to stop; nil while nobody did.
    var stoppingFor: TimeInterval? {
        lock.withLock { stopped?.at }.map { max(clock() - $0, 0) }
    }

    // MARK: Stopping

    /// Ends the search at its next safe point, and at once a wait for a file that hasn't been handed over yet. The
    /// first reason stays.
    func stop(_ reason: Stop) {
        let now = clock()
        let first = lock.withLock { () -> Bool in
            guard stopped == nil else { return false }
            stopped = (reason, now)
            return true
        }
        if first { endWait() }
    }

    /// A stop that comes just before the wait itself begins would miss it, so it is repeated until the wait is over.
    private func endWait() {
        guard let cancel = lock.withLock({ wait?.cancel }) else { return }
        cancel()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.endWait() }
    }

    /// Called at every safe point: between items and between the pieces of a file.
    func check() throws {
        switch stopReason {
        case .cancelled?: throw CancellationError()
        case .interrupted?: throw Interrupted()
        case nil: if Task.isCancelled { throw CancellationError() }
        }
    }

    /// True for the two errors that end a search; every other one is a file that couldn't be checked.
    static func isStop(_ error: Error) -> Bool { error is CancellationError || error is Interrupted }

    // MARK: Waiting for a file provider or another app

    /// A wait begins; `cancel` ends it. Refused once the search was asked to stop.
    func waiting(_ cancel: @escaping () -> Void) throws -> Int {
        try check()
        let now = clock()
        let id = lock.withLock { () -> Int? in
            guard stopped == nil else { return nil }
            waitCount += 1
            wait = Wait(id: waitCount, since: now, cancel: cancel)
            return waitCount
        }
        guard let id else { try check(); throw CancellationError() }
        return id
    }

    /// The wait is over: the file was handed over, or it never will be.
    func waited(_ id: Int) {
        let now = clock()
        let long = lock.withLock { () -> TimeInterval? in
            guard let current = wait, current.id == id else { return nil }
            wait = nil
            let time = max(now - current.since, 0)
            guard time >= 1 else { return nil }
            held.waits += 1
            held.waited += time
            // Enough to see where the time went; the totals are in the last record.
            return held.waits <= 20 ? time : nil
        }
        if let long { NXDiagnostics.shared.event("scan_wait", item: id, elapsed: long) }
    }

    // MARK: Counting

    func enter(_ phase: Phase) {
        let counts = lock.withLock { () -> Counts in
            held.phase = phase
            return held
        }
        NXDiagnostics.shared.event("scan_phase", bytes: counts.bytesToCompare, total: Int64(counts.folders),
                                   item: counts.files, code: phase.rawValue, elapsed: elapsed)
    }
    func foundFolder() { lock.withLock { held.folders += 1 } }
    func foundFile() { lock.withLock { held.files += 1 } }
    func willCompare(files: Int, bytes: Int64) {
        lock.withLock {
            held.toCompare = files
            held.bytesToCompare = bytes
        }
    }
    func read(_ bytes: Int) { lock.withLock { held.bytesCompared += Int64(bytes) } }
    func compared() { lock.withLock { held.compared += 1 } }

    /// The last record of a search: how it ended, what it read and how long it waited. `skipped` is known only for a
    /// finished one.
    func ended(_ error: Error?, groups: Int = 0, skipped: Int = 0) {
        let counts = self.counts
        // 0 finished, 1 cancelled, 2 interrupted, 3 failed.
        let how = error == nil ? 0 : (error is CancellationError ? 1 : (error is Interrupted ? 2 : 3))
        NXDiagnostics.shared.event("scan_end", bytes: counts.bytesCompared, total: counts.bytesToCompare,
                                   item: counts.files, code: how, elapsed: elapsed)
        NXDiagnostics.shared.event("scan_waits", total: Int64(groups), item: counts.waits, code: skipped, elapsed: counts.waited)
        if let stopping = stoppingFor { NXDiagnostics.shared.event("scan_stopped_after", item: counts.phase.rawValue, elapsed: stopping) }
    }

    // MARK: Words

    /// The line under the title: what it is doing, how much it has seen and the time so far.
    func status() -> BackgroundOpStatus {
        let now = clock()
        let (counts, stopping, waiting) = lock.withLock {
            (held, stopped != nil, wait.map { max(now - $0.since, 0) } ?? 0)
        }
        let time = Self.time(elapsed)
        let fraction = counts.phase == .contents && counts.bytesToCompare > 0
            ? min(Double(counts.bytesCompared) / Double(counts.bytesToCompare), 1) : nil
        let doing: String
        if stopping {
            doing = "Stopping after the file being read"
        } else if waiting >= 2 {
            doing = "Waiting for a file provider or another app"
        } else {
            switch counts.phase {
            case .folders: doing = "Looking through folders · \(counts.files.formatted()) \(counts.files == 1 ? "file" : "files")"
            case .contents: doing = "Comparing contents · \(min(counts.compared + 1, counts.toCompare).formatted()) of \(counts.toCompare.formatted()) files"
            case .sorting: doing = "Sorting the results"
            }
        }
        return BackgroundOpStatus(line: doing + " · " + time, fraction: fraction)
    }

    static func time(_ seconds: TimeInterval) -> String {
        let s = Int(max(seconds, 0))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}
