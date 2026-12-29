import Foundation

/// Build 75 (NX075-04): the byte ranges a receiver has written, sorted and merged, as `[start, end)`.
/// The same rules as the Companion's `ByteRanges`.
struct USBByteRanges: Equatable {
    struct Span: Equatable {
        let start: Int64
        let end: Int64
    }

    private(set) var spans: [Span] = []

    mutating func add(_ start: Int64, _ end: Int64) {
        guard end > start else { return }
        let all = (spans + [Span(start: start, end: end)]).sorted { $0.start < $1.start }
        var merged: [Span] = []
        for span in all {
            if let last = merged.last, span.start <= last.end {
                merged[merged.count - 1] = Span(start: last.start, end: max(last.end, span.end))
            } else {
                merged.append(span)
            }
        }
        spans = merged
    }

    var covered: Int64 { spans.reduce(0) { $0 + $1.end - $1.start } }

    /// Every byte of a file of `size` bytes is here.
    func isComplete(size: Int64) -> Bool { size == 0 || spans == [Span(start: 0, end: size)] }

    /// Build 83, part 2: how many bytes of `[start, end)` were already recorded.
    func overlap(_ start: Int64, _ end: Int64) -> Int64 {
        guard end > start else { return 0 }
        var total: Int64 = 0
        for span in spans {
            if span.end <= start { continue }
            if span.start >= end { break }
            total += min(span.end, end) - max(span.start, start)
        }
        return total
    }

    /// Build 83, part 2: records a piece that is about to leave and returns how many of its bytes
    /// had already left before, so "Sent again" ignores bytes leaving for the first time after a break.
    mutating func recordSend(offset: Int64, count: Int) -> Int64 {
        guard count > 0 else { return 0 }
        let end = offset + Int64(count)
        let resent = overlap(offset, end)
        add(offset, end)
        return resent
    }

    var json: [[Int64]] { spans.map { [$0.start, $0.end] } }

    /// The ranges of a file of `size` bytes still to send.
    func missing(size: Int64) -> [Span] {
        var out: [Span] = []
        var at: Int64 = 0
        for span in spans {
            if span.start >= size { break }
            if span.start > at { out.append(Span(start: at, end: span.start)) }
            at = max(at, span.end)
        }
        if at < size { out.append(Span(start: at, end: size)) }
        return out
    }

    init() {}

    /// Reads `received_ranges` as the Companion and this app send them; nil when malformed.
    init?(json: [[Int64]]) {
        for pair in json {
            guard pair.count == 2, pair[0] >= 0, pair[1] >= pair[0] else { return nil }
            add(pair[0], pair[1])
        }
    }
}

/// Build 75 (NX075-04): uploads from the PC that arrive in pieces (`/_nx_usb/upload/*`).
///
/// An upload is open while pieces arrive, in any order and on several connections. It is published
/// only when every byte is here, after the staged copy is synced and read back. How it ended is
/// remembered for 10 minutes, so a commit whose answer was lost is confirmed, never written twice.
/// This class holds only the bookkeeping; the server does the file work.
final class USBResumableUploads: @unchecked Sendable {
    static let receiptLife: TimeInterval = 600
    static let maxReceipts = 512
    static let maxOpen = 16
    /// An open upload nobody writes to for this long is dropped and its staged copy deleted.
    static let idleLife: TimeInterval = 3600
    /// The largest single piece the server takes.
    static let maxPiece: Int64 = 64 << 20

    final class Session {
        let id: String
        let stage: URL
        let destination: URL
        let path: String
        let size: Int64
        let overwrite: Bool
        /// The destination's version when the upload was approved; nil when it did not exist.
        let approved: String?
        /// The request's scope, depth and version, checked again just before publishing.
        let query: [String: String]
        /// Kept alive for the upload's life (the folder's access and its progress line).
        let holds: [AnyObject]
        fileprivate(set) var received = USBByteRanges()
        fileprivate var writers = 0
        fileprivate var committing = false
        fileprivate(set) var abortRequested = false
        fileprivate var touched: Date

        init(id: String, stage: URL, destination: URL, path: String, size: Int64, overwrite: Bool,
             approved: String?, query: [String: String], holds: [AnyObject] = [], now: Date = Date()) {
            self.id = id
            self.stage = stage
            self.destination = destination
            self.path = path
            self.size = size
            self.overwrite = overwrite
            self.approved = approved
            self.query = query
            self.holds = holds
            self.touched = now
        }
    }

    struct Status: Equatable {
        /// "open", "committing", "committed" or "aborted".
        let state: String
        let expectedSize: Int64
        let received: USBByteRanges
        let commitSHA256: String?

        var json: [String: Any] {
            ["state": state, "expected_size": expectedSize, "received_ranges": received.json,
             "confirmed_bytes": received.covered, "commit_sha256": commitSHA256 ?? NSNull()]
        }
    }

    enum Refusal: Error, Equatable {
        case unknown, outOfRange, busy
    }

    enum CommitStart {
        /// Already published with this digest: answer from the receipt.
        case receipt(size: Int64, sha256: String)
        /// Already published, with another digest.
        case mismatch
        /// Stopped before it was published.
        case stopped
        /// Bytes are missing; the upload stays open.
        case missing(Int64)
        /// A piece is still being written or another commit runs.
        case busy
        case proceed(Session)
        case unknown
    }

    private struct End {
        let committed: Bool
        let size: Int64
        let sha256: String?
        let at: Date
    }

    private let lock = NSLock()
    private var sessions: [String: Session] = [:]
    private var ended: [String: End] = [:]
    private let clock: () -> Date

    init(clock: @escaping () -> Date = Date.init) {
        self.clock = clock
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// Adds an upload. False when too many are open. Returns the idle uploads it dropped, whose staged
    /// copies the caller deletes.
    func open(_ session: Session) -> (opened: Bool, dropped: [Session]) {
        lock.withLock {
            let now = clock()
            let idle = sessions.values.filter { !$0.committing && $0.writers == 0 && now.timeIntervalSince($0.touched) > Self.idleLife }
            for s in idle {
                sessions[s.id] = nil
                remember(s.id, committed: false, size: s.size, sha256: nil, now: now)
            }
            guard sessions[session.id] == nil, ended[session.id] == nil, sessions.count < Self.maxOpen else {
                return (false, idle)
            }
            sessions[session.id] = session
            return (true, idle)
        }
    }

    /// Starts writing `length` bytes at `offset`. Every call that succeeds is ended with `endWrite`.
    func beginWrite(id: String, offset: Int64, length: Int64) -> Result<Session, Refusal> {
        lock.withLock {
            guard let s = sessions[id] else { return .failure(.unknown) }
            guard offset >= 0, length > 0, length <= Self.maxPiece,
                  offset <= s.size, length <= s.size - offset else { return .failure(.outOfRange) }
            guard !s.committing, !s.abortRequested else { return .failure(.busy) }
            s.writers += 1
            s.touched = clock()
            return .success(s)
        }
    }

    /// Only the bytes that reached the staged file count as received.
    func endWrite(_ session: Session, offset: Int64, written: Int64) {
        lock.withLock {
            session.writers -= 1
            session.touched = clock()
            if written > 0 { session.received.add(offset, offset + written) }
        }
    }

    func status(id: String) -> Status? {
        lock.withLock {
            if let s = sessions[id] {
                if s.committing {
                    var all = USBByteRanges()
                    all.add(0, s.size)
                    return Status(state: "committing", expectedSize: s.size, received: all, commitSHA256: nil)
                }
                return Status(state: "open", expectedSize: s.size, received: s.received, commitSHA256: nil)
            }
            prune(now: clock())
            guard let end = ended[id] else { return nil }
            var got = USBByteRanges()
            if end.committed { got.add(0, end.size) }
            return Status(state: end.committed ? "committed" : "aborted", expectedSize: end.size,
                          received: got, commitSHA256: end.sha256)
        }
    }

    func beginCommit(id: String, sha256: String) -> CommitStart {
        lock.withLock {
            prune(now: clock())
            if let end = ended[id] {
                guard end.committed, let sha = end.sha256 else { return .stopped }
                return sha.caseInsensitiveCompare(sha256) == .orderedSame ? .receipt(size: end.size, sha256: sha) : .mismatch
            }
            guard let s = sessions[id] else { return .unknown }
            guard !s.committing, s.writers == 0 else { return .busy }
            guard s.received.isComplete(size: s.size) else { return .missing(s.size - s.received.covered) }
            s.committing = true
            return .proceed(s)
        }
    }

    /// Ends a commit: the upload is closed and remembered as published (with its digest) or stopped.
    func finishCommit(_ session: Session, sha256: String?) {
        lock.withLock {
            sessions[session.id] = nil
            remember(session.id, committed: sha256 != nil, size: session.size, sha256: sha256, now: clock())
        }
    }

    /// True when a commit running for this upload was asked to stop; it then publishes nothing.
    func shouldStop(_ session: Session) -> Bool { lock.withLock { session.abortRequested } }

    /// Stops an upload. An open one is closed and returned so its staged copy can be deleted; one being
    /// committed is only flagged, and the commit cleans up. Nil when there is nothing to stop.
    func abort(id: String) -> (session: Session, closed: Bool)? {
        lock.withLock {
            guard let s = sessions[id] else { return nil }
            s.abortRequested = true
            guard !s.committing else { return (s, false) }
            if s.writers == 0 {
                sessions[id] = nil
                remember(id, committed: false, size: s.size, sha256: nil, now: clock())
                return (s, true)
            }
            // A piece is still being written: its writer sees the flag and the commit is refused.
            return (s, false)
        }
    }

    /// Build 75 review (MED-04): stops every upload when the server stops. Returns the ones closed now, whose
    /// staged copies the caller deletes; one still being written or committed closes when that ends.
    func drainAll() -> [Session] {
        lock.withLock {
            var closed: [Session] = []
            let now = clock()
            for (id, s) in sessions {
                s.abortRequested = true
                guard !s.committing, s.writers == 0 else { continue }
                sessions[id] = nil
                remember(id, committed: false, size: s.size, sha256: nil, now: now)
                closed.append(s)
            }
            return closed
        }
    }

    /// Closes an upload stopped while a piece was being written, once that write has ended.
    func closeIfStopped(_ session: Session) -> Bool {
        lock.withLock {
            guard session.abortRequested, !session.committing, session.writers == 0, sessions[session.id] === session else { return false }
            sessions[session.id] = nil
            remember(session.id, committed: false, size: session.size, sha256: nil, now: clock())
            return true
        }
    }

    private func prune(now: Date) {
        ended = ended.filter { now.timeIntervalSince($0.value.at) < Self.receiptLife }
    }

    private func remember(_ id: String, committed: Bool, size: Int64, sha256: String?, now: Date) {
        prune(now: now)
        if ended.count >= Self.maxReceipts, let oldest = ended.min(by: { $0.value.at < $1.value.at })?.key {
            ended[oldest] = nil
        }
        ended[id] = End(committed: committed, size: size, sha256: sha256, at: now)
    }
}
