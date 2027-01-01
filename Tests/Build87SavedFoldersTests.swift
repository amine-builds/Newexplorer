import XCTest
@testable import Newexplorer

/// Build 87: a favorite and a pane that opens again go to the folder that was chosen, on the PC that was meant, or nowhere. The table: a favorite
/// and a pane, "Shared" and another folder, another order, a folder that was removed and added again, one PC and two PCs, before and after a
/// restart of the app, with what Build 86 had saved.
final class Build87SavedFoldersTests: XCTestCase {
    private let plans = "0123456789abcdef", media = "fedcba9876543210"

    /// A made-up PC. Its first folder opens when nobody says which one.
    private struct PC {
        let name: String, fingerprint: String
        var address: String
        /// The PC's name for a folder, and its own mark of it.
        var folders: [(place: String, root: String)]
        var server: SavedWebDAVServer {
            SavedWebDAVServer(urlString: address, authKind: .token, username: "", displayName: name, pinnedCertSHA256: fingerprint, isCompanion: true)
        }
    }

    private func office() -> PC {
        PC(name: "Office", fingerprint: String(repeating: "A1", count: 32), address: "https://192.0.2.10:8443",
           folders: [(PCPlace.shared, "office-shared"), (plans, "office-plans")])
    }
    private func studio() -> PC {
        PC(name: "Studio", fingerprint: String(repeating: "B2", count: 32), address: "https://192.0.2.20:8443",
           folders: [(PCPlace.shared, "studio-shared"), (plans, "studio-plans")])
    }

    /// What a pane saves when it has this folder open.
    private func spot(_ pc: PC, _ place: String) -> PaneSpot {
        PaneSpot(kind: .webdav, place: place, id: pc.server.id, path: ["2026"], pc: pc.fingerprint, root: pc.folders.first { $0.place == place }?.root)
    }
    /// What Build 86 saved: the address, and "Shared" had no name.
    private func old(_ pc: PC) -> PaneSpot { PaneSpot(kind: .webdav, id: pc.server.id, path: ["2026"]) }

    /// What opens now: the PC and its folder, or why nothing does.
    private func opens(_ spot: PaneSpot, _ pcs: [PC], saved: [SavedWebDAVServer]? = nil) -> String {
        switch spot.owner(in: saved ?? pcs.map(\.server)) {
        case .gone: return "no PC"
        case let .unclear(those): return "asks " + those.map(\.title).joined(separator: ", ")
        case let .server(server):
            // The address leads to whoever is there now, and a pinned certificate lets only its own PC in.
            guard let pc = pcs.first(where: { $0.fingerprint == server.pinnedCertSHA256 }) else { return "nobody" }
            let folder = spot.folder, opened = pc.folders.first { $0.place == folder.asked }
            if let why = PCPlace.whyNot(folder.asked, opened: opened?.place, places: pc.folders.map { PCPlace(id: $0.place, name: $0.place, level: .all) }) {
                return why == PCWords.closed ? "closed" : why
            }
            return folder.whyNot(opened?.root) == nil ? pc.name + " " + (opened?.root ?? "") + folder.path : "another folder"
        }
    }

    func testB87TableOfFavoritesAndPanes() throws {
        for restarted in [false, true] {
            for kind in ["favorite", "pane"] {
                /// Kept as the app keeps it: in the list of favorites, or as the folder of a pane.
                func kept(_ spot: PaneSpot) throws -> PaneSpot {
                    guard restarted else { return spot }
                    if kind == "pane" { return try JSONDecoder().decode(PaneSpot.self, from: JSONEncoder().encode(spot)) }
                    let one = FavoriteLocation(title: "2026", spot: spot, bookmark: nil)
                    return try JSONDecoder().decode([FavoriteLocation].self, from: JSONEncoder().encode([one]))[0].spot
                }
                for (place, own) in [(PCPlace.shared, "office-shared"), (plans, "office-plans")] {
                    let row = "\(kind), \(place), restarted: \(restarted)"
                    func check(_ result: String, _ pcs: [PC], saved: [SavedWebDAVServer]? = nil, _ what: String, line: UInt = #line) throws {
                        XCTAssertEqual(opens(try kept(spot(office(), place)), pcs, saved: saved), result, row + ", " + what, line: line)
                    }
                    let here = "Office \(own)/2026"
                    try check(here, [office()], "as it was")

                    // One PC, and its folders change.
                    var pc = office()
                    pc.folders.reverse()
                    try check(here, [pc], "another order")
                    pc.folders.insert((media, "office-media"), at: 0)
                    try check(here, [pc], "a new first folder")
                    let removed = pc.folders.filter { $0.place != place }
                    try check("closed", [{ var it = pc; it.folders = removed; return it }()], "removed")
                    pc.folders = removed + [(place, own)]
                    try check(here, [pc], "removed and added again")
                    pc.folders = removed + [(place, "office-other")]
                    try check("another folder", [pc], "the same name for another folder")

                    // The PC has a new address.
                    var moved = office()
                    moved.address = "https://192.0.2.77:8443"
                    try check(here, [moved], "a new address")

                    // Two PCs, in both orders of the list.
                    for both in [[office(), studio()], [studio(), office()]] { try check(here, both, "two PCs") }
                    var guest = studio()
                    guest.address = office().address
                    for both in [[moved, guest], [guest, moved]] { try check(here, both, "the other PC has its address now") }
                    try check("no PC", [guest], "the other PC has its address, and this one isn't saved any more")
                    try check("no PC", [studio()], "only the other PC is saved")
                    try check("no PC", [], "no PC is saved")
                }
            }
        }
    }

    /// The same with what Build 86 has saved. At the first start one PC is clear. Later, or with two, the app asks.
    func testB87TableOfWhatBuild86HasSaved() throws {
        let (office, studio) = (office(), studio())
        var guest = studio
        guest.address = office.address
        func start(_ pcs: [PC], trusted: [String] = []) -> PaneSpot {
            old(office).bound(in: pcs.map(\.server), known: Set(pcs.map(\.fingerprint) + trusted))
        }
        // One PC.
        XCTAssertEqual(start([office]).pc, office.fingerprint)
        XCTAssertEqual(opens(start([office]), [office]), "Office office-shared/2026")
        var reversed = office
        reversed.folders.reverse()
        XCTAssertEqual(opens(start([office]), [reversed]), "Office office-shared/2026", "it was the shared folder, not the first one")
        XCTAssertEqual(opens(start([office]), [guest]), "no PC", "its address is the one of another PC now")
        // Two PCs: nobody knows which one was at this address when it was saved.
        for both in [[office, studio], [studio, office], [guest]] {
            let spot = start(both, trusted: [office.fingerprint])
            XCTAssertNil(spot.pc)
            XCTAssertTrue(opens(spot, both).hasPrefix("asks "), opens(spot, both))
        }
        XCTAssertEqual(old(office).owner(in: [office.server, studio.server]), .unclear([office.server, studio.server]))
        // The address is nobody's any more, and there is a PC.
        XCTAssertEqual(opens(old(office), [studio]), "asks Studio")
        XCTAssertEqual(opens(old(office), []), "no PC")
        // The answer is remembered, and after it nothing is asked.
        for pc in [office, studio] {
            let answered = old(office).on(pc.server)
            XCTAssertEqual(opens(answered, [studio, office]), pc.name + " " + pc.name.lowercased() + "-shared/2026")
            XCTAssertEqual(try JSONDecoder().decode(PaneSpot.self, from: JSONEncoder().encode(answered)), answered)
        }
    }

    /// A server that isn't a PC with Companion has its address only, as before. So has a PC that was saved without its certificate.
    func testB87OtherServersAreKnownByTheirAddress() {
        let cloud = SavedWebDAVServer(urlString: "https://files.example.com/dav", authKind: .basic, username: "me")
        let bare = SavedWebDAVServer(urlString: "http://192.0.2.10:8443", authKind: .token, username: "", isCompanion: true)
        let spot = PaneSpot(kind: .webdav, id: cloud.id, path: ["Work"])
        XCTAssertEqual(spot.owner(in: [office().server, cloud]), .server(cloud))
        XCTAssertEqual(spot.owner(in: [office().server]), .gone)
        XCTAssertEqual(spot.folder.path, "/Work")
        XCTAssertEqual(PaneSpot(kind: .webdav, id: bare.id).owner(in: [bare]), .server(bare))
        XCTAssertEqual(PaneSpot(kind: .webdav, id: bare.id).folder.path, "/")
        // The same PC under two paths: each folder keeps its own.
        var (root, sub) = (office().server, office().server)
        root = SavedWebDAVServer(urlString: "https://192.0.2.10:8443", authKind: .token, username: "", pinnedCertSHA256: office().fingerprint, isCompanion: true)
        sub = SavedWebDAVServer(urlString: "https://192.0.2.10:8443/sub/", authKind: .token, username: "", pinnedCertSHA256: office().fingerprint, isCompanion: true)
        for one in [root, sub] { XCTAssertEqual(PaneSpot(kind: .webdav, id: one.id, pc: office().fingerprint).owner(in: [root, sub]), .server(one)) }
        XCTAssertEqual(PaneSpot(kind: .webdav, id: sub.id, pc: office().fingerprint).owner(in: [root]), .gone)
    }

    /// The first start of this version gives what was saved before its PC, in every list, and only this once.
    func testB87TheFirstStartGivesOldFavoritesTheirPC() throws {
        let suite = "old-spots-" + UUID().uuidString, office = office(), studio = studio()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let files = FavoriteLocation(title: "App files", spot: PaneSpot(kind: .appFiles), bookmark: nil)
        let mine = FavoriteLocation(title: "2026", spot: old(office), bookmark: nil)
        func save() throws {
            defaults.set(try JSONEncoder().encode([files, mine]), forKey: "favoriteLocations")
            defaults.set(try JSONEncoder().encode([RecentFile(name: "a.txt", folder: mine)]), forKey: "recentFiles")
            defaults.set(try JSONEncoder().encode(old(office)), forKey: "savedFolder.A.spot")
        }
        func read() throws -> [PaneSpot] {
            let all = try JSONDecoder().decode([FavoriteLocation].self, from: XCTUnwrap(defaults.data(forKey: "favoriteLocations")))
            XCTAssertEqual(all.map(\.title), ["App files", "2026"])
            XCTAssertEqual(all[0].spot, files.spot)
            let recent = try JSONDecoder().decode([RecentFile].self, from: XCTUnwrap(defaults.data(forKey: "recentFiles")))
            return try [all[1].spot, recent[0].folder.spot, JSONDecoder().decode(PaneSpot.self, from: XCTUnwrap(defaults.data(forKey: "savedFolder.A.spot")))]
        }
        try save()
        OldSpots.bind(in: defaults, servers: [office.server], trusted: [office.fingerprint])
        XCTAssertEqual(try read(), Array(repeating: old(office).on(office.server), count: 3))
        XCTAssertEqual(try read().map(\.place), Array(repeating: PCPlace.shared, count: 3))

        // Later it isn't clear any more, also when only one PC is left.
        try save()
        OldSpots.bind(in: defaults, servers: [office.server], trusted: [])
        XCTAssertEqual(try read(), Array(repeating: old(office), count: 3))

        // Two PCs at the first start: one of them is only known from before.
        for (servers, trusted) in [([office.server, studio.server], []), ([office.server], [office.fingerprint, studio.fingerprint])] {
            try save()
            defaults.removeObject(forKey: OldSpots.doneKey)
            OldSpots.bind(in: defaults, servers: servers, trusted: Set(trusted))
            XCTAssertEqual(try read(), Array(repeating: old(office), count: 3))
        }
    }

    // MARK: From outside

    /// Each pane keeps the folder that it has open, and a try that went wrong is made again for the folder that it was for.
    @MainActor
    func testB87FromOutsideEachPaneGetsItsOwnFolder() async {
        typealias Plan = (pane: String, folder: PCFolder?)
        let shared = PCFolder(place: PCPlace.shared, root: "1", path: "/2026"), other = PCFolder(place: plans, root: "2", path: "/House")
        func check(_ plan: [Plan], _ wanted: [Plan], _ what: String, line: UInt = #line) {
            XCTAssertEqual(plan.map(\.pane), wanted.map(\.pane), what, line: line)
            XCTAssertEqual(plan.map(\.folder), wanted.map(\.folder), what, line: line)
        }
        func plan(_ pane: String? = nil, _ folder: PCFolder? = nil, open: [(pane: String, folder: PCFolder)] = [], last: AwayOpening.Try? = nil) -> [Plan] {
            AwayOpening.plan(pane: pane, folder: folder, open: open, last: last)
        }
        let both: [(pane: String, folder: PCFolder)] = [("A", shared), ("B", other)]
        check(plan(), [("A", nil)], "nothing is open")
        check(plan(open: both), [("A", shared), ("B", other)], "both panes")
        check(plan(open: [both[1]]), [("B", other)], "only pane B")
        check(plan("A", other, open: both), [("A", other)], "chosen for this pane")
        check(plan(last: .init(pane: "B", folder: other)), [("B", other)], "once more, for a pane that had nothing open")
        check(plan(open: both, last: .init(pane: "B", folder: shared, beside: other)), [("B", shared), ("A", shared)], "once more, for what was chosen")
        check(plan(open: both, last: .init(pane: "B", folder: shared)), [("B", other), ("A", shared)], "a folder was opened there since")
        check(plan(last: .init(pane: "A", folder: other, isClosed: true)), [("A", nil)], "the PC doesn't open that one any more")
        XCTAssertEqual(PCFolder().asked, PCPlace.shared, "never the first one without a word")
    }
}
