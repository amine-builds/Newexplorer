import Darwin
import XCTest
@testable import Newexplorer

/// Build 84: each PC has its own entrance for the cable on this iPhone.
final class CableEntrancesTests: XCTestCase {
    /// What the tunnel tells the app: the PC on the cable and the port of its entrance.
    private final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var ports: [String: UInt16] = [:]
        private var last: String?
        func note(_ peer: USBPeerInfo?, _ port: UInt16) {
            lock.withLock {
                last = peer?.pcName
                if let name = peer?.pcName { ports[name] = port }
            }
        }
        func port(of name: String) -> UInt16? { lock.withLock { ports[name] } }
        var onCable: String? { lock.withLock { last } }
    }

    /// One waiting connection of a made-up PC. It answers one request with its name and keeps what it got.
    private final class Line: @unchecked Sendable {
        private let lock = NSLock()
        private var got = Data()
        let fd: Int32
        init(_ fd: Int32, _ name: String) {
            self.fd = fd
            Thread.detachNewThread { [self] in
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = recv(fd, &buffer, buffer.count, 0)
                    guard n > 0 else { return }
                    let isWhole = lock.withLock { () -> Bool in
                        got.append(contentsOf: buffer[0..<n])
                        return got.range(of: Data("\r\n\r\n".utf8)) != nil
                    }
                    guard isWhole else { continue }
                    CableEntrancesTests.say("answer of \(name)", fd)
                    _ = shutdown(fd, Int32(SHUT_RDWR))
                    return
                }
            }
        }
        /// Without the first byte, which only says that the connection is in use now.
        var request: String { lock.withLock { String(decoding: got.dropFirst(), as: UTF8.self) } }
        var isUntouched: Bool { lock.withLock { got.isEmpty } }
        func pull() { _ = shutdown(fd, Int32(SHUT_RDWR)) }
    }

    private var told = Told()
    private var tunnel: USBReverseTunnel!
    private var open: [Int32] = []

    override func setUpWithError() throws {
        let told = Told()
        self.told = told
        tunnel = USBReverseTunnel { peer, _, port in told.note(peer, port) }
        try tunnel.start(reversePort: 0)
    }
    override func tearDown() {
        tunnel.stop()
        for fd in open { _ = close(fd) }
        open = []
    }

    private static func say(_ text: String, _ fd: Int32) { _ = text.withCString { send(fd, $0, strlen($0), 0) } }
    private func dial(_ port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard fd >= 0, result == 0 else { _ = close(fd); return nil }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        open.append(fd)
        return fd
    }

    /// The cable goes into this PC. `hex`: its certificate, two digits again and again.
    private func plugIn(_ name: String, _ hex: String?) throws -> Line {
        let fd = try XCTUnwrap(dial(tunnel.reversePort))
        let certificate = hex.map { String(repeating: $0, count: 32) } ?? "-"
        Self.say("NX-REV 2 \(Data(name.utf8).base64EncodedString()) TEST \(certificate) -\r\n", fd)
        return Line(fd, name)
    }
    private func wait(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<250 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), what)
    }
    private func port(of name: String) async throws -> UInt16 {
        try await wait("\(name) is on the cable") { told.onCable == name }
        return try XCTUnwrap(told.port(of: name))
    }
    private func ask(_ port: UInt16, _ text: String) throws -> Int32 {
        let fd = try XCTUnwrap(dial(port), "nobody listens at \(port)")
        Self.say("GET /\(text) HTTP/1.1\r\n\r\n", fd)
        return fd
    }
    private func answer(_ fd: Int32) async -> String {
        await Task.detached {
            var all = Data(), buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = recv(fd, &buffer, buffer.count, 0)
                guard n > 0 else { return String(decoding: all, as: UTF8.self) }
                all.append(contentsOf: buffer[0..<n])
            }
        }.value
    }

    func testEachPCHasItsOwnEntrance() async throws {
        let a = try plugIn("A", "A1"), toA = try await port(of: "A")
        let b = try plugIn("B", "B2"), toB = try await port(of: "B")
        XCTAssertNotEqual(toA, toB)
        // Both have a waiting connection.
        let first = await answer(try ask(toA, "for-a")), second = await answer(try ask(toB, "for-b"))
        XCTAssertEqual([first, second], ["answer of A", "answer of B"])
        XCTAssertTrue(a.request.hasPrefix("GET /for-a "))
        XCTAssertTrue(b.request.hasPrefix("GET /for-b "))
    }

    /// The cable comes out of A, goes into B and back into A.
    func testTheEntranceStaysForItsPC() async throws {
        let a = try plugIn("A", "A1"), toA = try await port(of: "A")
        a.pull()
        try await wait("A is out") { tunnel.isOut(entrance: toA) }
        let request = try ask(toA, "for-a")
        try await Task.sleep(nanoseconds: 100_000_000)
        let lines = try (0..<3).map { _ in try plugIn("B", "B2") }
        let toB = try await port(of: "B")
        try await wait("all of B's connections are in") { tunnel.liveStandby() == 3 }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(lines.allSatisfy(\.isUntouched))
        XCTAssertTrue(tunnel.isOut(entrance: toA))
        XCTAssertFalse(tunnel.isOut(entrance: toB))
        XCTAssertEqual(tunnel.liveStandby(entrance: toA), 0)
        XCTAssertEqual(tunnel.peerFingerprint, String(repeating: "B2", count: 32))
        let back = try plugIn("A", "A1"), again = try await port(of: "A")
        XCTAssertEqual(again, toA)
        let text = await answer(request)
        XCTAssertEqual(text, "answer of A")
        XCTAssertTrue(back.request.hasPrefix("GET /for-a "))
    }

    /// For a fifth PC the entrance goes that was unused the longest, and a request that waits there ends.
    func testAFifthPC() async throws {
        var ports: [String: UInt16] = [:]
        for (name, hex) in [("A", "A1"), ("B", "B2"), ("C", "C3"), ("D", "D4")] {
            let line = try plugIn(name, hex)
            ports[name] = try await port(of: name)
            line.pull()
            try await wait("\(name) is out") { tunnel.isOut(entrance: ports[name]!) }
        }
        XCTAssertEqual(Set(ports.values).count, 4)
        // A was there again after B.
        let a = try plugIn("A", "A1"), same = try await port(of: "A")
        XCTAssertEqual(same, ports["A"])
        a.pull()
        let waits = try ask(ports["B"]!, "for-b"), stays = try ask(ports["C"]!, "for-c")
        try await Task.sleep(nanoseconds: 100_000_000)

        // Several of its connections come at the same time, as they do from a real one.
        let began = Date()
        let lines = try (0..<6).map { _ in try plugIn("E", "E5") }
        ports["E"] = try await port(of: "E")
        try await wait("all of E's connections are at one entrance") { tunnel.liveStandby() == 6 }
        let ended = await answer(waits)
        XCTAssertEqual(ended, "", "it ends without an answer")
        XCTAssertLessThan(Date().timeIntervalSince(began), 3, "at once, not after its eight seconds")
        try await wait("B's entrance is closed") { dial(ports["B"]!) == nil }
        XCTAssertTrue(tunnel.isOut(entrance: ports["B"]!))
        XCTAssertTrue(lines.allSatisfy(\.isUntouched))

        // The others are still there: C gets the request that has waited for it.
        _ = try plugIn("C", "C3")
        let forC = await answer(stays), forE = await answer(try ask(ports["E"]!, "for-e"))
        XCTAssertEqual([forC, forE], ["answer of C", "answer of E"])
        // B comes back and gets a new entrance.
        _ = try plugIn("B", "B2")
        let new = try await port(of: "B"), forB = await answer(try ask(new, "for-b"))
        XCTAssertEqual(forB, "answer of B")
    }

    /// A PC without a certificate has an entrance of its own too, beside the four.
    func testAPCWithoutACertificate() async throws {
        for (name, hex) in [("A", "A1"), ("B", "B2"), ("C", "C3"), ("D", "D4")] {
            _ = try plugIn(name, hex)
            _ = try await port(of: name)
        }
        let toA = try XCTUnwrap(told.port(of: "A"))
        let old = try plugIn("Old", nil), toOld = try await port(of: "Old")
        XCTAssertNil(tunnel.peerFingerprint)
        let forA = await answer(try ask(toA, "for-a")), forOld = await answer(try ask(toOld, "for-old"))
        XCTAssertEqual([forA, forOld], ["answer of A", "answer of Old"], "all four stay")
        XCTAssertTrue(old.request.hasPrefix("GET /for-old "))
        let waits = try ask(toOld, "for-old")
        let other = try plugIn("Older", nil), toOther = try await port(of: "Older")
        let ended = await answer(waits)
        XCTAssertEqual(ended, "")
        XCTAssertTrue(other.isUntouched)
        XCTAssertNotEqual(toOther, toOld)
        XCTAssertTrue(tunnel.isOut(entrance: toOld))
        XCTAssertFalse(tunnel.isOut(entrance: toA) && tunnel.isOut(entrance: toOther))
    }

    func testAPortNeverGoesToAnotherPC() throws {
        let ports = USBReverseTunnel.Ports()
        XCTAssertTrue(ports.give(50_001, to: "A"))
        XCTAssertFalse(ports.give(50_001, to: "B"))
        XCTAssertTrue(ports.give(50_002, to: "B"))
        XCTAssertTrue(ports.give(50_001, to: "A"), "the same PC may have it again")
        XCTAssertThrowsError(try USBHTTPListener(port: 0, role: .proxy, mayUse: { _ in false }) { _ in })
    }

    /// The PC on the cable is the one that came last. When it has no connection left, one that still has some takes its place.
    func testWhichPCIsOnTheCable() async throws {
        _ = try plugIn("A", "A1")
        let toA = try await port(of: "A")
        let b = try plugIn("B", "B2")
        _ = try await port(of: "B")
        b.pull()
        try await wait("A takes its place") { _ = tunnel.liveStandby(); return told.onCable == "A" }
        XCTAssertEqual(told.port(of: "A"), toA)
        XCTAssertFalse(tunnel.isOut())
        tunnel.stop()
        XCTAssertNil(told.onCable)
        XCTAssertTrue(tunnel.isOut())
        XCTAssertNil(dial(toA), "nobody listens any more")
    }
}
