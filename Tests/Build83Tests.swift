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
        if let pinned = headers["x-nx-root"] {
            let current = lock.withLock { stamp }
            if pinned != current {
                send("409 Conflict", ["X-NX-Refusal: root-changed"], Data("Shared folder changed. Reconnect to the PC.".utf8))
                return
            }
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
            let size = lock.withLock { published["/existing.bin"]?.count ?? 0 }
            let json = #"{"entries":[{"name":"existing.bin","is_dir":false,"size":\#(size)}]}"#
            send("200 OK", ["Content-Type: application/json"], Data(json.utf8))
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
            let (all, rev, shouldRestart) = lock.withLock { () -> (Data, String, Bool) in
                rangeHits += 1
                let trig = restartAfterFirstRange && rangeHits == 1
                if trig {
                    restartAfterFirstRange = false
                    stamp = "STAMP-MID-DL"
                    revision = String(repeating: "33", count: 32)
                }
                return (fileBody, revision, trig)
            }
            let replyRev = shouldRestart ? String(repeating: "11", count: 32) : rev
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
            let triggerRestart: Bool = lock.withLock {
                if restartOnFirstUploadChunk {
                    restartOnFirstUploadChunk = false
                    stamp = "STAMP-MID-UL"
                    revision = String(repeating: "44", count: 32)
                    uploads.removeAll()
                    return true
                }
                return false
            }
            if triggerRestart {
                send("409 Conflict", ["X-NX-Refusal: root-changed"], Data("Shared folder changed. Reconnect to the PC.".utf8))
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
                guard let data = staged.removeValue(forKey: path), !dest.isEmpty else { return false }
                published[dest] = data
                return true
            }
            send(ok ? "201 Created" : "404 Not Found", [], Data())
            return
        }

        if method == "DELETE" {
            lock.withLock { _ = staged.removeValue(forKey: path) }
            send("204 No Content", [], Data())
            return
        }

        send("405 Method Not Allowed", [], Data())
    }
}

/// Build 83: the size of a copy's pieces over Wi-Fi (NX083-01) and the transfer bar (NX083-02). The real copy functions are tested in
/// Build38Tests (upload on a slow link) and Build58Tests (download with a piece that gets no answer).
final class Build83Tests: XCTestCase {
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
        let key = NXPieceMemory.key(peer: "pc-a", direction: "to_pc")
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
        let first = sizes(key: NXPieceMemory.key(peer: "pc-a", direction: "to_pc"), memory: memory)
        for _ in 0..<4 { answer(first, 0.5) }
        first.finish(now: 10)
        func start(_ peer: String?, _ direction: String) -> Int {
            sizes(key: NXPieceMemory.key(peer: peer, direction: direction), memory: memory, now: 11).cut(onWiFi: true).size
        }
        XCTAssertEqual(start("pc-a", "to_pc"), 256 * kib)
        XCTAssertEqual(start("pc-a", "to_iphone"), 128 * kib)
        XCTAssertEqual(start("pc-b", "to_pc"), 128 * kib)
        XCTAssertEqual(start(nil, "to_pc"), 128 * kib)
    }

    // MARK: 3. Fixed sizes

    func testOverTheCableEveryPieceKeepsThePlansSize() {
        let memory = NXPieceMemory()
        let key = NXPieceMemory.key(peer: "pc-a", direction: "to_pc")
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

    func testASizeFromAdvancedAndASpeedTestStayFixed() {
        func plan(_ source: String, trial: NXTuneProfile?) -> NXTunePlan {
            let job = NXTuneJob(peer: nil, route: .wifi, workload: .one, peerBuild: nil, trial: trial)
            return NXTunePlan(chunk: 2 * mib, workers: 4, budgeted: false, source: source, job: job, engine: .upload)
        }
        XCTAssertFalse(plan("default", trial: nil).hasFixedSize)
        XCTAssertTrue(plan("manual", trial: nil).hasFixedSize)
        XCTAssertTrue(plan("optimized", trial: nil).hasFixedSize)
        XCTAssertTrue(plan("default", trial: .standard).hasFixedSize, "a speed test, also with the usual size")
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
        let pc = try await WebDAVSession.connect(url: "http://127.0.0.1:\(companion.start())", auth: .none)
        let web = try await WebDAVSession.connect(url: "http://127.0.0.1:\(other.start())", auth: .none)
        defer { pc.disconnect(); web.disconnect() }
        let share = Location.share(try Share(host: "nas", share: "work", user: "amin", password: "pw"), "/")
        func way(_ origin: Location, _ destination: Location) -> TransferWay? {
            TransferCenter.way(origin: origin, destination: destination)()
        }
        XCTAssertEqual(way(.appFiles, .webdav(pc, "/")), .usb, "127.0.0.1 is the cable")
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
        let session = try await WebDAVSession.connect(url: url, auth: .none)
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
        let fresh = try await WebDAVSession.connect(url: url, auth: .none)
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
        let s1 = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port1)", auth: .none)
        defer { s1.disconnect() }
        otherFolder.restart(newStamp: "STAMP-2", rootID: .some(String(repeating: "CC", count: 32)))
        do {
            _ = try await s1.entries("/")
            XCTFail("another shared folder must be refused")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Shared folder changed. Reconnect to the PC.")
        }
        XCTAssertEqual(s1.activeRootStamp, "STAMP-1")
        let s1Other = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port1)", auth: .none)
        defer { s1Other.disconnect() }
        XCTAssertFalse(s1.sameServer(as: s1Other))

        // 2. Different PC (new peerID): today's message.
        let otherPC = try RestartingCompanion()
        let port2 = try otherPC.start()
        defer { otherPC.stop() }
        let s2 = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port2)", auth: .none)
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
        let s3 = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port3)", auth: .none)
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
        let dlSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(dlPort)", auth: .none)
        defer { dlSession.disconnect() }
        let dlOut = tmp.appendingPathComponent("b83-mid-dl-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dlOut) }
        do {
            try await dlSession.downloadFile(atPath: "/big.bin", to: dlOut, knownSize: Int64(5 * 1024 * 1024), mode: .auto)
            XCTFail("download must stop when PC restarts mid-copy")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Shared folder changed. Reconnect to the PC.")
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
        let ulSession = try await WebDAVSession.connect(url: "http://127.0.0.1:\(ulPort)", auth: .none)
        defer { ulSession.disconnect() }
        let ulSrc = tmp.appendingPathComponent("b83-mid-ul-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: ulSrc) }
        try Data(repeating: 0x33, count: 3 * 1024 * 1024).write(to: ulSrc)
        do {
            try await ulSession.uploadFile(at: ulSrc, toPath: "/existing.bin", replacing: true)
            XCTFail("upload must stop when PC restarts mid-copy")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Shared folder changed. Reconnect to the PC.")
        }
        XCTAssertEqual(ulServer.publishedData(at: "/existing.bin"), Data("original".utf8), "existing file must not be replaced")
        XCTAssertEqual(ulServer.publishedPaths, ["/existing.bin"], "no half file may appear under the real name")
        // Next action recovers cleanly.
        let ulSessionNames = try await ulSession.entries("/").map(\.name)
        XCTAssertEqual(ulSessionNames, ["existing.bin"])
        XCTAssertEqual(ulSession.activeRootStamp, "STAMP-MID-UL")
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
