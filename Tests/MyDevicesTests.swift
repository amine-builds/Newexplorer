import Combine
import SwiftUI
import XCTest
@testable import Newexplorer

/// Build 85, My devices: which PCs stand in the list, whether each one is here now and how, or when it was here last.
final class MyDevicesTests: XCTestCase {
    private let a = String(repeating: "A1", count: 32), b = String(repeating: "B2", count: 32), c = String(repeating: "C3", count: 32)
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func pc(_ name: String, _ pin: String?, host: String = "192.0.2.10") -> SavedWebDAVServer {
        SavedWebDAVServer(urlString: "https://\(host):8443", authKind: .token, username: "", displayName: name, pinnedCertSHA256: pin, isCompanion: true)
    }
    private func trusted(_ pin: String, disconnected: Bool = false, state: PCTrustState = .trusted) -> PCTrustRecord {
        PCTrustRecord(fingerprint: pin, name: "", pairingID: "1", state: state, disconnected: disconnected)
    }
    private func list(_ servers: [SavedWebDAVServer], records: [PCTrustRecord] = [], cable: (fingerprint: String?, name: String)? = nil, link: String? = nil,
                      panes: Set<String> = [], pages: [String: PCPages.Page] = [:], onWiFi: String? = nil) -> [PCRow] {
        PCRow.list(servers: servers, records: Dictionary(uniqueKeysWithValues: records.map { ($0.fingerprint, $0) }), cable: cable, link: link, panes: panes,
                   pages: pages, wantsWiFi: { $0 != nil && $0 == onWiFi })
    }

    func testThePCOnTheCableIsKnownByItsCertificateAndNotByItsName() {
        let rows = list([pc("Living-room PC", a), pc("Office laptop", b, host: "192.0.2.11")], records: [trusted(a), trusted(b)], cable: (a, "Another name"))
        XCTAssertEqual(rows.map(\.title), ["Living-room PC", "Office laptop"])
        XCTAssertEqual(rows.map(\.cable), [true, false])
        XCTAssertEqual(rows[0].inUse, .usb)
        XCTAssertEqual(rows[0].line(now: now), "Cable")
        XCTAssertEqual(rows[1].line(now: now), "Not seen yet")
        XCTAssertNil(rows[1].inUse)
    }

    func testBothWaysAndAChosenWiFi() {
        let server = pc("Living-room PC", a)
        let cable = list([server], records: [trusted(a)], cable: (a, "PC"), link: server.id)
        XCTAssertEqual(cable[0].line(now: now), "Cable, Wi-Fi ready")
        XCTAssertEqual(cable[0].inUse, .usb)
        let chosen = list([server], records: [trusted(a)], cable: (a, "PC"), link: server.id, onWiFi: a)
        XCTAssertEqual(chosen[0].line(now: now), "Wi-Fi, cable ready")
        XCTAssertEqual(chosen[0].inUse, .wifi)
        XCTAssertEqual(list([server], records: [trusted(a)], cable: (a, "PC"), onWiFi: a)[0].inUse, .usb, "without Wi-Fi the choice holds nothing up")
        XCTAssertEqual(list([server], records: [trusted(a)], panes: [a])[0].inUse, .wifi, "a folder that is open over Wi-Fi")
    }

    func testAPCThatIsAwayHasItsLastValues() {
        let seen = now.addingTimeInterval(-300)
        let rows = list([pc("Living-room PC", a)], records: [trusted(a)], pages: [a: .init(seen: seen, way: "wifi")])
        XCTAssertFalse(rows[0].here)
        XCTAssertEqual(rows[0].line(now: now), "Last seen " + DeviceWords.time(seen, now: now))
        XCTAssertNil(rows[0].free, "free space only of one that is here")
        XCTAssertEqual(PCRow.lastHere(rows)?.name, "Living-room PC")
        XCTAssertNil(PCRow.lastHere(list([pc("Living-room PC", a)])), "one that isn't trusted isn't waited for")
    }

    /// The free space of yesterday isn't shown as if it were of now, also while the PC is here.
    func testB85OldDetailsHaveTheirTime() throws {
        let details = try XCTUnwrap(PCDetails(Data(#"{"drives":[{"letter":"C","free":212000000000,"total":500000000000,"windows":true}]}"#.utf8)))
        let free = DeviceWords.size(212_000_000_000) + " free"
        func row(_ age: TimeInterval, link: Bool = true) -> PCRow {
            let server = pc("Living-room PC", a)
            return list([server], records: [trusted(a)], link: link ? server.id : nil, pages: [a: .init(seen: Date(), way: "wifi", details: details, at: Date().addingTimeInterval(-age))])[0]
        }
        XCTAssertEqual(row(20).detailsFrom(), "")
        XCTAssertEqual(row(20).free, free)
        XCTAssertTrue(row(86_400).detailsFrom().hasPrefix(" · yesterday, "), row(86_400).detailsFrom())
        XCTAssertTrue(row(86_400).free?.hasPrefix(free + " · yesterday, ") == true, row(86_400).free ?? "nothing")
        XCTAssertTrue(row(20, link: false).detailsFrom().hasPrefix(" · "), "it is away")
        XCTAssertNil(row(20, link: false).free)
        XCTAssertEqual(list([pc("Living-room PC", a)], records: [trusted(a)])[0].detailsFrom(), "")
    }

    /// Connect stands there only when it can do something. A PC that has disconnected this iPhone itself has to connect it again.
    func testB85ConnectIsOnlyThereWhenItCanHelp() {
        let server = pc("Living-room PC", a)
        XCTAssertTrue(list([server], records: [trusted(a)])[0].canConnect)
        XCTAssertTrue(list([server], records: [trusted(a, disconnected: true)])[0].canConnect)
        XCTAssertFalse(list([server], records: [trusted(a)], cable: (a, "PC"))[0].canConnect, "it is here")
        XCTAssertFalse(list([server])[0].canConnect, "not trusted")
        var paused = trusted(a)
        paused.pcPaused = true
        XCTAssertFalse(list([server], records: [paused])[0].canConnect)
        paused.disconnected = true
        XCTAssertTrue(list([server], records: [paused])[0].canConnect, "it ends the own Disconnect")
    }

    func testTrustIsSaidInTheList() {
        let server = pc("Living-room PC", a)
        XCTAssertEqual(list([server])[0].line(now: now), "Not trusted")
        XCTAssertEqual(list([server], cable: (a, "PC"))[0].line(now: now), "Cable · not trusted")
        XCTAssertEqual(list([server], records: [trusted(a, state: .pending)])[0].line(now: now), "Waits for Approve on the PC")
        let off = list([server], records: [trusted(a, disconnected: true)], cable: (a, "PC"))[0]
        XCTAssertEqual(off.line(now: now), "Disconnected here")
        XCTAssertFalse(off.open)
        XCTAssertTrue(off.trusted)
    }

    func testAPCOnTheCableThatIsNotSavedHasItsRow() {
        let rows = list([pc("Office laptop", b)], records: [trusted(b)], cable: (a, "New PC"))
        XCTAssertEqual(rows.map(\.title), ["New PC", "Office laptop"])
        XCTAssertNil(rows[0].server)
        XCTAssertEqual(rows[0].line(now: now), "Cable · not added yet")
        // An older Companion doesn't say which PC it is: then only its page for the cable has a name of its own.
        XCTAssertEqual(list([], cable: (nil, "Old PC"))[0].id, PCRow.onlyCable)
    }

    func testAnOlderCompanionOnTheCableIsTheOnlyTrustedPCOrTheOneWithItsName() {
        let two = [pc("Living-room PC", a), pc("Office laptop", b, host: "192.0.2.11")]
        XCTAssertEqual(list(two, records: [trusted(a), trusted(b)], cable: (nil, "Office laptop")).map(\.cable), [false, true])
        XCTAssertEqual(list([two[0]], records: [trusted(a)], cable: (nil, "Whatever")).map(\.cable), [true])
        let unknown = list(two, records: [trusted(a), trusted(b)], cable: (nil, "Whatever"))
        XCTAssertEqual(unknown.count, 3, "not one of the two, so it has a row of its own")
    }

    func testOnePCWithTwoAddressesIsOneRowAndTwoPCsWithOneNameAreTwo() {
        let old = pc("Living-room PC", a), new = pc("Living-room PC", a, host: "192.0.2.77")
        let one = list([old, new], records: [trusted(a)], link: new.id)
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(one[0].server, new, "the address that works")
        let two = list([old, pc("Living-room PC", c, host: "192.0.2.12")], records: [trusted(a), trusted(c)])
        XCTAssertEqual(two.count, 2)
        XCTAssertEqual(Set(two.map(\.titleWithTag)).count, 2, "the ID tells them apart")
        XCTAssertEqual(Set(two.map(\.id)).count, 2)
    }

    func testOtherServersAreNoDevices() {
        let web = SavedWebDAVServer(urlString: "https://files.example.com", authKind: .basic, username: "reader", displayName: "Files")
        XCTAssertEqual(list([web, pc("Living-room PC", a)]).map(\.title), ["Living-room PC"])
    }

    /// Trust can always be ended, also while the PC is away, and it is ended before the PC is removed: with its entry goes the key that
    /// the PC is told with.
    func testB85TrustIsEndedFirstAndThenThePCIsRemoved() {
        let server = pc("Living-room PC", a)
        XCTAssertEqual(list([server], records: [trusted(a)], cable: (a, "PC"))[0].ending, .revoke)
        XCTAssertEqual(list([server], records: [trusted(a)])[0].ending, .revoke, "it is away")
        XCTAssertEqual(list([server], records: [trusted(a, disconnected: true)])[0].ending, .revoke, "after Disconnect")
        XCTAssertEqual(list([server], records: [trusted(a, state: .pending)])[0].ending, .nothing, "Cancel request is there")
        for state in [PCTrustState.revoked, .declined, .legacy] {
            let row = list([server], records: [trusted(a, state: state)])[0]
            XCTAssertEqual(row.ending, .remove)
            XCTAssertEqual(row.removeWords, "To add it again, scan its QR code.")
        }
        XCTAssertEqual(list([server])[0].ending, .remove, "never trusted")
        XCTAssertEqual(list([], cable: (a, "New PC"))[0].ending, .nothing, "not saved")
        // Revoked here, and the PC doesn't know it yet: nothing is promised that can't be kept.
        var untold = trusted(a, state: .revokedHere)
        untold.revokedBy = "phone"
        let row = list([server], records: [untold])[0]
        XCTAssertEqual(row.ending, .remove)
        XCTAssertTrue(row.removeWords.hasPrefix("Living-room PC hasn't been told yet that you revoked its trust."), row.removeWords)
        XCTAssertFalse(row.removeWords.contains("as soon as"), row.removeWords)
        untold.revokedBy = "request"
        XCTAssertEqual(list([server], records: [untold])[0].removeWords, "To add it again, scan its QR code.")
    }

    /// One PC copies over the Wi-Fi link, and another one is chosen: the link goes there when the copy has ended.
    func testB85TheLinkStaysWhileItsPCCopies() {
        XCTAssertTrue(LinkTurn.waits(now: a, next: b, copies: [a], ended: false))
        XCTAssertTrue(LinkTurn.waits(now: a, next: b, copies: [c, nil], ended: false), "a PC that came with the PIN isn't known, so it may be this one")
        XCTAssertFalse(LinkTurn.waits(now: a, next: b, copies: [], ended: false))
        XCTAssertFalse(LinkTurn.waits(now: a, next: b, copies: [c], ended: false), "the copy of the PC on the cable")
        XCTAssertFalse(LinkTurn.waits(now: a, next: a, copies: [a], ended: false), "the same PC at a new address")
        XCTAssertFalse(LinkTurn.waits(now: a, next: nil, copies: [a], ended: false), "the link was switched off")
        XCTAssertFalse(LinkTurn.waits(now: nil, next: b, copies: [a], ended: false))
        XCTAssertFalse(LinkTurn.waits(now: a, next: b, copies: [a], ended: true), "revoked or disconnected here")
        XCTAssertTrue(LinkTurn.isEnded(trusted(a, disconnected: true)))
        XCTAssertTrue(LinkTurn.isEnded(trusted(a, state: .revokedHere)))
        XCTAssertFalse(LinkTurn.isEnded(trusted(a)))
        XCTAssertFalse(LinkTurn.isEnded(nil))
    }

    func testB85APCThatWaitsForTheLinkSaysSo() {
        let one = pc("Living-room PC", a), two = pc("Office laptop", b, host: "192.0.2.11")
        func rows(link: String?, cable: (fingerprint: String?, name: String)? = nil) -> [PCRow] {
            PCRow.list(servers: [one, two], records: [a: trusted(a), b: trusted(b)], cable: cable, link: link, panes: [], pages: [:], waiting: two.id,
                       wantsWiFi: { _ in false })
        }
        XCTAssertEqual(rows(link: one.id).map(\.waits), [false, true])
        XCTAssertEqual(rows(link: one.id)[1].line(now: now), "Waits for another PC's copy")
        XCTAssertEqual(rows(link: one.id, cable: (b, "Office laptop"))[1].line(now: now), "Cable", "over the cable it is here")
        XCTAssertEqual(LinkTurn.words(busy: "Living-room PC"),
                       "Living-room PC is copying to or from this iPhone, and the Wi-Fi link goes to one PC at a time. This PC is connected as soon as that copy has ended.")
    }

    /// A copy and its Cancel stand on the page of the PC that it belongs to.
    func testB85ACopyStandsOnThePageOfItsPC() {
        let one = pc("Living-room PC", a), two = pc("Office laptop", b, host: "192.0.2.11")
        let both = list([one, two], records: [trusted(a), trusted(b)], cable: (b, "Office laptop"), link: one.id)
        XCTAssertEqual(both.map { $0.has(copyOf: a) }, [true, false])
        XCTAssertEqual(both.map { $0.has(copyOf: b) }, [false, true])
        XCTAssertEqual(both.map { $0.has(copyOf: nil) }, [false, false], "a PC that came with the PIN: it can be either")
        XCTAssertEqual(both.map { $0.has(copyOf: c) }, [false, false])
        let alone = list([one, two], records: [trusted(a), trusted(b)], link: one.id)
        XCTAssertEqual(alone.map { $0.has(copyOf: a) }, [true, false])
        XCTAssertEqual(alone.map { $0.has(copyOf: nil) }, [false, false], "only one is here now, and the other one may have started it before it went")
    }

    func testWhatPCsMaySeeInAFewWords() {
        XCTAssertEqual(SharedPlacesPage.words([]), "Nothing")
        XCTAssertEqual(SharedPlacesPage.words(["Photos"]), "Photos")
        XCTAssertEqual(SharedPlacesPage.words(["Photos", "App files"]), "Photos and App files")
        XCTAssertEqual(SharedPlacesPage.words(["Photos", "App files", "On My iPhone", "iCloud Drive"]), "Photos, App files and 2 more")
    }

    /// What is chosen on a page goes to the pane that was chosen, once.
    @MainActor
    func testAnOpeningGoesToItsPane() async {
        let devices = MyDevices()
        devices.panel = true
        var got: [MyDevices.Opening] = []
        let came = expectation(description: "the pane hears it")
        let listener = devices.openings.sink { got.append($0); came.fulfill() }
        devices.open(.cable, in: "B")
        XCTAssertFalse(devices.panel, "the panel makes room")
        await fulfillment(of: [came], timeout: 5)
        XCTAssertEqual(got, [.init(pane: "B", what: .cable)])
        listener.cancel()
    }

    #if os(iOS)
    private struct Panes: View {
        let a: Pane, b: Pane
        let transfers = TransferCenter()
        var body: some View { VStack(spacing: 0) { pane(a, "B85A", b); pane(b, "B85B", a) } }
        private func pane(_ one: Pane, _ label: String, _ other: Pane) -> some View {
            PaneView(pane: one, other: other, targets: [], transfers: transfers, label: label, off: false, canPaste: false, renameAlias: { _ in },
                     pick: { _ in }, copy: { _ in }, paste: {}, scan: {}, comparePanes: {}, batchRename: { _ in }, send: { _, _ in }, receive: { _, _ in },
                     archive: { _, _, _ in }, compress: { _, _ in }, createFile: { _ in }, editText: { _, _ in }, exportSCAD: { _, _ in },
                     action: { _ in }, confirmDelete: { _ in })
        }
    }

    /// Both real panes listen, and only the one that was chosen opens something. Nothing answers at the address, so that pane says it.
    @MainActor
    func testB85TheChosenPaneOpensWhatWasChosen() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), a = Pane(label: "B85A"), b = Pane(label: "B85B")
        window.rootViewController = UIHostingController(rootView: Panes(a: a, b: b))
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let nobody = SavedWebDAVServer(urlString: "http://127.0.0.1:9", authKind: .none, username: "", displayName: "Fixture")
        MyDevices.shared.open(.webdav(nobody), in: "B85B")
        for _ in 0..<200 where b.info == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(b.info?.hasPrefix("Couldn’t connect to Fixture.") == true, "the pane didn't listen: \(b.info ?? "nothing")")
        XCTAssertNil(a.info)
    }

    private final class Open: ObservableObject { @Published var isOpen = false }
    private struct Page: View {
        @ObservedObject var open: Open
        var body: some View {
            // Only a picture, as the buttons at the top of the main screen.
            Button {} label: { Image(systemName: "star").frame(width: 160, height: 60).contentShape(Rectangle()) }
                .accessibilityLabel("Under the panel")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .modifier(SidePanel(isOpen: $open.isOpen, animation: Motion.standard.spring(false)) {
                    Button("In the panel") {}.frame(maxWidth: .infinity, maxHeight: .infinity)
                })
        }
    }
    private struct Spoken { var names: [String: CGRect] = [:], modal: Set<String>? }
    /// What VoiceOver can go to, with its place. As soon as something is modal, only what is in it counts.
    @MainActor private func spoken(_ thing: NSObject, _ out: inout Spoken, inModal: Bool = false) {
        if (thing as? UIView)?.isHidden == true || thing.accessibilityElementsHidden { return }
        let inModal = inModal || thing.accessibilityViewIsModal
        if inModal, out.modal == nil { out.modal = [] }
        if let name = thing.accessibilityLabel, thing.isAccessibilityElement {
            out.names[name] = thing.accessibilityFrame
            if inModal { out.modal?.insert(name) }
        }
        for case let one as NSObject in thing.accessibilityElements ?? [] { spoken(one, &out, inModal: inModal) }
        for one in (thing as? UIView)?.subviews ?? [] { spoken(one, &out, inModal: inModal) }
    }
    /// What VoiceOver finds under a finger: the same question to iOS as in a test with a finger. Nil when iOS has no answer to it here.
    @MainActor private func underTheFinger(_ point: CGPoint, in window: UIWindow) -> String? {
        typealias Ask = @convention(c) (NSObject, Selector, CGPoint, UIEvent?) -> Unmanaged<AnyObject>?
        let question = NSSelectorFromString("accessibilityHitTest:withEvent:")
        guard window.responds(to: question), let ask = window.method(for: question) else { return nil }
        guard let found = unsafeBitCast(ask, to: Ask.self)(window, question, point, nil)?.takeUnretainedValue() as? NSObject else { return "nothing" }
        return (found.accessibilityLabel ?? "no name") + (found.accessibilityTraits.contains(.button) ? ", button" : "")
    }

    /// While the panel is there VoiceOver knows nothing but the panel, and afterwards nothing of it. Then a finger finds the button again at its
    /// place. It didn't, because the page behind the panel was hidden and came back.
    @MainActor
    func testB85NothingOfThePanelStaysBehind() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), open = Open()
        window.rootViewController = UIHostingController(rootView: Page(open: open))
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        func now() async throws -> Spoken {
            try await Task.sleep(nanoseconds: 1_200_000_000)
            var out = Spoken()
            spoken(window, &out)
            return out
        }
        let before = try await now()
        guard Set(before.names.keys) == ["Under the panel"], let place = before.names["Under the panel"] else {
            throw XCTSkip("iOS makes this list only when something like VoiceOver asks for it: \(before.names)")
        }
        let middle = CGPoint(x: place.midX, y: place.midY), found = underTheFinger(middle, in: window)
        for round in 1...2 {
            open.isOpen = true
            let during = try await now()
            XCTAssertEqual(during.modal, ["In the panel"], "round \(round): \(during.names)")
            open.isOpen = false
            let after = try await now()
            XCTAssertEqual(Set(after.names.keys), ["Under the panel"], "round \(round)")
            XCTAssertNil(after.modal, "round \(round)")
            XCTAssertEqual(underTheFinger(middle, in: window), found, "round \(round): what lies under the finger, before it was \(found ?? "not known")")
        }
        // Closed before it is quite open.
        open.isOpen = true
        try await Task.sleep(nanoseconds: 60_000_000)
        open.isOpen = false
        let after = try await now()
        XCTAssertEqual(Set(after.names.keys), ["Under the panel"])
        XCTAssertEqual(underTheFinger(middle, in: window), found)
    }
    #endif
}
