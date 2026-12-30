import Foundation

/// Build 83 (NX083-01): pieces that fit the Wi-Fi.
///
/// A copy in pieces between this iPhone and a Companion had 4 pieces of 4 MiB under way at once. On slow Wi-Fi that is half
/// a minute of data, so the bar stood still, and pieces ran out of time and were sent again. Now a copy over Wi-Fi starts
/// with small pieces. They grow while the answers come quickly and shrink when an answer takes long.
/// There is no network code here, so the rule can be tested alone. Pieces end on different tasks, so it has a lock.
final class NXPieceSizes: @unchecked Sendable {
    static let smallest = 128 << 10
    /// The largest size the next file starts with.
    static let largestStart = 1 << 20
    /// An answer in under this time is quick, one that takes longer than `slow` is slow.
    static let quick: TimeInterval = 0.75
    static let slow: TimeInterval = 2.5
    /// The log gets a new size after a change, but no more than one record in this time.
    static let recordPause: TimeInterval = 5

    /// The size a piece was cut with.
    struct Cut: Equatable, Sendable {
        let size: Int
        /// False when the size is fixed (for example over the cable). Its answer changes nothing.
        let follows: Bool
    }

    private let steps: [Int]
    let connections: Int
    private let fixed: Bool
    private let key: String?
    private let memory: NXPieceMemory
    private let lock = NSLock()
    private var at: Int
    /// Full pieces of the current size answered quickly, one after the other.
    private var inRow = 0
    private var followed = false
    private var lastCut: Int
    private var recorded: (size: Int, at: TimeInterval)?

    /// `top` is the plan's size and `connections` its number of connections. `key` names the PC, the way and the direction.
    init(top: Int, connections: Int, fixed: Bool, key: String? = nil, memory: NXPieceMemory = .shared,
         now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        var steps: [Int] = []
        var size = Self.smallest
        while size < top {
            steps.append(size)
            size *= 2
        }
        steps.append(max(top, 1))
        self.steps = steps
        self.connections = max(connections, 1)
        self.fixed = fixed
        self.key = key
        self.memory = memory
        let start = min(memory.size(for: key, now: now) ?? 0, Self.largestStart)
        at = steps.lastIndex { $0 <= start } ?? 0
        lastCut = steps[steps.count - 1]
    }

    /// The size of the next piece. Over the cable, and with a fixed size, it is the plan's.
    func cut(onWiFi: Bool) -> Cut {
        lock.withLock {
            let follows = onWiFi && !fixed
            if follows { followed = true }
            lastCut = follows ? steps[at] : steps[steps.count - 1]
            return Cut(size: lastCut, follows: follows)
        }
    }

    /// The size used last, for the records.
    var last: Int { lock.withLock { lastCut } }

    /// Whether the log gets a record of this size (NX083-03): for the first piece of a file, and then after a change.
    func isNews(_ size: Int, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            if let recorded, recorded.size == size || now - recorded.at < Self.recordPause { return false }
            recorded = (size, now)
            return true
        }
    }

    /// A piece of `bytes` was answered `seconds` after its request was sent. Only pieces cut with the current size count, and
    /// only their first try. A short piece, the last one of a file or of a gap, can make pieces smaller but never larger.
    func answered(_ cut: Cut, bytes: Int, seconds: TimeInterval, attempt: Int) {
        lock.withLock {
            guard cut.follows, attempt == 1, cut.size == steps[at] else { return }
            if seconds > Self.slow { return move(to: 0) }
            guard bytes >= cut.size else { return }
            guard seconds < Self.quick else { inRow = 0; return }
            inRow += 1
            if inRow >= connections { move(to: at + 1) }
        }
    }

    /// A piece got no answer within its time limit: back to the smallest size.
    func noAnswer(_ cut: Cut, attempt: Int) {
        lock.withLock {
            guard cut.follows, attempt == 1, cut.size == steps[at] else { return }
            move(to: 0)
        }
    }

    /// Whether a piece of `bytes` is larger than the pieces cut now. Then it isn't sent again as a whole.
    func isTooLarge(_ bytes: Int, onWiFi: Bool) -> Bool {
        lock.withLock { onWiFi && !fixed && bytes > steps[at] }
    }

    /// The file has ended: the next one in this direction to the same PC can start with this size.
    func finish(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let size: Int? = lock.withLock { followed ? steps[at] : nil }
        if let size { memory.keep(size, for: key, now: now) }
    }

    /// After every change the counting starts again. Called with the lock held.
    private func move(to step: Int) {
        at = min(max(step, 0), steps.count - 1)
        inRow = 0
    }
}

/// The last size with each PC over each way in each direction, since the app started. A file that follows within a minute starts with it.
final class NXPieceMemory: @unchecked Sendable {
    static let shared = NXPieceMemory()
    static let life: TimeInterval = 60
    private let lock = NSLock()
    private var sizes: [String: (size: Int, at: TimeInterval)] = [:]

    /// Nil for a PC without an identity: its files start with the smallest size. Build 84: each way has a size of its own.
    static func key(peer: String?, link: CompanionLink, direction: String) -> String? {
        guard let peer, !peer.isEmpty else { return nil }
        return peer + "|" + link.rawValue + "|" + direction
    }

    func keep(_ size: Int, for key: String?, now: TimeInterval) {
        guard let key else { return }
        lock.withLock { sizes[key] = (size, now) }
    }

    func size(for key: String?, now: TimeInterval) -> Int? {
        guard let key, let kept = lock.withLock({ sizes[key] }), now - kept.at <= Self.life else { return nil }
        return kept.size
    }
}

/// The parts of a file still to be asked for. Each connection cuts its next piece here once it is free.
final class NXPieceQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var missing: [USBByteRanges.Span]

    init(_ missing: [USBByteRanges.Span]) { self.missing = missing.filter { $0.end > $0.start } }

    var isEmpty: Bool { lock.withLock { missing.isEmpty } }

    /// The next piece, `size` bytes at most.
    func next(_ size: Int) -> USBByteRanges.Span? {
        lock.withLock {
            guard let first = missing.first else { return nil }
            let end = min(first.start + Int64(max(size, 1)), first.end)
            if end == first.end { missing.removeFirst() } else { missing[0] = USBByteRanges.Span(start: end, end: first.end) }
            return USBByteRanges.Span(start: first.start, end: end)
        }
    }

    /// A piece that got no answer comes next, in smaller pieces.
    func putBack(_ piece: USBByteRanges.Span) {
        lock.withLock { missing.insert(piece, at: 0) }
    }
}


// MARK: - Build 83 (section 6): shared in-flight byte budget and default engine plan (moved from removed TransferTuning.swift)

final class NXByteBudget: @unchecked Sendable {
    static let defaultCap = 64 << 20
    static let shared = NXByteBudget(cap: defaultCap)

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

/// Default per-file piece plan backed by `NXByteBudget.shared`.
final class NXTransferPlan: @unchecked Sendable {
    let chunk: Int
    let workers: Int
    private let budget: NXByteBudget
    private let lock = NSLock()
    private var heldNow = 0
    private(set) var memoryPeak = 0

    init(chunk: Int, workers: Int, budget: NXByteBudget = .shared) {
        self.chunk = chunk
        self.workers = workers
        self.budget = budget
    }

    func hold(_ bytes: Int) async throws -> Int {
        guard bytes > 0 else { return 0 }
        budget.charge(bytes)
        let peak: Int = lock.withLock {
            heldNow += bytes
            if heldNow > memoryPeak { memoryPeak = heldNow }
            return memoryPeak
        }
        NXRunFacts.shared.memory(peak: peak)
        return bytes
    }

    func release(_ bytes: Int) {
        guard bytes > 0 else { return }
        budget.release(bytes)
        lock.withLock { heldNow = max(0, heldNow - bytes) }
    }
}
