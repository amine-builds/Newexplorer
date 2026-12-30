import XCTest
@testable import Newexplorer

/// Build 85: a PC with a new address is found while its old one is still being tried, and only the right PC counts.
final class FoundAgainTests: XCTestCase {
    private struct No: Error, Equatable { var why = "old" }
    private final class Dropped: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ one: String) { lock.withLock { list.append(one) } }
        var all: [String] { lock.withLock { list } }
    }
    private let dropped = Dropped()

    private func wait(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    /// Runs both, and gives what came first and after how many seconds.
    private func race(stay: Double = 0.4, old: @escaping @Sendable () async throws -> String,
                      search: @escaping @Sendable () async -> String?) async -> (Result<String, Error>, Double) {
        let began = ProcessInfo.processInfo.systemUptime, dropped = dropped
        var end: Result<String, Error>
        do { end = .success(try await PCRefinder.first(old, search, stay: stay, drop: { dropped.add($0) })) } catch { end = .failure(error) }
        return (end, ProcessInfo.processInfo.systemUptime - began)
    }

    /// The old address is dead for a long time: the PC is there as soon as it is found.
    func testTheNewAddressDoesNotWaitForTheOldOne() async throws {
        let (end, time) = await race(old: { try await Task.sleep(nanoseconds: 15_000_000_000); return "old" },
                                     search: { try? await Task.sleep(nanoseconds: 100_000_000); return "new" })
        XCTAssertEqual(try end.get(), "new")
        XCTAssertLessThan(time, 3, "the old address got 15 seconds before the search began")
    }

    func testThePCThatStayedWhereItWasIsNotSearchedFor() async throws {
        let (end, time) = await race(old: { "old" }, search: { try? await Task.sleep(nanoseconds: 10_000_000_000); return nil })
        XCTAssertEqual(try end.get(), "old")
        XCTAssertLessThan(time, 3)
        XCTAssertEqual(dropped.all, [])
    }

    /// The old address says no at once, for example because another PC has it now. The search still gets its time.
    func testAfterANoTheSearchGetsItsTime() async throws {
        let (end, _) = await race(stay: 5, old: { throw No() }, search: { try? await Task.sleep(nanoseconds: 200_000_000); return "new" })
        XCTAssertEqual(try end.get(), "new")
    }

    func testBothFail() async {
        let (nobody, _) = await race(old: { throw No() }, search: { nil })
        XCTAssertThrowsError(try nobody.get()) { XCTAssertEqual($0 as? No, No(), "the answer of the old address is told") }
        let (late, time) = await race(stay: 0.3, old: { throw No() }, search: { try? await Task.sleep(nanoseconds: 10_000_000_000); return nil })
        XCTAssertThrowsError(try late.get()) { XCTAssertEqual($0 as? No, No()) }
        XCTAssertGreaterThan(time, 0.25)
        XCTAssertLessThan(time, 3)
        let (slow, _) = await race(old: { try await Task.sleep(nanoseconds: 200_000_000); throw No() }, search: { nil })
        XCTAssertThrowsError(try slow.get()) { XCTAssertEqual($0 as? No, No(), "nothing found is no reason to give up the old address") }
    }

    /// The other one was a moment too late: its connection is closed.
    func testTheSecondConnectionIsClosed() async throws {
        let (end, _) = await race(old: { try? await Task.sleep(nanoseconds: 300_000_000); return "old" }, search: { "new" })
        XCTAssertEqual(try end.get(), "new")
        XCTAssertEqual(dropped.all, ["old"])
    }

    // MARK: The hint

    /// The same number as in the Companion's own test (trust.rs), so both sides make the same one.
    func testTheHintIsTheCompanions() {
        XCTAssertEqual(CompanionPeer.foundHint("ABCD"), "7584b40d66ea300a")
        XCTAssertEqual(CompanionPeer.foundHint("ab:cd"), "7584b40d66ea300a")
        XCTAssertNotEqual(CompanionPeer.foundHint("ABCE"), "7584b40d66ea300a")
    }

    /// Two PCs with one name are both in the list, and one can tell which is which.
    func testB85TwoPCsWithOneNameAreToldApart() {
        let mine = String(repeating: "AB", count: 32), other = CompanionPeer.foundHint(String(repeating: "CD", count: 32))
        let saved = [SavedWebDAVServer(urlString: "https://192.0.2.1:8443", authKind: .token, username: "", displayName: "Office", pinnedCertSHA256: mine, isCompanion: true)]
        func title(_ hint: String?, _ names: [String]) -> String { DiscoveredWebDAVServer.title("Office", hint: hint, names: names, saved: saved) }
        XCTAssertEqual(title(CompanionPeer.foundHint(mine), ["Office", "OFFICE"]), "Office · ID ABAB")
        XCTAssertEqual(title(other, ["Office", "OFFICE"]), "Office · not added yet")
        XCTAssertEqual(title(other, ["Office", "Laptop"]), "Office", "one name alone stays as it is")
        XCTAssertEqual(title(nil, ["Office", "Office"]), "Office", "an older Companion says nothing")
    }

    #if os(iOS)
    func testOnlyAPCThatMayBeTheRightOneIsAsked() {
        let mine = String(repeating: "AB", count: 32), other = String(repeating: "CD", count: 32)
        func found(_ hint: String?, companion: Bool = true) -> DiscoveredWebDAVServer {
            DiscoveredWebDAVServer(id: UUID().uuidString, name: "Office", serviceType: "_newexplorer._tcp", isCompanion: companion,
                                   endpoint: .service(name: "Office", type: "_newexplorer._tcp", domain: "local.", interface: nil), hint: hint)
        }
        XCTAssertTrue(found(CompanionPeer.foundHint(mine)).mayBe(mine))
        XCTAssertFalse(found(CompanionPeer.foundHint(other)).mayBe(mine), "a second PC with the same name")
        XCTAssertTrue(found(nil).mayBe(mine), "a Companion before 2.0.85 says nothing, so it is tried")
        XCTAssertFalse(found(nil, companion: false).mayBe(mine))
    }

    /// Whatever stands in the announcements: only the PC with the saved certificate is opened, and only its address is changed.
    @MainActor func testTheRightOneOfTwoPCsIsFound() async throws {
        let suite = "found-again-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SavedWebDAVServers(defaults: defaults, keys: MemoryKeyStore())
        let trust = TrustedPCs(defaults: defaults, keys: MemoryKeyStore())
        func pc(_ host: String, _ byte: String) -> SavedWebDAVServer {
            SavedWebDAVServer(urlString: "https://\(host):8443", authKind: .token, username: "", displayName: "Office",
                              pinnedCertSHA256: String(repeating: byte, count: 32), isCompanion: true)
        }
        let mine = pc("192.0.2.20", "AB"), second = pc("192.0.2.30", "CD")
        store.remember(mine, auth: .token("a"))
        store.remember(second, auth: .token("b"))
        let companion = try FreezingCompanion(body: Data(), freezeStart: -1)
        try companion.start()
        defer { companion.stop() }
        let port = companion.port
        var asked: [String] = []
        let session = await PCRefinder.reconnect(mine, auth: .token("a"), store: store, trust: trust, search: {
            AsyncStream { found in
                // Its old address, an address of the second PC, and the new one.
                for host in ["192.0.2.20", "192.0.2.30", "192.0.2.77"] { found.yield("https://\(host):8443") }
                found.finish()
            }
        }, connect: { url, _, pin, title in
            asked.append(url)
            // Only the PC with the pinned certificate lets the connection come about.
            guard url == "https://192.0.2.77:8443", pin == mine.pinnedCertSHA256,
                  let session = try? await WebDAVSession.connect(url: "http://127.0.0.1:\(port)", link: .wifi, auth: .none, displayName: title) else { return nil }
            return (session, url)
        })
        defer { session?.disconnect() }
        XCTAssertNotNil(session)
        XCTAssertEqual(asked, ["https://192.0.2.30:8443", "https://192.0.2.77:8443"], "the old address is the other half's")
        XCTAssertEqual(Set(store.all.map(\.urlString)), ["https://192.0.2.77:8443", "https://192.0.2.30:8443"])
        XCTAssertEqual(store.savedAuth(for: second), .token("b"), "the second PC is as it was")
    }
    #endif
}
