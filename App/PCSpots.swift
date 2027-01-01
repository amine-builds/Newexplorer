import Foundation

// Build 87: which folder of which PC a favorite, a recent file or a pane means. A PC is known by its certificate, because an address can belong to
// another PC tomorrow. A folder is known by the PC's name for it and by the PC's own mark of it (`X-NX-Root-Id`), because a PC's folders can change
// their order, and "Shared" can be another folder one day.

/// A folder of a PC that is to be opened again, on the same way or on another one.
struct PCFolder: Equatable, Sendable {
    /// The PC's name for it. Nil: it was saved before Build 87, when there was the shared folder only.
    var place: String?
    /// Nil: it was saved without.
    var root: String?
    var path = "/"

    /// Always asked for by name, "shared" too. Without a name a PC opens its first folder, whichever that is now.
    var asked: String { place ?? PCPlace.shared }

    /// Why the folder that the PC has opened isn't this one. Nil: it is.
    func whyNot(_ opened: String?) -> String? { root == nil || root == opened ? nil : PCWords.another }
}

extension PCPlace {
    /// What a PC has answered to the name of a folder: nil, when it has opened this one, or why not. `places`: nil from a Companion of before
    /// Build 87, which has its shared folder only and doesn't say so.
    static func whyNot(_ asked: String, opened: String?, places: [PCPlace]?) -> String? {
        if asked == opened || (asked == shared && opened == nil && places == nil) { return nil }
        return places?.contains { $0.id == asked } == true ? PCWords.gone : PCWords.closed
    }
}

extension PaneSpot {
    var folder: PCFolder { PCFolder(place: place, root: root, path: "/" + path.joined(separator: "/")) }

    enum Owner: Equatable {
        case server(SavedWebDAVServer)
        /// It isn't saved here any more.
        case gone
        /// Saved with an address only, as before Build 87. One of these PCs can be meant.
        case unclear([SavedWebDAVServer])
    }

    /// The saved server that this folder is on.
    func owner(in servers: [SavedWebDAVServer]) -> Owner {
        let there = servers.first { $0.id == id }, pcs = servers.filter { $0.isCompanion && PCRow.fingerprint(of: $0) != nil }
        // One without its certificate has only its address. With `pc`, its answer still says whether it is the same one.
        if let there, !there.isCompanion ? pc == nil : PCRow.fingerprint(of: there) == nil { return .server(there) }
        if let pc {
            let its = pcs.filter { PCRow.fingerprint(of: $0) == pc && Self.base(of: $0.id) == Self.base(of: id) }
            return (its.first { $0.id == id } ?? its.first).map(Owner.server) ?? .gone
        }
        guard there != nil || id?.contains("|" + WebDAVAuthKind.token.rawValue + "|") == true else { return .gone }
        var seen = Set<String?>()
        let all = pcs.filter { seen.insert(PCRow.fingerprint(of: $0)).inserted }
        return all.isEmpty ? .gone : .unclear(all)
    }

    /// The same folder, on the PC that was meant.
    func on(_ server: SavedWebDAVServer) -> PaneSpot {
        var spot = self
        spot.id = server.id
        spot.pc = PCRow.fingerprint(of: server)
        spot.place = place ?? PCPlace.shared
        return spot
    }

    /// For one with an address only. It is clear while only one PC is known here, and this address is the one of that PC.
    func bound(in servers: [SavedWebDAVServer], known: Set<String>) -> PaneSpot {
        guard kind == .webdav, pc == nil, known.count == 1, let there = servers.first(where: { $0.id == id && $0.isCompanion }),
              let pc = PCRow.fingerprint(of: there), known.contains(pc) else { return self }
        return on(there)
    }

    /// The path of the address in `SavedWebDAVServer.id`.
    private static func base(of id: String?) -> String {
        let path = id.flatMap { URL(string: String($0.prefix { $0 != "|" })) }?.path ?? ""
        return path.split(separator: "/").joined(separator: "/")
    }
}

/// What was saved before Build 87 gets its PC at the first start, before a PC can be added or removed. Later nobody can tell any more which one it
/// was, so then the app asks.
enum OldSpots {
    static let doneKey = "spotsKnowTheirPC.v1"

    static func bind(in defaults: UserDefaults, servers: [SavedWebDAVServer], trusted: Set<String>) {
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)
        let known = trusted.union(servers.filter(\.isCompanion).map { PCRow.fingerprint(of: $0) ?? $0.id })
        func change<Saved: Codable>(_ key: String, _ work: (inout Saved) -> Void) {
            guard let data = defaults.data(forKey: key), var saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
            work(&saved)
            if let new = try? JSONEncoder().encode(saved) { defaults.set(new, forKey: key) }
        }
        change("favoriteLocations") { (all: inout [FavoriteLocation]) in for n in all.indices { all[n].spot = all[n].spot.bound(in: servers, known: known) } }
        change("recentFiles") { (all: inout [RecentFile]) in for n in all.indices { all[n].folder.spot = all[n].folder.spot.bound(in: servers, known: known) } }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("savedFolder.") && key.hasSuffix(".spot") {
            change(key) { (spot: inout PaneSpot) in spot = spot.bound(in: servers, known: known) }
        }
    }
}
