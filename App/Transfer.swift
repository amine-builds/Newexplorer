import Foundation
import CryptoKit
import Security

struct Shelf {
    let id = UUID()
    let from: Location
    let items: [Entry]
    var move = false
    // The folders of items picked from a search inside subfolders.
    var homes: [String: Location] = [:]

    func removing(_ deleted: [Entry], at location: Location) -> Shelf? {
        let ids = Set(deleted.map(\.id))
        let kept = items.filter { !ids.contains($0.id) || !(homes[$0.id] ?? from).sameContainer(as: location) }
        if kept.count == items.count { return self }
        guard !kept.isEmpty else { return nil }
        let live = Set(kept.map(\.id))
        return Shelf(from: from, items: kept, move: move, homes: homes.filter { live.contains($0.key) })
    }

    var canCut: Bool {
        !items.isEmpty && items.allSatisfy {
            Transfer.canMove(from: homes[$0.id] ?? from) && ($0.placeRole ?? .rootItem) == .rootItem
        }
    }

    // The items a failed, cancelled or stopped paste didn't finish; nil when none are left.
    func remaining(after finished: Int) -> Shelf? {
        guard finished > 0 else { return self }
        let rest = Array(items.dropFirst(finished))
        guard !rest.isEmpty else { return nil }
        let ids = Set(rest.map(\.id))
        return Shelf(from: from, items: rest, move: move, homes: homes.filter { ids.contains($0.key) })
    }
}

enum ConflictChoice { case replace, keepBoth, skip, stop }

// Thrown when the person chooses Stop in the name conflict question.
struct TransferStopped: Error {}

// Shared with a running transfer: bytes finished so far and the Cancel flag.
final class TransferMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let parent: TransferMeter?
    private var done: Int64 = 0
    private var movedBytes: Int64 = 0
    private var stopped = false
    /// Build 75 (NX075-09): when the first and the last payload byte went through (system uptime), and how
    /// many times the transfer waited for its route to come back, for the `transfer_timing` record.
    private var firstAt: TimeInterval?
    private var lastAt: TimeInterval?
    /// Build 83 (repair 2.4): wait clock runs ONLY while bytes are expected (in-flight piece, transferring, or reconnecting).
    /// Non-transfer time (conflict prompts, batch pause, preparing, verifying, between items) clears `waitAnchor` to nil.
    private var waitAnchor: TimeInterval?
    private var maxWait: TimeInterval = 0
    private var hadWaitClock = false
    private var waits = 0
    private var handed: Int64 = 0
    private static let tokenLock = NSLock()
    private static var globalPieceToken: UInt64 = 0
    private var activePieces: [UInt64: TimeInterval] = [:]
    private var curTimeoutMs: Int64 = 0
    private var curPieceBytes: Int = 0
    private var curConnections: Int = 0
    private var operationID: String?
    /// Build 85: what `done` will be when the item that is running has arrived, and when the free space was looked at last.
    private var itemEnd: Int64?
    private var spaceAt: TimeInterval?
    /// Build 86: the question of a copy that began at home, for this meter and each one below it.
    private var choice: AwayChoice?
    var away: AwayChoice? {
        get { lock.withLock { choice } ?? parent?.away }
        set { lock.withLock { choice = newValue } }
    }
    init(parent: TransferMeter? = nil) { self.parent = parent }
    /// Associates this meter with the active transfer operation so URLSession callbacks can mark the first byte.
    func setOperation(_ id: String?) {
        lock.lock()
        operationID = id
        lock.unlock()
    }
    func add(_ bytes: Int64, transferred: Bool = true, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        var markOp: String?
        var becameFirst = false
        lock.lock()
        done += bytes
        if transferred {
            movedBytes += bytes
            if bytes > 0 {
                if firstAt == nil {
                    firstAt = now
                    becameFirst = true
                    markOp = operationID
                }
                if !checking {
                    if let anchor = waitAnchor {
                        let gap = max(now - anchor, 0)
                        if gap > maxWait { maxWait = gap }
                    }
                    waitAnchor = now
                    hadWaitClock = true
                }
                lastAt = now
            }
        }
        lock.unlock()
        if becameFirst {
            NXRunFacts.shared.firstByte(id: markOp ?? NXDiagnostics.operation)
        }
    }
    /// Build 76 (NX076-01) & Build 83 (repair 2.4): starts the transfer phase and wait clock when bytes begin leaving.
    func sending(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        var markOp: String?
        var becameFirst = false
        lock.lock()
        if firstAt == nil {
            firstAt = now
            becameFirst = true
            markOp = operationID
        }
        if !checking, waitAnchor == nil {
            waitAnchor = now
            hadWaitClock = true
        }
        lock.unlock()
        if becameFirst {
            NXRunFacts.shared.firstByte(id: markOp ?? NXDiagnostics.operation)
        }
        parent?.sending(now: now)
    }
    /// Build 83 (repair 2.4): stops the wait clock when entering non-transfer time (prompt, pause, preparing,
    /// comparing, or between items) so non-transfer time never inflates `maxWaitMs` or triggers `stall_10s`.
    func pauseWaitClock() {
        lock.lock()
        waitAnchor = nil
        lock.unlock()
        parent?.pauseWaitClock()
    }
    var byteTimes: (first: TimeInterval?, last: TimeInterval?, waits: Int) {
        lock.lock(); defer { lock.unlock() }
        return (firstAt, lastAt, waits)
    }
    var bytes: Int64 { lock.lock(); defer { lock.unlock() }; return done }
    var transferredBytes: Int64 { lock.lock(); defer { lock.unlock() }; return movedBytes }
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var isCancelled: Bool {
        lock.lock()
        let local = stopped
        lock.unlock()
        return local || (parent?.isCancelled == true)
    }
    func check() throws { if isCancelled { throw CancellationError() } }
    /// Build 75 (NX075-05): the transfer lost its route to the PC and waits for the cable or Wi-Fi to come
    /// back (at most 60 seconds). Cancel still stops it. Set on this meter and every meter it reports to.
    private var waitingForRoute = false
    func setReconnecting(_ on: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        if on && !waitingForRoute { waits += 1 }
        waitingForRoute = on
        if on && !checking && waitAnchor == nil {
            waitAnchor = now
            hadWaitClock = true
        }
        lock.unlock()
        parent?.setReconnecting(on, now: now)
    }
    var isReconnecting: Bool { lock.lock(); defer { lock.unlock() }; return waitingForRoute }
    /// Build 75 (NX075-08) & Build 83 (repair 2.4): verifying stops the wait clock so comparing never counts as a stall.
    private var checking = false
    func setVerifying(_ on: Bool) {
        lock.lock()
        checking = on
        waitAnchor = nil
        lock.unlock()
        parent?.setVerifying(on)
    }
    var isVerifying: Bool { lock.lock(); defer { lock.unlock() }; return checking }
    /// Build 83 (section 2): true while copying directly on the PC (shows "On the PC" and records kind `on_pc`).
    /// Build 84: a move inside the PC too.
    private var onPCActive = false
    private var didOnPC = false
    private var didRelay = false
    func setOnPC(_ on: Bool) {
        lock.lock()
        onPCActive = on
        if on { didOnPC = true } else { didRelay = true }
        lock.unlock()
        parent?.setOnPC(on)
    }
    var isOnPC: Bool { lock.lock(); defer { lock.unlock() }; return onPCActive }
    var ranOnPCOnly: Bool { lock.lock(); defer { lock.unlock() }; return didOnPC && !didRelay }
    /// Build 83 (section 5, rule 4): O(1) counters for 5 s progress and 1 s incident ring snapshots.
    func addHanded(_ bytes: Int64) {
        guard bytes > 0 else { return }
        lock.lock(); handed += bytes; lock.unlock()
        parent?.addHanded(bytes)
    }
    func beginPiece(size: Int, timeout: TimeInterval, connections: Int,
                    now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> UInt64 {
        let token: UInt64 = Self.tokenLock.withLock {
            Self.globalPieceToken &+= 1
            return Self.globalPieceToken
        }
        recordBeginPiece(token: token, size: size, timeout: timeout, connections: connections, now: now)
        return token
    }
    private func recordBeginPiece(token: UInt64, size: Int, timeout: TimeInterval, connections: Int, now: TimeInterval) {
        lock.lock()
        activePieces[token] = now
        curPieceBytes = size
        curTimeoutMs = Int64((max(timeout, 0) * 1000).rounded())
        curConnections = connections
        // Build 83 (repair 2.4): asking for the first piece starts the wait clock too (including downloads before first byte).
        if !checking && waitAnchor == nil {
            waitAnchor = now
            hadWaitClock = true
        }
        lock.unlock()
        parent?.recordBeginPiece(token: token, size: size, timeout: timeout, connections: connections, now: now)
    }
    func endPiece(_ token: UInt64) {
        lock.lock(); activePieces.removeValue(forKey: token); lock.unlock()
        parent?.endPiece(token)
    }
    func diagnosticSnapshot(now: TimeInterval = ProcessInfo.processInfo.systemUptime)
        -> (handedBytes: Int64, inFlight: Int, oldestMs: Int64, timeoutMs: Int64, pieceBytes: Int, connections: Int, currentWaitMs: Int64, maxWaitMs: Int64) {
        lock.lock(); defer { lock.unlock() }
        let oldest = activePieces.values.min().map { Int64((max(now - $0, 0) * 1000).rounded()) } ?? 0
        let activeWaitSec: TimeInterval = (!checking ? waitAnchor.map { max(now - $0, 0) } : nil) ?? 0
        let bestWaitSec = max(maxWait, activeWaitSec)
        return (
            handedBytes: handed,
            inFlight: activePieces.count,
            oldestMs: oldest,
            timeoutMs: curTimeoutMs,
            pieceBytes: curPieceBytes,
            connections: curConnections,
            currentWaitMs: Int64((activeWaitSec * 1000).rounded()),
            maxWaitMs: hadWaitClock ? Int64((bestWaitSec * 1000).rounded()) : 0
        )
    }
    // Forwards Cancel without double-counting staging bytes when the upload step reports its own progress.
    func cancellationOnly() -> TransferMeter { TransferMeter(parent: self) }

    /// Build 85: how many bytes the item that is running still brings, when that is known (a folder of a PC is measured beside the copy).
    var stillToCome: Int64? { lock.withLock { itemEnd.map { max(0, $0 - done) } } }
    func setItemEnd(_ bytes: Int64?) { lock.withLock { itemEnd = bytes } }
    /// iOS takes a while to say what is free, so for small files it is asked every three seconds.
    func looksAtSpace(for bytes: Int64, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            guard bytes >= 20_000_000 || now - (spaceAt ?? -10) >= 3 else { return false }
            spaceAt = now
            return true
        }
    }
}

// Turns the running total a transfer callback reports into the bytes added since the last call.
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Int64 = 0
    func delta(to total: Int64) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let delta = max(total - last, 0)
        last = max(total, last)
        return delta
    }
}

struct TransferHooks {
    var meter = TransferMeter()
    // Asked when the name already exists. Without it the copy fails, as a single Paste did before.
    var resolve: (@MainActor (String) async -> ConflictChoice)?
    // Asked instead of `resolve` for a file clash on a PC running NewExplorer, so the question can leave
    // Replace out and say why. Without it `resolve` is asked, and a Replace that can't be done stops.
    var resolveClash: (@MainActor (ClashQuestion) async -> ConflictChoice)?
    /// Build 84: asked instead of `resolve` on a network drive. The list that the question is based on goes along with it.
    var resolveListed: (@MainActor (ListedClash) async -> ConflictChoice)?
    /// Build 87: told right before each of these questions: size and date of both. Only words, nothing is decided by them.
    var sides: (@MainActor (NameSides) -> Void)?
    // Replace all: the revision this final name had when Replace all was chosen, or nil when the name
    // wasn't approved then. Never refreshed after the choice.
    var approvedRevision: (@MainActor (String) -> String?)?
    // Build 75 (NX075-02, F-09): one listing of each Companion destination folder per transfer.
    var listings: DestinationListings?
    /// Build 84: the names that this copy has written on a network drive itself.
    var written: WrittenNames?
    /// Build 84: a Replace on a server has left names that the person has to know. Without it the app's own notice says them.
    var replaced: (@Sendable (String, ReplaceEnd) -> Void)?

    func tell(_ name: String) -> ((ReplaceEnd) -> Void)? {
        replaced.map { replaced in { replaced(name, $0) } }
    }
}

/// Build 84: collects what `TransferHooks.replaced` tells.
final class ReplacedNames: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [(name: String, end: ReplaceEnd)] = []
    func add(_ name: String, _ end: ReplaceEnd) { lock.withLock { names.append((name, end)) } }
    var all: [(name: String, end: ReplaceEnd)] { lock.withLock { names } }
}

/// A name in a destination folder, as the transfer needs it.
struct ListedName: Sendable, Equatable {
    let name: String
    let isFolder: Bool
    /// Build 84: everything that the server has told about it.
    var look: ServerLook? = nil
}
extension ListedName {
    init(_ entry: Entry) { self.init(name: entry.name, isFolder: entry.isFolder, look: entry.look ?? ServerLook(entry)) }
}

/// Build 84: a name that is taken in a folder on a network drive (SMB, SFTP, another WebDAV server than the PC).
struct ListedClash: Sendable {
    let name: String
    /// What the copy brings: a file or a folder.
    let isFolder: Bool
    /// The folder as it was right before the question, without the names that this copy has written itself.
    let rows: [ListedName]
    /// On SMB `Letter.pdf` and `letter.pdf` are the same name.
    let ignoresCase: Bool

    private func row(_ name: String) -> ListedName? {
        rows.first { ignoresCase ? $0.name.caseInsensitiveCompare(name) == .orderedSame : $0.name == name }
    }
    /// "Replace all" was tapped on `earlier`. It goes on for this name only when the very same thing already stood in that list.
    func isCovered(by earlier: ListedClash) -> Bool {
        guard let now = row(name), let then = earlier.row(name), now.isFolder == isFolder, let look = now.look, let old = then.look else { return false }
        return look.isCertainlySame(as: old)
    }
}

/// Build 84: another item with a name that this copy has just written itself always gets a question of its own.
final class WrittenNames: @unchecked Sendable {
    private let lock = NSLock()
    private var names: Set<String> = []
    private static func key(_ name: String, _ ignoresCase: Bool) -> String { ignoresCase ? name.lowercased() : name }
    func add(_ name: String, ignoresCase: Bool) { _ = lock.withLock { names.insert(Self.key(name, ignoresCase)) } }
    func contains(_ name: String, ignoresCase: Bool) -> Bool { lock.withLock { names.contains(Self.key(name, ignoresCase)) } }
}

/// Build 75 (NX075-02, F-09): the destination folders a transfer has listed. A batch of 500 files into
/// one Companion folder lists it once, and each name written is added, instead of 500 listings.
/// Only Companion folders use it: their uploads never replace by accident (create-only unless the
/// person chose Replace), so a name added by someone else meanwhile is refused, never overwritten,
/// and the transfer then lists the folder again and asks.
actor DestinationListings {
    private var folders: [String: [ListedName]] = [:]
    private(set) var listCount = 0

    static func key(_ session: WebDAVSession, _ path: String) -> String {
        "\(ObjectIdentifier(session).hashValue)|\(WebDAVSession.normalizePath(path))"
    }
    func rows(_ key: String) -> [ListedName]? { folders[key] }
    func store(_ key: String, _ rows: [ListedName]) {
        listCount += 1
        folders[key] = rows
    }
    func add(_ key: String, _ row: ListedName) {
        guard var rows = folders[key] else { return }
        rows.removeAll { $0.name == row.name }
        rows.append(row)
        folders[key] = rows
    }
    func forget(_ key: String) { folders[key] = nil }
}

/// Set once a transfer step has written to the destination, so it is never repeated.
final class WriteMark: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var serverCopy = false
    var written: Bool { lock.lock(); defer { lock.unlock() }; return value }
    var usedServerCopy: Bool { lock.lock(); defer { lock.unlock() }; return serverCopy }
    func mark() { lock.lock(); value = true; lock.unlock() }
    func setServerCopy(_ on: Bool) { lock.lock(); serverCopy = on; lock.unlock() }
}

/// Build 87: what "Name already exists" says about the two, as far as it is known.
struct NameSides: Sendable, Equatable {
    struct Side: Sendable, Equatable {
        var kind = ServerLook.Kind.file
        var bytes: Int64?
        var date: Date?

        init(_ entry: Entry) { self.init(kind: entry.isFolder ? .folder : .file, bytes: entry.bytes, date: entry.date) }
        /// What a server has told about it.
        init(_ row: ListedName) {
            self.init(kind: row.look?.kind ?? (row.isFolder ? .folder : .file), bytes: row.look?.size, date: row.look?.date.map(Date.init(timeIntervalSince1970:)))
        }
        init(kind: ServerLook.Kind = .file, bytes: Int64? = nil, date: Date? = nil) {
            self.kind = kind
            self.bytes = bytes
            self.date = date
        }
        /// A file on this iPhone.
        init(at url: URL) {
            let all = try? Files.fm.attributesOfItem(atPath: url.path)
            let type = all?[.type] as? FileAttributeType
            self.init(kind: type == .typeDirectory ? .folder : type == .typeSymbolicLink ? .link : .file,
                      bytes: (all?[.size] as? NSNumber)?.int64Value, date: all?[.modificationDate] as? Date)
        }
        /// "1.2 MB · 3 Jan 2027 at 14:05". A folder has no size of its own.
        var text: String {
            let size: String? = switch kind {
            case .folder: "Folder"
            case .link: "Link"
            case .file: bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            }
            let known = [size, date.map { $0.formatted(date: .abbreviated, time: .shortened) }].compactMap { $0 }
            return known.isEmpty ? "Size and date aren’t known" : known.joined(separator: " · ")
        }
    }
    var new: Side
    var there: Side
}

// A name clash in a folder on the PC.
struct ClashQuestion: Sendable, Equatable {
    let name: String
    // Why Replace isn't offered for this name; nil when it is.
    var replaceUnavailable: String?
}

// What the destination held for one final name when Replace all was offered.
enum ReplaceBaselineState: Sendable, Equatable {
    case file(revision: String)
    case absent
    case unverifiable
}

// The checks behind earlier Replace all offers in one transfer, reused by later questions so the folder
// isn't listed again and no name is checked twice. A name the transfer has since written is marked
// unverifiable. A Replace all that was already chosen keeps its own copy and never sees later changes.
struct ReplaceBaselineMemo {
    // Whether the destination was listed; `rows` stays nil when the listing failed.
    var listed = false
    // Final name to "is a folder", from the listing.
    var rows: [String: Bool]?
    // Item id to its final name; nil when it has none.
    var names: [String: String?] = [:]
    var probes: [String: ReplaceBaselineState] = [:]

    mutating func written(_ id: String) {
        guard case let name?? = names[id] else { return }
        touched(name)
    }

    // A name the transfer is about to write or has written: later questions never approve it in advance.
    mutating func touched(_ name: String) {
        probes[name] = .unverifiable
        if rows != nil, rows?[name] == nil { rows?[name] = false }
    }
}

struct TransferUncertain: LocalizedError {
    var text = "The server did not confirm the final result. Check both locations before retrying."
    /// Build 84: where things are now, as far as the app has seen it.
    var names: [String] = []
    var errorDescription: String? { ([text] + names).joined(separator: " ") }
}

enum Transfer {
    @TaskLocal private static var original: [String:String]?
    @TaskLocal private static var revision: String?
    /// Build 83 (section 3, rule 5): tracks whether every Companion file fetched during this Transfer.run
    /// passed SHA-256 verification before `removeSource` may delete the original on a move.
    private final class DownloadVerificationState: @unchecked Sendable {
        private let lock = NSLock()
        private var verifiedCount = 0
        private var unverifiedCount = 0
        func record(verified: Bool) {
            lock.withLock {
                if verified { verifiedCount += 1 } else { unverifiedCount += 1 }
            }
        }
        var allVerified: Bool { lock.withLock { verifiedCount > 0 && unverifiedCount == 0 } }
    }
    @TaskLocal private static var downloadChecks: DownloadVerificationState?
    /// Build 84: the original of a move on a server as it was before the copy. Only that one may go at the end.
    @TaskLocal private static var before: ServerLook?

    private static func track(_ location: Location, source: Bool) {
        let log = NXDiagnostics.shared
        switch location {
        case .share: log.event(source ? "from_smb" : "to_smb")
        case .webdav: log.event(source ? "from_webdav" : "to_webdav")
        case .sftp: log.event(source ? "from_sftp" : "to_sftp")
        case .photos: log.event(source ? "from_photos" : "to_photos")
        case .archive: log.event("from_archive")
        default: log.event(source ? "from_disk" : "to_disk")
        }
    }

    // Copies one item and fails if its name already exists in the destination.
    static func copy(_ entry: Entry, from origin: Location, to destination: Location) async throws {
        try await run(entry, from: origin, to: destination, move: false, hooks: TransferHooks())
    }

    // Copies or moves one item. Returns false when it was skipped.
    @discardableResult
    static func run(_ entry: Entry, from origin: Location, to destination: Location, move: Bool, hooks: TransferHooks) async throws -> Bool {
        // Build 87: said before anything is copied.
        if let no = (move ? origin.whyNot(.all) : nil) ?? destination.whyNot(.add) { throw ExplorerError(no, why: .refused) }
        if move, !canMove(from: origin) {
            throw ExplorerError("Items in Photos, archives and picked files can only be copied.", why: .readOnly)
        }
        if move, case .place = origin, (entry.placeRole ?? .rootItem) != .rootItem {
            throw ExplorerError("App folders can only be copied, not moved.", why: .readOnly)
        }
        try hooks.meter.check()
        // Prefer a verified cable before the first byte, even on a one-piece copy.
        // The same router checks PC, session and root again at piece boundaries.
        for place in [origin, destination] {
            if case let .webdav(session, _) = place {
                await session.preferCableRoute(newRun: true)
                try hooks.meter.check()
            }
        }
        track(origin, source: true)
        track(destination, source: false)
        var snapshot: [String:String]?
        var version: String?
        if move, let source = diskSource(entry, origin) {
            let simple: Bool
            if case .folder(_, let folder) = destination {
                simple = Files.sameVolume(source, folder) && Files.storageArea(source) == Files.storageArea(folder)
            } else { simple = false }
            if !simple {
                let meter = hooks.meter
                snapshot = try await NXDiagnostics.detached { try Files.moveSnapshot(source, meter: meter) }.value
            }
        }
        if move, !entry.isFolder, case let .webdav(session, parent) = origin {
            version = try await session.revision(at: session.child(parent, try safeName(entry.name)))
        }
        let seen = move ? try await lookBefore(entry, origin) : nil, began = ProcessInfo.processInfo.systemUptime
        do {
            return try await $original.withValue(snapshot) {
                try await $revision.withValue(version) {
                    try await $before.withValue(seen) {
                        try await $downloadChecks.withValue(DownloadVerificationState()) {
                            try await perform(entry, from: origin, to: destination, move: move, hooks: hooks)
                        }
                    }
                }
            }
        } catch {
            guard await isRestart(error, since: began, [origin, destination], hooks.meter) else { throw error }
            throw ExplorerError(WebDAVSession.restartStoppedCopyMessage, why: .otherFolder)
        }
    }

    /// Build 84: did the connection break because NewExplorer Companion was started again on the PC?
    private static func isRestart(_ error: Error, since began: TimeInterval, _ places: [Location], _ meter: TransferMeter) async -> Bool {
        guard let code = (error as? URLError)?.code, code != .cancelled, !meter.isCancelled, !Task.isCancelled else { return false }
        for case let .webdav(session, _) in places {
            if session.foundRestart(since: began) { return true }
            if await session.wasStartedAgain() { return true }
        }
        return false
    }

    /// The folder of a location on a server where a file is deleted by what a look has told. A PC compares its own version.
    private static func serverFolder(_ location: Location) -> (any ServerFolder)? {
        switch location {
        case let .share(server, path): return SMBOperationDirectory(server: server, path: path)
        case let .sftp(session, path): return SFTPOperationDirectory(session: session, path: path)
        case let .webdav(session, path) where !session.capabilities.isCompanion: return WebDAVOperationDirectory(session: session, path: path)
        default: return nil
        }
    }

    /// The list that the person has chosen from has told it already.
    private static func lookBefore(_ entry: Entry, _ origin: Location) async throws -> ServerLook? {
        guard !entry.isFolder, let folder = serverFolder(origin) else { return nil }
        if let look = entry.look { return look }
        guard case let .thing(look) = try await folder.look(at: .here(try safeName(entry.name))),
              look.size == entry.bytes, look.date == entry.date?.timeIntervalSince1970 else { return nil }
        return look
    }

    private static func perform(_ entry: Entry, from origin: Location, to destination: Location, move: Bool, hooks: TransferHooks) async throws -> Bool {
        switch destination {
        case .selectedFiles: throw ExplorerError("Choose a destination folder before pasting.")
        case .archive: throw ExplorerError("Archives are read-only. Paste into a folder instead.", why: .readOnly)
        case let .folder(grant, folder):
            return try await toDisk(entry, from: origin, folder: folder, keep: grant, move: move, hooks: hooks)
        case let .place(place):
            guard let root = await Places.shared.root(place) else { throw ExplorerError("Open the top of \(place.title) before pasting there.") }
            return try await toDisk(entry, from: origin, folder: root.url, keep: root, move: move, hooks: hooks)
        case let .share(server, path):
            return try await toShare(entry, from: origin, server: server, path: path, move: move, hooks: hooks)
        case let .sftp(session, path):
            return try await toSFTP(entry, from: origin, session: session, path: path, move: move, hooks: hooks)
        case let .webdav(session, path):
            return try await toWebDAV(entry, from: origin, session: session, path: path, move: move, hooks: hooks)
        case let .photos(folder):
            try await toPhotos(entry, from: origin, folder: folder, move: move, hooks: hooks)
            return true
        }
    }

    static func canMove(from origin: Location) -> Bool {
        switch origin {
        case .folder, .place, .share, .sftp: return true
        case .webdav: return origin.allows == .all
        case .photos, .archive, .selectedFiles: return false
        }
    }

    // Stages the item in a temporary folder; used where the destination needs a local file first.
    static func prepare(_ entry: Entry, from origin: Location, in temporary: URL, meter: TransferMeter? = nil) async throws -> URL {
        try await produce(entry, from: origin, into: temporary, as: try await finalName(entry, from: origin), meter: meter ?? TransferMeter())
    }

    // A local file for sharing: the file itself when it is on disk, otherwise a temporary copy.
    static func localFile(_ entry: Entry, from origin: Location) async throws -> (url: URL, temporary: URL?) {
        if let source = diskSource(entry, origin) {
            if entry.inCloud { try await download(source, keep: origin) }
            return (source, nil)
        }
        let temporary = try origin.copyWorkspace()
        do { return (try await prepare(entry, from: origin, in: temporary), temporary) }
        catch { CopyCleanup.shared.discard(temporary); throw error }
    }

    // Bytes a transfer will move, when every item's size is known.
    static func plannedBytes(_ items: [Entry], from origin: Location, meter: TransferMeter? = nil) async -> Int64? {
        var total: Int64 = 0
        for item in items {
            guard !Task.isCancelled, meter?.isCancelled != true else { return nil }
            let bytes: Int64
            if !item.isFolder {
                guard let size = item.bytes else { return nil }
                bytes = size
            } else {
                switch origin {
                case .folder, .place:
                    guard let url = origin.fileURL(for: item),
                          let size = try? await NXDiagnostics.detached({ try withExtendedLifetime(origin) { try Files.measure(url, meter: meter) } }).value
                    else { return nil }
                    bytes = size.bytes
                case let .archive(ref, _):
                    guard let entries = try? await NXDiagnostics.detached({ try ref.items() }).value else { return nil }
                    var sum: Int64 = 0
                    for entry in entries where !entry.isFolder && entry.path.hasPrefix(item.id + "/") {
                        guard entry.size >= 0, entry.size <= Int64.max - sum else { return nil }
                        sum += entry.size
                    }
                    bytes = sum
                case let .webdav(session, parent):
                    // Only the single server-side request. Never walk a remote tree twice.
                    guard session.capabilities.isCompanion, session.capabilities.supportsMeasure,
                          WebDAVSettings.currentMode() == .auto, let name = try? safeName(item.name),
                          let size = try? await session.measure(atPath: session.child(parent, name)),
                          size.complete,
                          !Task.isCancelled, meter?.isCancelled != true else { return nil }
                    bytes = size.bytes
                default:
                    return nil
                }
            }
            guard bytes >= 0, bytes <= Int64.max - total else { return nil }
            total += bytes
        }
        return total
    }

    // MARK: Destinations

    private static func toDisk(_ entry: Entry, from origin: Location, folder: URL, keep: AnyObject, move: Bool, hooks: TransferHooks) async throws -> Bool {
        defer { withExtendedLifetime(keep) {} }
        let wanted = try await finalName(entry, from: origin)
        let source = diskSource(entry, origin)
        if let source {
            try Files.guardNotInside(source, folder)
            // Moving an item into the folder it is already in changes nothing.
            if move, Files.samePath(source.deletingLastPathComponent(), folder) { return false }
        }
        var name = wanted
        let target = folder.appendingPathComponent(wanted)
        let pinned = await hooks.approvedRevision?(wanted)
        var approved: String?
        if pinned != nil || Files.fm.fileExists(atPath: target.path) {
            let meter = hooks.meter
            let current = try? await NXDiagnostics.detached {
                try Files.read(folder) { parent in
                    try meter.check()
                    return try LocalRevision.read(parent.appendingPathComponent(wanted), visit: meter.check).token
                }
            }.value
            try meter.check()
            if let pinned, pinned != current { throw LocalRevision.refused }
            let question = ClashQuestion(name: wanted, replaceUnavailable: current == nil ? NXProblem.text(LocalRevision.refused, doing: .copy, at: .iphone) : nil)
            let choice: ConflictChoice
            if pinned != nil { choice = .replace }
            else {
                await hooks.sides?(NameSides(new: .init(entry), there: .init(at: target)))
                choice = try await clash(hooks, question)
            }
            switch choice {
            case .replace:
                guard let current else { throw LocalRevision.refused }
                approved = current
            case .keepBoth: name = Files.uniqueName(wanted, isFolder: entry.isFolder) { Files.fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
            case .skip: return false
            case .stop: throw TransferStopped()
            }
        }
        let expected = approved, replacing = approved != nil, finalName = name
        if replacing, let source {
            let target = folder.appendingPathComponent(name)
            // Replacing an item with itself changes nothing; replacing a folder that holds the item would lose it.
            if Files.samePath(source, target) { return false }
            if Files.isInside(source, target) { throw ExplorerError("“\(name)” can’t be replaced by an item that is inside it.") }
        }
        let meter = hooks.meter
        if let source {
            let inCloud = entry.inCloud
            let snapshot = original
            let fast = move && Files.sameVolume(source, folder) && Files.storageArea(source) == Files.storageArea(folder)
            let size = entry.bytes ?? 0
            try await NXDiagnostics.detached {
                try withExtendedLifetime(origin) {
                    if inCloud { try? Files.fm.startDownloadingUbiquitousItem(at: source) }
                    if fast {
                        try Files.move(source, into: folder, as: finalName, replacing: replacing, expected: expected)
                        meter.add(size, transferred: false)
                    } else {
                        try Files.copy(source, into: folder, as: finalName, replacing: replacing, meter: meter, expected: expected, moving: move)
                        if move {
                            guard let snapshot else { throw ExplorerError("Unable to verify the move. The source was kept.", why: .unverified) }
                            try Files.remove(source, ifUnchanged: snapshot, meter: meter)
                        }
                    }
                }
            }.value
            return true
        }
        // Archive copies can use private staging on our volume. Providers keep their own staging area.
        let staging = try origin.isArchive ? CopyCleanup.shared.archiveStage(in: folder) : Files.staging(in: folder)
        defer { CopyCleanup.shared.discard(staging) }
        if case let .archive(ref, _) = origin { try? CopyCleanup.shared.begin(staging, source: ref.url) }
        let produced = try await produce(entry, from: origin, into: staging, as: finalName, meter: meter, verify: true)
        try await NXDiagnostics.detached {
            if origin.isArchive { try meter.check() }
            try Files.publish(produced, into: folder, as: finalName, replacing: replacing, expected: expected)
        }.value
        if move { try await removeSource(entry, origin, meter: hooks.meter) }
        return true
    }

    private static func toShare(_ entry: Entry, from origin: Location, server: Share, path: String, move: Bool, hooks: TransferHooks) async throws -> Bool {
        let rawName = try await finalName(entry, from: origin)
        let shouldConvertHEIC: Bool
        let targetRawName: String
        if case .photos = origin, !entry.isFolder, MediaExportSettings.shouldConvertHEICToJPEG(),
           let converted = PhotosAccess.jpegConvertedName(rawName) {
            shouldConvertHEIC = true
            targetRawName = converted
        } else {
            shouldConvertHEIC = false
            targetRawName = rawName
        }
        let wanted = try windowsName(targetRawName)
        try HiddenNames.refuse(wanted)
        // The item's path when it is on this same computer and shared folder, even through the other pane's connection.
        var item: String?
        if case let .share(source, sourcePath) = origin, await Share.samePlace(source, server) {
            let here = server.child(sourcePath, try safeName(entry.name))
            if move {
                // Moving an item into the folder it is already in changes nothing.
                if Share.samePath(sourcePath, path) { return false }
                if Share.samePath(path, here) || Share.isInside(path, here) {
                    throw ExplorerError("A folder can’t be moved into itself.")
                }
            }
            item = here
        }
        let existingRows = try await server.entries(path, duringACopy: true)
        let existing = existingRows.map(\.name)
        let folder = SMBOperationDirectory(server: server, path: path)
        func taken(_ name: String) -> Bool {
            existing.contains { $0.caseInsensitiveCompare(name) == .orderedSame } || OperationRecovery.shared.isPromised(name, in: folder)
        }
        var name = wanted
        var replacing = false
        // What the question is about.
        let there = existingRows.first { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
        if let there {
            await hooks.sides?(NameSides(new: .init(entry), there: .init(there)))
            switch try await ask(hooks, wanted, for: entry, among: existingRows.map(ListedName.init), in: folder) {
            case .replace:
                if there.isFolder != entry.isFolder { throw ExplorerError("A file and folder cannot replace one another.") }
                replacing = true
            case .keepBoth: name = Files.uniqueName(wanted, isFolder: entry.isFolder, taken: taken)
            case .skip: return false
            case .stop: throw TransferStopped()
            }
        }
        let asked = replacing ? there?.look : nil, tell = hooks.tell(name)
        let final = server.child(path, name)
        if replacing, let item {
            // Replacing an item with itself changes nothing; replacing a folder that holds the item would lose it.
            if Share.samePath(item, final) { return false }
            if Share.isInside(item, final) { throw ExplorerError("“\(name)” can’t be replaced by an item that is inside it.") }
        }
        hooks.written?.add(name, ignoresCase: true)
        // On the same share a move is a rename on the computer: no download and upload.
        if move, let item {
            try hooks.meter.check()
            try await OperationRecovery.shared.move(item, to: name, replacing: asked, listedAs: replacing ? there?.name : nil, in: folder, tell: tell)
            hooks.meter.add(entry.bytes ?? 0, transferred: false)
            return true
        }
        // Files on disk upload directly; other items get a temporary local copy first.
        let temporary = try origin.copyWorkspace()
        defer { CopyCleanup.shared.discard(temporary) }
        let local: URL
        if let source = diskSource(entry, origin) {
            if entry.inCloud { try await download(source, keep: origin) }
            local = source
        } else if shouldConvertHEIC {
            let exported = try await produce(entry, from: origin, into: temporary, as: rawName, meter: hooks.meter.cancellationOnly(), verify: true)
            let jpegURL = temporary.appendingPathComponent(name)
            try await NXDiagnostics.detached(priority: .userInitiated) {
                try PhotosAccess.convertHEICToJPEG(exported, to: jpegURL)
            }.value
            try? Files.fm.removeItem(at: exported)
            local = jpegURL
        } else {
            local = try await produce(entry, from: origin, into: temporary, as: name, meter: hooks.meter.cancellationOnly(), verify: true)
        }
        // Open a dedicated SMB transfer connection when available so browsing the share stays responsive during bulk uploads.
        let (txBackend, ownedSession) = (try? await server.backend.openTransferSession()) ?? (server.backend, false)
        defer { if ownedSession { Task { try? await txBackend.disconnect() } } }
        try await OperationRecovery.shared.arrive(name, replacing: asked, listedAs: replacing ? there?.name : nil, in: folder, tell: tell) { stage, sent in
            try await withExtendedLifetimeAsync(origin) {
                try await upload(local, server: server, path: server.child(path, stage), meter: hooks.meter, backend: txBackend, sent: sent)
            }
        }
        if move { try await removeSource(entry, origin, meter: hooks.meter) }
        return true
    }

    private static func toSFTP(_ entry: Entry, from origin: Location, session: SFTPSession, path: String, move: Bool, hooks: TransferHooks) async throws -> Bool {
        let wanted = try safeName(try await finalName(entry, from: origin))
        try HiddenNames.refuse(wanted)
        var sameServerItem: String?
        if case let .sftp(sourceSession, sourcePath) = origin,
           (sourceSession === session || (sourceSession.host.caseInsensitiveCompare(session.host) == .orderedSame
                                          && sourceSession.port == session.port && sourceSession.user == session.user)) {
            let here = session.child(sourcePath, try safeName(entry.name))
            if move {
                if SFTPSession.samePath(sourcePath, path) { return false }
                if SFTPSession.samePath(path, here) || SFTPSession.isInside(path, here) {
                    throw ExplorerError("A folder can’t be moved into itself.")
                }
            }
            sameServerItem = here
        }
        let existingRows = try await session.entries(path)
        let existing = existingRows.map(\.name)
        let folder = SFTPOperationDirectory(session: session, path: path)
        func taken(_ candidate: String) -> Bool { existing.contains(candidate) || OperationRecovery.shared.isPromised(candidate, in: folder) }
        var name = wanted
        var replacing = false
        // What the question is about.
        let there = existingRows.first { $0.name == wanted }
        if let there {
            await hooks.sides?(NameSides(new: .init(entry), there: .init(there)))
            switch try await ask(hooks, wanted, for: entry, among: existingRows.map(ListedName.init), in: folder) {
            case .replace:
                if existingRows.contains(where: { $0.name.caseInsensitiveCompare(wanted) == .orderedSame && $0.isFolder != entry.isFolder }) {
                    throw ExplorerError("A file and folder cannot replace one another.")
                }
                replacing = true
            case .keepBoth: name = Files.uniqueName(wanted, isFolder: entry.isFolder, taken: taken)
            case .skip: return false
            case .stop: throw TransferStopped()
            }
        }
        let asked = replacing ? there?.look : nil, tell = hooks.tell(name)
        let finalPath = session.child(path, name)
        if replacing, let sameServerItem {
            if SFTPSession.samePath(sameServerItem, finalPath) { return false }
            if SFTPSession.isInside(sameServerItem, finalPath) {
                throw ExplorerError("“\(name)” can’t be replaced by an item that is inside it.")
            }
        }
        hooks.written?.add(name, ignoresCase: false)
        if move, let sameServerItem {
            try hooks.meter.check()
            if replacing {
                try await OperationRecovery.shared.move(sameServerItem, to: name, replacing: asked, in: folder, tell: tell)
            } else {
                try await OperationRecovery.shared.takeAlong(.path(sameServerItem), to: name, in: folder) {
                    try await session.rename(at: sameServerItem, to: finalPath)
                }
            }
            hooks.meter.add(entry.bytes ?? 0, transferred: false)
            return true
        }
        let temporary = try origin.copyWorkspace()
        defer { CopyCleanup.shared.discard(temporary) }
        let local: URL
        if let source = diskSource(entry, origin) {
            if entry.inCloud { try await download(source, keep: origin) }
            local = source
        } else {
            local = try await produce(entry, from: origin, into: temporary, as: name, meter: hooks.meter.cancellationOnly(), verify: true)
        }
        try await withExtendedLifetimeAsync(origin) {
            try await uploadSFTP(local, session: session, path: finalPath, replacing: replacing, meter: hooks.meter, asked: asked, tell: tell)
        }
        if move { try await removeSource(entry, origin, meter: hooks.meter) }
        return true
    }

    private static func toWebDAV(_ entry: Entry, from origin: Location, session: WebDAVSession, path: String, move: Bool, hooks: TransferHooks) async throws -> Bool {
        guard session.capabilities.isCompanion else {
            let rows = try await session.entries(path, meter: hooks.meter).map(ListedName.init)
            return try await toWebDAVOnce(entry, from: origin, session: session, path: path, move: move, hooks: hooks,
                                          existingRows: rows, mark: WriteMark()).done
        }
        let listings = hooks.listings
        let key = listings.map { _ in DestinationListings.key(session, path) }
        func listed(fresh: Bool) async throws -> [ListedName] {
            if !fresh, let listings, let key, let rows = await listings.rows(key) { return rows }
            let rows = try await session.entries(path, meter: hooks.meter).map(ListedName.init)
            if let listings, let key { await listings.store(key, rows) }
            return rows
        }
        let cached: Bool
        if let listings, let key {
            cached = await listings.rows(key) != nil
        } else {
            cached = false
        }
        let mark = WriteMark()
        do {
            let result = try await toWebDAVOnce(entry, from: origin, session: session, path: path, move: move, hooks: hooks,
                                                existingRows: try await listed(fresh: false), mark: mark)
            if let listings, let key, let written = result.written { await listings.add(key, written) }
            return result.done
        } catch {
            // A listing from earlier in the batch (`cached`) or before a PC-side copy (`mark.usedServerCopy`)
            // may be out of date: when the PC refused the name and nothing was written, list once more and ask.
            // A direct upload after a fresh listing must not re-ask when a file arrives mid-upload (Build 73 R1).
            guard (cached || mark.usedServerCopy), !mark.written, !hooks.meter.isCancelled, error is NameTakenOnServer else {
                if let listings, let key { await listings.forget(key) }
                throw error
            }
            if let listings, let key { await listings.forget(key) }
            NXDiagnostics.shared.event("listing_refreshed")
            let result = try await toWebDAVOnce(entry, from: origin, session: session, path: path, move: move, hooks: hooks,
                                                existingRows: try await listed(fresh: true), mark: mark)
            if let listings, let key, let written = result.written { await listings.add(key, written) }
            return result.done
        }
    }

    private static func toWebDAVOnce(_ entry: Entry, from origin: Location, session: WebDAVSession, path: String, move: Bool,
                                     hooks: TransferHooks, existingRows: [ListedName],
                                     mark: WriteMark) async throws -> (done: Bool, written: ListedName?) {
        let wanted = try safeName(try await finalName(entry, from: origin))
        try HiddenNames.refuse(wanted)
        var sameServerItem: String?
        if case let .webdav(sourceSession, sourcePath) = origin, await sourceSession.samePC(as: session) {
            let here = session.child(sourcePath, try safeName(entry.name))
            if move {
                if WebDAVSession.samePath(sourcePath, path) { return (false, nil) }
                if WebDAVSession.samePath(path, here) || WebDAVSession.isInside(path, here) {
                    throw ExplorerError("A folder can’t be moved into itself.")
                }
            }
            sameServerItem = here
        }
        let existing = Set(existingRows.map(\.name))
        let folder = WebDAVOperationDirectory.forCopy(session, path)
        func taken(_ candidate: String) -> Bool { existing.contains(candidate) }
        func free(_ candidate: String) -> Bool { !existing.contains(candidate) && !OperationRecovery.shared.isPromised(candidate, in: folder) }
        var name = wanted
        var replacing = false
        var approved: String?
        // Build 84: what the question is about, for a folder and for a file on another server than the PC.
        var asked: ServerLook?
        /// Build 87: size and date of both, for the question.
        func tellSides() async {
            if let there = existingRows.first(where: { $0.name == wanted }) { await hooks.sides?(NameSides(new: .init(entry), there: .init(there))) }
        }
        // A file going to a PC running NewExplorer: Replace is bound to the file the person saw.
        // A file moved within the PC is bound to it too, below. Folders keep their own backup renames.
        let guarded = !entry.isFolder && !(move && sameServerItem != nil) && session.capabilities.isCompanion
        if guarded {
            let pinned = await hooks.approvedRevision?(wanted)
            var question: ClashQuestion?
            var current: String?
            if !session.capabilities.supportsDestRevision {
                if taken(wanted) {
                    question = ClashQuestion(name: wanted, replaceUnavailable: ReplaceWords.needsUpdate(wanted))
                }
            } else if taken(wanted) || pinned != nil {
                try hooks.meter.check()
                // Only a real 404 means nothing is there; anything else can't be verified.
                let probe = try? await session.destinationRevision(at: session.child(path, wanted))
                try hooks.meter.check()
                if let pinned {
                    // Replace all approved this file: it must still be the very same file.
                    guard case let .file(revision)? = probe, revision.caseInsensitiveCompare(pinned) == .orderedSame else {
                        NXDiagnostics.shared.event("replace_refused_before_upload")
                        throw ReplaceRefused(name: wanted)
                    }
                    replacing = true
                    approved = pinned
                } else {
                    switch probe {
                    case let .file(revision)?:
                        current = revision
                        question = ClashQuestion(name: wanted)
                    case .missing?:
                        break // gone before the question: a create-only upload that never replaces
                    case nil:
                        let folder = existingRows.contains { $0.name == wanted && $0.isFolder }
                        question = ClashQuestion(name: wanted, replaceUnavailable: folder
                            ? "A folder named “\(wanted)” is already there, so a file can’t replace it."
                            : "NewExplorer couldn’t check “\(wanted)” on the PC, so Replace is off for it.")
                    }
                }
            }
            // Build 86: from outside nothing on the PC is replaced. Build 87: nor where the PC lets this iPhone only add.
            if let no = session.rules.whyNot(.all) { question?.replaceUnavailable = no }
            if let question {
                await tellSides()
                switch try await clash(hooks, question) {
                case .replace:
                    replacing = true
                    approved = current
                case .keepBoth: name = Files.uniqueName(wanted, isFolder: entry.isFolder) { !free($0) }
                case .skip: return (false, nil)
                case .stop: throw TransferStopped()
                }
            }
            if replacing && session.capabilities.supportsDestRevision && approved == nil {
                throw ExplorerError("Could not verify the file on the PC.", why: .unverified)
            }
        } else if taken(wanted) {
            // Build 83 (second review): a file moved within the PC replaces only the file that was there when it was asked.
            let bound = move && sameServerItem != nil && !entry.isFolder && session.capabilities.isCompanion
                && session.capabilities.supportsDestRevision
            if bound, case let .file(revision)? = try? await session.destinationRevision(at: session.child(path, wanted)) {
                approved = revision
            }
            if !bound { asked = try await folder.whatIsThere(wanted, asked: existingRows.first { $0.name == wanted }?.look) }
            try hooks.meter.check()
            await tellSides()
            let choice: ConflictChoice
            if let question = questionWithoutReplace(wanted, session.rules) { choice = try await clash(hooks, question) }
            else if session.capabilities.isCompanion { choice = try await ask(hooks, wanted) }
            else { choice = try await ask(hooks, wanted, for: entry, among: existingRows, in: folder) }
            switch choice {
            case .replace:
                if existingRows.contains(where: { $0.name.caseInsensitiveCompare(wanted) == .orderedSame && $0.isFolder != entry.isFolder }) {
                    throw ExplorerError("A file and folder cannot replace one another.")
                }
                if bound && approved == nil { throw ExplorerError("Could not verify the file on the PC.", why: .unverified) }
                replacing = true
            case .keepBoth: name = Files.uniqueName(wanted, isFolder: entry.isFolder) { !free($0) }
            case .skip: return (false, nil)
            case .stop: throw TransferStopped()
            }
        }
        if replacing, let no = session.rules.whyNot(.all) { throw ExplorerError(no, why: .refused) }
        // Fixed from here: the name and the revision the person approved are never refreshed.
        let approvedRevision = replacing ? approved : nil
        if !replacing { asked = nil }
        let tell = hooks.tell(name)
        let finalPath = session.child(path, name)
        if replacing, let sameServerItem {
            if WebDAVSession.samePath(sameServerItem, finalPath) { return (false, nil) }
            if WebDAVSession.isInside(sameServerItem, finalPath) {
                throw ExplorerError("“\(name)” can’t be replaced by an item that is inside it.")
            }
        }
        hooks.written?.add(name, ignoresCase: folder.ignoresCase)
        if move, let sameServerItem {
            try hooks.meter.check()
            mark.mark()
            if let approvedRevision {
                try await session.moveOnPC(from: sameServerItem, to: finalPath, expectedRevision: approvedRevision, sourceRevision: revision)
            } else if !replacing, session.capabilities.isCompanion {
                try await OperationRecovery.shared.takeAlong(.path(sameServerItem), to: name, in: folder) {
                    try await session.moveOnPC(from: sameServerItem, to: finalPath, expectedRevision: nil)
                }
            } else {
                // Also into a free name: another server has to give a clear yes, or the app looks what has become of it.
                try await OperationRecovery.shared.move(sameServerItem, to: name, replacing: asked, in: folder, tell: tell)
            }
            hooks.meter.add(entry.bytes ?? 0, transferred: false)
            return (true, ListedName(name: name, isFolder: entry.isFolder))
        }
        // Build 83 (section 2): a copy between two folders on the same Companion stays on the PC.
        if !move, let sameServerItem, session.capabilities.isCompanion, session.capabilities.supportsServerCopy {
            if !entry.isFolder {
                if !replacing || approvedRevision != nil {
                    hooks.meter.setOnPC(true)
                    mark.setServerCopy(true)
                    do {
                        try await session.serverCopyFile(from: sameServerItem, to: finalPath, replacing: replacing,
                                                         expectedRevision: approvedRevision, knownSize: entry.bytes,
                                                         meter: hooks.meter)
                        mark.mark()
                        return (true, ListedName(name: name, isFolder: false))
                    } catch is ServerCopyUnavailable {
                        mark.setServerCopy(false)
                        hooks.meter.setOnPC(false)
                    }
                } else {
                    hooks.meter.setOnPC(false)
                }
            } else if !replacing {
                hooks.meter.setOnPC(true)
                try await serverCopyFolder(from: sameServerItem, to: finalPath, session: session,
                                           meter: hooks.meter, mark: mark)
                return (true, ListedName(name: name, isFolder: true))
            } else {
                // Rule 5: Replace of a folder stays on today's backup-rename upload path.
                hooks.meter.setOnPC(false)
            }
        }
        let temporary = try origin.copyWorkspace()
        defer { CopyCleanup.shared.discard(temporary) }
        let local: URL
        if let source = diskSource(entry, origin) {
            if entry.inCloud { try await download(source, keep: origin) }
            local = source
        } else {
            local = try await produce(entry, from: origin, into: temporary, as: name, meter: hooks.meter.cancellationOnly(), verify: true)
        }
        // A folder upload writes as it goes, so it is never repeated. A file upload to the Companion is staged
        // and published only whole, so a file the PC refused because its name was taken can be tried again.
        if entry.isFolder { mark.mark() }
        try await withExtendedLifetimeAsync(origin) {
            try await uploadWebDAV(local, session: session, path: finalPath, replacing: replacing, meter: hooks.meter,
                                   expectedRevision: approvedRevision, asked: asked, tell: tell)
        }
        mark.mark()
        if move { try await removeSource(entry, origin, meter: hooks.meter) }
        return (true, ListedName(name: name, isFolder: entry.isFolder))
    }

    // Called under a single coordinated read. Unknown volume semantics are
    // treated conservatively. Canonically equivalent Swift keys always collide.
    static func localBaseline(_ names: [String], in folder: URL, excluding current: String?,
                              caseSensitive: Bool, known: [String: ReplaceBaselineState],
                              meter: TransferMeter, visitLimit: Int = 2048) throws -> [String: ReplaceBaselineState] {
        func key(_ name: String) -> String {
            caseSensitive ? name : name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        var first: [String: String] = [:], result: [String: ReplaceBaselineState] = [:]
        if let current { first[key(current)] = current }
        for name in names {
            try meter.check()
            let k = key(try safeName(name))
            if let earlier = first[k] {
                if earlier != current { result[earlier] = .unverifiable }
                result[name] = .unverifiable
            } else { first[k] = name }
        }
        // Bound only the speculative folder walks. Never approve a shallow
        // digest. A folder outside the budget gets its own checked prompt.
        var remaining = visitLimit
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        for name in names where result[name] == nil {
            try meter.check()
            if let previous = known[name] { result[name] = previous; continue }
            do {
                let revision = try LocalRevision.read(folder.appendingPathComponent(name)) {
                    try meter.check()
                    guard remaining > 0, ProcessInfo.processInfo.systemUptime < deadline else { throw LocalRevision.refused }
                    remaining -= 1
                }
                result[name] = .file(revision: revision.token)
            } catch {
                try meter.check()
                result[name] = .unverifiable
            }
        }
        return result
    }

    // The destination revisions for Replace all, recorded before a question that offers it.
    // nil when the destination doesn't check revisions (other servers keep their behaviour), or when
    // the transfer was cancelled: no lookup starts after Cancel. `memo` keeps the listing and the checks
    // for the next question, so a name is listed and checked at most once per transfer.
    static func replaceBaseline(_ items: [(Entry, Location)], to destination: Location, meter: TransferMeter,
                                memo: inout ReplaceBaselineMemo, excluding current: String? = nil) async -> [String: ReplaceBaselineState]? {
        if case let .place(place) = destination, let root = await Places.shared.root(place) {
            return await replaceBaseline(items, to: .folder(root, root.url), meter: meter, memo: &memo, excluding: current)
        }
        if case let .folder(grant, folder) = destination {
            defer { withExtendedLifetime(grant) {} }
            var names: [String] = []
            for (entry, origin) in items {
                if meter.isCancelled || Task.isCancelled { return nil }
                guard let name = try? await finalName(entry, from: origin) else { continue }
                names.append(name)
                memo.names[entry.id] = name
            }
            let known = memo.probes
            let result = try? await NXDiagnostics.detached { [names] in
                try Files.read(folder) { parent in
                    let sensitive = (try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
                        .volumeSupportsCaseSensitiveNames ?? false
                    return try localBaseline(names, in: parent, excluding: current, caseSensitive: sensitive,
                                             known: known, meter: meter)
                }
            }.value
            if meter.isCancelled || Task.isCancelled { return nil }
            // A failed coordinated read grants no automatic replacements.
            guard let result else { return [:] }
            for (name, state) in result { memo.probes[name] = state }
            return result
        }
        guard case let .webdav(session, path) = destination,
              session.capabilities.isCompanion, session.capabilities.supportsDestRevision else { return nil }
        if meter.isCancelled { return nil }
        if !memo.listed {
            let listing = try? await session.entries(path, meter: meter)
            if meter.isCancelled { return nil }
            memo.listed = true
            // Indexed by name; a name listed twice keeps its first row, as the earlier search did.
            memo.rows = listing.map { rows in
                var byName: [String: Bool] = [:]
                for row in rows where byName[row.name] == nil { byName[row.name] = row.isFolder }
                return byName
            }
        }
        // No listing: nothing is approved, so every clash gets its own question.
        guard let rows = memo.rows else { return [:] }
        var result: [String: ReplaceBaselineState] = [:]
        for (entry, origin) in items where !entry.isFolder {
            if meter.isCancelled { return nil }
            let name: String
            if let known = memo.names[entry.id] {
                guard let known else { continue }
                name = known
            } else {
                let raw = try? await finalName(entry, from: origin)
                let safe = raw.flatMap { try? safeName($0) }
                memo.names[entry.id] = .some(safe)
                if meter.isCancelled { return nil }
                guard let safe else { continue }
                name = safe
            }
            // Two items with one final name: neither is approved in advance.
            guard result[name] == nil else { result[name] = .unverifiable; continue }
            guard let isFolder = rows[name] else { result[name] = .absent; continue }
            if isFolder { result[name] = .unverifiable; continue }
            if let known = memo.probes[name] { result[name] = known; continue }
            let probe = try? await session.destinationRevision(at: session.child(path, name))
            if meter.isCancelled { return nil }
            let state: ReplaceBaselineState
            if case let .file(revision)? = probe { state = .file(revision: revision) } else { state = .unverifiable }
            memo.probes[name] = state
            result[name] = state
        }
        return result
    }

    private static func toPhotos(_ entry: Entry, from origin: Location, folder: PhotoFolder?, move: Bool, hooks: TransferHooks) async throws {
        guard !entry.isFolder else { throw ExplorerError("Choose a single image or video to import into Photos.") }
        // Photos imports from the app's own temporary folder; on the same volume that copy is a clone.
        let temporary = try origin.copyWorkspace()
        defer { CopyCleanup.shared.discard(temporary) }
        let local = try await produce(entry, from: origin, into: temporary, as: try await finalName(entry, from: origin), meter: hooks.meter, verify: true)
        try await PhotosAccess.importFile(local, into: folder)
        if move { try await removeSource(entry, origin, meter: hooks.meter) }
    }

    // MARK: Sources

    private static func diskSource(_ entry: Entry, _ origin: Location) -> URL? {
        switch origin {
        case .folder, .selectedFiles, .place: return origin.fileURL(for: entry)
        default: return nil
        }
    }

    private static func finalName(_ entry: Entry, from origin: Location) async throws -> String {
        if case .photos = origin { return try safeName(PhotosAccess.exportFileName(entry)) }
        return try safeName(entry.name)
    }

    // Writes the item into a local folder under the given name.
    private static func produce(_ entry: Entry, from origin: Location, into folder: URL, as name: String, meter: TransferMeter, verify: Bool = false) async throws -> URL {
        let output = folder.appendingPathComponent(try safeName(name))
        switch origin {
        case .folder, .selectedFiles, .place:
            guard let url = origin.fileURL(for: entry) else { throw ExplorerError("Select this file again in Files.", why: .noAccess) }
            let inCloud = entry.inCloud
            try await NXDiagnostics.detached {
                try withExtendedLifetime(origin) {
                    // A coordinated read waits for iCloud to download the file.
                    if inCloud { try? Files.fm.startDownloadingUbiquitousItem(at: url) }
                    try Files.read(url) { try Files.copyTree($0, to: output, clone: Files.sameVolume($0, folder), meter: meter) }
                }
            }.value
            return output
        case let .share(server, path):
            let (txBackend, owned) = (try? await server.backend.openTransferSession()) ?? (server.backend, false)
            defer { if owned { Task { try? await txBackend.disconnect() } } }
            try await download(entry, server: server, from: path, to: output, meter: meter, backend: txBackend)
            return output
        case let .sftp(session, path):
            try await downloadSFTP(entry, session: session, from: path, to: output, meter: meter)
            return output
        case let .webdav(session, path):
            try await downloadWebDAV(entry, session: session, from: path, to: output, meter: meter, verify: verify)
            return output
        case .photos:
            guard !entry.isFolder else { throw ExplorerError("Open the Photos folder and select the items to copy.") }
            let exported = try await PhotosAccess.export(entry, into: folder, meter: meter)
            meter.add(Int64((try? exported.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
            return try rename(exported, to: output)
        case let .archive(ref, _):
            let unpacked = try await NXDiagnostics.detached { try ArchiveTools.unpack(entry, from: ref, into: folder, meter: meter) }.value
            let finished = try rename(unpacked, to: output)
            try? CopyCleanup.shared.finished(folder, only: finished, meter: meter)
            return finished
        }
    }

    private static func rename(_ item: URL, to target: URL) throws -> URL {
        if item.lastPathComponent == target.lastPathComponent { return item }
        try Files.fm.moveItem(at: item, to: target)
        return target
    }

    private static func removeSource(_ entry: Entry, _ origin: Location, meter: TransferMeter) async throws {
        try meter.check()
        NXDiagnostics.shared.event("verify_before_remove", bytes: meter.bytes)
        func verify(_ rows: [Entry]) throws {
            try meter.check()
            // Network listings can filter children. Recursive delete would also remove the
            // invisible ones. Same-server renames never come through this fallback.
            guard !entry.isFolder, let current = rows.first(where: { $0.name == entry.name }),
                  !current.isFolder, current.bytes == entry.bytes, current.date == entry.date,
                  entry.bytes != nil, entry.date != nil || revision != nil else {
                NXDiagnostics.shared.event("source_kept")
                throw ExplorerError("Copied, but could not verify every source item. The original was kept. Verify both locations.", why: .unverified)
            }
        }
        if let folder = serverFolder(origin) {
            // Build 84: only a file, only the one from before the copy, and once. Another WebDAV server has to name a strong version for
            // that. After an unclear answer nothing more is sent.
            let name = try safeName(entry.name)
            var end = ServerReplace.SourceEnd.kept
            if !entry.isFolder, let before {
                end = try await Task.detached { try await ServerReplace.removeSource(name, like: before, at: folder) }.value
            }
            switch end {
            case .gone: return
            case .notSure: throw TransferUncertain(text: ReplaceWords.originalMayStay(name))
            case .kept:
                NXDiagnostics.shared.event("source_kept")
                throw ExplorerError("Copied, but could not verify every source item. The original was kept. Verify both locations.", why: .unverified)
            }
        }
        switch origin {
        case let .webdav(session, path):
            if session.capabilities.isCompanion && session.capabilities.supportsSHA256 && !(downloadChecks?.allVerified ?? false) {
                NXDiagnostics.shared.event("source_kept")
                throw ExplorerError("Copied, but could not verify every source item. The original was kept. Verify both locations.", why: .unverified)
            }
            try verify(try await session.entries(path, meter: meter))
            try await session.remove(atPath: session.child(path, try safeName(entry.name)), revision: revision)
        default:
            guard let source = diskSource(entry, origin) else { return }
            guard let snapshot = original else { throw ExplorerError("Unable to verify the move. The original was kept.", why: .unverified) }
            try await NXDiagnostics.detached { try withExtendedLifetime(origin) { try Files.remove(source, ifUnchanged: snapshot, meter: meter) } }.value
        }
    }

    private static func download(_ url: URL, keep: Location) async throws {
        try await NXDiagnostics.detached {
            try withExtendedLifetime(keep) {
                try? Files.fm.startDownloadingUbiquitousItem(at: url)
                try Files.read(url) { _ in }
            }
        }.value
    }

    private static func ask(_ hooks: TransferHooks, _ name: String) async throws -> ConflictChoice {
        guard let resolve = hooks.resolve else { throw ExplorerError("“\(name)” already exists. Choose a different folder.", why: .nameTaken) }
        return await resolve(name)
    }

    /// Build 84: on a network drive.
    private static func ask(_ hooks: TransferHooks, _ name: String, for entry: Entry, among rows: [ListedName],
                            in folder: any ServerFolder) async throws -> ConflictChoice {
        guard let resolve = hooks.resolveListed else { return try await ask(hooks, name) }
        let ignoresCase = folder.ignoresCase
        return await resolve(ListedClash(name: name, isFolder: entry.isFolder, rows: rows.filter {
            hooks.written?.contains($0.name, ignoresCase: ignoresCase) != true
        }, ignoresCase: ignoresCase))
    }

    /// Build 86: a folder is there already, and from outside nothing on the PC is replaced. So the question offers Keep both, Skip and Stop,
    /// as it does for a file, and the other folders are still copied. Nil: it is asked as before. Build 87: the same where the PC lets this
    /// iPhone only add.
    static func questionWithoutReplace(_ name: String, _ rules: PCRules) -> ClashQuestion? {
        rules.whyNot(.all).map { ClashQuestion(name: name, replaceUnavailable: $0) }
    }

    private static func clash(_ hooks: TransferHooks, _ question: ClashQuestion) async throws -> ConflictChoice {
        let choice: ConflictChoice
        if let resolveClash = hooks.resolveClash { choice = await resolveClash(question) }
        else { choice = try await ask(hooks, question.name) }
        if choice == .replace, let reason = question.replaceUnavailable { throw ExplorerError(reason) }
        return choice
    }

    private static func withExtendedLifetimeAsync<T>(_ value: T, _ body: () async throws -> Void) async throws {
        defer { withExtendedLifetime(value) {} }
        try await body()
    }

    /// Build 85: the free space on this iPhone. Tests give their own.
    @TaskLocal static var freeSpace: @Sendable (URL) -> Int64? = { ArchiveTools.availableBytes(at: $0) }

    /// What doesn't fit on this iPhone isn't begun. Without a size, or when iOS doesn't say what is free, the copy goes on as before.
    static func needsSpace(_ entry: Entry, at output: URL, meter: TransferMeter) throws {
        guard let bytes = entry.bytes, bytes > 0, meter.looksAtSpace(for: bytes), let free = freeSpace(output.deletingLastPathComponent()) else { return }
        func words(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        if bytes > free {
            throw ExplorerError("There is not enough free space on this iPhone for “\(entry.name)”: it needs \(words(bytes)), and \(words(free)) are free.", why: .phoneFull)
        }
        if let left = meter.stillToCome, left > free {
            throw ExplorerError("There is not enough free space on this iPhone: this copy still needs \(words(left)), and \(words(free)) are free.", why: .phoneFull)
        }
    }

    // MARK: SFTP transfers

    static func downloadSFTP(_ entry: Entry, session: SFTPSession, from parent: String, to output: URL, meter: TransferMeter) async throws {
        try meter.check()
        let remotePath = session.child(parent, try safeName(entry.name))
        if entry.isFolder {
            try Files.fm.createDirectory(at: output, withIntermediateDirectories: false)
            for child in try await session.entries(remotePath) {
                try await downloadSFTP(child, session: session, from: remotePath,
                                       to: output.appendingPathComponent(try safeName(child.name)), meter: meter)
            }
        } else {
            guard !Files.fm.fileExists(atPath: output.path) else { throw ExplorerError("Two filenames would collide locally.", why: .nameTaken) }
            try needsSpace(entry, at: output, meter: meter)
            try await session.downloadFile(atPath: remotePath, to: output, meter: meter)
        }
    }

    private static func uploadSFTP(_ url: URL, session: SFTPSession, path: String, replacing: Bool, meter: TransferMeter, isRoot: Bool = true,
                                   asked: ServerLook? = nil, tell: ((ReplaceEnd) -> Void)? = nil) async throws {
        try meter.check()
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .ubiquitousItemDownloadingStatusKey]
        let rawName = url.lastPathComponent
        if let realName = Directory.cloudStubName(rawName) {
            let realURL = url.deletingLastPathComponent().appendingPathComponent(realName)
            try await NXDiagnostics.detached {
                try? Files.fm.startDownloadingUbiquitousItem(at: realURL)
                try Files.read(realURL) { _ in }
            }.value
            try await uploadSFTP(realURL, session: session, path: path, replacing: replacing, meter: meter, isRoot: isRoot, asked: asked, tell: tell)
            return
        }
        let info = try url.resourceValues(forKeys: keys)
        if info.isSymbolicLink == true {
            if isRoot { throw ExplorerError("Uploading symbolic links is unsupported.", why: .unsupported) }
            return
        }
        if info.isDirectory == true {
            if replacing && isRoot {
                let parent = (SFTPSession.normalizePath(path) as NSString).deletingLastPathComponent
                let name = (SFTPSession.normalizePath(path) as NSString).lastPathComponent
                let folder = SFTPOperationDirectory(session: session, path: parent)
                let approved = try await folder.whatIsThere(name, asked: asked)
                try await OperationRecovery.shared.arrive(name, replacing: approved, in: folder, prefix: ".NX-dir-", tell: tell) { stage, _ in
                    try await uploadSFTP(url, session: session, path: session.child(parent, stage), replacing: false, meter: meter, isRoot: false)
                }
                return
            }
            try await session.createDirectory(atPath: path)
            let children = try Files.fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
            var seen = Set<String>()
            let realChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) == nil }
            let stubChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) != nil }
            for child in realChildren + stubChildren {
                let childRaw = child.lastPathComponent
                if HiddenNames.isLeftOut(childRaw) { continue }
                let logicalName = Directory.cloudStubName(childRaw) ?? childRaw
                guard seen.insert(logicalName).inserted else { continue }
                try await uploadSFTP(child, session: session, path: session.child(path, try safeName(logicalName)),
                                     replacing: false, meter: meter, isRoot: false)
            }
        } else if info.isRegularFile == true {
            if info.ubiquitousItemDownloadingStatus == .notDownloaded {
                try await NXDiagnostics.detached {
                    try? Files.fm.startDownloadingUbiquitousItem(at: url)
                    try Files.read(url) { _ in }
                }.value
            }
            try await session.uploadFile(at: url, toPath: path, replacing: replacing, meter: meter, asked: asked, inNewFolder: !isRoot, tell: tell)
        } else if isRoot {
            throw ExplorerError("Unsupported file type.", why: .unsupported)
        }
    }

    // MARK: WebDAV & Companion transfers

    /// Build 83 (section 2, rule 6): reads the complete source listing tree BEFORE creating the first destination
    /// folder (so a folder copied into itself never grows forever), then creates folders and copies files on the PC.
    private static func serverCopyFolder(from sourceFolder: String, to destinationFolder: String,
                                         session: WebDAVSession, meter: TransferMeter, mark: WriteMark) async throws {
        var subfolders: [String] = []
        var files: [(source: String, relative: String, bytes: Int64?)] = []
        var queue: [(source: String, relative: String)] = [(sourceFolder, "")]
        while !queue.isEmpty {
            try meter.check()
            let current = queue.removeFirst()
            for child in try await session.entries(current.source, meter: meter) {
                try meter.check()
                let childName = try safeName(child.name)
                let childSource = session.child(current.source, childName)
                let childRel = current.relative.isEmpty ? childName : current.relative + "/" + childName
                if child.isFolder {
                    subfolders.append(childRel)
                    queue.append((childSource, childRel))
                } else {
                    files.append((childSource, childRel, child.bytes))
                }
            }
        }

        mark.mark()
        try await session.createDirectory(atPath: destinationFolder)
        for rel in subfolders {
            try meter.check()
            try await session.createDirectory(atPath: session.child(destinationFolder, rel))
        }

        var serverCopyActive = true
        for file in files {
            try meter.check()
            let dstFile = session.child(destinationFolder, file.relative)
            if serverCopyActive {
                do {
                    try await session.serverCopyFile(from: file.source, to: dstFile, replacing: false,
                                                     expectedRevision: nil, knownSize: file.bytes, meter: meter)
                    continue
                } catch is ServerCopyUnavailable {
                    serverCopyActive = false
                    meter.setOnPC(false)
                }
            }
            // Fallback for a server that answered 404/405 to /_nx/v1/copy.
            let temporary = try Location.appFiles.copyWorkspace()
            defer { CopyCleanup.shared.discard(temporary) }
            let leaf = (file.relative as NSString).lastPathComponent
            let local = temporary.appendingPathComponent(leaf)
            try await session.downloadFile(atPath: file.source, to: local, knownSize: file.bytes, meter: meter.cancellationOnly(), verify: true)
            try await session.uploadFile(at: local, toPath: dstFile, replacing: false, meter: meter)
        }
    }

    static func downloadWebDAV(_ entry: Entry, session: WebDAVSession, from parent: String, to output: URL,
                               meter: TransferMeter, verify: Bool = false) async throws {
        try meter.check()
        let remotePath = session.child(parent, try safeName(entry.name))
        if entry.isFolder {
            try Files.fm.createDirectory(at: output, withIntermediateDirectories: false)
            for child in try await session.entries(remotePath, meter: meter) {
                try await downloadWebDAV(child, session: session, from: remotePath,
                                         to: output.appendingPathComponent(try safeName(child.name)),
                                         meter: meter, verify: verify)
            }
        } else {
            guard !Files.fm.fileExists(atPath: output.path) else { throw ExplorerError("Two filenames would collide locally.", why: .nameTaken) }
            try needsSpace(entry, at: output, meter: meter)
            // `revision`: the version a move of this one file removes at its end.
            let verified = try await session.downloadFile(atPath: remotePath, to: output, knownSize: entry.bytes,
                                                          meter: meter, verify: verify, version: revision)
            if verify && session.capabilities.isCompanion {
                downloadChecks?.record(verified: verified)
            }
        }
    }

    private static func uploadWebDAV(_ url: URL, session: WebDAVSession, path: String, replacing: Bool, meter: TransferMeter, isRoot: Bool = true,
                                     expectedRevision: String? = nil,
                                     asked: ServerLook? = nil, tell: ((ReplaceEnd) -> Void)? = nil) async throws {
        try meter.check()
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .ubiquitousItemDownloadingStatusKey]
        let rawName = url.lastPathComponent
        if let realName = Directory.cloudStubName(rawName) {
            let realURL = url.deletingLastPathComponent().appendingPathComponent(realName)
            try await NXDiagnostics.detached {
                try? Files.fm.startDownloadingUbiquitousItem(at: realURL)
                try Files.read(realURL) { _ in }
            }.value
            try await uploadWebDAV(realURL, session: session, path: path, replacing: replacing, meter: meter, isRoot: isRoot,
                                   expectedRevision: expectedRevision, asked: asked, tell: tell)
            return
        }
        let info = try url.resourceValues(forKeys: keys)
        if info.isSymbolicLink == true {
            if isRoot { throw ExplorerError("Uploading symbolic links is unsupported.", why: .unsupported) }
            return
        }
        if info.isDirectory == true {
            if expectedRevision != nil { throw ExplorerError("A file and folder cannot replace one another.") }
            if replacing && isRoot {
                let rawParent = (WebDAVSession.normalizePath(path) as NSString).deletingLastPathComponent
                let parent = rawParent.isEmpty ? "/" : rawParent
                let name = (WebDAVSession.normalizePath(path) as NSString).lastPathComponent
                let folder = WebDAVOperationDirectory.forCopy(session, parent)
                let approved = try await folder.whatIsThere(name, asked: asked)
                try await OperationRecovery.shared.arrive(name, replacing: approved, in: folder, prefix: ".NX-dir-", tell: tell) { stage, _ in
                    try await uploadWebDAV(url, session: session, path: session.child(parent, stage), replacing: false, meter: meter, isRoot: false)
                }
                return
            }
            try await session.createDirectory(atPath: path)
            let children = try Files.fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
            var seen = Set<String>()
            let realChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) == nil }
            let stubChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) != nil }
            for child in realChildren + stubChildren {
                let childRaw = child.lastPathComponent
                if HiddenNames.isLeftOut(childRaw) { continue }
                let logicalName = Directory.cloudStubName(childRaw) ?? childRaw
                guard seen.insert(logicalName).inserted else { continue }
                try await uploadWebDAV(child, session: session, path: session.child(path, try safeName(logicalName)),
                                       replacing: false, meter: meter, isRoot: false)
            }
        } else if info.isRegularFile == true {
            if info.ubiquitousItemDownloadingStatus == .notDownloaded {
                try await NXDiagnostics.detached {
                    try? Files.fm.startDownloadingUbiquitousItem(at: url)
                    try Files.read(url) { _ in }
                }.value
            }
            // A Companion transfer reports a lost final reply as unknown and keeps the source.
            try await session.uploadFile(at: url, toPath: path, replacing: replacing, meter: meter,
                                         expectedRevision: isRoot ? expectedRevision : nil, reportsUnknownMove: true,
                                         asked: asked, inNewFolder: !isRoot, tell: tell)
        } else if isRoot {
            throw ExplorerError("Unsupported file type.", why: .unsupported)
        }
    }

    // MARK: Windows shares

    static func windowsName(_ name: String) throws -> String {
        _ = try safeName(name)
        let reserved = ["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] }
        guard name.rangeOfCharacter(from: CharacterSet(charactersIn: ":*?\"<>|").union(.controlCharacters)) == nil,
              !name.hasSuffix("."), !name.hasSuffix(" "), !reserved.contains(String(name.prefix(while: { $0 != "." })).uppercased()) else {
            throw ExplorerError("Windows cannot store the name “\(name)”.", why: .name)
        }
        return name
    }
    static func download(_ entry: Entry, server: Share, from parent: String, to output: URL, meter: TransferMeter, maximumReadSize: Int? = nil, trace: (@Sendable (String) -> Void)? = nil, backend: (any SMBBackend)? = nil) async throws {
        try meter.check()
        let activeBackend = backend ?? server.backend
        let path = server.child(parent, try safeName(entry.name))
        if entry.isFolder {
            try Files.fm.createDirectory(at: output, withIntermediateDirectories: false)
            let remoteEntries = try await activeBackend.contentsOfDirectory(atPath: path).compactMap { row -> Entry? in
                guard (try? safeName(row.name)) != nil else { return nil }
                return Entry(id: row.name, name: row.name, isFolder: row.isDirectory, bytes: row.size, date: row.modified)
            }
            for child in remoteEntries {
                try await download(child, server: server, from: path, to: output.appendingPathComponent(child.name), meter: meter, maximumReadSize: maximumReadSize, trace: trace, backend: activeBackend)
            }
        } else {
            guard !Files.fm.fileExists(atPath: output.path) else { throw ExplorerError("Two filenames would collide locally.", why: .nameTaken) }
            try needsSpace(entry, at: output, meter: meter)
            let counter = ByteCounter()
            do {
                try await activeBackend.downloadItem(atPath: path, to: output, maximumReadSize: maximumReadSize, trace: trace, progress: { bytes, _ in
                    meter.add(counter.delta(to: bytes))
                    return !meter.isCancelled
                })
            } catch {
                if meter.isCancelled { throw CancellationError() }
                throw error
            }
            try meter.check()
            if let expected = entry.bytes, Int64(try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1) != expected {
                throw ExplorerError("The remote file changed size during the transfer.", why: .sourceChanged)
            }
        }
    }
    enum BenchmarkReadSize: String {
        case negotiated = "Server maximum"
        case small = "512 KiB cap"

        var limit: Int? { self == .small ? 512 * 1024 : nil }

        // Reverse the order on half the runs to reduce cache and ordering bias.
        static func passes(compare: Bool, smallFirst: Bool) -> [Self] {
            guard compare else { return [.negotiated] }
            return smallFirst ? [.small, .negotiated, .negotiated, .small] : [.negotiated, .small, .small, .negotiated]
        }
    }

    struct BenchmarkRead {
        let size: BenchmarkReadSize
        let seconds: TimeInterval
    }

    struct BenchmarkResult {
        let bytes: Int64
        let uploadSeconds: TimeInterval
        let reads: [BenchmarkRead]
        let diagnostics: String
        let engine: SMBEngine
        var uploadRate: Double { Double(bytes) / max(uploadSeconds, 0.001) }
    }

    // Generate genuinely random bytes so compression does not inflate measured throughput.
    static func benchmarkPayload(at url: URL, bytes: Int64, meter: TransferMeter) throws -> SHA256.Digest {
        guard bytes > 0, bytes <= 128 * 1024 * 1024 else { throw ExplorerError("Invalid speed-test size.") }
        guard Files.fm.createFile(atPath: url.path, contents: nil) else { throw ExplorerError("Cannot create speed-test file.") }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        var digest = SHA256()
        var remaining = bytes
        while remaining > 0 {
            try meter.check()
            let count = Int(min(remaining, 1024 * 1024))
            var buffer = Data(count: count)
            let status = buffer.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return errSecParam }
                return SecRandomCopyBytes(kSecRandomDefault, count, base)
            }
            guard status == errSecSuccess else { throw ExplorerError("Cannot generate random test data.") }
            try file.write(contentsOf: buffer)
            digest.update(data: buffer)
            remaining -= Int64(count)
        }
        return digest.finalize()
    }

    static func benchmarkDigest(at url: URL, meter: TransferMeter) throws -> SHA256.Digest {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try meter.check()
            digest.update(data: chunk)
        }
        return digest.finalize()
    }

    static func verifiedBenchmarkReads(passes: [BenchmarkReadSize], target: URL, expected: SHA256.Digest,
                                       meter: TransferMeter,
                                       read: (BenchmarkReadSize, Int) async throws -> TimeInterval) async throws -> [BenchmarkRead] {
        var samples: [BenchmarkRead] = []
        for (index, size) in passes.enumerated() {
            try meter.check()
            let seconds = try await read(size, index + 1)
            try meter.check()
            let actual = try await NXDiagnostics.detached { try benchmarkDigest(at: target, meter: meter) }.value
            guard expected == actual else { throw ExplorerError("SHA-256 verification failed on download \(index + 1) (\(size.rawValue)).", why: .checksumMismatch) }
            try Files.fm.removeItem(at: target)
            samples.append(BenchmarkRead(size: size, seconds: seconds))
        }
        try meter.check()
        return samples
    }

    static func benchmark(server: Share, path: String, bytes: Int64, meter: TransferMeter, compareReadSizes: Bool = false,
                          phase: @escaping @MainActor (String) -> Void) async throws -> BenchmarkResult {
        let directory = try Files.workspace()
        defer { try? Files.fm.removeItem(at: directory) }
        let source = directory.appendingPathComponent("upload.bin")
        let target = directory.appendingPathComponent("download.bin")
        let engine = server.backend.activeEngine
        await phase("Preparing random test data…")
        let expected = try await NXDiagnostics.detached { try benchmarkPayload(at: source, bytes: bytes, meter: meter) }.value
        try meter.check()
        let remote = SMBDirectory(server: server, path: path)
        return try await ShareRecovery.shared.withBenchmarkStage(in: ShareFolder(server, path), remote: remote) { stage in
            try meter.check()
            await phase("Uploading to Windows (\(engine.shortTitle))…")
            let log = BenchmarkLog()
            let start = ProcessInfo.processInfo.systemUptime
            try await upload(source, server: server, path: server.child(path, stage), meter: meter, trace: { log.append("Upload · \(engine.title)", $0) })
            let uploadSeconds = ProcessInfo.processInfo.systemUptime - start
            try meter.check()
            let entry = Entry(id: stage, name: stage, isFolder: false, bytes: bytes, date: nil)
            let passes = BenchmarkReadSize.passes(compare: compareReadSizes, smallFirst: Bool.random())
            let reads = try await verifiedBenchmarkReads(passes: passes, target: target, expected: expected, meter: meter) { size, pass in
                let title = compareReadSizes ? "Download \(pass)/\(passes.count) · \(size.rawValue)" : "Downloading from Windows (\(engine.shortTitle))"
                await phase(title + "…")
                let downloadStart = ProcessInfo.processInfo.systemUptime
                try await download(entry, server: server, from: path, to: target, meter: meter, maximumReadSize: size.limit,
                                   trace: { log.append(title, $0) })
                let seconds = ProcessInfo.processInfo.systemUptime - downloadStart
                await phase("Verifying downloaded data…")
                return seconds
            }
            await phase("Cleaning up…")
            return BenchmarkResult(bytes: bytes, uploadSeconds: uploadSeconds, reads: reads, diagnostics: log.text, engine: engine)
        }
    }

    private static func upload(_ url: URL, server: Share, path: String, meter: TransferMeter, trace: (@Sendable (String) -> Void)? = nil, isRoot: Bool = true, backend: (any SMBBackend)? = nil, sent: SentBytes? = nil) async throws {
        try meter.check()
        let activeBackend = backend ?? server.backend
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .ubiquitousItemDownloadingStatusKey]
        let rawName = url.lastPathComponent
        if let realName = Directory.cloudStubName(rawName) {
            let realURL = url.deletingLastPathComponent().appendingPathComponent(realName)
            try await NXDiagnostics.detached {
                try? Files.fm.startDownloadingUbiquitousItem(at: realURL)
                try Files.read(realURL) { _ in }
            }.value
            try await upload(realURL, server: server, path: path, meter: meter, trace: trace, isRoot: isRoot, backend: activeBackend, sent: sent)
            return
        }
        let info = try url.resourceValues(forKeys: keys)
        if info.isSymbolicLink == true {
            if isRoot { throw ExplorerError("Uploading symbolic links is unsupported.", why: .unsupported) }
            return
        }
        if info.isDirectory == true {
            try await activeBackend.createDirectory(atPath: path)
            let children = try Files.fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
            var seen = Set<String>()
            let realChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) == nil }
            let stubChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) != nil }
            for child in realChildren + stubChildren {
                let childRaw = child.lastPathComponent
                if HiddenNames.isLeftOut(childRaw) { continue }
                let logicalName = Directory.cloudStubName(childRaw) ?? childRaw
                guard seen.insert(logicalName.lowercased()).inserted else { continue }
                try await upload(child, server: server, path: server.child(path, try windowsName(logicalName)), meter: meter, isRoot: false, backend: activeBackend)
            }
        } else if info.isRegularFile == true {
            if info.ubiquitousItemDownloadingStatus == .notDownloaded {
                try await NXDiagnostics.detached {
                    try? Files.fm.startDownloadingUbiquitousItem(at: url)
                    try Files.read(url) { _ in }
                }.value
            }
            let refreshedSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? info.fileSize
            let size = Int64(refreshedSize ?? -1)
            let counter = ByteCounter()
            let last = SentBytes()
            // The engine tells what has gone out. One more piece of at most 4 MiB can be on its way when the connection breaks.
            let onItsWay: Int64 = 4 * 1024 * 1024
            sent?.set(0, all: size <= onItsWay)
            do {
                try await activeBackend.uploadItem(at: url, toPath: path, trace: trace, progress: { bytes in
                    meter.add(counter.delta(to: bytes))
                    let goesOn = !meter.isCancelled
                    last.set(bytes, all: bytes >= size)
                    sent?.set(bytes, all: bytes + (goesOn ? onItsWay : 0) >= size)
                    return goesOn
                })
            } catch {
                // A clear no before the last piece was through: the server certainly hasn't got everything.
                if error is SMBUploadRefused, last.now.count < size { sent?.set(last.now.count, all: true, refused: true) }
                if meter.isCancelled { throw CancellationError() }
                throw error
            }
            // Once everything is there, Stop comes too late, and the size is looked at as always.
            if last.now.count < size { try meter.check() }
            guard let count = try await activeBackend.fileSize(atPath: path), count == size else {
                throw ExplorerError("The uploaded file size could not be verified.", why: .unverified)
            }
        } else if isRoot {
            throw ExplorerError("Unsupported file type.", why: .unsupported)
        }
    }
}

private final class BenchmarkLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ direction: String, _ summary: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(direction + "\n" + summary)
    }
    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return entries.joined(separator: "\n\n")
    }
}
