import Darwin
import Foundation

/// Private receipts for disposable copies. Moves, backups, incoming originals and editable
/// workspaces never enter this journal. A name found in a directory is never a receipt.
final class CopyCleanup: Sendable {
    static let shared = CopyCleanup(directory: Files.fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CopyCleanup", isDirectory: true))
    let directory: URL
    private let launch = UUID()
    init(directory: URL) { self.directory = directory }

    private struct Receipt: Codable {
        let launch: UUID
        let folder: OperationScope
        let identity: String
        let original: OperationScope
        let originalRevision: String
        var contents: String?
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

    /// Only unpacking can write here, including while the decoder is still running.
    func scratch(for source: URL) throws -> URL {
        let folder = Files.fm.temporaryDirectory.appendingPathComponent("NX-Archive-" + UUID().uuidString)
        try Files.fm.createDirectory(at: folder, withIntermediateDirectories: false)
        // Normal disposal works without a receipt. A later launch must leave untracked files alone.
        try? begin(folder, source: source)
        return folder
    }

    func begin(_ folder: URL, source: URL) throws {
        guard privateScratch(folder) || stage(folder),
              try Files.fm.contentsOfDirectory(atPath: folder.path).isEmpty else { throw LocalRevision.refused }
        let receipt = Receipt(launch: launch, folder: .local(folder), identity: try identity(folder),
                              original: .local(source), originalRevision: try LocalRevision.read(source, deleting: true).token,
                              contents: nil)
        try save(receipt, for: folder)
    }

    /// Before publication, bind the record to the actual tree including file numbers and change times.
    func finished(_ folder: URL, only output: URL? = nil) throws {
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
        receipt.contents = try LocalRevision.read(folder, deleting: true).token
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

    /// Only receipts from a previous process qualify. Leave changed, unavailable or unverifiable
    /// originals and copies alone. In particular an unfinished write outside private scratch
    /// cannot authorize recursively deleting a populated directory.
    func sweep() {
        guard let files = try? Files.fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.launch != launch,
                  let folder = receipt.folder.localURL, let source = receipt.original.localURL,
                  file.lastPathComponent == record(folder).lastPathComponent,
                  privateScratch(folder) || stage(folder), !Files.isProtectedWorkspace(folder) else { continue }
            var item = stat()
            if lstat(folder.path, &item) != 0 {
                if errno == ENOENT { forget(folder) }
                continue
            }
            do {
                try Files.remove(folder) { candidate in
                    guard OperationScope.local(candidate) == receipt.folder,
                          try self.identity(candidate) == receipt.identity,
                          try LocalRevision.read(source, deleting: true).token == receipt.originalRevision,
                          !Files.isInside(source, candidate) else { throw LocalRevision.refused }
                    if let expected = receipt.contents {
                        guard try LocalRevision.read(candidate, deleting: true).token == expected else { throw LocalRevision.refused }
                    } else if !self.privateScratch(candidate) {
                        guard try Files.fm.contentsOfDirectory(atPath: candidate.path).isEmpty else { throw LocalRevision.refused }
                    }
                }
                forget(folder)
            } catch { continue }
        }
    }
}

extension Location {
    func copyWorkspace() throws -> URL {
        if case let .archive(ref, _) = self { return try CopyCleanup.shared.scratch(for: ref.url) }
        return try Files.workspace()
    }
}
