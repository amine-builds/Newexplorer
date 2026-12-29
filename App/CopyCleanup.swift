import Darwin
import Foundation

/// Private receipts for disposable copies. Moves, backups, incoming originals and editable
/// workspaces never enter this journal. A name found in a directory is never a receipt.
final class CopyCleanup: Sendable {
    static let shared = CopyCleanup(directory: Files.fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CopyCleanup", isDirectory: true))
    let directory: URL
    private let launch = UUID()
    private let recovery = DispatchQueue(label: "CopyCleanup", qos: .utility)
    init(directory: URL) { self.directory = directory }

    private struct Receipt: Codable {
        let launch: UUID
        let folder: OperationScope
        let identity: String
        let original: OperationScope
        let originalRevision: String
        var contents: String?
        // Present only for ordinary file/folder copies, never moves, archives or old receipts.
        var copyName: String?
    }

    private func identity(_ folder: URL) throws -> String {
        var item = stat(), parent = stat()
        guard lstat(folder.path, &item) == 0, item.st_mode & S_IFMT == S_IFDIR, item.st_ino != 0,
              lstat(folder.deletingLastPathComponent().path, &parent) == 0,
              parent.st_mode & S_IFMT == S_IFDIR, parent.st_ino != 0 else { throw LocalRevision.refused }
        return "\(parent.st_dev):\(parent.st_ino):\(item.st_dev):\(item.st_ino):\(item.st_birthtimespec.tv_sec):\(item.st_birthtimespec.tv_nsec)"
    }

    private func record(_ folder: URL) -> URL {
        directory.appendingPathComponent(folder.lastPathComponent + ".json")
    }
    private func save(_ receipt: Receipt, for folder: URL) throws {
        try Files.fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        try JSONEncoder().encode(receipt).write(to: record(folder), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    private func privateScratch(_ folder: URL) -> Bool {
        let prefix = "NX-Archive-"
        return folder.lastPathComponent.hasPrefix(prefix)
            && UUID(uuidString: String(folder.lastPathComponent.dropFirst(prefix.count))) != nil
            && Files.samePath(folder.deletingLastPathComponent(), Files.fm.temporaryDirectory)
    }
    private func stage(_ folder: URL) -> Bool {
        folder.lastPathComponent.hasPrefix(".NX-") && UUID(uuidString: String(folder.lastPathComponent.dropFirst(4))) != nil
    }

    /// Inside our own container a rename from tmp is local. Never move a stage across
    /// a File Provider boundary, even if the provider happens to use the same volume.
    func privateStaging(for destination: URL) -> Bool {
        let temp = Files.fm.temporaryDirectory
        var here = stat(), there = stat()
        return Files.isInside(destination, URL(fileURLWithPath: NSHomeDirectory()))
            && lstat(destination.path, &here) == 0 && lstat(temp.path, &there) == 0
            && here.st_dev == there.st_dev
    }

    func archiveStage(in destination: URL) throws -> URL {
        if privateStaging(for: destination), let folder = try? makeScratch() { return folder }
        return try Files.staging(in: destination)
    }

    private func makeScratch() throws -> URL {
        let folder = Files.fm.temporaryDirectory.appendingPathComponent("NX-Archive-" + UUID().uuidString)
        try Files.fm.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    /// Only unpacking can write here, including while the decoder is still running.
    func scratch(for source: URL) throws -> URL {
        let folder = try makeScratch()
        // Normal disposal works without a receipt. A later launch must leave untracked files alone.
        try? begin(folder, source: source)
        return folder
    }

    func begin(_ folder: URL, source: URL, copyName: String? = nil) throws {
        guard privateScratch(folder) || stage(folder),
              try Files.fm.contentsOfDirectory(atPath: folder.path).isEmpty else { throw LocalRevision.refused }
        let receipt = Receipt(launch: launch, folder: .local(folder), identity: try identity(folder),
                              original: .local(source), originalRevision: try LocalRevision.read(source, deep: copyName == nil, deleting: true).token,
                              contents: nil, copyName: copyName)
        try save(receipt, for: folder)
    }

    /// Before publication, bind the record to the actual tree including file numbers and change times.
    func finished(_ folder: URL, only output: URL? = nil, meter: TransferMeter? = nil) throws {
        let file = record(folder)
        var receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: file))
        guard receipt.launch == launch, receipt.folder == .local(folder), receipt.identity == (try identity(folder))
        else { throw LocalRevision.refused }
        if let output {
            guard Files.samePath(output.deletingLastPathComponent(), folder),
                  try Files.fm.contentsOfDirectory(atPath: folder.path) == [output.lastPathComponent] else {
                throw LocalRevision.refused
            }
        }
        receipt.contents = try LocalRevision.read(folder, deleting: true, visit: { try meter?.check() }).token
        try save(receipt, for: folder)
    }

    func forget(_ folder: URL) { try? Files.fm.removeItem(at: record(folder)) }

    /// Called only by the owner of a temporary copy. Keep the receipt if disposal fails.
    func discard(_ folder: URL) {
        do { try Files.fm.removeItem(at: folder) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        catch { return }
        if privateScratch(folder) || stage(folder) { forget(folder) }
    }

    /// A grant can return after the cold-start pass. Keep it alive only through this retry.
    func scheduleSweep(grant: FolderGrant? = nil) {
        recovery.async { withExtendedLifetime(grant) { self.sweep(under: grant?.url) } }
    }

    /// Verify bytes only on recovery, never before or after a normal folder clone.
    /// In private tmp a partial file must match a prefix. Outside it require a sealed,
    /// full-length copy. Reject links, unexpected names and changed or unavailable files.
    private func compare(_ copy: URL, with source: URL, partial: Bool, depth: Int = 0) throws {
        var a = stat(), b = stat()
        guard depth <= 128, lstat(copy.path, &a) == 0, lstat(source.path, &b) == 0,
              a.st_mode & S_IFMT == b.st_mode & S_IFMT else { throw LocalRevision.refused }
        if a.st_mode & S_IFMT == S_IFDIR {
            for name in try Files.fm.contentsOfDirectory(atPath: copy.path) {
                try compare(copy.appendingPathComponent(name), with: source.appendingPathComponent(name),
                            partial: partial, depth: depth + 1)
            }
            return
        }
        guard a.st_mode & S_IFMT == S_IFREG, a.st_nlink == 1,
              a.st_size == b.st_size || (partial && a.st_size < b.st_size) else { throw LocalRevision.refused }
        let left = try FileHandle(forReadingFrom: copy)
        defer { try? left.close() }
        let right = try FileHandle(forReadingFrom: source)
        defer { try? right.close() }
        var remaining = a.st_size
        while remaining > 0 {
            let count = Int(min(remaining, 256 * 1024))
            guard let block = try left.read(upToCount: count), block.count == count,
                  try right.read(upToCount: count) == block else { throw LocalRevision.refused }
            remaining -= off_t(count)
        }
    }

    private func verifyCopy(_ folder: URL, name: String, source: URL, sealed: Bool) throws {
        let names = try Files.fm.contentsOfDirectory(atPath: folder.path)
        if names.isEmpty { return }
        let partial = !sealed && Files.samePath(folder.deletingLastPathComponent(), Files.fm.temporaryDirectory)
        guard (partial || sealed), names == [name], try safeName(name) == name else { throw LocalRevision.refused }
        let before = try LocalRevision.read(folder, deleting: true)
        let original = try LocalRevision.read(source, deleting: true)
        try compare(folder.appendingPathComponent(name), with: source, partial: partial)
        guard try LocalRevision.read(folder, deleting: true) == before,
              try LocalRevision.read(source, deleting: true) == original else { throw LocalRevision.refused }
    }

    /// Only receipts from a previous process qualify. Leave changed, unavailable or unverifiable
    /// originals and copies alone. In particular an unfinished write outside private scratch
    /// cannot authorize recursively deleting a populated directory.
    func sweep(under root: URL? = nil) {
        guard let files = try? Files.fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.launch != launch,
                  let folder = receipt.folder.localURL, let source = receipt.original.localURL,
                  file.lastPathComponent == record(folder).lastPathComponent,
                  privateScratch(folder) || stage(folder), !Files.isProtectedWorkspace(folder) else { continue }
            if let root, !Files.isInside(folder, root), !Files.isInside(source, root), !Files.samePath(source, root) { continue }
            var item = stat()
            if lstat(folder.path, &item) != 0 {
                // An unmounted volume may also return ENOENT.
                if errno == ENOENT, lstat(folder.deletingLastPathComponent().path, &item) == 0,
                   receipt.identity.hasPrefix("\(item.st_dev):\(item.st_ino):") { forget(folder) }
                continue
            }
            guard (try? identity(folder)) == receipt.identity else { continue }
            let raw = receipt.copyName != nil
            guard let initial = try? LocalRevision.read(source, deep: !raw, deleting: true),
                  initial.token == receipt.originalRevision, !Files.isInside(source, folder),
                  !Files.isInside(folder, source) else { continue }
            var error: NSError?
            NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges,
                                           writingItemAt: folder, options: .forDeleting, error: &error) { input, candidate in
                do {
                    guard OperationScope.local(input) == receipt.original, OperationScope.local(candidate) == receipt.folder,
                          try self.identity(candidate) == receipt.identity,
                          try LocalRevision.read(input, deep: !raw, deleting: true) == initial else { throw LocalRevision.refused }
                    if let expected = receipt.contents {
                        guard try LocalRevision.read(candidate, deleting: true).token == expected else { throw LocalRevision.refused }
                    }
                    if let name = receipt.copyName {
                        try self.verifyCopy(candidate, name: name, source: input, sealed: receipt.contents != nil)
                    } else if receipt.contents == nil && !self.privateScratch(candidate) {
                        guard try Files.fm.contentsOfDirectory(atPath: candidate.path).isEmpty else { throw LocalRevision.refused }
                    }
                    try Files.fm.removeItem(at: candidate)
                    self.forget(folder)
                } catch { return }
            }
        }
    }
}

extension Location {
    func copyWorkspace() throws -> URL {
        if case let .archive(ref, _) = self { return try CopyCleanup.shared.scratch(for: ref.url) }
        return try Files.workspace()
    }
}


extension CopyCleanup {
    /// Build 83 (section 6, rules 1-2): remove any old saved manual tuning values and old Library/Caches/NXBench folder once at start.
    static func sweepOldBenchAndTuning(defaults: UserDefaults = .standard,
                                       cachesDirectory: URL? = nil) {
        defaults.removeObject(forKey: "nx.transferTuning.v1")
        defaults.removeObject(forKey: "nx.benchHistory.v1")
        let base = (cachesDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("NXBench", isDirectory: true)
        try? FileManager.default.removeItem(at: base)
    }
}
