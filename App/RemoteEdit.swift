import CryptoKit
import Foundation

// Build 74 (NX074-04): a text file opened from a PC or a server is checked again before Save.
// If it changed or disappeared since it was opened, the save stops, the edits stay in the editor,
// and the editor offers to save them as a copy next to the original.

/// What a remote file looked like when the editor opened it, or looks like now.
enum RemoteFileStamp: Equatable {
    /// The Companion's revision of the file (exact).
    case revision(String)
    /// Size and modification date from a folder listing (SFTP and plain WebDAV).
    case listed(bytes: Int64?, date: Date?)
    /// Build 84: everything that a look at this one name has told (SFTP and plain WebDAV).
    case seen(ServerLook)
    /// Nothing with that name is there.
    case missing
}

extension RemoteFileStamp {
    /// Some servers name a strong version only a second after the last change. As long as one of the two has none, the rest decides.
    func isStill(_ then: RemoteFileStamp) -> Bool {
        if case let .seen(now) = self, case let .seen(then) = then {
            return now.isSame(as: then, renamed: now.version == nil || then.version == nil)
        }
        return self == then
    }
}

struct RemoteFileChanged: LocalizedError, Equatable {
    enum Reason: Equatable { case changed, deleted, unknown, needsUpdate }
    var name: String
    var reason: Reason
    /// Build 84: where the edits, and the file they were to replace, lie on the server now.
    var names: [String] = []

    var errorDescription: String? { ([text] + names).joined(separator: " ") }

    private var text: String {
        switch reason {
        case .needsUpdate:
            return ReplaceWords.needsUpdate(name) + " Your edits are still here."
        case .changed:
            return "“\(name)” changed on the server after you opened it. It wasn’t replaced, and your edits are still here."
        case .deleted:
            return "“\(name)” was deleted or moved on the server after you opened it. Your edits are still here."
        case .unknown:
            return "Couldn’t check whether “\(name)” changed on the server, so it wasn’t replaced. Your edits are still here."
        }
    }
}

enum RemoteEdit {
    /// Throws `RemoteFileChanged` unless `now` is the same file the editor opened.
    /// Build 74 review: a listing stamp needs both a size and a date, and the dates must fall in the same
    /// whole second (listings keep only seconds). Equal stamps are then confirmed by the file's contents
    /// in `RemoteTextTarget.save`, because an edit of the same length in the same second looks identical.
    static func check(name: String, opened: RemoteFileStamp?, now: RemoteFileStamp) throws {
        if now == .missing { throw RemoteFileChanged(name: name, reason: .deleted) }
        switch (opened, now) {
        case let (.revision(a)?, .revision(b)):
            guard a == b else { throw RemoteFileChanged(name: name, reason: .changed) }
        case let (.listed(bytes1, date1)?, .listed(bytes2, date2)):
            guard let bytes1, let date1 else { throw RemoteFileChanged(name: name, reason: .unknown) }
            guard let bytes2, let date2 else { throw RemoteFileChanged(name: name, reason: .unknown) }
            guard bytes1 == bytes2, second(date1) == second(date2) else { throw RemoteFileChanged(name: name, reason: .changed) }
        case let (.seen(look1)?, .seen(look2)):
            guard look1.isTold, look2.isTold else { throw RemoteFileChanged(name: name, reason: .unknown) }
            guard now.isStill(.seen(look1)) else { throw RemoteFileChanged(name: name, reason: .changed) }
        default:
            throw RemoteFileChanged(name: name, reason: .unknown)
        }
    }

    private static func second(_ date: Date) -> Int64 { Int64(floor(date.timeIntervalSince1970)) }

    /// SHA-256 of a file, for the editor's size limit.
    static func digest(of url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    /// The stamp of `name` in a folder listing.
    static func stamp(of name: String, in entries: [Entry]) -> RemoteFileStamp {
        guard let row = entries.first(where: { $0.name == name && !$0.isFolder }) else { return .missing }
        return .listed(bytes: row.bytes, date: row.date)
    }

    /// "notes (edited).txt", then "notes (edited 2).txt" and so on. Names are compared
    /// without case, because a Windows PC treats "A.txt" and "a.txt" as the same file.
    static func copyName(for name: String, taken: Set<String>) -> String {
        let lower = Set(taken.map { $0.lowercased() })
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? name : ns.deletingPathExtension
        var n = 1
        while true {
            let label = n == 1 ? "edited" : "edited \(n)"
            let candidate = ext.isEmpty ? "\(base) (\(label))" : "\(base) (\(label)).\(ext)"
            if !lower.contains(candidate.lowercased()) { return candidate }
            n += 1
        }
    }
}

/// One remote text file open in the editor. Holds the stamp taken when it was opened,
/// checks it before each save and takes a new one after each save.
actor RemoteTextTarget {
    let name: String
    private let folder: String
    private let probe: @Sendable () async throws -> RemoteFileStamp
    private let replace: @Sendable (URL, RemoteFileStamp) async throws -> Void
    private let listNames: @Sendable () async throws -> Set<String>
    private let uploadNew: @Sendable (URL, String) async throws -> Void
    /// Downloads the file as it is now. Used where the stamp is only a listing's size and date.
    private let fetch: (@Sendable (URL) async throws -> Void)?
    private var opened: RemoteFileStamp?
    /// SHA-256 of what the editor opened, or of what it last saved.
    private var openedDigest: String?

    init(name: String, folder: String,
         probe: @escaping @Sendable () async throws -> RemoteFileStamp,
         replace: @escaping @Sendable (URL, RemoteFileStamp) async throws -> Void,
         listNames: @escaping @Sendable () async throws -> Set<String>,
         uploadNew: @escaping @Sendable (URL, String) async throws -> Void,
         fetch: (@Sendable (URL) async throws -> Void)? = nil) {
        self.name = name
        self.folder = folder
        self.probe = probe
        self.replace = replace
        self.listNames = listNames
        self.uploadNew = uploadNew
        self.fetch = fetch
    }

    /// Takes the stamp. Call it before the file is downloaded, so a change during the download
    /// is caught at Save. If it can't be taken, Save offers only a copy.
    func open() async {
        opened = try? await probe()
        if opened == .missing { opened = nil }
    }

    var openedStamp: RemoteFileStamp? { opened }

    /// Call after the download: notes the contents the editor starts from, and forgets the stamp if the
    /// file changed while it was downloading (Save then offers only a copy).
    func downloaded(_ url: URL) async {
        openedDigest = try? RemoteEdit.digest(of: url)
        guard let opened else { return }
        let after = try? await probe()
        if after?.isStill(opened) != true { self.opened = nil }
    }

    /// Replaces the remote file with `url` only if it is still the file that was opened.
    func save(_ url: URL) async throws {
        var now = try await probe()
        try RemoteEdit.check(name: name, opened: opened, now: now)
        var isToldByLook = false
        switch now {
        case .listed, .seen: isToldByLook = true
        default: break
        }
        if isToldByLook {
            // Same size and second: confirm with the contents, since that is all a listing can tell.
            guard let fetch, let openedDigest else { throw RemoteFileChanged(name: name, reason: .unknown) }
            let folder = try Files.workspace()
            defer { try? FileManager.default.removeItem(at: folder) }
            let current = folder.appendingPathComponent("current")
            do { try await fetch(current) } catch { throw RemoteFileChanged(name: name, reason: .unknown) }
            guard (try? RemoteEdit.digest(of: current)) == openedDigest else { throw RemoteFileChanged(name: name, reason: .changed) }
            // The size and date must still be the ones checked, or something wrote while it was compared.
            guard let last = try? await probe(), last.isStill(now) else { throw RemoteFileChanged(name: name, reason: .changed) }
            now = last
        }
        do {
            try await replace(url, now)
        } catch is ReplaceRefused {
            throw RemoteFileChanged(name: name, reason: .changed)
        } catch let stopped as ReplaceStopped where stopped.end.how == .changedMeanwhile {
            throw RemoteFileChanged(name: name, reason: .changed, names: ReplaceWords.names(stopped.end, of: name))
        }
        opened = try? await probe()
        if opened == .missing { opened = nil }
        openedDigest = try? RemoteEdit.digest(of: url)
    }

    /// Uploads `url` next to the original under a free "(edited)" name and returns that name.
    func saveCopy(_ url: URL) async throws -> String {
        let copy = RemoteEdit.copyName(for: name, taken: try await listNames())
        try await uploadNew(url, copy)
        return copy
    }

    /// Build 84: the question of a Save is its own look right before it.
    private static func look(at name: String, in place: any ServerFolder) async throws -> RemoteFileStamp {
        switch try await place.look(at: .here(name)) {
        case .nothing: return .missing
        case let .thing(look): return .seen(look)
        case .noAnswer: throw ExplorerError(ReplaceWords.cantLook(name))
        }
    }

    static func webDAV(session: WebDAVSession, folder: String, name: String) -> RemoteTextTarget {
        let path = session.child(folder, name)
        let isPC = session.capabilities.isCompanion
        let exact = isPC && session.capabilities.supportsDestRevision
        let place = WebDAVOperationDirectory(session: session, path: folder)
        return RemoteTextTarget(
            name: name, folder: folder,
            probe: {
                if exact {
                    switch try await session.destinationRevision(at: path) {
                    case let .file(revision): return .revision(revision)
                    case .missing: return .missing
                    }
                }
                return try await look(at: name, in: place)
            },
            replace: { url, now in
                switch now {
                case let .revision(revision):
                    // The PC refuses the replace if the file changed after this check.
                    try await session.uploadFile(at: url, toPath: path, replacing: true, expectedRevision: revision)
                case let .seen(look) where !isPC:
                    try await session.uploadFile(at: url, toPath: path, replacing: true, asked: look)
                default:
                    // A PC that can't check a version: the same as Replace there.
                    throw RemoteFileChanged(name: name, reason: .needsUpdate)
                }
            },
            listNames: { Set(try await session.entries(folder).map(\.name)) },
            uploadNew: { url, copy in
                try await session.uploadFile(at: url, toPath: session.child(folder, copy), replacing: false)
            },
            fetch: { url in try await session.downloadFile(atPath: path, to: url) })
    }

    static func sftp(session: SFTPSession, folder: String, name: String) -> RemoteTextTarget {
        let path = session.child(folder, name)
        let place = SFTPOperationDirectory(session: session, path: folder)
        return RemoteTextTarget(
            name: name, folder: folder,
            probe: { try await look(at: name, in: place) },
            replace: { url, now in
                guard case let .seen(look) = now else { throw RemoteFileChanged(name: name, reason: .unknown) }
                try await session.uploadFile(at: url, toPath: path, replacing: true, asked: look)
            },
            listNames: { Set(try await session.entries(folder).map(\.name)) },
            uploadNew: { url, copy in
                try await session.uploadFile(at: url, toPath: session.child(folder, copy), replacing: false)
            },
            fetch: { url in try await session.downloadFile(atPath: path, to: url) })
    }
}
