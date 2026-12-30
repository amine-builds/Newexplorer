import Darwin
import Foundation
import Photos

enum FileAction {
    case createFolder(String)
    case createFile(String)
    case rename(Entry, String)
    case delete([Entry])
}

// Delete captures before the dialog. Rename only needs the identity of the item itself.
struct PendingLocalAction {
    let revisions: [String: LocalRevision]
    let undoRename: Bool
    let deleting: Bool

    init(_ entries: [Entry], in folder: URL, undoRename: Bool = false, deleting: Bool = false) throws {
        var result: [String: LocalRevision] = [:]
        for entry in entries {
            let name = try safeName(entry.name)
            guard result[name] == nil else { throw LocalRevision.refused }
            let url = folder.appendingPathComponent(name)
            let revision = try LocalRevision.read(url, deep: deleting, deleting: deleting)
            if deleting || !undoRename {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                guard values.isDirectory == entry.isFolder,
                      entry.isFolder || entry.bytes == nil || entry.bytes == values.fileSize.map(Int64.init),
                      entry.date == nil || entry.date == values.contentModificationDate else { throw LocalRevision.refused }
            }
            result[name] = revision
        }
        self.revisions = result
        self.undoRename = undoRename
        self.deleting = deleting
    }

    func check(_ url: URL) throws {
        let actual = try LocalRevision.read(url, deep: deleting, deleting: deleting)
        guard let expected = revisions[url.lastPathComponent], actual == expected else { throw LocalRevision.refused }
    }
}

// A single immutable selection flows from every Delete entry point to the Undo expiry.
@MainActor
struct DeleteSelection {
    let items: [Entry]
    let location: Location
    private let context: UUID
    private let local: (FolderGrant, URL)?

    init(_ items: [Entry], in pane: Pane) throws {
        guard !items.isEmpty, !pane.busy, pane.found == nil, Set(items.map(\.id)).count == items.count else { throw Self.refused }
        self.items = items
        location = pane.location
        context = pane.deleteContext
        switch location {
        case let .folder(grant, url): local = (grant, url)
        case let .place(place):
            guard let grant = Places.shared.root(place), items.allSatisfy({ $0.placeRole == .rootItem }) else { throw Self.refused }
            local = (grant, grant.url)
        case .photos, .share, .sftp, .webdav: local = nil
        case .selectedFiles, .archive: throw Self.refused
        }
    }

    static var refused: ExplorerError {
        ExplorerError("The selection changed or could not be verified. Refresh and select the items again.", why: .changed)
    }

    var isRemote: Bool {
        switch location { case .share, .sftp, .webdav: return true; default: return false }
    }

    func validate(_ pane: Pane) throws {
        guard !pane.busy, pane.deleteContext == context, pane.found == nil else { throw Self.refused }
        let ids = Set(items.map(\.id))
        let shown = Dictionary(grouping: pane.rows.filter { ids.contains($0.id) }, by: \.id)
        for item in items {
            guard let matches = shown[item.id], matches.count == 1, let row = matches.first,
                  row.name == item.name, row.isFolder == item.isFolder, row.date == item.date,
                  row.bytes == item.bytes, row.placeRole == item.placeRole else { throw Self.refused }
        }
        if case let .place(place) = location, Places.shared.root(place) !== local?.0 { throw Self.refused }
    }

    func prepare(in pane: Pane) async throws -> DeleteConfirmation {
        try validate(pane)
        let revision = try await snapshot()
        var mark: String?
        if case let .webdav(session, _) = location {
            await session.renewMark()
            mark = session.activeRootStamp
        }
        try validate(pane)
        return DeleteConfirmation(selection: self, pending: revision, mark: mark)
    }

    fileprivate func snapshot() async throws -> PendingLocalAction? {
        guard let (grant, folder) = local else { return nil }
        let entries = items
        return try await Task.detached(priority: .userInitiated) {
            try withExtendedLifetime(grant) {
                try Files.read(folder) { parent in
                    try PendingLocalAction(entries, in: parent, deleting: true)
                }
            }
        }.value
    }
}

@MainActor
struct DeleteConfirmation {
    let selection: DeleteSelection
    let pending: PendingLocalAction?
    /// Build 83 (second review): the run of NewExplorer Companion the question is asked in. The yes counts only for it.
    let mark: String?

    var title: String {
        let items = selection.items
        return items.count == 1 ? "Delete “\(items[0].name)”?" : "Delete \(items.count) selected items?"
    }
    var fromPhotos: Bool { if case .photos = selection.location { return true }; return false }

    func confirm(in pane: Pane) async throws {
        try selection.validate(pane)
        let current = try await selection.snapshot()
        try selection.validate(pane)
        guard current?.revisions == pending?.revisions else { throw DeleteSelection.refused }
    }

    // Remote deletes have no conditional queue operation. Refuse a busy line instead of waiting on it.
    static func requireIdle(busy: Bool, waiting: Int) throws {
        guard !busy, waiting == 0 else { throw ExplorerError("Another operation is pending. Refresh and confirm Delete again when it finishes.") }
    }
}

enum FileActions {
    static func checkRemoteDelete(_ selected: [Entry], against current: [Entry]) throws {
        let rows = Dictionary(grouping: current, by: \.name)
        for entry in selected {
            guard let matches = rows[entry.name], matches.count == 1, let row = matches.first,
                  row.isFolder == entry.isFolder, row.id == entry.id,
                  row.date != nil || (!row.isFolder && row.bytes != nil),
                  row.bytes == entry.bytes, row.date == entry.date else { throw LocalRevision.refused }
        }
    }

    static func renameSnapshot(_ entry: Entry, in folder: URL, undo: Bool = false) async throws -> PendingLocalAction {
        try await Task.detached(priority: .userInitiated) {
            try Files.read(folder) { try PendingLocalAction([entry], in: $0, undoRename: undo) }
        }.value
    }

    // Returns a note when part of the action was skipped. `mark`: see `DeleteConfirmation.mark`.
    // `isTyped`: false for a name that nobody has typed: the app's own hidden one, or the one an item had before.
    @discardableResult
    static func perform(_ action: FileAction, at location: Location, pending: PendingLocalAction? = nil, mark: String? = nil,
                        isTyped: Bool = true) async throws -> String? {
        if isTyped, pending?.undoRename != true {
            switch action {
            case let .createFolder(name), let .createFile(name): try HiddenNames.refuse(name)
            case let .rename(entry, name): if name != entry.name { try HiddenNames.refuse(name) }
            case .delete: break
            }
        }
        switch location {
        case .selectedFiles: throw ExplorerError("Open the containing folder in this pane to change its contents.")
        case let .place(place):
            guard let root = await Places.shared.root(place) else { throw ExplorerError("Open the top of \(place.title) first.") }
            let appFolders = "App folders can’t be renamed or deleted here. Long-press one to rename or remove it from the list."
            switch action {
            case .createFolder, .createFile:
                break
            case let .rename(entry, _):
                guard entry.placeRole == .rootItem else { throw ExplorerError(appFolders) }
            case let .delete(entries):
                // Only items stored at the top level live in the saved folder; app folders are skipped.
                let top = entries.filter { $0.placeRole == .rootItem }
                guard !top.isEmpty else { throw ExplorerError(appFolders) }
                try await perform(.delete(top), at: .folder(root, root.url), pending: pending)
                let skipped = entries.count - top.count
                guard skipped > 0 else { return nil }
                return "Deleted \(top.count). Skipped \(skipped) app \(skipped == 1 ? "folder" : "folders"); long-press one to remove it from the list."
            }
            return try await perform(action, at: .folder(root, root.url), pending: pending, isTyped: isTyped)
        case let .folder(grant, folder):
            try await Task.detached {
                try withExtendedLifetime(grant) {
                    try Files.write(folder) { parent in
                        // Build 74: finish or undo earlier interrupted changes here before a new one.
                        OperationRecovery.shared.recoverLocalQuietly(in: parent)
                        switch action {
                        case let .createFolder(name):
                            try Files.fm.createDirectory(at: parent.appendingPathComponent(try safeName(name)), withIntermediateDirectories: false)
                        case let .createFile(name):
                            let normalized = try PlainTextFile.normalizedNewName(name)
                            let target = parent.appendingPathComponent(normalized)
                            guard !Files.fm.fileExists(atPath: target.path) else { throw ExplorerError("That name already exists.", why: .nameTaken) }
                            try Data().write(to: target, options: .atomic)
                        case let .rename(entry, name):
                            let old = parent.appendingPathComponent(try safeName(entry.name))
                            let new = parent.appendingPathComponent(try safeName(name))
                            try pending?.check(old)
                            try renameLocal(from: old, to: new)
                        case let .delete(entries):
                            let urls = try entries.map { parent.appendingPathComponent(try safeName($0.name)) }
                            for url in urls { try pending?.check(url) }
                            for url in urls {
                                try pending?.check(url)
                                try Files.fm.removeItem(at: url)
                            }
                        }
                    }
                }
            }.value
            return nil
        case let .share(server, path):
            switch action {
            case let .createFolder(name):
                try await server.backend.createDirectory(atPath: server.child(path, try Transfer.windowsName(name)))
            case .createFile:
                throw ExplorerError("Create the text file in a folder on this iPhone, then copy it to the share.")
            case let .rename(entry, name):
                let siblings = try await server.entries(path).map(\.name)
                try await renameOnShare(entry, to: name, siblings: siblings,
                                        remote: SMBDirectory(server: server, path: path), in: ShareFolder(server, path))
            case let .delete(entries):
                try checkRemoteDelete(entries, against: await server.entries(path))
                for entry in entries {
                    let name = try safeName(entry.name)
                    // Build 84: a deletion that takes only this very file. The other one would go on into a folder that has got its name.
                    if !entry.isFolder, let look = entry.look, look.isTold, server.backend.deletesOnlyFiles {
                        let end = try await Task.detached {
                            try await SMBOperationDirectory(server: server, path: path).delete(name, like: look)
                        }.value
                        if end != .deleted, end != .gone { throw ExplorerError(ReplaceWords.deleteStopped(name, end)) }
                    } else {
                        try await server.backend.removeItem(atPath: server.child(path, name))
                    }
                }
            }
            return nil
        case let .sftp(session, path):
            _ = try? await OperationRecovery.shared.recover(in: .sftp(session, path),
                                                            directory: SFTPOperationDirectory(session: session, path: path))
            switch action {
            case let .createFolder(name):
                try await session.createDirectory(atPath: session.child(path, try safeName(name)))
            case let .createFile(name):
                let normalized = try PlainTextFile.normalizedNewName(name)
                let siblings = try await session.entries(path).map(\.name)
                guard !siblings.contains(normalized) else { throw ExplorerError("That name already exists.", why: .nameTaken) }
                let tmp = try Files.workspace()
                defer { try? Files.fm.removeItem(at: tmp) }
                let empty = tmp.appendingPathComponent(normalized)
                try Data().write(to: empty, options: .withoutOverwriting)
                try await session.uploadFile(at: empty, toPath: session.child(path, normalized), replacing: false)
            case let .rename(entry, name):
                let cleanNew = try safeName(name)
                let cleanOld = try safeName(entry.name)
                if cleanOld == cleanNew { return nil }
                let siblings = try await session.entries(path).map(\.name)
                guard !siblings.contains(cleanNew) else { throw ExplorerError("That name already exists.", why: .nameTaken) }
                try await OperationRecovery.shared.takeAlong(.here(cleanOld), to: cleanNew,
                                                             in: SFTPOperationDirectory(session: session, path: path)) {
                    try await session.rename(at: session.child(path, cleanOld), to: session.child(path, cleanNew))
                }
            case let .delete(entries):
                try checkRemoteDelete(entries, against: await session.entries(path))
                for entry in entries {
                    try await session.removeRecursive(atPath: session.child(path, try safeName(entry.name)), isFolder: entry.isFolder)
                }
            }
            return nil
        case let .webdav(session, path):
            _ = try? await OperationRecovery.shared.recover(in: .webDAV(session, path),
                                                            directory: WebDAVOperationDirectory(session: session, path: path))
            switch action {
            case let .createFolder(name):
                try await session.createDirectory(atPath: session.child(path, try safeName(name)))
            case let .createFile(name):
                let normalized = try PlainTextFile.normalizedNewName(name)
                let siblings = try await session.entries(path).map(\.name)
                guard !siblings.contains(normalized) else { throw ExplorerError("That name already exists.", why: .nameTaken) }
                let tmp = try Files.workspace()
                defer { try? Files.fm.removeItem(at: tmp) }
                let empty = tmp.appendingPathComponent(normalized)
                try Data().write(to: empty, options: .withoutOverwriting)
                try await session.uploadFile(at: empty, toPath: session.child(path, normalized), replacing: false)
            case let .rename(entry, name):
                let cleanNew = try safeName(name)
                let cleanOld = try safeName(entry.name)
                if cleanOld == cleanNew { return nil }
                let siblings = try await session.entries(path).map(\.name)
                let caseOnly = cleanOld.caseInsensitiveCompare(cleanNew) == .orderedSame
                if !caseOnly && siblings.contains(where: { $0 == cleanNew }) {
                    throw ExplorerError("That name already exists.", why: .nameTaken)
                }
                let folder = WebDAVOperationDirectory(session: session, path: path)
                try await OperationRecovery.shared.takeAlong(.here(cleanOld), to: cleanNew, in: folder) {
                    try await rename(cleanOld, to: cleanNew, in: folder)
                }
            case let .delete(entries):
                // Taken before the list: when the PC restarts in between, it refuses this mark and nothing is deleted.
                let mark = mark ?? session.activeRootStamp
                try checkRemoteDelete(entries, against: await session.entries(path))
                for entry in entries {
                    try await delete(try safeName(entry.name), in: WebDAVOperationDirectory(session: session, path: path), mark: mark)
                }
            }
            return nil
        case .archive:
            throw ExplorerError("Archives are read-only. Use Extract here to change their contents.", why: .readOnly)
        case .photos:
            guard case let .delete(entries) = action, entries.allSatisfy({ !$0.isFolder }) else {
                throw ExplorerError("This operation is unavailable in Photos.", why: .unsupported)
            }
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: entries.map(\.id), options: nil)
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            }
            return nil
        }
    }

    static func createTextFile(named requested: String, at location: Location) async throws -> (url: URL, keep: AnyObject) {
        switch location {
        case let .folder(grant, folder):
            let url = try await Task.detached {
                try withExtendedLifetime(grant) { try PlainTextFile.create(named: requested, in: folder) }
            }.value
            return (url, grant)
        case let .place(place):
            guard let root = await Places.shared.root(place) else { throw ExplorerError("Open the top of \(place.title) first.") }
            let url = try await Task.detached {
                try withExtendedLifetime(root) { try PlainTextFile.create(named: requested, in: root.url) }
            }.value
            return (url, root)
        default:
            throw ExplorerError("Open a folder on this iPhone to create a text file.")
        }
    }

    // MARK: Build 84: which answers of a WebDAV server are a yes

    /// Right after the list of the folder has shown that the new name is free. Without a clear yes the folder is read again, and
    /// nothing is sent a second time.
    private static func rename(_ old: String, to new: String, in folder: WebDAVOperationDirectory) async throws {
        let session = folder.session
        do {
            return try await session.moveByHand(from: session.child(folder.path, old), to: session.child(folder.path, new), mark: session.activeRootStamp)
        } catch where error is NoClearAnswer || error is URLError {
            guard let names = try? await names(in: folder, [old, new]) else { throw ExplorerError(ReplaceWords.renameNotSure(old)) }
            switch (names.contains(old), names.contains(new)) {
            case (false, true): return
            case (true, false): throw ExplorerError((error as? NoClearAnswer)?.words ?? ReplaceWords.renameNotDone(old))
            case (true, true): throw ExplorerError(ReplaceWords.renameInPart(old, new))
            case (false, false): throw ExplorerError(ReplaceWords.renameShowsNeither(old, new))
            }
        }
    }

    /// `mark`: see `DeleteConfirmation.mark`.
    private static func delete(_ name: String, in folder: WebDAVOperationDirectory, mark: String?) async throws {
        let session = folder.session
        do {
            return try await session.deleteByHand(atPath: session.child(folder.path, name), mark: mark)
        } catch where error is NoClearAnswer || error is URLError {
            guard let names = try? await names(in: folder, [name]) else { throw ExplorerError(ReplaceWords.deleteStopped(name, .noAnswer)) }
            guard names.contains(name) else { return }
            let unclear = error as? NoClearAnswer
            throw ExplorerError(unclear?.words ?? ReplaceWords.stillThere(name, inPart: unclear?.inPart == true))
        }
    }

    /// The list of the folder. Hidden names aren't in it, so each of those is looked at by itself.
    private static func names(in folder: WebDAVOperationDirectory, _ wanted: [String]) async throws -> Set<String> {
        Set(try await folder.items(naming: Set(wanted.filter(HiddenNames.isLeftOut))).map(\.name))
    }

    static func renameLocal(from old: URL, to new: URL, recovery: OperationRecovery = .shared) throws {
        if old.path.utf8.elementsEqual(new.path.utf8) { return }
        if try renameAlias(from: old, to: new) {
            if Darwin.rename(old.path, new.path) == 0 { return }
            // Build 74: the hidden step is recorded first, so a relaunch puts the item back under a name.
            let folder = old.deletingLastPathComponent()
            let step = OperationRecord.RenameStep(original: old.lastPathComponent, hidden: ".NX-rename-" + UUID().uuidString,
                                                  target: new.lastPathComponent, identity: try? ItemIdentity.local(old))
            var record = OperationRecord.rename(in: .local(folder), steps: [step], launch: recovery.launch)
            try recovery.begin(record)
            let temp = folder.appendingPathComponent(step.hidden)
            do {
                try recovery.pass("rename.before-hide.0")
                try Files.fm.moveItem(at: old, to: temp)
            } catch {
                if error is OperationRecovery.Interrupted { recovery.release(record.id) } else { recovery.finish(record.id) }
                throw error
            }
            do {
                try recovery.pass("rename.after-hide.0")
                try recovery.pass("rename.before-publish.0")
                try Files.fm.moveItem(at: temp, to: new)
            } catch {
                if error is OperationRecovery.Interrupted { recovery.release(record.id); throw error }
                try? Files.fm.moveItem(at: temp, to: old)
                _ = recovery.settleLocal(record, in: folder)
                throw error
            }
            do { try recovery.pass("rename.after-publish.0") } catch {
                recovery.release(record.id)
                throw error
            }
            recovery.commit(&record)
            recovery.finish(record.id)
            return
        }
        try Files.fm.moveItem(at: old, to: new)
    }

    // Ask the filesystem whether both spellings name the very same entry.
    // A dangling link is occupied. Two hard links are separate entries.
    static func renameAlias(from old: URL, to new: URL) throws -> Bool {
        var a = stat(), b = stat()
        guard lstat(new.path, &b) == 0 else {
            if errno == ENOENT { return false }
            throw LocalRevision.refused
        }
        guard lstat(old.path, &a) == 0, a.st_ino != 0, a.st_dev == b.st_dev, a.st_ino == b.st_ino,
              a.st_mode & S_IFMT == S_IFDIR || (a.st_mode & S_IFMT == S_IFREG && a.st_nlink == 1)
        else { throw ExplorerError("That name already exists.", why: .nameTaken) }
        return true
    }

    static func renameOnShare(_ entry: Entry, to name: String, siblings: [String], remote: RecoveryDirectory,
                              in folder: ShareFolder, recovery: ShareRecovery = .shared) async throws {
        _ = try Transfer.windowsName(name)
        let current = try safeName(entry.name)
        if current == name { return }
        if siblings.contains(where: { $0 != current && $0.caseInsensitiveCompare(name) == .orderedSame }) {
            throw ExplorerError("That name already exists.", why: .nameTaken)
        }
        if current.caseInsensitiveCompare(name) == .orderedSame {
            try await recovery.renameCaseOnly(in: folder, remote: remote, from: current, to: name)
        } else {
            try await remote.rename(current, to: name)
        }
    }

    static func clearTemporaryFiles() async throws {
        try await Task.detached {
            for url in try Files.fm.contentsOfDirectory(at: Files.fm.temporaryDirectory, includingPropertiesForKeys: nil) {
                guard url.lastPathComponent.hasPrefix("NX-"), !Files.isProtectedWorkspace(url) else { continue }
                try Files.fm.removeItem(at: url)
            }
        }.value
    }
}
