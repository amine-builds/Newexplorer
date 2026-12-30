import Network
import XCTest
@testable import Newexplorer

/// The made-up PCs of the tests are opened as a PC on the cable (`link: .usb`), so for the app the cable has to be in.
/// Everything else is asked as in the app.
struct MadeUpCable: CompanionRouteSource {
    private let real = USBCompanionRouteSource()
    func session(_ link: CompanionLink, peerID: String) async -> WebDAVSession? { await real.session(link, peerID: peerID) }
    func trustedOverWiFi(_ session: WebDAVSession) async -> Bool { await real.trustedOverWiFi(session) }
    func cableIsOut() -> Bool { false }
    func cableGoesToAnotherPC(than peerID: String?) -> Bool { false }
}

/// Tests with a made-up PC on the cable.
class MadeUpCableTestCase: XCTestCase {
    private var sourceBefore: CompanionRouteSource?

    override func setUpWithError() throws {
        try super.setUpWithError()
        sourceBefore = CompanionTransportRouter.source
        CompanionTransportRouter.source = MadeUpCable()
    }

    override func tearDownWithError() throws {
        CompanionTransportRouter.source = sourceBefore
        try super.tearDownWithError()
    }
}

/// A made-up Companion that writes down every request. It refuses an old mark, as the real one does.
private final class RecordingCompanion: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var mark = "RUN-1"
    private var heads: [String] = []

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                guard let self, let data else { return connection.cancel() }
                let answer = self.answer(String(decoding: data, as: UTF8.self))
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
    func restart() { lock.withLock { mark = "RUN-2"; heads = [] } }
    /// The first line of each request since the last start, and the mark that it carried.
    var requests: [(line: String, mark: String?)] {
        lock.withLock { heads }.map { head in
            let lines = head.components(separatedBy: "\r\n")
            let mark = lines.first { $0.lowercased().hasPrefix("x-nx-root:") }.map { $0.dropFirst(10).trimmingCharacters(in: .whitespaces) }
            return (lines[0], mark)
        }
    }

    private func answer(_ head: String) -> Data {
        let now: String = lock.withLock { heads.append(head); return mark }
        let sent = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("x-nx-root:") }
        if let sent, !sent.hasSuffix(now) {
            return Data("HTTP/1.1 409 Conflict\r\nX-NX-Refusal: root-changed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        return Data(("HTTP/1.1 200 OK\r\nX-NewExplorer-Companion: 1\r\nX-NewExplorer-Version: 2.0.84\r\nX-NX-Root: \(now)\r\n"
            + "Content-Length: 0\r\nConnection: close\r\n\r\n").utf8)
    }
}

/// Build 84: the way to a PC is what was said when the session was opened.
final class Build84Tests: MadeUpCableTestCase {
    func testTheWayIsWhatTheSessionWasOpenedWithNotItsAddress() async throws {
        let pc = try RecordingCompanion()
        let url = "http://127.0.0.1:\(try pc.start())"
        defer { pc.stop() }
        for (link, route) in [(CompanionLink.usb, ConnectionRoute.usb), (.wifi, .companionWiFi)] {
            let session = try await WebDAVSession.connect(url: url, link: link, auth: .none)
            defer { session.disconnect() }
            XCTAssertEqual(session.link, link)
            XCTAssertEqual(session.activeLink, link)
            XCTAssertEqual(CompanionRouteFacts(session, trustedWithToken: false).link, link)
            XCTAssertEqual(ConnectionIndicator.route(for: .webdav(session, "/")), route)
        }
    }

    func testRequestsFollowTheWayTheyGoOverNow() async throws {
        let home = try RecordingCompanion(), cable = try RecordingCompanion()
        defer { home.stop(); cable.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(try home.start())", link: .wifi, auth: .none)
        defer { session.disconnect() }
        session.adoptRoute(try await WebDAVSession.connect(url: "http://127.0.0.1:\(try cable.start())", link: .usb, auth: .none))
        XCTAssertEqual(session.link, .wifi, "its own way stays")
        XCTAssertEqual(session.activeLink, .usb)
        XCTAssertEqual(ConnectionIndicator.route(for: .webdav(session, "/")), .usb)
    }

    /// "Still here" and the window's progress touch no file. With the mark from before a restart the PC would refuse each of them.
    func testTheTwoSmallCallsGoWithoutThePCsMark() async throws {
        let pc = try RecordingCompanion()
        let url = "http://127.0.0.1:\(try pc.start())"
        defer { pc.stop() }
        let session = try await WebDAVSession.connect(url: url, link: .wifi, auth: .none)
        defer { session.disconnect() }
        XCTAssertEqual(session.activeRootStamp, "RUN-1")
        pc.restart()
        await session.companionPing()
        await session.publishTransferStatus([URLQueryItem(name: "state", value: "running")])
        let calls = pc.requests
        XCTAssertEqual(calls.map { $0.line.split(separator: " ").prefix(2).joined(separator: " ") },
                       ["GET /_nx/v1/caps", "POST /_nx/v1/transfer/status?state=running"])
        XCTAssertEqual(calls.compactMap { $0.mark }, [])

        // Over the cable the first one isn't sent at all.
        let cable = try await WebDAVSession.connect(url: url, link: .usb, auth: .none)
        defer { cable.disconnect() }
        pc.restart()
        await cable.companionPing()
        XCTAssertEqual(pc.requests.count, 0)
    }

    /// What a Replace has to put beside another thing is named as Keep both names it.
    func testNumbersAreThoseOfKeepBoth() {
        for (name, isFolder) in [("Letter.pdf", false), ("archive.tar.gz", false), (".work", false), ("Mr. Smith", false), ("a.b-c", false), ("Letter", false), ("Photos.2026", true)] {
            var taken: Set<String> = [name]
            for number in 2...3 {
                let next = Files.uniqueName(name, isFolder: isFolder) { taken.contains($0) }
                XCTAssertEqual(ServerNames.numbered(name, isFolder: isFolder, number), next)
                taken.insert(next)
            }
        }
    }
}
