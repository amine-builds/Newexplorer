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
