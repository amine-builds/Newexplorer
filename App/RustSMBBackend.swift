import Darwin
import Foundation

// Pure-Rust SMB2/3 backend (vdavid/smb2 0.43.4) bridged through RustSMB/include/nx_smb_rust.h.
// Runs blocking FFI calls on a dedicated concurrent queue so Swift's cooperative pool stays responsive.
enum RustSMBInfo {
    static var engineVersion: String {
        guard let ptr = nx_smb_version() else { return "smb2" }
        return String(cString: ptr)
    }
}

private final class RustTransferCallbacks {
    let trace: (@Sendable (String) -> Void)?
    let progress: @Sendable (Int64, Int64) -> Bool

    init(trace: (@Sendable (String) -> Void)?, progress: @escaping @Sendable (Int64, Int64) -> Bool) {
        self.trace = trace
        self.progress = progress
    }
}

private struct SendableOpaquePointer: @unchecked Sendable {
    let value: OpaquePointer
}

private final class RustHandleBox: @unchecked Sendable {
    let raw: OpaquePointer
    private let queue: DispatchQueue

    init(_ raw: OpaquePointer, queue: DispatchQueue) {
        self.raw = raw
        self.queue = queue
    }

    deinit {
        let ptr = SendableOpaquePointer(value: raw)
        queue.async {
            nx_smb_client_free(ptr.value)
        }
    }
}

private struct RustDirEntryJSON: Decodable {
    let name: String
    let is_dir: Bool
    let size: Int64
    let mtime: Double?
}

/// Build 84: what `nx_smb_look` tells about one name.
private struct RustLookJSON: Decodable {
    let kind: ServerLook.Kind
    let size: Int64
    let mtime: Double?
    let number: UInt64?
}

final class RustSMB2Backend: SMBBackend, @unchecked Sendable {
    private static let queue = DispatchQueue(label: "Newexplorer.RustSMB", qos: .userInitiated, attributes: .concurrent)

    private let host: String
    private let user: String
    private let password: String
    private let handle: RustHandleBox
    private let stateLock = NSLock()
    private var connectedShare: String?

    var activeEngine: SMBEngine { .rust }

    init(host: String, user: String, password: String) throws {
        var errBuf = [CChar](repeating: 0, count: 512)
        let ptr = host.withCString { h in
            user.withCString { u in
                password.withCString { p in
                    nx_smb_client_new(h, u, p, &errBuf, errBuf.count)
                }
            }
        }
        guard let ptr else {
            let msg = String(cString: errBuf)
            throw ExplorerError(msg.isEmpty ? "Enter a computer name or IP address, share name and username." : msg)
        }
        self.host = host
        self.user = user
        self.password = password
        self.handle = RustHandleBox(ptr, queue: Self.queue)
    }

    private func currentShare() -> String? {
        stateLock.withLock { connectedShare }
    }

    static func mapError(code: Int32, buffer: [CChar], connecting: Bool = false, line: UInt = #line) -> Error {
        if code == ECANCELED { return CancellationError() }
        let msg = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        if !msg.isEmpty {
            return ExplorerError(msg, why: NXWhy(serverErrno: code, connecting: connecting), line: line)
        }
        return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    private static func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func openTransferSession() async throws -> (backend: any SMBBackend, owned: Bool) {
        guard let share = currentShare() else { return (self, false) }
        let dedicated = try RustSMB2Backend(host: host, user: user, password: password)
        try await dedicated.connect(share: share)
        return (dedicated, true)
    }

    func connect(share: String) async throws {
        let box = handle
        try await Self.runBlocking {
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = share.withCString { s in
                nx_smb_connect_share(box.raw, s, &errBuf, errBuf.count)
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf, connecting: true) }
        }
        stateLock.withLock { connectedShare = share }
    }

    func disconnect() async throws {
        stateLock.withLock { connectedShare = nil }
        let box = handle
        try await Self.runBlocking {
            _ = nx_smb_disconnect_share(box.raw)
        }
    }

    func listShares() async throws -> [String] {
        let box = handle
        return try await Self.runBlocking {
            var outPtr: UnsafeMutablePointer<CChar>?
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = nx_smb_list_shares(box.raw, &outPtr, &errBuf, errBuf.count)
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf, connecting: true) }
            guard let outPtr else { return [] }
            defer { nx_smb_free_string(outPtr) }
            let data = Data(String(cString: outPtr).utf8)
            return try JSONDecoder().decode([String].self, from: data)
        }
    }

    func contentsOfDirectory(atPath path: String) async throws -> [SMBRemoteEntry] {
        let box = handle
        return try await Self.runBlocking {
            var outPtr: UnsafeMutablePointer<CChar>?
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = path.withCString { p in
                nx_smb_list_dir(box.raw, p, &outPtr, &errBuf, errBuf.count)
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
            guard let outPtr else { return [] }
            defer { nx_smb_free_string(outPtr) }
            let data = Data(String(cString: outPtr).utf8)
            let decoded = try JSONDecoder().decode([RustDirEntryJSON].self, from: data)
            return decoded.map { row in
                SMBRemoteEntry(
                    name: row.name,
                    isDirectory: row.is_dir,
                    size: row.is_dir ? nil : row.size,
                    modified: row.mtime.map { Date(timeIntervalSince1970: $0) }
                )
            }
        }
    }

    func fileSize(atPath path: String) async throws -> Int64? {
        let box = handle
        return try await Self.runBlocking {
            var size: Int64 = 0
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = path.withCString { p in
                nx_smb_file_size(box.raw, p, &size, &errBuf, errBuf.count)
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
            return size
        }
    }

    /// Build 75 NX075-06: one byte range for the media player. The version is the size and the
    /// modified time, so a file replaced during playback is noticed.
    func readRange(atPath path: String, offset: Int64, length: Int) async throws -> RemoteChunk {
        guard offset >= 0, length >= 0 else { throw RemoteMediaError.badRange }
        let box = handle
        return try await Self.runBlocking {
            var buffer = [UInt8](repeating: 0, count: length)
            var read: Int64 = 0
            var size: Int64 = 0
            var modified: UInt64 = 0
            var errBuf = [CChar](repeating: 0, count: 512)
            let capacity = buffer.count
            let code = path.withCString { p in
                buffer.withUnsafeMutableBufferPointer { out in
                    nx_smb_read_range(box.raw, p, offset, Int64(length), out.baseAddress, capacity,
                                      &read, &size, &modified, &errBuf, errBuf.count)
                }
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
            let count = Int(max(0, min(read, Int64(capacity))))
            return RemoteChunk(data: Data(buffer.prefix(count)), size: size, revision: "smb:\(size):\(modified)")
        }
    }

    func createDirectory(atPath path: String) async throws {
        let box = handle
        try await Self.runBlocking {
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = path.withCString { p in
                nx_smb_create_dir(box.raw, p, &errBuf, errBuf.count)
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
        }
    }

    func moveItem(atPath source: String, toPath destination: String) async throws {
        let box = handle
        try await Self.runBlocking {
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = source.withCString { s in
                destination.withCString { d in
                    nx_smb_move_item(box.raw, s, d, &errBuf, errBuf.count)
                }
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
        }
    }

    func removeItem(atPath path: String) async throws {
        let box = handle
        try await Self.runBlocking {
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = path.withCString { p in
                nx_smb_remove_item(box.raw, p, &errBuf, errBuf.count)
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
        }
    }

    // MARK: Build 84: one name, one request

    var deletesOnlyFiles: Bool { true }

    func look(atPath path: String) async -> ServerSight {
        let box = handle
        let sight = try? await Self.runBlocking { () -> ServerSight in
            var outPtr: UnsafeMutablePointer<CChar>?
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = path.withCString { nx_smb_look(box.raw, $0, &outPtr, &errBuf, errBuf.count) }
            guard code == 0, let outPtr else { return .noAnswer }
            defer { nx_smb_free_string(outPtr) }
            return try Self.sight(Data(String(cString: outPtr).utf8))
        }
        return sight ?? .noAnswer
    }

    static func sight(_ json: Data) throws -> ServerSight {
        guard let row = try JSONDecoder().decode(RustLookJSON?.self, from: json) else { return .nothing }
        // The date takes the same way as in the list, so that both have the same last digit.
        return .thing(ServerLook(kind: row.kind, size: row.kind == .folder ? nil : row.size,
                                 date: row.mtime.map { Date(timeIntervalSince1970: $0).timeIntervalSince1970 }, number: row.number))
    }

    func renameOnce(atPath source: String, toPath destination: String) async -> ServerReply {
        let box = handle
        let reply = try? await Self.runBlocking { () -> ServerReply in
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = source.withCString { s in
                destination.withCString { d in nx_smb_rename_once(box.raw, s, d, &errBuf, errBuf.count) }
            }
            switch code {
            case 0: return ServerReply(.done)
            case 2: return ServerReply(.refused, String(cString: errBuf))
            default: return ServerReply(.noAnswer(inPart: false))
            }
        }
        return reply ?? ServerReply(.noAnswer(inPart: false))
    }

    func deleteFile(atPath path: String, exactly seen: ServerLook) async -> ServerDeletion {
        guard seen.kind == .file, let size = seen.size, let told = seen.date else { return .changed }
        // Back to the digits that the server's engine has written: it compares them once more.
        let date = (told * 1000).rounded() / 1000
        let box = handle
        let answer = try? await Self.runBlocking { () -> ServerDeletion in
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = path.withCString {
                nx_smb_delete_file_like(box.raw, $0, size, date, seen.number ?? 0, &errBuf, errBuf.count)
            }
            switch code {
            case 0: return .deleted
            case 1: return .changed
            case 2: return .refused
            case 3: return .gone
            default: return .noAnswer
            }
        }
        return answer ?? .noAnswer
    }

    func downloadItem(atPath path: String, to localURL: URL,
                      maximumReadSize: Int? = nil,
                      trace: (@Sendable (String) -> Void)? = nil,
                      progress: @Sendable @escaping (_ bytes: Int64, _ total: Int64) -> Bool) async throws {
        let box = handle
        let localPath = localURL.path
        let cap = Int32(clamping: maximumReadSize ?? 0)
        try await Self.runBlocking {
            let callbacks = RustTransferCallbacks(trace: trace, progress: progress)
            var errBuf = [CChar](repeating: 0, count: 512)
            let traceCb: nx_smb_trace_cb = { message, ctx in
                guard let message, let ctx else { return }
                let cb = Unmanaged<RustTransferCallbacks>.fromOpaque(ctx).takeUnretainedValue()
                cb.trace?(String(cString: message))
            }
            let progressCb: nx_smb_progress_cb = { bytes, total, ctx in
                guard let ctx else { return true }
                let cb = Unmanaged<RustTransferCallbacks>.fromOpaque(ctx).takeUnretainedValue()
                return cb.progress(bytes, total)
            }
            let code: Int32 = withExtendedLifetime(callbacks) {
                let ctx = Unmanaged.passUnretained(callbacks).toOpaque()
                return path.withCString { rp in
                    localPath.withCString { lp in
                        nx_smb_download_file(box.raw, rp, lp, cap, traceCb, progressCb, ctx, &errBuf, errBuf.count)
                    }
                }
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
        }
    }

    func uploadItem(at localURL: URL, toPath path: String,
                    trace: (@Sendable (String) -> Void)? = nil,
                    progress: @Sendable @escaping (_ bytes: Int64) -> Bool) async throws {
        let box = handle
        let localPath = localURL.path
        try await Self.runBlocking {
            let callbacks = RustTransferCallbacks(trace: trace) { bytes, _ in progress(bytes) }
            var errBuf = [CChar](repeating: 0, count: 512)
            let traceCb: nx_smb_trace_cb = { message, ctx in
                guard let message, let ctx else { return }
                let cb = Unmanaged<RustTransferCallbacks>.fromOpaque(ctx).takeUnretainedValue()
                cb.trace?(String(cString: message))
            }
            let progressCb: nx_smb_progress_cb = { bytes, total, ctx in
                guard let ctx else { return true }
                let cb = Unmanaged<RustTransferCallbacks>.fromOpaque(ctx).takeUnretainedValue()
                return cb.progress(bytes, total)
            }
            let code: Int32 = withExtendedLifetime(callbacks) {
                let ctx = Unmanaged.passUnretained(callbacks).toOpaque()
                return localPath.withCString { lp in
                    path.withCString { rp in
                        nx_smb_upload_file(box.raw, lp, rp, traceCb, progressCb, ctx, &errBuf, errBuf.count)
                    }
                }
            }
            guard code == 0 else {
                let error = Self.mapError(code: code, buffer: errBuf)
                // The server itself says no, and the connection is fine.
                if [ENOSPC, EBUSY, ENOENT, EEXIST, EISDIR, ENOTDIR].contains(code) {
                    throw SMBUploadRefused(errorDescription: error.localizedDescription)
                }
                throw error
            }
        }
    }
}
