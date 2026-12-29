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

    func testLinkFollowsTheAddress() {
        XCTAssertEqual(CompanionLink.of(URL(string: "http://127.0.0.1:52001")!), .usb)
        XCTAssertEqual(CompanionLink.of(URL(string: "https://192.168.1.20:8443")!), .wifi)
        XCTAssertEqual(ConnectionIndicator.route(companionHost: "127.0.0.1"), .usb)
    }

    func testOnlyTheSamePCRunAndFolderMayCarryOn() {
        let usb = facts(.usb)
        XCTAssertEqual(CompanionTransportRouter.check(usb, facts(.wifi)), .same)
        XCTAssertEqual(CompanionTransportRouter.check(facts(.wifi), usb), .same)
        XCTAssertEqual(CompanionTransportRouter.check(usb, facts(.usb)), .same)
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
            func file(_ path: String) -> Data? { lock.withLock { files[path] } }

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
                if method == "POST" && path == "/_nx/v1/upload/init" {
                    let body = Data(#"{"id":"0123456789abcdef0123456789abcdef","chunk_size":1048576,"max_streams":2}"#.utf8)
                    send(c, "200 OK", ["Content-Type: application/json"], body)
                    return
                }
                if method == "PUT" && path.hasPrefix("/_nx/v1/upload/") {
                    let trig: Bool = lock.withLock {
                        chunksSeen += 1
                        if restartOnFirstChunk && chunksSeen == 1 {
                            stamp = "STAMP-MID-UL"
                            return true
                        }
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
                return try? await WebDAVSession.connect(url: liveURL, auth: .none)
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

        // Connect own session to livePC, then detour it onto a distinct cable session on cablePC.
        let session = try await WebDAVSession.connect(url: liveURL, auth: .none)
        defer { session.disconnect() }
        let cableDetour = try await WebDAVSession.connect(url: cableURL, auth: .none)
        cableDetour.throughCable = true
        session.adoptRoute(cableDetour)
        XCTAssertTrue(session.activeThroughCable, "detour must point at the cable session")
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
        XCTAssertFalse(session.activeThroughCable)
        XCTAssertEqual(cablePC.requestsWhileHung(), 0, "no request may enter a dead cable")

        // 2. Same restart in the middle of an upload stops and leaves the PC's file intact.
        livePC.restartOnFirstChunk = true
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("b83-r1-ul-\(UUID().uuidString).bin")
        try Data(repeating: 0x42, count: 3 * 1024 * 1024).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try await session.uploadFile(at: tmp, toPath: "/existing.bin", replacing: true)
            XCTFail("upload must stop when PC restarts mid-upload")
        } catch {
            // Expected refusal/stop.
        }
        XCTAssertGreaterThanOrEqual(livePC.chunksUploaded(), 1)
        XCTAssertEqual(livePC.file("/existing.bin"), Data("original".utf8), "existing file on PC must remain untouched")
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

    func testAnotherPCOrARestartedCompanionStopsTheTransfer() async {
        for other in [facts(.wifi, stamp: "RUN-2"), facts(.wifi, peer: String(repeating: "EF", count: 32), pin: String(repeating: "EF", count: 32))] {
            let fake = FakeRoute(facts(.usb))
            fake.offer(.wifi, other)
            do {
                try await quickRouter().settle(fake.target, meter: nil)
                XCTFail("moved to \(other)")
            } catch {
                XCTAssertEqual(error.localizedDescription, CompanionTransportRouter.refusedMessage)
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
private final class FakeRoute: @unchecked Sendable {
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
