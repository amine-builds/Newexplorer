import CryptoKit
import XCTest
@testable import Newexplorer

/// Build 75 (NX075-05): a transfer keeps going over Wi-Fi when the cable comes out, goes back to the
/// cable, and never moves to another PC or to a restarted Companion.
final class Build75RouteTests: XCTestCase {
    private let peer = String(repeating: "AB", count: 32)
    private let root = String(repeating: "CD", count: 32)

    private func facts(_ link: CompanionLink, peer: String? = nil, root: String? = nil, stamp: String = "RUN-1",
                       base: String = "/", switching: Bool = true, pin: String? = nil, trusted: Bool = true) -> CompanionRouteFacts {
        CompanionRouteFacts(link: link, supportsResumableSwitch: switching, peerID: peer ?? self.peer, rootID: root ?? self.root,
                            rootStamp: stamp, basePath: base,
                            pinnedCertSHA256: link == .wifi ? (pin ?? self.peer) : nil,
                            trustedWithToken: link == .wifi ? trusted : false)
    }

    /// Build 84: the way is what the session was opened with, and each one has its number in the record.
    func testEachWayHasItsIconAndItsNumber() {
        XCTAssertEqual(ConnectionIndicator.route(companionLink: .usb), .usb)
        XCTAssertEqual(ConnectionIndicator.route(companionLink: .wifi), .companionWiFi)
        XCTAssertEqual([CompanionLink.usb, .wifi, .away].map(\.recordNumber), [1, 2, 3])
        XCTAssertEqual([CompanionLink.usb, .wifi].map(\.rawValue), ["usb", "wifi"], "the words in saved data stay")
    }

    func testOnlyTheSamePCRunAndFolderMayCarryOn() {
        let usb = facts(.usb)
        XCTAssertEqual(CompanionTransportRouter.check(usb, facts(.wifi)), .same)
        XCTAssertEqual(CompanionTransportRouter.check(facts(.wifi), usb), .same)
        XCTAssertEqual(CompanionTransportRouter.check(usb, facts(.usb)), .same)
        // Build 84: only the cable does without the pinned certificate and the trust, no other way.
        XCTAssertEqual(CompanionTransportRouter.check(usb, facts(.away)), .other)
        XCTAssertEqual(CompanionTransportRouter.check(facts(.away), usb), .other)
        // The pin is written with colons and lower case on some saved PCs.
        let colons = stride(from: 0, to: 64, by: 2).map { i -> String in
            let start = peer.index(peer.startIndex, offsetBy: i)
            return String(peer[start..<peer.index(start, offsetBy: 2)]).lowercased()
        }.joined(separator: ":")
        XCTAssertEqual(CompanionTransportRouter.check(usb, facts(.wifi, pin: colons)), .same)

        let refused: [CompanionRouteFacts] = [
            facts(.wifi, peer: String(repeating: "EF", count: 32), pin: String(repeating: "EF", count: 32)), // another PC
            facts(.wifi, stamp: "RUN-2"),                         // NewExplorer Companion restarted
            facts(.wifi, root: String(repeating: "01", count: 32)), // another shared folder
            facts(.wifi, base: "/Other"),
            facts(.wifi, switching: false),                       // an older Companion
            facts(.wifi, pin: String(repeating: "99", count: 32)), // the Wi-Fi pin is not this PC's key
            facts(.wifi, trusted: false),                         // not trusted, or no Companion key
        ]
        for other in refused {
            XCTAssertEqual(CompanionTransportRouter.check(usb, other), .other, "\(other)")
        }
        var missing = facts(.usb)
        missing.peerID = nil
        XCTAssertEqual(CompanionTransportRouter.check(missing, facts(.wifi)), .other)
        missing = facts(.usb)
        missing.rootStamp = nil
        XCTAssertEqual(CompanionTransportRouter.check(missing, facts(.wifi)), .other)
    }

    /// Build 83 (review repair 1): `sameRun: false` accepts another mark from the same PC and shared folder,
    /// and refuses every other difference from `testOnlyTheSamePCRunAndFolderMayCarryOn`.
    func testCheckWithSameRunFalseAcceptsOnlyAnotherMarkAndRefusesEverythingElse() {
        let usb = facts(.usb)
        XCTAssertEqual(CompanionTransportRouter.check(usb, facts(.wifi, stamp: "RUN-2"), sameRun: false), .same)
        XCTAssertEqual(CompanionTransportRouter.check(facts(.wifi), facts(.usb, stamp: "RUN-2"), sameRun: false), .same)

        let stillRefused: [CompanionRouteFacts] = [
            facts(.wifi, peer: String(repeating: "EF", count: 32), stamp: "RUN-2", pin: String(repeating: "EF", count: 32)),
            facts(.wifi, root: String(repeating: "01", count: 32), stamp: "RUN-2"),
            facts(.wifi, stamp: "RUN-2", base: "/Other"),
            facts(.wifi, stamp: "RUN-2", switching: false),
            facts(.wifi, stamp: "RUN-2", pin: String(repeating: "99", count: 32)),
            facts(.wifi, stamp: "RUN-2", trusted: false),
            facts(.wifi, stamp: ""),
        ]
        for other in stillRefused {
            XCTAssertEqual(CompanionTransportRouter.check(usb, other, sameRun: false), .other, "\(other)")
        }
        var missing = facts(.usb)
        missing.peerID = nil
        XCTAssertEqual(CompanionTransportRouter.check(missing, facts(.wifi, stamp: "RUN-2"), sameRun: false), .other)
        missing = facts(.usb)
        missing.rootStamp = nil
        XCTAssertEqual(CompanionTransportRouter.check(missing, facts(.wifi, stamp: "RUN-2"), sameRun: false), .other)
    }

    /// Build 83 (review repair 1): a session whose cable detour is dead and whose PC restarted returns to its
    /// own address in under 5 s with the new mark; the same restart in the middle of an upload still stops.
    func testDeadCableDetourRecoversAfterRestartWithinFiveSecondsWhileRunningUploadStops() async throws {
        // Minimal loopback Companion supporting restart (new X-NX-Root stamp), blackhole mode (dead cable),
        // and chunked upload.
        final class RestartLoopbackPC: @unchecked Sendable {
            private let lock = NSLock()
            private var fd: Int32 = -1
            private var held: [Int32] = []
            let peerID = String(repeating: "A1", count: 32)
            let rootID = String(repeating: "B2", count: 32)
            var stamp = "STAMP-1"
            var files: [String: Data] = ["/existing.bin": Data("original".utf8)]
            var hangAll = false
            private var hungRequests = 0
            var restartOnFirstChunk = false
            private var chunksSeen = 0
            private var stepsInNewRun = 0
            private var received: [[Int]] = []
            /// What this PC says about a whole upload: the checksum of the file the test sends.
            var uploadSHA256 = ""

            func start() throws -> UInt16 {
                let s = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                var one: Int32 = 1
                setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                addr.sin_port = 0
                let rc = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard rc == 0, Darwin.listen(s, 32) == 0 else { Darwin.close(s); throw ExplorerError("bind failed") }
                var bound = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &bound) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(s, $0, &len) }
                }
                lock.withLock { fd = s }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    while let self {
                        let ls = self.lock.withLock { self.fd }
                        guard ls >= 0 else { return }
                        let c = Darwin.accept(ls, nil, nil)
                        if c < 0 { return }
                        DispatchQueue.global(qos: .userInitiated).async { self.handle(c) }
                    }
                }
                return UInt16(bigEndian: bound.sin_port)
            }

            func stop() {
                let (ls, conns) = lock.withLock { () -> (Int32, [Int32]) in
                    let f = fd; fd = -1
                    let h = held; held = []
                    return (f, h)
                }
                for c in conns { Darwin.close(c) }
                if ls >= 0 { Darwin.close(ls) }
            }

            func restart(_ newStamp: String) { lock.withLock { stamp = newStamp } }
            func setHangAll(_ on: Bool) { lock.withLock { hangAll = on } }
            func requestsWhileHung() -> Int { lock.withLock { hungRequests } }
            func chunksUploaded() -> Int { lock.withLock { chunksSeen } }
            /// Upload steps this PC took after it restarted in the middle of the upload. A Cancel of it doesn't count.
            func uploadStepsInNewRun() -> Int { lock.withLock { stepsInNewRun } }
            func file(_ path: String) -> Data? { lock.withLock { files[path] } }
            func put(_ path: String, _ data: Data) { lock.withLock { files[path] = data } }

            private func send(_ c: Int32, _ status: String, _ headers: [String] = [], _ body: Data = Data()) {
                var lines = ["HTTP/1.1 \(status)"] + headers
                lines.append("Content-Length: \(body.count)")
                lines.append("Connection: close")
                let raw = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
                raw.withUnsafeBytes { buf in
                    guard let base = buf.baseAddress else { return }
                    var off = 0
                    while off < raw.count {
                        let n = Darwin.send(c, base.advanced(by: off), raw.count - off, 0)
                        if n <= 0 { break }
                        off += n
                    }
                }
                _ = Darwin.shutdown(c, SHUT_WR)
            }

            private func handle(_ c: Int32) {
                let shouldHang: Bool = lock.withLock {
                    if hangAll {
                        hungRequests += 1
                        held.append(c)
                        return true
                    }
                    return false
                }
                if shouldHang { return }
                defer { Darwin.close(c) }
                let sep = Data("\r\n\r\n".utf8)
                var req = Data()
                var buf = [UInt8](repeating: 0, count: 8192)
                var bodyStart: Data.Index? = nil
                while bodyStart == nil {
                    let n = Darwin.recv(c, &buf, buf.count, 0)
                    guard n > 0 else { return }
                    req.append(contentsOf: buf[0..<n])
                    if let r = req.range(of: sep) { bodyStart = r.upperBound }
                    if req.count > 65_536 { return }
                }
                guard let startIdx = bodyStart else { return }
                let head = String(decoding: req[..<startIdx], as: UTF8.self)
                let lines = head.components(separatedBy: "\r\n")
                let parts = (lines.first ?? "").split(separator: " ")
                let method = parts.count > 0 ? String(parts[0]) : ""
                let target = parts.count > 1 ? String(parts[1]) : ""
                let path = URLComponents(string: "http://127.0.0.1" + target)?.path ?? target
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let idx = line.firstIndex(of: ":") {
                        headers[line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()] =
                            line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                    }
                }
                let contentLen = Int(headers["content-length"] ?? "") ?? 0
                var gotBody = req.count - startIdx
                while gotBody < contentLen {
                    let n = Darwin.recv(c, &buf, min(buf.count, contentLen - gotBody), 0)
                    if n <= 0 { break }
                    gotBody += n
                }

                let curStamp = lock.withLock { stamp }
                if method == "OPTIONS" {
                    send(c, "200 OK", [
                        "DAV: 1, 2",
                        "X-NewExplorer-Companion: 1",
                        "X-NewExplorer-Version: 2.0.83",
                        "X-NewExplorer-Capabilities: fast-list,range-download,chunked-upload,upload-v2,resumable-switch,dest-revision",
                        "X-NX-Root: \(curStamp)",
                        "X-NX-Peer-Id: \(peerID)",
                        "X-NX-Root-Id: \(rootID)",
                    ])
                    return
                }
                if path == "/_nx/v1/caps" {
                    let body = Data(#"{"protocol":1,"version":"2.0.83","hostname":"TestPC","root_name":"Shared","peer_id":"\#(peerID)","root_id":"\#(rootID)","max_streams":2,"chunk_size":1048576,"features":["fast-list","range-download","chunked-upload","upload-v2","resumable-switch","dest-revision"]}"#.utf8)
                    send(c, "200 OK", ["Content-Type: application/json", "X-NX-Root: \(curStamp)"], body)
                    return
                }
                if let pinned = headers["x-nx-root"], !pinned.isEmpty, pinned != curStamp {
                    send(c, "409 Conflict", ["X-NX-Refusal: root-changed"], Data("Shared folder changed.".utf8))
                    return
                }
                if method == "GET" && path == "/_nx/v1/list" {
                    let body = Data(#"{"entries":[{"name":"existing.bin","is_dir":false,"size":8}]}"#.utf8)
                    send(c, "200 OK", ["Content-Type: application/json"], body)
                    return
                }
                if path.hasPrefix("/_nx/v1/upload/"), method != "DELETE", curStamp == "STAMP-MID-UL" {
                    lock.withLock { stepsInNewRun += 1 }
                }
                // A PC that would take the rest of the upload: it says what it has, and a commit replaces the file.
                if method == "GET" && path.hasSuffix("/status") {
                    let body = Data(#"{"state":"open","expected_size":3145728,"received_ranges":\#(lock.withLock { received })}"#.utf8)
                    send(c, "200 OK", ["Content-Type: application/json"], body)
                    return
                }
                if method == "POST" && path.hasSuffix("/commit") {
                    lock.withLock { files["/existing.bin"] = Data("replaced".utf8) }
                    send(c, "200 OK", ["Content-Type: application/json"], Data(#"{"ok":true,"size":3145728,"sha256":"\#(uploadSHA256)"}"#.utf8))
                    return
                }
                if method == "POST" && path == "/_nx/v1/upload/init" {
                    lock.withLock { received = [] }
                    let body = Data(#"{"id":"0123456789abcdef0123456789abcdef","chunk_size":1048576,"max_streams":2}"#.utf8)
                    send(c, "200 OK", ["Content-Type: application/json"], body)
                    return
                }
                if method == "PUT" && path.hasPrefix("/_nx/v1/upload/") {
                    let offset = URLComponents(string: "http://127.0.0.1" + target)?.queryItems?.first { $0.name == "offset" }?.value
                    let trig: Bool = lock.withLock {
                        chunksSeen += 1
                        if restartOnFirstChunk {
                            restartOnFirstChunk = false
                            stamp = "STAMP-MID-UL"
                            return true
                        }
                        if let at = offset.flatMap({ Int($0) }), gotBody == contentLen { received.append([at, at + contentLen]) }
                        return false
                    }
                    if trig {
                        // Drop the connection right after restarting so upload enters settleRoute(sameRun: true).
                        return
                    }
                    send(c, "200 OK")
                    return
                }
                send(c, "200 OK")
            }
        }

        final class StubRouteSource: CompanionRouteSource, @unchecked Sendable {
            let liveURL: String
            let cableOut: Bool
            init(liveURL: String, cableOut: Bool) { self.liveURL = liveURL; self.cableOut = cableOut }
            func cableIsOut() -> Bool { cableOut }
            func session(_ link: CompanionLink, peerID: String) async -> WebDAVSession? {
                guard link == .wifi else { return nil }
                return try? await WebDAVSession.connect(url: liveURL, link: .wifi, auth: .token("KEY"), pinnedCertSHA256: peerID)
            }
            func trustedOverWiFi(_ session: WebDAVSession) async -> Bool { true }
        }

        let livePC = RestartLoopbackPC()
        let livePort = try livePC.start()
        defer { livePC.stop() }
        let liveURL = "http://127.0.0.1:\(livePort)"

        let cablePC = RestartLoopbackPC()
        let cablePort = try cablePC.start()
        defer { cablePC.stop() }
        let cableURL = "http://127.0.0.1:\(cablePort)"

        // Connect own session to livePC over Wi-Fi (with a key and the PC's certificate, as a saved PC has them), then detour
        // it onto a distinct cable session on cablePC.
        let session = try await WebDAVSession.connect(url: liveURL, link: .wifi, auth: .token("KEY"), pinnedCertSHA256: livePC.peerID)
        defer { session.disconnect() }
        let cableDetour = try await WebDAVSession.connect(url: cableURL, link: .usb, auth: .none)
        session.adoptRoute(cableDetour)
        XCTAssertEqual(session.activeLink, .usb, "detour must point at the cable session")
        XCTAssertEqual(session.activeRootStamp, "STAMP-1")

        // Pull the cable (cablePC hangs all traffic) and restart the PC on livePC with STAMP-2.
        cablePC.setHangAll(true)
        livePC.restart("STAMP-2")
        let previousSource = CompanionTransportRouter.source
        CompanionTransportRouter.source = StubRouteSource(liveURL: liveURL, cableOut: true)
        defer { CompanionTransportRouter.source = previousSource }

        // 1. Folder listing leaves dead cable without sending a single request to it, returns over own address
        //    in under 5 s, and adopts STAMP-2.
        let t0 = ProcessInfo.processInfo.systemUptime
        let names = try await session.entries("/").map(\.name)
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        XCTAssertEqual(names, ["existing.bin"])
        XCTAssertLessThan(elapsed, 5.0, "dead cable recovery must finish in under 5 s")
        XCTAssertEqual(session.activeRootStamp, "STAMP-2")
        XCTAssertEqual(session.activeLink, .wifi)
        XCTAssertEqual(cablePC.requestsWhileHung(), 0, "no request may enter a dead cable")

        // 2. Same restart in the middle of an upload stops and leaves the PC's file intact. Before that: this PC takes a whole
        //    upload, so an upload that went on after the restart would end well.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("b83-r1-ul-\(UUID().uuidString).bin")
        let payload = Data(repeating: 0x42, count: 3 * 1024 * 1024)
        try payload.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        livePC.uploadSHA256 = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        try await session.uploadFile(at: tmp, toPath: "/existing.bin", replacing: true)
        XCTAssertEqual(livePC.file("/existing.bin"), Data("replaced".utf8))
        livePC.put("/existing.bin", Data("original".utf8))
        let chunksBefore = livePC.chunksUploaded()
        livePC.restartOnFirstChunk = true
        do {
            try await session.uploadFile(at: tmp, toPath: "/existing.bin", replacing: true)
            XCTFail("upload must stop when PC restarts mid-upload")
        } catch {
            // The text depends on which piece notices the restart first. An upload that went on would have ended well here.
            XCTAssertFalse(error is TransferUncertain, "nothing was replaced, and the app knows it")
        }
        XCTAssertGreaterThan(livePC.chunksUploaded(), chunksBefore)
        XCTAssertEqual(livePC.uploadStepsInNewRun(), 0, "the started PC must get nothing of the old upload")
        XCTAssertEqual(livePC.file("/existing.bin"), Data("original".utf8), "existing file on PC must remain untouched")
    }

    /// Build 83 (second review): a request for one PC waits at the proxy while the cable goes to another PC. The second
    /// PC gets nothing of it.
    @MainActor func testARequestForOnePCNeverGoesIntoTheCableOfAnotherPC() async throws {
        let bridge = USBBridgeService.shared
        bridge.stop()
        try bridge.start(iphonePort: 0, reversePort: 0)
        defer { bridge.stop() }
        let pcA = String(repeating: "A1", count: 32), pcB = String(repeating: "B2", count: 32)

        func dial(_ port: UInt16) throws -> Int32 {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = port.bigEndian
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard fd >= 0, rc == 0 else { Darwin.close(fd); throw ExplorerError("connect failed") }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var limit = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            return fd
        }
        func say(_ text: String, _ fd: Int32) { _ = text.withCString { Darwin.send(fd, $0, strlen($0), 0) } }
        /// The cable goes into a PC: one waiting connection with its greeting.
        func plugIn(_ pc: String) throws -> Int32 {
            let fd = try dial(bridge.reversePort)
            say("NX-REV 2 \(Data("PC".utf8).base64EncodedString()) TEST \(pc) -\r\n", fd)
            return fd
        }
        func wait(for done: () -> Bool) async throws {
            for _ in 0..<150 where !done() { try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertTrue(done())
        }

        // The cable of the first PC comes out, and a request for it waits.
        let first = try plugIn(pcA)
        try await wait { bridge.connectedPeer?.fingerprint == pcA }
        Darwin.close(first)
        let request = try dial(bridge.localProxyPort)
        defer { Darwin.close(request) }
        say("GET / HTTP/1.1\r\n\r\n", request)
        try await Task.sleep(nanoseconds: 300_000_000)
        // Now it goes into the second PC. This is everything that PC gets until its connection ends, or for five seconds.
        let second = try plugIn(pcB)
        defer { Darwin.close(second) }
        let got: Data = await Task.detached {
            var all = Data(), buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.recv(second, &buf, buf.count, 0)
                guard n > 0 else { return all }
                all.append(contentsOf: buf[0..<n])
            }
        }.value
        // Build 84: each PC has its own entrance, so its connection stays, and the app asks it for its version there.
        XCTAssertFalse(String(decoding: got, as: UTF8.self).contains("GET / "), "no request for the first PC")

        let third = try plugIn(pcB)
        defer { Darwin.close(third) }
        try await wait { USBBridgeService.cableGoesToAnotherPC(than: pcA) }
        XCTAssertFalse(USBBridgeService.cableGoesToAnotherPC(than: pcB))
        XCTAssertFalse(USBBridgeService.cableGoesToAnotherPC(than: nil), "a PC without a certificate is asked as before")
    }

    /// Build 83 (review repair 2): when the cable goes in, every idle open folder of this PC moves to the cable
    /// (without touching another PC or a busy transfer); when the cable goes out, they return to Wi-Fi and only
    /// the Wi-Fi icon stays lit.
    func testCableConnectMovesBothFoldersOfThisPCNotAnotherPCAndCableOutReturnsToWiFi() async {
        final class FakeFolder: @unchecked Sendable {
            private let lock = NSLock()
            let router = CompanionTransportRouter(grace: 0.05, wait: 0.2, pause: 10_000_000)
            let peer: String
            let root: String
            var link: CompanionLink
            var stamp: String
            var busy: Bool
            var usbProbes = 0

            init(peer: String, root: String, link: CompanionLink = .wifi, stamp: String = "RUN-1", busy: Bool = false) {
                self.peer = peer
                self.root = root
                self.link = link
                self.stamp = stamp
                self.busy = busy
            }

            func currentLink() -> CompanionLink { lock.withLock { link } }
            func currentStamp() -> String { lock.withLock { stamp } }
            func isBusy() -> Bool { lock.withLock { busy } }
            func probes() -> Int { lock.withLock { usbProbes } }

            func item(cableStamp: @escaping @Sendable () -> String,
                      wifiStamp: @escaping @Sendable () -> String) -> CompanionTransportRouter.RouteSyncItem {
                CompanionTransportRouter.RouteSyncItem(
                    router: router,
                    peerID: peer,
                    isBusy: { self.isBusy() },
                    activeLink: { self.currentLink() },
                    makeTarget: {
                        let (curLink, curStamp) = self.lock.withLock { (self.link, self.stamp) }
                        let f = CompanionRouteFacts(link: curLink, supportsResumableSwitch: true,
                                                    peerID: self.peer, rootID: self.root, rootStamp: curStamp,
                                                    basePath: "/", pinnedCertSHA256: self.peer, trustedWithToken: true)
                        return CompanionRouteTarget(
                            facts: f,
                            sameRun: false,
                            activeLink: { self.currentLink() },
                            answers: { false },
                            candidate: { link in
                                if link == .usb { self.lock.withLock { self.usbProbes += 1 } }
                                let nextStamp = link == .usb ? cableStamp() : wifiStamp()
                                let nextFacts = CompanionRouteFacts(link: link, supportsResumableSwitch: true,
                                                                    peerID: self.peer, rootID: self.root, rootStamp: nextStamp,
                                                                    basePath: "/", pinnedCertSHA256: self.peer, trustedWithToken: true)
                                return CompanionRouteCandidate(
                                    facts: nextFacts,
                                    adopt: { self.lock.withLock { self.link = link; self.stamp = nextStamp } },
                                    drop: {}
                                )
                            }
                        )
                    }
                )
            }
        }

        let peerA = String(repeating: "AB", count: 32)
        let peerB = String(repeating: "CD", count: 32)
        let rootA = String(repeating: "12", count: 32)
        let rootB = String(repeating: "34", count: 32)

        let pcAFolder1 = FakeFolder(peer: peerA, root: rootA)
        let pcAFolder2 = FakeFolder(peer: peerA, root: rootA)
        let pcABusy = FakeFolder(peer: peerA, root: rootA, busy: true)
        let pcBFolder = FakeFolder(peer: peerB, root: rootB)

        let items = [
            pcAFolder1.item(cableStamp: { "RUN-2" }, wifiStamp: { "RUN-3" }),
            pcAFolder2.item(cableStamp: { "RUN-2" }, wifiStamp: { "RUN-3" }),
            pcABusy.item(cableStamp: { "RUN-2" }, wifiStamp: { "RUN-3" }),
            pcBFolder.item(cableStamp: { "RUN-2" }, wifiStamp: { "RUN-3" }),
        ]

        // 1. Cable plugs in to PC A: both idle folders of PC A move to USB; PC B and busy folder stay on Wi-Fi.
        await CompanionTransportRouter.syncTargets(items, cableReady: true, cablePeerID: peerA)
        XCTAssertEqual(pcAFolder1.currentLink(), .usb)
        XCTAssertEqual(pcAFolder2.currentLink(), .usb)
        XCTAssertEqual(pcAFolder1.currentStamp(), "RUN-2")
        XCTAssertEqual(pcAFolder2.currentStamp(), "RUN-2")
        XCTAssertEqual(pcBFolder.currentLink(), .wifi, "a folder of another PC must not move")
        XCTAssertEqual(pcBFolder.probes(), 0, "another PC must not even be probed over the cable")
        XCTAssertEqual(pcABusy.currentLink(), .wifi, "a running copy or film changes only at a piece boundary")

        // With PC A's two folders both on USB, only USB is green (not both USB and Wi-Fi).
        let routesOnCable = ConnectionIndicator.routes(
            usbConnected: true, wifiLinkReady: true,
            paneRoutes: [pcAFolder1.currentLink() == .usb ? .usb : .companionWiFi,
                         pcAFolder2.currentLink() == .usb ? .usb : .companionWiFi]
        )
        let activeOnCable = ConnectionIndicator.activeRoutes(
            routes: routesOnCable,
            visiblePaneRoutes: [pcAFolder1.currentLink() == .usb ? .usb : .companionWiFi,
                                pcAFolder2.currentLink() == .usb ? .usb : .companionWiFi]
        )
        XCTAssertEqual(routesOnCable, [.usb, .companionWiFi])
        XCTAssertEqual(activeOnCable, [.usb])

        // 2. Cable goes out: both folders of PC A return to Wi-Fi in the background with the new mark;
        //    only the Wi-Fi icon is left, and it is green.
        await CompanionTransportRouter.syncTargets(items, cableReady: false, cablePeerID: nil)
        XCTAssertEqual(pcAFolder1.currentLink(), .wifi)
        XCTAssertEqual(pcAFolder2.currentLink(), .wifi)
        XCTAssertEqual(pcAFolder1.currentStamp(), "RUN-3")
        XCTAssertEqual(pcAFolder2.currentStamp(), "RUN-3")
        XCTAssertEqual(pcBFolder.currentLink(), .wifi)

        let routesAfterPull = ConnectionIndicator.routes(
            usbConnected: false, wifiLinkReady: true,
            paneRoutes: [pcAFolder1.currentLink() == .usb ? .usb : .companionWiFi,
                         pcAFolder2.currentLink() == .usb ? .usb : .companionWiFi]
        )
        let activeAfterPull = ConnectionIndicator.activeRoutes(
            routes: routesAfterPull,
            visiblePaneRoutes: [pcAFolder1.currentLink() == .usb ? .usb : .companionWiFi,
                                pcAFolder2.currentLink() == .usb ? .usb : .companionWiFi]
        )
        XCTAssertEqual(routesAfterPull, [.companionWiFi])
        XCTAssertEqual(activeAfterPull, [.companionWiFi])
        XCTAssertEqual(ConnectionIndicator.glyph(routesAfterPull, active: activeAfterPull), .wifi)
        XCTAssertEqual(ConnectionIndicator.glyph(routesAfterPull, active: activeAfterPull).tint, .green)
    }
    func testARequestMovesToTheOtherRouteWithItsKey() throws {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:52001/Docs/a%20b.txt?x=1")!)
        req.httpMethod = "MOVE"
        req.setValue("Bearer cable", forHTTPHeaderField: "Authorization")
        req.setValue("http://127.0.0.1:52001/Docs/c.txt", forHTTPHeaderField: "Destination")
        req.setValue("RUN-1", forHTTPHeaderField: "X-NX-Root")
        let moved = WebDAVSession.pointed(req, to: URL(string: "https://192.168.1.20:8443")!, auth: .token("wifi"))
        XCTAssertEqual(moved.url?.absoluteString, "https://192.168.1.20:8443/Docs/a%20b.txt?x=1")
        XCTAssertEqual(moved.value(forHTTPHeaderField: "Destination"), "https://192.168.1.20:8443/Docs/c.txt")
        XCTAssertEqual(moved.value(forHTTPHeaderField: "Authorization"), WebDAVAuth.token("wifi").authorizationHeader)
        XCTAssertEqual(moved.value(forHTTPHeaderField: "X-NX-Root"), "RUN-1")
        XCTAssertEqual(moved.httpMethod, "MOVE")
    }

    /// The cable comes back within the grace: nothing moves.
    func testABriefDropStaysOnTheCable() async throws {
        let fake = FakeRoute(facts(.usb), answersAfter: 2)
        fake.offer(.wifi, facts(.wifi))
        try await quickRouter().settle(fake.target, meter: nil)
        XCTAssertEqual(fake.link, .usb)
        XCTAssertEqual(fake.adopted, [])
    }

    func testTheCableStaysOutSoWiFiCarriesOnThenTheCableReturns() async throws {
        let fake = FakeRoute(facts(.usb))
        fake.offer(.wifi, facts(.wifi))
        let router = quickRouter()
        let meter = TransferMeter()
        try await router.settle(fake.target, meter: meter)
        XCTAssertEqual(fake.link, .wifi)
        XCTAssertEqual(fake.adopted, [.wifi])
        XCTAssertFalse(meter.isReconnecting)
        // At a piece boundary the cable is taken back once it is the same PC again.
        await router.preferCable(fake.target)
        XCTAssertEqual(fake.link, .wifi, "no cable yet")
        fake.offer(.usb, facts(.usb))
        await router.preferCable(fake.target)
        XCTAssertEqual(fake.link, .usb)
        XCTAssertEqual(fake.adopted, [.wifi, .usb])
    }

    /// Build 85: Wi-Fi was chosen by hand while the cable is in. Nothing goes back to the cable, until the choice ends.
    func testB85AChosenWiFiStaysUntilTheCableIsChosen() async throws {
        let fake = FakeRoute(facts(.wifi)), chosen = ChosenWay()
        fake.offer(.usb, facts(.usb))
        var target = fake.target
        target.wantsWiFi = { chosen.wantsWiFi(self.peer) }
        let router = quickRouter()
        chosen.choose(.wifi, for: peer)
        await router.preferCable(target)
        XCTAssertEqual(fake.link, .wifi)
        chosen.choose(.usb, for: peer)
        await router.preferCable(target)
        XCTAssertEqual(fake.link, .usb)
        chosen.choose(.wifi, for: peer)
        XCTAssertFalse(chosen.wantsWiFi(String(repeating: "C3", count: 32)), "only this PC")
        XCTAssertFalse(chosen.wantsWiFi(nil))
        chosen.cableIsOut()
        XCTAssertFalse(chosen.wantsWiFi(peer), "the next cable counts first again")
    }

    /// Build 85: a copy on the cable goes over at once when Wi-Fi was chosen, and it goes on over the cable when that Wi-Fi breaks.
    func testB85ACopyNeverWaitsBecauseOfTheChoice() async throws {
        let out = FakeRoute(facts(.usb))
        out.offer(.wifi, facts(.wifi))
        out.offer(.usb, facts(.usb))
        var target = out.target
        target.wantsWiFi = { true }
        let slow = CompanionTransportRouter(grace: 5, wait: 5, pause: 10_000_000), began = Date()
        try await slow.settle(target, meter: nil)
        XCTAssertEqual(out.adopted, [.wifi], "Wi-Fi first, and without the cable's grace")

        let broken = FakeRoute(facts(.wifi)), ended = Flag()
        broken.offer(.usb, facts(.usb))
        target = broken.target
        target.wantsWiFi = { true }
        target.wiFiBroke = { ended.set() }
        try await slow.settle(target, meter: nil)
        XCTAssertEqual(broken.adopted, [.usb])
        XCTAssertTrue(ended.isSet, "the choice ends with the Wi-Fi")
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
    }

    /// Build 85: a tap on the other way. It counts only once that way has answered; a no leaves everything as it is.
    @MainActor func testB85ASwitchThatFailsChangesNothing() async {
        let chosen = ChosenWay()
        var works = false, seen: [WaySwitch.Try?] = []
        var ways: WaySwitch!
        ways = WaySwitch(chosen: chosen, showsNo: 0.05, reach: { _ in
            seen.append(ways.trying)
            // A second tap while it is still trying does nothing.
            let second = await ways.choose(.init(pc: self.peer, link: .usb))
            XCTAssertFalse(second)
            return works
        })
        let toWiFi = WaySwitch.Try(pc: peer, link: .wifi, otherStays: true)
        let first = await ways.choose(toWiFi)
        XCTAssertFalse(first)
        XCTAssertEqual(seen, [toWiFi])
        XCTAssertNil(ways.trying)
        XCTAssertEqual(ways.no?.words, "Wi-Fi didn’t answer. The cable stays in use. Copies go on.")
        XCTAssertEqual([ways.failures, ways.switched], [1, 0])
        XCTAssertFalse(chosen.wantsWiFi(peer))
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(ways.no, "the red one goes by itself")
        works = true
        let second = await ways.choose(toWiFi)
        XCTAssertTrue(second)
        XCTAssertTrue(chosen.wantsWiFi(peer))
        XCTAssertEqual([ways.failures, ways.switched], [1, 1])
        XCTAssertEqual(WaySwitch.tryingWords(toWiFi), "Connecting over Wi-Fi… The cable stays in use until it works.")
        XCTAssertEqual(WaySwitch.tryingWords(.init(pc: peer, link: .usb)), "Connecting over the cable…")
    }

    /// Build 85: Connect without a cable is no choice for Wi-Fi. The cable that is plugged in afterwards is used by itself, as before.
    @MainActor
    func testB85ConnectWithoutACableDoesNotKeepWiFi() async {
        let chosen = ChosenWay(), ways = WaySwitch(chosen: chosen, showsNo: 0.05, reach: { _ in true })
        let connected = await ways.choose(.init(pc: peer, link: .wifi))
        XCTAssertTrue(connected)
        XCTAssertFalse(chosen.wantsWiFi(peer), "nobody chose Wi-Fi over a cable")
        let switched = await ways.choose(.init(pc: peer, link: .wifi, otherStays: true))
        XCTAssertTrue(switched)
        XCTAssertTrue(chosen.wantsWiFi(peer), "with the cable in it is a choice")
        let back = await ways.choose(.init(pc: peer, link: .usb, otherStays: true))
        XCTAssertTrue(back)
        XCTAssertFalse(chosen.wantsWiFi(peer))
    }

    func testLookingForTheCableIsLimited() async {
        let router = quickRouter()
        let first = await router.mayLookForCable(now: 100)
        await router.cableLookDone(now: 100)
        let soon = await router.mayLookForCable(now: 101)
        let later = await router.mayLookForCable(now: 100 + CompanionTransportRouter.cableLookInterval)
        XCTAssertTrue(first)
        XCTAssertFalse(soon)
        XCTAssertTrue(later)
    }

    /// Build 75 review (FIX-01): a slow look for the cable (8 s on a dead cable) is not started again by the
    /// next piece; the next look waits the full interval from the end of the slow one.
    func testASlowCableLookIsNotRepeatedUntilTheIntervalAfterItEnds() async {
        let router = quickRouter()
        let first = await router.mayLookForCable(now: 100)
        let whileLooking = await router.mayLookForCable(now: 106)
        await router.cableLookDone(now: 108)
        let justAfter = await router.mayLookForCable(now: 110)
        let later = await router.mayLookForCable(now: 108 + CompanionTransportRouter.cableLookInterval)
        XCTAssertTrue(first)
        XCTAssertFalse(whileLooking, "never two looks at once")
        XCTAssertFalse(justAfter, "the interval counts from the end of the slow look")
        XCTAssertTrue(later)
    }

    /// Build 75 review (FIX-01): with no live connection from the PC waiting on the cable, the cable is not
    /// tried at all (no 8-second wait), and a broken piece goes straight to the route settle.
    func testNoLiveCableConnectionMeansNoCableTry() async {
        let source = USBCompanionRouteSource(cableStandbyLive: { false })
        let started = Date()
        let session = await source.session(.usb, peerID: peer)
        XCTAssertNil(session)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)

        let lost = URLError(.networkConnectionLost)
        XCTAssertTrue(WebDAVSession.cableIsOut(hasRouter: true, link: .usb, error: lost, standbyLive: { false }))
        XCTAssertFalse(WebDAVSession.cableIsOut(hasRouter: true, link: .usb, error: lost, standbyLive: { true }))
        XCTAssertFalse(WebDAVSession.cableIsOut(hasRouter: true, link: .wifi, error: lost, standbyLive: { false }))
        XCTAssertFalse(WebDAVSession.cableIsOut(hasRouter: false, link: .usb, error: lost, standbyLive: { false }))
        XCTAssertFalse(WebDAVSession.cableIsOut(hasRouter: true, link: .usb, error: CancellationError(), standbyLive: { false }))
    }

    /// Build 84: the PC answers on the way that broke, as another run. The app says so at once, not after 60 seconds. When nothing
    /// depends on the run, it goes on looking for a way.
    func testTheSamePCInAnotherRunIsSaidAtOnce() async {
        var target = FakeRoute(facts(.wifi)).target
        target.wasRestarted = { true }
        do {
            try await quickRouter().settle(target, meter: nil)
            XCTFail("the copy went on")
        } catch {
            XCTAssertEqual(error.localizedDescription, WebDAVSession.restartStoppedCopyMessage)
        }
        target.sameRun = false
        do {
            try await quickRouter().settle(target, meter: nil)
            XCTFail("no way answers")
        } catch {
            XCTAssertEqual(error.localizedDescription, CompanionTransportRouter.lostMessage)
        }
    }

    func testAnotherPCOrARestartedCompanionStopsTheTransfer() async {
        for other in [facts(.wifi, stamp: "RUN-2"), facts(.wifi, peer: String(repeating: "EF", count: 32), pin: String(repeating: "EF", count: 32))] {
            let fake = FakeRoute(facts(.usb))
            fake.offer(.wifi, other)
            do {
                try await quickRouter().settle(fake.target, meter: nil)
                XCTFail("moved to \(other)")
            } catch {
                // Build 84: for the same PC in another run it says what has happened.
                XCTAssertEqual(error.localizedDescription, other.rootStamp == "RUN-2" ? WebDAVSession.restartStoppedCopyMessage
                    : CompanionTransportRouter.refusedMessage)
            }
            XCTAssertEqual(fake.adopted, [])
            XCTAssertEqual(fake.dropped, [.wifi])
        }
    }

    func testNothingAnswersSoItWaitsThenStops() async {
        let fake = FakeRoute(facts(.usb))
        let meter = TransferMeter()
        let started = Date()
        do {
            try await quickRouter().settle(fake.target, meter: meter)
            XCTFail("no route answered")
        } catch {
            XCTAssertEqual(error.localizedDescription, CompanionTransportRouter.lostMessage)
            // Build 85, error on purpose 5: the cable went out at the start of a copy.
            XCTAssertEqual((error as? ExplorerError)?.why, .cableOut)
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.4)
        XCTAssertFalse(meter.isReconnecting, "the Reconnecting line goes when the wait ends")
    }

    func testCancelStopsTheWait() async {
        let fake = FakeRoute(facts(.usb))
        let meter = TransferMeter()
        let router = CompanionTransportRouter(grace: 0.05, wait: 30, pause: 10_000_000)
        let waiting = Task { try await router.settle(fake.target, meter: meter) }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(meter.isReconnecting)
        meter.cancel()
        let result = await waiting.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    func testPiecesThatBreakTogetherShareOneMove() async throws {
        let fake = FakeRoute(facts(.usb))
        fake.offer(.wifi, facts(.wifi))
        let router = quickRouter()
        let target = fake.target
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<3 { group.addTask { try await router.settle(target, meter: nil) } }
            try await group.waitForAll()
        }
        XCTAssertEqual(fake.adopted.filter { $0 == .wifi }.count, 1)
    }

    /// Build 75 review (FIX-08): two transfers wait on one settle; Cancel on the first lets the second go
    /// on waiting, both rows show Reconnecting, and the second carries on when Wi-Fi answers.
    func testCancellingOneWaiterDoesNotStopTheOther() async throws {
        let fake = FakeRoute(facts(.usb))
        let router = CompanionTransportRouter(grace: 0.05, wait: 30, pause: 10_000_000)
        let first = TransferMeter()
        let second = TransferMeter()
        let one = Task { try await router.settle(fake.target, meter: first) }
        let two = Task { try await router.settle(fake.target, meter: second) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(first.isReconnecting)
        XCTAssertTrue(second.isReconnecting)
        first.cancel()
        let oneResult = await one.result
        XCTAssertThrowsError(try oneResult.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(first.isReconnecting)
        XCTAssertTrue(second.isReconnecting, "the other transfer still waits")
        fake.offer(.wifi, facts(.wifi))
        try await two.value
        XCTAssertEqual(fake.link, .wifi)
        XCTAssertEqual(fake.adopted, [.wifi])
        XCTAssertFalse(second.isReconnecting)
    }

    func testReconnectingReachesTheTransferRow() {
        let row = TransferMeter()
        let step = row.cancellationOnly()
        step.setReconnecting(true)
        XCTAssertTrue(row.isReconnecting)
        step.setReconnecting(false)
        XCTAssertFalse(row.isReconnecting)
    }

    func testRouteEventsKeepOnlyTheLinkNames() throws {
        let line = #"{"schema":72,"component":"engine","utc_ms":5,"seq":1,"stage":"route_switched","data":{"from":"usb","to":"wifi"}}"#
            + "\n" + #"{"schema":72,"component":"engine","utc_ms":5,"seq":2,"stage":"route_refused","data":{"to":"C:/x"}}"#
        let rows = try NXDiagnosticsReport.cleanPCRecords(Data(line.utf8)).split(separator: 10)
            .map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0]["data"] as? [String: String], ["from": "usb", "to": "wifi"])
        XCTAssertEqual((rows[1]["data"] as? [String: Any])?.count, 0)
    }

    private func quickRouter() -> CompanionTransportRouter {
        CompanionTransportRouter(grace: 0.15, wait: 0.3, pause: 20_000_000)
    }
}

/// A session's routes without a PC: the cable and Wi-Fi are offered and taken by the test.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set() { lock.withLock { on = true } }
    var isSet: Bool { lock.withLock { on } }
}

final class FakeRoute: @unchecked Sendable {
    private let lock = NSLock()
    private let own: CompanionRouteFacts
    private var current: CompanionLink
    private var offers: [CompanionLink: CompanionRouteFacts] = [:]
    private var answersLeft: Int?
    private var adoptedLinks: [CompanionLink] = []
    private var droppedLinks: [CompanionLink] = []

    /// `answersAfter`: the route answers again after this many checks; nil never.
    init(_ own: CompanionRouteFacts, answersAfter: Int? = nil) {
        self.own = own
        current = own.link
        answersLeft = answersAfter
    }

    var link: CompanionLink { lock.withLock { current } }
    var adopted: [CompanionLink] { lock.withLock { adoptedLinks } }
    var dropped: [CompanionLink] { lock.withLock { droppedLinks } }
    func offer(_ link: CompanionLink, _ facts: CompanionRouteFacts) { lock.withLock { offers[link] = facts } }

    var target: CompanionRouteTarget {
        CompanionRouteTarget(
            facts: own,
            activeLink: { [self] in link },
            answers: { [self] in
                lock.withLock {
                    guard let left = answersLeft else { return false }
                    if left <= 0 { return true }
                    answersLeft = left - 1
                    return false
                }
            },
            candidate: { [self] link in
                guard let facts = lock.withLock({ offers[link] }) else { return nil }
                return CompanionRouteCandidate(
                    facts: facts,
                    adopt: { [self] in lock.withLock { current = link; adoptedLinks.append(link) } },
                    drop: { [self] in lock.withLock { droppedLinks.append(link) } })
            })
    }
}
