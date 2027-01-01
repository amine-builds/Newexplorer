import Foundation
import Network
import Security
import UIKit
import UniformTypeIdentifiers

// Build 75 (NX075-06): remote audio and video play without downloading the whole file.
//
// AVPlayer is given a 127.0.0.1 address of this proxy. The proxy answers HEAD and GET with byte ranges
// (206 Partial Content) and reads only the 1 MiB blocks the player asks for from the PC, the SMB share or
// the SFTP server. Blocks are kept in memory only, at most 32 MiB for the whole viewer, and nothing is
// written to disk. A file that changes while it plays stops with an error; two versions are never joined.

/// One piece of a remote file, with the file's size and version when it was read.
struct RemoteChunk: Sendable {
    let data: Data
    let size: Int64
    let revision: String
}

enum RemoteMediaError: LocalizedError, Equatable {
    /// The server or engine can't read one range of a file; the viewer downloads it instead.
    case notSupported
    /// The file changed on the server while it was playing.
    case revisionChanged
    case badRange
    /// More blocks are loading at once than the memory cap allows.
    case busy

    var errorDescription: String? {
        switch self {
        case .notSupported: return "This server can't stream part of a file."
        case .revisionChanged: return "The file changed on the server while it was playing. Open it again."
        case .badRange: return "The player asked for a part of the file that isn't there."
        case .busy: return "Too many parts of the file are loading at once."
        }
    }
}

/// Where the proxy reads a remote file from.
protocol RemoteByteSource: AnyObject, Sendable {
    /// The file's size and version now.
    func describe() async throws -> (size: Int64, revision: String)
    /// Up to `length` bytes at `offset` (fewer only at the end of the file), for the version `revision`.
    func read(offset: Int64, length: Int, revision: String) async throws -> RemoteChunk
}

/// A file on a NewExplorer Companion or a WebDAV server. On a Companion with the cable and Wi-Fi, a broken
/// link waits for the other route to the same PC (NX075-05) before the range is asked for again.
final class WebDAVByteSource: RemoteByteSource, @unchecked Sendable {
    let session: WebDAVSession
    let path: String
    init(session: WebDAVSession, path: String) {
        self.session = session
        self.path = path
        session.beginActiveUse()
        runsOutside()
    }
    deinit {
        AwayLock.shared.uses(self, false)
        session.endActiveUse()
    }
    /// Build 86: a film that began while Face ID held may go on when the app is behind for longer. Only this film, not the next one.
    private func runsOutside() { if session.activeLink == .away { AwayLock.shared.uses(self, true) } }

    func describe() async throws -> (size: Int64, revision: String) {
        try await AwayLock.$user.withValue(ObjectIdentifier(self)) { try await session.mediaInfo(atPath: path) }
    }
    func read(offset: Int64, length: Int, revision: String) async throws -> RemoteChunk {
        runsOutside()
        return try await AwayLock.$user.withValue(ObjectIdentifier(self)) {
            // Back to the cable at a block boundary once it returns to the same PC.
            await session.preferCableRoute(newRun: true)
            return try await session.readRange(atPath: path, offset: offset, length: length, revision: revision)
        }
    }
}

/// A file on an SFTP server.
final class SFTPByteSource: RemoteByteSource, @unchecked Sendable {
    let session: SFTPSession
    let path: String
    init(session: SFTPSession, path: String) {
        self.session = session
        self.path = path
    }
    func describe() async throws -> (size: Int64, revision: String) {
        let probe = try await session.readRange(atPath: path, offset: 0, length: 0)
        return (probe.size, probe.revision)
    }
    func read(offset: Int64, length: Int, revision: String) async throws -> RemoteChunk {
        try await session.readRange(atPath: path, offset: offset, length: length)
    }
}

/// A file on a Windows share, read by the Rust SMB engine.
final class SMBByteSource: RemoteByteSource, @unchecked Sendable {
    let backend: any SMBBackend
    let path: String
    init(backend: any SMBBackend, path: String) {
        self.backend = backend
        self.path = path
    }
    func describe() async throws -> (size: Int64, revision: String) {
        let probe = try await backend.readRange(atPath: path, offset: 0, length: 0)
        return (probe.size, probe.revision)
    }
    func read(offset: Int64, length: Int, revision: String) async throws -> RemoteChunk {
        try await backend.readRange(atPath: path, offset: offset, length: length)
    }
}

/// Which block of which file.
struct MediaBlockKey: Hashable, Sendable {
    let item: String
    let index: Int64
}

/// The proxy's memory: 1 MiB blocks, at most `capacity` bytes kept or loading at once (32 MiB), least
/// recently used first out. Several requests for one block share one read. A read nobody waits for any
/// more is cancelled.
actor BoundedBlockCache {
    static let blockSize = 1 << 20
    static let defaultCapacity = 32 << 20

    let capacity: Int
    private var blocks: [MediaBlockKey: Data] = [:]
    private var order: [MediaBlockKey] = []
    private var storedBytes = 0
    private var loading: [MediaBlockKey: (task: Task<Data, Error>, waiters: Set<UUID>)] = [:]
    private var closed = false
    /// The most memory held or reserved at one time, for the tests.
    private(set) var peakBytes = 0

    init(capacity: Int = BoundedBlockCache.defaultCapacity) {
        self.capacity = max(capacity, Self.blockSize)
    }

    private var reservedBytes: Int { storedBytes + loading.count * Self.blockSize }

    func block(_ key: MediaBlockKey, fetch: @escaping @Sendable () async throws -> Data) async throws -> Data {
        if closed { throw CancellationError() }
        if let data = blocks[key] {
            touch(key)
            return data
        }
        let waiter = UUID()
        let task: Task<Data, Error>
        if let entry = loading[key] {
            task = entry.task
            loading[key]?.waiters.insert(waiter)
        } else {
            try makeRoom()
            task = Task { try await fetch() }
            loading[key] = (task, [waiter])
            peakBytes = max(peakBytes, reservedBytes)
        }
        do {
            let data = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { await self.leave(key, waiter: waiter, task: task) }
            }
            keep(key, data, from: task)
            return data
        } catch {
            leave(key, waiter: waiter, task: task)
            throw error
        }
    }

    /// Drops the kept blocks (a memory warning). Loads still running finish for whoever waits.
    func dropKept() {
        blocks.removeAll()
        order.removeAll()
        storedBytes = 0
    }

    /// Drops one file's kept blocks, when the player moves to another file. Build 75 review (FIX-11): reads
    /// still running for it are left alone; whoever waits for them gets them, and a closed connection
    /// still cancels its own read. The cap holds either way, since loading blocks count against it.
    func dropKept(item: String) {
        for key in order where key.item == item {
            storedBytes -= blocks.removeValue(forKey: key)?.count ?? 0
        }
        order.removeAll { $0.item == item }
    }

    /// The viewer closed: every load is cancelled and nothing more is read.
    func close() {
        closed = true
        for entry in loading.values { entry.task.cancel() }
        loading.removeAll()
        dropKept()
    }

    var keptBytes: Int { storedBytes }
    var loadingCount: Int { loading.count }

    private func keep(_ key: MediaBlockKey, _ data: Data, from task: Task<Data, Error>) {
        guard let entry = loading[key], entry.task == task else { return }
        loading.removeValue(forKey: key)
        guard !closed, blocks[key] == nil else { return }
        blocks[key] = data
        order.append(key)
        storedBytes += data.count
    }

    /// A waiter that stopped waiting. The last one to leave cancels the read.
    private func leave(_ key: MediaBlockKey, waiter: UUID, task: Task<Data, Error>) {
        guard var entry = loading[key], entry.task == task else { return }
        entry.waiters.remove(waiter)
        if entry.waiters.isEmpty {
            task.cancel()
            loading.removeValue(forKey: key)
        } else {
            loading[key] = entry
        }
    }

    private func touch(_ key: MediaBlockKey) {
        if let at = order.firstIndex(of: key) {
            order.remove(at: at)
            order.append(key)
        }
    }

    private func makeRoom() throws {
        while reservedBytes + Self.blockSize > capacity, let oldest = order.first {
            order.removeFirst()
            storedBytes -= blocks.removeValue(forKey: oldest)?.count ?? 0
        }
        if reservedBytes + Self.blockSize > capacity { throw RemoteMediaError.busy }
    }
}

/// One file the proxy serves: its size and version are read once, and every block is checked against them.
private actor ProxyItem {
    let source: any RemoteByteSource
    let name: String
    let mime: String
    private var info: (size: Int64, revision: String)?
    private var opening: Task<(size: Int64, revision: String), Error>?
    private var failure: RemoteMediaError?

    init(source: any RemoteByteSource, name: String) {
        self.source = source
        self.name = name
        let ext = (name as NSString).pathExtension
        mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
    }

    func open() async throws -> (size: Int64, revision: String) {
        if let failure { throw failure }
        if let info { return info }
        if let opening { return try await opening.value }
        let source = self.source
        let task = Task { try await source.describe() }
        opening = task
        do {
            let described = try await task.value
            guard described.size >= 0 else { throw RemoteMediaError.notSupported }
            info = described
            opening = nil
            return described
        } catch {
            opening = nil
            throw error
        }
    }

    func failed(_ error: RemoteMediaError) { failure = error }
    var hasFailed: RemoteMediaError? { failure }
}

/// The parts of a request the proxy uses.
struct MediaProxyRequest: Equatable {
    let method: String
    let path: String
    let range: String?

    /// The request line and headers, up to the empty line.
    init?(head: Data) {
        guard let text = String(data: head, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        guard first.count == 3, first[2].hasPrefix("HTTP/1.") else { return nil }
        method = String(first[0]).uppercased()
        path = String(first[1])
        var range: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            if line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "range" {
                range = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        self.range = range
    }
}

/// What a Range header asks for.
enum MediaRangeAnswer: Equatable {
    case whole
    case part(start: Int64, end: Int64)
    case unsatisfiable

    /// `bytes=a-b`, `bytes=a-` or `bytes=-n`. Anything else, or several ranges, is answered with the whole file.
    static func parse(_ header: String?, size: Int64) -> MediaRangeAnswer {
        guard let header else { return .whole }
        let value = header.trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("bytes="), !value.contains(",") else { return .whole }
        let spec = value.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .whole }
        let first = parts[0].trimmingCharacters(in: .whitespaces)
        let second = parts[1].trimmingCharacters(in: .whitespaces)
        if first.isEmpty {
            guard let suffix = Int64(second), suffix >= 0 else { return .whole }
            guard suffix > 0, size > 0 else { return .unsatisfiable }
            return .part(start: max(0, size - suffix), end: size - 1)
        }
        guard let start = Int64(first), start >= 0 else { return .whole }
        guard start < size else { return .unsatisfiable }
        if second.isEmpty { return .part(start: start, end: size - 1) }
        guard let end = Int64(second), end >= start else { return .whole }
        return .part(start: start, end: min(end, size - 1))
    }
}

/// The local server AVPlayer reads remote media from. One per viewer; `stop()` ends every read.
actor RemoteMediaProxy {
    /// A random 128-bit path segment: only addresses this proxy handed out are answered.
    let token: String
    let cache: BoundedBlockCache
    private var listener: NWListener?
    private var port: UInt16?
    private var starting: Task<UInt16, Error>?
    private var items: [String: ProxyItem] = [:]
    private var playing: String?
    private var serving: [ObjectIdentifier: (connection: NWConnection, task: Task<Void, Never>)] = [:]
    private var stopped = false
    private var memoryWarning: NSObjectProtocol?
    private let queue = DispatchQueue(label: "newexplorer.remote-media-proxy")
    /// Build 75 review (FIX-09): how long a finished answer waits for the player to close its side after
    /// the proxy closed its own, before the connection is cancelled.
    static let finishDrain: UInt64 = 1_000_000_000

    init(capacity: Int = BoundedBlockCache.defaultCapacity) {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
        }
        token = bytes.map { String(format: "%02x", $0) }.joined()
        cache = BoundedBlockCache(capacity: capacity)
    }

    /// The address AVPlayer opens for `name` read from `source`. The file's size and version are read here,
    /// so a server that can't stream says so before the player starts (the viewer then downloads the file).
    func url(for source: any RemoteByteSource, name: String) async throws -> URL {
        let port = try await ready()
        let key = UUID().uuidString.lowercased()
        let item = ProxyItem(source: source, name: name)
        items[key] = item
        do {
            _ = try await item.open()
        } catch {
            items.removeValue(forKey: key)
            throw error
        }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        let escaped = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "media"
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(token)/\(key)/\(escaped)") else {
            throw RemoteMediaError.notSupported
        }
        return url
    }

    /// Ends every read and closes the listener; nothing is left on disk.
    func stop() async {
        stopped = true
        starting?.cancel()
        starting = nil
        listener?.cancel()
        listener = nil
        for (_, entry) in serving {
            entry.task.cancel()
            entry.connection.cancel()
        }
        serving.removeAll()
        items.removeAll()
        if let memoryWarning { NotificationCenter.default.removeObserver(memoryWarning) }
        memoryWarning = nil
        await cache.close()
    }

    /// Build 75 review (MED-10): a proxy let go without `stop()` still closes its listener, its connections
    /// and its memory-warning observer.
    deinit {
        starting?.cancel()
        listener?.cancel()
        for entry in serving.values {
            entry.task.cancel()
            entry.connection.cancel()
        }
        if let memoryWarning { NotificationCenter.default.removeObserver(memoryWarning) }
    }

    /// For the tests: how many requests are being answered now.
    var openConnections: Int { serving.count }

    // MARK: Listener

    private func ready() async throws -> UInt16 {
        if stopped { throw CancellationError() }
        if let port { return port }
        if let starting { return try await starting.value }
        let queue = self.queue
        let task = Task<UInt16, Error> { [weak self] in
            let parameters = NWParameters.tcp
            // Bound to the loopback address, so only apps on this iPhone can reach it. Build 75 CI fix: no
            // acceptLocalOnly; with it the simulator dropped every connection from 127.0.0.1 unanswered.
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                Task { await self.accept(connection) }
            }
            let port = try await Self.start(listener, on: queue)
            guard let self else { listener.cancel(); throw CancellationError() }
            try await self.adopt(listener, port: port)
            return port
        }
        starting = task
        do {
            return try await task.value
        } catch {
            starting = nil
            throw error
        }
    }

    private func adopt(_ listener: NWListener, port: UInt16) throws {
        guard !stopped else { listener.cancel(); throw CancellationError() }
        self.listener = listener
        self.port = port
        starting = nil
        let cache = self.cache
        memoryWarning = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in
            Task { await cache.dropKept() }
        }
    }

    private static func start(_ listener: NWListener, on queue: DispatchQueue) async throws -> UInt16 {
        let once = ResumeOnce()
        // Build 75 review (MED-10): a cancelled start cancels the listener, which ends the wait below.
        return try await withTaskCancellationHandler {
            try await waitForReady(listener, on: queue, once: once)
        } onCancel: {
            listener.cancel()
        }
    }

    private static func waitForReady(_ listener: NWListener, on queue: DispatchQueue, once: ResumeOnce) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue {
                        once.run { continuation.resume(returning: port) }
                    } else {
                        once.run { continuation.resume(throwing: RemoteMediaError.notSupported) }
                    }
                case let .failed(error):
                    once.run { continuation.resume(throwing: error) }
                case .cancelled:
                    once.run { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        let task = Task.detached { [weak self] in
            guard let self else { connection.cancel(); return }
            await Self.serve(connection, proxy: self)
            await self.finished(id)
        }
        serving[id] = (connection, task)
        // A client that closes its socket cancels whatever is being read for it.
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: task.cancel()
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func finished(_ id: ObjectIdentifier) {
        serving.removeValue(forKey: id)
    }

    /// The item an address names, and the one the player uses now. Blocks of an item the player left are
    /// dropped, so swiping through several videos stays within the one memory cap.
    private func item(for path: String) -> (key: String, item: ProxyItem)? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, Self.same(String(parts[0]), token) else { return nil }
        let key = String(parts[1])
        guard let item = items[key] else { return nil }
        if playing != key {
            if let previous = playing {
                // Build 75 review (FIX-11): only blocks nobody reads now; a neighbour page's probe never cuts
                // the reads of the video on screen.
                let cache = self.cache
                Task { await cache.dropKept(item: previous) }
            }
            playing = key
        }
        return (key, item)
    }

    /// Compares the whole token, whatever the first different character.
    private static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    // MARK: Answering one request

    /// Build 75 review (FIX-09): a complete answer ends with the proxy's FIN, and the connection is cancelled
    /// only once the player closed its side or `finishDrain` passed, so the last bytes are never cut by a
    /// reset. An answer that broke off is cancelled at once.
    private static func serve(_ connection: NWConnection, proxy: RemoteMediaProxy) async {
        if await answer(connection, proxy: proxy) {
            await finish(connection)
        }
        connection.cancel()
    }

    /// Closes the proxy's side and gives the player a moment to read to the end. The player closing its side
    /// cancels this task (see `accept`), which ends the wait early.
    private static func finish(_ connection: NWConnection) async {
        guard !Task.isCancelled else { return }
        let sent: Bool = await withCheckedContinuation { continuation in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { error in continuation.resume(returning: error == nil) })
        }
        guard sent else { return }
        try? await Task.sleep(nanoseconds: finishDrain)
    }

    /// Answers one request. True when the whole answer went out (a status answer counts), false when it
    /// broke off or the request was cancelled.
    private static func answer(_ connection: NWConnection, proxy: RemoteMediaProxy) async -> Bool {
        guard let head = try? await readHead(connection), let request = MediaProxyRequest(head: head) else {
            return (try? await send(connection, status(400, "Bad Request"))) != nil
        }
        watchForClose(connection)
        guard request.method == "GET" || request.method == "HEAD" else {
            return (try? await send(connection, status(405, "Method Not Allowed", extra: "Allow: GET, HEAD\r\n"))) != nil
        }
        guard let found = await proxy.item(for: request.path) else {
            return (try? await send(connection, status(404, "Not Found"))) != nil
        }
        let key = found.key
        let item = found.item
        let info: (size: Int64, revision: String)
        do {
            info = try await item.open()
        } catch {
            return (try? await send(connection, status(for: error))) != nil
        }
        let size = info.size
        let mime = item.mime
        let range = MediaRangeAnswer.parse(request.range, size: size)
        var start: Int64 = 0
        var end: Int64 = size - 1
        var partial = false
        switch range {
        case .unsatisfiable:
            return (try? await send(connection, status(416, "Range Not Satisfiable", extra: "Content-Range: bytes */\(size)\r\n"))) != nil
        case let .part(from, to):
            start = from
            end = to
            partial = true
        case .whole:
            break
        }
        let length = size == 0 ? 0 : end - start + 1
        func header() -> Data {
            var text = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            text += "Content-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\n"
            if partial { text += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
            text += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
            return Data(text.utf8)
        }
        if request.method == "HEAD" || length == 0 {
            return (try? await send(connection, header())) != nil
        }
        let blockSize = Int64(BoundedBlockCache.blockSize)
        var index = start / blockSize
        var data: Data
        // The first block is read before the answer starts, so a failure is a status and not a cut file.
        do {
            data = try await block(index, key: key, item: item, info: info, proxy: proxy)
        } catch {
            if error is CancellationError { return false }
            return (try? await send(connection, status(for: error))) != nil
        }
        do {
            try await send(connection, header())
            var cursor = start
            while true {
                let blockStart = index * blockSize
                let from = Int(cursor - blockStart)
                let to = Int(min(end + 1, blockStart + Int64(data.count)) - blockStart)
                // Nothing more to send before the end: the answer is short, so it broke off.
                guard from < to else { return false }
                try await send(connection, data.subdata(in: (data.startIndex + from)..<(data.startIndex + to)))
                cursor = blockStart + Int64(to)
                if cursor > end { return true }
                index += 1
                // A failure here cuts the answer short, which the player reports; stale bytes are never sent.
                data = try await block(index, key: key, item: item, info: info, proxy: proxy)
            }
        } catch {
            return false
        }
    }

    private static func block(_ index: Int64, key: String, item: ProxyItem,
                              info: (size: Int64, revision: String), proxy: RemoteMediaProxy) async throws -> Data {
        if let failure = await item.hasFailed { throw failure }
        let blockSize = Int64(BoundedBlockCache.blockSize)
        let offset = index * blockSize
        let length = Int(min(blockSize, info.size - offset))
        guard length > 0 else { throw RemoteMediaError.badRange }
        let source = item.source
        let revision = info.revision
        let size = info.size
        do {
            return try await proxy.cache.block(MediaBlockKey(item: key, index: index)) {
                let chunk = try await source.read(offset: offset, length: length, revision: revision)
                guard chunk.revision == revision, chunk.size == size else { throw RemoteMediaError.revisionChanged }
                guard chunk.data.count == length else { throw URLError(.networkConnectionLost) }
                return chunk.data
            }
        } catch let error as RemoteMediaError where error == .revisionChanged {
            await item.failed(.revisionChanged)
            throw error
        }
    }

    private static func status(for error: Error) -> Data {
        if error is CancellationError { return status(503, "Service Unavailable") }
        switch error as? RemoteMediaError {
        case .revisionChanged: return status(409, "Conflict")
        case .badRange: return status(416, "Range Not Satisfiable")
        case .busy: return status(503, "Service Unavailable")
        default: return status(502, "Bad Gateway")
        }
    }

    private static func status(_ code: Int, _ reason: String, extra: String = "") -> Data {
        Data("HTTP/1.1 \(code) \(reason)\r\n\(extra)Content-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }

    // MARK: Socket helpers

    private static let maxHead = 16 * 1024

    /// Reads up to the empty line that ends the headers.
    private static func readHead(_ connection: NWConnection) async throws -> Data {
        var head = Data()
        let end = Data("\r\n\r\n".utf8)
        while head.range(of: end) == nil {
            guard head.count < maxHead else { throw RemoteMediaError.badRange }
            let (data, complete) = try await receive(connection, max: maxHead - head.count)
            if let data { head.append(data) }
            if complete && head.range(of: end) == nil { throw RemoteMediaError.badRange }
        }
        return head.subdata(in: head.startIndex..<head.range(of: end)!.lowerBound)
    }

    private static func receive(_ connection: NWConnection, max: Int) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: Swift.max(max, 1)) { data, _, complete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data, complete))
                }
            }
        }
    }

    /// The client closing its side ends the connection, which cancels the reads for it.
    private static func watchForClose(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, complete, error in
            if complete || error != nil { connection.cancel() }
        }
    }

    private static func send(_ connection: NWConnection, _ data: Data) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }
}

/// Resumes a continuation once, whichever state comes first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}
