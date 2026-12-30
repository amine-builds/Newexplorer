import Foundation
import Network
import XCTest
@testable import Newexplorer

/// A loopback TCP listener for tests, with its port once it is ready.
private final class LoopbackListener: @unchecked Sendable {
    let listener: NWListener
    private(set) var port: UInt16 = 0

    init(onConnection: @escaping @Sendable (NWConnection) -> Void) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            onConnection(conn)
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

    deinit { listener.cancel() }
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

/// Reads until `marker` has arrived.
private func receive(_ conn: NWConnection, until marker: Data, got: Data = Data(), done: @escaping @Sendable (Data) -> Void) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
        var all = got
        if let data { all.append(data) }
        if all.range(of: marker) != nil || complete || error != nil {
            done(all)
        } else {
            receive(conn, until: marker, got: all, done: done)
        }
    }
}

final class Build50Tests: XCTestCase {
    private let target = PhoneWiFiLinkTarget(host: "192.168.1.20", port: 8088, token: "TOKEN-1",
                                             pinnedSHA256: "ab:cd", pcName: "DESKTOP")
    private let identity = PhoneWiFiLinkIdentity(id: "A1-B2", name: "Amine’s iPhone", version: "1.0.50")

    func testTunnelRequestCarriesTokenAndEncodedPhoneName() throws {
        let text = String(decoding: PhoneWiFiLink.tunnelRequest(target: target, identity: identity), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("POST /_nx/v1/phone-tunnel HTTP/1.1\r\n"))
        XCTAssertTrue(text.contains("\r\nHost: 192.168.1.20:8088\r\n"))
        XCTAssertTrue(text.contains("\r\nAuthorization: Bearer TOKEN-1\r\n"))
        XCTAssertTrue(text.contains("\r\nX-NX-Phone-Name: Amine%E2%80%99s%20iPhone\r\n"))
        XCTAssertTrue(text.contains("\r\nX-NX-Phone-Version: 1.0.50\r\n"))
        XCTAssertTrue(text.contains("\r\nX-NX-Phone-System: ios\r\n"))
        XCTAssertTrue(text.hasSuffix("Content-Length: 0\r\n\r\n"))
        // Header values never hold raw non-ASCII or line breaks.
        XCTAssertTrue(text.unicodeScalars.allSatisfy(\.isASCII))
    }

    func testPinnedFingerprintIsCompareReady() {
        XCTAssertEqual(target.pinnedSHA256, "AB:CD")
        let fp = PhoneWiFiLink.fingerprint(of: Data("cert".utf8))
        XCTAssertEqual(fp.count, 32 * 3 - 1)
        XCTAssertEqual(fp, fp.uppercased())
    }

    func testStatusLineIsRead() {
        XCTAssertEqual(PhoneWiFiLink.status(ofHead: Data("HTTP/1.1 200 OK\r\n\r\n".utf8)), 200)
        XCTAssertEqual(PhoneWiFiLink.status(ofHead: Data("HTTP/1.1 401 Unauthorized\r\n".utf8)), 401)
        XCTAssertNil(PhoneWiFiLink.status(ofHead: Data("garbage".utf8)))
    }

    func testOnlyHTTPSCompanionsWithASavedCertificateCanBeUsed() {
        var server = SavedWebDAVServer(urlString: "https://192.168.1.20:8088", authKind: .token, username: "",
                                       displayName: "DESKTOP", pinnedCertSHA256: "AB:CD", isCompanion: true)
        XCTAssertTrue(PhoneWiFiLinkTarget.eligible(server))
        XCTAssertEqual(PhoneWiFiLinkTarget(server: server, token: "T")?.port, 8088)
        server.pinnedCertSHA256 = nil
        XCTAssertFalse(PhoneWiFiLinkTarget.eligible(server), "no saved certificate")
        let plain = SavedWebDAVServer(urlString: "http://192.168.1.20:8088", authKind: .token, username: "",
                                      pinnedCertSHA256: "AB:CD", isCompanion: true)
        XCTAssertFalse(PhoneWiFiLinkTarget.eligible(plain), "plain http")
        let other = SavedWebDAVServer(urlString: "https://nas.local", authKind: .basic, username: "u",
                                      pinnedCertSHA256: "AB:CD", isCompanion: false)
        XCTAssertFalse(PhoneWiFiLinkTarget.eligible(other), "not a Companion")
    }

    func testThePCReachesThisIPhonesServerThroughAWaitingConnection() throws {
        // Hold the reply across a foreground refresh. The busy exchange must survive.
        let received = expectation(description: "request reached the phone")
        let release = DispatchSemaphore(value: 0)
        let phoneServer = try LoopbackListener { conn in
            receive(conn, until: Data("PING".utf8)) { _ in
                received.fulfill()
                DispatchQueue.global().async {
                    _ = release.wait(timeout: .now() + 10)
                    conn.send(content: Data("PONG".utf8), contentContext: .finalMessage, isComplete: true,
                              completion: .contentProcessed { _ in })
                }
            }
        }
        try phoneServer.start()

        // The PC: accepts the waiting connections, then uses the first one.
        let answered = expectation(description: "the PC got the iPhone server's answer")
        let checkedRequest = expectation(description: "the request carried the token")
        checkedRequest.assertForOverFulfill = false
        let used = NSLock()
        let usedOne = Box(false)
        let pc = try LoopbackListener { conn in
            receive(conn, until: Data("\r\n\r\n".utf8)) { head in
                let text = String(decoding: head, as: UTF8.self)
                if text.contains("Authorization: Bearer TOKEN-1"), text.contains("X-NX-Phone-Id: A1-B2") {
                    checkedRequest.fulfill()
                }
                conn.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                let first = used.withLock { () -> Bool in
                    defer { usedOne.value = true }
                    return !usedOne.value
                }
                guard first else { return }
                conn.send(content: Data("G".utf8), completion: .contentProcessed { _ in })
                receive(conn, until: Data("K".utf8)) { k in
                    XCTAssertEqual(k.first, UInt8(ascii: "K"))
                    conn.send(content: Data("PING".utf8), completion: .contentProcessed { _ in })
                    receive(conn, until: Data("PONG".utf8)) { reply in
                        if String(decoding: reply, as: UTF8.self).contains("PONG") { answered.fulfill() }
                    }
                }
            }
        }
        try pc.start()

        var lanTarget = PhoneWiFiLinkTarget(host: "127.0.0.1", port: pc.port, token: "TOKEN-1",
                                            pinnedSHA256: "", pcName: "TEST-PC")
        lanTarget.plainLoopbackForTests = true
        let states = NSLock()
        let seen = Box<[PhoneWiFiLinkState]>([])
        let link = PhoneWiFiLink(target: lanTarget, identity: identity, localPort: phoneServer.port, slots: 2) { state in
            states.withLock { seen.value.append(state) }
        }
        link.start()
        wait(for: [checkedRequest, received], timeout: 15)
        link.resume(refreshIdle: true)
        _ = link.laneConnectionCount() // drain the serial queue before the answer
        release.signal()
        wait(for: [answered], timeout: 10)
        // The used connection was replaced, so the PC still has one waiting on each lane.
        let deadline = Date().addingTimeInterval(5)
        while link.waitingCount() < 2, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(link.waitingCount(), 2)
        XCTAssertTrue(states.withLock { seen.value.contains { if case .ready = $0 { return true } else { return false } } })
        link.stop()
    }

    func testSilentTunnelOpenExpiresAndRenewsItsLane() throws {
        let lock = NSLock()
        let connections = Box<[NWConnection]>([])
        let parked = expectation(description: "a replacement lane is ready")
        parked.assertForOverFulfill = false
        let pc = try LoopbackListener { conn in
            receive(conn, until: Data("\r\n\r\n".utf8)) { _ in
                let first = lock.withLock {
                    connections.value.append(conn)
                    return connections.value.count == 1
                }
                // Retain the first TCP connection but never finish its handshake.
                guard !first else { return }
                conn.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8),
                          completion: .contentProcessed { _ in })
            }
        }
        try pc.start()
        var target = PhoneWiFiLinkTarget(host: "127.0.0.1", port: pc.port, token: "TOKEN-1",
                                         pinnedSHA256: "", pcName: "TEST-PC")
        target.plainLoopbackForTests = true
        let started = ProcessInfo.processInfo.systemUptime
        let link = PhoneWiFiLink(target: target, identity: identity, localPort: 9, slots: 1) { state in
            if case .ready = state { parked.fulfill() }
        }
        defer {
            link.stop()
            lock.withLock { connections.value }.forEach { $0.cancel() }
        }
        link.start()
        wait(for: [parked], timeout: 22)
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - started, 12)
        XCTAssertEqual(lock.withLock { connections.value.count }, 2)
        XCTAssertEqual(link.waitingCount(), 1)
        withExtendedLifetime(pc) {}
    }

    func testUnavailableLocalListenerNeverAcknowledgesATunnel() throws {
        for failsAfterDial in [false, true] {
            let rejected = expectation(description: "PC receives N instead of K")
            let localFailure = expectation(description: "only a failed dial triggers the local check")
            localFailure.isInverted = !failsAfterDial
            let local = try LoopbackListener { conn in conn.cancel() }
            try local.start()
            let lock = NSLock()
            let used = Box(false)
            let pc = try LoopbackListener { conn in
                receive(conn, until: Data("\r\n\r\n".utf8)) { _ in
                    let first = lock.withLock {
                        defer { used.value = true }
                        return !used.value
                    }
                    conn.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8),
                              completion: .contentProcessed { _ in })
                    guard first else { return }
                    conn.send(content: Data("G".utf8), completion: .contentProcessed { _ in })
                    receive(conn, until: Data("N".utf8)) { reply in
                        XCTAssertEqual(reply.first, UInt8(ascii: "N"))
                        rejected.fulfill()
                    }
                }
            }
            try pc.start()
            var target = PhoneWiFiLinkTarget(host: "127.0.0.1", port: pc.port, token: "TOKEN-1",
                                             pinnedSHA256: "", pcName: "TEST-PC")
            target.plainLoopbackForTests = true
            let checked = Box(false)
            let link = PhoneWiFiLink(target: target, identity: identity, localPort: local.port, slots: 1,
                                     canServe: {
                lock.withLock {
                    defer { checked.value = true }
                    return failsAfterDial && !checked.value
                }
            }, onLocalFailure: { localFailure.fulfill() }) { _ in }
            defer { link.stop() }
            link.start()
            wait(for: [rejected], timeout: 8)
            wait(for: [localFailure], timeout: failsAfterDial ? 2 : 0.2)
            withExtendedLifetime((pc, local)) {}
        }
    }

    /// Build 75 (NX075-08, F-14): in the background with nothing to send, no connection waits at the PC and
    /// none is opened again; back in the app, every lane opens again.
    func testAPausedLinkClosesItsWaitingConnectionsAndOpensThemAgainOnResume() throws {
        let opened = NSLock()
        let count = Box(0)
        let pc = try LoopbackListener { conn in
            receive(conn, until: Data("\r\n\r\n".utf8)) { _ in
                opened.withLock { count.value += 1 }
                conn.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            }
        }
        try pc.start()
        var lanTarget = PhoneWiFiLinkTarget(host: "127.0.0.1", port: pc.port, token: "TOKEN-1",
                                            pinnedSHA256: "", pcName: "TEST-PC")
        lanTarget.plainLoopbackForTests = true
        let link = PhoneWiFiLink(target: lanTarget, identity: identity, localPort: 9, slots: 2) { _ in }
        link.start()
        func waitUntil(_ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        }
        waitUntil { link.waitingCount() == 2 }
        XCTAssertEqual(link.waitingCount(), 2)

        link.pause()
        waitUntil { link.waitingCount() == 0 }
        XCTAssertTrue(link.isPaused())
        XCTAssertEqual(link.waitingCount(), 0, "no connection waits at the PC while paused")
        let before = opened.withLock { count.value }
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(opened.withLock { count.value }, before, "a paused link doesn't reconnect")

        link.resume()
        waitUntil { link.waitingCount() == 2 }
        XCTAssertFalse(link.isPaused())
        XCTAssertEqual(link.waitingCount(), 2, "both lanes open again on resume")
        let old = opened.withLock { count.value }
        link.resume(refreshIdle: true) // busy background skipped pause
        waitUntil { opened.withLock { count.value >= old + 2 } && link.waitingCount() == 2 }
        XCTAssertEqual(opened.withLock { count.value }, old + 2)
        XCTAssertEqual(link.laneConnectionCount(), 2)
        link.stop()
    }

    /// Build 75 review (FIX-08): a pause and a resume in quick succession, while connections are still being
    /// made, never leave a lane open twice. Before, an open timer set before the pause fired after the
    /// resume, and a connection cancelled by the pause opened its lane again.
    func testAQuickPauseAndResumeNeverOpensMoreLanesThanSlots() throws {
        let pc = try LoopbackListener { conn in
            receive(conn, until: Data("\r\n\r\n".utf8)) { _ in
                conn.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            }
        }
        try pc.start()
        var lanTarget = PhoneWiFiLinkTarget(host: "127.0.0.1", port: pc.port, token: "TOKEN-1",
                                            pinnedSHA256: "", pcName: "TEST-PC")
        lanTarget.plainLoopbackForTests = true
        let slots = 3
        let link = PhoneWiFiLink(target: lanTarget, identity: identity, localPort: 9, slots: slots) { _ in }
        link.start()
        var most = 0
        // Starts pausing while the lanes are still opening (they open 0.1 s apart).
        for round in 0..<6 {
            link.pause()
            Thread.sleep(forTimeInterval: round.isMultiple(of: 2) ? 0.02 : 0.15)
            link.resume()
            Thread.sleep(forTimeInterval: 0.05)
            most = max(most, link.laneConnectionCount())
        }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            most = max(most, link.laneConnectionCount())
            if link.waitingCount() == slots { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        // Old timers may still fire; give them time, then look again.
        Thread.sleep(forTimeInterval: 0.6)
        most = max(most, link.laneConnectionCount())
        XCTAssertLessThanOrEqual(most, slots, "never more lane connections than slots")
        XCTAssertEqual(link.waitingCount(), slots, "every lane is open again after the last resume")
        XCTAssertEqual(link.laneConnectionCount(), slots)
        link.stop()
    }
}
