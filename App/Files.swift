import Darwin
import Foundation
import CryptoKit
import ZIPFoundation

// Consent binds the object and its parent, even if the path is reused.
// A same-directory rename changes ctime. The remaining fields must survive it.
struct LocalRevision: Equatable, Sendable {
    let stable: String
    let changed: String
    var token: String { stable + "|" + changed }

    static func read(_ url: URL, deep: Bool = true, deleting: Bool = false,
                     visit: () throws -> Void = {}) throws -> Self {
        var file = stat(), parent = stat()
        guard lstat(url.path, &file) == 0, lstat(url.deletingLastPathComponent().path, &parent) == 0,
              parent.st_mode & S_IFMT == S_IFDIR, file.st_ino != 0,
              file.st_mode & S_IFMT == S_IFREG || file.st_mode & S_IFMT == S_IFDIR else { throw refused }
        let contents = deep && file.st_mode & S_IFMT == S_IFDIR ? try ItemIdentity.contentsFingerprint(url, deleting: deleting, visit: visit) : ""
        func time(_ value: timespec) -> String { "\(value.tv_sec).\(value.tv_nsec)" }
        let id = "\(parent.st_dev):\(parent.st_ino):\(file.st_dev):\(file.st_ino):\(file.st_mode):\(file.st_size)"
        return Self(stable: "\(id):\(time(file.st_birthtimespec)):\(time(file.st_mtimespec)):\(contents)",
                    changed: time(file.st_ctimespec))
    }

    static var refused: ExplorerError {
        ExplorerError("The item changed or could not be checked. Refresh the folder and try again, or choose Keep Both.", why: .changed)
    }
    static func check(_ url: URL, expected: String?) throws {
        guard let expected else { return }
        let current = try read(url)
        guard current.token == expected else { throw refused }
    }
}

enum Files {
    static let fm = FileManager.default
    static func read<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { item in
            result = Result { try body(item) }
        }
        if let error { throw error }
        guard let result else { throw ExplorerError("Could not open the selected item.", why: .noAccess) }
        return try result.get()
    }
    /// Build 79 (NX079-01): a coordinated read for a search. Cancel ends it while it still waits for whoever holds the
    /// item, and each call has its own coordinator and covers one folder list or one file. A granted read is background
    /// work for iOS, which ends an app that holds one for too long, so none may last as long as a search.
    static func read<T>(_ url: URL, control: ScanControl, _ body: (URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator()
        let wait = try control.waiting { coordinator.cancel() }
        var error: NSError?
        var result: Result<T, Error>?
        coordinator.coordinate(readingItemAt: url, options: [], error: &error) { item in
            control.waited(wait)
            result = Result {
                try control.check()
                return try body(item)
            }
        }
        control.waited(wait)
        if let result { return try result.get() }
        try control.check()
        if let error, error.domain == NSCocoaErrorDomain, error.code == NSUserCancelledError {
            // Nobody pressed Cancel: iOS ends a wait when it suspends the app.
            control.stop(.interrupted)
            throw ScanControl.Interrupted()
        }
        if let error { throw error }
        throw ExplorerError("Could not open the selected item.", why: .noAccess)
    }
    static func write<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &error) { item in
            result = Result { try body(item) }
        }
        if let error { throw error }
        guard let result else { throw ExplorerError("Could not write to this folder.", why: .noAccess) }
        return try result.get()
    }

    private static let workspaceLock = NSLock()
    private static var protectedWorkspaces: [String: Int] = [:]

    static func protectWorkspace(_ url: URL) {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        workspaceLock.lock()
        protectedWorkspaces[key, default: 0] += 1
        workspaceLock.unlock()
    }
    static func releaseWorkspace(_ url: URL) {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        workspaceLock.lock()
        if let count = protectedWorkspaces[key] {
            if count <= 1 { protectedWorkspaces.removeValue(forKey: key) }
            else { protectedWorkspaces[key] = count - 1 }
        }
        workspaceLock.unlock()
    }
    static func isProtectedWorkspace(_ url: URL) -> Bool {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        workspaceLock.lock()
        defer { workspaceLock.unlock() }
        return (protectedWorkspaces[key] ?? 0) > 0
    }

    static func workspace() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("NX-" + UUID().uuidString)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    // On the same volume files are cloned, which is instant and takes no extra space.
    // Across volumes, such as a USB drive, they are streamed in chunks so progress and Cancel work.
    static func copyTree(_ source: URL, to target: URL, clone: Bool = true, meter: TransferMeter? = nil) throws {
        try copyTreeNode(source, to: target, clone: clone, meter: meter, isRoot: true)
    }
    private static func copyTreeNode(_ source: URL, to target: URL, clone: Bool, meter: TransferMeter?, isRoot: Bool) throws {
        try meter?.check()
        let rawName = source.lastPathComponent
        if let realName = Directory.cloudStubName(rawName) {
            let realURL = source.deletingLastPathComponent().appendingPathComponent(realName)
            try? fm.startDownloadingUbiquitousItem(at: realURL)
            try read(realURL) { coordinated in
                try copyTreeNode(coordinated, to: target, clone: clone, meter: meter, isRoot: isRoot)
            }
            return
        }
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .ubiquitousItemDownloadingStatusKey]
        let info = try source.resourceValues(forKeys: keys)
        if info.isSymbolicLink == true {
            if isRoot { throw ExplorerError("Copying symbolic links is unsupported.", why: .unsupported) }
            return
        }
        if info.isDirectory == true {
            try fm.createDirectory(at: target, withIntermediateDirectories: false)
            let items = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            var seen = Set<String>()
            let realItems = items.filter { Directory.cloudStubName($0.lastPathComponent) == nil }
            let stubItems = items.filter { Directory.cloudStubName($0.lastPathComponent) != nil }
            for item in realItems + stubItems {
                let name = item.lastPathComponent
                if HiddenNames.isLeftOut(name) { continue }
                let logical = Directory.cloudStubName(name) ?? name
                guard seen.insert(logical.lowercased()).inserted else { continue }
                try copyTreeNode(item, to: target.appendingPathComponent(try safeName(logical)), clone: clone, meter: meter, isRoot: false)
            }
        } else if info.isRegularFile == true {
            if info.ubiquitousItemDownloadingStatus == .notDownloaded {
                try? fm.startDownloadingUbiquitousItem(at: source)
                try read(source) { coordinated in
                    if clone {
                        try fm.copyItem(at: coordinated, to: target)
                        let size = (try? coordinated.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? info.fileSize ?? 0
                        meter?.add(Int64(size))
                    } else {
                        try streamCopy(coordinated, to: target, meter: meter)
                    }
                }
            } else if clone {
                try fm.copyItem(at: source, to: target)
                meter?.add(Int64(info.fileSize ?? 0))
            } else {
                try streamCopy(source, to: target, meter: meter)
            }
        } else if isRoot {
            throw ExplorerError("Unsupported file type.", why: .unsupported)
        }
    }
    // Before a copy-then-delete move, account for every source entry, including hidden files.
    // Reject anything the copy worker would omit or merge.
    static func moveSnapshot(_ root: URL, meter: TransferMeter) throws -> [String: String] {
        var result = [String: String]()
        func visit(_ url: URL, _ key: String, _ depth: Int) throws {
            try meter.check()
            guard depth <= 128 else { throw ExplorerError("Folder nesting is too deep for a safe move.") }
            let attrs = try fm.attributesOfItem(atPath: url.path)
            guard let kind = attrs[.type] as? FileAttributeType, kind == .typeRegular || kind == .typeDirectory,
                  let inode = attrs[.systemFileNumber] as? NSNumber, let time = attrs[.modificationDate] as? Date else {
                throw ExplorerError("This item cannot be verified for a move. The original was kept.")
            }
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            result[key] = "\(inode)|\(time.timeIntervalSince1970.bitPattern)|\(size)"
            if kind == .typeDirectory {
                var seen = Set<String>()
                for child in try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                    let n = child.lastPathComponent
                    guard !HiddenNames.isLeftOut(n), Directory.cloudStubName(n) == nil, seen.insert(n.lowercased()).inserted else {
                        throw ExplorerError("This folder has hidden transfer items, cloud placeholders or conflicting names. The original was kept.")
                    }
                    try visit(child, key + "/" + n, depth + 1)
                }
            }
        }
        try visit(root, "", 0)
        return result
    }

    static func streamCopy(_ source: URL, to target: URL, meter: TransferMeter?) throws {
        guard fm.createFile(atPath: target.path, contents: nil) else { throw ExplorerError("Couldn’t create “\(target.lastPathComponent)”.") }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        let expected = try input.seekToEnd()
        try input.seek(toOffset: 0)
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty {
            try meter?.check()
            try output.write(contentsOf: chunk)
            meter?.add(Int64(chunk.count))
        }
        guard try output.offset() == expected else { throw ExplorerError("The source changed during the copy.", why: .sourceChanged) }
        try output.synchronize()
        if let date = try? source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            var values = URLResourceValues()
            values.contentModificationDate = date
            var copy = target
            try? copy.setResourceValues(values)
        }
    }
    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        guard let first = (try? a.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier,
              let second = (try? b.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier else { return false }
        return first.isEqual(second)
    }
    // The storage an item belongs to: a Files provider's storage, an iCloud container or an app's container.
    // A move renames only inside one of these; between them it copies (a clone on the same volume) and deletes,
    // so iCloud and other providers see a new item instead of a file that left them behind their back.
    static func storageArea(_ url: URL) -> String {
        let parts = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        for (index, part) in parts.enumerated() {
            if part == "File Provider Storage" { return parts[...index].joined(separator: "/") }
            if part == "Mobile Documents", index + 1 < parts.count { return parts[...(index + 1)].joined(separator: "/") }
        }
        for (index, part) in parts.enumerated() where (part == "Application" || part == "AppGroup") && index + 1 < parts.count {
            return parts[...(index + 1)].joined(separator: "/")
        }
        return ""
    }
    static func samePath(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }
    // A folder can't be copied or moved into itself or one of its subfolders.
    static func guardNotInside(_ source: URL, _ folder: URL) throws {
        if samePath(source, folder) || isInside(folder, source) {
            throw ExplorerError("A folder can’t be copied or moved into itself.")
        }
    }
    // True when item is somewhere inside folder.
    static func isInside(_ item: URL, _ folder: URL) -> Bool {
        let inner = item.standardizedFileURL.resolvingSymlinksInPath().path
        let outer = folder.standardizedFileURL.resolvingSymlinksInPath().path
        return inner.hasPrefix(outer.hasSuffix("/") ? outer : outer + "/")
    }
    // "photo.jpg" becomes "photo 2.jpg", then "photo 3.jpg", until the name is free.
    // A folder keeps its whole name, so "Pack.zip - extracted" becomes "Pack.zip - extracted 2".
    static func uniqueName(_ name: String, isFolder: Bool = false, taken: (String) -> Bool) -> String {
        guard taken(name) else { return name }
        var type = isFolder ? "" : (name as NSString).pathExtension
        if type.count > 12 || type.contains(where: { !$0.isLetter && !$0.isNumber }) { type = "" }
        let base = type.isEmpty ? name : String(name.dropLast(type.count + 1))
        var number = 2
        while true {
            let candidate = type.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(type)"
            if !taken(candidate) { return candidate }
            number += 1
        }
    }
    // Moves a finished item to its final name. An item it replaces is kept aside until the move succeeds.
    // Build 74: the replacement is recorded before the original moves, so a relaunch can finish or undo it.
    static func place(_ item: URL, at final: URL, replacing: Bool, expected: String? = nil, recovery: OperationRecovery = .shared) throws {
        let folder = final.deletingLastPathComponent()
        recovery.recoverLocalQuietly(in: folder)
        try LocalRevision.check(final, expected: expected)
        guard fm.fileExists(atPath: final.path) else {
            guard expected == nil else { throw LocalRevision.refused }
            try fm.moveItem(at: item, to: final)
            return
        }
        guard replacing else { throw ExplorerError("“\(final.lastPathComponent)” already exists. Choose a different folder.", why: .nameTaken) }
        let oldKind = try final.resourceValues(forKeys: [.isDirectoryKey]).isDirectory
        let newKind = try item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory
        guard let oldKind, let newKind, oldKind == newKind else { throw ExplorerError("A file and folder cannot replace one another.") }
        var record = OperationRecord.replace(in: .local(folder), name: final.lastPathComponent, backupPrefix: ".NX-old-",
                                             original: try ItemIdentity.local(final), incoming: try ItemIdentity.local(item),
                                             launch: recovery.launch)
        // Without room for the record nothing moves.
        try recovery.begin(record)
        let aside = folder.appendingPathComponent(record.backup)
        do {
            try recovery.pass("replace.before-backup")
            try LocalRevision.check(final, expected: expected)
            try fm.moveItem(at: final, to: aside)
        } catch {
            if error is OperationRecovery.Interrupted { recovery.release(record.id) } else { recovery.finish(record.id) }
            throw error
        }
        var backupRevision: String?
        do {
            try recovery.pass("replace.after-backup")
            try recovery.pass("replace.before-publish")
            if let expected {
                let backup = try LocalRevision.read(aside)
                guard expected.hasPrefix(backup.stable + "|") else { throw LocalRevision.refused }
                backupRevision = backup.token
            }
            try fm.moveItem(at: item, to: final)
        } catch {
            if error is OperationRecovery.Interrupted { recovery.release(record.id); throw error }
            if !fm.fileExists(atPath: final.path) { try? fm.moveItem(at: aside, to: final) }
            if !recovery.settleLocal(record, in: folder) {
                throw ExplorerError("“\(final.lastPathComponent)” could not be replaced. Its original is kept; reopen this folder to finish recovery.")
            }
            throw error
        }
        do {
            try recovery.pass("replace.after-publish")
            recovery.commit(&record)
            try recovery.pass("replace.after-commit")
            try recovery.pass("replace.before-cleanup")
            do {
                try LocalRevision.check(aside, expected: backupRevision)
            } catch {
                // A changed backup must stay visible even if its old timestamp was restored.
                record.original = nil
                try? recovery.update(record)
                _ = recovery.settleLocal(record, in: folder)
                throw error
            }
        } catch {
            recovery.release(record.id)
            throw error
        }
        if (try? fm.removeItem(at: aside)) == nil {
            // The replacement is published; the backup is removed by the next recovery.
            recovery.release(record.id)
            return
        }
        do { try recovery.pass("replace.after-cleanup") } catch {
            recovery.release(record.id)
            throw error
        }
        recovery.finish(record.id)
    }
    // Stage in private tmp for our own volume, or inside the destination for moves and providers.
    static func copy(_ source: URL, into folder: URL, as name: String, replacing: Bool, meter: TransferMeter?, expected: String? = nil, moving: Bool = false) throws {
        var coordination: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], writingItemAt: folder, options: [], error: &coordination) { from, destination in
            do {
                try guardNotInside(from, destination)
                let cleanup = CopyCleanup.shared
                let temp = fm.temporaryDirectory
                let useTemp = !moving && cleanup.privateStaging(for: destination)
                    && !samePath(temp, from) && !isInside(temp, from)
                let staging = (useTemp ? temp : destination).appendingPathComponent(".NX-" + UUID().uuidString)
                try fm.createDirectory(at: staging, withIntermediateDirectories: false)
                defer { cleanup.discard(staging) }
                let item = staging.appendingPathComponent(try safeName(name))
                if !moving { try? cleanup.begin(staging, source: from, copyName: item.lastPathComponent) }
                try copyTree(from, to: item, clone: sameVolume(from, destination), meter: meter)
                if !moving && !useTemp { try? cleanup.finished(staging, only: item, meter: meter) }
                try meter?.check()
                try place(item, at: destination.appendingPathComponent(try safeName(name)), replacing: replacing, expected: expected)
            } catch { failure = HiddenNames.asShown(error, destination.appendingPathComponent(name)) }
        }
        if let coordination { throw coordination }
        if let failure { throw failure }
    }
    // A move on the same volume only renames, so it is instant.
    static func move(_ source: URL, into folder: URL, as name: String, replacing: Bool, expected: String? = nil) throws {
        try guardNotInside(source, folder)
        let target = folder.appendingPathComponent(try safeName(name))
        let coordinator = NSFileCoordinator()
        var coordination: NSError?
        var failure: Error?
        coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: target, options: .forReplacing, error: &coordination) { from, to in
            do {
                try place(from, at: to, replacing: replacing, expected: expected)
                coordinator.item(at: from, didMoveTo: to)
            } catch { failure = error }
        }
        if let coordination { throw coordination }
        if let failure { throw failure }
    }
    /// `check` is the last look at the item, once nothing else can write to it; if it throws, the item stays.
    static func remove(_ url: URL, ifUnchanged snapshot: [String:String]? = nil, meter: TransferMeter? = nil,
                       check: ((URL) throws -> Void)? = nil) throws {
        var coordination: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &coordination) { item in
            do {
                if let snapshot, let meter {
                    guard try moveSnapshot(item, meter: meter) == snapshot else {
                        throw ExplorerError("The source changed. The copy was saved and the original kept.", why: .sourceChanged)
                    }
                    try meter.check()
                }
                try check?(item)
                try fm.removeItem(at: item)
            } catch { failure = error }
        }
        if let coordination { throw coordination }
        if let failure { throw failure }
    }
    // Gives a finished item in a staging folder its final name in the destination.
    static func publish(_ item: URL, into folder: URL, as name: String, replacing: Bool, expected: String? = nil,
                        progress: Progress? = nil) throws {
        try write(folder) { destination in
            if let progress, progress.isCancelled || Task.isCancelled { throw CancellationError() }
            try place(item, at: destination.appendingPathComponent(try safeName(name)), replacing: replacing, expected: expected)
        }
    }
    // Creates a hidden staging folder inside a destination, so new items never need a temporary copy.
    static func staging(in folder: URL) throws -> URL {
        try write(folder) { destination in
            let staging = destination.appendingPathComponent(".NX-" + UUID().uuidString)
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            return staging
        }
    }
    struct Measure: Equatable {
        var files = 0
        var folders = 0
        var bytes: Int64 = 0
        var complete = true
    }
    // Adds up a folder's files, subfolders and size without downloading iCloud items.
    static func measure(_ folder: URL, meter: TransferMeter? = nil) throws -> Measure {
        var result = Measure()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else { return result }
        for case let url as URL in walker {
            try meter?.check()
            guard let info = try? url.resourceValues(forKeys: Set(keys)), info.isSymbolicLink != true else { continue }
            if info.isDirectory == true {
                result.folders += 1
            } else {
                result.files += 1
                result.bytes += Int64(info.fileSize ?? 0)
            }
        }
        return result
    }
    static func publish(_ source: URL, into folder: URL) throws {
        try write(folder) { destination in
            let final = destination.appendingPathComponent(try safeName(source.lastPathComponent))
            guard !fm.fileExists(atPath: final.path) else { throw ExplorerError("“\(final.lastPathComponent)” already exists. Choose a different folder.", why: .nameTaken) }
            let staging = destination.appendingPathComponent(".NX-" + UUID().uuidString)
            defer { try? fm.removeItem(at: staging) }
            try copyTree(source, to: staging)
            try fm.moveItem(at: staging, to: final)
        }
    }
    @discardableResult
    static func zip(_ item: URL, progress: Progress = Progress(totalUnitCount: 0)) throws -> URL {
        try zip([item], named: item.lastPathComponent + ".zip", in: item.deletingLastPathComponent(), progress: progress)
    }
    // One ZIP from one or more items in the same folder, written next to them.
    @discardableResult
    static func zip(_ items: [URL], named requested: String, in folder: URL, progress: Progress = Progress(totalUnitCount: 0)) throws -> URL {
        func check() throws {
            if progress.isCancelled || Task.isCancelled { throw CancellationError() }
        }
        try check()
        guard !items.isEmpty else { throw ExplorerError("Select the items to put in the ZIP.") }
        var name = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = "Archive" }
        if (name as NSString).pathExtension.lowercased() != "zip" { name += ".zip" }
        name = try safeName(name)
        let scratch = try Files.staging(in: folder)
        defer { try? fm.removeItem(at: scratch) }
        let output = scratch.appendingPathComponent(name)
        let archive = try Archive(url: output, accessMode: .create)
        let childKeys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey]
        for item in items {
            try check()
            // Trigger iCloud download and read through the coordinated URL.
            try? fm.startDownloadingUbiquitousItem(at: item)
            try read(item) { coordinated in
                let base = coordinated.deletingLastPathComponent()
                let info = try coordinated.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard info.isSymbolicLink != true else { return }
                try archive.addEntry(with: coordinated.lastPathComponent, relativeTo: base, compressionMethod: .deflate, progress: progress)
                guard info.isDirectory == true,
                      let walker = fm.enumerator(at: coordinated, includingPropertiesForKeys: childKeys) else { return }
                let root = coordinated.standardizedFileURL.resolvingSymlinksInPath().path
                var seen = Set<String>()
                for case let child as URL in walker {
                    try check()
                    let raw = child.lastPathComponent
                    if HiddenNames.isLeftOut(raw) { continue }
                    let target: URL
                    if let realName = Directory.cloudStubName(raw) {
                        target = child.deletingLastPathComponent().appendingPathComponent(realName)
                        try? fm.startDownloadingUbiquitousItem(at: target)
                        try read(target) { _ in }
                    } else {
                        target = child
                    }
                    let childInfo = try? target.resourceValues(forKeys: Set(childKeys))
                    if childInfo?.isSymbolicLink == true { continue }
                    if childInfo?.ubiquitousItemDownloadingStatus == .notDownloaded {
                        try? fm.startDownloadingUbiquitousItem(at: target)
                        try read(target) { _ in }
                    }
                    let full = target.standardizedFileURL.resolvingSymlinksInPath().path
                    guard full.hasPrefix(root + "/"), seen.insert(full.lowercased()).inserted else { continue }
                    let relative = coordinated.lastPathComponent + "/" + full.dropFirst(root.count + 1)
                    try archive.addEntry(with: relative, relativeTo: base, compressionMethod: .deflate, progress: progress)
                }
            }
        }
        let final = uniqueName(name) { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
        try check()
        try publish(output, into: folder, as: final, replacing: false, progress: progress)
        return folder.appendingPathComponent(final)
    }
    /// `onPiece` hears the size of each piece read and may throw to end it.
    static func digest(_ url: URL, onPiece: (Int) throws -> Void = { _ in }) throws -> SHA256.Digest {
        var hash = SHA256()
        try pieces(of: url) { piece in
            hash.update(data: piece)
            try onPiece(piece.count)
        }
        return hash.finalize()
    }
    /// Build 79 (NX079-01, D6): reads a file piece by piece and lets each piece go before the next. Without a pool of
    /// its own, a loop outside the main thread can hold on to everything it has read until it ends, which is the whole
    /// file, and iOS ends an app that takes that much memory.
    static func pieces(of url: URL, size: Int = 1 << 20, _ body: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var more = true
        while more {
            more = try autoreleasepool {
                guard let piece = try handle.read(upToCount: size), !piece.isEmpty else { return false }
                try body(piece)
                return true
            }
        }
    }
}

struct ScanRoot {
    let label: String
    let grant: FolderGrant
    let url: URL

    init(label: String = "", grant: FolderGrant? = nil, url: URL) {
        self.label = label
        self.grant = grant ?? FolderGrant(url)
        self.url = url
    }
}

struct ScanReport {
    struct RankedFile: Equatable, Identifiable {
        let path: String
        let bytes: Int64
        let date: Date?
        var id: String { path }
    }

    struct ItemLocation: Equatable {
        let rootIndex: Int
        let relativePath: String
    }

    struct BatchDeleteOutcome: Equatable {
        var deletedFiles = 0
        var deletedFolders = 0
        var failures: [String] = []
        /// Build 79 (NX079-01): what is gone, as the report names it, and how much it held.
        var deleted: Set<String> = []
        var deletedBytes: Int64 = 0

        /// One line for the top of the list; the reasons for what stayed are shown apart.
        var summary: String {
            var gone: [String] = []
            if deletedFiles > 0 {
                gone.append("\(deletedFiles.formatted()) \(deletedFiles == 1 ? "file" : "files") (\(ByteCountFormatter.string(fromByteCount: deletedBytes, countStyle: .file)))")
            }
            if deletedFolders > 0 { gone.append("\(deletedFolders.formatted()) empty \(deletedFolders == 1 ? "folder" : "folders")") }
            var text = gone.isEmpty ? "Nothing was deleted." : "Deleted " + gone.joined(separator: " and ") + "."
            if !failures.isEmpty { text += " \(failures.count.formatted()) \(failures.count == 1 ? "item" : "items") stayed." }
            return text
        }
    }

    static let largestLimit = 25
    var groups: [[String]] = []
    var groupSizes: [Int64] = []
    var largestFiles: [RankedFile] = []
    var emptyFolders: [String] = []
    var fileSizes: [String: Int64] = [:]
    /// Build 79 (NX079-01): each file's date when it was found, to tell before a deletion whether it changed since.
    var fileDates: [String: Date] = [:]
    /// Build 80 (R1-01): each file's revision (inode, size, dates and change time) when it was listed, before any of its
    /// content was read. Kept only for the files in `groups` and `largestFiles`, the ones that can be deleted here.
    var fileRevisions: [String: LocalRevision] = [:]
    var locations: [String: ItemLocation] = [:]
    var skipped = 0
    var notDownloaded = 0
    var reclaimable: Int64 = 0

    static func scan(_ root: URL) throws -> ScanReport {
        try scan([ScanRoot(url: root)])
    }

    /// Build 79 (NX079-01): `control` stops it and counts what it does. Each folder is held only while its list is read
    /// and each file only while its bytes are, never the whole search.
    static func scan(_ roots: [ScanRoot], control: ScanControl = ScanControl()) throws -> ScanReport {
        do {
            let report = try search(roots, control: control)
            // A Cancel after the last file still means no result.
            try control.check()
            control.ended(nil, groups: report.groups.count, skipped: report.skipped)
            return report
        } catch {
            control.ended(error)
            throw error
        }
    }

    private static func search(_ roots: [ScanRoot], control: ScanControl) throws -> ScanReport {
        let grants = roots.map(\.grant)
        control.enter(.folders)
        return try withExtendedLifetime(grants) {
            var report = ScanReport()
            var sizes: [Int64: [(display: String, url: URL)]] = [:]
            var allFiles: [RankedFile] = []
            var visitedFiles = Set<String>()
            var visitedDirs = Set<String>()

            func makeDisplayPath(label: String, relative: String, rootIndex: Int) -> String {
                let base = label.isEmpty ? relative : (relative.isEmpty ? label : label + "/" + relative)
                if report.locations[base] == nil {
                    report.locations[base] = ItemLocation(rootIndex: rootIndex, relativePath: relative)
                    return base
                }
                var n = 2
                while true {
                    let disambiguated = label.isEmpty ? "\(relative) (\(n))" : "\(label) (\(n))/\(relative)"
                    if report.locations[disambiguated] == nil {
                        report.locations[disambiguated] = ItemLocation(rootIndex: rootIndex, relativePath: relative)
                        return disambiguated
                    }
                    n += 1
                }
            }

            for (rootIndex, scanRoot) in roots.enumerated() {
                let baseRoot = try Files.read(scanRoot.url, control: control) { $0.standardizedFileURL.resolvingSymlinksInPath() }
                let baseCount = baseRoot.pathComponents.count
                func relative(_ url: URL) -> String {
                    url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.dropFirst(baseCount).joined(separator: "/")
                }
                func collect(_ directory: URL) throws {
                    try control.check()
                    let canonicalDir = directory.standardizedFileURL.resolvingSymlinksInPath().path
                    guard visitedDirs.insert(canonicalDir).inserted else { return }
                    let contents = try Files.read(directory, control: control) { folder in
                        try Files.fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(Directory.keys)).map { url in
                            (url: url, info: Result { try url.resourceValues(forKeys: Directory.keys) })
                        }
                    }
                    control.foundFolder()
                    if contents.isEmpty && canonicalDir != baseRoot.path {
                        let rel = relative(directory)
                        let display = makeDisplayPath(label: scanRoot.label, relative: rel, rootIndex: rootIndex)
                        report.emptyFolders.append(display)
                    }
                    for (url, found) in contents {
                        try control.check()
                        let rawName = url.lastPathComponent
                        if HiddenNames.isLeftOut(rawName) || Files.samePath(url, Incoming.inbox) { continue }
                        if Directory.cloudStubName(rawName) != nil {
                            report.notDownloaded += 1
                            continue
                        }
                        do {
                            let info = try found.get()
                            if info.isSymbolicLink == true { continue }
                            if info.isDirectory == true {
                                try collect(url)
                            } else if info.ubiquitousItemDownloadingStatus == .notDownloaded {
                                report.notDownloaded += 1
                            } else if info.isRegularFile == true, let size = info.fileSize, size > 0 {
                                let canonicalFile = url.standardizedFileURL.resolvingSymlinksInPath().path
                                guard visitedFiles.insert(canonicalFile).inserted else { continue }
                                let byteCount = Int64(size)
                                let rel = relative(url)
                                let display = makeDisplayPath(label: scanRoot.label, relative: rel, rootIndex: rootIndex)
                                report.fileSizes[display] = byteCount
                                report.fileDates[display] = info.contentModificationDate
                                report.fileRevisions[display] = try? LocalRevision.read(url, deep: false)
                                sizes[byteCount, default: []].append((display, url))
                                allFiles.append(RankedFile(path: display, bytes: byteCount, date: info.contentModificationDate))
                                control.foundFile()
                            }
                        } catch {
                            // Stopped is never the same as a file that couldn't be checked.
                            if ScanControl.isStop(error) { throw error }
                            report.skipped += 1
                        }
                    }
                }
                try collect(baseRoot)
            }

            let alike = sizes.filter { $0.value.count > 1 }
            control.willCompare(files: alike.reduce(0) { $0 + $1.value.count },
                                bytes: alike.reduce(0) { $0 + $1.key * Int64($1.value.count) })
            control.enter(.contents)
            var pairedGroups: [([String], Int64)] = []
            for (size, candidates) in alike {
                var hashes: [Data: [String]] = [:]
                for candidate in candidates {
                    try control.check()
                    do {
                        let hash = try Files.read(candidate.url, control: control) { file in
                            try Files.digest(file) { bytes in
                                control.read(bytes)
                                try control.check()
                            }
                        }
                        hashes[Data(hash), default: []].append(candidate.display)
                    } catch {
                        if ScanControl.isStop(error) { throw error }
                        report.skipped += 1
                    }
                    control.compared()
                }
                for matches in hashes.values where matches.count > 1 {
                    pairedGroups.append((matches.sorted(), size))
                    report.reclaimable += size * Int64(matches.count - 1)
                }
            }
            control.enter(.sorting)
            report.largestFiles = Array(try allFiles.sorted {
                try control.check()
                if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
                return $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }.prefix(largestLimit))
            pairedGroups.sort { $0.0[0] < $1.0[0] }
            report.groups = pairedGroups.map(\.0)
            report.groupSizes = pairedGroups.map(\.1)
            report.emptyFolders.sort()
            let deletable = Set(report.groups.joined()).union(report.largestFiles.map(\.path))
            report.fileRevisions = report.fileRevisions.filter { deletable.contains($0.key) }
            return report
        }
    }

    static func looksLikeDuplicateCopyName(_ path: String) -> Bool {
        let file = (path as NSString).lastPathComponent
        let ext = (file as NSString).pathExtension
        let stem = (ext.isEmpty ? file : String(file.dropLast(ext.count + 1))).trimmingCharacters(in: .whitespaces)
        let lower = stem.lowercased()
        if lower.hasPrefix("copy of ") || lower.hasSuffix(" copy") || lower.hasSuffix("-copy") || lower.hasSuffix("_copy") {
            return true
        }
        if lower.range(of: #"(?:\scopy|\s-\scopy)\s*\d*$"#, options: .regularExpression) != nil {
            return true
        }
        if stem.range(of: #"\s*\(\d+\)$"#, options: .regularExpression) != nil {
            return true
        }
        if stem.range(of: #"\s(?:[2-9]\d*|1\d+)$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    static func preferredKeep(in group: [String]) -> String? {
        group.min { a, b in
            let copyA = looksLikeDuplicateCopyName(a), copyB = looksLikeDuplicateCopyName(b)
            if copyA != copyB { return !copyA }
            let depthA = a.split(separator: "/").count, depthB = b.split(separator: "/").count
            if depthA != depthB { return depthA < depthB }
            let nameA = (a as NSString).lastPathComponent.count, nameB = (b as NSString).lastPathComponent.count
            if nameA != nameB { return nameA < nameB }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    // Selects all extra copies in each duplicate group while leaving one preferred copy unselected.
    func recommendedExtraCopies() -> Set<String> {
        var extra = Set<String>()
        for group in groups where group.count > 1 {
            guard let keep = Self.preferredKeep(in: group) else { continue }
            for path in group where path != keep { extra.insert(path) }
        }
        return extra
    }

    func selectedBytes(for selectedFiles: Set<String>) -> Int64 {
        selectedFiles.reduce(0) { $0 + (fileSizes[$1] ?? 0) }
    }

    func fullySelectedGroupCount(for selectedFiles: Set<String>) -> Int {
        groups.filter { !$0.isEmpty && $0.allSatisfy { selectedFiles.contains($0) } }.count
    }

    func resolve(_ displayPath: String, in roots: [ScanRoot]) throws -> (grant: FolderGrant, root: URL, target: URL) {
        if let loc = locations[displayPath], roots.indices.contains(loc.rootIndex) {
            let scanRoot = roots[loc.rootIndex]
            let target = try Self.resolve(loc.relativePath, in: scanRoot.url)
            return (scanRoot.grant, scanRoot.url, target)
        }
        if roots.count == 1, roots[0].label.isEmpty {
            let target = try Self.resolve(displayPath, in: roots[0].url)
            return (roots[0].grant, roots[0].url, target)
        }
        throw ExplorerError("“\(displayPath)” is no longer in the scan results.", why: .notFound)
    }

    /// Build 79 (NX079-01): the item is still the file the search found, with the same size and date. Build 80 (R1-01):
    /// and with the same revision, so a file rewritten in place or replaced with the same size and date stays. No
    /// revision noted, or none readable now, means not sure: the file stays. The content isn't read again here.
    private func isUnchanged(_ path: String, at url: URL) -> Bool {
        var url = url
        url.removeAllCachedResourceValues()
        guard let bytes = fileSizes[path], let noted = fileRevisions[path],
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]),
              info.isSymbolicLink != true, info.isRegularFile == true, let size = info.fileSize,
              let now = try? LocalRevision.read(url, deep: false) else { return false }
        return Int64(size) == bytes && info.contentModificationDate == fileDates[path] && now == noted
    }

    /// The report without these files and folders, for the list right after a deletion.
    func without(_ gone: Set<String>) -> ScanReport {
        var report = self
        var kept: [([String], Int64)] = []
        for (index, group) in groups.enumerated() {
            let left = group.filter { !gone.contains($0) }
            if left.count > 1 { kept.append((left, index < groupSizes.count ? groupSizes[index] : 0)) }
        }
        report.groups = kept.map(\.0)
        report.groupSizes = kept.map(\.1)
        report.reclaimable = kept.reduce(0) { $0 + $1.1 * Int64($1.0.count - 1) }
        report.largestFiles.removeAll { gone.contains($0.path) }
        report.emptyFolders.removeAll { gone.contains($0) }
        for path in gone {
            report.fileSizes[path] = nil
            report.fileDates[path] = nil
            report.fileRevisions[path] = nil
        }
        return report
    }

    /// Build 79 (NX079-01): right before each deletion the file must still be the one the search found, and of a group
    /// with a copy that wasn't picked, such a copy must still be there unchanged. A file that isn't sure stays. (With
    /// every copy of a group picked, the question before this has said that none will be left.)
    func deleteSelection(files: Set<String>, emptyFolders: Set<String>, in roots: [ScanRoot]) -> BatchDeleteOutcome {
        var outcome = BatchDeleteOutcome()
        let grants = roots.map(\.grant)
        var staying: [String: [String]] = [:]
        for group in groups {
            let kept = group.filter { !files.contains($0) }
            if kept.isEmpty { continue }
            for path in group where files.contains(path) { staying[path] = kept }
        }
        withExtendedLifetime(grants) {
            for path in files.sorted() {
                do {
                    let resolved = try resolve(path, in: roots)
                    let info = try resolved.target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard info.isSymbolicLink != true, info.isRegularFile == true else {
                        throw ExplorerError("Only regular files can be deleted here.", why: .unsupported)
                    }
                    try Files.remove(resolved.target, check: { item in
                        guard isUnchanged(path, at: item) else {
                            throw ExplorerError("It changed since the search, so it was kept.", why: .changed)
                        }
                        if let kept = staying[path] {
                            let safe = kept.contains { other in
                                guard let place = try? resolve(other, in: roots) else { return false }
                                return isUnchanged(other, at: place.target)
                            }
                            guard safe else { throw ExplorerError("The copy you wanted to keep changed or is gone, so this one was kept.", why: .changed) }
                        }
                    })
                    outcome.deletedFiles += 1
                    outcome.deleted.insert(path)
                    outcome.deletedBytes += fileSizes[path] ?? 0
                } catch {
                    outcome.failures.append("\(path): \(NXProblem.text(error, doing: .duplicates, at: .iphone))")
                }
            }
            // Deeper empty folders go first so newly emptied parent folders also succeed when selected.
            let orderedFolders = emptyFolders.sorted {
                let da = $0.split(separator: "/").count, db = $1.split(separator: "/").count
                return da != db ? da > db : $0 > $1
            }
            for folder in orderedFolders {
                do {
                    let resolved = try resolve(folder, in: roots)
                    try Self.removeEmptyDirectory(resolved.target)
                    outcome.deletedFolders += 1
                    outcome.deleted.insert(folder)
                } catch {
                    outcome.failures.append("\(folder): \(NXProblem.text(error, doing: .duplicates, at: .iphone))")
                }
            }
        }
        return outcome
    }

    static func resolve(_ relativePath: String, in root: URL) throws -> URL {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { throw ExplorerError("Invalid item path.", why: .name) }
        var current = root.standardizedFileURL
        for part in parts {
            current = current.appendingPathComponent(try safeName(part))
            let info = try current.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard info.isSymbolicLink != true else { throw ExplorerError("Symbolic links cannot be modified here.", why: .link) }
        }
        guard PaneSpot.path(from: root, to: current) == parts else {
            throw ExplorerError("Item is outside the scanned folder.")
        }
        return current
    }

    static func deleteFile(_ relativePath: String, in root: URL) throws {
        let target = try resolve(relativePath, in: root)
        let info = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isSymbolicLink != true, info.isRegularFile == true else {
            throw ExplorerError("Only regular files can be deleted here.", why: .unsupported)
        }
        try Files.remove(target)
    }

    static func deleteEmptyFolder(_ relativePath: String, in root: URL) throws {
        let target = try resolve(relativePath, in: root)
        try removeEmptyDirectory(target)
    }

    private static func removeEmptyDirectory(_ target: URL) throws {
        try Files.write(target.deletingLastPathComponent()) { _ in
            let info = try target.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isSymbolicLink != true, info.isDirectory == true else {
                throw ExplorerError("Only empty folders can be removed here.")
            }
            let contents = try Files.fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
            guard contents.isEmpty else {
                throw ExplorerError("“\(target.lastPathComponent)” is no longer empty.")
            }
            try Files.fm.removeItem(at: target)
        }
    }
}
