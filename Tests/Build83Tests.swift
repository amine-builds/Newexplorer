import CryptoKit
import Network
import XCTest
@testable import Newexplorer

/// Answers every request on this iPhone with an empty 200, as a Companion or as another WebDAV server. Enough to connect.
private final class QuietServer: @unchecked Sendable {
    private let listener: NWListener
    private let answer: Data

    init(companion: Bool) throws {
        answer = Data(("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n"
            + (companion ? "X-NewExplorer-Companion: 1\r\n" : "") + "\r\n").utf8)
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [answer] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                connection.send(content: answer, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            throw ExplorerError("listener did not start")
        }
        return port
    }

    func stop() { listener.cancel() }
}


/// Made-up Companion on 127.0.0.1 that enforces `X-NX-Root` before doing work (like server.rs) and can
/// restart with the same folder, another folder, another PC, or mid-copy.
private final class RestartingCompanion: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var stamp: String
    private var rootID: String?
    private var peerID: String?
    private var revision: String
    private var optionsHits = 0
    private var fileBody: Data
    private var smallBody: Data
    private var published: [String: Data] = ["/existing.bin": Data("original".utf8)]
    private var staged: [String: Data] = [:]
    private var uploads: [String: (path: String, size: Int, data: Data)] = [:]
    private var nextUpload = 0
    private var rangeHits = 0
    var restartAfterFirstRange = false
    var restartOnFirstUploadChunk = false
    var restartAfterFirstDelete = false
    /// Build 84: it is closed at the first piece of an upload and answers nothing for so long. Then a new run is there, or the same one.
    /// `onlyPieces`: everything else gets an answer at once.
    struct Closing {
        var seconds: TimeInterval
        var stamp: String?
        var rootID: String?
        var onlyPieces = false
    }
    var closeOnFirstUploadChunk: Closing?
    private var closedUntil: TimeInterval = 0
    private var closedForPieces = false
    private var deleteHits = 0
    var delayOptionsSeconds: TimeInterval = 0

    init(stamp: String = "STAMP-1", rootID: String? = String(repeating: "AA", count: 32),
         peerID: String? = String(repeating: "BB", count: 32),
         fileBody: Data = Data(repeating: 0x5A, count: 5 * 1024 * 1024),
         smallBody: Data = Data("hello-small".utf8)) throws {
        self.stamp = stamp
        self.rootID = rootID
        self.peerID = peerID
        self.revision = String(repeating: "11", count: 32)
        self.fileBody = fileBody
        self.smallBody = smallBody
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global())
            self?.readRequest(conn, buffer: Data())
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            throw ExplorerError("listener did not start")
        }
        return port
    }

    func stop() { listener.cancel() }

    var optionsCount: Int { lock.withLock { optionsHits } }
    var rangeCount: Int { lock.withLock { rangeHits } }
    func publishedData(at path: String) -> Data? { lock.withLock { published[path] } }
    var publishedPaths: Set<String> { lock.withLock { Set(published.keys) } }
    func setPublished(_ map: [String: Data]) { lock.withLock { published = map } }

    func restart(newStamp: String, rootID: String?? = nil, peerID: String?? = nil) {
        lock.withLock {
            stamp = newStamp
            if let rootID { self.rootID = rootID }
            if let peerID { self.peerID = peerID }
            revision = String(repeating: "22", count: 32)
            uploads.removeAll()
        }
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, complete, error in
            guard let self else { return }
            var all = buffer
            if let data { all.append(data) }
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else {
                if complete || error != nil { conn.cancel() } else { self.readRequest(conn, buffer: all) }
                return
            }
            let head = String(decoding: all[..<end.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            let parts = lines.first?.split(separator: " ").map(String.init) ?? []
            let method = parts.first ?? ""
            let path = parts.count > 1 ? parts[1] : "/"
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let sep = line.firstIndex(of: ":") {
                    let k = line[..<sep].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
                    headers[k] = v
                }
            }
            let bodyStart = end.upperBound
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            let have = all.count - bodyStart
            if have < contentLength && !complete && error == nil {
                self.readRequest(conn, buffer: all)
                return
            }
            let body = contentLength > 0 && all.count >= bodyStart + contentLength
                ? Data(all[bodyStart..<(bodyStart + contentLength)])
                : Data(all[bodyStart...])
            self.handle(conn, method: method, path: path, headers: headers, body: body)
        }
    }

    private func handle(_ conn: NWConnection, method: String, path: String, headers: [String: String], body: Data) {
        func send(_ status: String, _ extra: [String], _ payload: Data) {
            var text = "HTTP/1.1 \(status)\r\nConnection: close\r\n"
            for h in extra { text += h + "\r\n" }
            if !extra.contains(where: { $0.lowercased().hasPrefix("content-length:") }) {
                text += "Content-Length: \(payload.count)\r\n"
            }
            text += "\r\n"
            var out = Data(text.utf8)
            out.append(payload)
            conn.send(content: out, isComplete: true, completion: .contentProcessed { _ in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in conn.cancel() }
            })
        }

        let isClosed = lock.withLock { () -> Bool in
            let now = ProcessInfo.processInfo.systemUptime
            if method == "PUT", path.hasPrefix("/_nx/v1/upload/"), let close = closeOnFirstUploadChunk {
                closeOnFirstUploadChunk = nil
                closedUntil = now + close.seconds
                closedForPieces = close.onlyPieces
                if let new = close.stamp { stamp = new; uploads.removeAll() }
                if let root = close.rootID { rootID = root }
            }
            return now < closedUntil && (method == "PUT" || !closedForPieces)
        }
        if isClosed { return conn.forceCancel() }

        if method == "OPTIONS" {
            let (s, r, p, delay) = lock.withLock { () -> (String, String?, String?, TimeInterval) in
                optionsHits += 1
                return (stamp, rootID, peerID, delayOptionsSeconds)
            }
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            var hdrs = [
                "DAV: 1, 2",
                "Accept-Ranges: bytes",
                "X-NewExplorer-Companion: 1",
                "X-NewExplorer-Version: 2.0.83",
                "X-NewExplorer-Capabilities: fast-list,range-download,chunked-upload,upload-v2,resumable-switch,dest-revision",
                "X-NX-Root: \(s)"
            ]
            if let r { hdrs.append("X-NX-Root-Id: \(r)") }
            if let p { hdrs.append("X-NX-Peer-Id: \(p)") }
            send("200 OK", hdrs, Data())
            return
        }

        // Enforce X-NX-Root before doing anything (matches Companion/src/server.rs:1085).
        let pinned = headers["x-nx-root"]
        func refuseOldMark() {
            send("409 Conflict", ["X-NX-Refusal: root-changed"], Data("Shared folder changed. Reconnect to the PC.".utf8))
        }
        if let pinned, pinned != lock.withLock({ stamp }) {
            refuseOldMark()
            return
        }

        if method == "GET" && path == "/_nx/v1/caps" {
            let (r, p) = lock.withLock { (rootID, peerID) }
            let pJSON = p.map { "\"\($0)\"" } ?? "null"
            let rJSON = r.map { "\"\($0)\"" } ?? "null"
            let json = #"{"protocol":1,"version":"2.0.83","max_streams":2,"chunk_size":1048576,"peer_id":\#(pJSON),"root_id":\#(rJSON),"features":["fast-list","range-download","chunked-upload","upload-v2","resumable-switch","dest-revision"]}"#
            send("200 OK", ["Content-Type: application/json"], Data(json.utf8))
            return
        }

        if method == "GET" && path.hasPrefix("/_nx/v1/list") {
            let rows: [[String: Any]] = lock.withLock {
                published.keys.sorted().map { key in
                    let name = key.hasPrefix("/") ? String(key.dropFirst()) : key
                    return ["name": name, "is_dir": false, "size": published[key]?.count ?? 0]
                }
            }
            let payload = (try? JSONSerialization.data(withJSONObject: ["entries": rows])) ?? Data(#"{"entries":[]}"#.utf8)
            send("200 OK", ["Content-Type: application/json"], payload)
            return
        }

        if method == "HEAD" {
            let (len, rev) = lock.withLock { () -> (Int, String) in
                let size = path == "/small.txt" ? smallBody.count : fileBody.count
                return (size, revision)
            }
            send("200 OK", ["Content-Length: \(len)", "Accept-Ranges: bytes", "X-NX-Revision: \(rev)"], Data())
            return
        }

        if method == "GET" && path == "/small.txt" {
            let data = lock.withLock { smallBody }
            send("200 OK", ["Content-Type: application/octet-stream"], data)
            return
        }

        if method == "GET" && path == "/big.bin" {
            // Mark and file version in one step, like the real PC (`dispatch_request` takes both from one snapshot).
            // Two pieces are on their way at once: the second one can have passed the check above just before the
            // restart, and got the new run's file version for the old mark (red on the iPhone on 29 December).
            let answer: (Data, String)? = lock.withLock {
                if let pinned, pinned != stamp { return nil }
                rangeHits += 1
                let rev = revision
                if restartAfterFirstRange && rangeHits == 1 {
                    restartAfterFirstRange = false
                    stamp = "STAMP-MID-DL"
                    revision = String(repeating: "33", count: 32)
                }
                return (fileBody, rev)
            }
            guard let (all, replyRev) = answer else {
                refuseOldMark()
                return
            }
            if let range = headers["range"], range.hasPrefix("bytes=") {
                let nums = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
                if nums.count == 2, nums[0] <= nums[1], nums[1] < all.count {
                    let slice = all.subdata(in: nums[0]..<(nums[1] + 1))
                    send("206 Partial Content",
                         ["Content-Range: bytes \(nums[0])-\(nums[1])/\(all.count)", "X-NX-Revision: \(replyRev)"],
                         slice)
                    return
                }
            }
            send("200 OK", ["X-NX-Revision: \(replyRev)"], all)
            return
        }

        if method == "POST" && path == "/_nx/v1/upload/init" {
            let parsed = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let target = parsed["path"] as? String ?? "/upload.bin"
            let size = parsed["size"] as? Int ?? 0
            let id: String = lock.withLock {
                nextUpload += 1
                let uid = "u\(nextUpload)"
                uploads[uid] = (target, size, Data(count: size))
                return uid
            }
            let json = #"{"id":"\#(id)","chunk_size":1048576,"max_streams":2}"#
            send("200 OK", ["Content-Type: application/json"], Data(json.utf8))
            return
        }

        if method == "PUT" && path.hasPrefix("/_nx/v1/upload/") {
            let rest = String(path.dropFirst("/_nx/v1/upload/".count))
            let uid = rest.split(separator: "?").first.map(String.init) ?? ""
            let restarted: Bool = lock.withLock {
                if restartOnFirstUploadChunk {
                    restartOnFirstUploadChunk = false
                    stamp = "STAMP-MID-UL"
                    revision = String(repeating: "44", count: 32)
                    uploads.removeAll()
                }
                // Also for the second piece on its way (see the download above): never 404 for an upload of the old run.
                return pinned.map { $0 != stamp } ?? false
            }
            if restarted {
                refuseOldMark()
                return
            }
            let ok: Bool = lock.withLock {
                guard var entry = uploads[uid] else { return false }
                let offset = URLComponents(string: path)?.queryItems?.first(where: { $0.name == "offset" })?.value.flatMap(Int.init) ?? 0
                if offset + body.count <= entry.data.count {
                    entry.data.replaceSubrange(offset..<(offset + body.count), with: body)
                    uploads[uid] = entry
                    return true
                }
                return false
            }
            send(ok ? "200 OK" : "404 Not Found", [], Data())
            return
        }

        if method == "POST" && path.hasPrefix("/_nx/v1/upload/") && path.hasSuffix("/commit") {
            let trimmed = path.dropFirst("/_nx/v1/upload/".count).dropLast("/commit".count)
            let uid = String(trimmed)
            let size: Int? = lock.withLock {
                guard let entry = uploads.removeValue(forKey: uid) else { return nil }
                published[entry.path] = entry.data
                return entry.size
            }
            if let size {
                send("200 OK", ["Content-Type: application/json"], Data(#"{"ok":true,"size":\#(size)}"#.utf8))
            } else {
                send("404 Not Found", [], Data())
            }
            return
        }

        if method == "DELETE" && path.hasPrefix("/_nx/v1/upload/") {
            let uid = String(path.dropFirst("/_nx/v1/upload/".count))
            lock.withLock { _ = uploads.removeValue(forKey: uid) }
            send("200 OK", [], Data())
            return
        }

        if method == "PUT" {
            lock.withLock { staged[path] = body }
            send("201 Created", [], Data())
            return
        }

        if method == "MOVE" {
            let dest = headers["destination"].flatMap(URL.init(string:))?.path ?? ""
            let ok: Bool = lock.withLock {
                guard let data = staged.removeValue(forKey: path) ?? published.removeValue(forKey: path), !dest.isEmpty else { return false }
                published[dest] = data
                return true
            }
            send(ok ? "201 Created" : "404 Not Found", [], Data())
            return
        }

        if method == "DELETE" {
            lock.withLock {
                _ = staged.removeValue(forKey: path)
                _ = published.removeValue(forKey: path)
                deleteHits += 1
                if restartAfterFirstDelete && deleteHits == 1 {
                    stamp = "STAMP-AFTER-DEL"
                    revision = String(repeating: "55", count: 32)
                }
            }
            send("204 No Content", [], Data())
            return
        }

        send("405 Method Not Allowed", [], Data())
    }
}

/// Build 83: the size of a copy's pieces over Wi-Fi (NX083-01) and the transfer bar (NX083-02). The real copy functions are tested in
/// Build38Tests (upload on a slow link) and Build58Tests (download with a piece that gets no answer).
final class Build83Tests: MadeUpCableTestCase {
    private let kib = 1024
    private let mib = 1024 * 1024

    private func sizes(top: Int = 4 << 20, connections: Int = 4, fixed: Bool = false, key: String? = nil,
                       memory: NXPieceMemory = NXPieceMemory(), now: TimeInterval = 0) -> NXPieceSizes {
        NXPieceSizes(top: top, connections: connections, fixed: fixed, key: key, memory: memory, now: now)
    }

    /// One full piece of the current size, answered after `seconds`. Returns the size of the next piece.
    @discardableResult
    private func answer(_ sizes: NXPieceSizes, _ seconds: TimeInterval) -> Int {
        let cut = sizes.cut(onWiFi: true)
        sizes.answered(cut, bytes: cut.size, seconds: seconds, attempt: 1)
        return sizes.cut(onWiFi: true).size
    }

    // MARK: 1. The rule

    func testFourQuickAnswersInARowGiveTheNextSizeUpToThePlans() {
        let sizes = sizes()
        XCTAssertEqual(sizes.cut(onWiFi: true).size, 128 * kib)
        for next in [256 * kib, 512 * kib, mib, 2 * mib, 4 * mib, 4 * mib] {
            let before = sizes.cut(onWiFi: true).size
            for _ in 0..<3 { XCTAssertEqual(answer(sizes, 0.5), before, "three aren't enough") }
            XCTAssertEqual(answer(sizes, 0.5), next)
        }
    }

    func testAnAnswerThatIsntQuickStartsTheCountAgain() {
        let sizes = sizes()
        for seconds in [0.5, 0.5, 0.5, 1.0] { XCTAssertEqual(answer(sizes, seconds), 128 * kib) }
        for _ in 0..<3 { XCTAssertEqual(answer(sizes, 0.5), 128 * kib, "the 1.0 s broke the row") }
        XCTAssertEqual(answer(sizes, 0.5), 256 * kib)
        XCTAssertEqual(answer(sizes, 0.75), 256 * kib, "0.75 s isn't quick any more")
        XCTAssertEqual(answer(sizes, 2.5), 256 * kib, "2.5 s isn't slow yet")
    }

    func testASlowAnswerGoesStraightTo128KiB() {
        let sizes = sizes()
        for _ in 0..<12 { answer(sizes, 0.5) }
        XCTAssertEqual(sizes.cut(onWiFi: true).size, mib)
        XCTAssertEqual(answer(sizes, 2.6), 128 * kib)
        XCTAssertEqual(answer(sizes, 2.6), 128 * kib, "never less than 128 KiB")
    }

    func testNoAnswerGoesBackTo128KiB() {
        let sizes = sizes()
        for _ in 0..<20 { answer(sizes, 0.5) }
        let cut = sizes.cut(onWiFi: true)
        XCTAssertEqual(cut.size, 4 * mib)
        sizes.noAnswer(cut, attempt: 1)
        XCTAssertEqual(sizes.cut(onWiFi: true).size, 128 * kib)
        XCTAssertTrue(sizes.isTooLarge(cut.size, onWiFi: true), "the large piece isn't sent again as a whole")
        XCTAssertFalse(sizes.isTooLarge(128 * kib, onWiFi: true))
        XCTAssertFalse(sizes.isTooLarge(cut.size, onWiFi: false), "over the cable it is")
    }

    func testOnlyTheFirstTryOfPiecesWithTheCurrentSizeCounts() {
        let sizes = sizes()
        let old = sizes.cut(onWiFi: true)
        for _ in 0..<4 { answer(sizes, 0.5) }
        let now = sizes.cut(onWiFi: true)
        XCTAssertEqual(now.size, 256 * kib)
        for _ in 0..<3 { answer(sizes, 0.5) }
        // Another size.
        sizes.answered(old, bytes: old.size, seconds: 0.1, attempt: 1)
        sizes.answered(old, bytes: old.size, seconds: 9, attempt: 1)
        sizes.noAnswer(old, attempt: 1)
        // A second try.
        sizes.answered(now, bytes: now.size, seconds: 0.1, attempt: 2)
        sizes.answered(now, bytes: now.size, seconds: 9, attempt: 2)
        sizes.noAnswer(now, attempt: 2)
        XCTAssertEqual(sizes.cut(onWiFi: true).size, 256 * kib)
        XCTAssertEqual(answer(sizes, 0.5), 512 * kib, "and the three before still count")
    }

    func testAShortLastPieceNeverGivesALargerSize() {
        let sizes = sizes()
        let cut = sizes.cut(onWiFi: true)
        for _ in 0..<8 { sizes.answered(cut, bytes: cut.size - 1, seconds: 0.1, attempt: 1) }
        XCTAssertEqual(sizes.cut(onWiFi: true).size, 128 * kib)
        for _ in 0..<4 { answer(sizes, 0.5) }
        sizes.answered(sizes.cut(onWiFi: true), bytes: 10, seconds: 2.6, attempt: 1)
        XCTAssertEqual(sizes.cut(onWiFi: true).size, 128 * kib, "but a slow one gives a smaller size")
    }

    // MARK: 2. The start

    func testAFileThatFollowsWithinAMinuteStartsWithTheLastSizeUpTo1MiB() {
        let memory = NXPieceMemory()
        let key = NXPieceMemory.key(peer: "pc-a", link: .wifi, direction: "to_pc")
        let first = sizes(key: key, memory: memory, now: 100)
        XCTAssertEqual(first.cut(onWiFi: true).size, 128 * kib)
        for _ in 0..<8 { answer(first, 0.5) }
        first.finish(now: 200)
        XCTAssertEqual(sizes(key: key, memory: memory, now: 259).cut(onWiFi: true).size, 512 * kib)
        XCTAssertEqual(sizes(key: key, memory: memory, now: 261).cut(onWiFi: true).size, 128 * kib, "more than a minute later")

        let second = sizes(key: key, memory: memory, now: 210)
        for _ in 0..<12 { answer(second, 0.5) }
        XCTAssertEqual(second.cut(onWiFi: true).size, 4 * mib)
        second.finish(now: 300)
        XCTAssertEqual(sizes(key: key, memory: memory, now: 301).cut(onWiFi: true).size, mib, "1 MiB at most")
        XCTAssertEqual(sizes(top: 512 * kib, key: key, memory: memory, now: 301).cut(onWiFi: true).size, 512 * kib,
                       "and never more than the plan's size")
    }

    func testAnotherPCAndTheOtherDirectionHaveTheirOwnSize() {
        let memory = NXPieceMemory()
        let first = sizes(key: NXPieceMemory.key(peer: "pc-a", link: .wifi, direction: "to_pc"), memory: memory)
        for _ in 0..<4 { answer(first, 0.5) }
        first.finish(now: 10)
        func start(_ peer: String?, _ direction: String, _ link: CompanionLink = .wifi) -> Int {
            sizes(key: NXPieceMemory.key(peer: peer, link: link, direction: direction), memory: memory, now: 11).cut(onWiFi: true).size
        }
        XCTAssertEqual(start("pc-a", "to_pc"), 256 * kib)
        XCTAssertEqual(start("pc-a", "to_iphone"), 128 * kib)
        XCTAssertEqual(start("pc-b", "to_pc"), 128 * kib)
        // Build 84: another way to the same PC knows nothing of it.
        XCTAssertEqual(start("pc-a", "to_pc", .usb), 128 * kib)
        XCTAssertEqual(start("pc-a", "to_pc", .away), 128 * kib)
        XCTAssertEqual(start(nil, "to_pc"), 128 * kib)
    }

    // MARK: 3. Fixed sizes

    func testOverTheCableEveryPieceKeepsThePlansSize() {
        let memory = NXPieceMemory()
        let key = NXPieceMemory.key(peer: "pc-a", link: .wifi, direction: "to_pc")
        let cable = sizes(key: key, memory: memory)
        for _ in 0..<3 {
            let cut = cable.cut(onWiFi: false)
            XCTAssertEqual(cut, NXPieceSizes.Cut(size: 4 * mib, follows: false))
            cable.answered(cut, bytes: cut.size, seconds: 9, attempt: 1)
            cable.noAnswer(cut, attempt: 1)
        }
        cable.finish(now: 1)
        XCTAssertNil(memory.size(for: key, now: 2), "the cable says nothing about the Wi-Fi")
        // The cable comes out, and later it is back.
        XCTAssertEqual(cable.cut(onWiFi: true).size, 128 * kib)
        XCTAssertEqual(answer(cable, 0.5), 128 * kib)
        XCTAssertEqual(cable.cut(onWiFi: false).size, 4 * mib)
    }

    func testFixedPieceSizeStaysFixed() {
        let fixed = sizes(top: 2 * mib, fixed: true)
        for seconds in [0.1, 0.1, 0.1, 0.1, 9] { XCTAssertEqual(answer(fixed, seconds), 2 * mib) }
        fixed.noAnswer(fixed.cut(onWiFi: true), attempt: 1)
        XCTAssertEqual(fixed.cut(onWiFi: true).size, 2 * mib)
        XCTAssertFalse(fixed.isTooLarge(2 * mib, onWiFi: true))
    }

    // MARK: 4. The download queue

    func testThePiecesCoverTheFileOnceWithChangingSizesAndAPieceThatGoesBack() {
        let size = Int64(3 * mib + 5)
        let queue = NXPieceQueue(RangeLedger().missing(size: size))
        let written = RangeLedger()
        var total: Int64 = 0
        var steps = [128 * kib, mib, 256 * kib, 512 * kib].makeIterator()
        var wentBack = false
        while let piece = queue.next(steps.next() ?? 128 * kib) {
            if piece.end - piece.start == Int64(mib), !wentBack {
                wentBack = true
                queue.putBack(piece)
                let again = queue.next(128 * kib)
                XCTAssertEqual(again, USBByteRanges.Span(start: piece.start, end: piece.start + Int64(128 * kib)), "its place comes next")
                if let again { queue.putBack(again) }
                continue
            }
            total += piece.end - piece.start
            written.insert(piece.start, length: piece.end - piece.start)
        }
        XCTAssertTrue(wentBack)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(total, size, "no byte twice")
        XCTAssertEqual(written.bytes, size)
        XCTAssertEqual(written.missing(size: size), [])
    }

    func testAfterABreakOnlyTheMissingRangesCome() {
        let written = RangeLedger()
        written.insert(0, length: 100)
        written.insert(300, length: 50)
        written.insert(100, length: 100)
        let queue = NXPieceQueue(written.missing(size: 500))
        var pieces: [USBByteRanges.Span] = []
        while let piece = queue.next(80) { pieces.append(piece) }
        XCTAssertEqual(pieces, [USBByteRanges.Span(start: 200, end: 280), USBByteRanges.Span(start: 280, end: 300),
                                USBByteRanges.Span(start: 350, end: 430), USBByteRanges.Span(start: 430, end: 500)])
        XCTAssertNil(queue.next(80))
    }

    // MARK: 5. The speed

    func testTheSpeedStaysBetweenTwoPieces() throws {
        var rate = TransferRate()
        rate.reset(bytes: 0, now: 0)
        // 524,288 bytes more every 1.2 s, looked at every 0.3 s, for a minute.
        for look in 1...200 {
            let bytes = Int64(look / 4) * 524_288
            rate.observe(bytes: bytes, now: Double(look) * 0.3)
            XCTAssertFalse(rate.stalled, "look \(look)")
            guard look >= 4 else {
                XCTAssertNil(rate.bytesPerSecond, "nothing has come yet")
                continue
            }
            XCTAssertEqual(try XCTUnwrap(rate.bytesPerSecond), 436_907, accuracy: 1, "look \(look)")
        }
        let last = Int64(50) * 524_288
        rate.observe(bytes: last, now: 60 + 4.8)
        XCTAssertFalse(rate.stalled)
        XCTAssertNotNil(rate.bytesPerSecond)
        rate.observe(bytes: last, now: 60 + 5.1)
        XCTAssertTrue(rate.stalled)
        XCTAssertNil(rate.bytesPerSecond)
    }

    // MARK: 6. The words

    @MainActor func testTheBarNamesWhatACopyRunsThrough() {
        func words(_ way: TransferWay?) -> String {
            TransferPhase.of(bytes: 5, reconnecting: false, verifying: false, link: way).text
        }
        XCTAssertEqual(words(TransferWay(CompanionLink.wifi)), "Wi-Fi · Companion")
        XCTAssertEqual(words(TransferWay(CompanionLink.usb)), "USB · Companion")
        XCTAssertEqual(words(.smb), "SMB")
        XCTAssertEqual(words(.sftp), "SFTP")
        XCTAssertEqual(words(.webdav), "WebDAV")
        XCTAssertEqual(words(nil), "Transferring")

        var rate = TransferRate()
        rate.reset(bytes: 0, now: 0)
        rate.observe(bytes: 450_000, now: 1)
        let line = words(.wifi) + " · " + TransferCenter.speedLine(rate: &rate, bytes: 450_000, total: 90_450_000, now: 1)
        XCTAssertEqual(line, "Wi-Fi · Companion · 0.45 MB/s · 3 min 20 s remaining")
    }

    @MainActor func testTheDestinationCountsFirstThenTheSource() async throws {
        let companion = try QuietServer(companion: true), other = try QuietServer(companion: false)
        defer { companion.stop(); other.stop() }
        let pc = try await WebDAVSession.connect(url: "http://127.0.0.1:\(companion.start())", link: .usb, auth: .none)
        let web = try await WebDAVSession.connect(url: "http://127.0.0.1:\(other.start())", link: .usb, auth: .none)
        defer { pc.disconnect(); web.disconnect() }
        let share = Location.share(try Share(host: "nas", share: "work", user: "amin", password: "pw"), "/")
        func way(_ origin: Location, _ destination: Location) -> TransferWay? {
            TransferCenter.way(origin: origin, destination: destination)()
        }
        XCTAssertEqual(way(.appFiles, .webdav(pc, "/")), .usb, "opened as the cable")
        XCTAssertEqual(way(.webdav(pc, "/"), .appFiles), .usb)
        XCTAssertEqual(way(.appFiles, .webdav(web, "/")), .webdav)
        XCTAssertEqual(way(.webdav(pc, "/"), .webdav(web, "/")), .webdav)
        XCTAssertEqual(way(.webdav(web, "/"), .webdav(pc, "/")), .usb)
        XCTAssertEqual(way(.webdav(pc, "/"), share), .smb)
        XCTAssertEqual(way(share, .appFiles), .smb)
        XCTAssertNil(way(.appFiles, .appFiles))
    }

    func testPreparingEndsWhenTheFirstPieceLeaves() {
        let meter = TransferMeter()
        func phase() -> TransferPhase {
            TransferPhase.of(bytes: meter.bytes, sent: meter.byteTimes.first != nil, reconnecting: false, verifying: false, link: .wifi)
        }
        XCTAssertEqual(phase(), .preparing)
        meter.cancellationOnly().sending()
        XCTAssertEqual(meter.bytes, 0, "nothing is confirmed yet")
        XCTAssertEqual(phase(), .transferring(.wifi))
        meter.add(131_072)
        XCTAssertEqual(phase(), .transferring(.wifi))
    }

    // MARK: Build 83, part 2 (3.1): PC restart recovery

    func testSessionRecoversAfterPCRestartWithSameFolderAndSharesOneProbe() async throws {
        let server = try RestartingCompanion()
        let port = try server.start()
        defer { server.stop() }
        let url = "http://127.0.0.1:\(port)"
        let session = try await WebDAVSession.connect(url: url, link: .usb, auth: .none)
        defer { session.disconnect() }
        XCTAssertEqual(session.activeRootStamp, "STAMP-1")
        let sessionNames = try await session.entries("/").map(\.name)
        XCTAssertEqual(sessionNames, ["existing.bin"])

        // PC restarts with the same shared folder (same rootID and peerID, new X-NX-Root stamp).
        server.delayOptionsSeconds = 0.15
        let optionsBefore = server.optionsCount
        server.restart(newStamp: "STAMP-2")

        // Four requests at the same moment share a single identity probe and all succeed.
        try await withThrowingTaskGroup(of: [Entry].self) { group in
            for _ in 0..<4 {
                group.addTask { try await session.entries("/") }
            }
            for try await list in group {
                XCTAssertEqual(list.map(\.name), ["existing.bin"])
            }
        }
        XCTAssertEqual(server.optionsCount - optionsBefore, 1, "concurrent requests must share one probe")
        XCTAssertEqual(session.activeRootStamp, "STAMP-2")
        XCTAssertEqual(CompanionRouteFacts(session, trustedWithToken: false).rootStamp, "STAMP-2")

        // A freshly connected session to the same restarted folder counts as sameServer.
        server.delayOptionsSeconds = 0
        let fresh = try await WebDAVSession.connect(url: url, link: .usb, auth: .none)
        defer { fresh.disconnect() }
        XCTAssertTrue(session.sameServer(as: fresh))

        // After another restart while idle, both small download and small upload go on by themselves.
        server.restart(newStamp: "STAMP-3")
        let tmp = FileManager.default.temporaryDirectory
        let dlOut = tmp.appendingPathComponent("b83-restart-dl-\(UUID().uuidString).txt")
        let ulSrc = tmp.appendingPathComponent("b83-restart-ul-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: dlOut); try? FileManager.default.removeItem(at: ulSrc) }
        try await session.downloadFile(atPath: "/small.txt", to: dlOut, knownSize: 11, mode: .auto)
        XCTAssertEqual(try Data(contentsOf: dlOut), Data("hello-small".utf8))
        XCTAssertEqual(session.activeRootStamp, "STAMP-3")

        server.restart(newStamp: "STAMP-4")
        try Data("after-restart".utf8).write(to: ulSrc)
        try await session.uploadFile(at: ulSrc, toPath: "/fresh.txt", replacing: true)
        XCTAssertEqual(server.publishedData(at: "/fresh.txt"), Data("after-restart".utf8))
        XCTAssertEqual(session.activeRootStamp, "STAMP-4")
    }

    func testSessionRefusesAfterPCRestartWithAnotherFolderOrPCOrNoRootID() async throws {
        // 1. Different shared folder (new rootID): today's message.
        let otherFolder = try RestartingCompanion()
        let port1 = try otherFolder.start()
        defer { otherFolder.stop() }
        let s1 = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port1)", link: .usb, auth: .none)
        defer { s1.disconnect() }
        otherFolder.restart(newStamp: "STAMP-2", rootID: .some(String(repeating: "CC", count: 32)))
        do {
            _ = try await s1.entries("/")
            XCTFail("another shared folder must be refused")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Shared folder changed. Reconnect to the PC.")
        }
        XCTAssertEqual(s1.activeRootStamp, "STAMP-1")
        let s1Other = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port1)", link: .usb, auth: .none)
        defer { s1Other.disconnect() }
        XCTAssertFalse(s1.sameServer(as: s1Other))

        // 2. Different PC (new peerID): today's message.
        let otherPC = try RestartingCompanion()
        let port2 = try otherPC.start()
        defer { otherPC.stop() }
        let s2 = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port2)", link: .usb, auth: .none)
        defer { s2.disconnect() }
        otherPC.restart(newStamp: "STAMP-2", peerID: .some(String(repeating: "DD", count: 32)))
        do {
            _ = try await s2.entries("/")
            XCTFail("another PC must be refused")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Shared folder changed. Reconnect to the PC.")
        }

        // 3. No rootID (older Companion): today's message.
        let noRoot = try RestartingCompanion(rootID: nil)
        let port3 = try noRoot.start()
        defer { noRoot.stop() }
        let s3 = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port3)", link: .usb, auth: .none)
        defer { s3.disconnect() }
        noRoot.restart(newStamp: "STAMP-2")
        do {
            _ = try await s3.entries("/")
            XCTFail("missing rootID must be refused")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Shared folder changed. Reconnect to the PC.")
        }
    }

    func testRestartDuringCopyStopsSafelyInBothDirections() async throws {
        let tmp = FileManager.default.temporaryDirectory

        // 1. Download (PC -> iPhone): PC restarts mid-download. Copy stops and no half file remains.
        let dlServer = try RestartingCompanion()
        dlServer.restartAfterFirstRange = true
        let dlPort = try dlServer.start()
        defer { dlServer.stop() }
        let dlSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(dlPort)", link: .usb, auth: .none)
        defer { dlSession.disconnect() }
        let dlOut = tmp.appendingPathComponent("b83-mid-dl-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dlOut) }
        do {
            try await dlSession.downloadFile(atPath: "/big.bin", to: dlOut, knownSize: Int64(5 * 1024 * 1024), mode: .auto)
            XCTFail("download must stop when PC restarts mid-copy")
        } catch {
            XCTAssertEqual(error.localizedDescription, "NewExplorer Companion was closed or restarted on the PC, so the copy stopped. Start it again.")
        }
        XCTAssertGreaterThanOrEqual(dlServer.rangeCount, 1, "download must have reached the first range before the restart")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dlOut.path), "no half file may stay under the destination name")
        // Next action recovers cleanly.
        let dlSessionNames = try await dlSession.entries("/").map(\.name)
        XCTAssertEqual(dlSessionNames, ["existing.bin"])
        XCTAssertEqual(dlSession.activeRootStamp, "STAMP-MID-DL")

        // 2. Upload (iPhone -> PC): PC restarts mid-upload while replacing /existing.bin.
        let ulServer = try RestartingCompanion()
        ulServer.restartOnFirstUploadChunk = true
        let ulPort = try ulServer.start()
        defer { ulServer.stop() }
        let ulSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(ulPort)", link: .usb, auth: .none)
        defer { ulSession.disconnect() }
        let ulSrc = tmp.appendingPathComponent("b83-mid-ul-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: ulSrc) }
        try Data(repeating: 0x33, count: 3 * 1024 * 1024).write(to: ulSrc)
        do {
            try await ulSession.uploadFile(at: ulSrc, toPath: "/existing.bin", replacing: true)
            XCTFail("upload must stop when PC restarts mid-copy")
        } catch {
            XCTAssertEqual(error.localizedDescription, "NewExplorer Companion was closed or restarted on the PC, so the copy stopped. Start it again.")
        }
        XCTAssertEqual(ulServer.publishedData(at: "/existing.bin"), Data("original".utf8), "existing file must not be replaced")
        XCTAssertEqual(ulServer.publishedPaths, ["/existing.bin"], "no half file may appear under the real name")
        // Next action recovers cleanly.
        let ulSessionNames = try await ulSession.entries("/").map(\.name)
        XCTAssertEqual(ulSessionNames, ["existing.bin"])
        XCTAssertEqual(ulSession.activeRootStamp, "STAMP-MID-UL")

        // 3. Different shared folder mid-copy still keeps "Shared folder changed. Reconnect to the PC.".
        let diffServer = try RestartingCompanion()
        let diffPort = try diffServer.start()
        defer { diffServer.stop() }
        let diffSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(diffPort)", link: .usb, auth: .none)
        defer { diffSession.disconnect() }
        let oldStamp = diffSession.activeRootStamp
        diffServer.restart(newStamp: "STAMP-DIFF", rootID: .some(String(repeating: "EE", count: 32)))
        let diffErr = await diffSession.rootChangedError(after: oldStamp)
        XCTAssertEqual(diffErr.localizedDescription, "Shared folder changed. Reconnect to the PC.")
    }

    /// Build 84: the connection breaks because the PC's Companion is started again. The app says that only after the PC has answered.
    func testAConnectionThatBreaksWithTheRestart() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        try Data(repeating: 0x33, count: 3 * 1024 * 1024).write(to: base.appendingPathComponent("new.bin"))
        let item = Entry(id: "new.bin", name: "new.bin", isFolder: false, bytes: 3 * 1024 * 1024, date: nil)
        let restart = "NewExplorer Companion was closed or restarted on the PC, so the copy stopped. Start it again."
        /// No other way to the PC.
        struct NoWay: CompanionRouteSource {
            func session(_ link: CompanionLink, peerID: String) async -> WebDAVSession? { nil }
            func trustedOverWiFi(_ session: WebDAVSession) async -> Bool { false }
        }
        let source = CompanionTransportRouter.source
        defer { CompanionTransportRouter.source = source }
        func copy(_ close: RestartingCompanion.Closing) async throws -> Error? {
            let server = try RestartingCompanion()
            let port = try server.start()
            defer { server.stop() }
            let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port)", link: .wifi, auth: .none)
            defer { session.disconnect() }
            server.closeOnFirstUploadChunk = close
            do {
                _ = try await Transfer.run(item, from: .local(base), to: .webdav(session, "/"), move: false, hooks: TransferHooks())
                return nil
            } catch {
                XCTAssertEqual(server.publishedPaths, ["/existing.bin"])
                return error
            }
        }
        // The app waits for the PC on either way, and hears then that it is another run.
        CompanionTransportRouter.source = NoWay()
        let waited = try await copy(.init(seconds: 3.5, stamp: "STAMP-2"))
        XCTAssertEqual(waited?.localizedDescription, restart)
        // Without that waiting. The tries for one piece take two and a half seconds, and after them the PC isn't there yet.
        CompanionTransportRouter.source = nil
        let started = try await copy(.init(seconds: 3.5, stamp: "STAMP-2"))
        XCTAssertEqual(started?.localizedDescription, restart)
        // No piece has got an answer, and then the question what has arrived hears of the new run.
        let quick = try await copy(.init(seconds: 60, stamp: "STAMP-2", onlyPieces: true))
        XCTAssertEqual(quick?.localizedDescription, restart)
        // It stays away, or another folder is shared now: then the error keeps its own words.
        let away = try await copy(.init(seconds: 60, stamp: "STAMP-2"))
        XCTAssertTrue(away is URLError, "\(String(describing: away))")
        let other = try await copy(.init(seconds: 3.5, stamp: "STAMP-2", rootID: String(repeating: "EE", count: 32)))
        XCTAssertTrue(other is URLError, "\(String(describing: other))")
        // The same run answers again: only the connection was lost.
        let same = try await copy(.init(seconds: 3.5))
        XCTAssertTrue(same is URLError, "\(String(describing: same))")
    }

    /// Build 83 (review repair 8): deleting several files keeps the list's run mark, refuses the second DELETE
    /// after a Companion restart with the Point 4 delete wording, and leaves the remaining two files on the PC.
    func testDeletingSeveralFilesStopsAfterRestartWithPoint4Wording() async throws {
        let server = try RestartingCompanion()
        server.setPublished([
            "/one.bin": Data("1".utf8),
            "/two.bin": Data("2".utf8),
            "/three.bin": Data("3".utf8),
        ])
        server.restartAfterFirstDelete = true
        let port = try server.start()
        defer { server.stop() }

        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port)", link: .usb, auth: .none)
        defer { session.disconnect() }

        let entries = [
            Entry(id: "one.bin", name: "one.bin", isFolder: false, bytes: 1, date: nil),
            Entry(id: "two.bin", name: "two.bin", isFolder: false, bytes: 1, date: nil),
            Entry(id: "three.bin", name: "three.bin", isFolder: false, bytes: 1, date: nil),
        ]
        do {
            _ = try await FileActions.perform(.delete(entries), at: .webdav(session, "/"))
            XCTFail("multi-file delete must stop after Companion restarts")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                "NewExplorer Companion was closed or restarted on the PC, so deleting stopped. Look at the folder before you delete the rest."
            )
        }
        XCTAssertEqual(server.publishedPaths, ["/two.bin", "/three.bin"], "two remaining files must stay on the PC")

        // Removing this app's own hidden part without `mark` still refreshes the root stamp and succeeds as today.
        server.restart(newStamp: "STAMP-HIDDEN-CLEAN")
        try await session.remove(atPath: "/.NX-hidden-part")
        XCTAssertEqual(session.activeRootStamp, "STAMP-HIDDEN-CLEAN")
    }

    /// Build 84: a rename that was meant for the last run of the PC isn't sent again for the new one. After a look at the folder it goes on.
    func testARenameIsNeverSentAgainForANewRun() async throws {
        let server = try RestartingCompanion()
        let port = try server.start()
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port)", link: .usb, auth: .none)
        defer { session.disconnect() }
        server.restart(newStamp: "STAMP-2")
        do {
            try await session.moveOnPC(from: "/existing.bin", to: "/moved.bin", expectedRevision: nil)
            XCTFail("the PC was restarted")
        } catch { XCTAssertEqual(error.localizedDescription, WebDAVSession.restartStoppedCopyMessage) }
        let mark = session.activeRootStamp
        server.restart(newStamp: "STAMP-3")
        do {
            try await session.moveByHand(from: "/existing.bin", to: "/moved.bin", mark: mark)
            XCTFail("the PC was restarted")
        } catch { XCTAssertEqual(error.localizedDescription, ReplaceWords.renameRestarted) }
        XCTAssertEqual(server.publishedPaths, ["/existing.bin"])
        server.restart(newStamp: "STAMP-4")
        let row = Entry(id: "existing.bin", name: "existing.bin", isFolder: false, bytes: 8, date: nil)
        _ = try await FileActions.perform(.rename(row, "moved.bin"), at: .webdav(session, "/"))
        XCTAssertEqual(server.publishedPaths, ["/moved.bin"])
    }

    /// Build 83 (second review): a yes to Delete counts for the run of NewExplorer Companion the question was asked in.
    /// When the PC restarts while the question is open, nothing is deleted. A restart before the question changes nothing.
    @MainActor func testDeleteConfirmedBeforeARestartDeletesNothing() async throws {
        let server = try RestartingCompanion()
        let port = try server.start()
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port)", link: .usb, auth: .none)
        defer { session.disconnect() }
        let suite = "nx.b83.delete." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let pane = Pane(label: "B83Delete-" + UUID().uuidString, sortStore: SortStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        pane.location = .webdav(session, "/")
        pane.rows = try await session.entries("/")
        XCTAssertEqual(pane.rows.map(\.name), ["existing.bin"])

        let asked = try await DeleteSelection(pane.rows, in: pane).prepare(in: pane)
        XCTAssertEqual(asked.mark, "STAMP-1")
        server.restart(newStamp: "STAMP-WHILE-ASKED")
        do {
            _ = try await FileActions.perform(.delete(asked.selection.items), at: pane.location, mark: asked.mark)
            XCTFail("a yes from before the restart must not delete")
        } catch {
            XCTAssertEqual(error.localizedDescription, WebDAVSession.restartStoppedDeleteMessage)
        }
        XCTAssertNotNil(server.publishedData(at: "/existing.bin"))

        server.restart(newStamp: "STAMP-BEFORE-ASKED")
        let again = try await DeleteSelection(pane.rows, in: pane).prepare(in: pane)
        XCTAssertEqual(again.mark, "STAMP-BEFORE-ASKED")
        _ = try await FileActions.perform(.delete(again.selection.items), at: pane.location, mark: again.mark)
        XCTAssertNil(server.publishedData(at: "/existing.bin"))
    }

    /// Build 83 (third review): the PC was restarted and needs five seconds to say who it is. The question doesn't wait for it. A yes
    /// that belongs to the old run deletes nothing.
    @MainActor func testDeleteAsksInTimeWhenARestartedPCIsSlow() async throws {
        let server = try RestartingCompanion()
        let port = try server.start()
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port)", link: .usb, auth: .none)
        defer { session.disconnect() }
        let suite = "nx.b83.slow." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let pane = Pane(label: "B83Slow-" + UUID().uuidString, sortStore: SortStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        pane.location = .webdav(session, "/")
        pane.rows = try await session.entries("/")

        server.restart(newStamp: "STAMP-2")
        server.delayOptionsSeconds = 5
        let began = ContinuousClock.now
        let asked = try await DeleteSelection(pane.rows, in: pane).prepare(in: pane)
        XCTAssertLessThan(began.duration(to: .now), .seconds(4.5))
        XCTAssertEqual(asked.mark, "STAMP-1")
        do {
            _ = try await FileActions.perform(.delete(asked.selection.items), at: pane.location, mark: asked.mark)
            XCTFail("a yes for the old run must not delete")
        } catch {
            XCTAssertEqual(error.localizedDescription, WebDAVSession.restartStoppedDeleteMessage)
        }
        XCTAssertNotNil(server.publishedData(at: "/existing.bin"))
    }

    /// Build 83 (second review): the cable now goes to another PC. An open folder of the first PC sends nothing into it.
    func testAFolderSendsNothingIntoACableThatGoesToAnotherPC() async throws {
        final class Cable: CompanionRouteSource, @unchecked Sendable {
            private let lock = NSLock()
            private var there = String(repeating: "BB", count: 32)
            func plugInto(_ pc: String) { lock.withLock { there = pc } }
            func session(_ link: CompanionLink, peerID: String) async -> WebDAVSession? { nil }
            func trustedOverWiFi(_ session: WebDAVSession) async -> Bool { false }
            func cableGoesToAnotherPC(than peerID: String?) -> Bool { lock.withLock { there } != peerID }
        }
        let server = try RestartingCompanion()
        let port = try server.start()
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port)", link: .usb, auth: .none)
        defer { session.disconnect() }
        let cable = Cable()
        let previous = CompanionTransportRouter.source
        CompanionTransportRouter.source = cable
        defer { CompanionTransportRouter.source = previous }
        let names = try await session.entries("/").map(\.name)
        XCTAssertEqual(names, ["existing.bin"], "the folder's own PC is on the cable")

        cable.plugInto(String(repeating: "CC", count: 32))
        do {
            try await session.remove(atPath: "/existing.bin", mark: session.activeRootStamp)
            XCTFail("no request may go to another PC")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }
        XCTAssertNotNil(server.publishedData(at: "/existing.bin"), "the other PC got the request")
    }

    // MARK: Build 83, part 2 (3.6): sent-again bytes and download completeness safety net

    func testSentAgainCountsOnlyBytesThatHadLeftBefore() {
        // Upload broke at 1.5 MiB of a 3 MiB file: [0, 1.5 MiB) had left before, [1.5 MiB, 3 MiB) had not.
        var sent = USBByteRanges()
        sent.add(0, Int64(1_536 * kib))

        // A lost piece inside [0, 1.5 MiB) counts fully as sent again.
        XCTAssertEqual(sent.recordSend(offset: Int64(1_024 * kib), count: 256 * kib), Int64(256 * kib))
        // A piece straddling the 1.5 MiB boundary counts only the portion that had left before.
        XCTAssertEqual(sent.recordSend(offset: Int64(1_408 * kib), count: 256 * kib), Int64(128 * kib))
        // Remaining bytes leaving for the first time after the break count as 0 resent bytes.
        XCTAssertEqual(sent.recordSend(offset: Int64(1_664 * kib), count: 512 * kib), 0)
        XCTAssertEqual(sent.recordSend(offset: Int64(2_176 * kib), count: 896 * kib), 0)
        // If a second break loses a piece that left in the first resume pass, now it counts as sent again.
        XCTAssertEqual(sent.recordSend(offset: Int64(1_664 * kib), count: 512 * kib), Int64(512 * kib))
    }

    func testDownloadCompletenessSafetyNetRefusesGapsAndAcceptsFullCoverage() throws {
        let size = Int64(4 * mib)
        let ledger = RangeLedger()
        ledger.insert(0, length: Int64(2 * mib))
        ledger.insert(Int64(3 * mib), length: Int64(mib))
        XCTAssertThrowsError(try WebDAVSession.verifyDownloadComplete(written: ledger, size: size)) { error in
            XCTAssertEqual(error.localizedDescription, "Incomplete download. The source has been kept.")
        }
        ledger.insert(Int64(2 * mib), length: Int64(mib))
        XCTAssertNoThrow(try WebDAVSession.verifyDownloadComplete(written: ledger, size: size))
    }
}


/// Build 83 (section 2): made-up Companion on 127.0.0.1 for testing PC-side folder-to-folder copy.
/// Tracks every raw HTTP byte sent to the iPhone and simulates missing capability, 404 fallback,
/// lost start reply, dropped poll connections, folder-into-itself, cancel-after-done and name-taken-meanwhile.
private final class FakeCopyCompanion: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    /// Another run of the same PC has another one. Set it before `start`.
    var stamp = "STAMP-COPY-1"
    private let peerID = String(repeating: "E2", count: 32)
    private let rootID = String(repeating: "DD", count: 32)
    private let offerCopyV1: Bool
    private let offerDestRevision: Bool

    var copyStatusOverride: Int? = nil
    var dropFirstStartReplyAfterExecuting = false
    var pollRunningThenDoneCount = 0
    var dropPollOnAttempt: Int? = nil
    var forgetJobOnFirstPoll = false
    var cancelReturnsDone = false
    /// The copy ended long ago and the PC has forgotten it when the Cancel comes.
    var forgetsFinishedCopyBeforeCancel = false
    var cancelDelaySeconds: TimeInterval = 0
    var hangCancel = false
    var dropAllCopyPosts = false
    var returnCancelledOnCopy = false
    var failFirstCopyWithNameTakenAndInsert: (folder: String, name: String, data: Data)? = nil

    private var folders: Set<String> = ["/"]
    private var files: [String: Data] = [:]
    private var virtualSizes: [String: Int] = [:]
    private var staged: [String: Data] = [:]
    private var jobs: [String: (from: String, to: String, total: Int, pollsLeft: Int, state: String)] = [:]
    private var pollAttempts = 0
    private var droppedStartOnce = false
    private var nameTakenOnce = false

    private var rawBytesSent: Int64 = 0
    private var copyExecutions = 0
    private var copyPostCount = 0
    private var cancelDeleteCount = 0
    private var getFileCount = 0
    private var putFileCount = 0
    private var heldConnections: [NWConnection] = []
    /// Build 84: a copy belongs to the access that has started it (`client_owner` in server.rs). Another one doesn't get to see it.
    private var owners: [String: String] = [:]
    private var moveLog: [String] = []
    var moves: [String] { lock.withLock { moveLog } }

    init(offerCopyV1: Bool = true, offerDestRevision: Bool = true) throws {
        self.offerCopyV1 = offerCopyV1
        self.offerDestRevision = offerDestRevision
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func addFolder(_ path: String) {
        lock.withLock { _ = folders.insert(WebDAVSession.normalizePath(path)) }
    }

    func addFile(_ path: String, data: Data) {
        let norm = WebDAVSession.normalizePath(path)
        lock.withLock {
            files[norm] = data
            ensureParentsLocked(norm)
        }
    }

    func addVirtualFile(_ path: String, size: Int) {
        let norm = WebDAVSession.normalizePath(path)
        lock.withLock {
            virtualSizes[norm] = size
            ensureParentsLocked(norm)
        }
    }

    private func ensureParentsLocked(_ path: String) {
        var cur = (path as NSString).deletingLastPathComponent
        while !cur.isEmpty && cur != "/" {
            folders.insert(cur)
            cur = (cur as NSString).deletingLastPathComponent
        }
        folders.insert("/")
    }

    func fileData(at path: String) -> Data? { lock.withLock { files[WebDAVSession.normalizePath(path)] } }
    func virtualSize(at path: String) -> Int? { lock.withLock { virtualSizes[WebDAVSession.normalizePath(path)] } }
    func hasFolder(_ path: String) -> Bool { lock.withLock { folders.contains(WebDAVSession.normalizePath(path)) } }
    var bytesSentToPhone: Int64 { lock.withLock { rawBytesSent } }
    var copyExecutionCount: Int { lock.withLock { copyExecutions } }
    var copyPostRequests: Int { lock.withLock { copyPostCount } }
    var cancelDeleteRequests: Int { lock.withLock { cancelDeleteCount } }
    var getRequests: Int { lock.withLock { getFileCount } }
    var putRequests: Int { lock.withLock { putFileCount } }

    func start() throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global())
            self?.readRequest(conn, buffer: Data())
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            throw ExplorerError("FakeCopyCompanion listener did not start")
        }
        return port
    }

    func stop() {
        let held = lock.withLock { let h = heldConnections; heldConnections = []; return h }
        for c in held { c.cancel() }
        listener.cancel()
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, complete, error in
            guard let self else { return }
            var all = buffer
            if let data { all.append(data) }
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else {
                if complete || error != nil { conn.cancel() } else { self.readRequest(conn, buffer: all) }
                return
            }
            let head = String(decoding: all[..<end.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            let parts = lines.first?.split(separator: " ").map(String.init) ?? []
            let method = parts.first ?? ""
            let target = parts.count > 1 ? parts[1] : "/"
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let sep = line.firstIndex(of: ":") {
                    let k = line[..<sep].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
                    headers[k] = v
                }
            }
            let bodyStart = end.upperBound
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            let have = all.count - bodyStart
            if have < contentLength && !complete && error == nil {
                self.readRequest(conn, buffer: all)
                return
            }
            let body = contentLength > 0 && all.count >= bodyStart + contentLength
                ? Data(all[bodyStart..<(bodyStart + contentLength)])
                : Data(all[bodyStart...])
            self.handle(conn, method: method, target: target, headers: headers, body: body)
        }
    }

    private func send(_ conn: NWConnection, status: String, headers: [String] = [], body: Data = Data()) {
        let hasLen = headers.contains { $0.lowercased().hasPrefix("content-length:") }
        var lines = ["HTTP/1.1 \(status)"] + headers
        if !hasLen { lines.append("Content-Length: \(body.count)") }
        lines.append("Connection: close")
        var raw = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        raw.append(body)
        lock.withLock { rawBytesSent += Int64(raw.count) }
        conn.send(content: raw, isComplete: true, completion: .contentProcessed { _ in
            // Wait briefly for client EOF before closing so iOS URLSession never sees ECONNRESET.
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in conn.cancel() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { conn.cancel() }
        })
    }

    private func featuresList() -> [String] {
        var f = ["fast-list", "sha256", "range-download", "chunked-upload", "upload-v2", "resumable-switch"]
        if offerDestRevision { f.append("dest-revision") }
        if offerCopyV1 { f.append("copy-v1") }
        return f
    }

    private func handle(_ conn: NWConnection, method: String, target: String, headers: [String: String], body: Data) {
        let comps = URLComponents(string: "http://127.0.0.1" + target)
        let rawPath = comps?.path ?? target
        let path = WebDAVSession.normalizePath(rawPath)
        let access = headers["authorization"] ?? ""

        if method == "OPTIONS" {
            let feats = featuresList().joined(separator: ",")
            send(conn, status: "200 OK", headers: [
                "DAV: 1, 2",
                "X-NewExplorer-Companion: 1",
                "X-NewExplorer-Version: 2.0.83",
                "X-NewExplorer-Capabilities: \(feats)",
                "X-NX-Root: \(stamp)",
                "X-NX-Peer-Id: \(peerID)",
                "X-NX-Root-Id: \(rootID)",
            ])
            return
        }

        if method == "GET" && path == "/_nx/v1/caps" {
            let feats = featuresList().map { "\"\($0)\"" }.joined(separator: ",")
            let json = "{\"protocol\":1,\"version\":\"2.0.83\",\"hostname\":\"FakePC\",\"root_name\":\"Shared\",\"peer_id\":\"\(peerID)\",\"root_id\":\"\(rootID)\",\"max_streams\":4,\"chunk_size\":4194304,\"features\":[\(feats)]}"
            send(conn, status: "200 OK", headers: ["Content-Type: application/json"], body: Data(json.utf8))
            return
        }

        if method == "GET" && path == "/_nx/v1/list" {
            let qPath = WebDAVSession.normalizePath(comps?.queryItems?.first(where: { $0.name == "path" })?.value ?? "/")
            let rows: [[String: Any]] = lock.withLock {
                var out: [[String: Any]] = []
                let prefix = qPath == "/" ? "/" : qPath + "/"
                for folder in folders.sorted() where folder != qPath && folder.hasPrefix(prefix) {
                    let rest = String(folder.dropFirst(prefix.count))
                    if !rest.isEmpty && !rest.contains("/") {
                        out.append(["name": rest, "is_dir": true, "size": 0])
                    }
                }
                let allFilePaths = Set(files.keys).union(virtualSizes.keys).sorted()
                for file in allFilePaths where file.hasPrefix(prefix) {
                    let rest = String(file.dropFirst(prefix.count))
                    if !rest.isEmpty && !rest.contains("/") {
                        let sz = files[file]?.count ?? virtualSizes[file] ?? 0
                        out.append(["name": rest, "is_dir": false, "size": sz])
                    }
                }
                return out
            }
            let payload = (try? JSONSerialization.data(withJSONObject: ["entries": rows])) ?? Data("{\"entries\":[]}".utf8)
            send(conn, status: "200 OK", headers: ["Content-Type: application/json"], body: payload)
            return
        }

        if method == "HEAD" {
            let size: Int? = lock.withLock { files[path]?.count ?? virtualSizes[path] }
            if let size {
                send(conn, status: "200 OK", headers: [
                    "Content-Length: \(size)",
                    "X-NX-Revision: \(String(repeating: "33", count: 32))",
                ])
            } else {
                send(conn, status: "404 Not Found")
            }
            return
        }

        if method == "POST" && path == "/_nx/v1/copy" {
            let (overrideStatus, dropAll) = lock.withLock { () -> (Int?, Bool) in
                copyPostCount += 1
                return (copyStatusOverride, dropAllCopyPosts)
            }
            if dropAll {
                conn.forceCancel()
                return
            }
            if let code = overrideStatus {
                send(conn, status: "\(code) Error", body: Data("not implemented".utf8))
                return
            }
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let id = obj["id"] as? String,
                  let from = obj["from"] as? String,
                  let to = obj["to"] as? String else {
                send(conn, status: "400 Bad Request", body: Data("bad json".utf8))
                return
            }
            let fromNorm = WebDAVSession.normalizePath(from)
            let toNorm = WebDAVSession.normalizePath(to)
            let overwrite = (obj["overwrite"] as? Bool) ?? false

            let action: (dropConn: Bool, status: String, hdrs: [String], body: Data) = lock.withLock {
                // Idempotent replay of existing job id.
                if returnCancelledOnCopy {
                    let json = "{\"id\":\"\(id)\",\"state\":\"cancelled\",\"bytes\":0,\"total\":100}"
                    return (false, "200 OK", ["Content-Type: application/json"], Data(json.utf8))
                }
                if let owner = owners[id], owner != access { return (false, "409 Conflict", [], Data("Copy job id already in use.".utf8)) }
                owners[id] = access
                if let existing = jobs[id] {
                    let json = "{\"id\":\"\(id)\",\"state\":\"\(existing.state)\",\"bytes\":\(existing.total),\"total\":\(existing.total)}"
                    let st = existing.state == "done" ? "200 OK" : "202 Accepted"
                    return (false, st, ["Content-Type: application/json"], Data(json.utf8))
                }
                // Simulate name taken meanwhile once.
                if let clash = failFirstCopyWithNameTakenAndInsert, !nameTakenOnce {
                    nameTakenOnce = true
                    let clashPath = WebDAVSession.normalizePath(clash.folder == "/" ? "/" + clash.name : clash.folder + "/" + clash.name)
                    files[clashPath] = clash.data
                    ensureParentsLocked(clashPath)
                    return (false, "409 Conflict", ["X-NX-Refusal: name-taken"], Data("Destination already exists.".utf8))
                }
                if !overwrite && (files[toNorm] != nil || virtualSizes[toNorm] != nil) {
                    return (false, "409 Conflict", ["X-NX-Refusal: name-taken"], Data("Destination already exists.".utf8))
                }
                let total: Int
                if let data = files[fromNorm] {
                    total = data.count
                } else if let vs = virtualSizes[fromNorm] {
                    total = vs
                } else {
                    return (false, "404 Not Found", ["X-NX-Refusal: source-not-found"], Data("not found".utf8))
                }
                copyExecutions += 1
                if pollRunningThenDoneCount > 0 {
                    jobs[id] = (from: fromNorm, to: toNorm, total: total, pollsLeft: pollRunningThenDoneCount, state: "running")
                    let half = total / 2
                    let json = "{\"id\":\"\(id)\",\"state\":\"running\",\"bytes\":\(half),\"total\":\(total)}"
                    return (false, "202 Accepted", ["Content-Type: application/json"], Data(json.utf8))
                }
                // Publish immediately.
                if let data = files[fromNorm] { files[toNorm] = data }
                if let vs = virtualSizes[fromNorm] { virtualSizes[toNorm] = vs }
                ensureParentsLocked(toNorm)
                jobs[id] = (from: fromNorm, to: toNorm, total: total, pollsLeft: 0, state: "done")
                if dropFirstStartReplyAfterExecuting && !droppedStartOnce {
                    droppedStartOnce = true
                    return (true, "", [], Data())
                }
                let json = "{\"id\":\"\(id)\",\"state\":\"done\",\"bytes\":\(total),\"total\":\(total)}"
                return (false, "200 OK", ["Content-Type: application/json"], Data(json.utf8))
            }
            if action.dropConn {
                conn.forceCancel()
                return
            }
            send(conn, status: action.status, headers: action.hdrs, body: action.body)
            return
        }

        if path.hasPrefix("/_nx/v1/copy/") {
            let id = String(path.dropFirst("/_nx/v1/copy/".count))
            if method == "GET" {
                let res: (dropConn: Bool, status: String, hdrs: [String], body: Data) = lock.withLock {
                    pollAttempts += 1
                    if let dropAt = dropPollOnAttempt, pollAttempts == dropAt {
                        return (true, "", [], Data())
                    }
                    if forgetJobOnFirstPoll {
                        jobs.removeValue(forKey: id)
                        return (false, "404 Not Found", [], Data("No such copy here.".utf8))
                    }
                    guard owners[id] == access, var job = jobs[id] else {
                        return (false, "404 Not Found", [], Data("No such copy here.".utf8))
                    }
                    if job.pollsLeft > 1 {
                        job.pollsLeft -= 1
                        jobs[id] = job
                        let json = "{\"id\":\"\(id)\",\"state\":\"running\",\"bytes\":\(job.total / 2),\"total\":\(job.total)}"
                        return (false, "200 OK", ["Content-Type: application/json"], Data(json.utf8))
                    }
                    job.pollsLeft = 0
                    job.state = "done"
                    if let data = files[job.from] { files[job.to] = data }
                    if let vs = virtualSizes[job.from] { virtualSizes[job.to] = vs }
                    ensureParentsLocked(job.to)
                    jobs[id] = job
                    let json = "{\"id\":\"\(id)\",\"state\":\"done\",\"bytes\":\(job.total),\"total\":\(job.total)}"
                    return (false, "200 OK", ["Content-Type: application/json"], Data(json.utf8))
                }
                if res.dropConn {
                    conn.forceCancel()
                    return
                }
                send(conn, status: res.status, headers: res.hdrs, body: res.body)
                return
            }
            if method == "DELETE" {
                let cfg: (hang: Bool, delay: TimeInterval, res: (String, [String], Data)) = lock.withLock {
                    cancelDeleteCount += 1
                    if hangCancel {
                        heldConnections.append(conn)
                        return (true, 0, ("", [], Data()))
                    }
                    let d = cancelDelaySeconds
                    if forgetsFinishedCopyBeforeCancel, let job = jobs.removeValue(forKey: id) {
                        files[job.to] = files[job.from]
                    }
                    guard var job = jobs[id] else {
                        // Like server_copy.rs: only a copy the iPhone had no answer for yet is noted as cancelled.
                        if comps?.queryItems?.contains(where: { $0.name == "known" }) == true {
                            return (false, d, ("404 Not Found", [], Data("No such copy here.".utf8)))
                        }
                        let json = "{\"id\":\"\(id)\",\"state\":\"cancelled\",\"bytes\":0,\"total\":0}"
                        return (false, d, ("200 OK", ["Content-Type: application/json"], Data(json.utf8)))
                    }
                    if cancelReturnsDone || job.state == "done" {
                        job.state = "done"
                        if let data = files[job.from] { files[job.to] = data }
                        if let vs = virtualSizes[job.from] { virtualSizes[job.to] = vs }
                        ensureParentsLocked(job.to)
                        jobs[id] = job
                        let json = "{\"id\":\"\(id)\",\"state\":\"done\",\"bytes\":\(job.total),\"total\":\(job.total)}"
                        return (false, d, ("200 OK", ["Content-Type: application/json"], Data(json.utf8)))
                    }
                    job.state = "cancelled"
                    jobs[id] = job
                    let json = "{\"id\":\"\(id)\",\"state\":\"cancelled\",\"bytes\":0,\"total\":\(job.total)}"
                    return (false, d, ("200 OK", ["Content-Type: application/json"], Data(json.utf8)))
                }
                if cfg.hang { return }
                if cfg.delay > 0 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + cfg.delay) {
                        self.send(conn, status: cfg.res.0, headers: cfg.res.1, body: cfg.res.2)
                    }
                } else {
                    send(conn, status: cfg.res.0, headers: cfg.res.1, body: cfg.res.2)
                }
                return
            }
        }

        if method == "MKCOL" {
            lock.withLock {
                folders.insert(path)
                ensureParentsLocked(path)
            }
            send(conn, status: "201 Created")
            return
        }

        if method == "GET" {
            let data: Data? = lock.withLock {
                getFileCount += 1
                if let d = files[path] { return d }
                if let vs = virtualSizes[path] { return Data(repeating: 0x42, count: vs) }
                return nil
            }
            if let data {
                send(conn, status: "200 OK", headers: [
                    "X-NX-Revision: \(String(repeating: "33", count: 32))",
                ], body: data)
            } else {
                send(conn, status: "404 Not Found")
            }
            return
        }

        if method == "PUT" {
            lock.withLock {
                putFileCount += 1
                if (path as NSString).lastPathComponent.hasPrefix(".NX-") {
                    staged[path] = body
                } else {
                    files[path] = body
                    ensureParentsLocked(path)
                }
            }
            send(conn, status: "201 Created")
            return
        }

        if method == "MOVE" {
            let destRaw = headers["destination"].flatMap(URL.init(string:))?.path ?? ""
            let dest = WebDAVSession.normalizePath(destRaw)
            let ok: Bool = lock.withLock {
                moveLog.append("\(path) → \(dest)")
                guard let data = staged.removeValue(forKey: path) ?? files.removeValue(forKey: path), !dest.isEmpty else { return false }
                files[dest] = data
                ensureParentsLocked(dest)
                return true
            }
            send(conn, status: ok ? "201 Created" : "404 Not Found")
            return
        }

        if method == "DELETE" {
            lock.withLock {
                _ = staged.removeValue(forKey: path)
                _ = files.removeValue(forKey: path)
            }
            send(conn, status: "204 No Content")
            return
        }

        send(conn, status: "405 Method Not Allowed")
    }
}

/// Build 83, part 3 (section 2): PC-side folder-to-folder copy tests.
final class Build83ServerCopyTests: MadeUpCableTestCase {
    @MainActor func testServerCopyUsesOnPCWayAndTimingKind() async throws {
        XCTAssertEqual(TransferPhase.of(bytes: 5, reconnecting: false, verifying: false, link: .onPC).text, "On the PC")

        let withCopy = try FakeCopyCompanion(offerCopyV1: true)
        let withoutCopy = try FakeCopyCompanion(offerCopyV1: false)
        defer { withCopy.stop(); withoutCopy.stop() }
        let pcNew = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try withCopy.start())", link: .usb, auth: .none)
        let pcOld = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try withoutCopy.start())", link: .usb, auth: .none)
        defer { pcNew.disconnect(); pcOld.disconnect() }

        XCTAssertTrue(pcNew.capabilities.supportsServerCopy)
        XCTAssertFalse(pcOld.capabilities.supportsServerCopy)
        XCTAssertEqual(TransferCenter.way(origin: .webdav(pcNew, "/a"), destination: .webdav(pcNew, "/b"), move: false)(), .onPC)
        // Build 84: a move is a rename on the PC, also on an older one. Until then it was called a copy over the cable.
        XCTAssertEqual(TransferCenter.way(origin: .webdav(pcNew, "/a"), destination: .webdav(pcNew, "/b"), move: true)(), .onPC)
        XCTAssertEqual(TransferCenter.way(origin: .webdav(pcOld, "/a"), destination: .webdav(pcOld, "/b"), move: true)(), .onPC)
        let moved = TransferCenter.timingRoute(origin: .webdav(pcOld, "/a"), destination: .webdav(pcOld, "/b"), link: .usb, move: true)
        XCTAssertEqual(moved.kind, .onPC)
        XCTAssertEqual(moved.transport, .local)
        XCTAssertEqual(TransferCenter.way(origin: .webdav(pcOld, "/a"), destination: .webdav(pcOld, "/b"), move: false)(), .usb)

        let routeNew = TransferCenter.timingRoute(origin: .webdav(pcNew, "/a"), destination: .webdav(pcNew, "/b"), link: .wifi, move: false)
        XCTAssertEqual(routeNew.kind, .onPC)
        XCTAssertEqual(routeNew.transport, .local)
        let routeOld = TransferCenter.timingRoute(origin: .webdav(pcOld, "/a"), destination: .webdav(pcOld, "/b"), link: .wifi, move: false)
        XCTAssertEqual(routeOld.kind, .toPC)
        XCTAssertEqual(routeOld.transport, .wifi)
    }

    func testServerCopyFallsBackWhenPCDoesNotOfferCopyV1() async throws {
        let server = try FakeCopyCompanion(offerCopyV1: false)
        server.addFolder("/src")
        server.addFolder("/dst")
        let payload = Data("legacy-fallback-body".utf8)
        server.addFile("/src/note.txt", data: payload)
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let entry = Entry(id: "note.txt", name: "note.txt", isFolder: false, bytes: Int64(payload.count), date: nil)
        let done = try await Transfer.run(entry, from: .webdav(session, "/src"), to: .webdav(session, "/dst"), move: false, hooks: TransferHooks())
        XCTAssertTrue(done)
        XCTAssertEqual(server.copyPostRequests, 0, "must not call /_nx/v1/copy without copy-v1")
        XCTAssertEqual(server.fileData(at: "/dst/note.txt"), payload)
    }

    func testServerCopyFallsBackWhenCopyEndpointReturns404() async throws {
        let server = try FakeCopyCompanion(offerCopyV1: true)
        server.copyStatusOverride = 404
        server.addFolder("/src")
        server.addFolder("/dst")
        let payload = Data("fallback-on-404".utf8)
        server.addFile("/src/doc.txt", data: payload)
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let meter = TransferMeter()
        let entry = Entry(id: "doc.txt", name: "doc.txt", isFolder: false, bytes: Int64(payload.count), date: nil)
        let done = try await Transfer.run(entry, from: .webdav(session, "/src"), to: .webdav(session, "/dst"), move: false, hooks: TransferHooks(meter: meter))
        XCTAssertTrue(done)
        XCTAssertEqual(server.copyPostRequests, 1)
        XCTAssertFalse(meter.isOnPC, "fallback must switch off On the PC")
        XCTAssertEqual(server.fileData(at: "/dst/doc.txt"), payload)
    }

    func testServerCopyLostStartReplyResendsSameIDWithoutCopyingTwice() async throws {
        let server = try FakeCopyCompanion(offerCopyV1: true)
        server.dropFirstStartReplyAfterExecuting = true
        server.addFolder("/src")
        server.addFolder("/dst")
        let payload = Data("idempotent-start".utf8)
        server.addFile("/src/a.bin", data: payload)
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let entry = Entry(id: "a.bin", name: "a.bin", isFolder: false, bytes: Int64(payload.count), date: nil)
        let done = try await Transfer.run(entry, from: .webdav(session, "/src"), to: .webdav(session, "/dst"), move: false, hooks: TransferHooks())
        XCTAssertTrue(done)
        XCTAssertEqual(server.copyPostRequests, 2, "must resend POST after dropped start reply")
        XCTAssertEqual(server.copyExecutionCount, 1, "same job id must never copy twice")
        XCTAssertEqual(server.fileData(at: "/dst/a.bin"), payload)
    }

    func testServerCopyConnectionBreakDuringPollReconnectsAndThrowsUncertainWhenLost() async throws {
        // 1. Poll connection breaks once and comes back -> finishes cleanly.
        let server = try FakeCopyCompanion(offerCopyV1: true)
        server.pollRunningThenDoneCount = 2
        server.dropPollOnAttempt = 1
        server.addFolder("/src")
        server.addFolder("/dst")
        let payload = Data("reconnect-poll".utf8)
        server.addFile("/src/big.bin", data: payload)
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let entry = Entry(id: "big.bin", name: "big.bin", isFolder: false, bytes: Int64(payload.count), date: nil)
        let done = try await Transfer.run(entry, from: .webdav(session, "/src"), to: .webdav(session, "/dst"), move: false, hooks: TransferHooks())
        XCTAssertTrue(done)
        XCTAssertEqual(server.fileData(at: "/dst/big.bin"), payload)

        // 2. Job disappears on the PC while polling -> TransferUncertain.
        let lostServer = try FakeCopyCompanion(offerCopyV1: true)
        lostServer.pollRunningThenDoneCount = 2
        lostServer.forgetJobOnFirstPoll = true
        lostServer.addFolder("/src")
        lostServer.addFolder("/dst")
        lostServer.addFile("/src/gone.bin", data: payload)
        defer { lostServer.stop() }
        let lostSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try lostServer.start())", link: .usb, auth: .none)
        defer { lostSession.disconnect() }

        do {
            _ = try await Transfer.run(Entry(id: "gone.bin", name: "gone.bin", isFolder: false, bytes: Int64(payload.count), date: nil),
                                       from: .webdav(lostSession, "/src"), to: .webdav(lostSession, "/dst"), move: false, hooks: TransferHooks())
            XCTFail("Expected TransferUncertain when job outcome cannot be confirmed")
        } catch is TransferUncertain {
            // Expected exact error type.
        }
    }

    func testServerCopyFolderIntoItselfCopiesOnceWithoutInfiniteGrowth() async throws {
        let server = try FakeCopyCompanion(offerCopyV1: true)
        server.addFolder("/Album")
        server.addFolder("/Album/Sub")
        server.addFile("/Album/one.txt", data: Data("111".utf8))
        server.addFile("/Album/Sub/two.txt", data: Data("222".utf8))
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let folderEntry = Entry(id: "Album", name: "Album", isFolder: true, bytes: nil, date: nil)
        let done = try await Transfer.run(folderEntry, from: .webdav(session, "/"), to: .webdav(session, "/Album"), move: false, hooks: TransferHooks())
        XCTAssertTrue(done)
        XCTAssertTrue(server.hasFolder("/Album/Album"))
        XCTAssertTrue(server.hasFolder("/Album/Album/Sub"))
        XCTAssertFalse(server.hasFolder("/Album/Album/Album"), "must never recurse infinitely")
        XCTAssertEqual(server.fileData(at: "/Album/Album/one.txt"), Data("111".utf8))
        XCTAssertEqual(server.fileData(at: "/Album/Album/Sub/two.txt"), Data("222".utf8))
        XCTAssertEqual(server.copyExecutionCount, 2)
    }

    func testServerCopySendsLessThanOneMegabyteToIPhoneRegardlessOfFileSize() async throws {
        let size = 10 * 1024 * 1024 // 10 MiB virtual file
        let server = try FakeCopyCompanion(offerCopyV1: true)
        server.pollRunningThenDoneCount = 2
        server.addFolder("/src")
        server.addFolder("/dst")
        server.addVirtualFile("/src/movie.mp4", size: size)
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let meter = TransferMeter()
        let entry = Entry(id: "movie.mp4", name: "movie.mp4", isFolder: false, bytes: Int64(size), date: nil)
        let done = try await Transfer.run(entry, from: .webdav(session, "/src"), to: .webdav(session, "/dst"), move: false, hooks: TransferHooks(meter: meter))
        XCTAssertTrue(done)
        XCTAssertEqual(server.virtualSize(at: "/dst/movie.mp4"), size)
        XCTAssertEqual(server.getRequests, 0, "file bytes must never be downloaded to the iPhone")
        XCTAssertEqual(server.putRequests, 0, "file bytes must never be re-uploaded from the iPhone")
        XCTAssertLessThan(server.bytesSentToPhone, 1_000_000, "control traffic to iPhone must stay under 1 MB")
        XCTAssertEqual(meter.bytes, Int64(size))
        XCTAssertTrue(meter.ranOnPCOnly)
        XCTAssertNil(NXPieceTimeout.last(for: session.speedKey()), "on-PC speed must not affect piece timeout memory")
    }

    @MainActor func testServerCopyNameTakenMeanwhileAsksAndCancelAfterDoneReportsCopied() async throws {
        // 1. Name taken meanwhile prompts user and honors Keep both.
        let server = try FakeCopyCompanion(offerCopyV1: true)
        server.addFolder("/src")
        server.addFolder("/dst")
        let payload = Data("mine".utf8)
        server.addFile("/src/doc.txt", data: payload)
        server.failFirstCopyWithNameTakenAndInsert = (folder: "/dst", name: "doc.txt", data: Data("other".utf8))
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        var asked: [String] = []
        let hooks = TransferHooks(resolveClash: { q in
            asked.append(q.name)
            return .keepBoth
        })
        let done = try await Transfer.run(Entry(id: "doc.txt", name: "doc.txt", isFolder: false, bytes: Int64(payload.count), date: nil),
                                          from: .webdav(session, "/src"), to: .webdav(session, "/dst"), move: false, hooks: hooks)
        XCTAssertTrue(done)
        XCTAssertEqual(asked, ["doc.txt"])
        XCTAssertEqual(server.fileData(at: "/dst/doc.txt"), Data("other".utf8))
        XCTAssertEqual(server.fileData(at: "/dst/doc 2.txt"), payload)

        // 2. Cancel the way the Cancel button does (cancels BOTH meter AND task):
        //    a) PC answers "done" after 40 ms -> counts as copied.
        let doneServer = try FakeCopyCompanion(offerCopyV1: true)
        doneServer.pollRunningThenDoneCount = 10
        doneServer.cancelReturnsDone = true
        doneServer.cancelDelaySeconds = 0.04
        doneServer.addFolder("/src")
        doneServer.addFolder("/dst")
        doneServer.addFile("/src/race.txt", data: payload)
        defer { doneServer.stop() }
        let doneSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try doneServer.start())", link: .usb, auth: .none)
        defer { doneSession.disconnect() }

        let cancelMeter = TransferMeter()
        let raceEntry = Entry(id: "race.txt", name: "race.txt", isFolder: false, bytes: Int64(payload.count), date: nil)
        let copyTask = Task {
            try await Transfer.run(raceEntry,
                                   from: .webdav(doneSession, "/src"), to: .webdav(doneSession, "/dst"), move: false,
                                   hooks: TransferHooks(meter: cancelMeter))
        }
        let limit = Date().addingTimeInterval(10)
        while doneServer.copyPostRequests == 0 && Date() < limit {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        cancelMeter.cancel()
        copyTask.cancel()
        let copied = try await copyTask.value
        XCTAssertTrue(copied, "if the PC answers done within 3 s, a button-style cancel must report it as copied")
        XCTAssertEqual(doneServer.fileData(at: "/dst/race.txt"), payload)

        //    b) PC answers "cancelled" after 40 ms -> throws CancellationError.
        let cancServer = try FakeCopyCompanion(offerCopyV1: true)
        cancServer.pollRunningThenDoneCount = 10
        cancServer.cancelReturnsDone = false
        cancServer.cancelDelaySeconds = 0.04
        cancServer.addFolder("/src")
        cancServer.addFolder("/dst")
        cancServer.addFile("/src/canc.txt", data: payload)
        defer { cancServer.stop() }
        let cancSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try cancServer.start())", link: .usb, auth: .none)
        defer { cancSession.disconnect() }

        let cancMeter = TransferMeter()
        let cancEntry = Entry(id: "canc.txt", name: "canc.txt", isFolder: false, bytes: Int64(payload.count), date: nil)
        let cancTask = Task {
            try await Transfer.run(cancEntry,
                                   from: .webdav(cancSession, "/src"), to: .webdav(cancSession, "/dst"), move: false,
                                   hooks: TransferHooks(meter: cancMeter))
        }
        let limit2 = Date().addingTimeInterval(10)
        while cancServer.copyPostRequests == 0 && Date() < limit2 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        cancMeter.cancel()
        cancTask.cancel()
        do {
            _ = try await cancTask.value
            XCTFail("PC answered cancelled so copy must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertNil(cancServer.fileData(at: "/dst/canc.txt"))

        //    c) PC does not answer DELETE -> throws TransferUncertain after ~3 s.
        let hangServer = try FakeCopyCompanion(offerCopyV1: true)
        hangServer.pollRunningThenDoneCount = 10
        hangServer.hangCancel = true
        hangServer.addFolder("/src")
        hangServer.addFolder("/dst")
        hangServer.addFile("/src/hang.txt", data: payload)
        defer { hangServer.stop() }
        let hangSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try hangServer.start())", link: .usb, auth: .none)
        defer { hangSession.disconnect() }

        let hangMeter = TransferMeter()
        let hangEntry = Entry(id: "hang.txt", name: "hang.txt", isFolder: false, bytes: Int64(payload.count), date: nil)
        let hangTask = Task {
            try await Transfer.run(hangEntry,
                                   from: .webdav(hangSession, "/src"), to: .webdav(hangSession, "/dst"), move: false,
                                   hooks: TransferHooks(meter: hangMeter))
        }
        let limit3 = Date().addingTimeInterval(10)
        while hangServer.copyPostRequests == 0 && Date() < limit3 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        let hangCancelAt = ProcessInfo.processInfo.systemUptime
        hangMeter.cancel()
        hangTask.cancel()
        do {
            _ = try await hangTask.value
            XCTFail("silent DELETE must throw TransferUncertain")
        } catch is TransferUncertain {
            let waited = ProcessInfo.processInfo.systemUptime - hangCancelAt
            XCTAssertGreaterThanOrEqual(waited, 2.5, "must wait up to 3 s for the PC's answer")
            XCTAssertLessThan(waited, 6.0, "must not hang beyond the 3 s cancel timeout")
        }

        //    c2) The copy ended long ago and the PC has forgotten it -> TransferUncertain, never "cancelled".
        let lateServer = try FakeCopyCompanion(offerCopyV1: true)
        lateServer.pollRunningThenDoneCount = 10
        lateServer.forgetsFinishedCopyBeforeCancel = true
        lateServer.addFolder("/src")
        lateServer.addFolder("/dst")
        lateServer.addFile("/src/late.txt", data: payload)
        defer { lateServer.stop() }
        let lateSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try lateServer.start())", link: .usb, auth: .none)
        defer { lateSession.disconnect() }

        let lateMeter = TransferMeter()
        let lateEntry = Entry(id: "late.txt", name: "late.txt", isFolder: false, bytes: Int64(payload.count), date: nil)
        let lateTask = Task {
            try await Transfer.run(lateEntry,
                                   from: .webdav(lateSession, "/src"), to: .webdav(lateSession, "/dst"), move: false,
                                   hooks: TransferHooks(meter: lateMeter))
        }
        // The bar has bytes once the PC has answered the start.
        let limit4 = Date().addingTimeInterval(10)
        while lateMeter.bytes == 0 && Date() < limit4 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        lateMeter.cancel()
        lateTask.cancel()
        do {
            _ = try await lateTask.value
            XCTFail("a copy the PC has forgotten must throw TransferUncertain")
        } catch {
            XCTAssertTrue(error is TransferUncertain, "\(error)")
        }
        XCTAssertEqual(lateServer.fileData(at: "/dst/late.txt"), payload)

        //    d) Cancel before start was sent -> throws CancellationError at once (0 POSTs, 0 DELETEs).
        let earlyServer = try FakeCopyCompanion(offerCopyV1: true)
        earlyServer.addFolder("/src")
        earlyServer.addFolder("/dst")
        earlyServer.addFile("/src/early.txt", data: payload)
        defer { earlyServer.stop() }
        let earlySession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try earlyServer.start())", link: .usb, auth: .none)
        defer { earlySession.disconnect() }

        let earlyMeter = TransferMeter()
        earlyMeter.cancel()
        let tEarly = ProcessInfo.processInfo.systemUptime
        do {
            try await earlySession.serverCopyFile(from: "/src/early.txt", to: "/dst/early.txt", replacing: false,
                                                  expectedRevision: nil, knownSize: Int64(payload.count), meter: earlyMeter)
            XCTFail("cancelled before start must throw CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - tEarly, 1.0)
        }
        XCTAssertEqual(earlyServer.copyPostRequests, 0)
        XCTAssertEqual(earlyServer.cancelDeleteRequests, 0)
    }

    /// Build 83 (third review): the answer to the start was lost and the app slept for ten minutes. Then a copy the PC doesn't know can
    /// be one that ended and was forgotten, so Cancel asks as for a known one.
    func testACopyThePCCanHaveForgottenIsNotCalledCancelled() {
        XCTAssertFalse(WebDAVSession.pcCanHaveForgotten(answered: false, after: .zero))
        XCTAssertFalse(WebDAVSession.pcCanHaveForgotten(answered: false, after: .seconds(120)), "a start that never came through")
        XCTAssertTrue(WebDAVSession.pcCanHaveForgotten(answered: true, after: .zero))
        XCTAssertTrue(WebDAVSession.pcCanHaveForgotten(answered: false, after: .seconds(601)))
    }

    /// Build 83 (review repair 10): when the PC answers everything except POST /_nx/v1/copy (closing it immediately),
    /// reconnectOrRetry must still stop after 4 retries (5 attempts total) with TransferUncertain instead of looping forever.
    func testServerCopyStartWithoutAnswerStopsAfterFourFailuresEvenWhenConnectionAnswers() async throws {
        final class LiveRouteSource: CompanionRouteSource, @unchecked Sendable {
            func session(_ link: CompanionLink, peerID: String) async -> WebDAVSession? { nil }
            func trustedOverWiFi(_ session: WebDAVSession) async -> Bool { true }
        }

        let server = try FakeCopyCompanion(offerCopyV1: true)
        server.dropAllCopyPosts = true
        server.addFolder("/src")
        server.addFolder("/dst")
        server.addFile("/src/stuck.bin", data: Data("payload".utf8))
        defer { server.stop() }

        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        // Install a route source so settleRoute actually runs and sees /_nx/v1/caps answering 200 OK.
        let previousSource = CompanionTransportRouter.source
        CompanionTransportRouter.source = LiveRouteSource()
        defer { CompanionTransportRouter.source = previousSource }

        // Confirm the connection itself answers everything except POST /_nx/v1/copy.
        let names = try await session.entries("/src").map(\.name)
        XCTAssertEqual(names, ["stuck.bin"])

        let t0 = ProcessInfo.processInfo.systemUptime
        do {
            try await session.serverCopyFile(from: "/src/stuck.bin", to: "/dst/stuck.bin",
                                             replacing: false, expectedRevision: nil, knownSize: 7)
            XCTFail("5 consecutive unanswered POST /_nx/v1/copy attempts must stop with TransferUncertain")
        } catch is TransferUncertain {
            // Expected.
        }
        XCTAssertEqual(server.copyPostRequests, 5, "1 initial try + 4 retries = 5 POST attempts before stopping")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - t0, 10.0)
    }
}


/// Build 84: a folder of a PC over the cable and one over Wi-Fi belong to the same PC.
final class SamePCTests: XCTestCase {
    private final class Ways: CompanionRouteSource, @unchecked Sendable {
        var trusts = true
        var isOut = false
        var other: WebDAVSession?
        func session(_ link: CompanionLink, peerID: String) async -> WebDAVSession? { other.flatMap { $0.link == link ? $0 : nil } }
        func trustedOverWiFi(_ session: WebDAVSession) async -> Bool { trusts }
        func cableIsOut() -> Bool { isOut }
    }
    private var ways = Ways()
    private var before: CompanionRouteSource?
    override func setUp() {
        before = CompanionTransportRouter.source
        ways = Ways()
        CompanionTransportRouter.source = ways
    }
    override func tearDown() { CompanionTransportRouter.source = before }

    private func overBoth(_ pc: FakeCopyCompanion, path: String = "", pinned: String = String(repeating: "E2", count: 32)) async throws
        -> (cable: WebDAVSession, wifi: WebDAVSession) {
        let url = "http://127.0.0.1:\(try pc.start())"
        return (try await WebDAVSession.connect(url: url, link: .usb, auth: .none),
                try await WebDAVSession.connect(url: url + path, link: .wifi, auth: .token("AAAA-BBBB-CCCC"), pinnedCertSHA256: pinned))
    }
    private func made(copies: Bool = true) throws -> (FakeCopyCompanion, Entry) {
        let pc = try FakeCopyCompanion(offerCopyV1: copies)
        pc.addFolder("/src")
        pc.addFolder("/dst")
        pc.addFile("/src/a.txt", data: Data("text".utf8))
        return (pc, Entry(id: "a.txt", name: "a.txt", isFolder: false, bytes: 4, date: nil))
    }

    func testAMoveBetweenTheCableAndWiFiIsOneRenameOnThePC() async throws {
        for copies in [true, false] {
            let (pc, file) = try made(copies: copies)
            defer { pc.stop() }
            let (cable, wifi) = try await overBoth(pc)
            defer { cable.disconnect(); wifi.disconnect() }
            XCTAssertFalse(cable.sameServer(as: wifi))
            let same = await cable.samePC(as: wifi), back = await wifi.samePC(as: cable)
            XCTAssertTrue(same && back)
            let done = try await Transfer.run(file, from: .webdav(cable, "/src"), to: .webdav(wifi, "/dst"), move: true, hooks: TransferHooks())
            XCTAssertTrue(done)
            XCTAssertEqual(pc.moves, ["/src/a.txt → /dst/a.txt"])
            XCTAssertEqual(pc.getRequests + pc.putRequests, 0, "nothing goes through the iPhone")
            XCTAssertEqual(pc.fileData(at: "/dst/a.txt"), Data("text".utf8))
            XCTAssertNil(pc.fileData(at: "/src/a.txt"))
            // The same folder over both ways: a move changes nothing.
            let again = try await Transfer.run(file, from: .webdav(wifi, "/dst"), to: .webdav(cable, "/dst"), move: true, hooks: TransferHooks())
            XCTAssertFalse(again)
            XCTAssertEqual(pc.moves.count, 1)
        }
    }

    func testACopyBetweenTheCableAndWiFiStaysOnThePC() async throws {
        let (pc, file) = try made()
        defer { pc.stop() }
        let (cable, wifi) = try await overBoth(pc)
        defer { cable.disconnect(); wifi.disconnect() }
        let from = Location.webdav(wifi, "/src"), to = Location.webdav(cable, "/dst")
        let done = try await Transfer.run(file, from: from, to: to, move: false, hooks: TransferHooks())
        XCTAssertTrue(done)
        XCTAssertEqual(pc.copyPostRequests, 1)
        XCTAssertEqual(pc.getRequests + pc.putRequests, 0)
        XCTAssertEqual(pc.fileData(at: "/dst/a.txt"), Data("text".utf8))
        let copy = await TransferCenter.staysOnPCOverAnyWay(origin: from, destination: to, move: false)
        let move = await TransferCenter.staysOnPCOverAnyWay(origin: from, destination: to, move: true)
        let home = await TransferCenter.staysOnPCOverAnyWay(origin: .appFiles, destination: to, move: true)
        XCTAssertTrue(copy && move)
        XCTAssertFalse(home)
        XCTAssertNil(TransferCenter.companionTarget(origin: from, destination: to, move: true, onPC: move), "no speed of a way is worked out from it")
    }

    /// Another certificate, a PC that isn't trusted, another base path, or none of the marks: they count as two, as before.
    func testWhatIsntCertainlyTheSamePCStaysTwo() async throws {
        let (pc, file) = try made()
        defer { pc.stop() }
        let (cable, wifi) = try await overBoth(pc)
        defer { cable.disconnect(); wifi.disconnect() }
        ways.trusts = false
        let untrusted = await cable.samePC(as: wifi)
        XCTAssertFalse(untrusted)
        _ = try await Transfer.run(file, from: .webdav(cable, "/src"), to: .webdav(wifi, "/dst"), move: false, hooks: TransferHooks())
        XCTAssertEqual(pc.copyPostRequests, 0)
        XCTAssertEqual(pc.fileData(at: "/dst/a.txt"), Data("text".utf8), "it runs through the iPhone, as before")
        ways.trusts = true
        CompanionTransportRouter.source = nil
        let nobodyToAsk = await cable.samePC(as: wifi)
        XCTAssertFalse(nobodyToAsk)
        CompanionTransportRouter.source = ways

        let url = cable.baseURLString
        let otherPin = try await WebDAVSession.connect(url: url, link: .wifi, auth: .token("AAAA-BBBB-CCCC"), pinnedCertSHA256: String(repeating: "E3", count: 32))
        let noPin = try await WebDAVSession.connect(url: url, link: .wifi, auth: .token("AAAA-BBBB-CCCC"))
        let password = try await WebDAVSession.connect(url: url, link: .wifi, auth: .basic(username: "me", password: "x"), pinnedCertSHA256: String(repeating: "E2", count: 32))
        let deeper = try await WebDAVSession.connect(url: url + "/src", link: .wifi, auth: .token("AAAA-BBBB-CCCC"), pinnedCertSHA256: String(repeating: "E2", count: 32))
        for session in [otherPin, noPin, password, deeper] {
            let same = await cable.samePC(as: session)
            XCTAssertFalse(same, session.baseURLString)
            session.disconnect()
        }
    }

    /// The answer to the start is lost, and the way changes. The copy belongs to the access over the cable, so over Wi-Fi the PC doesn't
    /// tell about it. It isn't started a second time.
    func testACopyIsNeverStartedTwiceOverTwoWays() async throws {
        let (pc, _) = try made()
        pc.dropFirstStartReplyAfterExecuting = true
        defer { pc.stop() }
        let (cable, wifi) = try await overBoth(pc)
        defer { cable.disconnect(); wifi.disconnect() }
        ways.other = wifi
        let cut = Task { [ways] in
            // As soon as the start has arrived, the cable is out.
            while pc.copyPostRequests == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
            ways.isOut = true
        }
        do {
            try await cable.serverCopyFile(from: "/src/a.txt", to: "/dst/a.txt", replacing: false, expectedRevision: nil, knownSize: 4)
            XCTFail("nobody knows it over the new way")
        } catch { XCTAssertTrue(error is TransferUncertain, "\(error)") }
        try await cut.value
        XCTAssertEqual(cable.activeLink, .wifi)
        XCTAssertEqual(pc.copyPostRequests, 1, "started once")
        XCTAssertEqual(pc.copyExecutionCount, 1)
        XCTAssertEqual(pc.fileData(at: "/dst/a.txt"), Data("text".utf8), "what is there stays")
    }

    /// The answer to the start is lost, and the PC is back in another run. Nobody knows how the copy has ended, and the app says why.
    func testB84ARestartOfThePCIsNamedWhenTheEndIsUnknown() async throws {
        let (pc, _) = try made(), later = try FakeCopyCompanion(offerCopyV1: true)
        later.stamp = "STAMP-COPY-2"
        pc.dropFirstStartReplyAfterExecuting = true
        defer { pc.stop(); later.stop() }
        let cable = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try pc.start())", link: .usb, auth: .none)
        let wifi = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try later.start())", link: .wifi, auth: .token("AAAA-BBBB-CCCC"),
                                                   pinnedCertSHA256: String(repeating: "E2", count: 32))
        defer { cable.disconnect(); wifi.disconnect() }
        ways.other = wifi
        let cut = Task { [ways] in
            while pc.copyPostRequests == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
            ways.isOut = true
        }
        do {
            try await cable.serverCopyFile(from: "/src/a.txt", to: "/dst/a.txt", replacing: false, expectedRevision: nil, knownSize: 4)
            XCTFail("the copy belongs to the run before")
        } catch {
            XCTAssertTrue(error is TransferUncertain, "\(error)")
            XCTAssertEqual(error.localizedDescription, "NewExplorer Companion was closed or restarted on the PC before it confirmed the final result. Check both locations before retrying.")
        }
        try await cut.value
        XCTAssertEqual(pc.copyPostRequests + later.copyPostRequests, 1, "started once")
    }
}

/// Build 83 (section 3): made-up Companion on 127.0.0.1 for testing SHA-256 download verification.
private final class FakeVerifyCompanion: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private let stamp = "STAMP-VER-1"
    private let peerID = String(repeating: "F3", count: 32)
    private let rootID = String(repeating: "F4", count: 32)
    private let rev = String(repeating: "55", count: 32)
    private let offerSHA256: Bool
    private let offerInlineSHA256: Bool

    var corruptByteAtOffset: Int? = nil
    var changeSourceOnStat = false
    var failStatWithNoAnswer = false
    var changeRevisionOnSecondHead = false
    var delayStatSeconds: TimeInterval = 0
    /// Another file lies at the path while something is downloaded: for GET, for stat and for HEAD from the second one on. The list
    /// and DELETE see the first one, so a move that doesn't look would remove the only copy of it.
    var otherWhileDownloading: Data?
    /// An older Companion doesn't compare the version a GET asks for.
    var comparesVersionOfGet = true
    private let otherRev = String(repeating: "77", count: 32)
    /// When true, decodes '+' as ' ' in query parameters (matching Companion/src/protocol.rs:344)
    /// and returns 404 when listing a folder that does not exist.
    var plusAsSpaceInQuery = false

    private var folders: Set<String> = ["/"]
    private var files: [String: Data] = [:]
    private var headCount = 0
    private var statCount = 0
    private var inlineWantCount = 0
    private var deleteCount = 0
    private var lastStatRoot: String?
    private var lastStatRev: String?

    init(offerSHA256: Bool = true, offerInlineSHA256: Bool = true) throws {
        self.offerSHA256 = offerSHA256
        self.offerInlineSHA256 = offerInlineSHA256
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func addFile(_ path: String, data: Data) {
        let norm = WebDAVSession.normalizePath(path)
        lock.withLock {
            files[norm] = data
            var cur = (norm as NSString).deletingLastPathComponent
            while !cur.isEmpty && cur != "/" {
                folders.insert(cur)
                cur = (cur as NSString).deletingLastPathComponent
            }
            folders.insert("/")
        }
    }

    var statRequests: Int { lock.withLock { statCount } }
    var inlineHeaderSeen: Int { lock.withLock { inlineWantCount } }
    var deleteRequests: Int { lock.withLock { deleteCount } }
    var capturedStatRoot: String? { lock.withLock { lastStatRoot } }
    var capturedStatRevision: String? { lock.withLock { lastStatRev } }
    func hasFile(_ path: String) -> Bool { lock.withLock { files[WebDAVSession.normalizePath(path)] != nil } }

    func start() throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global())
            self?.readRequest(conn, buffer: Data())
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            throw ExplorerError("FakeVerifyCompanion listener did not start")
        }
        return port
    }

    func stop() { listener.cancel() }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, complete, error in
            guard let self else { return }
            var all = buffer
            if let data { all.append(data) }
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else {
                if complete || error != nil { conn.cancel() } else { self.readRequest(conn, buffer: all) }
                return
            }
            let head = String(decoding: all[..<end.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            let parts = lines.first?.split(separator: " ").map(String.init) ?? []
            let method = parts.first ?? ""
            let target = parts.count > 1 ? parts[1] : "/"
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let sep = line.firstIndex(of: ":") {
                    let k = line[..<sep].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
                    headers[k] = v
                }
            }
            self.handle(conn, method: method, target: target, headers: headers)
        }
    }

    private func send(_ conn: NWConnection, status: String, headers: [String] = [], body: Data = Data()) {
        let hasLen = headers.contains { $0.lowercased().hasPrefix("content-length:") }
        var lines = ["HTTP/1.1 \(status)"] + headers
        if !hasLen { lines.append("Content-Length: \(body.count)") }
        lines.append("Connection: close")
        var raw = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        raw.append(body)
        conn.send(content: raw, isComplete: true, completion: .contentProcessed { _ in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in conn.cancel() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { conn.cancel() }
        })
    }

    private func featuresList() -> [String] {
        var f = ["fast-list", "range-download", "chunked-upload", "upload-v2", "resumable-switch"]
        if offerSHA256 { f.append("sha256") }
        if offerInlineSHA256 { f.append("download-sha256") }
        return f
    }

    private func handle(_ conn: NWConnection, method: String, target: String, headers: [String: String]) {
        let comps = URLComponents(string: "http://127.0.0.1" + target)
        let path = WebDAVSession.normalizePath(comps?.path ?? target)

        if method == "OPTIONS" {
            let feats = featuresList().joined(separator: ",")
            send(conn, status: "200 OK", headers: [
                "DAV: 1, 2",
                "X-NewExplorer-Companion: 1",
                "X-NewExplorer-Version: 2.0.83",
                "X-NewExplorer-Capabilities: \(feats)",
                "X-NX-Root: \(stamp)",
                "X-NX-Peer-Id: \(peerID)",
                "X-NX-Root-Id: \(rootID)",
            ])
            return
        }

        if method == "GET" && path == "/_nx/v1/caps" {
            let feats = featuresList().map { "\"\($0)\"" }.joined(separator: ",")
            let json = "{\"protocol\":1,\"version\":\"2.0.83\",\"hostname\":\"FakePC\",\"root_name\":\"Shared\",\"peer_id\":\"\(peerID)\",\"root_id\":\"\(rootID)\",\"max_streams\":4,\"chunk_size\":1048576,\"features\":[\(feats)]}"
            send(conn, status: "200 OK", headers: ["Content-Type: application/json"], body: Data(json.utf8))
            return
        }

        func queryParam(_ name: String) -> String? {
            if !plusAsSpaceInQuery {
                return comps?.queryItems?.first(where: { $0.name == name })?.value
            }
            guard let qIdx = target.firstIndex(of: "?") else { return nil }
            let rawQuery = target[target.index(after: qIdx)...]
            for pair in rawQuery.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard let k = kv.first else { continue }
                let rawKey = String(k).replacingOccurrences(of: "+", with: " ")
                let key = rawKey.removingPercentEncoding ?? rawKey
                if key == name {
                    let v = kv.count > 1 ? String(kv[1]) : ""
                    let rawVal = v.replacingOccurrences(of: "+", with: " ")
                    return rawVal.removingPercentEncoding ?? rawVal
                }
            }
            return nil
        }

        if method == "GET" && path == "/_nx/v1/list" {
            let qPath = WebDAVSession.normalizePath(queryParam("path") ?? "/")
            if plusAsSpaceInQuery {
                let exists = lock.withLock { folders.contains(qPath) }
                if !exists {
                    send(conn, status: "404 Not Found", body: Data("Folder not found.".utf8))
                    return
                }
            }
            let rows: [[String: Any]] = lock.withLock {
                var out: [[String: Any]] = []
                let prefix = qPath == "/" ? "/" : qPath + "/"
                for folder in folders.sorted() where folder != qPath && folder.hasPrefix(prefix) {
                    let rest = String(folder.dropFirst(prefix.count))
                    if !rest.isEmpty && !rest.contains("/") {
                        out.append(["name": rest, "is_dir": true, "size": 0, "mtime": 1_700_000_000])
                    }
                }
                for file in files.keys.sorted() where file.hasPrefix(prefix) {
                    let rest = String(file.dropFirst(prefix.count))
                    if !rest.isEmpty && !rest.contains("/") {
                        out.append(["name": rest, "is_dir": false, "size": files[file]?.count ?? 0, "mtime": 1_700_000_000])
                    }
                }
                return out
            }
            let payload = (try? JSONSerialization.data(withJSONObject: ["entries": rows])) ?? Data("{\"entries\":[]}".utf8)
            send(conn, status: "200 OK", headers: ["Content-Type: application/json"], body: payload)
            return
        }

        if method == "GET" && path == "/_nx/v1/stat" {
            let qPath = WebDAVSession.normalizePath(queryParam("path") ?? "/")
            let cfg: (data: Data?, changed: Bool, noAnswer: Bool, delay: TimeInterval) = lock.withLock {
                statCount += 1
                lastStatRoot = headers["x-nx-root"]
                lastStatRev = headers["x-nx-revision"]
                return (otherWhileDownloading ?? files[qPath], changeSourceOnStat, failStatWithNoAnswer, delayStatSeconds)
            }
            let rev = lock.withLock { otherWhileDownloading == nil ? self.rev : otherRev }
            if cfg.noAnswer {
                conn.forceCancel()
                return
            }
            let respond = { [self] in
                if cfg.changed {
                    self.send(conn, status: "412 Precondition Failed", body: Data("The source changed during download.".utf8))
                    return
                }
                guard let data = cfg.data else {
                    self.send(conn, status: "404 Not Found")
                    return
                }
                let sha = Self.sha256Hex(data)
                let name = (qPath as NSString).lastPathComponent
                let json = "{\"name\":\"\(name)\",\"path\":\"\(qPath)\",\"is_dir\":false,\"size\":\(data.count),\"mtime\":1700000000,\"sha256\":\"\(sha)\",\"revision\":\"\(rev)\"}"
                self.send(conn, status: "200 OK", headers: [
                    "Content-Type: application/json",
                    "X-NX-Revision: \(rev)",
                ], body: Data(json.utf8))
            }
            if cfg.delay > 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + cfg.delay) { respond() }
            } else {
                respond()
            }
            return
        }

        if method == "HEAD" {
            let (data, revOut): (Data?, String) = lock.withLock {
                headCount += 1
                if let other = otherWhileDownloading, headCount >= 2 { return (other, otherRev) }
                let r = (changeRevisionOnSecondHead && headCount >= 2) ? String(repeating: "66", count: 32) : rev
                return (files[path], r)
            }
            if let data {
                send(conn, status: "200 OK", headers: [
                    "Content-Length: \(data.count)",
                    "X-NX-Revision: \(revOut)",
                ])
            } else {
                send(conn, status: "404 Not Found")
            }
            return
        }

        if method == "GET" {
            let wantInline = headers["x-nx-want-sha256"] == "1"
            let (rawData, corruptAt, rev): (Data?, Int?, String) = lock.withLock {
                if wantInline { inlineWantCount += 1 }
                return (otherWhileDownloading ?? files[path], corruptByteAtOffset, otherWhileDownloading == nil ? self.rev : otherRev)
            }
            guard let rawData else {
                send(conn, status: "404 Not Found")
                return
            }
            if comparesVersionOfGet, let wanted = headers["x-nx-revision"], wanted != rev {
                send(conn, status: "412 Precondition Failed", body: Data("Source changed. No content served.".utf8))
                return
            }
            var transmitted = rawData
            if let off = corruptAt, off >= 0 && off < transmitted.count {
                transmitted[off] ^= 0xFF
            }
            if let rangeHdr = headers["range"], rangeHdr.hasPrefix("bytes=") {
                let parts = rangeHdr.dropFirst("bytes=".count).split(separator: "-")
                let start = Int(parts.first ?? "0") ?? 0
                let end = min((parts.count > 1 ? Int(parts[1]) : nil) ?? (transmitted.count - 1), transmitted.count - 1)
                let slice = Data(transmitted[start...end])
                send(conn, status: "206 Partial Content", headers: [
                    "Content-Range: bytes \(start)-\(end)/\(transmitted.count)",
                    "X-NX-Revision: \(rev)",
                ], body: slice)
                return
            }
            var outHdrs = ["X-NX-Revision: \(rev)"]
            if wantInline && offerInlineSHA256 && rawData.count < 4 * 1024 * 1024 {
                // Report the SHA-256 of the uncorrupted original so a corrupted wire byte fails verification.
                outHdrs.append("X-NX-SHA256: \(Self.sha256Hex(rawData))")
            }
            send(conn, status: "200 OK", headers: outHdrs, body: transmitted)
            return
        }

        if method == "DELETE" {
            lock.withLock {
                deleteCount += 1
                _ = files.removeValue(forKey: path)
            }
            send(conn, status: "204 No Content")
            return
        }

        send(conn, status: "405 Method Not Allowed")
    }
}

/// Build 83, part 3 (section 3): SHA-256 verification for copies/moves from Companion to iPhone.
final class Build83DownloadVerifyTests: MadeUpCableTestCase {
    private func makeTempDir(_ tag: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b83-s3-\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testDownloadVerifyCatchesChangedByteInMiddleForSmallAndLargeFiles() async throws {
        // 1. Small file (< 4 MiB) with inline X-NX-SHA256 and 1 corrupted byte in the middle.
        let smallData = Data((0..<128_000).map { UInt8($0 & 0xFF) })
        let smallServer = try FakeVerifyCompanion(offerSHA256: true, offerInlineSHA256: true)
        smallServer.addFile("/small.bin", data: smallData)
        smallServer.corruptByteAtOffset = 64_000
        defer { smallServer.stop() }
        let smallSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try smallServer.start())", link: .usb, auth: .none)
        defer { smallSession.disconnect() }

        let dst1 = try makeTempDir("small-bad")
        defer { try? FileManager.default.removeItem(at: dst1) }
        let entry1 = Entry(id: "small.bin", name: "small.bin", isFolder: false, bytes: Int64(smallData.count), date: Date(timeIntervalSince1970: 1_700_000_000))
        do {
            _ = try await Transfer.run(entry1, from: .webdav(smallSession, "/"), to: .local(dst1), move: false, hooks: TransferHooks())
            XCTFail("Expected DownloadChecksumMismatch for corrupted small file")
        } catch let err as DownloadChecksumMismatch {
            XCTAssertEqual(err.localizedDescription, "The copy of “small.bin” isn’t the same as the original. Nothing was changed.")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst1.appendingPathComponent("small.bin").path), "bad copy must never get its name")
        XCTAssertTrue(smallServer.hasFile("/small.bin"))

        // 2. Large file (>= 4 MiB) with parallel download + concurrent stat?sha256=1 and 1 corrupted byte in middle.
        let largeData = Data(repeating: 0x3C, count: 4 * 1024 * 1024 + 65_536)
        let largeServer = try FakeVerifyCompanion(offerSHA256: true, offerInlineSHA256: true)
        largeServer.addFile("/large.bin", data: largeData)
        largeServer.corruptByteAtOffset = 2 * 1024 * 1024
        defer { largeServer.stop() }
        let largeSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try largeServer.start())", link: .usb, auth: .none)
        defer { largeSession.disconnect() }

        let dst2 = try makeTempDir("large-bad")
        defer { try? FileManager.default.removeItem(at: dst2) }
        let entry2 = Entry(id: "large.bin", name: "large.bin", isFolder: false, bytes: Int64(largeData.count), date: Date(timeIntervalSince1970: 1_700_000_000))
        do {
            _ = try await Transfer.run(entry2, from: .webdav(largeSession, "/"), to: .local(dst2), move: false, hooks: TransferHooks())
            XCTFail("Expected DownloadChecksumMismatch for corrupted large file")
        } catch let err as DownloadChecksumMismatch {
            XCTAssertEqual(err.localizedDescription, "The copy of “large.bin” isn’t the same as the original. Nothing was changed.")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst2.appendingPathComponent("large.bin").path))
        XCTAssertEqual(largeServer.statRequests, 1)
    }

    func testDownloadVerifyReportsSourceChangedInsteadOfDamaged() async throws {
        let largeData = Data(repeating: 0x44, count: 4 * 1024 * 1024 + 32_768)
        let server = try FakeVerifyCompanion(offerSHA256: true, offerInlineSHA256: true)
        server.addFile("/changing.bin", data: largeData)
        server.changeSourceOnStat = true
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let dst = try makeTempDir("src-chg")
        defer { try? FileManager.default.removeItem(at: dst) }
        let entry = Entry(id: "changing.bin", name: "changing.bin", isFolder: false, bytes: Int64(largeData.count), date: Date(timeIntervalSince1970: 1_700_000_000))
        do {
            _ = try await Transfer.run(entry, from: .webdav(session, "/"), to: .local(dst), move: false, hooks: TransferHooks())
            XCTFail("Expected source-changed error")
        } catch {
            XCTAssertFalse(error is DownloadChecksumMismatch, "changed original must not report damaged")
            XCTAssertEqual(error.localizedDescription, "The source changed during download.")
        }
        XCTAssertEqual(server.capturedStatRoot, "STAMP-VER-1", "stat?sha256=1 must carry copyStamp")
        XCTAssertEqual(server.capturedStatRevision, String(repeating: "55", count: 32))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("changing.bin").path))
    }

    /// Build 83 (third review): while a move downloads, another file lies in the place of the original, and the original is back before
    /// the move removes it. The move must not save the other one and remove the original.
    func testAMoveNeverRemovesAFileThatIsNotTheOneItSaved() async throws {
        for (size, compares) in [(64_000, true), (64_000, false), (4 * 1024 * 1024 + 32_768, true)] {
            let original = Data(repeating: 0xA1, count: size)
            let server = try FakeVerifyCompanion(offerSHA256: true, offerInlineSHA256: true)
            server.addFile("/a.bin", data: original)
            server.otherWhileDownloading = Data(repeating: 0xB2, count: size)
            server.comparesVersionOfGet = compares
            defer { server.stop() }
            let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
            defer { session.disconnect() }
            let dst = try makeTempDir("other-\(size)-\(compares)")
            defer { try? FileManager.default.removeItem(at: dst) }
            let saved = dst.appendingPathComponent("a.bin")
            let entry = Entry(id: "a.bin", name: "a.bin", isFolder: false, bytes: Int64(size), date: Date(timeIntervalSince1970: 1_700_000_000))
            do {
                _ = try await Transfer.run(entry, from: .webdav(session, "/"), to: .local(dst), move: true, hooks: TransferHooks())
                XCTFail("\(size), \(compares): the move ended well with another file")
            } catch {
                XCTAssertEqual(error.localizedDescription, "The source changed during download.", "\(size), \(compares)")
            }
            XCTAssertEqual(server.deleteRequests, 0, "\(size), \(compares): the original was removed")
            XCTAssertTrue(server.hasFile("/a.bin"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path), "\(size), \(compares): the other file was saved")

            // The same move without the other file.
            server.otherWhileDownloading = nil
            let moved = try await Transfer.run(entry, from: .webdav(session, "/"), to: .local(dst), move: true, hooks: TransferHooks())
            XCTAssertTrue(moved)
            XCTAssertEqual(try Data(contentsOf: saved), original)
            XCTAssertFalse(server.hasFile("/a.bin"))
        }
    }

    func testDownloadWithoutSHA256OfferedWorksAsBefore() async throws {
        let payload = Data("legacy-no-sha".utf8)
        let server = try FakeVerifyCompanion(offerSHA256: false, offerInlineSHA256: false)
        server.addFile("/old.txt", data: payload)
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let dst = try makeTempDir("no-sha")
        defer { try? FileManager.default.removeItem(at: dst) }
        let entry = Entry(id: "old.txt", name: "old.txt", isFolder: false, bytes: Int64(payload.count), date: Date(timeIntervalSince1970: 1_700_000_000))
        let moved = try await Transfer.run(entry, from: .webdav(session, "/"), to: .local(dst), move: true, hooks: TransferHooks())
        XCTAssertTrue(moved)
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("old.txt")), payload)
        XCTAssertEqual(server.statRequests, 0)
        XCTAssertEqual(server.deleteRequests, 1, "PC without sha256 keeps previous move behavior")
    }

    /// Build 83 (review repair 5): a plus sign in a folder or file name is encoded as `%2B` in Companion API queries,
    /// so `C++` opens, copying `A+B.bin` (> 4 MiB) beside `A B.bin` verifies and stays, and moving deletes only `A+B.bin`.
    func testPlusSignInFolderAndFileNameListsCopiesVerifiedAndMovesOnlyMatchingFile() async throws {
        let server = try FakeVerifyCompanion(offerSHA256: true, offerInlineSHA256: true)
        server.plusAsSpaceInQuery = true
        let plusBytes = Data(repeating: 0x2B, count: 5 * 1024 * 1024)
        let spaceBytes = Data(repeating: 0x20, count: 5 * 1024 * 1024)
        server.addFile("/C++/A+B.bin", data: plusBytes)
        server.addFile("/C++/A B.bin", data: spaceBytes)
        defer { server.stop() }

        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        // 1. Open folder `C++` over `/_nx/v1/list?path=/C%2B%2B`.
        let rows = try await session.entries("/C++")
        XCTAssertEqual(rows.map(\.name).sorted(), ["A B.bin", "A+B.bin"])

        let dstDir = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b83-r5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dstDir) }
        // The row as the pane has it: a move compares its date with the PC's before it deletes the original.
        let entry = try XCTUnwrap(rows.first { $0.name == "A+B.bin" })

        // 2. Copy `A+B.bin` (> 4 MiB) next to `A B.bin`: SHA-256 verified against `A+B.bin`, file stays.
        let op = NXDiagnostics.newID()
        NXRunFacts.shared.begin(op, route: "usb", peerBuild: 83)
        let copied = try await NXDiagnostics.$operation.withValue(op) {
            try await Transfer.run(entry, from: .webdav(session, "/C++"), to: .local(dstDir), move: false, hooks: TransferHooks())
        }
        let facts = NXRunFacts.shared.finish(op)
        XCTAssertTrue(copied)
        XCTAssertTrue(facts.verified, "A+B.bin must verify against its own SHA-256, not A B.bin's")
        XCTAssertEqual(try Data(contentsOf: dstDir.appendingPathComponent("A+B.bin")), plusBytes)
        XCTAssertTrue(server.hasFile("/C++/A+B.bin"))
        XCTAssertTrue(server.hasFile("/C++/A B.bin"))

        // 3. Move `A+B.bin` into a fresh local folder: only `A+B.bin` is removed on the PC; `A B.bin` stays.
        let moveDir = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b83-r5-mv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: moveDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: moveDir) }
        let moved = try await Transfer.run(entry, from: .webdav(session, "/C++"), to: .local(moveDir), move: true, hooks: TransferHooks())
        XCTAssertTrue(moved)
        XCTAssertEqual(try Data(contentsOf: moveDir.appendingPathComponent("A+B.bin")), plusBytes)
        XCTAssertFalse(server.hasFile("/C++/A+B.bin"), "A+B.bin must be removed after a verified move")
        XCTAssertTrue(server.hasFile("/C++/A B.bin"), "A B.bin must remain untouched on the PC")
    }

    /// Build 83 (review repair 7): if fsync or close fails while saving a small (< 4 MiB) download,
    /// the download fails, no file is left at the destination, and a move keeps the original on the PC.
    func testSmallDownloadFsyncFailureFailsCopyAndKeepsOriginalOnMove() async throws {
        let server = try FakeVerifyCompanion(offerSHA256: true, offerInlineSHA256: true)
        let smallBytes = Data(repeating: 0x77, count: 64 * 1024)
        server.addFile("/small.bin", data: smallBytes)
        defer { server.stop() }

        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let dstDir = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b83-r7-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dstDir) }
        let entry = Entry(id: "small.bin", name: "small.bin", isFolder: false, bytes: Int64(smallBytes.count), date: nil)

        try await StreamingDownloadState.$flushForTests.withValue({ _ in
            errno = ENOSPC
            return -1
        }) {
            // 1. Copy fails and leaves no file at the destination.
            do {
                _ = try await Transfer.run(entry, from: .webdav(session, "/"), to: .local(dstDir), move: false, hooks: TransferHooks())
                XCTFail("small download copy must fail when fsync fails")
            } catch {
                // Expected disk failure.
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("small.bin").path),
                           "destination file must not remain after a failed fsync")

            // 2. Move fails, leaves no file at the destination, and keeps the original untouched on the PC.
            do {
                _ = try await Transfer.run(entry, from: .webdav(session, "/"), to: .local(dstDir), move: true, hooks: TransferHooks())
                XCTFail("small download move must fail when fsync fails")
            } catch {
                // Expected disk failure.
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("small.bin").path),
                           "destination file must not remain after a failed move fsync")
            XCTAssertEqual(server.deleteRequests, 0, "original must never be deleted when saving the download failed")
            XCTAssertTrue(server.hasFile("/small.bin"), "original on PC must stay intact")
        }
    }

    func testDownloadNoAnswerKeepsCopyWithVerifiedFalseAndMoveKeepsOriginal() async throws {
        let payload = Data("complete-but-no-stat-answer".utf8)
        let server = try FakeVerifyCompanion(offerSHA256: true, offerInlineSHA256: false)
        server.addFile("/doc.txt", data: payload)
        server.failStatWithNoAnswer = true
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        // 1. Copy succeeds with complete file, retried stat once, and records verified: false.
        let dstCopy = try makeTempDir("no-ans-copy")
        defer { try? FileManager.default.removeItem(at: dstCopy) }
        let op = NXDiagnostics.newID()
        NXRunFacts.shared.begin(op, route: "usb", peerBuild: 83)
        let entry = Entry(id: "doc.txt", name: "doc.txt", isFolder: false, bytes: Int64(payload.count), date: Date(timeIntervalSince1970: 1_700_000_000))
        let copied = try await NXDiagnostics.$operation.withValue(op) {
            try await Transfer.run(entry, from: .webdav(session, "/"), to: .local(dstCopy), move: false, hooks: TransferHooks())
        }
        let facts = NXRunFacts.shared.finish(op)
        XCTAssertTrue(copied)
        XCTAssertEqual(try Data(contentsOf: dstCopy.appendingPathComponent("doc.txt")), payload)
        XCTAssertGreaterThanOrEqual(server.statRequests, 2, "must try stat once more on no answer")
        XCTAssertFalse(facts.verified, "record must say verified: false when stat got no answer")

        // 2. Move keeps original on PC with today's exact removeSource sentence.
        let dstMove = try makeTempDir("no-ans-move")
        defer { try? FileManager.default.removeItem(at: dstMove) }
        do {
            _ = try await Transfer.run(entry, from: .webdav(session, "/"), to: .local(dstMove), move: true, hooks: TransferHooks())
            XCTFail("Move without checksum verification must keep original")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Copied, but could not verify every source item. The original was kept. Verify both locations.")
        }
        XCTAssertEqual(server.deleteRequests, 0, "original must not be deleted without equal checksum")
        XCTAssertTrue(server.hasFile("/doc.txt"))
    }

    func testMoveWithDifferentChecksumKeepsOriginalAndPublishesNothing() async throws {
        let payload = Data((0..<40_000).map { UInt8($0 & 0xFF) })
        let server = try FakeVerifyCompanion(offerSHA256: true, offerInlineSHA256: true)
        server.addFile("/move.bin", data: payload)
        server.corruptByteAtOffset = 12_345
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let dst = try makeTempDir("move-bad")
        defer { try? FileManager.default.removeItem(at: dst) }
        let entry = Entry(id: "move.bin", name: "move.bin", isFolder: false, bytes: Int64(payload.count), date: Date(timeIntervalSince1970: 1_700_000_000))
        do {
            _ = try await Transfer.run(entry, from: .webdav(session, "/"), to: .local(dst), move: true, hooks: TransferHooks())
            XCTFail("Expected DownloadChecksumMismatch on move")
        } catch let err as DownloadChecksumMismatch {
            XCTAssertEqual(err.localizedDescription, "The copy of “move.bin” isn’t the same as the original. Nothing was changed.")
        }
        XCTAssertEqual(server.deleteRequests, 0)
        XCTAssertTrue(server.hasFile("/move.bin"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("move.bin").path))
    }

    func testCancelDuringChecksumCalculationStopsPromptly() async throws {
        let largeData = Data(repeating: 0x7A, count: 4 * 1024 * 1024 + 16_384)
        let server = try FakeVerifyCompanion(offerSHA256: true, offerInlineSHA256: true)
        server.addFile("/slowhash.bin", data: largeData)
        server.delayStatSeconds = 5
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let dst = try makeTempDir("cancel-hash")
        defer { try? FileManager.default.removeItem(at: dst) }
        let meter = TransferMeter()
        let watcher = Task {
            let limit = Date().addingTimeInterval(10)
            while server.statRequests == 0 && Date() < limit {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            meter.cancel()
        }
        defer { watcher.cancel() }

        let entry = Entry(id: "slowhash.bin", name: "slowhash.bin", isFolder: false, bytes: Int64(largeData.count), date: Date(timeIntervalSince1970: 1_700_000_000))
        let start = Date()
        do {
            _ = try await Transfer.run(entry, from: .webdav(session, "/"), to: .local(dst), move: false, hooks: TransferHooks(meter: meter))
            XCTFail("Expected CancellationError while hashing")
        } catch is CancellationError {
            // Expected exact error.
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3.0, "cancel during checksum must stop immediately, not wait 5 s")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("slowhash.bin").path))
    }

    func testFolderOfSmallFilesVerifiesInlineWithoutStatAndPreviewSkipsVerify() async throws {
        let server = try FakeVerifyCompanion(offerSHA256: true, offerInlineSHA256: true)
        for i in 0..<5 {
            server.addFile("/Notes/f\(i).txt", data: Data("note-body-\(i)".utf8))
        }
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let dst = try makeTempDir("small-folder")
        defer { try? FileManager.default.removeItem(at: dst) }
        let op = NXDiagnostics.newID()
        NXRunFacts.shared.begin(op, route: "usb", peerBuild: 83)
        let folder = Entry(id: "Notes", name: "Notes", isFolder: true, bytes: nil, date: nil)
        let copied = try await NXDiagnostics.$operation.withValue(op) {
            try await Transfer.run(folder, from: .webdav(session, "/"), to: .local(dst), move: false, hooks: TransferHooks())
        }
        let facts = NXRunFacts.shared.finish(op)
        XCTAssertTrue(copied)
        XCTAssertTrue(facts.verified, "every small file in folder must be verified")
        XCTAssertEqual(server.inlineHeaderSeen, 5, "each small file gets its SHA-256 inline on GET")
        XCTAssertEqual(server.statRequests, 0, "small files must not double round trips with /stat")
        for i in 0..<5 {
            XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("Notes/f\(i).txt")), Data("note-body-\(i)".utf8))
        }

        // Opening/previewing/editing calls downloadFile with default verify: false -> no inline header, no stat.
        let preview = dst.appendingPathComponent("preview.txt")
        try await session.downloadFile(atPath: "/Notes/f0.txt", to: preview, knownSize: 11)
        XCTAssertEqual(server.inlineHeaderSeen, 5, "non-copy download must not ask for SHA-256")
        XCTAssertEqual(server.statRequests, 0)
    }
}


/// Build 83, part 3 (section 4): cable time estimate line on Wi-Fi and persisted route speeds.
final class Build83CableEstimateTests: XCTestCase {
    func testCableEstimateMatchesExactExampleAndRoundingRules() {
        var est = NXCableEstimate()
        // Exact work-order case: 3112 MB left at 2.35 MB/s with cable speed 33.7 MB/s -> "about 1 min 30 s".
        let line = est.update(way: .wifi, missingBytes: 3_112_000_000, currentSpeed: 2_350_000,
                              measuredSeconds: 10, cableSpeed: 33_700_000)
        XCTAssertEqual(line, "With the cable: about 1 min 30 s")

        // Rounding rules: nearest 10 s under 10 min, whole minutes from 10 min on.
        XCTAssertEqual(NXCableEstimate.durationText(4), "10 s")
        XCTAssertEqual(NXCableEstimate.durationText(44), "40 s")
        XCTAssertEqual(NXCableEstimate.durationText(92.34), "1 min 30 s")
        XCTAssertEqual(NXCableEstimate.durationText(120), "2 min")
        XCTAssertEqual(NXCableEstimate.durationText(596), "10 min")
        XCTAssertEqual(NXCableEstimate.durationText(625), "10 min")
        XCTAssertEqual(NXCableEstimate.durationText(640), "11 min")
        XCTAssertEqual(NXCableEstimate.durationText(3660), "1 h 1 min")
        XCTAssertEqual(NXCableEstimate.durationText(7200), "2 h")
    }

    func testCableEstimateHiddenWhenConditionsNotMetAndNoFlickerHysteresis() {
        // 1 min 50 s (110 s) left -> no line.
        var a = NXCableEstimate()
        XCTAssertNil(a.update(way: .wifi, missingBytes: 110_000_000, currentSpeed: 1_000_000,
                              measuredSeconds: 15, cableSpeed: 30_000_000))

        // Measured for less than 10 s -> no line.
        var b = NXCableEstimate()
        XCTAssertNil(b.update(way: .wifi, missingBytes: 500_000_000, currentSpeed: 1_000_000,
                              measuredSeconds: 9.9, cableSpeed: 30_000_000))

        // Cable speed unknown -> no line (never a guess).
        var c = NXCableEstimate()
        XCTAssertNil(c.update(way: .wifi, missingBytes: 500_000_000, currentSpeed: 1_000_000,
                              measuredSeconds: 15, cableSpeed: nil))

        // Cable only 2.5x faster -> no line.
        var d = NXCableEstimate()
        XCTAssertNil(d.update(way: .wifi, missingBytes: 500_000_000, currentSpeed: 2_000_000,
                              measuredSeconds: 15, cableSpeed: 5_000_000))

        // Already on the cable (or onPC / SMB / SFTP / WebDAV) -> no line.
        for way in [TransferWay.usb, .onPC, .smb, .sftp, .webdav] {
            var e = NXCableEstimate()
            XCTAssertNil(e.update(way: way, missingBytes: 3_112_000_000, currentSpeed: 2_350_000,
                                  measuredSeconds: 20, cableSpeed: 33_700_000))
        }

        // Hysteresis: once shown, stays while remaining is between 1 min and 2 min (even if ratio dips),
        // hides under 1 min or when way changes to cable.
        var h = NXCableEstimate()
        XCTAssertNotNil(h.update(way: .wifi, missingBytes: 300_000_000, currentSpeed: 2_000_000,
                                 measuredSeconds: 10, cableSpeed: 10_000_000))
        // 1 min 50 s left and 2.5x ratio -> stays visible, no flicker.
        XCTAssertEqual(h.update(way: .wifi, missingBytes: 220_000_000, currentSpeed: 2_000_000,
                                measuredSeconds: 20, cableSpeed: 5_000_000),
                       "With the cable: about 40 s")
        // 55 s left (< 1 min) -> hides.
        XCTAssertNil(h.update(way: .wifi, missingBytes: 110_000_000, currentSpeed: 2_000_000,
                              measuredSeconds: 30, cableSpeed: 10_000_000))
        // Show again, then plug in cable -> hides immediately.
        XCTAssertNotNil(h.update(way: .wifi, missingBytes: 300_000_000, currentSpeed: 2_000_000,
                                 measuredSeconds: 35, cableSpeed: 10_000_000))
        XCTAssertNil(h.update(way: .usb, missingBytes: 300_000_000, currentSpeed: 10_000_000,
                              measuredSeconds: 40, cableSpeed: 10_000_000))
    }

    func testRouteSpeedsPersistAcrossRestartFallBackDirectionAndClearOnForget() {
        let suiteName = "nx.b83.routespeeds.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let peer = String(repeating: "A4", count: 32)
        let otherPeer = String(repeating: "B5", count: 32)
        let store1 = NXRouteSpeeds(defaults: defaults)

        // Below 32 MB or below 2 s is ignored.
        store1.record(peerID: peer, route: .usb, direction: .toPC, bytes: 31_999_999, seconds: 5)
        store1.record(peerID: peer, route: .usb, direction: .toPC, bytes: 64_000_000, seconds: 1.9)
        XCTAssertNil(store1.cableSpeed(peerID: peer, direction: .toPC))

        // >= 32 MB and >= 2 s is saved with date and peer id only.
        let when = Date(timeIntervalSince1970: 1_760_000_000)
        store1.record(peerID: peer, route: .usb, direction: .toPC, bytes: 67_400_000, seconds: 2.0, now: when)
        store1.record(peerID: otherPeer, route: .usb, direction: .toIPhone, bytes: 80_000_000, seconds: 2.0, now: when)

        // Simulated app restart: new instance reading same UserDefaults.
        let store2 = NXRouteSpeeds(defaults: defaults)
        XCTAssertEqual(store2.speed(peerID: peer, route: .usb, direction: .toPC)?.date, when)
        XCTAssertEqual(store2.cableSpeed(peerID: peer, direction: .toPC) ?? 0, 33_700_000, accuracy: 1)
        // Opposite direction fallback when only toPC is known.
        XCTAssertEqual(store2.cableSpeed(peerID: peer, direction: .toIPhone) ?? 0, 33_700_000, accuracy: 1)
        // Once toIPhone is also known, same direction wins.
        store2.record(peerID: peer, route: .usb, direction: .toIPhone, bytes: 100_000_000, seconds: 2.0, now: when)
        XCTAssertEqual(store2.cableSpeed(peerID: peer, direction: .toIPhone) ?? 0, 50_000_000, accuracy: 1)
        XCTAssertEqual(store2.cableSpeed(peerID: peer, direction: .toPC) ?? 0, 33_700_000, accuracy: 1)

        // Forgetting the PC removes its speeds (including after restart) without touching other PCs.
        store2.forget(peerID: peer)
        let store3 = NXRouteSpeeds(defaults: defaults)
        XCTAssertNil(store3.cableSpeed(peerID: peer, direction: .toPC))
        XCTAssertNil(store3.cableSpeed(peerID: peer, direction: .toIPhone))
        XCTAssertEqual(store3.cableSpeed(peerID: otherPeer, direction: .toIPhone) ?? 0, 40_000_000, accuracy: 1)

        // Rule 6: piece timeouts are unchanged.
        XCTAssertEqual(NXPieceTimeout.seconds(pieceBytes: 4 * 1024 * 1024, connections: 4, speed: nil, attempt: 1), 12)
    }
}


/// Build 83, part 3 (section 5): iPhone diagnostic metrics, ring-buffer incidents, and privacy checks.
final class Build83DiagnosticsTests: MadeUpCableTestCase {
    func testIncidentsSaveSeparatelyCapAt20And16KBAndDeleteWithHistory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b83-s5-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        // Tiny normal log limit so normal records rotate, proving incidents in their own file are not pushed out.
        let diag = NXDiagnostics(directory: dir, limit: 2048)
        let op = NXDiagnostics.newID()

        for i in 0..<65 {
            diag.recordTick(id: op, bytes: Int64(i * 100_000), handedBytes: Int64(i * 120_000),
                            inFlight: 2, oldestMs: 500, pieceBytes: 524_288, connections: 2,
                            nowMs: Int64(1_760_000_000_000 + i * 1000))
        }
        for i in 0..<25 {
            let distinctOp = NXDiagnostics.newID()
            diag.recordIncident(i % 2 == 0 ? "stall_10s" : "retry", id: distinctOp)
        }
        // Flood normal events past 2x rotation limit.
        for i in 0..<60 {
            diag.progress(id: op, bytes: Int64(i * 10_000), total: 10_000_000, item: 1,
                          handedBytes: Int64(i * 12_000), inFlight: 2, oldestMs: 300,
                          timeoutMs: 12_000, pieceBytes: 524_288, connections: 2)
        }
        diag.pieceFailed(offset: 4_194_304, length: 524_288, received: 100_000, durationMs: 12_000,
                         attempt: 1, reason: "timed_out", id: op)
        diag.timing(NXTransferTiming(kind: .toPC, outcome: .done, transport: .wifi, prepMs: 100, xferMs: 5000,
                                     finalMs: 200, totalMs: 5300, bytes: 5_000_000, waits: 0,
                                     thermalStart: 0, thermalEnd: 0, maxWaitMs: 1400), id: op)

        let raw = try await diag.records()
        let lines = raw.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        let incidents = lines.filter { ($0["stage"] as? String) == "incident" }
        XCTAssertEqual(incidents.count, NXDiagnostics.maxIncidents, "must cap at 20 saved incidents")
        for inc in incidents {
            XCTAssertEqual(inc["schema"] as? Int, 72)
            let bytes = try JSONSerialization.data(withJSONObject: inc)
            XCTAssertLessThanOrEqual(bytes.count, NXDiagnostics.maxIncidentBytes)
        }
        XCTAssertTrue(lines.contains { ($0["stage"] as? String) == "progress" && ($0["handed_bytes"] as? NSNumber) != nil && ($0["in_flight"] as? NSNumber) != nil })
        XCTAssertTrue(lines.contains { ($0["stage"] as? String) == "piece_failed" && ($0["reason"] as? String) == "timed_out" })
        XCTAssertTrue(lines.contains { ($0["stage"] as? String) == "transfer_timing" && ($0["max_wait_ms"] as? NSNumber)?.int64Value == 1400 })

        // Deleting diagnostic records deletes incidents too.
        let incFile = dir.appendingPathComponent("incidents.jsonl")
        XCTAssertTrue(FileManager.default.fileExists(atPath: incFile.path))
        await diag.clearHistory()
        XCTAssertFalse(FileManager.default.fileExists(atPath: incFile.path), "clearHistory must remove incidents.jsonl")
    }

    func testTransferMeterTracksInFlightPiecesAndMaxWaitAndForwardsToParent() {
        let parent = TransferMeter()
        let meter = parent.cancellationOnly()
        parent.add(100, now: 10)
        meter.addHanded(500_000)
        let tok = meter.beginPiece(size: 524_288, timeout: 12, connections: 2, now: 11)
        let snap1 = parent.diagnosticSnapshot(now: 14)
        XCTAssertEqual(snap1.handedBytes, 500_000)
        XCTAssertEqual(snap1.inFlight, 1)
        XCTAssertEqual(snap1.oldestMs, 3000)
        XCTAssertEqual(snap1.timeoutMs, 12_000)
        XCTAssertEqual(snap1.pieceBytes, 524_288)
        XCTAssertEqual(snap1.connections, 2)
        XCTAssertEqual(snap1.currentWaitMs, 4000)
        meter.endPiece(tok)
        parent.add(200, now: 16)
        let snap2 = parent.diagnosticSnapshot(now: 17)
        XCTAssertEqual(snap2.inFlight, 0)
        XCTAssertEqual(snap2.maxWaitMs, 6000)
        XCTAssertEqual(meter.diagnosticSnapshot(now: 17).inFlight, 0, "child activePieces must also release on endPiece")
    }

    func testCleanPCRecordsAllowsIncidentUpTo16KBAndDropsLargeNonIncident() throws {
        let samples = (0..<60).map { [1_760_000_000_000 + $0 * 1000, $0 * 100_000, 100, 200, 2, 1000, 524_288] }
        let inc: [String: Any] = [
            "schema": 72, "component": "engine", "utc_ms": 1_760_000_060_000, "seq": 1,
            "stage": "incident", "operation": String(repeating: "a", count: 32),
            "data": ["reason": "stall_10s", "samples_count": 60, "samples": samples],
        ]
        let incData = try JSONSerialization.data(withJSONObject: inc)
        XCTAssertGreaterThan(incData.count, 2048, "incident fixture should exceed 2048 bytes to verify 16 KB cap")
        XCTAssertLessThan(incData.count, NXDiagnostics.maxIncidentBytes)

        var bigOther = inc
        bigOther["stage"] = "progress"
        let bigOtherData = try JSONSerialization.data(withJSONObject: bigOther)
        XCTAssertGreaterThan(bigOtherData.count, 2048)

        var input = Data()
        input.append(incData); input.append(10)
        input.append(bigOtherData); input.append(10)
        let cleaned = NXDiagnosticsReport.cleanPCRecords(input)
        let lines = cleaned.split(separator: 10)
        XCTAssertEqual(lines.count, 1, "must keep incident > 2 KB and drop non-incident > 2 KB")
        let kept = try JSONSerialization.jsonObject(with: Data(lines[0])) as? [String: Any]
        XCTAssertEqual(kept?["stage"] as? String, "incident")
        let dataObj = kept?["data"] as? [String: Any]
        XCTAssertEqual((dataObj?["samples"] as? [Any])?.count, 60)
    }

    func testRouteChangeTriggersIncident() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b83-s5-route-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let diag = NXDiagnostics(directory: dir)
        let op = NXDiagnostics.newID()
        NXRunFacts.shared.begin(op, route: "usb", peerBuild: 83)
        NXRunFacts.shared.route("wifi", id: op, diagnostics: diag)
        _ = NXRunFacts.shared.finish(op)
        let raw = try await diag.records()
        let lines = raw.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        XCTAssertTrue(lines.contains { ($0["stage"] as? String) == "incident" && ($0["reason"] as? String) == "route_changed" })
    }

    /// Build 83 (review repair 3, rule 6): taking the cable before the first byte is the starting route
    /// (no incident, 0 route changes, cable speed remembered). Switching in the middle still records the
    /// incident and does not remember the speed.
    func testRouteChosenBeforeFirstByteIsNoRouteChangeAndRemembersCableSpeed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b83-r3-route-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let diag = NXDiagnostics(directory: dir)
        let peer = String(repeating: "A5", count: 32)
        let root = String(repeating: "B6", count: 32)

        // 1. Folder starts on Wi-Fi, takes the cable before the first byte (both via router and with isolated diagnostics).
        let suite1 = "nx.b83.r3.speed1.\(UUID().uuidString)"
        let defaults1 = try XCTUnwrap(UserDefaults(suiteName: suite1))
        defer { defaults1.removePersistentDomain(forName: suite1) }
        let speeds1 = NXRouteSpeeds(defaults: defaults1)

        let op1 = NXDiagnostics.newID()
        NXRunFacts.shared.begin(op1, route: "wifi", peerBuild: 83)
        let meter1 = TransferMeter()
        meter1.setOperation(op1)
        // Exercise the real CompanionTransportRouter.preferCable with sameRun: false before first byte.
        let router = CompanionTransportRouter(grace: 0.05, wait: 0.2, pause: 10_000_000)
        let wifiFacts = CompanionRouteFacts(link: .wifi, supportsResumableSwitch: true, peerID: peer, rootID: root,
                                            rootStamp: "RUN-1", basePath: "/", pinnedCertSHA256: peer, trustedWithToken: true)
        let usbFacts = CompanionRouteFacts(link: .usb, supportsResumableSwitch: true, peerID: peer, rootID: root,
                                           rootStamp: "RUN-1", basePath: "/", pinnedCertSHA256: nil, trustedWithToken: false)
        let target = CompanionRouteTarget(
            facts: wifiFacts, sameRun: false, activeLink: { .wifi }, answers: { true },
            candidate: { link in
                guard link == .usb else { return nil }
                return CompanionRouteCandidate(facts: usbFacts, adopt: {}, drop: {})
            }
        )
        await NXDiagnostics.$operation.withValue(op1) {
            await router.preferCable(target)
        }
        // Also verify isolated diagnostics writes no route_changed incident before the first byte.
        NXRunFacts.shared.route("usb", beforeFirstByte: true, id: op1, diagnostics: diag)
        meter1.sending()
        let facts1 = NXRunFacts.shared.finish(op1)
        XCTAssertEqual(facts1.routeSeq, "usb")
        XCTAssertEqual(facts1.routeChanges, 0)

        let raw1 = try await diag.records()
        let rows1 = raw1.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        XCTAssertFalse(rows1.contains { ($0["stage"] as? String) == "incident" && ($0["reason"] as? String) == "route_changed" },
                       "choosing the cable before the first byte must not record a route_changed incident")

        TransferCenter.recordRouteSpeedIfEligible(
            terminal: "done", kind: .toPC, transport: .usb, runFacts: facts1,
            peerID: peer, direction: .toPC, bytes: 100_000_000, transferMs: 4_000, store: speeds1
        )
        let recorded = speeds1.cableSpeed(peerID: peer, direction: .toPC)
        XCTAssertNotNil(recorded, "cable speed must be remembered after a transfer that started on Wi-Fi and moved before byte 1")
        XCTAssertEqual(recorded ?? 0, 25_000_000, accuracy: 1_000)

        // 2. Same switch in the middle of a copy (after the first byte): counts as a route change,
        //    records route_changed, and is NOT remembered for cable speed.
        let suite2 = "nx.b83.r3.speed2.\(UUID().uuidString)"
        let defaults2 = try XCTUnwrap(UserDefaults(suiteName: suite2))
        defer { defaults2.removePersistentDomain(forName: suite2) }
        let speeds2 = NXRouteSpeeds(defaults: defaults2)

        let op2 = NXDiagnostics.newID()
        NXRunFacts.shared.begin(op2, route: "wifi", peerBuild: 83)
        let meter2 = TransferMeter()
        meter2.setOperation(op2)
        meter2.sending()
        // Even with beforeFirstByte: true (e.g. item 2 of a batch), hasBytes is now true so it IS a change of way.
        NXRunFacts.shared.route("usb", beforeFirstByte: true, id: op2, diagnostics: diag)
        let facts2 = NXRunFacts.shared.finish(op2)
        XCTAssertEqual(facts2.routeSeq, "wifi_usb")
        XCTAssertEqual(facts2.routeChanges, 1)

        let raw2 = try await diag.records()
        let rows2 = raw2.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        XCTAssertTrue(rows2.contains { ($0["stage"] as? String) == "incident" && ($0["reason"] as? String) == "route_changed" })

        TransferCenter.recordRouteSpeedIfEligible(
            terminal: "done", kind: .toPC, transport: .usb, runFacts: facts2,
            peerID: peer, direction: .toPC, bytes: 100_000_000, transferMs: 4_000, store: speeds2
        )
        XCTAssertNil(speeds2.cableSpeed(peerID: peer, direction: .toPC),
                     "a transfer that changed route mid-copy must not be remembered")
    }

    func testPieceFailureReasonMapsToFiveFixedWords() {
        XCTAssertEqual(WebDAVSession.pieceFailureReason(URLError(.timedOut), cancelled: false), "timed_out")
        XCTAssertEqual(WebDAVSession.pieceFailureReason(URLError(.networkConnectionLost), cancelled: false), "body_ended")
        XCTAssertEqual(WebDAVSession.pieceFailureReason(URLError(.notConnectedToInternet), cancelled: false), "route_lost")
        XCTAssertEqual(WebDAVSession.pieceFailureReason(POSIXError(.ENOSPC), cancelled: false), "disk")
        XCTAssertEqual(WebDAVSession.pieceFailureReason(CancellationError(), cancelled: true), "cancelled")
    }


    /// Build 83 (repair 2.3): four failures of one copy within 60 s produce one incident (the first);
    /// another copy at the same time gets its own; the same copy 61 s later gets a second.
    func testRepair23OneIncidentPerCopyWithin60sThenSecondAfter61s() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b83-r23-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let diag = NXDiagnostics(directory: dir)
        let opA = NXDiagnostics.newID()
        let opB = NXDiagnostics.newID()
        let t0: Int64 = 1_760_000_000_000

        // Four pieces fail at once on opA -> only the first writes an incident.
        XCTAssertTrue(diag.recordIncident("body_ended", id: opA, nowMs: t0))
        XCTAssertFalse(diag.recordIncident("timed_out", id: opA, nowMs: t0 + 10))
        XCTAssertFalse(diag.recordIncident("body_ended", id: opA, nowMs: t0 + 20))
        XCTAssertFalse(diag.recordIncident("cancelled", id: opA, nowMs: t0 + 500))

        // Concurrent copy opB gets its own incident immediately.
        XCTAssertTrue(diag.recordIncident("timed_out", id: opB, nowMs: t0 + 100))

        // Same copy opA 61 seconds later gets a second incident.
        XCTAssertTrue(diag.recordIncident("stall_10s", id: opA, nowMs: t0 + 61_000))

        let raw = try await diag.records()
        let incidents = raw.split(separator: 10)
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
            .filter { ($0["stage"] as? String) == "incident" }
        XCTAssertEqual(incidents.count, 3)
        XCTAssertEqual(incidents[0]["operation"] as? String, opA)
        XCTAssertEqual(incidents[0]["reason"] as? String, "body_ended")
        XCTAssertEqual(incidents[1]["operation"] as? String, opB)
        XCTAssertEqual(incidents[1]["reason"] as? String, "timed_out")
        XCTAssertEqual(incidents[2]["operation"] as? String, opA)
        XCTAssertEqual(incidents[2]["reason"] as? String, "stall_10s")
    }

    /// Build 83 (repair 2.4): 40 s at a question, 15 s comparing, 12 s between items add ZERO to maxWaitMs
    /// and trigger no stall; asking for a first piece with nothing for 11 s triggers a stall (>= 10_000 ms).
    func testRepair24WaitClockIgnoresPromptComparingAndBetweenItemsButCatchesFirstPieceStall() {
        let meter = TransferMeter()
        // Active transfer: 1 s between bytes.
        meter.sending(now: 10)
        meter.add(500_000, now: 11)
        XCTAssertEqual(meter.diagnosticSnapshot(now: 11).maxWaitMs, 1000)

        // 40 seconds at a conflict question -> pauseWaitClock stops the clock.
        meter.pauseWaitClock()
        let snapPrompt = meter.diagnosticSnapshot(now: 51)
        XCTAssertEqual(snapPrompt.currentWaitMs, 0)
        XCTAssertEqual(snapPrompt.maxWaitMs, 1000, "40 s at a question must not enter maxWaitMs")

        // 15 seconds of SHA-256 comparison -> setVerifying(true) stops the clock.
        meter.setVerifying(true)
        let snapVerify = meter.diagnosticSnapshot(now: 66)
        XCTAssertEqual(snapVerify.currentWaitMs, 0)
        XCTAssertEqual(snapVerify.maxWaitMs, 1000, "15 s of comparing must not enter maxWaitMs")
        meter.setVerifying(false)

        // 12 seconds between two items -> still paused until next piece or bytes start.
        let snapBetween = meter.diagnosticSnapshot(now: 78)
        XCTAssertEqual(snapBetween.currentWaitMs, 0)
        XCTAssertEqual(snapBetween.maxWaitMs, 1000, "12 s between items must not enter maxWaitMs")

        // Fresh download meter: asks for its first piece (byteTimes.first is still nil) and gets nothing for 11 s.
        let dlMeter = TransferMeter()
        _ = dlMeter.beginPiece(size: 524_288, timeout: 12, connections: 2, now: 100)
        XCTAssertNil(dlMeter.byteTimes.first, "no byte received yet")
        let snapStall = dlMeter.diagnosticSnapshot(now: 111)
        XCTAssertEqual(snapStall.currentWaitMs, 11_000, "11 s stall after requesting first piece must be caught")
        XCTAssertEqual(snapStall.maxWaitMs, 11_000)
    }

    /// Build 83 (repairs 2.5 & 2.6): upload failure omits `received`; download breaking after ~100 KB reports
    /// ~100 KB in `received`; HTTP 503 then 200 writes one `piece_failed` with `code: 503` and no `reason`;
    /// HTTP 507 writes `piece_failed` with `code: 507` and no `reason`.
    func testRepair25And26UploadOmitsReceivedDownloadReportsBytesAndHTTPCodesHaveNoReason() async throws {
        // ExplorerError with HTTP status returns nil from pieceFailureReason (not body_ended).
        XCTAssertNil(WebDAVSession.pieceFailureReason(ExplorerError("Full", status: 507), cancelled: false))
        XCTAssertNil(WebDAVSession.pieceFailureReason(ExplorerError("Busy", status: 503), cancelled: false))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b83-r2526-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let diag = NXDiagnostics(directory: dir)

        // Spin up a tiny local TCP server to test real URLSession upload drop, download drop after 100 KB, 503->200, and 507.
        final class MiniServer: @unchecked Sendable {
            private let lock = NSLock()
            private var fd: Int32 = -1
            private(set) var port: UInt16 = 0
            private var retry503Count = 0

            func start() throws -> UInt16 {
                let s = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                guard s >= 0 else { throw POSIXError(.EIO) }
                var one: Int32 = 1
                setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                addr.sin_port = 0
                let bindRes = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard bindRes == 0, Darwin.listen(s, 16) == 0 else { Darwin.close(s); throw POSIXError(.EIO) }
                var bound = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &bound) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(s, $0, &len) }
                }
                fd = s
                port = UInt16(bigEndian: bound.sin_port)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.loop() }
                return port
            }

            func stop() {
                let s = lock.withLock { let old = fd; fd = -1; return old }
                if s >= 0 { Darwin.close(s) }
            }

            private func writeAll(_ c: Int32, _ data: Data) {
                data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var sent = 0
                    while sent < data.count {
                        let n = Darwin.send(c, base.advanced(by: sent), data.count - sent, 0)
                        if n <= 0 { break }
                        sent += n
                    }
                }
            }

            private func loop() {
                while true {
                    let s = lock.withLock { fd }
                    guard s >= 0 else { return }
                    let c = Darwin.accept(s, nil, nil)
                    if c < 0 { return }
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.handle(c) }
                }
            }

            private func handle(_ c: Int32) {
                defer { Darwin.close(c) }
                let sep = Data("\r\n\r\n".utf8)
                var req = Data()
                var buf = [UInt8](repeating: 0, count: 8192)
                var headerEnd: Data.Index? = nil
                while headerEnd == nil {
                    let n = Darwin.recv(c, &buf, buf.count, 0)
                    guard n > 0 else { return }
                    req.append(contentsOf: buf[0..<n])
                    if let range = req.range(of: sep) {
                        headerEnd = range.upperBound
                    }
                    if req.count > 65_536 { return }
                }
                guard let bodyStart = headerEnd else { return }
                let headText = String(decoding: req[..<bodyStart], as: UTF8.self)
                let lines = headText.components(separatedBy: "\r\n")
                let parts = (lines.first ?? "").split(separator: " ")
                let method = parts.count > 0 ? String(parts[0]) : ""
                let path = parts.count > 1 ? String(parts[1]) : ""

                if path == "/drop-upload" {
                    // Close immediately to simulate a dropped upload connection.
                    return
                }

                // Read the entire request body (Content-Length) before responding so closing never resets the client.
                var contentLength = 0
                for line in lines.dropFirst() {
                    if let idx = line.firstIndex(of: ":") {
                        let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                        if k == "content-length" {
                            contentLength = Int(line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                    }
                }
                var receivedBody = req.count - bodyStart
                while receivedBody < contentLength {
                    let n = Darwin.recv(c, &buf, min(buf.count, contentLength - receivedBody), 0)
                    if n <= 0 { break }
                    receivedBody += n
                }

                if method == "OPTIONS" {
                    writeAll(c, Data("HTTP/1.1 200 OK\r\nDAV: 1, 2\r\nX-NewExplorer-Companion: 1\r\nX-NewExplorer-Version: 2.0.83\r\nX-NewExplorer-Capabilities: fast-list,range-download,chunked-upload\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                } else if path == "/_nx/v1/caps" {
                    let body = Data(#"{"protocol":1,"version":"2.0.83","hostname":"Test","root_name":"Root","peer_id":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","max_streams":2,"chunk_size":524288,"features":["fast-list","range-download","chunked-upload"]}"#.utf8)
                    writeAll(c, Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body)
                } else if path == "/drop-download" {
                    // Promise 500 KB, send 102,400 bytes, then drop connection.
                    let hdr = "HTTP/1.1 206 Partial Content\r\nContent-Length: 500000\r\nConnection: close\r\n\r\n"
                    writeAll(c, Data(hdr.utf8))
                    writeAll(c, Data(repeating: 0x41, count: 102_400))
                    return
                } else if path == "/retry-503" {
                    let attempt: Int = lock.withLock { retry503Count += 1; return retry503Count }
                    if attempt == 1 {
                        writeAll(c, Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbusy".utf8))
                    } else {
                        writeAll(c, Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".utf8))
                    }
                } else if path == "/full-507" {
                    writeAll(c, Data("HTTP/1.1 507 Insufficient Storage\r\nContent-Length: 4\r\nConnection: close\r\n\r\nfull".utf8))
                } else if path == "/refused-download-403" {
                    writeAll(c, Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 13\r\nConnection: close\r\n\r\naccess denied".utf8))
                }
                _ = Darwin.shutdown(c, SHUT_WR)
            }
        }

        let srv = MiniServer()
        let port = try srv.start()
        defer { srv.stop() }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let session = try await WebDAVSession.connect(url: base.absoluteString, link: .usb, auth: .none)
        defer { session.disconnect() }

        // 1. Upload failure omits `received`.
        let opUp = NXDiagnostics.newID()
        try await NXDiagnostics.$operation.withValue(opUp) {
            var req = URLRequest(url: base.appendingPathComponent("drop-upload"))
            req.httpMethod = "PUT"
            _ = try? await session.runChunkWithRetryForTests(
                maxAttempts: 1, offset: 0, pieceBytes: 16_384, isDownload: false,
                diagnostics: diag, request: req, uploadBody: Data(repeating: 7, count: 16_384)
            )
        }

        // 2. Download breaking after 102,400 bytes records ~100 KB in `received`.
        let opDn = NXDiagnostics.newID()
        try await NXDiagnostics.$operation.withValue(opDn) {
            var req = URLRequest(url: base.appendingPathComponent("drop-download"))
            req.httpMethod = "GET"
            _ = try? await session.runChunkWithRetryForTests(
                allowed: 200...206, maxAttempts: 1, offset: 0, pieceBytes: 500_000, isDownload: true,
                diagnostics: diag, request: req
            )
        }

        // 3. HTTP 503 then 200 records ONE piece_failed with code 503 and NO reason.
        let op503 = NXDiagnostics.newID()
        try await NXDiagnostics.$operation.withValue(op503) {
            var req = URLRequest(url: base.appendingPathComponent("retry-503"))
            req.httpMethod = "PUT"
            let (_, http) = try await session.runChunkWithRetryForTests(
                maxAttempts: 2, offset: 0, pieceBytes: 1024, isDownload: false,
                diagnostics: diag, request: req, uploadBody: Data(repeating: 1, count: 1024)
            )
            XCTAssertEqual(http.statusCode, 200)
        }

        // 4. HTTP 507 records ONE piece_failed with code 507 and NO reason.
        let op507 = NXDiagnostics.newID()
        try await NXDiagnostics.$operation.withValue(op507) {
            var req = URLRequest(url: base.appendingPathComponent("full-507"))
            req.httpMethod = "PUT"
            _ = try? await session.runChunkWithRetryForTests(
                maxAttempts: 1, offset: 0, pieceBytes: 1024, isDownload: false,
                diagnostics: diag, request: req, uploadBody: Data(repeating: 1, count: 1024)
            )
        }

        let raw = try await diag.records()
        let rows = raw.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        let pf = rows.filter { ($0["stage"] as? String) == "piece_failed" }

        let upRow = try XCTUnwrap(pf.first { ($0["operation"] as? String) == opUp })
        XCTAssertNil(upRow["received"], "upload piece_failed must omit unknown received")
        XCTAssertEqual(upRow["reason"] as? String, "body_ended")

        let dnRow = try XCTUnwrap(pf.first { ($0["operation"] as? String) == opDn })
        let dnRecv = (dnRow["received"] as? NSNumber)?.int64Value ?? -1
        XCTAssertGreaterThanOrEqual(dnRecv, 90_000, "download piece_failed must report real received bytes (~100 KB), got \(dnRecv)")
        XCTAssertLessThanOrEqual(dnRecv, 115_000)

        let r503 = pf.filter { ($0["operation"] as? String) == op503 }
        XCTAssertEqual(r503.count, 1, "503 then 200 must write exactly one piece_failed")
        XCTAssertEqual((r503[0]["code"] as? NSNumber)?.intValue, 503)
        XCTAssertNil(r503[0]["reason"], "HTTP 503 must have no connection reason")

        // 5. Refused download (HTTP 403 with body text) omits `received` (last points #12).
        let op403Dn = NXDiagnostics.newID()
        try await NXDiagnostics.$operation.withValue(op403Dn) {
            var req = URLRequest(url: base.appendingPathComponent("refused-download-403"))
            req.httpMethod = "GET"
            _ = try? await session.runChunkWithRetryForTests(
                allowed: 200...206, maxAttempts: 1, offset: 0, pieceBytes: 4096, isDownload: true,
                diagnostics: diag, request: req
            )
        }

        let raw2 = try await diag.records()
        let rows2 = raw2.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        let pf2 = rows2.filter { ($0["stage"] as? String) == "piece_failed" }

        let r507 = pf2.filter { ($0["operation"] as? String) == op507 }
        XCTAssertEqual(r507.count, 1)
        XCTAssertEqual((r507[0]["code"] as? NSNumber)?.intValue, 507)
        XCTAssertNil(r507[0]["reason"], "HTTP 507 must have no connection reason")

        let r403 = pf2.filter { ($0["operation"] as? String) == op403Dn }
        XCTAssertEqual(r403.count, 1)
        XCTAssertEqual((r403[0]["code"] as? NSNumber)?.intValue, 403)
        XCTAssertNil(r403[0]["reason"])
        XCTAssertNil(r403[0]["received"], "refused download must omit refusal text length from received")
    }

    // MARK: Last points #10

    func testLP10PieceFailureReasonClassifiesPOSIXErrorsAsConnectionOrDisk() {
        let cases: [(POSIXErrorCode, String)] = [
            (.ECONNRESET, "body_ended"),
            (.EPIPE, "body_ended"),
            (.ECONNABORTED, "body_ended"),
            (.ENOTCONN, "route_lost"),
            (.ENETDOWN, "route_lost"),
            (.ENETUNREACH, "route_lost"),
            (.EHOSTDOWN, "route_lost"),
            (.EHOSTUNREACH, "route_lost"),
            (.ETIMEDOUT, "timed_out"),
            (.ENOSPC, "disk"),
            (.EDQUOT, "disk"),
            (.EIO, "disk"),
            (.EROFS, "disk"),
        ]
        for (code, expected) in cases {
            XCTAssertEqual(WebDAVSession.pieceFailureReason(POSIXError(code), cancelled: false), expected,
                           "POSIXError(\(code)) must map to \(expected)")
            let nsErr = NSError(domain: NSPOSIXErrorDomain, code: Int(code.rawValue))
            XCTAssertEqual(WebDAVSession.pieceFailureReason(nsErr, cancelled: false), expected,
                           "NSError(NSPOSIXErrorDomain, \(code.rawValue)) must map to \(expected)")
        }
    }

    // MARK: Small fixes 3.2, 3.4, 3.5

    func testS32UnexpectedServerCancelledShowsVisibleErrorInsteadOfSilentCancel() async throws {
        let server = try FakeCopyCompanion(offerCopyV1: true)
        server.returnCancelledOnCopy = true
        server.addFolder("/src")
        server.addFolder("/dst")
        server.addFile("/src/a.bin", data: Data(repeating: 9, count: 100))
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let meter = TransferMeter()
        do {
            try await session.serverCopyFile(from: "/src/a.bin", to: "/dst/a.bin", replacing: false, expectedRevision: nil, knownSize: 100, meter: meter)
            XCTFail("Expected visible error when server reports cancelled without user Cancel")
        } catch is CancellationError {
            XCTFail("Unexpected server cancellation must not end silently as CancellationError")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    func testS34ServerCopyPollIntervalStepsDownAfter5sAnd60s() {
        XCTAssertEqual(WebDAVSession.serverCopyPollIntervalNs(elapsed: 0), 150_000_000)
        XCTAssertEqual(WebDAVSession.serverCopyPollIntervalNs(elapsed: 4.9), 150_000_000)
        XCTAssertEqual(WebDAVSession.serverCopyPollIntervalNs(elapsed: 5.0), 1_000_000_000)
        XCTAssertEqual(WebDAVSession.serverCopyPollIntervalNs(elapsed: 59.9), 1_000_000_000)
        XCTAssertEqual(WebDAVSession.serverCopyPollIntervalNs(elapsed: 60.0), 2_000_000_000)
        XCTAssertEqual(WebDAVSession.serverCopyPollIntervalNs(elapsed: 300.0), 2_000_000_000)
    }

    func testS35DownloadParallelChecksRevisionWhenStatGetsNoAnswer() async throws {
        // Large file (>= 4 MiB) uses downloadParallel. When stat?sha256=1 gets no answer and HEAD shows a changed revision,
        // it must fail with "The source changed during download." and publish nothing.
        let large = Data(repeating: 0x3C, count: 4_200_000)
        let server = try FakeVerifyCompanion(offerSHA256: true, offerInlineSHA256: true)
        server.addFile("/big.bin", data: large)
        server.failStatWithNoAnswer = true
        server.changeRevisionOnSecondHead = true
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try server.start())", link: .usb, auth: .none)
        defer { session.disconnect() }

        let dst = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: FileManager.default.temporaryDirectory, create: true)
        defer { try? FileManager.default.removeItem(at: dst) }
        let entry = Entry(id: "big.bin", name: "big.bin", isFolder: false, bytes: Int64(large.count), date: Date(timeIntervalSince1970: 1_700_000_000))
        do {
            _ = try await Transfer.run(entry, from: .webdav(session, "/"), to: .local(dst), move: false, hooks: TransferHooks())
            XCTFail("Expected source-changed error when HEAD shows changed revision after stat no-answer")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The source changed during download.")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("big.bin").path))
    }

}
