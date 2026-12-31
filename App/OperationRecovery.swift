import CryptoKit
import Darwin
import Foundation

// Build 74: crash recovery for replacements and renames that move an original to a hidden
// name first. Before the first original moves, a record with the folder, the hidden names and
// the identity of every item is written atomically to Application Support. After a relaunch,
// or when the folder is opened or changed again, the record is reconciled against a fresh
// listing: the operation is completed only when the listing proves it was published, and is
// otherwise rolled back. A hidden item that can't be identified is never deleted; it is
// renamed to a visible `Recovered-<id>-<name>` so the person can decide.
//
// Records hold folder paths and file names only. They never hold credentials or file content.

/// What a listing can tell about an item without reading its content.
struct ItemIdentity: Codable, Equatable {
    var isFolder: Bool
    var size: Int64?
    var modified: Double?
    var inode: UInt64?
    /// Build 74 review: for a local folder, a fingerprint of everything inside it (names, file numbers,
    /// sizes and dates). A folder keeps its file number and date when a file inside it is edited, so
    /// without this a changed folder could pass as the original. Nil in records from before.
    var contents: String?
    // Exact local metadata for a backup renamed inside the same directory. Legacy records omit it.
    var backupMetadata: String?

    enum Match { case same, different, unknown }

    /// `unknown` when the two have no detail in common to compare, such as a remote folder with no date.
    func compare(_ other: ItemIdentity) -> Match {
        if isFolder != other.isFolder { return .different }
        var compared = false
        if let a = inode, let b = other.inode {
            if a != b { return .different }
            compared = true
        }
        if let a = size, let b = other.size {
            if a != b { return .different }
            compared = true
        }
        if let a = modified, let b = other.modified {
            if abs(a - b) > 0.001 { return .different }
            compared = true
        }
        if let a = contents, let b = other.contents, a != b { return .different }
        return compared ? .same : .unknown
    }

    /// True only when the two are provably the same item: the same file number or, for a file without
    /// file numbers, the same size and the same date. A size alone or a missing date proves nothing.
    /// A folder without file numbers is never proven: its date stays the same when a file inside it is
    /// edited in place, so it says nothing about the contents. Recovery deletes only on this.
    func proves(_ other: ItemIdentity) -> Bool {
        guard compare(other) == .same else { return false }
        // A folder is proven only with the same file number and the same contents on both sides.
        if isFolder { return inode != nil && other.inode != nil && contents != nil && contents == other.contents }
        if inode != nil, other.inode != nil { return true }
        return size != nil && other.size != nil && modified != nil && other.modified != nil
    }

    init(isFolder: Bool, size: Int64? = nil, modified: Double? = nil, inode: UInt64? = nil, contents: String? = nil) {
        self.isFolder = isFolder
        self.size = size
        self.modified = modified
        self.inode = inode
        self.contents = contents
    }

    init(entry: Entry) {
        self.init(isFolder: entry.isFolder, size: entry.isFolder ? nil : entry.bytes,
                  modified: entry.date?.timeIntervalSince1970)
    }

    /// A local item keeps its file number, size and date when it is renamed in the same folder.
    /// A folder's date changes with its contents, so only its file number is kept.
    /// `deep` adds a folder's contents fingerprint; listings take it only for the items a record names.
    static func local(_ url: URL, deep: Bool = true) throws -> ItemIdentity {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let folder = (attributes[.type] as? FileAttributeType) == .typeDirectory
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        let size = folder ? nil : (attributes[.size] as? NSNumber)?.int64Value
        let modified = folder ? nil : (attributes[.modificationDate] as? Date)?.timeIntervalSince1970
        let contents = folder && deep ? try? contentsFingerprint(url) : nil
        var identity = ItemIdentity(isFolder: folder, size: size, modified: modified, inode: inode, contents: contents)
        if deep { identity.backupMetadata = try? LocalRevision.read(url, deep: false).stable }
        return identity
    }

    /// Every item inside a folder, at any depth: relative path, kind, file number, size and date (to the
    /// nanosecond the file system keeps). Links are listed, never followed. Any change inside changes it.
    static func contentsFingerprint(_ folder: URL, deleting: Bool = false,
                                    visit: () throws -> Void = {}) throws -> String {
        // Build 75: each line goes straight into the hash, so a large folder never holds every line in memory.
        // The bytes hashed are the same as Build 74's joined lines, so records written by Build 74 still match.
        var hasher = SHA256()
        var first = true
        func add(_ line: String) {
            if !first { hasher.update(data: Data("\n".utf8)) }
            first = false
            hasher.update(data: Data(line.utf8))
        }
        func walk(_ url: URL, _ relative: String, _ depth: Int) throws {
            guard depth <= 128 else { throw ExplorerError("The folder is too deep to check.") }
            try visit()
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                try visit()
                let child = url.appendingPathComponent(name)
                let path = relative.isEmpty ? name : relative + "/" + name
                var info = stat()
                guard lstat(child.path, &info) == 0 else { throw ExplorerError("A file inside the folder could not be read.", why: .damaged) }
                let kind = info.st_mode & S_IFMT
                let time = "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
                if deleting {
                    // Delete consent also covers edits with restored mtimes. Preserve the journal's old format.
                    guard info.st_ino != 0 else { throw LocalRevision.refused }
                    add("\(path.utf8.count):\(path)|\(info.st_dev)|\(info.st_ino)|\(info.st_mode)|\(info.st_size)|\(time)|\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)")
                } else {
                    add("\(path)|\(kind)|\(info.st_ino)|\(info.st_size)|\(time)")
                }
                if kind == S_IFDIR { try walk(child, path, depth + 1) }
            }
        }
        try walk(folder, "", 0)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Which folder a record belongs to. Local paths inside the app's container are stored from `~`,
/// because the container's absolute path can change between launches.
struct OperationScope: Codable, Hashable {
    let kind: String
    let host: String
    let port: Int
    let user: String
    let path: String

    static func local(_ folder: URL) -> OperationScope {
        var path = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.resolvingSymlinksInPath().path
        if path == home || path.hasPrefix(home + "/") { path = "~" + String(path.dropFirst(home.count)) }
        return OperationScope(kind: "local", host: "", port: 0, user: "", path: path)
    }
    static func sftp(_ session: SFTPSession, _ path: String) -> OperationScope {
        OperationScope(kind: "sftp", host: session.host.lowercased(), port: session.port, user: session.user,
                       path: SFTPSession.normalizedPath(path))
    }
    static func share(_ server: Share, _ path: String) -> OperationScope {
        OperationScope(kind: "smb", host: server.host.lowercased(), port: 0, user: server.user.lowercased(),
                       path: server.name.lowercased() + ":" + Share.pathKey(path))
    }
    /// The server, its shared root and the folder, so a record is only ever settled against the same PC
    /// folder it was made in.
    static func webDAV(_ session: WebDAVSession, _ path: String) -> OperationScope {
        webDAV(baseURLString: session.baseURLString, capabilities: session.capabilities, path: path)
    }

    /// Build 75 (NX075-03): a Companion that gives its peer and root ids is known by them, so a record
    /// made over the cable is found over Wi-Fi, after a restart or on a new port, and never on another PC
    /// or folder. Plain WebDAV keeps its address; an older Companion keeps Build 74's address and root stamp.
    static func webDAV(baseURLString: String, capabilities caps: WebDAVCapabilities, path: String) -> OperationScope {
        webDAV(baseURLString: baseURLString, capabilities: caps, folder: WebDAVSession.normalizePath(path),
               base: URL(string: baseURLString)?.path ?? "/")
    }

    /// Build 84: until Build 83 the base path wasn't in front, so the same path on two of them looked the same. Nil when there is none.
    static func olderWebDAV(_ session: WebDAVSession, _ path: String) -> OperationScope? {
        let older = webDAV(baseURLString: session.baseURLString, capabilities: session.capabilities,
                           folder: WebDAVSession.normalizePath(path), base: "/")
        return older == webDAV(session, path) ? nil : older
    }

    private static func webDAV(baseURLString: String, capabilities caps: WebDAVCapabilities, folder: String, base: String) -> OperationScope {
        if caps.isCompanion, let peer = CompanionPeer.normalized(caps.peerID), let root = CompanionPeer.normalized(caps.rootID) {
            // The address with its port isn't in here, so the base path has to be.
            return OperationScope(kind: "webdav", host: "nx-peer:" + peer, port: 0, user: root,
                                  path: WebDAVSession.normalizePath(base + folder))
        }
        return OperationScope(kind: "webdav", host: baseURLString.lowercased(), port: 0,
                              user: caps.isCompanion ? (caps.rootStamp ?? "") : "", path: folder)
    }
    /// This very folder, or one below it.
    func isInside(_ folder: OperationScope) -> Bool {
        kind == folder.kind && host == folder.host && port == folder.port && user == folder.user
            && (path == folder.path || path.hasPrefix(folder.path + "/"))
    }
    /// The same server, account and, on SMB, shared folder: only then two paths can be the same place.
    func isOnServer(of other: OperationScope) -> Bool {
        func share(_ path: String) -> Substring? { path.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first }
        return kind == other.kind && host == other.host && port == other.port && user == other.user && (kind != "smb" || share(path) == share(other.path))
    }
    /// The same place after the folder `from` has got the name of `to`. Nil when it isn't in there.
    func moved(_ from: OperationScope, to: OperationScope) -> OperationScope? {
        guard isInside(from) else { return nil }
        return OperationScope(kind: kind, host: host, port: port, user: user, path: to.path + path.dropFirst(from.path.count))
    }
    /// Is this the name of the folder, or of one around it?
    func hasPart(_ name: String) -> Bool { path.split(whereSeparator: { $0 == "/" || $0 == ":" }).contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
    /// The folder's own name, for a notice. Nil at the top of a server, and while the folder still arrives under a hidden name.
    var folderName: String? {
        let folder = path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init)
        if let folder, ReplaceRecord.isHidden(folder) { return nil }
        // SMB: the shared folder stands in front, `photos:2026/december`.
        return kind == "smb" ? folder.map { $0.split(separator: ":").last.map(String.init) ?? $0 } : folder
    }
    var localURL: URL? {
        guard kind == "local" else { return nil }
        let full = path.hasPrefix("~") ? NSHomeDirectory() + String(path.dropFirst()) : path
        return URL(fileURLWithPath: full, isDirectory: true)
    }
}

struct OperationRecord: Codable, Equatable {
    enum Kind: String, Codable { case replace, rename }
    struct RenameStep: Codable, Equatable {
        let original: String
        let hidden: String
        let target: String
        let identity: ItemIdentity?
    }

    let id: UUID
    let kind: Kind
    var scope: OperationScope
    /// The launch that started the operation. A record of this launch is skipped while it is in flight.
    let launch: UUID
    let created: Date
    var committed: Bool
    // Replace: `name` was moved aside to `backup`, then the incoming item took `name`.
    var name: String
    var backup: String
    /// A hidden staged copy in the same folder, whose source is still kept elsewhere.
    var stage: String?
    var original: ItemIdentity?
    var incoming: ItemIdentity?
    // Rename: each original went to its hidden name, then to its target.
    var steps: [RenameStep]
    /// Build 84. Nil in a record of an older version.
    var version: Int? = nil
    /// Build 84: a Replace on a server, or something new that arrives there (`ServerReplace.swift`). `backup` and `stage` hold the
    /// same names again, so that an older version of the app finds them too.
    var server: ReplaceRecord? = nil
    static let version = 84

    static func replace(in scope: OperationScope, name: String, backupPrefix: String, stage: String? = nil,
                        original: ItemIdentity?, incoming: ItemIdentity?, launch: UUID) -> OperationRecord {
        let id = UUID()
        return OperationRecord(id: id, kind: .replace, scope: scope, launch: launch, created: Date(), committed: false,
                               name: name, backup: backupPrefix + id.uuidString, stage: stage,
                               original: original, incoming: incoming, steps: [], version: Self.version)
    }
    static func rename(in scope: OperationScope, steps: [RenameStep], launch: UUID) -> OperationRecord {
        OperationRecord(id: UUID(), kind: .rename, scope: scope, launch: launch, created: Date(), committed: false,
                        name: "", backup: "", stage: nil, original: nil, incoming: nil, steps: steps, version: Self.version)
    }
    /// Every name the record is about: its hidden names and the names they stand for.
    var namedItems: Set<String> {
        switch kind {
        case .replace: return Set(hiddenNames + [name])
        case .rename: return Set(steps.flatMap { [$0.original, $0.hidden, $0.target] })
        }
    }
    /// The hidden names this record may have left behind.
    var hiddenNames: [String] {
        switch kind {
        case .replace: return [backup] + (stage.map { [$0] } ?? [])
        case .rename: return steps.map(\.hidden)
        }
    }
}

extension OperationRecord {
    init(id: UUID, scope: OperationScope, launch: UUID, created: Date, replace: ReplaceRecord) {
        self.init(id: id, kind: .replace, scope: scope, launch: launch, created: created, committed: false, name: replace.name,
                  backup: replace.aside ?? "", stage: replace.hidden, original: nil, incoming: nil, steps: [],
                  version: Self.version, server: replace)
    }
}

struct OperationItem: Equatable {
    let name: String
    let identity: ItemIdentity
}

enum RecoveryAction: Equatable {
    case rename(String, String)
    case remove(String, isFolder: Bool)
}

enum RecoveryOutcome: Equatable {
    /// The original is back under its name.
    case restored(String)
    /// The replacement was published; its hidden backup was identified and removed.
    case completed(String)
    /// A hidden item could not be identified or its name was taken. It is visible under `recovered`.
    case kept(name: String, recovered: String)
    /// A staged copy whose source was kept elsewhere was removed.
    case discardedStage(String)
}

struct RecoveryPlan: Equatable {
    var actions: [RecoveryAction] = []
    var outcomes: [RecoveryOutcome] = []
}

/// One folder as recovery sees it. Every rename must fail when the new name is taken.
protocol OperationDirectory {
    var caseSensitive: Bool { get }
    func items() async throws -> [OperationItem]
    /// The folder's items, with the named ones looked up one by one when the listing hides them.
    func items(naming names: Set<String>) async throws -> [OperationItem]
    func rename(_ from: String, to: String) async throws
    func remove(_ name: String, isFolder: Bool) async throws
}

extension OperationDirectory {
    func items(naming names: Set<String>) async throws -> [OperationItem] { try await items() }
}

/// Build 74 review: a WebDAV or Companion folder. Both listings hide `.NX-` names, so the hidden names a
/// record is about are looked up one by one. A folder there has only a date, so a folder backup is never
/// proven unchanged and is kept under a visible name.
struct WebDAVOperationDirectory: OperationDirectory {
    let session: WebDAVSession
    let path: String
    /// Build 84: a copy notes the run of the PC before its first change.
    var run = CompanionRun(nil)
    let words = ServerWords()
    static func forCopy(_ session: WebDAVSession, _ path: String) -> WebDAVOperationDirectory {
        WebDAVOperationDirectory(session: session, path: path, run: CompanionRun(session.activeRootStamp))
    }
    var caseSensitive: Bool { true }
    func items() async throws -> [OperationItem] { try await items(naming: []) }
    func items(naming names: Set<String>) async throws -> [OperationItem] {
        var result = try await session.entries(path).map { OperationItem(name: $0.name, identity: ItemIdentity(entry: $0)) }
        let listed = Set(result.map(\.name))
        for name in names.sorted() where !listed.contains(name) {
            if let entry = try await session.item(atPath: session.child(path, name)) {
                result.append(OperationItem(name: name, identity: ItemIdentity(entry: entry)))
            }
        }
        return result
    }
    func rename(_ from: String, to: String) async throws {
        try await session.rename(at: session.child(path, from), to: session.child(path, to), overwrite: false)
    }
    func remove(_ name: String, isFolder: Bool) async throws {
        try await session.remove(atPath: session.child(path, name))
    }
}

struct LocalOperationDirectory: OperationDirectory {
    let url: URL
    var caseSensitive: Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames ?? false
    }
    /// `deep` names the items whose folder contents are fingerprinted, the ones a record is about.
    /// Nil fingerprints every folder.
    func listedItems(deep: Set<String>? = nil) throws -> [OperationItem] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).compactMap { name in
            let isDeep = deep.map { set in set.contains { $0.caseInsensitiveCompare(name) == .orderedSame } } ?? true
            guard let identity = try? ItemIdentity.local(url.appendingPathComponent(name), deep: isDeep) else { return nil }
            return OperationItem(name: name, identity: identity)
        }
    }
    func perform(_ action: RecoveryAction) throws {
        switch action {
        case let .rename(from, to):
            // moveItem refuses an existing destination, so nothing is overwritten.
            try FileManager.default.moveItem(at: url.appendingPathComponent(from), to: url.appendingPathComponent(to))
        case let .remove(name, _):
            try FileManager.default.removeItem(at: url.appendingPathComponent(name))
        }
    }
    func items() async throws -> [OperationItem] { try listedItems() }
    /// Build 75: only the named items' folders are fingerprinted, so an unrelated deep sibling is never walked.
    func items(naming names: Set<String>) async throws -> [OperationItem] { try listedItems(deep: names) }
    func rename(_ from: String, to: String) async throws { try perform(.rename(from, to)) }
    func remove(_ name: String, isFolder: Bool) async throws { try perform(.remove(name, isFolder: isFolder)) }
}

struct SFTPOperationDirectory: OperationDirectory {
    let session: SFTPSession
    let path: String
    let words = ServerWords()
    var caseSensitive: Bool { true }
    func items() async throws -> [OperationItem] {
        try await session.entries(path).map { OperationItem(name: $0.name, identity: ItemIdentity(entry: $0)) }
    }
    func rename(_ from: String, to: String) async throws {
        try await session.rename(at: session.child(path, from), to: session.child(path, to))
    }
    func remove(_ name: String, isFolder: Bool) async throws {
        try await session.removeRecursive(atPath: session.child(path, name), isFolder: isFolder)
    }
}

struct SMBOperationDirectory: OperationDirectory {
    let server: Share
    let path: String
    let words = ServerWords()
    var caseSensitive: Bool { false }
    func items() async throws -> [OperationItem] {
        try await server.backend.contentsOfDirectory(atPath: path).map {
            OperationItem(name: $0.name, identity: ItemIdentity(isFolder: $0.isDirectory, size: $0.isDirectory ? nil : $0.size,
                                                                modified: $0.modified?.timeIntervalSince1970))
        }
    }
    func rename(_ from: String, to: String) async throws {
        try await server.backend.moveItem(atPath: server.child(path, from), toPath: server.child(path, to))
    }
    func remove(_ name: String, isFolder: Bool) async throws {
        try await server.backend.removeItem(atPath: server.child(path, name))
    }
}

final class OperationRecovery: @unchecked Sendable {
    static let shared = OperationRecovery(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("OperationRecovery", isDirectory: true))
    /// Posted with `count` when recovery leaves items visible for the person to check.
    static let itemsKept = Notification.Name("NXOperationRecoveryItemsKept")

    /// Tests throw this from `checkpoint` to stop an operation as if the app had been terminated:
    /// no rollback runs and the record stays.
    struct Interrupted: NXOwnError { var nxWord: String { "interrupted" } }

    let directory: URL
    let launch = UUID()
    private let lock = NSLock()
    private var active = Set<UUID>()
    /// Build 84: the names that copies to servers are working on now.
    private var held: [UUID: (scope: OperationScope, name: String)] = [:]
    /// Build 84: the folders that get another name or place now. Nobody begins anything in them.
    private var onTheMove: [UUID: [OperationScope]] = [:]
    private var keptNames: [String] = []
    private let changing = NSLock()
    /// Build 84: what the app's own notice still has to say about records of older versions, and what the person has seen.
    private var keptOlder: [Unseen] = []
    private var seenNotices: [UUID: ReplaceNotice] = [:]
    /// Build 84: when each record was last looked at, for copies.
    private var looks: [UUID: TimeInterval] = [:]
    private var sweptLocal = false
    /// Writes a record. Replaced by tests to simulate a full disk.
    var writer: (Data, URL) throws -> Void = { data, url in try data.write(to: url, options: .atomic) }
    /// Called before and after every rename. Nil in the app.
    var checkpoint: ((String) throws -> Void)?

    init(directory: URL) { self.directory = directory }

    // MARK: Records

    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    private func write(_ record: OperationRecord) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try writer(try JSONEncoder().encode(record), file(record.id))
    }

    /// Records the operation before anything moves. Throws, with nothing changed, when it can't be saved.
    func begin(_ record: OperationRecord) throws {
        // Claimed before it is written, so a recovery running now never takes a live record.
        lock.withLock { _ = active.insert(record.id) }
        do { try write(record) } catch {
            lock.withLock { _ = active.remove(record.id) }
            throw error
        }
    }
    /// The publish was acknowledged. If this can't be saved, recovery decides from identities instead.
    func commit(_ record: inout OperationRecord) {
        record.committed = true
        try? write(record)
    }
    func update(_ record: OperationRecord) throws { try write(record) }
    /// Build 85: changes open records, one after the other with the OK under a notice (`putAway`), so that neither writes back what the
    /// other has just changed. `new`: nil leaves a record as it is; `alone`: only when nobody is at work with it. False: one of them
    /// couldn't be written.
    func change(_ new: (OperationRecord) -> (record: OperationRecord, alone: Bool)?) -> Bool {
        var mine: [UUID] = []
        let all = changing.withLock { () -> Bool in
            var all = true
            for one in records() {
                guard var now = new(one) else { continue }
                if now.alone {
                    guard lock.withLock({ active.insert(one.id).inserted }) else { continue }
                    mine.append(one.id)
                    // As it is since nobody else can change it any more.
                    guard let fresh = records().first(where: { $0.id == one.id }).flatMap(new) else { continue }
                    now = fresh
                }
                do { try write(now.record) } catch { all = false }
            }
            return all
        }
        for id in mine {
            release(id)
            putAway(id)
        }
        return all
    }
    /// The operation and its cleanup finished.
    func finish(_ id: UUID) {
        try? FileManager.default.removeItem(at: file(id))
        lock.withLock { _ = active.remove(id) }
    }
    /// The operation ended without finishing. Its record, if still there, is left for recovery.
    func release(_ id: UUID) {
        lock.withLock { _ = active.remove(id) }
    }
    func pass(_ point: String) throws { try checkpoint?(point) }

    func isPending(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: file(id).path) }

    /// Readable records. A file that can't be read is left in place and never acted on.
    func records() -> [OperationRecord] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "json" }.compactMap { url in
            try? JSONDecoder().decode(OperationRecord.self, from: Data(contentsOf: url))
        }.sorted { $0.created < $1.created }
    }

    // MARK: Build 84: a Replace on a server

    func hold(_ name: String, in scope: OperationScope, ignoresCase: Bool, by id: UUID) throws {
        try lock.withLock {
            guard !held.values.contains(where: {
                $0.scope == scope && (ignoresCase ? $0.name.caseInsensitiveCompare(name) == .orderedSame : $0.name == name)
            }), !isOnTheMove(scope) else { throw ExplorerError("Another transfer is updating “\(name)”.") }
            held[id] = (scope, name)
        }
    }
    func letGo(_ id: UUID) {
        lock.withLock {
            held[id] = nil
            onTheMove[id] = nil
        }
    }

    /// Before folders get another name or place: false as long as a copy or a look is at work in one of them, or below. After a yes
    /// nobody begins there until `letGo`.
    func reserve(_ folders: [OperationScope], by id: UUID) -> Bool {
        let inside = records().filter { record in folders.contains { record.scope.isInside($0) } }.map(\.id)
        return lock.withLock {
            guard !inside.contains(where: active.contains), !held.values.contains(where: { one in folders.contains { one.scope.isInside($0) } }) else { return false }
            onTheMove[id] = folders
            return true
        }
    }
    /// Under the lock.
    private func isOnTheMove(_ scope: OperationScope) -> Bool { onTheMove.values.joined().contains { scope.isInside($0) } }

    /// Every Replace on servers in this folder that isn't forgotten yet.
    func openReplaces(in scope: OperationScope, except id: UUID? = nil) -> [ReplaceRecord] {
        records().filter { $0.scope == scope && $0.id != id }.compactMap(\.server)
    }

    /// Records for this folder that no live operation owns, claimed for this caller. `older`: how older versions named it.
    private func claim(_ scope: OperationScope, older: OperationScope? = nil, duringACopy: Bool = false) -> [OperationRecord] {
        let candidates = records().filter { $0.scope == scope || $0.version == nil && $0.scope == older }
        let aMinuteAgo = ProcessInfo.processInfo.systemUptime - 60
        let claimed = lock.withLock {
            candidates.filter {
                !isOnTheMove($0.scope) && !(duringACopy && looks[$0.id] ?? -.infinity > aMinuteAgo) && active.insert($0.id).inserted
            }
        }
        // A record that finished while the folder was read is no longer acted on.
        let pending = claimed.filter { isPending($0.id) }
        let gone = Set(claimed.map(\.id)).subtracting(pending.map(\.id))
        lock.withLock { for id in gone { active.remove(id) } }
        return pending
    }

    /// Visible names that recovery created since launch, for a recovery list in the app.
    var kept: [String] { lock.withLock { keptNames } }

    private func report(_ outcomes: [RecoveryOutcome]) {
        var restored = 0, completed = 0
        var kept: [String] = [], older: [Unseen] = []
        for outcome in outcomes {
            switch outcome {
            case .restored: restored += 1
            case .completed, .discardedStage: completed += 1
            case let .kept(name, recovered):
                kept.append(recovered)
                older.append(Unseen(words: ReplaceWords.recovered(name, as: recovered)))
            }
        }
        if restored > 0 { NXDiagnostics.shared.event("recovery_restored", item: restored) }
        if completed > 0 { NXDiagnostics.shared.event("recovery_completed", item: completed) }
        guard !kept.isEmpty else { return }
        NXDiagnostics.shared.event("recovery_kept", item: kept.count)
        lock.withLock {
            keptNames.append(contentsOf: kept)
            keptOlder.append(contentsOf: older)
        }
        NotificationCenter.default.post(name: Self.itemsKept, object: self, userInfo: ["count": kept.count])
    }

    // MARK: Build 84: the app's own notice

    /// Something that a clean-up has left, for the app's own notice. It is said until the person has seen it.
    struct Unseen: Equatable, Sendable {
        fileprivate var id: UUID?
        fileprivate var notice: ReplaceNotice?
        let words: String
        fileprivate init(words: String) { self.words = words }
        fileprivate init(_ record: OperationRecord, _ notice: ReplaceNotice) {
            id = record.id
            self.notice = notice
            words = ReplaceWords.cleanedUp(notice, in: record.scope.folderName)
        }
    }

    /// The names of a Replace stand in its record, so they are here after a restart of the app too.
    func unseen() -> [Unseen] {
        let (older, seen, busy) = lock.withLock { (keptOlder, seenNotices, active) }
        let all = records(), arriving = all.filter { busy.contains($0.id) }.compactMap { $0.server?.hidden }
        return older + all.compactMap { record in
            guard let notice = record.server?.notice, seen[record.id] != notice else { return nil }
            // Build 85: its folder is still on its way under a hidden name. The notice comes when the folder has its own name.
            guard !arriving.contains(where: record.scope.hasPart) else { return nil }
            return Unseen(record, notice)
        }
    }

    /// The person has tapped OK on exactly these.
    func saw(_ all: [Unseen]) {
        lock.withLock {
            keptOlder.removeAll { all.contains($0) }
            for one in all { if let id = one.id { seenNotices[id] = one.notice } }
        }
        for one in all { if let id = one.id { putAway(id) } }
    }

    /// Not while somebody is at work with the record: then it comes when the work is over.
    private func putAway(_ id: UUID) {
        guard let seen = lock.withLock({ () -> ReplaceNotice? in
            guard let notice = seenNotices[id], active.insert(id).inserted else { return nil }
            return notice
        }) else { return }
        defer { release(id) }
        changing.lock()
        defer { changing.unlock() }
        // A newer notice hasn't been seen yet.
        guard let record = records().first(where: { $0.id == id }), var replace = record.server, replace.notice == seen else { return }
        replace.seen()
        do {
            if replace.isOver(at: Date()) {
                try FileManager.default.removeItem(at: file(id))
            } else {
                try write(OperationRecord(id: id, scope: record.scope, launch: record.launch, created: record.created, replace: replace))
            }
            lock.withLock { seenNotices[id] = nil }
        } catch {} // It isn't said again before the next start of the app.
    }

    // MARK: Recovery

    /// Reconciles this folder's records on this iPhone. Throws when the folder can't be listed;
    /// the records then stay for the next try.
    @discardableResult
    func recoverLocal(in folder: URL) throws -> [RecoveryOutcome] {
        let claimed = claim(.local(folder))
        guard !claimed.isEmpty else { return [] }
        defer { lock.withLock { for record in claimed { active.remove(record.id) } } }
        let local = LocalOperationDirectory(url: folder)
        var outcomes: [RecoveryOutcome] = []
        for record in claimed {
            let plan = Self.plan(record, items: try local.listedItems(deep: record.namedItems), caseSensitive: local.caseSensitive)
            for action in plan.actions { try local.perform(action) }
            try? FileManager.default.removeItem(at: file(record.id))
            outcomes += plan.outcomes
        }
        report(outcomes)
        return outcomes
    }

    /// Recovery that never stops the caller, such as before a listing.
    func recoverLocalQuietly(in folder: URL) {
        _ = try? recoverLocal(in: folder)
    }

    /// Once per launch, reconciles every local folder that can still be reached.
    func sweepLocalOnce() {
        let start: Bool = lock.withLock {
            if sweptLocal { return false }
            sweptLocal = true
            return true
        }
        guard start else { return }
        let folders = Set(records().filter { $0.scope.kind == "local" }.map(\.scope))
        for scope in folders {
            guard let url = scope.localURL, FileManager.default.fileExists(atPath: url.path) else { continue }
            recoverLocalQuietly(in: url)
        }
    }

    /// `duringACopy`: a copy asks before each of its files, so it leaves alone what was looked at less than a minute ago. Who opens the
    /// folder always looks.
    @discardableResult
    func recover(in scope: OperationScope, directory remote: any OperationDirectory, duringACopy: Bool = false) async throws -> [RecoveryOutcome] {
        let claimed = claim(scope, older: (remote as? any ServerFolder)?.olderScope, duringACopy: duringACopy)
        guard !claimed.isEmpty else { return [] }
        defer {
            lock.withLock { for record in claimed { active.remove(record.id) } }
            // Also a notice that has come only now, and was seen at once.
            for record in claimed { putAway(record.id) }
        }
        var outcomes: [RecoveryOutcome] = []
        for record in claimed {
            if let replace = record.server {
                if let folder = remote as? any ServerFolder { try await lookAgain(record, replace, in: folder) }
                continue
            }
            let items = try await remote.items(naming: record.namedItems)
            // Build 84: a record of an older version doesn't say which base path it belongs to. As long as nothing that it has hidden
            // turns up here, it may belong to another place.
            if record.version == nil, scope.kind != "local", !Self.holds(record, items, caseSensitive: remote.caseSensitive) {
                looked(at: record.id)
                continue
            }
            let plan = Self.plan(record, items: items, caseSensitive: remote.caseSensitive, deletes: scope.kind == "local")
            for action in plan.actions { try await perform(action, in: remote) }
            try? FileManager.default.removeItem(at: file(record.id))
            outcomes += plan.outcomes
        }
        report(outcomes)
        return outcomes
    }

    /// Build 84: on a server a rename is sent once. Without a clear yes the record stays, and the next look goes on.
    private func perform(_ action: RecoveryAction, in remote: any OperationDirectory) async throws {
        switch action {
        case let .rename(from, to):
            guard let folder = remote as? any ServerFolder else { return try await remote.rename(from, to: to) }
            try await takeAlong(.here(from), to: to, in: folder) {
                guard try await folder.rename(.here(from), to: to) == .done else { throw ExplorerError(ReplaceWords.renameNotSure(from)) }
            }
        case let .remove(name, isFolder): try await remote.remove(name, isFolder: isFolder)
        }
    }

    private static func holds(_ record: OperationRecord, _ items: [OperationItem], caseSensitive: Bool) -> Bool {
        record.hiddenNames.contains { hidden in
            items.contains { caseSensitive ? $0.name == hidden : $0.name.caseInsensitiveCompare(hidden) == .orderedSame }
        }
    }

    /// Build 84: each time the folder is opened. It deletes nothing. On a task of its own, because leaving the folder must not cut it
    /// off between a rename and its answer.
    private func lookAgain(_ record: OperationRecord, _ replace: ReplaceRecord, in folder: any ServerFolder) async throws {
        let hadNotice = replace.notice != nil, ignoresCase = folder.ignoresCase
        let work = ServerReplace(replace, at: folder, taken: { [self] name in
            ReplaceRecord.isTaken(name, in: openReplaces(in: record.scope, except: record.id), ignoresCase: ignoresCase)
        }, follow: { [self] in _ = moveRecords(.here($0), to: .here($1), in: folder) }, save: { [self] now in
            try update(OperationRecord(id: record.id, scope: record.scope, launch: record.launch, created: record.created, replace: now))
        })
        let now = try await Task.detached { () -> ReplaceRecord in
            var work = work
            try await work.lookAgain()
            return work.record
        }.value
        // Without an answer the next file of a copy asks again.
        if now.lostAt == replace.lostAt { looked(at: record.id) }
        let moved = follow(now, in: folder)
        // Without an answer about the source of a move the record stays for the next look.
        let isKnown = await followSource(now, in: folder) && moved
        if isKnown, now.isOver(at: Date()) { try? FileManager.default.removeItem(at: file(record.id)) }
        if now.notice != nil, !hadNotice || now.notice != replace.notice {
            NXDiagnostics.shared.event("recovery_kept", item: 1)
            NotificationCenter.default.post(name: Self.itemsKept, object: self, userInfo: ["count": 1])
        }
    }

    private func looked(at id: UUID) { lock.withLock { looks[id] = ProcessInfo.processInfo.systemUptime } }

    /// Settles one record that its own operation owns, after that operation failed.
    /// Returns false when the record could not be settled and stays for later recovery.
    func settleLocal(_ record: OperationRecord, in folder: URL) -> Bool {
        let local = LocalOperationDirectory(url: folder)
        do {
            let plan = Self.plan(record, items: try local.listedItems(deep: record.namedItems), caseSensitive: local.caseSensitive)
            for action in plan.actions { try local.perform(action) }
            report(plan.outcomes)
            finish(record.id)
            return true
        } catch {
            release(record.id)
            return false
        }
    }
    func settle(_ record: OperationRecord, directory remote: any OperationDirectory) async -> Bool {
        do {
            let plan = Self.plan(record, items: try await remote.items(naming: record.namedItems), caseSensitive: remote.caseSensitive,
                                 deletes: record.scope.kind == "local")
            for action in plan.actions { try await perform(action, in: remote) }
            report(plan.outcomes)
            finish(record.id)
            return true
        } catch {
            release(record.id)
            return false
        }
    }

    // MARK: Planning

    /// The names in one folder, updated as the plan's actions would change them.
    private struct Listing {
        var items: [String: ItemIdentity]
        let caseSensitive: Bool
        func find(_ name: String) -> (name: String, identity: ItemIdentity)? {
            if let identity = items[name] { return (name, identity) }
            guard !caseSensitive else { return nil }
            return items.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }.map { ($0.key, $0.value) }
        }
        mutating func rename(_ from: String, _ to: String) {
            if let identity = items.removeValue(forKey: from) { items[to] = identity }
        }
        mutating func remove(_ name: String) { items.removeValue(forKey: name) }
    }

    static func recoveredName(for name: String, id: UUID, taken: (String) -> Bool) -> String {
        let base = "Recovered-" + String(id.uuidString.prefix(8)) + "-" + name
        return Files.uniqueName(base, taken: taken)
    }

    /// What to do with one record, given the folder as it is now. Running the plan again after it
    /// was interrupted gives a plan for what is left.
    /// Build 84, `deletes`: only in the iPhone's own folders, where the app can compare numbers and contents. On a server what a record
    /// of an older version has hidden gets its name back or a visible one, whatever it is.
    static func plan(_ record: OperationRecord, items: [OperationItem], caseSensitive: Bool, deletes: Bool = true) -> RecoveryPlan {
        var listing = Listing(items: Dictionary(items.map { ($0.name, $0.identity) }, uniquingKeysWith: { first, _ in first }),
                              caseSensitive: caseSensitive)
        var plan = RecoveryPlan()
        func keep(_ hidden: String, as name: String) {
            let isFolder = listing.find(hidden)?.identity.isFolder == true
            let recovered = deletes ? recoveredName(for: name, id: record.id) { listing.find($0) != nil }
                : (1...).lazy.map { ServerNames.recovered(name, isFolder: isFolder, id: record.id, number: $0) }
                    .first { listing.find($0) == nil }!
            plan.actions.append(.rename(hidden, recovered))
            plan.outcomes.append(.kept(name: name, recovered: recovered))
            listing.rename(hidden, recovered)
        }
        switch record.kind {
        case .replace:
            if let stage = record.stage, let staged = listing.find(stage) {
                if deletes, !record.committed, let incoming = record.incoming, staged.identity.proves(incoming) {
                    // The staged copy is provably the one this operation made; it was never published,
                    // and its source was kept.
                    plan.actions.append(.remove(staged.name, isFolder: staged.identity.isFolder))
                    plan.outcomes.append(.discardedStage(record.name))
                    listing.remove(staged.name)
                } else {
                    // Changed since it was recorded, or never identified: it may hold someone's work, so it is
                    // kept where the person can see it.
                    keep(staged.name, as: record.name)
                }
            }
            guard let backup = listing.find(record.backup) else { break }
            guard let final = listing.find(record.name) else {
                plan.actions.append(.rename(backup.name, record.name))
                plan.outcomes.append(.restored(record.name))
                listing.rename(backup.name, record.name)
                break
            }
            // The backup is removed only when the publish is certain (acknowledged, or the item at the name is
            // provably the incoming one and provably not the original) and the backup is provably the original.
            let finalIsIncoming = record.incoming.map { final.identity.proves($0) } ?? false
            let finalIsNotOriginal = record.original.map { final.identity.compare($0) == .different } ?? false
            let backupIsOriginal = record.original.map { original in
                backup.identity.proves(original) &&
                    (original.backupMetadata == nil || original.backupMetadata == backup.identity.backupMetadata)
            } ?? false
            let published = record.committed || (finalIsIncoming && finalIsNotOriginal)
            if deletes && published && backupIsOriginal {
                plan.actions.append(.remove(backup.name, isFolder: backup.identity.isFolder))
                plan.outcomes.append(.completed(record.name))
                listing.remove(backup.name)
            } else {
                keep(backup.name, as: record.name)
            }
        case .rename:
            let steps = record.steps
            if record.committed {
                for step in steps {
                    if let hidden = listing.find(step.hidden) { keep(hidden.name, as: step.target) }
                }
                break
            }
            // A step's item can be told apart only when its identity is specific and no other step shares it.
            func trusted(_ index: Int) -> ItemIdentity? {
                guard let identity = steps[index].identity, identity.compare(identity) == .same else { return nil }
                for other in steps.indices where other != index {
                    if let otherIdentity = steps[other].identity, identity.compare(otherIdentity) != .different { return nil }
                }
                return identity
            }
            // Every item already stands at its target and nothing is hidden: the rename finished.
            let finished = steps.indices.allSatisfy { index in
                let step = steps[index]
                guard listing.find(step.hidden) == nil, let identity = trusted(index),
                      let atTarget = listing.find(step.target) else { return false }
                return atTarget.name == step.target && atTarget.identity.compare(identity) == .same
            }
            if finished { break }
            // Vacate the targets that this record published, so the originals' names are free again.
            for index in steps.indices.reversed() {
                let step = steps[index]
                guard listing.find(step.hidden) == nil, let identity = trusted(index),
                      let atTarget = listing.find(step.target), atTarget.identity.compare(identity) == .same else { continue }
                // Still under its original name: it never moved, or a case-only rename never finished.
                if atTarget.name == step.original { continue }
                if let atOriginal = listing.find(step.original), atOriginal.name != atTarget.name,
                   atOriginal.identity.compare(identity) == .same { continue }
                plan.actions.append(.rename(atTarget.name, step.hidden))
                listing.rename(atTarget.name, step.hidden)
            }
            for step in steps {
                guard let hidden = listing.find(step.hidden) else { continue }
                if listing.find(step.original) == nil {
                    plan.actions.append(.rename(hidden.name, step.original))
                    plan.outcomes.append(.restored(step.original))
                    listing.rename(hidden.name, step.original)
                } else {
                    keep(hidden.name, as: step.original)
                }
            }
        }
        return plan
    }

    // MARK: Locations

    /// The folder behind a location, for recovery. WebDAV and Companion listings hide `.NX-` names, so
    /// their recovery looks each recorded hidden name up directly.
    static func directory(for location: Location) async -> (scope: OperationScope, directory: any OperationDirectory)? {
        switch location {
        case let .folder(_, url): return (.local(url), LocalOperationDirectory(url: url))
        case let .place(place):
            guard let root = await Places.shared.root(place) else { return nil }
            return (.local(root.url), LocalOperationDirectory(url: root.url))
        case let .sftp(session, path): return (.sftp(session, path), SFTPOperationDirectory(session: session, path: path))
        case let .share(server, path): return (.share(server, path), SMBOperationDirectory(server: server, path: path))
        case let .webdav(session, path): return (.webDAV(session, path), WebDAVOperationDirectory(session: session, path: path))
        default: return nil
        }
    }
}
