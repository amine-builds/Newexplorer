import SwiftUI

@MainActor
final class ExtraTabs: ObservableObject {
    struct Tab: Identifiable {
        let index: Int
        let pane: Pane
        var id: Int { index }
    }
    @Published private(set) var entries: [Tab]
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let indices = defaults.array(forKey: "extraTabs") as? [Int] ?? []
        entries = Array(Set(indices.filter { $0 >= 2 })).sorted().map { Tab(index: $0, pane: Pane(label: "extra.\($0)")) }
    }
    func add() -> Tab {
        let index = max(entries.last?.index ?? 1, defaults.integer(forKey: "lastExtraTab")) + 1
        let tab = Tab(index: index, pane: Pane(label: "extra.\(index)"))
        entries.append(tab)
        defaults.set(index, forKey: "lastExtraTab")
        defaults.set(entries.map(\.index), forKey: "extraTabs")
        Task { await tab.pane.start() }
        return tab
    }
    func remove(_ index: Int) {
        if let tab = entries.first(where: { $0.index == index }) {
            tab.pane.dropOpening()
            PaneDrag.end(from: tab.pane)
        }
        entries.removeAll { $0.index == index }
        defaults.set(entries.map(\.index), forKey: "extraTabs")
        let prefix = "savedFolder.extra.\(index)"
        for key in defaults.dictionaryRepresentation().keys where key == prefix || key.hasPrefix(prefix + ".") {
            defaults.removeObject(forKey: key)
        }
    }
}

struct FavoriteLocation: Codable, Identifiable {
    var id = UUID()
    let title: String
    var spot: PaneSpot
    let bookmark: Data?
    var pathKey: String? = nil
}

@MainActor
final class FavoriteLocations: ObservableObject {
    static let shared = FavoriteLocations()
    @Published private(set) var items: [FavoriteLocation]
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.data(forKey: "favoriteLocations").flatMap { try? JSONDecoder().decode([FavoriteLocation].self, from: $0) } ?? []
    }
    func add(from pane: Pane) throws {
        guard let spot = pane.favoriteSpot else { return }
        var bookmark: Data?
        var pathKey: String?
        if spot.kind == .folder, case let .folder(grant, url) = pane.location {
            bookmark = try grant.bookmark()
            pathKey = url.standardizedFileURL.resolvingSymlinksInPath().path
        }
        let item = FavoriteLocation(title: pane.location.addressText, spot: spot, bookmark: bookmark, pathKey: pathKey)
        guard !items.contains(where: { existing in
            if let pathKey {
                if let existingPath = existing.pathKey { return existingPath == pathKey }
                if existing.spot == spot, let data = existing.bookmark,
                   let (grant, _) = try? FolderGrant.restore(data) {
                    let resolved = PaneSpot.descend(grant.url, existing.spot.path).standardizedFileURL.resolvingSymlinksInPath().path
                    return resolved == pathKey
                }
                return false
            }
            return existing.spot == spot && existing.title == item.title
        }) else { return }
        items.append(item)
        save()
    }
    func remove(_ item: FavoriteLocation) { items.removeAll { $0.id == item.id }; save() }
    /// Build 87: now it is known which folder of which PC this one means.
    func means(_ id: UUID, _ spot: PaneSpot) {
        guard let n = items.firstIndex(where: { $0.id == id }), items[n].spot != spot else { return }
        items[n].spot = spot
        save()
    }
    private func save() {
        defaults.set(try? JSONEncoder().encode(items), forKey: "favoriteLocations")
        // Siri and Shortcuts offer the favorites by name.
        NewExplorerShortcuts.updateAppShortcutParameters()
    }
}

// Files opened in the viewer lately, newest first, so they can be opened again from the location menu.
struct RecentFile: Codable, Identifiable {
    var id = UUID()
    let name: String
    var folder: FavoriteLocation
    var opened = Date()
}

@MainActor
final class RecentFiles: ObservableObject {
    static let shared = RecentFiles()
    static let limit = 15
    @Published private(set) var items: [RecentFile]
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.data(forKey: "recentFiles").flatMap { try? JSONDecoder().decode([RecentFile].self, from: $0) } ?? []
    }
    // Notes a file opened from the folder a pane shows; places that can't be reopened later are skipped.
    func note(_ name: String, in pane: Pane) {
        guard let spot = pane.favoriteSpot else { return }
        var bookmark: Data?
        if spot.kind == .folder, case let .folder(grant, _) = pane.location { bookmark = try? grant.bookmark() }
        record(RecentFile(name: name, folder: FavoriteLocation(title: pane.location.addressText, spot: spot, bookmark: bookmark)))
    }
    func record(_ file: RecentFile) {
        items.removeAll { $0.name == file.name && $0.folder.title == file.folder.title }
        items.insert(file, at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        save()
    }
    func clear() {
        items = []
        save()
    }
    /// The same as with the favorites.
    func means(_ id: UUID, _ spot: PaneSpot) {
        guard let n = items.firstIndex(where: { $0.folder.id == id }), items[n].folder.spot != spot else { return }
        items[n].folder.spot = spot
        save()
    }
    private func save() { defaults.set(try? JSONEncoder().encode(items), forKey: "recentFiles") }
}

// List or grid, remembered for each pane.
@MainActor
final class PaneLayouts: ObservableObject {
    static let shared = PaneLayouts()
    @Published private(set) var grid: Set<String>
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        grid = Set(defaults.stringArray(forKey: "gridPanes") ?? [])
        columnsByPane = defaults.dictionary(forKey: "gridColumns") as? [String: Int] ?? [:]
    }
    func isGrid(_ label: String) -> Bool { grid.contains(label) }
    func setGrid(_ on: Bool, for label: String) {
        if on { grid.insert(label) } else { grid.remove(label) }
        defaults.set(grid.sorted(), forKey: "gridPanes")
    }

    // Build 61: tiles per row in the grid, 2 to 6, remembered for each pane. Pinch the grid or use Grid size in ⋯.
    static let columnRange = 2...6
    static let defaultColumns = 3
    @Published private(set) var columnsByPane: [String: Int]
    func columns(_ label: String) -> Int {
        return columnsByPane[label].map { min(max($0, Self.columnRange.lowerBound), Self.columnRange.upperBound) } ?? Self.defaultColumns
    }
    func setColumns(_ count: Int, for label: String) {
        let clamped = min(max(count, Self.columnRange.lowerBound), Self.columnRange.upperBound)
        columnsByPane[label] = clamped
        defaults.set(columnsByPane, forKey: "gridColumns")
    }
}

// Rows dragged from one pane to another. The drag carries only a token; the rows stay here.
@MainActor
enum PaneDrag {
    @MainActor struct Payload {
        let items: [Entry]
        let source: Pane
        // The folder the first row is in and its location, for the same Send rule as Send to.
        let folder: URL?
        let origin: Location
        // Where each row was when the drag began.
        private let places: [String]

        init(items: [Entry], source: Pane, folder: URL?, origin: Location) {
            self.items = items
            self.source = source
            self.folder = folder
            self.origin = origin
            places = source.places(of: items)
        }
        // A second finger can open another folder in the source pane during the drag, and a file with the same name there isn't
        // the dragged one.
        var isStillThere: Bool { source.places(of: items) == places }
    }
    static let prefix = "newexplorer-pane-drag:"
    // A cancelled system drag has no guaranteed callback. Retain neither the pane nor a
    // Location (which may itself own an open archive) while waiting for a possible drop.
    private struct Pending {
        let token: String
        weak var source: Pane?
        let context: UUID
        let items: [Entry]
        let folder: URL?
        let places: [String]
    }
    private static var current: Pending?
    static func begin(_ payload: Payload) -> String {
        let token = prefix + UUID().uuidString
        let source = payload.source
        current = Pending(token: token, source: source, context: source.deleteContext,
                          items: payload.items, folder: payload.folder, places: source.places(of: payload.items))
        return token
    }
    static func end(from pane: Pane) {
        if current?.source === pane { current = nil }
    }
    static func payload(for token: String) -> Payload? {
        guard let drag = current, drag.token == token, let source = drag.source,
              drag.context == source.deleteContext, drag.places == source.places(of: drag.items) else { return nil }
        let home = drag.items.first.flatMap { source.found == nil ? nil : source.homes[$0.id] }
        return Payload(items: drag.items, source: source, folder: drag.folder, origin: home ?? source.location)
    }
}
