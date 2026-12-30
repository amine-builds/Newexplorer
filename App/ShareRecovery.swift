import Foundation

// The journal is local to this installation and contains paths only. Each record is
// written atomically before the first remote change. A directory listing must succeed
// before recovery infers that any remote path is absent.
struct ShareFolder: Codable, Equatable {
    let host: String
    let share: String
    let user: String
    let path: String

    init(_ server: Share, _ folder: String) {
        host = server.host.lowercased()
        share = server.name.lowercased()
        user = server.user.lowercased()
        path = Share.pathKey(folder)
    }
}

protocol RecoveryDirectory {
    func names() async throws -> [String]
    func rename(_ from: String, to: String) async throws
    func remove(_ name: String) async throws
}

struct SMBDirectory: RecoveryDirectory {
    let server: Share
    let path: String
    func names() async throws -> [String] {
        try await server.backend.contentsOfDirectory(atPath: path).map(\.name)
    }
    /// Build 84: sent once, also when the connection breaks.
    func rename(_ from: String, to: String) async throws {
        let folder = SMBOperationDirectory(server: server, path: path)
        try await OperationRecovery.shared.takeAlong(.here(from), to: to, in: folder) {
            let reply = await server.backend.renameOnce(atPath: server.child(path, from), toPath: server.child(path, to))
            switch reply.answer {
            case .done: return
            case .refused: throw ExplorerError(reply.words.flatMap { $0.isEmpty ? nil : $0 } ?? ReplaceWords.renameRefused(from))
            case .noAnswer: throw ExplorerError(ReplaceWords.renameNotSure(from))
            }
        }
    }
    func remove(_ name: String) async throws {
        try await server.backend.removeItem(atPath: server.child(path, name))
    }
}

/// Build 84: only for renames that change nothing but capital letters, for the speed test, and for what Build 83 has left. A Replace on
/// a network drive has the same record as on every other server (`OperationRecovery`).
actor ShareRecovery {
    static let shared = ShareRecovery(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SMBRecovery", isDirectory: true))

    struct Record: Codable {
        let id: UUID
        let folder: ShareFolder
        let name: String
        let upload: Bool
        let replacing: Bool
        var original: String? = nil
        var published = false
        var stage: String { ".NX-" + id.uuidString }
        var backup: String { ".NX-old-" + id.uuidString }
        /// The speed test's own file. Nothing else is ever deleted here.
        var isBenchmark: Bool { name == "Benchmark-" + id.uuidString }
    }

    private let directory: URL
    private var active = Set<UUID>()
    init(directory: URL) { self.directory = directory }

    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    private func save(_ record: Record) throws {
        try JSONEncoder().encode(record).write(to: file(record.id), options: .atomic)
    }
    private func records() throws -> [Record] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return files.filter { $0.pathExtension == "json" }.compactMap { url in
            try? JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
        }
    }

    // A benchmark only ever owns its unique staging file; nothing is published or replaced.
    // The durable upload record also allows recovery after cancellation, disconnection or app termination.
    func withBenchmarkStage<T>(in folder: ShareFolder, remote: RecoveryDirectory,
                               run: (String) async throws -> T) async throws -> T {
        try await recover(in: folder, remote: remote)
        let id = UUID()
        let record = Record(id: id, folder: folder, name: "Benchmark-" + id.uuidString,
                            upload: true, replacing: false)
        // Fail before writing if an unexpected existing path matches our staging name.
        let existing = try await remote.names()
        guard !existing.contains(where: {
            $0.caseInsensitiveCompare(record.stage) == .orderedSame
        }) else { throw ExplorerError("The temporary speed-test filename already exists.", why: .nameTaken) }
        try save(record)
        active.insert(record.id)
        defer { active.remove(record.id) }
        let result: Result<T, Error>
        do { result = .success(try await run(record.stage)) }
        catch { result = .failure(error) }
        do { try await reconcile(record, remote) }
        catch {
            if case let .failure(runError) = result {
                throw ExplorerError("Speed test failed (\(NXProblem.text(runError, doing: .copy, at: NXPlace(.smb)))). Cleanup is pending — reopen this shared folder to remove the temporary file. " + NXProblem.text(error, doing: .cleanUp, at: NXPlace(.smb)))
            }
            throw ExplorerError("Speed-test cleanup is pending. Reopen this shared folder to recover the temporary file. " + NXProblem.text(error, doing: .cleanUp, at: NXPlace(.smb)))
        }
        return try result.get()
    }

    func renameCaseOnly(in folder: ShareFolder, remote: RecoveryDirectory, from original: String, to name: String) async throws {
        try await recover(in: folder, remote: remote)
        let source = try safeName(original)
        let final = try safeName(name)
        if try records().contains(where: { $0.folder == folder && $0.name.caseInsensitiveCompare(final) == .orderedSame }) {
            throw ExplorerError("Another transfer is updating “\(final)”.")
        }
        let record = Record(id: UUID(), folder: folder, name: final, upload: false, replacing: true, original: source)
        try save(record)
        active.insert(record.id)
        defer { active.remove(record.id) }
        do {
            try await remote.rename(source, to: record.backup)
            try await remote.rename(record.backup, to: final)
        } catch {
            let renameError = error
            do { try await reconcile(record, remote) }
            catch {
                throw ExplorerError("Rename interrupted for “\(source)”. Reopen this shared folder to recover it. " + NXProblem.text(renameError, doing: .rename, at: NXPlace(.smb)))
            }
            throw renameError
        }
        try? FileManager.default.removeItem(at: file(record.id))
    }

    func recover(in folder: ShareFolder, remote: RecoveryDirectory) async throws {
        for record in try records() where record.folder == folder {
            // An earlier await may have let another pane finish this record.
            guard !active.contains(record.id), FileManager.default.fileExists(atPath: file(record.id).path) else { continue }
            active.insert(record.id)
            defer { active.remove(record.id) }
            try await reconcile(record, remote)
        }
    }

    /// Build 84: a record of Build 83 doesn't say whether the new one is complete, nor whether the old one was a file or a folder. So what
    /// it has hidden gets its name back, or becomes visible. Nothing of it is deleted, except the speed test's own file.
    private func reconcile(_ record: Record, _ remote: RecoveryDirectory) async throws {
        var names = try await remote.names()
        func present(_ name: String) -> Bool { names.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
        func show(_ hidden: String) async throws {
            var number = 1
            while present(ServerNames.recovered(record.name, isFolder: false, id: record.id, number: number)) { number += 1 }
            let name = ServerNames.recovered(record.name, isFolder: false, id: record.id, number: number)
            try await remote.rename(hidden, to: name)
            names.append(name)
        }
        if record.replacing && present(record.backup) {
            if !present(record.name) {
                try await remote.rename(record.backup, to: record.original ?? record.name)
            } else {
                try await show(record.backup)
            }
        }
        if record.upload && present(record.stage) {
            if record.isBenchmark { try await remote.remove(record.stage) } else { try await show(record.stage) }
        }
        try FileManager.default.removeItem(at: file(record.id))
    }
}
