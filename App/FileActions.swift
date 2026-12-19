import Darwin
import Foundation
import Photos

enum FileAction {
    case createFolder(String)
    case createFile(String)
    case rename(Entry, String)
    case delete([Entry])
}

// Capture once while offering Undo. A new object at the same name is never a substitute.
struct PendingLocalAction {
    let revisions: [String: LocalRevision]
    let undoRename: Bool

    init(_ entries: [Entry], in folder: URL, undoRename: Bool = false) throws {
        var result: [String: LocalRevision] = [:]
        for entry in entries {
            let name = try safeName(entry.name)
            guard result[name] == nil else { throw LocalRevision.refused }
            result[name] = try LocalRevision.read(folder.appendingPathComponent(name), deep: false)
        }
        self.revisions = result
        self.undoRename = undoRename
    }

    func check(_ url: URL) throws {
        let actual = try LocalRevision.read(url, deep: false)
        guard let expected = revisions[url.lastPathComponent], actual == expected else { throw LocalRevision.refused }
    }
}

enum FileActions {
    // Returns a note when part of the action was skipped.
    @discardableResult
    static func perform(_ action: FileAction, at location: Location, pending: PendingLocalAction? = nil) async throws -> String? {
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
            return try await perform(action, at: .folder(root, root.url), pending: pending)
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
                            guard !Files.fm.fileExists(atPath: target.path) else { throw ExplorerError("That name already exists.") }
                            try Data().write(to: target, options: .atomic)
                        case let .rename(entry, name):
                            let old = parent.appendingPathComponent(try safeName(entry.name))
                            let new = parent.appendingPathComponent(try safeName(name))
                            try pending?.check(old)
                            if pending?.undoRename == true, Files.fm.fileExists(atPath: new.path),
                               old.path.lowercased() != new.path.lowercased() { throw LocalRevision.refused }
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
                for entry in entries { try await server.backend.removeItem(atPath: server.child(path, try safeName(entry.name))) }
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
                guard !siblings.contains(normalized) else { throw ExplorerError("That name already exists.") }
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
                guard !siblings.contains(cleanNew) else { throw ExplorerError("That name already exists.") }
                try await session.rename(at: session.child(path, cleanOld), to: session.child(path, cleanNew))
            case let .delete(entries):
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
                guard !siblings.contains(normalized) else { throw ExplorerError("That name already exists.") }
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
                    throw ExplorerError("That name already exists.")
                }
                try await session.rename(at: session.child(path, cleanOld), to: session.child(path, cleanNew), overwrite: false)
            case let .delete(entries):
                for entry in entries {
                    try await session.remove(atPath: session.child(path, try safeName(entry.name)))
                }
            }
            return nil
        case .archive:
            throw ExplorerError("Archives are read-only. Use Extract here to change their contents.")
        case .photos:
            guard case let .delete(entries) = action, entries.allSatisfy({ !$0.isFolder }) else {
                throw ExplorerError("This operation is unavailable in Photos.")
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

    static func renameLocal(from old: URL, to new: URL, recovery: OperationRecovery = .shared) throws {
        if old.path == new.path { return }
        if Files.fm.fileExists(atPath: new.path) {
            guard sameFile(old, new) else { throw ExplorerError("That name already exists.") }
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

    private static func sameFile(_ a: URL, _ b: URL) -> Bool {
        guard let first = (try? a.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier,
              let second = (try? b.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier else { return false }
        return first.isEqual(second)
    }

    static func renameOnShare(_ entry: Entry, to name: String, siblings: [String], remote: RecoveryDirectory,
                              in folder: ShareFolder, recovery: ShareRecovery = .shared) async throws {
        _ = try Transfer.windowsName(name)
        let current = try safeName(entry.name)
        if current == name { return }
        if siblings.contains(where: { $0 != current && $0.caseInsensitiveCompare(name) == .orderedSame }) {
            throw ExplorerError("That name already exists.")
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
