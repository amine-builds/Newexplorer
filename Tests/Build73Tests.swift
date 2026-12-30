import Combine
import CryptoKit
import Foundation
import Network
import XCTest
@testable import Newexplorer

// Build 73 (NX073-02, corrected in NX073-03): Replace is bound to the file on the PC that the person approved.
// Run in the iPhone simulator. This fixture controls the point at which the PC changes or loses a reply.

/// A PC on 127.0.0.1 that answers like NewExplorer Companion (this build, Build 72, Build 71) or like a
/// third-party WebDAV server. Files live in memory; every write gives the file a new revision.
private final class ReplaceCompanion: @unchecked Sendable {
    enum Mode { case current, build72, build71, thirdParty }
    enum Drop { case beforeApplying, afterApplying }

    struct Request: Sendable {
        var method: String
        var path: String
        var query: [String: String]
        var headers: [String: String]
        var body: Data
    }

    private struct Upload {
        var path: String
        var size: Int
        var overwrite: Bool
        var revision: String?
        var original: Int?
        var data: Data
    }

    let mode: Mode
    private let listener: NWListener
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var generations: [String: Int] = [:]
    private var folders: Set<String> = ["/"]
    private var uploads: [String: Upload] = [:]
    private var seen: [Request] = []
    private var connections: [NWConnection] = []
    private(set) var port: UInt16 = 0
    private let root = String(repeating: "7", count: 64)

    // One-shot hooks for the next final request (the MOVE of a staged upload, or a commit).
    private var _beforeFinal: (@Sendable () -> Void)?
    private var _dropFinal: Drop?
    // Called each time a staged PUT or an upload piece has been received.
    private var _onPut: (@Sendable () -> Void)?
    private var _headStatus: Int?
    private var _headRevision: String?
    // Names the folder listing shows although nothing is there (HEAD says 404).
    private var _ghostNames: Set<String> = []
    // Called with the path of each HEAD before it is answered.
    private var _onHead: (@Sendable (String) -> Void)?
    // What a program on the PC has open: it can be read, but nothing may take its place.
    private var _open: Set<String> = []

    var beforeFinal: (@Sendable () -> Void)? {
        get { lock.withLock { _beforeFinal } }
        set { lock.withLock { _beforeFinal = newValue } }
    }
    var dropFinal: Drop? {
        get { lock.withLock { _dropFinal } }
        set { lock.withLock { _dropFinal = newValue } }
    }
    var onPut: (@Sendable () -> Void)? {
        get { lock.withLock { _onPut } }
        set { lock.withLock { _onPut = newValue } }
    }
    var headStatus: Int? {
        get { lock.withLock { _headStatus } }
        set { lock.withLock { _headStatus = newValue } }
    }
    var headRevision: String? {
        get { lock.withLock { _headRevision } }
        set { lock.withLock { _headRevision = newValue } }
    }
    var ghostNames: Set<String> {
        get { lock.withLock { _ghostNames } }
        set { lock.withLock { _ghostNames = newValue } }
    }
    var onHead: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onHead } }
        set { lock.withLock { _onHead = newValue } }
    }
    var open: Set<String> {
        get { lock.withLock { _open } }
        set { lock.withLock { _open = newValue } }
    }

    init(_ mode: Mode) throws {
        self.mode = mode
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            self.lock.withLock { self.connections.append(conn) }
            conn.start(queue: .global())
            self.process(conn, buffer: Data())
        }
    }

    func start() throws {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            throw ExplorerError("listener did not start")
        }
        self.port = port
    }

    func stop() {
        listener.cancel()
        lock.withLock { connections.forEach { $0.cancel() }; connections.removeAll() }
    }

    // MARK: The PC's files, as the tests see and change them

    func write(_ path: String, _ data: Data) { lock.withLock { store(path, data) } }
    func delete(_ path: String) { lock.withLock { _ = files.removeValue(forKey: path) } }
    func read(_ path: String) -> Data? { lock.withLock { files[path] } }
    func makeFolder(_ path: String) { lock.withLock { _ = folders.insert(path) } }
    func hasFolder(_ path: String) -> Bool { lock.withLock { folders.contains(path) } }
    /// Every path the PC holds, files and folders.
    var allPaths: [String] { lock.withLock { Array(files.keys) + Array(folders) } }
    func revision(_ path: String) -> String? { lock.withLock { revisionLocked(path) } }

    var requests: [Request] { lock.withLock { seen } }
    /// Staged files and upload sessions the PC still holds.
    var leftovers: [String] {
        lock.withLock { files.keys.filter { ($0 as NSString).lastPathComponent.hasPrefix(".NX-") } + Array(uploads.keys) }
    }
    var pinnedMoves: Int { requests.filter { $0.method == "MOVE" && $0.headers["x-nx-dest-revision"] != nil }.count }
    var pinnedInits: Int { requests.filter { $0.path == "/_nx/v1/upload/init" && Self.json($0.body)?["revision"] != nil }.count }
    var finalRequests: Int { requests.filter { $0.method == "MOVE" || $0.path.hasSuffix("/commit") }.count }
    var uploadRequests: Int { requests.filter { ($0.method == "PUT") || $0.path == "/_nx/v1/upload/init" }.count }
    var heads: Int { requests.filter { $0.method == "HEAD" }.count }
    var listings: Int { requests.filter { $0.method == "PROPFIND" }.count }
    /// Renames and deletions of anything other than the app's own staged uploads.
    var renamesAndDeletes: [Request] {
        requests.filter { r in
            let leaf = (r.path as NSString).lastPathComponent
            return (r.method == "MOVE" || r.method == "DELETE") && !r.path.hasPrefix("/_nx/") && !leaf.hasPrefix(".NX-put-")
        }
    }

    private func store(_ path: String, _ data: Data) {
        files[path] = data
        generations[path, default: 0] += 1
    }

    private func revisionLocked(_ path: String) -> String? {
        guard let data = files[path] else { return nil }
        let text = "\(path)|\(generations[path, default: 0])|\(data.count)"
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func json(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func isRevision(_ value: String) -> Bool {
        value.utf8.count == 64 && value.allSatisfy(\.isHexDigit)
    }

    private static func normalize(_ path: String) -> String {
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p.isEmpty ? "/" : p
    }

    private static func parent(_ path: String) -> String {
        let p = (path as NSString).deletingLastPathComponent
        return p.isEmpty ? "/" : p
    }

    // MARK: HTTP

    private func process(_ conn: NWConnection, buffer: Data) {
        var all = buffer
        if let request = Self.parse(&all) {
            answer(conn, request) { [weak self, all] keepGoing in
                if keepGoing { self?.process(conn, buffer: all) }
            }
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self, all] data, _, complete, error in
            guard let self else { return }
            var more = all
            if let data { more.append(data) }
            if (data?.isEmpty ?? true) && (complete || error != nil) { conn.cancel(); return }
            self.process(conn, buffer: more)
        }
    }

    /// One whole request from the front of the buffer, or nil while it is still arriving.
    private static func parse(_ buffer: inout Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ").map(String.init)
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = headers[key].map { $0 + ", " + value } ?? value
        }
        var body = Data()
        var consumed = end.upperBound
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            var at = end.upperBound
            while true {
                guard let lineEnd = buffer[at...].range(of: Data("\r\n".utf8)) else { return nil }
                let sizeText = String(decoding: buffer[at..<lineEnd.lowerBound], as: UTF8.self)
                guard let size = Int(sizeText.split(separator: ";").first ?? "", radix: 16) else { return nil }
                let start = lineEnd.upperBound
                guard buffer.endIndex - start >= size + 2 else { return nil }
                if size == 0 { consumed = start + 2; break }
                body.append(buffer[start..<(start + size)])
                at = start + size + 2
            }
        } else {
            let length = Int(headers["content-length"] ?? "0") ?? 0
            guard buffer.endIndex - end.upperBound >= length else { return nil }
            body = Data(buffer[end.upperBound..<(end.upperBound + length)])
            consumed = end.upperBound + length
        }
        buffer = Data(buffer[consumed...])
        let comps = URLComponents(string: parts[1])
        let rawPath = comps?.percentEncodedPath ?? parts[1]
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let path = normalize(rawPath.removingPercentEncoding ?? rawPath)
        return Request(method: parts[0], path: path, query: query, headers: headers, body: body)
    }

    private func send(_ conn: NWConnection, _ status: Int, _ headers: [String] = [], _ body: Data = Data(),
                      then: @escaping @Sendable (Bool) -> Void) {
        var text = "HTTP/1.1 \(status) Status\r\n"
        for h in headers { text += h + "\r\n" }
        text += "Content-Length: \(body.count)\r\n\r\n"
        var out = Data(text.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in then(true) })
    }

    /// The reply is lost: the connection closes without an answer.
    private func drop(_ conn: NWConnection, then: @escaping @Sendable (Bool) -> Void) {
        conn.cancel()
        then(false)
    }

    private var companion: Bool { mode != .thirdParty }
    private var refusalHeader: [String] { mode == .current ? ["X-NX-Refusal: destination-changed"] : [] }

    private var optionsHeaders: [String] {
        switch mode {
        case .current:
            return ["DAV: 1, 2", "Accept-Ranges: bytes", "X-NewExplorer-Companion: 1", "X-NewExplorer-Version: 2.0.73",
                    "X-NX-Root: \(root)", "X-NewExplorer-Capabilities: chunked-upload, sha256,, Dest-Revision , future-feature",
                    "X-NX-Future-Header: ignored"]
        case .build72:
            return ["DAV: 1, 2", "Accept-Ranges: bytes", "X-NewExplorer-Companion: 1", "X-NewExplorer-Version: 2.0.72",
                    "X-NX-Root: \(root)", "X-NewExplorer-Capabilities: chunked-upload, sha256"]
        case .build71:
            return ["DAV: 1, 2", "Accept-Ranges: bytes", "X-NewExplorer-Companion: 1", "X-NewExplorer-Version: 2.0.71",
                    "X-NewExplorer-Capabilities: chunked-upload, sha256"]
        case .thirdParty:
            return ["DAV: 1, 2", "Accept-Ranges: bytes"]
        }
    }

    private func answer(_ conn: NWConnection, _ r: Request, then: @escaping @Sendable (Bool) -> Void) {
        lock.withLock { seen.append(r.method == "PUT" ? Request(method: r.method, path: r.path, query: r.query, headers: r.headers, body: Data()) : r) }
        let reply = { (status: Int, headers: [String], body: Data) in self.send(conn, status, headers, body, then: then) }
        let api = r.path.hasPrefix("/_nx/v1/")
        if api && !companion { return reply(404, [], Data()) }
        switch r.method {
        case "OPTIONS":
            reply(200, optionsHeaders, Data())
        case "GET" where api, "POST" where r.path == "/_nx/v1/transfer/status":
            reply(404, [], Data())
        case "POST" where r.path == "/_nx/v1/upload/init":
            initUpload(r, reply)
        case "PUT" where api:
            piece(r, reply)
        case "POST" where api && r.path.hasSuffix("/commit"):
            commit(conn, r, then: then)
        case "DELETE" where api:
            let id = (r.path as NSString).lastPathComponent
            lock.withLock { _ = uploads.removeValue(forKey: id) }
            reply(204, [], Data())
        case "PROPFIND":
            propfind(r, reply)
        case "HEAD":
            onHead?(r.path)
            head(r, reply)
        case "MKCOL":
            let status: Int = lock.withLock {
                if files[r.path] != nil || folders.contains(r.path) { return 405 }
                guard folders.contains(Self.parent(r.path)) else { return 409 }
                folders.insert(r.path)
                return 201
            }
            reply(status, [], Data())
        case "PUT":
            let overwrite = r.headers["overwrite"]?.uppercased() != "F"
            let status: Int = lock.withLock {
                if folders.contains(r.path) { return 405 }
                if files[r.path] != nil && !overwrite { return 412 }
                store(r.path, r.body)
                return 201
            }
            if status == 201 { onPut?() }
            reply(status, [], Data())
        case "MOVE":
            move(conn, r, then: then)
        case "DELETE":
            let found: Bool = lock.withLock {
                if files.removeValue(forKey: r.path) != nil { return true }
                guard folders.remove(r.path) != nil else { return false }
                let inside = r.path + "/"
                for path in files.keys where path.hasPrefix(inside) { files.removeValue(forKey: path) }
                folders = folders.filter { !$0.hasPrefix(inside) }
                return true
            }
            reply(found ? 204 : 404, [], Data())
        default:
            reply(405, [], Data())
        }
    }

    private func propfind(_ r: Request, _ reply: (Int, [String], Data) -> Void) {
        let depth = r.headers["depth"] ?? "1"
        let rows: [(String, Bool, Int)]? = lock.withLock {
            if let data = files[r.path] { return [(r.path, false, data.count)] }
            guard folders.contains(r.path) else { return nil }
            var list: [(String, Bool, Int)] = [(r.path, true, 0)]
            guard depth != "0" else { return list }
            for (path, data) in files where Self.parent(path) == r.path { list.append((path, false, data.count)) }
            for path in folders where path != r.path && Self.parent(path) == r.path { list.append((path, true, 0)) }
            for name in _ghostNames {
                let path = (r.path == "/" ? "" : r.path) + "/" + name
                if files[path] == nil { list.append((path, false, 1)) }
            }
            return list
        }
        guard let rows else { return reply(404, [], Data()) }
        var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
        for (path, isFolder, size) in rows {
            let href = (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path) + (isFolder && path != "/" ? "/" : "")
            xml += "<D:response><D:href>\(href)</D:href><D:propstat><D:prop>"
            xml += isFolder ? "<D:resourcetype><D:collection/></D:resourcetype>"
                            : "<D:resourcetype/><D:getcontentlength>\(size)</D:getcontentlength>"
            xml += "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
        }
        xml += "</D:multistatus>"
        reply(207, ["Content-Type: application/xml; charset=utf-8"], Data(xml.utf8))
    }

    private func head(_ r: Request, _ reply: (Int, [String], Data) -> Void) {
        if let status = headStatus { return reply(status, [], Data()) }
        let state: (Int, String?) = lock.withLock {
            if folders.contains(r.path) { return (405, nil) }
            guard files[r.path] != nil else { return (404, nil) }
            return (200, revisionLocked(r.path))
        }
        var headers: [String] = []
        if state.0 == 200, mode == .current || mode == .build72, let revision = headRevision ?? state.1 {
            headers.append("X-NX-Revision: \(revision)")
        }
        reply(state.0, headers, Data())
    }

    private func move(_ conn: NWConnection, _ r: Request, then: @escaping @Sendable (Bool) -> Void) {
        guard let raw = r.headers["destination"], let url = URL(string: raw) else { return send(conn, 400, then: then) }
        let dest = Self.normalize(url.path)
        let overwrite = r.headers["overwrite"]?.uppercased() != "F"
        let pinned = r.headers["x-nx-dest-revision"]
        let folderMove: Int? = lock.withLock {
            guard folders.contains(r.path) else { return nil }
            guard pinned == nil else { return 400 }
            if files[dest] != nil || folders.contains(dest) {
                if !overwrite { return mode == .thirdParty ? 412 : 409 }
                return 409 // this PC never overwrites a folder in one step
            }
            guard folders.contains(Self.parent(dest)) else { return 409 }
            let inside = r.path + "/"
            for (path, data) in files where path.hasPrefix(inside) {
                files.removeValue(forKey: path)
                store(dest + "/" + path.dropFirst(inside.count), data)
            }
            for path in folders where path == r.path || path.hasPrefix(inside) {
                folders.remove(path)
                folders.insert(path == r.path ? dest : dest + "/" + path.dropFirst(inside.count))
            }
            return 201
        }
        if let folderMove { return send(conn, folderMove, then: then) }
        let staged = (r.path as NSString).lastPathComponent.hasPrefix(".NX-put-")
        var drop: Drop?
        if staged {
            let hook: (@Sendable () -> Void)? = lock.withLock { defer { _beforeFinal = nil }; return _beforeFinal }
            hook?()
            drop = lock.withLock { defer { _dropFinal = nil }; return _dropFinal }
        }
        if drop == .beforeApplying { return self.drop(conn, then: then) }
        if mode == .current, let own = r.headers["x-nx-revision"],
           lock.withLock({ revisionLocked(r.path) })?.caseInsensitiveCompare(own) != .orderedSame {
            return send(conn, 412, ["X-NX-Refusal: source-changed"],
                        Data("The file changed on the PC before it was moved. Nothing was moved.".utf8), then: then)
        }
        if mode == .current, !open.isDisjoint(with: [r.path, dest]) {
            return send(conn, 409, ["X-NX-Refusal: in-use"], Data("A program on the PC has it open.".utf8), then: then)
        }
        let outcome: (Int, [String]) = lock.withLock {
            // Older PCs don't know X-NX-Dest-Revision and never check it.
            if mode == .current, let pinned {
                let value = pinned.trimmingCharacters(in: .whitespaces)
                guard Self.isRevision(value), overwrite else { return (400, []) }
                guard files[dest] != nil, revisionLocked(dest)?.caseInsensitiveCompare(value) == .orderedSame else {
                    return (412, refusalHeader)
                }
            }
            guard let data = files[r.path] else { return (404, []) }
            if folders.contains(dest) { return (409, []) }
            let existed = files[dest] != nil
            if existed && !overwrite { return (mode == .thirdParty ? 412 : 409, []) }
            files.removeValue(forKey: r.path)
            store(dest, data)
            return (existed ? 204 : 201, [])
        }
        if drop == .afterApplying && outcome.0 < 300 { return self.drop(conn, then: then) }
        send(conn, outcome.0, outcome.1, then: then)
    }

    private func initUpload(_ r: Request, _ reply: (Int, [String], Data) -> Void) {
        guard let body = Self.json(r.body), let path = body["path"] as? String, let size = body["size"] as? Int else {
            return reply(400, [], Data())
        }
        let target = Self.normalize(path)
        let overwrite = body["overwrite"] as? Bool ?? false
        var revision: String?
        if mode == .current, let raw = body["revision"] {
            guard let text = raw as? String, Self.isRevision(text.trimmingCharacters(in: .whitespaces)), overwrite else {
                return reply(400, [], Data())
            }
            revision = text.trimmingCharacters(in: .whitespaces)
        }
        let outcome: (Int, [String], String?) = lock.withLock {
            if let revision, revisionLocked(target)?.caseInsensitiveCompare(revision) != .orderedSame {
                return (412, refusalHeader, nil)
            }
            if files[target] != nil && !overwrite { return (409, [], nil) }
            let id = UUID().uuidString
            uploads[id] = Upload(path: target, size: size, overwrite: overwrite, revision: revision,
                                 original: files[target] == nil ? nil : generations[target], data: Data(count: size))
            return (201, [], id)
        }
        guard let id = outcome.2 else { return reply(outcome.0, outcome.1, Data()) }
        reply(201, ["Content-Type: application/json"], Data("{\"id\":\"\(id)\",\"chunk_size\":1048576,\"max_streams\":2}".utf8))
    }

    private func piece(_ r: Request, _ reply: (Int, [String], Data) -> Void) {
        let id = (r.path as NSString).lastPathComponent
        let offset = Int(r.query["offset"] ?? "") ?? -1
        let ok: Bool = lock.withLock {
            guard var upload = uploads[id], offset >= 0, offset + r.body.count <= upload.size else { return false }
            upload.data.replaceSubrange(offset..<(offset + r.body.count), with: r.body)
            uploads[id] = upload
            return true
        }
        if ok { onPut?() }
        reply(ok ? 200 : 400, [], Data("{}".utf8))
    }

    private func commit(_ conn: NWConnection, _ r: Request, then: @escaping @Sendable (Bool) -> Void) {
        let id = ((r.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let hook: (@Sendable () -> Void)? = lock.withLock { defer { _beforeFinal = nil }; return _beforeFinal }
        hook?()
        let drop: Drop? = lock.withLock { defer { _dropFinal = nil }; return _dropFinal }
        if drop == .beforeApplying { return self.drop(conn, then: then) }
        let wanted = (Self.json(r.body)?["sha256"] as? String)?.lowercased()
        let outcome: (Int, [String], Data) = lock.withLock {
            guard let upload = uploads.removeValue(forKey: id) else { return (404, [], Data()) }
            let digest = SHA256.hash(data: upload.data).map { String(format: "%02x", $0) }.joined()
            guard digest == wanted else { return (400, [], Data()) }
            if let revision = upload.revision {
                guard revisionLocked(upload.path)?.caseInsensitiveCompare(revision) == .orderedSame else {
                    return (412, refusalHeader, Data())
                }
            } else if upload.overwrite {
                let now = files[upload.path] == nil ? nil : generations[upload.path]
                if now != upload.original { return (409, refusalHeader, Data()) }
            } else if files[upload.path] != nil {
                return (409, [], Data())
            }
            store(upload.path, upload.data)
            return (200, ["Content-Type: application/json"],
                    Data("{\"ok\":true,\"size\":\(upload.size),\"sha256\":\"\(digest)\"}".utf8))
        }
        if drop == .afterApplying && outcome.0 == 200 { return self.drop(conn, then: then) }
        send(conn, outcome.0, outcome.1, outcome.2, then: then)
    }
}

/// Names collected from any thread.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ name: String) { lock.withLock { list.append(name) } }
    var names: [String] { lock.withLock { list } }
}

/// Collects what a test's closures saw.
@MainActor
private final class Seen {
    var questions: [ClashQuestion] = []
    var names: [String] = []
    var report: TransferCenter.Report?
}

final class Build73Tests: MadeUpCableTestCase {
    // Both sides of the 2 MiB line: staged PUT then MOVE below it, chunked init then commit from it.
    private static let sizes = [1_024, 2_097_151, 2_097_152, 8_388_608]
    private static let route = 2_097_152
    private var savedMode: WebDAVTransportMode?

    override func setUp() async throws {
        savedMode = await MainActor.run { WebDAVSettings.shared.mode }
        await MainActor.run { WebDAVSettings.shared.mode = .auto }
    }

    override func tearDown() async throws {
        if let savedMode { await MainActor.run { WebDAVSettings.shared.mode = savedMode } }
    }

    private struct Rig {
        let server: ReplaceCompanion
        let session: WebDAVSession
        let local: URL
        func close() {
            session.disconnect()
            server.stop()
            try? Files.fm.removeItem(at: local)
        }
        func source(_ name: String) -> URL { local.appendingPathComponent(name) }
    }

    private func makeRig(_ mode: ReplaceCompanion.Mode = .current) async throws -> Rig {
        let server = try ReplaceCompanion(mode)
        try server.start()
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(server.port)", link: .usb, auth: .none)
        return Rig(server: server, session: session, local: try Files.workspace())
    }

    private static func payload(_ size: Int, _ seed: UInt8 = 0x5A) -> Data {
        var data = Data(repeating: seed, count: size)
        if size > 0 { data[0] = seed &+ 1 }
        return data
    }

    private static func entry(_ name: String, _ size: Int) -> Entry {
        Entry(id: name, name: name, isFolder: false, bytes: Int64(size), date: nil)
    }

    /// Sends one local file to the PC's top folder, answering any name clash with `answer`.
    @MainActor
    private func send(_ rig: Rig, _ name: String, _ size: Int, move: Bool, meter: TransferMeter = TransferMeter(),
                      answer: @escaping @MainActor (ClashQuestion) async -> ConflictChoice) async throws -> Bool {
        var hooks = TransferHooks(meter: meter)
        hooks.resolveClash = answer
        return try await Transfer.run(Self.entry(name, size), from: .local(rig.local), to: .webdav(rig.session, "/"),
                                      move: move, hooks: hooks)
    }

    /// A PC holding an older `name`, and a newer local file of `size` bytes with the same name.
    @MainActor
    private func scenario(_ size: Int, move: Bool, mode: ReplaceCompanion.Mode = .current,
                          _ body: @MainActor (Rig, String, Data, Data) async throws -> Void) async throws {
        let rig = try await makeRig(mode)
        defer { rig.close() }
        let name = "file-\(size).bin"
        let old = Data(repeating: 0x0A, count: 100)
        let new = Self.payload(size)
        rig.server.write("/" + name, old)
        try new.write(to: rig.source(name))
        try await body(rig, name, old, new)
    }

    private func label(_ size: Int, _ move: Bool) -> String { "\(move ? "Move" : "Copy") \(size) bytes" }

    @MainActor
    private func expectRefused(_ name: String, _ context: String, _ operation: () async throws -> Bool) async {
        do {
            _ = try await operation()
            XCTFail("\(context): replaced a file that changed after Replace")
        } catch let refused as ReplaceRefused {
            XCTAssertEqual(refused.name, name, context)
            XCTAssertTrue(refused.localizedDescription.contains("Nothing was replaced"), context)
        } catch {
            XCTFail("\(context): \(error)")
        }
    }

    // MARK: T1 to T6, one file, Copy and Move, both routes

    @MainActor func testT1UnchangedFileIsReplacedAtTheApprovedRevision() async throws {
        for size in Self.sizes { for move in [false, true] {
            try await scenario(size, move: move) { rig, name, _, new in
                let context = label(size, move)
                let seen = Seen()
                let done = try await send(rig, name, size, move: move) { question in
                    seen.questions.append(question)
                    return .replace
                }
                XCTAssertTrue(done, context)
                XCTAssertEqual(seen.questions, [ClashQuestion(name: name)], context)
                XCTAssertEqual(rig.server.read("/" + name), new, context)
                XCTAssertEqual(Files.fm.fileExists(atPath: rig.source(name).path), !move, context)
                XCTAssertEqual(size >= Self.route ? rig.server.pinnedInits : rig.server.pinnedMoves, 1, context)
                XCTAssertTrue(rig.server.leftovers.isEmpty, context)
            }
        }}
    }

    @MainActor func testT2FileEditedWhileTheQuestionIsOpenIsKept() async throws {
        for size in Self.sizes { for move in [false, true] {
            try await scenario(size, move: move) { rig, name, _, _ in
                let context = label(size, move)
                let edited = Data("edited on the PC".utf8)
                await expectRefused(name, context) {
                    try await send(rig, name, size, move: move) { _ in
                        rig.server.write("/" + name, edited)
                        return .replace
                    }
                }
                XCTAssertEqual(rig.server.read("/" + name), edited, context)
                XCTAssertTrue(Files.fm.fileExists(atPath: rig.source(name).path), context)
                XCTAssertTrue(rig.server.leftovers.isEmpty, context)
            }
        }}
    }

    @MainActor func testT3FileEditedDuringTheUploadIsKept() async throws {
        for size in Self.sizes { for move in [false, true] {
            try await scenario(size, move: move) { rig, name, _, _ in
                let context = label(size, move)
                let edited = Data("edited during the upload".utf8)
                let server = rig.server
                server.beforeFinal = { server.write("/" + name, edited) }
                await expectRefused(name, context) {
                    try await send(rig, name, size, move: move) { _ in .replace }
                }
                XCTAssertEqual(server.read("/" + name), edited, context)
                XCTAssertTrue(Files.fm.fileExists(atPath: rig.source(name).path), context)
                XCTAssertTrue(server.leftovers.isEmpty, context)
            }
        }}
    }

    @MainActor func testT4DeletedOrRecreatedFileIsNotReplacedOrCreated() async throws {
        for size in Self.sizes { for move in [false, true] {
            // Deleted while the question was open: nothing is created at the name.
            try await scenario(size, move: move) { rig, name, _, _ in
                let context = label(size, move) + ", deleted"
                await expectRefused(name, context) {
                    try await send(rig, name, size, move: move) { _ in
                        rig.server.delete("/" + name)
                        return .replace
                    }
                }
                XCTAssertNil(rig.server.read("/" + name), context)
                XCTAssertTrue(Files.fm.fileExists(atPath: rig.source(name).path), context)
            }
            // Deleted and made again with another size: a different file, so it is kept.
            try await scenario(size, move: move) { rig, name, _, _ in
                let context = label(size, move) + ", recreated"
                let other = Data(repeating: 0x33, count: 333)
                await expectRefused(name, context) {
                    try await send(rig, name, size, move: move) { _ in
                        rig.server.delete("/" + name)
                        rig.server.write("/" + name, other)
                        return .replace
                    }
                }
                XCTAssertEqual(rig.server.read("/" + name), other, context)
                XCTAssertTrue(Files.fm.fileExists(atPath: rig.source(name).path), context)
            }
        }}
    }

    @MainActor func testT5KeepBothAndT6SkipLeaveTheFileOnThePCAlone() async throws {
        for size in Self.sizes { for move in [false, true] {
            try await scenario(size, move: move) { rig, name, old, new in
                let context = label(size, move) + ", Keep both"
                let done = try await send(rig, name, size, move: move) { _ in .keepBoth }
                XCTAssertTrue(done, context)
                XCTAssertEqual(rig.server.read("/" + name), old, context)
                let copy = "/" + Files.uniqueName(name) { $0 == name }
                XCTAssertEqual(rig.server.read(copy), new, context)
                XCTAssertEqual(rig.server.pinnedMoves + rig.server.pinnedInits, 0, context)
            }
            try await scenario(size, move: move) { rig, name, old, _ in
                let context = label(size, move) + ", Skip"
                let done = try await send(rig, name, size, move: move) { _ in .skip }
                XCTAssertFalse(done, context)
                XCTAssertEqual(rig.server.read("/" + name), old, context)
                XCTAssertTrue(Files.fm.fileExists(atPath: rig.source(name).path), context)
                XCTAssertEqual(rig.server.uploadRequests, 0, context)
            }
        }}
    }

    // MARK: T7 and T8, a lost reply and Cancel

    @MainActor func testT7LostReplyKeepsTheSourceWhetherOrNotThePCPublished() async throws {
        for size in [1_024, 8_388_608] { for move in [false, true] {
            for drop in [ReplaceCompanion.Drop.afterApplying, .beforeApplying] {
                try await scenario(size, move: move) { rig, name, old, new in
                    let context = label(size, move) + ", reply lost \(drop == .afterApplying ? "after" : "before") publishing"
                    rig.server.dropFinal = drop
                    do {
                        _ = try await send(rig, name, size, move: move) { _ in .replace }
                        XCTFail("\(context): a lost reply was reported as done")
                    } catch is TransferUncertain {
                    } catch {
                        XCTFail("\(context): \(error)")
                    }
                    XCTAssertEqual(rig.server.read("/" + name), drop == .afterApplying ? new : old, context)
                    XCTAssertTrue(Files.fm.fileExists(atPath: rig.source(name).path), context)
                }
            }
        }}
    }

    @MainActor func testT7cLostReplyWithACancelAtTheSameMomentIsStillUncertain() async throws {
        for size in [1_024, 8_388_608] { for move in [false, true] {
            try await scenario(size, move: move) { rig, name, _, new in
                let context = label(size, move)
                let meter = TransferMeter()
                rig.server.beforeFinal = { meter.cancel() }
                rig.server.dropFinal = .afterApplying
                do {
                    _ = try await send(rig, name, size, move: move, meter: meter) { _ in .replace }
                    XCTFail("\(context): a lost reply was reported as done")
                } catch is TransferUncertain {
                } catch {
                    XCTFail("\(context): reported \(error) instead of an unknown result")
                }
                XCTAssertEqual(rig.server.read("/" + name), new, context)
                XCTAssertTrue(Files.fm.fileExists(atPath: rig.source(name).path), context)
            }
        }}
    }

    @MainActor func testT8CancelBeforeTheFinalStepSendsNoMoveOrCommit() async throws {
        for size in [1_024, 8_388_608] { for move in [false, true] {
            try await scenario(size, move: move) { rig, name, old, _ in
                let context = label(size, move)
                let meter = TransferMeter()
                rig.server.onPut = { meter.cancel() }
                do {
                    _ = try await send(rig, name, size, move: move, meter: meter) { _ in .replace }
                    XCTFail("\(context): finished after Cancel")
                } catch is TransferUncertain {
                    XCTFail("\(context): a cancel before the final step is not an unknown result")
                } catch {
                }
                XCTAssertEqual(rig.server.finalRequests, 0, context)
                XCTAssertEqual(rig.server.read("/" + name), old, context)
                XCTAssertTrue(Files.fm.fileExists(atPath: rig.source(name).path), context)
                XCTAssertTrue(rig.server.leftovers.isEmpty, context)
            }
        }}
    }

    // MARK: T9, Replace all through the real batch

    @MainActor
    private func waitForPrompt(_ center: TransferCenter, after previous: UUID? = nil) async throws -> TransferCenter.Prompt {
        for _ in 0..<1_500 {
            if let prompt = center.prompt, prompt.id != previous { return prompt }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw ExplorerError("No question was asked.")
    }

    /// Three files on the PC (a.txt, b.bin over 2 MiB, c.txt) and newer local copies of all three.
    @MainActor
    private func batch(move: Bool, present: [String] = ["a.txt", "b.bin", "c.txt"],
                       _ body: @MainActor (Rig, TransferCenter, Seen, XCTestExpectation) async throws -> Void) async throws {
        let rig = try await makeRig()
        defer { rig.close() }
        let sizes = ["a.txt": 1_024, "b.bin": 3_145_728, "c.txt": 2_048]
        for name in present { rig.server.write("/" + name, Data("old \(name)".utf8)) }
        for (name, size) in sizes { try Self.payload(size).write(to: rig.source(name)) }
        let items = ["a.txt", "b.bin", "c.txt"].map { Self.entry($0, sizes[$0]!) }
        let center = TransferCenter()
        let seen = Seen()
        let finished = expectation(description: "batch finished")
        center.start(items, from: .local(rig.local), to: .webdav(rig.session, "/"), move: move) { report in
            seen.report = report
            finished.fulfill()
        }
        try await body(rig, center, seen, finished)
    }

    @MainActor func testT9aReplaceAllReplacesTheApprovedFilesWithoutAskingAgain() async throws {
        for move in [false, true] {
            try await batch(move: move) { rig, center, seen, finished in
                let first = try await waitForPrompt(center)
                XCTAssertEqual(first.name, "a.txt")
                XCTAssertTrue(first.canReplace)
                XCTAssertTrue(first.more)
                center.choose(.replace, forAll: true)
                await fulfillment(of: [finished], timeout: 60)
                XCTAssertEqual(seen.report?.done, 3)
                XCTAssertNil(seen.report?.failure)
                XCTAssertEqual(rig.server.read("/b.bin"), Self.payload(3_145_728))
                XCTAssertEqual(rig.server.pinnedMoves, 2)
                XCTAssertEqual(rig.server.pinnedInits, 1)
            }
        }
    }

    @MainActor func testT9bFileEditedAfterReplaceAllStopsTheBatchSafely() async throws {
        for move in [false, true] {
            try await batch(move: move) { rig, center, seen, finished in
                _ = try await waitForPrompt(center)
                center.choose(.replace, forAll: true)
                rig.server.write("/b.bin", Data("edited after Replace all".utf8))
                await fulfillment(of: [finished], timeout: 60)
                XCTAssertEqual(seen.report?.done, 1)
                XCTAssertTrue(seen.report?.failure?.contains("b.bin") == true)
                XCTAssertEqual(rig.server.read("/b.bin"), Data("edited after Replace all".utf8))
                XCTAssertEqual(rig.server.read("/c.txt"), Data("old c.txt".utf8))
                XCTAssertTrue(Files.fm.fileExists(atPath: rig.source("b.bin").path))
            }
        }
    }

    @MainActor func testT9cFileDeletedAfterReplaceAllIsNotCreatedEvenWithNoConflictListed() async throws {
        for move in [false, true] {
            try await batch(move: move) { rig, center, seen, finished in
                _ = try await waitForPrompt(center)
                center.choose(.replace, forAll: true)
                rig.server.delete("/c.txt")
                await fulfillment(of: [finished], timeout: 60)
                XCTAssertEqual(seen.report?.done, 2)
                XCTAssertTrue(seen.report?.failure?.contains("c.txt") == true)
                XCTAssertNil(rig.server.read("/c.txt"))
                XCTAssertTrue(Files.fm.fileExists(atPath: rig.source("c.txt").path))
            }
        }
    }

    @MainActor func testT9dANewArrivalIsAskedAboutAgain() async throws {
        for move in [false, true] {
            try await batch(move: move, present: ["a.txt", "b.bin"]) { rig, center, seen, finished in
                let first = try await waitForPrompt(center)
                center.choose(.replace, forAll: true)
                rig.server.write("/c.txt", Data("arrived after Replace all".utf8))
                let second = try await waitForPrompt(center, after: first.id)
                XCTAssertEqual(second.name, "c.txt")
                XCTAssertTrue(second.canReplace)
                center.choose(.skip, forAll: false)
                await fulfillment(of: [finished], timeout: 60)
                XCTAssertEqual(seen.report?.done, 2)
                XCTAssertEqual(seen.report?.skipped, 1)
                XCTAssertEqual(rig.server.read("/c.txt"), Data("arrived after Replace all".utf8))
            }
        }
    }

    @MainActor func testT9eTwoItemsWithOneFinalNameAreNotApprovedTogether() async throws {
        let rig = try await makeRig()
        defer { rig.close() }
        let one = rig.local.appendingPathComponent("One"), two = rig.local.appendingPathComponent("Two")
        for url in [one, two] { try Files.fm.createDirectory(at: url, withIntermediateDirectories: false) }
        try Data("from One".utf8).write(to: one.appendingPathComponent("dup.txt"))
        try Data("from Two".utf8).write(to: two.appendingPathComponent("dup.txt"))
        rig.server.write("/dup.txt", Data("old".utf8))
        let items = [Entry(id: "One/dup.txt", name: "dup.txt", isFolder: false, bytes: 8, date: nil),
                     Entry(id: "Two/dup.txt", name: "dup.txt", isFolder: false, bytes: 8, date: nil)]
        let homes: [String: Location] = ["One/dup.txt": .local(one), "Two/dup.txt": .local(two)]
        let center = TransferCenter()
        let seen = Seen()
        let finished = expectation(description: "batch finished")
        center.start(items, from: .local(rig.local), homes: homes, to: .webdav(rig.session, "/"), move: false) { report in
            seen.report = report
            finished.fulfill()
        }
        let first = try await waitForPrompt(center)
        center.choose(.replace, forAll: true)
        let second = try await waitForPrompt(center, after: first.id)
        XCTAssertEqual(second.name, "dup.txt")
        center.choose(.keepBoth, forAll: false)
        await fulfillment(of: [finished], timeout: 60)
        XCTAssertEqual(seen.report?.done, 2)
        XCTAssertEqual(rig.server.read("/dup.txt"), Data("from One".utf8))
        XCTAssertEqual(rig.server.read("/dup 2.txt"), Data("from Two".utf8))
    }

    @MainActor func testT9fOlderPCOffersNoReplaceAllAndKeepBothAllStillWorks() async throws {
        let rig = try await makeRig(.build72)
        defer { rig.close() }
        for name in ["a.txt", "c.txt"] {
            rig.server.write("/" + name, Data("old".utf8))
            try Data("new".utf8).write(to: rig.source(name))
        }
        let center = TransferCenter()
        let seen = Seen()
        let finished = expectation(description: "batch finished")
        center.start([Self.entry("a.txt", 3), Self.entry("c.txt", 3)], from: .local(rig.local),
                     to: .webdav(rig.session, "/"), move: false) { report in
            seen.report = report
            finished.fulfill()
        }
        let first = try await waitForPrompt(center)
        XCTAssertFalse(first.canReplace)
        XCTAssertTrue(first.note?.contains("needs an update") == true)
        center.choose(.keepBoth, forAll: true)
        await fulfillment(of: [finished], timeout: 60)
        XCTAssertEqual(seen.report?.done, 2)
        XCTAssertEqual(rig.server.read("/a.txt"), Data("old".utf8))
        XCTAssertEqual(rig.server.read("/a 2.txt"), Data("new".utf8))
        XCTAssertEqual(rig.server.read("/c 2.txt"), Data("new".utf8))
    }

    // MARK: C, which PCs get the check

    @MainActor func testC1C2OlderCompanionsKeepKeepBothSkipStopAndSayWhyReplaceIsOff() async throws {
        for mode in [ReplaceCompanion.Mode.build72, .build71] { for size in [1_024, 3_145_728] {
            try await scenario(size, move: false, mode: mode) { rig, name, old, new in
                let context = "\(mode) \(size) bytes"
                XCTAssertTrue(rig.session.capabilities.isCompanion, context)
                XCTAssertFalse(rig.session.capabilities.supportsDestRevision, context)
                let seen = Seen()
                let kept = try await send(rig, name, size, move: false) { question in
                    seen.questions.append(question)
                    return .keepBoth
                }
                XCTAssertTrue(kept, context)
                XCTAssertTrue(seen.questions.first?.replaceUnavailable?.contains("needs an update") == true, context)
                XCTAssertEqual(rig.server.read("/" + name), old, context)
                XCTAssertEqual(rig.server.read("/" + Files.uniqueName(name) { $0 == name }), new, context)
                // A Replace that isn't offered can't be chosen another way.
                do {
                    _ = try await send(rig, name, size, move: false) { _ in .replace }
                    XCTFail("\(context): replaced without a check")
                } catch {}
                XCTAssertEqual(rig.server.read("/" + name), old, context)
                let skipped = try await send(rig, name, size, move: false) { _ in .skip }
                XCTAssertFalse(skipped, context)
                do {
                    _ = try await send(rig, name, size, move: false) { _ in .stop }
                    XCTFail("\(context): Stop didn't stop")
                } catch is TransferStopped {}
                XCTAssertEqual(rig.server.pinnedMoves + rig.server.pinnedInits, 0, context)
            }
        }}
    }

    @MainActor func testC3ThirdPartyWebDAVKeepsItsOwnReplace() async throws {
        for size in [1_024, 3_145_728] {
            try await scenario(size, move: false, mode: .thirdParty) { rig, name, old, new in
                XCTAssertFalse(rig.session.capabilities.isCompanion)
                let seen = Seen(), left = ReplacedNames()
                var hooks = TransferHooks()
                // Build 84: this server names no date, so the old file stays. Without a listener the app's own message says it, and that
                // lies over the main screen while the next tests run.
                hooks.replaced = { left.add($0, $1) }
                hooks.resolve = { asked in seen.names.append(asked); return .replace }
                hooks.resolveClash = { question in seen.questions.append(question); return .stop }
                let done = try await Transfer.run(Self.entry(name, size), from: .local(rig.local),
                                                  to: .webdav(rig.session, "/"), move: false, hooks: hooks)
                XCTAssertTrue(done)
                XCTAssertEqual(seen.names, [name])
                XCTAssertTrue(seen.questions.isEmpty)
                XCTAssertEqual(rig.server.read("/" + name), new)
                XCTAssertEqual(rig.server.pinnedMoves + rig.server.pinnedInits, 0)
                XCTAssertEqual(left.all.map { $0.name }, [name])
                let end = try XCTUnwrap(left.all.first?.end)
                XCTAssertEqual(end.oldStays, .untold)
                XCTAssertEqual(rig.server.read("/" + (try XCTUnwrap(end.old))), old)
            }
        }
    }

    @MainActor func testC4CapabilitiesComeFromTheRealOptionsExchange() async throws {
        let current = try await makeRig(.current)
        defer { current.close() }
        XCTAssertTrue(current.session.capabilities.supportsDestRevision, "found among spaces, case and an unknown name")
        XCTAssertTrue(current.session.capabilities.supportsChunkedUpload)
        let old = try await makeRig(.build72)
        defer { old.close() }
        XCTAssertFalse(old.session.capabilities.supportsDestRevision)
        XCTAssertTrue(old.session.capabilities.supportsChunkedUpload)
        let other = try await makeRig(.thirdParty)
        defer { other.close() }
        XCTAssertFalse(other.session.capabilities.supportsDestRevision)
    }

    @MainActor func testC5MalformedRevisionsTurnReplaceOffAndAreNeverSent() async throws {
        try await scenario(1_024, move: false) { rig, name, old, _ in
            rig.server.headRevision = "not-a-revision"
            let seen = Seen()
            let done = try await send(rig, name, 1_024, move: false) { question in
                seen.questions.append(question)
                return .skip
            }
            XCTAssertFalse(done)
            XCTAssertTrue(seen.questions.first?.replaceUnavailable?.contains("couldn’t check") == true)
            XCTAssertEqual(rig.server.read("/" + name), old)
            let file = rig.source(name)
            for bad in ["", "abc", String(repeating: "g", count: 64), String(repeating: "a", count: 63)] {
                do {
                    try await rig.session.uploadFile(at: file, toPath: "/" + name, replacing: true, expectedRevision: bad)
                    XCTFail("accepted the revision \(bad)")
                } catch {}
            }
            let good = try XCTUnwrap(rig.server.revision("/" + name))
            do {
                try await rig.session.uploadFile(at: file, toPath: "/" + name, replacing: false, expectedRevision: good)
                XCTFail("a revision without Replace was sent")
            } catch {}
            XCTAssertEqual(rig.server.uploadRequests, 0)
        }
        // An older PC never gets a revision it can't check.
        try await scenario(1_024, move: false, mode: .build72) { rig, name, _, _ in
            let good = String(repeating: "a", count: 64)
            do {
                try await rig.session.uploadFile(at: rig.source(name), toPath: "/" + name, replacing: true, expectedRevision: good)
                XCTFail("sent a revision to a PC that can't check it")
            } catch {}
            XCTAssertEqual(rig.server.uploadRequests, 0)
        }
    }

    func testCapabilityAndRevisionParsers() {
        XCTAssertEqual(WebDAVSession.companionFeatures(" Chunked-Upload,, dest-revision ,future-thing,"),
                       ["chunked-upload", "dest-revision", "future-thing"])
        XCTAssertTrue(WebDAVSession.companionFeatures(nil).isEmpty)
        XCTAssertTrue(WebDAVSession.companionFeatures("").isEmpty)
        XCTAssertFalse(WebDAVSession.companionFeatures("dest-revisions, no-dest-revision, dest revision").contains("dest-revision"))
        XCTAssertTrue(WebDAVSession.isRevision(String(repeating: "a", count: 64)))
        XCTAssertTrue(WebDAVSession.isRevision(String(repeating: "F", count: 64)))
        for bad in ["", "abc", String(repeating: "a", count: 63), String(repeating: "a", count: 65),
                    String(repeating: "g", count: 64), " " + String(repeating: "a", count: 63),
                    String(repeating: "a", count: 62) + "é"] {
            XCTAssertFalse(WebDAVSession.isRevision(bad), bad)
        }
    }

    // MARK: R, refusals and probes

    @MainActor func testR1ANameThatIsReallyGoneIsCreatedOnlyAndALateArrivalIsKept() async throws {
        for size in [1_024, 3_145_728] {
            let rig = try await makeRig()
            defer { rig.close() }
            let name = "late-\(size).bin"
            try Self.payload(size).write(to: rig.source(name))
            rig.server.ghostNames = [name]
            let late = Data("arrived during the upload".utf8)
            let server = rig.server
            server.beforeFinal = { server.write("/" + name, late) }
            do {
                _ = try await send(rig, name, size, move: true) { _ in
                    XCTFail("asked about a name that isn't there")
                    return .stop
                }
                XCTFail("\(size): wrote over a file that arrived during the upload")
            } catch is ReplaceRefused {
                XCTFail("\(size): a create-only upload isn't a refused Replace")
            } catch {}
            XCTAssertEqual(server.read("/" + name), late)
            XCTAssertTrue(Files.fm.fileExists(atPath: rig.source(name).path))
            XCTAssertEqual(server.pinnedMoves + server.pinnedInits, 0)
        }
    }

    @MainActor func testR2AFailedCheckTurnsReplaceOff() async throws {
        try await scenario(1_024, move: false) { rig, name, old, _ in
            rig.server.headStatus = 500
            let seen = Seen()
            let done = try await send(rig, name, 1_024, move: false) { question in
                seen.questions.append(question)
                return .skip
            }
            XCTAssertFalse(done)
            XCTAssertTrue(seen.questions.first?.replaceUnavailable?.contains("couldn’t check") == true)
            XCTAssertEqual(rig.server.read("/" + name), old)
        }
    }

    func testR3R4RefusalsAreReadFromTheHeaderNotTheText() {
        func response(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "http://127.0.0.1/a.txt")!, statusCode: status, httpVersion: "HTTP/1.1",
                            headerFields: headers)!
        }
        let changed = ["X-NX-Refusal": "Destination-Changed"]
        XCTAssertEqual(WebDAVSession.httpError(for: response(412, changed)) as? ReplaceRefused, ReplaceRefused(name: nil))
        XCTAssertEqual(WebDAVSession.httpError(for: response(409, changed)) as? ReplaceRefused, ReplaceRefused(name: nil))
        XCTAssertNil(WebDAVSession.httpError(for: response(500, changed)) as? ReplaceRefused)
        let root = WebDAVSession.httpError(for: response(409, ["X-NX-Refusal": "root-changed"]))
        XCTAssertNil(root as? ReplaceRefused)
        XCTAssertTrue(root.localizedDescription.contains("Shared folder changed"))
        let plain = WebDAVSession.httpError(for: response(409), data: Data("destination-changed".utf8))
        XCTAssertNil(plain as? ReplaceRefused, "the body text is never read as a refusal")
        let open = WebDAVSession.httpError(for: response(409, ["X-NX-Refusal": "in-use"]), data: Data("A program on the PC has it open.".utf8))
        XCTAssertFalse(open is NameTakenOnServer)
        XCTAssertEqual(open.localizedDescription, "A program on the PC has it open.")
        // What the PC says about an old file that keeps its place is shown as it is.
        let kept = WebDAVSession.httpError(for: response(403), data: Data("A program on the PC has the old file open.".utf8))
        XCTAssertEqual(kept.localizedDescription, "A program on the PC has the old file open.")
        let taken = WebDAVSession.httpError(for: response(412))
        XCTAssertNil(taken as? ReplaceRefused)
        XCTAssertEqual(taken.localizedDescription, "That name already exists on the server.")
        XCTAssertEqual(ReplaceRefused(name: "a.txt").localizedDescription,
                       "“a.txt” changed on the PC after you chose Replace. Nothing was replaced.")
    }

    // MARK: NX073-03, corrections

    /// Starts a batch through TransferCenter and records every question it shows.
    @MainActor
    private func start(_ center: TransferCenter, _ items: [Entry], from origin: Location, homes: [String: Location] = [:],
                       to destination: Location, move: Bool, seen: Seen, asked: Recorder,
                       finished: XCTestExpectation) -> AnyCancellable {
        let watch = center.$prompt.sink { prompt in if let prompt { asked.add(prompt.name) } }
        center.start(items, from: origin, homes: homes, to: destination, move: move) { report in
            seen.report = report
            finished.fulfill()
        }
        return watch
    }

    private static func folder(_ name: String) -> Entry {
        Entry(id: name, name: name, isFolder: true, bytes: nil, date: nil)
    }

    @MainActor func testN1aReplaceAllNeverAnswersAMoveWithinThePC() async throws {
        let rig = try await makeRig()
        defer { rig.close() }
        rig.server.makeFolder("/src")
        for name in ["a.txt", "b.txt"] {
            rig.server.write("/src/" + name, Data("new \(name)".utf8))
            rig.server.write("/" + name, Data("old \(name)".utf8))
        }
        let center = TransferCenter()
        let seen = Seen(), asked = Recorder()
        let finished = expectation(description: "batch finished")
        let watch = start(center, [Self.entry("a.txt", 9), Self.entry("b.txt", 9)], from: .webdav(rig.session, "/src"),
                          to: .webdav(rig.session, "/"), move: true, seen: seen, asked: asked, finished: finished)
        defer { watch.cancel() }
        let first = try await waitForPrompt(center)
        XCTAssertEqual(first.name, "a.txt")
        XCTAssertTrue(first.canReplace)
        XCTAssertFalse(first.canReplaceAll, "a move within the PC offers Replace, not Replace all")
        // As if Replace all had been pressed on this question: it still covers this item only.
        center.choose(.replace, forAll: true)
        let second = try await waitForPrompt(center, after: first.id)
        XCTAssertEqual(second.name, "b.txt")
        XCTAssertFalse(second.canReplaceAll)
        center.choose(.skip, forAll: false)
        await fulfillment(of: [finished], timeout: 60)
        XCTAssertEqual(seen.report?.done, 1)
        XCTAssertEqual(seen.report?.skipped, 1)
        XCTAssertNil(seen.report?.failure)
        XCTAssertEqual(rig.server.read("/a.txt"), Data("new a.txt".utf8))
        XCTAssertEqual(rig.server.read("/b.txt"), Data("old b.txt".utf8))
        XCTAssertEqual(rig.server.read("/src/b.txt"), Data("new b.txt".utf8))
        XCTAssertTrue(rig.server.leftovers.isEmpty, "\(rig.server.leftovers)")
        XCTAssertFalse(rig.server.renamesAndDeletes.contains {
            $0.path.hasSuffix("/b.txt") || $0.headers["destination"]?.hasSuffix("/b.txt") == true
        }, "b.txt was renamed or deleted without its own Replace")
        XCTAssertEqual(asked.names, ["a.txt", "b.txt"])
    }

    /// Build 83 (second review): a move within the PC replaces only the file that was there when it was asked, in one step
    /// on the PC. A PC that can't compare it keeps its backup renames.
    @MainActor func testN1cAMoveWithinThePCNeverReplacesAFileThatChangedMeanwhile() async throws {
        for mode in [ReplaceCompanion.Mode.current, .build72] {
            let rig = try await makeRig(mode)
            defer { rig.close() }
            rig.server.makeFolder("/src")
            rig.server.write("/src/a.txt", Data("moved".utf8))
            rig.server.write("/a.txt", Data("seen".utf8))
            let left = ReplacedNames()
            func move(_ asked: @escaping @MainActor () -> Void) async throws -> Bool {
                var hooks = TransferHooks()
                hooks.replaced = { left.add($0, $1) }                               // as in C3: no message over the main screen
                hooks.resolve = { _ in asked(); return .replace }
                return try await Transfer.run(Self.entry("a.txt", 5), from: .webdav(rig.session, "/src"),
                                              to: .webdav(rig.session, "/"), move: true, hooks: hooks)
            }
            if mode == .current {
                await expectRefused("a.txt", "Move within the PC") {
                    try await move { rig.server.write("/a.txt", Data("newer, never seen".utf8)) }
                }
                XCTAssertEqual(rig.server.read("/a.txt"), Data("newer, never seen".utf8))
                XCTAssertEqual(rig.server.read("/src/a.txt"), Data("moved".utf8))
                // Third review: another file lies in the place of the one to move when the answer comes.
                do {
                    _ = try await move { rig.server.write("/src/a.txt", Data("other".utf8)) }
                    XCTFail("the other file was moved")
                } catch {
                    XCTAssertEqual(error.localizedDescription, "The file changed on the PC before it was moved. Nothing was moved.")
                }
                XCTAssertEqual(rig.server.read("/a.txt"), Data("newer, never seen".utf8))
                XCTAssertEqual(rig.server.read("/src/a.txt"), Data("other".utf8))
                rig.server.write("/src/a.txt", Data("moved".utf8))
            }
            let before = rig.server.renamesAndDeletes.count
            let done = try await move {}
            XCTAssertTrue(done)
            XCTAssertEqual(rig.server.read("/a.txt"), Data("moved".utf8))
            XCTAssertNil(rig.server.read("/src/a.txt"))
            XCTAssertTrue(rig.server.leftovers.isEmpty, "\(rig.server.leftovers)")
            let steps = rig.server.renamesAndDeletes.count - before
            XCTAssertEqual(steps == 1, mode == .current, "\(steps) steps")
            // This made-up PC names no date, so with the renames the old file stays, and the move tells it.
            XCTAssertEqual(left.all.map { $0.end.oldStays }, mode == .current ? [] : [.untold])
            for end in left.all.map({ $0.end }) { XCTAssertEqual(rig.server.read("/" + (try XCTUnwrap(end.old))), Data("seen".utf8)) }
        }
    }

    @MainActor func testN1bMixedBatchAsksEachFolderEvenAfterReplaceAll() async throws {
        let rig = try await makeRig()
        defer { rig.close() }
        for name in ["Docs", "Pics"] {
            rig.server.makeFolder("/" + name)
            rig.server.write("/\(name)/keep.txt", Data("on the PC".utf8))
            let local = rig.local.appendingPathComponent(name)
            try Files.fm.createDirectory(at: local, withIntermediateDirectories: false)
            try Data("from the phone".utf8).write(to: local.appendingPathComponent("new.txt"))
        }
        rig.server.write("/a.txt", Data("old a.txt".utf8))
        try Data("new a.txt".utf8).write(to: rig.source("a.txt"))
        let center = TransferCenter()
        let seen = Seen(), asked = Recorder()
        let finished = expectation(description: "batch finished")
        let watch = start(center, [Self.folder("Docs"), Self.entry("a.txt", 9), Self.folder("Pics")],
                          from: .local(rig.local), to: .webdav(rig.session, "/"), move: false,
                          seen: seen, asked: asked, finished: finished)
        defer { watch.cancel() }

        // A folder first: Replace all isn't offered, and pressing it anyway replaces only this folder.
        let docs = try await waitForPrompt(center)
        XCTAssertEqual(docs.name, "Docs")
        XCTAssertTrue(docs.canReplace)
        XCTAssertFalse(docs.canReplaceAll)
        center.choose(.replace, forAll: true)

        // The file after it is still asked, with Replace all offered.
        let file = try await waitForPrompt(center, after: docs.id)
        XCTAssertEqual(file.name, "a.txt")
        XCTAssertTrue(file.canReplaceAll)
        center.choose(.replace, forAll: true)

        // A folder that comes after Replace all on a file is asked too.
        let pics = try await waitForPrompt(center, after: file.id)
        XCTAssertEqual(pics.name, "Pics")
        XCTAssertFalse(pics.canReplaceAll)
        center.choose(.skip, forAll: false)

        await fulfillment(of: [finished], timeout: 60)
        XCTAssertEqual(seen.report?.done, 2)
        XCTAssertEqual(seen.report?.skipped, 1)
        XCTAssertNil(seen.report?.failure)
        XCTAssertEqual(rig.server.read("/Docs/new.txt"), Data("from the phone".utf8))
        XCTAssertEqual(rig.server.read("/a.txt"), Data("new a.txt".utf8))
        XCTAssertEqual(rig.server.read("/Pics/keep.txt"), Data("on the PC".utf8))
        XCTAssertNil(rig.server.read("/Pics/new.txt"))
        XCTAssertTrue(rig.server.hasFolder("/Pics"))
        XCTAssertFalse(rig.server.allPaths.contains { ($0 as NSString).lastPathComponent.hasPrefix(".NX-") },
                       "\(rig.server.allPaths)")
        XCTAssertFalse(rig.server.renamesAndDeletes.contains {
            $0.path.hasPrefix("/Pics") || $0.headers["destination"]?.contains("/Pics") == true
        }, "Pics was renamed or deleted without its own Replace")
        XCTAssertEqual(asked.names, ["Docs", "a.txt", "Pics"])
    }

    @MainActor func testN2CancelDuringTheChecksStartsNoFurtherLookupPromptOrWrite() async throws {
        // Cancel on the file's own check (HEAD 1) and on the first Replace all check (HEAD 2) of 20 files.
        for cancelAt in [1, 2] {
            let rig = try await makeRig()
            defer { rig.close() }
            let names = (1...20).map { String(format: "f%02d.txt", $0) }
            for name in names {
                rig.server.write("/" + name, Data("old \(name)".utf8))
                try Data("new \(name)".utf8).write(to: rig.source(name))
            }
            let center = TransferCenter()
            let seen = Seen(), asked = Recorder(), heads = Recorder()
            rig.server.onHead = { path in
                heads.add(path)
                guard heads.names.count == cancelAt else { return }
                // Cancel before this HEAD is answered, then let the reply go.
                let cancelled = DispatchSemaphore(value: 0)
                Task { @MainActor in center.cancel(); cancelled.signal() }
                _ = cancelled.wait(timeout: .now() + 10)
            }
            let finished = expectation(description: "batch finished")
            let watch = start(center, names.map { Self.entry($0, 12) }, from: .local(rig.local),
                              to: .webdav(rig.session, "/"), move: true, seen: seen, asked: asked, finished: finished)
            await fulfillment(of: [finished], timeout: 60)
            watch.cancel()
            let context = "cancelled on HEAD \(cancelAt)"
            XCTAssertEqual(seen.report?.cancelled, true, context)
            XCTAssertEqual(rig.server.heads, cancelAt, "\(context): \(heads.names)")
            XCTAssertTrue(asked.names.isEmpty, "\(context): asked \(asked.names)")
            XCTAssertEqual(rig.server.uploadRequests, 0, context)
            XCTAssertEqual(rig.server.finalRequests, 0, context)
            for name in names {
                XCTAssertEqual(rig.server.read("/" + name), Data("old \(name)".utf8), context)
                XCTAssertTrue(Files.fm.fileExists(atPath: rig.source(name).path), context)
            }
        }
    }

    @MainActor func testN3aABatchWithoutClashesMakesNoExtraChecks() async throws {
        let rig = try await makeRig()
        defer { rig.close() }
        let names = (1...20).map { String(format: "n%02d.txt", $0) }
        for name in names { try Data("new \(name)".utf8).write(to: rig.source(name)) }
        let listingsBefore = rig.server.listings
        let center = TransferCenter()
        let seen = Seen(), asked = Recorder()
        let finished = expectation(description: "batch finished")
        let watch = start(center, names.map { Self.entry($0, 11) }, from: .local(rig.local),
                          to: .webdav(rig.session, "/"), move: false, seen: seen, asked: asked, finished: finished)
        defer { watch.cancel() }
        await fulfillment(of: [finished], timeout: 60)
        XCTAssertEqual(seen.report?.done, 20)
        XCTAssertTrue(asked.names.isEmpty)
        XCTAssertEqual(rig.server.heads, 0, "no revision check without a clash")
        // Build 75 (NX075-02, F-09): one listing for the whole batch (Build 72 to 74 listed once per item);
        // none for Replace all.
        XCTAssertEqual(rig.server.listings - listingsBefore, 1)
    }

    @MainActor func testN3bRepeatedQuestionsDoNotRepeatTheChecks() async throws {
        let rig = try await makeRig()
        defer { rig.close() }
        let names = (1...6).map { "r\($0).txt" }
        for name in names {
            rig.server.write("/" + name, Data("old \(name)".utf8))
            try Data("new \(name)".utf8).write(to: rig.source(name))
        }
        let listingsBefore = rig.server.listings, headsBefore = rig.server.heads
        let center = TransferCenter()
        let seen = Seen(), asked = Recorder()
        let finished = expectation(description: "batch finished")
        let watch = start(center, names.map { Self.entry($0, 10) }, from: .local(rig.local),
                          to: .webdav(rig.session, "/"), move: false, seen: seen, asked: asked, finished: finished)
        defer { watch.cancel() }
        var previous: UUID?
        for name in names {
            let prompt = try await waitForPrompt(center, after: previous)
            XCTAssertEqual(prompt.name, name)
            previous = prompt.id
            center.choose(.replace, forAll: false)
        }
        await fulfillment(of: [finished], timeout: 60)
        XCTAssertEqual(seen.report?.done, 6)
        for name in names { XCTAssertEqual(rig.server.read("/" + name), Data("new \(name)".utf8)) }
        XCTAssertEqual(rig.server.pinnedMoves, 6)
        // Each clash checks its own file once (6); Replace all checks the other names once in total (5),
        // not again for every question (which was 5 + 4 + 3 + 2 + 1).
        XCTAssertEqual(rig.server.heads - headsBefore, 11)
        // Build 75: one listing for the batch (1) and one for Replace all (1), not one per item or question.
        XCTAssertEqual(rig.server.listings - listingsBefore, 2)
    }

    @MainActor func testN4LostFinalReplyIsUncertainForTransfersButNotForTheEditor() async throws {
        // Build 84: on other WebDAV servers a lost reply is uncertain too, and the source stays.
        do {
            let rig = try await makeRig(.thirdParty)
            defer { rig.close() }
            try Data("new".utf8).write(to: rig.source("x.txt"))
            rig.server.dropFinal = .afterApplying
            do {
                _ = try await send(rig, "x.txt", 3, move: true) { _ in .stop }
                XCTFail("third-party: a lost reply was reported as done")
            } catch is TransferUncertain {
            } catch {
                XCTFail("third-party: \(error)")
            }
            XCTAssertEqual(rig.server.pinnedMoves, 0)
            XCTAssertTrue(Files.fm.fileExists(atPath: rig.source("x.txt").path))
        }
        // An editor save to the PC keeps its own error too.
        do {
            let rig = try await makeRig()
            defer { rig.close() }
            rig.server.write("/doc.txt", Data("old".utf8))
            try Data("saved".utf8).write(to: rig.source("doc.txt"))
            rig.server.dropFinal = .afterApplying
            do {
                try await rig.session.uploadFile(at: rig.source("doc.txt"), toPath: "/doc.txt", replacing: true)
                XCTFail("editor save: a lost reply was reported as done")
            } catch is TransferUncertain {
                XCTFail("editor save: a lost reply is reported as before, not as uncertain")
            } catch {}
            XCTAssertEqual(rig.server.pinnedMoves, 0)
        }
        // A Companion transfer without a clash still reports it as uncertain and keeps the source.
        do {
            let rig = try await makeRig()
            defer { rig.close() }
            try Data("new".utf8).write(to: rig.source("y.txt"))
            rig.server.dropFinal = .afterApplying
            do {
                _ = try await send(rig, "y.txt", 3, move: true) { _ in .stop }
                XCTFail("Companion: a lost reply was reported as done")
            } catch is TransferUncertain {
            } catch {
                XCTFail("Companion: \(error)")
            }
            XCTAssertTrue(Files.fm.fileExists(atPath: rig.source("y.txt").path))
        }
    }
}

// MARK: Build 75 (NX075-02): one listing per batch, refreshed when the PC says a name is taken; Cancel
// stops the request in flight.
extension Build73Tests {
    @MainActor func testB75AStaleBatchListingIsRefreshedAndTheNewNameIsAsked() async throws {
        let rig = try await makeRig()
        defer { rig.close() }
        let names = ["s1.txt", "s2.txt", "s3.txt"]
        for name in names { try Data("new \(name)".utf8).write(to: rig.source(name)) }
        // s3.txt appears on the PC after the batch listed the folder.
        rig.server.onPut = { [server = rig.server] in
            if server.read("/s3.txt") == nil { server.write("/s3.txt", Data("arrived".utf8)) }
        }
        let center = TransferCenter()
        let seen = Seen(), asked = Recorder()
        let finished = expectation(description: "batch finished")
        let watch = start(center, names.map { Self.entry($0, 10) }, from: .local(rig.local),
                          to: .webdav(rig.session, "/"), move: false, seen: seen, asked: asked, finished: finished)
        defer { watch.cancel() }
        let prompt = try await waitForPrompt(center)
        XCTAssertEqual(prompt.name, "s3.txt")
        center.choose(.skip, forAll: false)
        await fulfillment(of: [finished], timeout: 60)
        XCTAssertEqual(seen.report?.done, 2)
        XCTAssertEqual(seen.report?.skipped, 1)
        XCTAssertEqual(rig.server.read("/s3.txt"), Data("arrived".utf8), "the new arrival is never overwritten")
    }

    /// A folder on the PC with something hidden in it from a broken copy gets another name, and then it moves to another folder of the
    /// same PC. The file is found where the folder is now.
    func testB84AHiddenFileIsFoundAfterARenameAndAMoveOnThePC() async throws {
        let rig = try await makeRig(), recovery = OperationRecovery.shared
        defer { rig.close() }
        for path in ["/Photos", "/Photos/Trip", "/Other"] { rig.server.makeFolder(path) }
        func folder(_ name: String) -> Entry { Entry(id: name, name: name, isFolder: true, bytes: nil, date: nil) }
        var path = "/Photos"
        for (name, next) in [("a.txt", "/Photos 2026"), ("b.txt", "/Other/Photos 2026")] {
            let record = OperationRecord(id: UUID(), scope: .webDAV(rig.session, path + "/Trip"), launch: UUID(), created: Date(),
                                         replace: .arriving(name, replacing: nil, hidden: ".NX-put-" + name))
            try recovery.begin(record)
            recovery.release(record.id)
            rig.server.write(path + "/Trip/.NX-put-" + name, Data(name.utf8))
            if name == "a.txt" {
                try await FileActions.perform(.rename(folder("Photos"), "Photos 2026"), at: .webdav(rig.session, "/"))
            } else {
                _ = try await Transfer.run(folder("Photos 2026"), from: .webdav(rig.session, "/"), to: .webdav(rig.session, "/Other"), move: true,
                                           hooks: TransferHooks())
            }
            path = next
            _ = try await Directory.list(.webdav(rig.session, path + "/Trip"))
            XCTAssertEqual(rig.server.leftovers, [])
            XCTAssertEqual(rig.server.allPaths.filter { $0.hasPrefix(path + "/Trip/") }.count, name == "a.txt" ? 1 : 2, "\(rig.server.allPaths)")
        }
        recovery.saw(recovery.unseen())
    }

    /// Build 84: that is not a name that is taken. The copy says so, and neither asks again nor sends the file again.
    @MainActor func testB84AFileThatIsOpenOnThePCIsAskedAboutOnce() async throws {
        let rig = try await makeRig()
        defer { rig.close() }
        for name in ["o1.txt", "o2.txt"] { try Data("new \(name)".utf8).write(to: rig.source(name)) }
        rig.server.write("/o2.txt", Data("old".utf8))
        rig.server.open = ["/o2.txt"]
        let center = TransferCenter()
        let seen = Seen(), asked = Recorder()
        let finished = expectation(description: "batch finished")
        let watch = start(center, ["o1.txt", "o2.txt"].map { Self.entry($0, 10) }, from: .local(rig.local),
                          to: .webdav(rig.session, "/"), move: true, seen: seen, asked: asked, finished: finished)
        defer { watch.cancel() }
        let first = try await waitForPrompt(center)
        center.choose(.replace, forAll: false)
        // A second question would leave the copy waiting for ever.
        let second = Task { @MainActor in
            if (try? await waitForPrompt(center, after: first.id)) != nil { center.choose(.skip, forAll: false) }
        }
        await fulfillment(of: [finished], timeout: 60)
        second.cancel()
        XCTAssertEqual(asked.names, ["o2.txt"])
        XCTAssertEqual(rig.server.uploadRequests, 2, "each file is sent once")
        XCTAssertEqual(seen.report?.done, 1)
        XCTAssertTrue(seen.report?.failure?.contains("A program on the PC has it open.") == true, seen.report?.failure ?? "no failure")
        XCTAssertFalse(seen.report?.uncertain ?? true)
        XCTAssertEqual(rig.server.read("/o2.txt"), Data("old".utf8))
        XCTAssertTrue(Files.fm.fileExists(atPath: rig.source("o2.txt").path))
        XCTAssertTrue(rig.server.leftovers.isEmpty)
    }

    @MainActor func testB75CancelStopsTheRequestInFlightQuickly() async throws {
        let rig = try await makeRig()
        defer { rig.close() }
        let size = 8_388_608
        try Self.payload(size).write(to: rig.source("big.bin"))
        let inFlight = expectation(description: "upload reached the PC")
        inFlight.assertForOverFulfill = false
        // The PC holds its answer to the first upload piece for 5 s.
        rig.server.onPut = { inFlight.fulfill(); Thread.sleep(forTimeInterval: 5) }
        let center = TransferCenter()
        let seen = Seen(), asked = Recorder()
        let finished = expectation(description: "batch finished")
        let watch = start(center, [Self.entry("big.bin", size)], from: .local(rig.local),
                          to: .webdav(rig.session, "/"), move: false, seen: seen, asked: asked, finished: finished)
        defer { watch.cancel() }
        await fulfillment(of: [inFlight], timeout: 30)
        let cancelledAt = Date()
        center.cancel()
        await fulfillment(of: [finished], timeout: 10)
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 1.5)
        XCTAssertTrue(seen.report?.cancelled == true || seen.report?.failure != nil)
        XCTAssertNil(rig.server.read("/big.bin"))
    }
}
