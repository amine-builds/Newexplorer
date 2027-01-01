import XCTest
@testable import Newexplorer

/// Build 87: the small ones.
@MainActor
final class Build87SmallTests: XCTestCase {
    func testB87TheBarHasOnlyWhatCanDoSomething() {
        for ticked in [false, true] { for canCut in [false, true] { for canSend in [false, true] { for waits in [false, true] { for takes in [false, true] {
            let bar = PaneBarButtons(ticked: ticked, canCut: canCut, canSend: canSend, waits: waits, takes: takes)
            let name = "ticked \(ticked), canCut \(canCut), canSend \(canSend), waits \(waits), takes \(takes)"
            XCTAssertEqual(bar.copy, ticked, name)
            XCTAssertEqual(bar.cut, ticked && canCut, name)
            XCTAssertEqual(bar.send, ticked && canSend, name)
            XCTAssertEqual(bar.paste, waits && takes, name)
            XCTAssertEqual(bar.isThere, ticked || waits && takes, name)
        } } } } }
    }

    /// Compare says A and B, and A is first, from whichever pane it was opened.
    func testB87CompareSaysAAndBAndAIsFirst() {
        let a = Pane(label: "A"), b = Pane(label: "B"), third = Pane(label: "extra.2"), tenth = Pane(label: "extra.9")
        XCTAssertEqual([a, b, third, tenth].map { PaneCompareRequest.letter($0.label) }, ["A", "B", "3", "10"])
        for (one, other, first) in [(a, b, a), (b, a, a), (third, a, a), (a, third, a), (third, b, b), (tenth, third, third), (third, tenth, third)] {
            let request = PaneCompareRequest(one, other)
            XCTAssertTrue(request.left === first, "\(one.label) with \(other.label)")
            XCTAssertTrue(request.right === (first === one ? other : one))
        }
        let all: [PaneCompareStatus] = [.onlyLeft, .onlyRight, .newerLeft, .newerRight, .differentSize, .identical]
        XCTAssertEqual(all.map { $0.badge("A", "3") }, ["Only in A", "Only in 3", "Newer in A", "Newer in 3", "Size differs", "Identical"])
    }

    // MARK: Known issues of Build 86

    /// Two taps while Face ID asks: one way in, and the second one does nothing.
    func testB87TwoTapsWhileFaceIDAsksOpenOnce() async {
        let server = SavedWebDAVServer(urlString: "https://192.0.2.9:8443", authKind: .token, username: "", pinnedCertSHA256: String(repeating: "9", count: 64), isCompanion: true)
        let row = PCRow(server: server, fingerprint: String(repeating: "9", count: 64), title: "Fixture PC")
        let outside = AwayOpening(lock: AwayLock(ask: { try? await Task.sleep(nanoseconds: 200_000_000); return .no }))
        async let first = outside.open(row)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let second = await outside.open(row, pane: "B"), one = await first
        XCTAssertEqual(second, .stopped)
        XCTAssertEqual(one, .no(AwayWords.locked))
        let third = await outside.open(row)
        XCTAssertEqual(third, .no(AwayWords.locked), "after that it can be tried again")
    }

    /// "This iPhone isn't on Wi-Fi" goes when it is on Wi-Fi again, without another folder. Other words stay.
    func testB87TheWordsAboutWiFiEndWhenTheWiFiIsBack() async throws {
        let label = "B87WiFiIsBack", key = "savedFolder." + label + ".spot"
        let one = SavedWebDAVServer(urlString: "https://192.0.2.1:8443", authKind: .token, username: "", displayName: "Fixture PC", pinnedCertSHA256: String(repeating: "8", count: 64), isCompanion: true)
        XCTAssertTrue(SavedWebDAVServers.shared.remember(one, auth: .token("fixture-token-0123456789")))
        defer {
            SavedWebDAVServers.shared.forget(one)
            for end in [".spot", ".active", ".place"] { UserDefaults.standard.removeObject(forKey: "savedFolder." + label + end) }
        }
        UserDefaults.standard.set(try JSONEncoder().encode(PaneSpot(kind: .webdav, place: PCPlace.shared, id: one.id, path: ["Photos"], pc: String(repeating: "8", count: 64))), forKey: key)
        let pane = Pane(label: label)
        pane.isOffWiFi = { true }
        await pane.start()
        XCTAssertEqual(pane.infoNow(onWiFi: false), AwayWords.notHere("Fixture PC", opens: false))
        XCTAssertEqual(pane.infoNow(onWiFi: true), AwayWords.wasNotHere("Fixture PC"))
        pane.info = AwayWords.locked
        XCTAssertEqual(pane.infoNow(onWiFi: true), AwayWords.locked)
        await pane.open(.appFiles)
        XCTAssertNil(pane.infoNow(onWiFi: true))
    }
}
