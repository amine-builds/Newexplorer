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
    /// Nothing with that name is there.
    case missing
}

struct RemoteFileChanged: LocalizedError, Equatable {
    enum Reason: Equatable { case changed, deleted, unknown }
    var name: String
    var reason: Reason

    var errorDescription: String? {
        switch reason {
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
    /// Dates from listings can lose sub-second precision on the way.
    static let dateTolerance: TimeInterval = 1

    /// Throws `RemoteFileChanged` unless `now` is the same file the editor opened.
    static func check(name: String, opened: RemoteFileStamp?, now: RemoteFileStamp) throws {
        if now == .missing { throw RemoteFileChanged(name: name, reason: .deleted) }
        switch (opened, now) {
        case let (.revision(a)?, .revision(b)):
            guard a == b else { throw RemoteFileChanged(name: name, reason: .changed) }
        case let (.listed(bytes1, date1)?, .listed(bytes2, date2)):
            // Without a size or a date there is nothing to compare.
            guard bytes1 != nil || date1 != nil else { throw RemoteFileChanged(name: name, reason: .unknown) }
            guard bytes1 == bytes2 else { throw RemoteFileChanged(name: name, reason: .changed) }
            switch (date1, date2) {
            case (nil, nil): break
            case let (d1?, d2?):
                guard abs(d1.timeIntervalSince(d2)) <= dateTolerance else { throw RemoteFileChanged(name: name, reason: .changed) }
            default:
                throw RemoteFileChanged(name: name, reason: .changed)
            }
        default:
            throw RemoteFileChanged(name: name, reason: .unknown)
        }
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
    private var opened: RemoteFileStamp?

    init(name: String, folder: String,
         probe: @escaping @Sendable () async throws -> RemoteFileStamp,
         replace: @escaping @Sendable (URL, RemoteFileStamp) async throws -> Void,
         listNames: @escaping @Sendable () async throws -> Set<String>,
         uploadNew: @escaping @Sendable (URL, String) async throws -> Void) {
        self.name = name
        self.folder = folder
        self.probe = probe
        self.replace = replace
        self.listNames = listNames
        self.uploadNew = uploadNew
    }

    /// Takes the stamp. Call it before the file is downloaded, so a change during the download
    /// is caught at Save. If it can't be taken, Save offers only a copy.
    func open() async {
        opened = try? await probe()
        if opened == .missing { opened = nil }
    }

    var openedStamp: RemoteFileStamp? { opened }

    /// Replaces the remote file with `url` only if it is still the file that was opened.
    func save(_ url: URL) async throws {
        let now = try await probe()
        try RemoteEdit.check(name: name, opened: opened, now: now)
        do {
            try await replace(url, now)
        } catch is ReplaceRefused {
            throw RemoteFileChanged(name: name, reason: .changed)
        }
        opened = try? await probe()
        if opened == .missing { opened = nil }
    }

    /// Uploads `url` next to the original under a free "(edited)" name and returns that name.
    func saveCopy(_ url: URL) async throws -> String {
        let copy = RemoteEdit.copyName(for: name, taken: try await listNames())
        try await uploadNew(url, copy)
        return copy
    }

    static func webDAV(session: WebDAVSession, folder: String, name: String) -> RemoteTextTarget {
        let path = session.child(folder, name)
        let exact = session.capabilities.isCompanion && session.capabilities.supportsDestRevision
        return RemoteTextTarget(
            name: name, folder: folder,
            probe: {
                if exact {
                    switch try await session.destinationRevision(at: path) {
                    case let .file(revision): return .revision(revision)
                    case .missing: return .missing
                    }
                }
                return RemoteEdit.stamp(of: name, in: try await session.entries(folder))
            },
            replace: { url, now in
                if case let .revision(revision) = now {
                    // The PC refuses the replace if the file changed after this check.
                    try await session.uploadFile(at: url, toPath: path, replacing: true, expectedRevision: revision)
                } else {
                    try await session.uploadFile(at: url, toPath: path, replacing: true)
                }
            },
            listNames: { Set(try await session.entries(folder).map(\.name)) },
            uploadNew: { url, copy in
                try await session.uploadFile(at: url, toPath: session.child(folder, copy), replacing: false)
            })
    }

    static func sftp(session: SFTPSession, folder: String, name: String) -> RemoteTextTarget {
        let path = session.child(folder, name)
        return RemoteTextTarget(
            name: name, folder: folder,
            probe: { RemoteEdit.stamp(of: name, in: try await session.entries(folder)) },
            replace: { url, _ in try await session.uploadFile(at: url, toPath: path, replacing: true) },
            listNames: { Set(try await session.entries(folder).map(\.name)) },
            uploadNew: { url, copy in
                try await session.uploadFile(at: url, toPath: session.child(folder, copy), replacing: false)
            })
    }
}
