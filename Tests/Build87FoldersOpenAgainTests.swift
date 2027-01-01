import XCTest
@testable import Newexplorer

/// Build 87: the table of `Build87SavedFoldersTests`, with a real pane and made-up PCs that answer.
final class Build87FoldersOpenAgainTests: MadeUpCableTestCase {
    private let plans = "0123456789abcdef"
    private let folders = [PCWithFolders.Folder(id: PCPlace.shared, name: "Shared", level: "all"), PCWithFolders.Folder(id: "0123456789abcdef", name: "Plans", level: "look")]

    private func entry(_ url: String, _ name: String, _ pc: String) -> SavedWebDAVServer {
        SavedWebDAVServer(urlString: url, authKind: .none, username: "", displayName: name, pinnedCertSHA256: pc, isCompanion: true)
    }

    @MainActor private func forget(_ pane: Pane) {
        for end in ["", ".spot", ".active", ".place"] { UserDefaults.standard.removeObject(forKey: "savedFolder." + pane.label + end) }
    }

    /// The PC and the folder that the pane has open: its name on the PC, and the PC's mark of it.
    @MainActor private func shown(_ pane: Pane) -> String? {
        guard case let .webdav(session, path) = pane.location else { return nil }
        return [session.capabilities.peerID, session.capabilities.placeID, session.capabilities.rootID, path].compactMap { $0 }.joined(separator: " ")
    }

    @MainActor
    func testB87AFavoriteAndAPaneGoBackToTheirOwnFolder() async throws {
        let store = SavedWebDAVServers.shared
        for place in [PCPlace.shared, plans] {
            let office = try PCWithFolders(folders), url = try office.start()
            let server = entry(url, "Made-up office", PCWithFolders.peer)
            let pane = Pane(label: "Build87-" + UUID().uuidString)
            pane.isOffWiFi = { false }
            defer { office.stop(); store.forget(server); forget(pane) }
            XCTAssertTrue(store.remember(server, auth: .none))
            let connected = try await pane.connectWebDAV(server, place: place)
            XCTAssertTrue(connected)
            guard case let .webdav(session, _) = pane.location else { return XCTFail("it didn't open") }
            await pane.open(.webdav(session, "/2026"))
            let own = try XCTUnwrap(shown(pane))
            let favorite = FavoriteLocation(title: "2026", spot: try XCTUnwrap(pane.favoriteSpot), bookmark: nil)
            XCTAssertEqual(favorite.spot, PaneSpot(kind: .webdav, place: place, id: server.id, path: ["2026"], pc: PCWithFolders.peer, root: session.capabilities.rootID))

            /// Once from the favorites, and once as the app starts again with this folder in the pane.
            func again(_ result: String?, _ words: String?, _ what: String, line: UInt = #line) async throws {
                UserDefaults.standard.set(try JSONEncoder().encode(favorite.spot), forKey: "savedFolder." + pane.label + ".spot")
                let started = Pane(label: pane.label)
                started.isOffWiFi = { false }
                await started.start()
                XCTAssertEqual(shown(started), result, what + ", a pane, " + place, line: line)
                if let words { XCTAssertEqual(started.info, words, what, line: line) }
                await pane.open(.appFiles)
                await pane.openFavorite(favorite)
                XCTAssertEqual(shown(pane), result, what + ", a favorite, " + place, line: line)
                XCTAssertEqual(pane.info, words, what, line: line)
                XCTAssertNil(pane.whichPC, what, line: line)
            }
            try await again(own, nil, "as it was")
            office.set(folders.reversed())
            try await again(own, nil, "another order")
            office.set([PCWithFolders.Folder(id: "fedcba9876543210", name: "Media", level: "all")] + folders.reversed())
            try await again(own, nil, "a new first folder")
            office.set(folders.filter { $0.id != place })
            try await again(nil, PCWords.closed, "removed")
            office.set(folders)
            try await again(own, nil, "added again")
            office.swap(place)
            try await again(nil, PCWords.another, "the same name for another folder")
        }
    }

    /// Another PC has the address now, and it is saved here too.
    @MainActor
    func testB87AnotherPCAtTheAddressIsNeverOpened() async throws {
        let store = SavedWebDAVServers.shared, guest = String(repeating: "CD", count: 32)
        let first = try PCWithFolders(folders), second = try PCWithFolders(folders)
        let url = try first.start(), newURL = try second.start()
        let pane = Pane(label: "Build87-" + UUID().uuidString)
        pane.isOffWiFi = { false }
        let server = entry(url, "Made-up office", PCWithFolders.peer), other = entry(url, "Made-up studio", guest), moved = entry(newURL, "Made-up office", PCWithFolders.peer)
        defer { first.stop(); second.stop(); for one in [server, other, moved] { store.forget(one) }; forget(pane) }
        XCTAssertTrue(store.remember(server, auth: .none))
        _ = try await pane.connectWebDAV(server, place: plans)
        let own = try XCTUnwrap(shown(pane))
        let favorite = FavoriteLocation(title: "Plans", spot: try XCTUnwrap(pane.favoriteSpot), bookmark: nil)
        await pane.open(.appFiles)

        first.become(guest)
        XCTAssertTrue(store.remember(other, auth: .none))
        XCTAssertFalse(store.all.contains(server), "the same address, so it took its place in the list")
        _ = first.asked()
        await pane.openFavorite(favorite)
        XCTAssertNil(shown(pane))
        XCTAssertEqual(pane.info, PCWords.notSaved)
        XCTAssertTrue(first.asked().isEmpty, "it isn't even asked")

        // The PC itself is saved again, at its new address.
        XCTAssertTrue(store.remember(moved, auth: .none))
        await pane.openFavorite(favorite)
        XCTAssertEqual(shown(pane), own)
        XCTAssertTrue(first.asked().isEmpty)
        XCTAssertEqual(pane.favoriteSpot?.id, moved.id)
    }

    /// A favorite of Build 86 has an address only. With more than one PC the app asks, and nothing opens before the answer.
    @MainActor
    func testB87AnOldFavoriteAsksWhichPCItMeans() async throws {
        let store = SavedWebDAVServers.shared, guest = String(repeating: "CD", count: 32)
        let first = try PCWithFolders(folders.reversed()), second = try PCWithFolders(folders)
        second.become(guest)
        let office = entry(try first.start(), "Made-up office", PCWithFolders.peer), studio = entry(try second.start(), "Made-up studio", guest)
        let pane = Pane(label: "Build87-" + UUID().uuidString)
        pane.isOffWiFi = { false }
        defer { first.stop(); second.stop(); for one in [office, studio] { store.forget(one) }; forget(pane) }
        for one in [office, studio] { XCTAssertTrue(store.remember(one, auth: .none)) }
        var then = 0
        // Saved as it was at the address of the one. The answer says that it was the other.
        let old = FavoriteLocation(title: "2026", spot: PaneSpot(kind: .webdav, id: studio.id, path: ["2026"]), bookmark: nil)
        await pane.openFavorite(old) { then += 1 }
        let question = try XCTUnwrap(pane.whichPC)
        XCTAssertTrue([office, studio].allSatisfy(question.pcs.contains))
        XCTAssertNil(shown(pane))
        XCTAssertEqual(then, 0)
        XCTAssertTrue(first.asked().isEmpty && second.asked().isEmpty)
        await pane.opens(question, on: office)
        XCTAssertEqual(shown(pane), [PCWithFolders.peer, PCPlace.shared, String(repeating: "C1", count: 32), "/2026"].joined(separator: " "), "the shared folder, which isn't the first one here")
        XCTAssertEqual(then, 1)

        // A pane with such a folder opens nothing by itself.
        UserDefaults.standard.set(try JSONEncoder().encode(old.spot), forKey: "savedFolder." + pane.label + ".spot")
        let started = Pane(label: pane.label)
        started.isOffWiFi = { false }
        _ = second.asked()
        await started.start()
        XCTAssertNil(shown(started))
        XCTAssertEqual(started.info, PCWords.onlyAddress)
        XCTAssertTrue(second.asked().isEmpty)
    }

    /// On the cable a PC has another address than the saved one, and its folder is still one of this PC. An address alone never makes another PC.
    @MainActor
    func testB87ThePCOnTheCableIsTheSavedOne() async throws {
        let suite = "cable-match-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pc = try PCWithFolders(folders), url = try pc.start()
        let session = try await WebDAVSession.connect(url: url, link: .usb, auth: .none, place: plans)
        defer { session.disconnect(); pc.stop() }
        let store = SavedWebDAVServers(defaults: defaults, keys: MemoryKeyStore())
        let guest = entry(url, "Made-up studio", String(repeating: "CD", count: 32)), home = entry("https://192.0.2.10:8443", "Made-up office", PCWithFolders.peer)
        XCTAssertTrue(store.remember(guest, auth: .none))
        XCTAssertNil(store.match(session), "the same address, and another PC")
        XCTAssertTrue(store.remember(home, auth: .none))
        XCTAssertEqual(store.match(session), home)
    }

    /// The answer stays with the favorite, and with a recent file of this folder.
    @MainActor
    func testB87TheAnswerStaysWithTheFavorite() throws {
        let suite = "which-pc-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = entry("https://192.0.2.10:8443", "Made-up office", PCWithFolders.peer)
        let old = FavoriteLocation(title: "2026", spot: PaneSpot(kind: .webdav, id: server.id, path: ["2026"]), bookmark: nil)
        defaults.set(try JSONEncoder().encode([old]), forKey: "favoriteLocations")
        defaults.set(try JSONEncoder().encode([RecentFile(name: "a.txt", folder: old)]), forKey: "recentFiles")
        let new = old.spot.on(server)
        FavoriteLocations(defaults: defaults).means(old.id, new)
        RecentFiles(defaults: defaults).means(old.id, new)
        XCTAssertEqual(FavoriteLocations(defaults: defaults).items.map(\.spot), [new])
        XCTAssertEqual(RecentFiles(defaults: defaults).items.map(\.folder.spot), [new])
    }
}
