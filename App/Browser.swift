import SwiftUI
import Combine
import UniformTypeIdentifiers
import QuickLook
import Photos

struct ScrollRestore: Equatable {
    let token = UUID()
    let rowID: String
    let highlight: Bool
}

struct FolderNavigationState {
    var anchorID: String?
    var photoLimit: Int
}

/// Build 87: the bar at the bottom of a pane has only what can do something now. With nothing it isn't there.
struct PaneBarButtons: Equatable {
    let copy, cut, send, paste: Bool
    var isThere: Bool { copy || cut || send || paste }

    /// `ticked`: rows are ticked. `waits`: something was copied or cut and waits to be pasted. `takes`: this folder can take it.
    init(ticked: Bool, canCut: Bool, canSend: Bool, waits: Bool, takes: Bool) {
        copy = ticked
        cut = ticked && canCut
        send = ticked && canSend
        paste = waits && takes
    }
}

struct SendTarget: Identifiable {
    let id: String
    let label: String
    let pane: Pane
}

struct SelectionMenuPlan {
    let row: Entry
    let isGroupSelection: Bool
    let items: [Entry]
    let sendItems: [Entry]
    let canCopy: Bool
    let canCut: Bool
    let canCompress: Bool
    let canShare: Bool
    let canDelete: Bool
    let showsIndividualInfo: Bool
    let showsIndividualRename: Bool
    let deleteTargets: [Entry]

    var count: Int { items.count }
    var copyTitle: String { "Copy \(count)" }
    var cutTitle: String { "Cut \(count)" }
    var compressTitle: String { "Compress \(count)…" }
    var shareTitle: String { "Share \(count)" }
    var deleteTitle: String { "Delete \(count)…" }
    var sendTitle: String {
        isGroupSelection || sendItems.count > 1 ? "Send \(sendItems.count) to" : "Send to"
    }
    var defaultArchiveName: String { Pane.defaultArchiveName(for: items) }
}

@MainActor
final class Pane: ObservableObject {
    private(set) var deleteContext = UUID()
    @Published var location: Location { didSet { deleteContext = UUID(); updateCompanionPing() } }
    private var companionPing: Task<Void, Never>?
    private weak var pingedSession: WebDAVSession?
    /// While this pane shows a PC running NewExplorer Companion over Wi-Fi, tells it about every
    /// 15 seconds that the iPhone is still browsing it.
    private func updateCompanionPing() {
        guard case let .webdav(session, _) = location, session.capabilities.isCompanion else {
            companionPing?.cancel()
            companionPing = nil
            pingedSession = nil
            return
        }
        if let pingedSession, pingedSession === session, companionPing != nil { return }
        companionPing?.cancel()
        pingedSession = session
        companionPing = Task { [weak session] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let session else { return }
                await session.companionPing()
            }
        }
    }
    @Published var rows: [Entry] = [] { didSet { resort() } }
    @Published var query = "" {
        didSet {
            refilter()
            // A search covers the whole Photos folder, not only the photos loaded so far.
            if !query.isEmpty, case .photos(.some) = location, !photosComplete { Task { await loadAllPhotos() } }
            if query != oldValue { searchDeeply() }
        }
    }
    @Published var showHidden = false {
        didSet {
            refilter()
            if !showHidden { marked.formIntersection(shown.map(\.id)) }
            if showHidden != oldValue { searchDeeply() }
        }
    }
    // Search inside subfolders and optional full-text grep inside files.
    @Published var deepSearch = false { didSet { if deepSearch != oldValue { searchDeeply() } } }
    @Published var contentSearch = false { didSet { if contentSearch != oldValue { searchDeeply() } } }
    @Published private(set) var found: [Entry]?
    @Published private(set) var homes: [String: Location] = [:]
    @Published private(set) var searching = false
    private var searchTask: Task<Void, Never>?
    // What the list shows: the results from subfolders while searching them, otherwise this folder's rows.
    var listed: [Entry] {
        guard let found else { return shown }
        let hidden = hiddenNow
        return hidden.isEmpty ? found : found.filter { !hidden.contains($0.id) }
    }
    // Rows deleted while Undo is still offered, by folder: hidden until the delete is done or undone.
    @Published private(set) var pendingRemoval: [String: Set<String>] = [:]
    private var hiddenNow: Set<String> { pendingRemoval[location.navigationKey] ?? [] }
    func hidePending(_ ids: Set<String>, at place: Location) {
        pendingRemoval[place.navigationKey, default: []].formUnion(ids)
        marked.subtract(ids)
        refilter()
    }
    func showPending(_ ids: Set<String>, at place: Location) {
        let key = place.navigationKey
        guard var hidden = pendingRemoval[key] else { return }
        hidden.subtract(ids)
        pendingRemoval[key] = hidden.isEmpty ? nil : hidden
        refilter()
    }
    // The rows as shown: sorted once when the rows or the order change, filtered when the search changes.
    @Published private(set) var shown: [Entry] = []
    private var sorted: [Entry] = []
    @Published var marked = Set<String>()
    @Published var busy = false
    @Published var message: String?
    /// "Archive password", and what comes after it (App/ArchivePassword.swift).
    @Published var archiveQuestion: ArchiveQuestion?
    /// The row whose archive is being read or whose password is being tried: it shows a spinner, and a second tap does nothing.
    @Published var waitingRow: String?
    /// Stands for what the pane is opening now. A result that comes for an older one isn't used.
    var opening = UUID()
    @Published var photoLimit = 150
    @Published var loadingMore = false
    // True when every photo of the open Photos folder is in the list.
    @Published private(set) var photosComplete = true
    /// Stands for one listing. It changes when a folder is opened or refreshed, not when its rows change in place.
    private(set) var generation = UUID()
    private let savedFolderKey: String
    private var restoreKey: String { savedFolderKey + ".active" }
    @Published private(set) var savedFolderName: String?
    @Published var bookmarkWarning: String?
    @Published var info: String?
    /// Build 86: the last folder was one of a PC that isn't here because this iPhone isn't on Wi-Fi. Build 87: which folder, for the way from
    /// outside.
    @Published private(set) var notHereFolder: PaneSpot?
    /// That PC, by certificate.
    var notHere: String? { notHereFolder?.pc }
    private var missing: PaneSpot?
    /// Build 87: an old favorite that can be on more than one PC. `then`: what comes after it has opened.
    struct WhichPC {
        let favorite: FavoriteLocation, pcs: [SavedWebDAVServer], then: (() -> Void)?
    }
    @Published var whichPC: WhichPC?
    /// Build 87: what the pane said about that, and what it says when this iPhone is on Wi-Fi again.
    private var aboutWiFi: (off: String, on: String)?
    func infoNow(onWiFi: Bool) -> String? {
        guard let aboutWiFi, info == aboutWiFi.off, onWiFi else { return info }
        return aboutWiFi.on
    }
    /// Tests say it themselves.
    var isOffWiFi: @MainActor () async -> Bool = { await WiFiStatus.shared.isOff() }
    private var newFolderAliases: [FolderAliasRequest] = []
    func takeFolderAliases() -> [FolderAliasRequest] {
        defer { newFolderAliases = [] }
        return newFolderAliases
    }
    @Published var selecting = false

    // Per-folder scroll/limit preservation and Back/Forward history.
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var pendingScrollTarget: ScrollRestore?
    private var backStack: [Location] = []
    private var forwardStack: [Location] = []
    private var folderStates: [String: FolderNavigationState] = [:]
    private var visibleRowIDs = Set<String>()

    // Persistent sorting: per-folder overrides backed by SortStore, falling back to global default or legacy per-pane preference.
    private let sortStore: SortStore
    private let storedFileFallback: ListOrder
    private let storedPhotoFallback: ListOrder
    private var appliedSortOrder: ListOrder?
    private var sortCancellable: AnyCancellable?
    private var placeKey: String { savedFolderKey + ".place" }

    /// "A", "B", or "extra.2" for the third tab.
    let label: String

    init(label: String, sortStore: SortStore? = nil) {
        self.label = label
        let resolvedStore = sortStore ?? .shared
        self.sortStore = resolvedStore
        location = .appFiles
        savedFolderKey = "savedFolder." + label
        let defaults = UserDefaults.standard
        savedFolderName = defaults.string(forKey: savedFolderKey + ".name")
        storedFileFallback = ListOrder(stored: defaults.string(forKey: savedFolderKey + ".sort"), fallback: ListOrder(key: .name))
        storedPhotoFallback = ListOrder(stored: defaults.string(forKey: savedFolderKey + ".photoSort"), fallback: ListOrder(key: .date))
        sortCancellable = resolvedStore.$revision.dropFirst().sink { [weak self] _ in
            self?.handleSortStoreChange()
        }
    }

    var isPhotos: Bool { if case .photos = location { return true }; return false }
    var isPhotosTop: Bool { if case .photos(nil) = location { return true }; return false }
    var fileSort: ListOrder {
        let fallback = sortStore.hasDefault(isPhotos: false) ? sortStore.defaultFileSort : storedFileFallback
        return sortStore.order(for: isPhotos ? .appFiles : location, fallback: fallback)
    }
    var photoSort: ListOrder {
        let fallback = sortStore.hasDefault(isPhotos: true) ? sortStore.defaultPhotoSort : storedPhotoFallback
        return sortStore.order(for: isPhotos ? location : .photos(nil), fallback: fallback)
    }
    var sortOrder: ListOrder { isPhotos ? photoSort : fileSort }
    var hasFolderSortOverride: Bool { sortStore.hasFolderOverride(for: location) }

    private func resort() {
        let order = sortOrder
        appliedSortOrder = order
        sorted = isPhotosTop ? rows : order.sorted(rows)
        refilter()
    }
    private func refilter() {
        let hidden = hiddenNow
        shown = sorted.filter {
            (showHidden || !$0.name.hasPrefix(".")) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query))
                && !hidden.contains($0.id)
        }
    }
    private func handleSortStoreChange() {
        objectWillChange.send()
        let order = sortOrder
        guard order != appliedSortOrder else { return }
        resort()
        if let found { self.found = order.sorted(found) }
        if case .photos(.some) = location { Task { await refresh() } }
    }
    private func searchDeeply() {
        searchTask?.cancel()
        let wantsGrep = contentSearch && DeepSearch.supportsContentSearch(location)
        guard (deepSearch || wantsGrep), !query.isEmpty, DeepSearch.supports(location) else {
            found = nil
            homes = [:]
            searching = false
            return
        }
        let text = query, place = location, hidden = showHidden, ticket = generation
        searching = true
        searchTask = NXDiagnostics.asOne { Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            do {
                let began = ProcessInfo.processInfo.systemUptime
                let results = try await DeepSearch.run(text, in: place, hidden: hidden, contentSearch: wantsGrep)
                guard !Task.isCancelled, generation == ticket, query == text else { return }
                NXStep.ended(.search, at: .of(place), kind: wantsGrep ? "contents" : "names", count: results.count, began: began)
                setSearchResults(results)
            } catch {
                guard !Task.isCancelled else { return }
                info = "The search stopped. \(NXProblem.text(error, doing: .search, at: .of(place)))"
                found = []
            }
            searching = false
        } }
    }
    func setSearchResults(_ results: [Found]) {
        homes = Dictionary(results.map { ($0.entry.id, $0.home) }, uniquingKeysWith: { first, _ in first })
        found = sortOrder.sorted(results.map(\.entry))
    }
    // Deep-search results swipe only through files in the exact same folder, not unrelated folders with the same label.
    func viewerSiblings(for row: Entry) -> ViewerFiles? {
        guard found != nil, let folder = homes[row.id] else { return nil }
        let files = listed.filter { !$0.isFolder && (homes[$0.id]?.sameContainer(as: folder) == true) }
        return (files, files.firstIndex { $0.id == row.id } ?? 0, folder)
    }
    // Otherwise the viewer swipes through the files of the list in the order shown. A row that isn't in the list opens alone, never
    // another file.
    func viewerFiles(for row: Entry) -> ViewerFiles {
        if let siblings = viewerSiblings(for: row) { return siblings }
        let files = shown.filter { !$0.isFolder }
        guard let start = files.firstIndex(where: { $0.id == row.id }) else { return ([row], 0, location) }
        return (files, start, location)
    }
    // A row's own Delete menu item targets only that row without altering marked items; Delete selected uses the visible selection.
    func deleteTargets(forContextRow row: Entry?) -> [Entry] {
        if let row { return [row] }
        return listed.filter { marked.contains($0.id) }
    }
    func isSelectable(_ row: Entry) -> Bool { !(isPhotosTop && row.isFolder) }
    var selectedListedRows: [Entry] { listed.filter { isSelectable($0) && marked.contains($0.id) } }
    nonisolated static func defaultArchiveName(for rows: [Entry]) -> String {
        rows.count == 1 ? rows[0].name + ".zip" : "Archive.zip"
    }
    func canSend(_ rows: [Entry], to target: Pane) -> Bool {
        guard !rows.isEmpty, !busy, !target.busy, target.message == nil else { return false }
        return rows.allSatisfy { row in
            guard isSelectable(row), row.placeRole != .unavailable else { return false }
            let origin = found == nil ? location : homes[row.id] ?? location
            return SendRule.allows(target.location, sourceFolder: origin.fileURL(for: row)?.deletingLastPathComponent(), origin: origin)
        }
    }
    // Where these rows are right now: in the pane's folder, or a search result in its own one.
    func places(of rows: [Entry]) -> [String] {
        let here = location.navigationKey
        return rows.map { row in found == nil ? here : homes[row.id]?.navigationKey ?? here }
    }
    func makeShelf(move: Bool) -> Shelf {
        Shelf(from: location, items: selectedListedRows, move: move, homes: found == nil ? [:] : homes)
    }
    // Plans the long-press context menu for a list row or grid cell: selected rows offer group actions with counts;
    // unselected rows (or when no selection is active) keep single-item actions without altering marked items.
    func selectionMenuPlan(for row: Entry, hasPlaceRoot: Bool? = nil) -> SelectionMenuPlan {
        #if DEBUG
        SlideCheck.shared.plannedMenu()
        #endif
        let selected = selectedListedRows
        let isGroup = selecting && isSelectable(row) && marked.contains(row.id) && selected.contains(where: { $0.id == row.id })
        let canWriteZipHere: Bool
        switch location {
        case .folder:
            canWriteZipHere = true
        case let .place(place):
            canWriteZipHere = hasPlaceRoot ?? Places.shared.hasRoot(place)
        default:
            canWriteZipHere = false
        }
        if isGroup {
            let allAvailable = selected.allSatisfy { $0.placeRole != .unavailable }
            let allRootItems = selected.allSatisfy { ($0.placeRole ?? .rootItem) == .rootItem }
            let canCopy = !selected.isEmpty && allAvailable
            let canCut = canCopy && makeShelf(move: true).canCut
            let canCompress = !selected.isEmpty && found == nil && canWriteZipHere && allRootItems
            let canShare = !selected.isEmpty && selected.allSatisfy { !$0.isFolder && $0.placeRole != .unavailable }
            let canDelete = !selected.isEmpty && location.allows == .all && !location.isFileSelection && !location.isArchive && found == nil && allRootItems
            return SelectionMenuPlan(
                row: row,
                isGroupSelection: true,
                items: selected,
                sendItems: selected,
                canCopy: canCopy,
                canCut: canCut,
                canCompress: canCompress,
                canShare: canShare,
                canDelete: canDelete,
                showsIndividualInfo: false,
                showsIndividualRename: false,
                deleteTargets: canDelete ? selected : []
            )
        }
        let available = isSelectable(row) && row.placeRole != .unavailable
        let isRootItem = (row.placeRole ?? .rootItem) == .rootItem
        let homeFolder = found == nil ? nil : homes[row.id]
        let inPlaceNonRoot: Bool
        if case .place = location, let role = row.placeRole, role != .rootItem {
            inPlaceNonRoot = true
        } else {
            inPlaceNonRoot = false
        }
        let canDelete = homeFolder == nil && location.allows == .all && !location.isFileSelection && !location.isArchive && isSelectable(row) && isRootItem
        return SelectionMenuPlan(
            row: row,
            isGroupSelection: false,
            items: [row],
            sendItems: available ? [row] : [],
            canCopy: available,
            canCut: available && Transfer.canMove(from: location) && isRootItem,
            canCompress: homeFolder == nil && canWriteZipHere && isRootItem,
            canShare: !row.isFolder && available,
            canDelete: canDelete,
            showsIndividualInfo: row.placeRole != .unavailable,
            showsIndividualRename: homeFolder == nil && location.allows == .all && !inPlaceNonRoot && !isPhotos && !location.isFileSelection && !location.isArchive,
            deleteTargets: canDelete ? [row] : []
        )
    }
    // iOS gives no sizes for photos, so the Photos list offers the other keys.
    var sortKeys: [SortKey] { isPhotos ? [.name, .date, .kind] : SortKey.allCases }
    // Choosing the current key again reverses the order. Persists for the current folder.
    func sort(by key: SortKey) {
        let current = sortOrder
        let next = ListOrder(key: key, reversed: key == current.key ? !current.reversed : false, foldersFirst: current.foldersFirst)
        sortStore.setOrder(next, for: location)
    }
    func setFoldersFirst(_ on: Bool) {
        let current = sortOrder
        guard current.foldersFirst != on else { return }
        let next = ListOrder(key: current.key, reversed: current.reversed, foldersFirst: on)
        sortStore.setOrder(next, for: location)
    }
    func applySortAsDefault(clearOverrides: Bool = true) {
        sortStore.applyAsDefault(sortOrder, isPhotos: isPhotos, clearOverrides: clearOverrides)
    }
    func resetFolderSort() {
        sortStore.resetFolder(location)
    }
    func setSelecting(_ on: Bool) {
        if on != selecting { NXStep.did(.select, at: .of(location), kind: on ? "begun" : "ended", count: on ? nil : marked.count) }
        selecting = on
        if !on { marked.removeAll() }
    }

    // Navigation state tracking for scroll position restoration and Back/Forward.
    // Build 81: the old list still fades out when the new one is there. Its rows report last and may have the same names, so only this listing's rows count.
    func rowAppeared(_ id: String, in listing: UUID) { if listing == generation { visibleRowIDs.insert(id) } }
    func rowDisappeared(_ id: String, in listing: UUID) { if listing == generation { visibleRowIDs.remove(id) } }
    func isInView(_ id: String) -> Bool { visibleRowIDs.contains(id) }
    func visibleTopRowID() -> String? {
        guard !visibleRowIDs.isEmpty else { return nil }
        return listed.first(where: { visibleRowIDs.contains($0.id) })?.id
    }
    func consumePendingScrollTarget(_ token: UUID) {
        if pendingScrollTarget?.token == token { pendingScrollTarget = nil }
    }
    private func syncHistoryFlags() {
        canGoBack = !backStack.isEmpty
        canGoForward = !forwardStack.isEmpty
    }
    func goBack() async {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(location)
        if forwardStack.count > 50 { forwardStack.removeFirst(forwardStack.count - 50) }
        syncHistoryFlags()
        await open(previous, recordHistory: false)
    }
    func goForward() async {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(location)
        if backStack.count > 50 { backStack.removeFirst(backStack.count - 50) }
        syncHistoryFlags()
        await open(next, recordHistory: false)
    }
    func goToParent() async {
        guard let parent = location.parent else { return }
        await open(parent)
    }

    func start() async {
        let defaults = UserDefaults.standard
        var note: String?
        if let data = defaults.data(forKey: spotKey), let spot = try? JSONDecoder().decode(PaneSpot.self, from: data) {
            if await restore(spot, note: &note, recordHistory: false) { return }
        }
        if let raw = defaults.string(forKey: placeKey), let place = Place(rawValue: raw) { await open(.place(place), recordHistory: false) }
        else if defaults.bool(forKey: restoreKey) { await reopenFolder(recordHistory: false) }
        // Build 79 (NX079-05): nothing was ever left open here: On My iPhone, once a folder was added to it, else App
        // files. A place that only can't be reached now (a share that is off) stays saved and is tried again next time.
        else if defaults.data(forKey: spotKey) == nil, Places.shared.isAdded(.onMyIPhone) {
            await open(.place(.onMyIPhone), recordHistory: false)
        }
        else { await refresh() }
        if let note { info = note; notHereFolder = missing }
    }
    private var spotKey: String { savedFolderKey + ".spot" }
    // Saves where the pane is, so it reopens in the same folder after a relaunch.
    private func saveSpot() {
        let defaults = UserDefaults.standard
        guard let spot = spot(for: location.base), let data = try? JSONEncoder().encode(spot) else {
            defaults.removeObject(forKey: spotKey)
            return
        }
        defaults.set(data, forKey: spotKey)
    }
    var favoriteSpot: PaneSpot? {
        if case .archive = location { return nil }
        return spot(for: location, requireRestoreKey: false)
    }
    /// `then`: only when it has opened. Otherwise the pane says why not.
    func openFavorite(_ favorite: FavoriteLocation, then: (() -> Void)? = nil) async {
        do {
            if let data = favorite.bookmark {
                let (grant, _) = try FolderGrant.restore(data)
                let url = PaneSpot.descend(grant.url, favorite.spot.path)
                guard PaneSpot.path(from: grant.url, to: url) == favorite.spot.path else {
                    throw ExplorerError("The saved folder is unavailable.", why: .noAccess)
                }
                // Open directly without overwriting the pane's saved "Reopen" bookmark.
                await open(.folder(grant, url))
            } else {
                if favorite.spot.kind == .webdav, case let .unclear(pcs) = favorite.spot.owner(in: SavedWebDAVServers.shared.all) {
                    whichPC = WhichPC(favorite: favorite, pcs: pcs, then: then)
                    return
                }
                var note: String?
                guard await restore(favorite.spot, note: &note, recordHistory: true) else {
                    info = NXProblem.hint(note ?? "This favorite is unavailable.", doing: .restore)
                    notHereFolder = missing
                    return
                }
                // An old one learns the PC's mark of its folder, so that it notices when "Shared" is another one.
                if favorite.spot.pc != nil, favorite.spot.root == nil, let now = favoriteSpot, now.pc == favorite.spot.pc,
                   now.folder.asked == favorite.spot.folder.asked, now.path == favorite.spot.path {
                    var spot = favorite.spot
                    spot.root = now.root
                    means(favorite, spot)
                }
            }
            then?()
        } catch { info = NXProblem.text(error, doing: .restore) }
    }
    /// The answer to "Which PC …?". It is asked once.
    func opens(_ question: WhichPC, on server: SavedWebDAVServer) async {
        var favorite = question.favorite
        favorite.spot = favorite.spot.on(server)
        means(favorite, favorite.spot)
        await openFavorite(favorite, then: question.then)
    }
    private func means(_ favorite: FavoriteLocation, _ spot: PaneSpot) {
        FavoriteLocations.shared.means(favorite.id, spot)
        RecentFiles.shared.means(favorite.id, spot)
    }
    private func spot(for location: Location, requireRestoreKey: Bool = true) -> PaneSpot? {
        switch location {
        case let .folder(grant, url):
            guard let path = PaneSpot.path(from: grant.url, to: url) else { return nil }
            let documents = Files.samePath(grant.url, Location.documents)
            if let place = grant.place {
                if grant.isPlaceRoot { return PaneSpot(kind: .placeRoot, place: place.rawValue, path: path) }
                if documents { return PaneSpot(kind: .placeApp, place: place.rawValue, path: path) }
                guard let id = Places.shared.savedID(for: grant, in: place) else { return nil }
                return PaneSpot(kind: .placeFolder, place: place.rawValue, id: id, path: path)
            }
            if documents { return PaneSpot(kind: .appFiles, path: path) }
            // The pane's own Files folder, reopened from its bookmark.
            if requireRestoreKey {
                guard UserDefaults.standard.bool(forKey: restoreKey) else { return nil }
            }
            return PaneSpot(kind: .folder, path: path)
        case let .place(place):
            return PaneSpot(kind: .place, place: place.rawValue)
        case let .photos(folder):
            return PaneSpot(kind: .photos, id: folder?.id, name: folder?.title)
        case let .share(server, path):
            guard let saved = SavedShares.shared.match(server) else { return nil }
            return PaneSpot(kind: .share, id: saved.id, path: path.split(separator: "/").map(String.init))
        case let .sftp(session, path):
            guard let saved = SavedSFTPServers.shared.match(session) else { return nil }
            return PaneSpot(kind: .sftp, id: saved.id, path: SFTPSession.normalizePath(path).split(separator: "/").map(String.init))
        case let .webdav(session, path):
            guard let saved = SavedWebDAVServers.shared.match(session) else { return nil }
            let names = WebDAVSession.normalizePath(path).split(separator: "/").map(String.init), caps = session.capabilities
            guard caps.isCompanion else { return PaneSpot(kind: .webdav, id: saved.id, path: names) }
            return PaneSpot(kind: .webdav, place: caps.placeID, id: saved.id, path: names,
                            pc: CompanionPeer.normalized(caps.peerID) ?? PCRow.fingerprint(of: saved), root: caps.rootID)
        case .selectedFiles, .archive:
            return nil
        }
    }
    // Reopens a saved spot. False when it is gone, so the earlier rules decide.
    private func restore(_ spot: PaneSpot, note: inout String?, recordHistory: Bool = false) async -> Bool {
        let place = spot.place.flatMap(Place.init(rawValue:))
        switch spot.kind {
        case .appFiles:
            let documents = Location.documents
            await open(.folder(FolderGrant(documents), PaneSpot.descend(documents, spot.path)), recordHistory: recordHistory)
        case .folder:
            guard UserDefaults.standard.data(forKey: savedFolderKey) != nil else { return false }
            await reopenFolder(recordHistory: recordHistory)
            guard !spot.path.isEmpty, message == nil, case let .folder(grant, _) = location else { return true }
            await open(.folder(grant, PaneSpot.descend(grant.url, spot.path)), recordHistory: false)
        case .place:
            guard let place else { return false }
            await open(.place(place), recordHistory: recordHistory)
        case .placeRoot:
            guard let place, let root = Places.shared.root(place) else { return false }
            if spot.path.isEmpty { await open(.place(place), recordHistory: recordHistory) }
            else { await open(.folder(root, PaneSpot.descend(root.url, spot.path)), recordHistory: recordHistory) }
        case .placeFolder:
            guard let place, let id = spot.id, let grant = Places.shared.folderGrant(id: id, in: place) else { return false }
            await open(.folder(grant, PaneSpot.descend(grant.url, spot.path)), recordHistory: recordHistory)
        case .placeApp:
            guard let place else { return false }
            let documents = Location.documents
            await open(.folder(FolderGrant(documents, place: place, isPlaceRoot: false), PaneSpot.descend(documents, spot.path)), recordHistory: recordHistory)
        case .photos:
            // Photos reopens only when access was already given, so a launch never starts with a permission question.
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard status == .authorized || status == .limited else { return false }
            let folder = spot.id.flatMap { PhotoFolder(entry: Entry(id: $0, name: spot.name ?? "", isFolder: true, bytes: nil, date: nil)) }
            await open(.photos(folder), recordHistory: recordHistory)
        case .share:
            guard let id = spot.id, let saved = SavedShares.shared.all.first(where: { $0.id == id }) else { return false }
            do {
                if try await connect(saved, path: spot.path, recordHistory: recordHistory) { return true }
            } catch { NXProblem.note(error, doing: .restore, at: NXPlace(.smb)) }
            note = "Couldn’t reconnect to \(saved.title). Choose it again from the location menu."
            return false
        case .sftp:
            guard let id = spot.id, let saved = SavedSFTPServers.shared.all.first(where: { $0.id == id }) else { return false }
            do {
                if try await connectSFTP(saved, path: spot.path, recordHistory: recordHistory) { return true }
            } catch { NXProblem.note(error, doing: .restore, at: NXPlace(.sftp)) }
            note = "Couldn’t reconnect to \(saved.title). Choose it again from the location menu."
            return false
        case .webdav:
            missing = nil
            // Build 87: the PC counts, and never its address alone.
            guard case let .server(saved) = spot.owner(in: SavedWebDAVServers.shared.all) else {
                if case .unclear = spot.owner(in: SavedWebDAVServers.shared.all) { note = PCWords.onlyAddress } else if spot.pc != nil { note = PCWords.notSaved }
                return false
            }
            let ticket = generation
            let pairing = saved.isCompanion ? TrustedPCs.shared.record(for: saved) : nil
            if let pairing, pairing.state != .trusted || pairing.disconnected || pairing.pcPaused {
                note = Self.restoreRefusal(pairing)
                return false
            }
            // Build 86: off Wi-Fi a PC at home can't answer. It was tried for 15 seconds.
            if saved.isCompanion, !USBBridgeService.shared.hasOnCable(PCRow.fingerprint(of: saved)), await isOffWiFi() {
                guard generation == ticket else { return true }
                NXDiagnostics.shared.event("restore_off_wifi")
                missing = spot.on(saved)
                let words = AwayWords.notHere(saved.title, opens: PCRow.outside(of: missing?.pc).button != nil)
                note = words
                aboutWiFi = (words, AwayWords.wasNotHere(saved.title))
                return false
            }
            if let pairing {
                // Listing used to start before startup sync published this phone's grant.
                // Join its readiness, never substitute the saved pairing password.
                if TrustedPCGrants.shared.grant(for: pairing.fingerprint) == nil {
                    NXDiagnostics.shared.event("restore_wait_grant")
                    Task { await USBBridgeService.shared.syncTrust() }
                    for _ in 0..<20 {
                        if TrustedPCGrants.shared.grant(for: pairing.fingerprint) != nil { break }
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        guard !Task.isCancelled, generation == ticket else { return true }
                    }
                }
                guard let current = TrustedPCs.shared.record(for: saved), current.pairingID == pairing.pairingID,
                      current.state == .trusted, !current.disconnected, !current.pcPaused,
                      TrustedPCGrants.shared.grant(for: pairing.fingerprint) != nil else {
                    note = TrustedPCs.shared.record(for: saved).map(Self.restoreRefusal) ?? "Pair this PC again."
                    return false
                }
            }
            do {
                if try await connectWebDAV(saved, spot: spot, recordHistory: recordHistory, restoring: true) { return true }
            } catch {
                if generation != ticket { return true }
                let words = NXProblem.text(error, doing: .restore, at: saved.isCompanion ? .pc(.wifi) : NXPlace(.webdav))
                if words == WebDAVSession.shareCheckMessage || words == WebDAVSession.sharePairMessage || PCWords.isAboutAFolder(error) {
                    note = words
                    return false
                }
            }
            note = "Couldn’t reconnect to \(saved.title). Choose it again from the location menu."
            return false
        }
        return true
    }
    nonisolated static func restoreRefusal(_ record: PCTrustRecord) -> String {
        switch record.state {
        case .trusted: return record.pcPaused || record.disconnected ? "Reconnect this PC in My devices." : "PC offline or share grant unavailable."
        case .revoked, .revokedHere: return "Access was revoked. Pair this PC again."
        default: return "Approve this iPhone on the PC before browsing."
        }
    }
    nonisolated static func sameRestoreGrant(_ saved: PCTrustRecord, _ current: PCTrustRecord) -> Bool {
        current.fingerprint == saved.fingerprint && current.pairingID == saved.pairingID &&
            current.state == .trusted && !current.pcPaused && !current.disconnected
    }
    nonisolated static func retainRestore(authorized: Bool, disconnect: () -> Void) -> Bool {
        if !authorized { disconnect() }
        return authorized
    }

    nonisolated static func retryListing(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.networkConnectionLost, .notConnectedToInternet, .timedOut, .cannotConnectToHost, .cannotFindHost].contains(code)
    }
    // Connects to a remembered WebDAV / Companion server. False when its credentials are missing. Build 87: `place` is a folder of the PC that was
    // chosen now, and `spot` one that was saved, which opens itself or nothing.
    @discardableResult
    func connectWebDAV(_ saved: SavedWebDAVServer, place: String? = nil, spot: PaneSpot? = nil, recordHistory: Bool = true, restoring: Bool = false) async throws -> Bool {
        let place = saved.isCompanion ? spot?.folder.asked ?? place : nil
        guard let auth = SavedWebDAVServers.shared.auth(for: saved) else { return false }
        let record = restoring && saved.isCompanion ? TrustedPCs.shared.record(for: saved) : nil
        let grant = record.flatMap { TrustedPCGrants.shared.grant(for: $0.fingerprint) }
        func authorized() -> Bool {
            guard let record else { return true }
            guard let grant, auth == .token(grant), let current = TrustedPCs.shared.record(for: saved) else { return false }
            return Self.sameRestoreGrant(record, current) && TrustedPCGrants.shared.grant(for: current.fingerprint) == grant
        }
        guard authorized() else { return false }
        let ticket = generation
        busy = true
        defer { if generation == ticket { busy = false } }
        let session: WebDAVSession
        // Build 85: a PC that is here only on the cable is opened over the cable. In this Wi-Fi it is opened there, as before, and
        // moves to the cable at once: a folder that was opened over Wi-Fi can be opened again at the next start. Build 86: off Wi-Fi the
        // cable is the only way.
        let bridge = USBBridgeService.shared
        let overCable = saved.isCompanion && (!restoring || !WiFiStatus.shared.isOnWiFi) && !(bridge.wifiOutboundReady && bridge.linkedServerID == saved.id)
            ? try await bridge.cableFolder(of: PCRow.fingerprint(of: saved), place: place) : nil
        do {
            // Build 85: a PC is looked for on this Wi-Fi at the same time, because it may have a new address. An old address can now
            // belong to another PC: then the original pin says no, and that answer is shown unchanged unless the original PC is found.
            if let overCable { session = overCable } else { session = saved.isCompanion ? try await PCRefinder.open(saved, auth: auth, place: place) : try await WebDAVSession.connect(
                url: saved.urlString,
                link: .wifi,
                auth: auth,
                pinnedCertSHA256: saved.pinnedCertSHA256,
                displayName: saved.title
            ) }
        } catch {
            if error is WebDAVCertificateChallenge || PCWords.isAboutAFolder(error) || (restoring && !Self.retryListing(error)) { throw error }
            // Build 58: plain reason when the iPhone is off Wi-Fi.
            throw WiFiStatus.explain(error)
        }
        guard generation == ticket else {
            session.disconnect()
            return false
        }
        busy = false
        if saved.isCompanion, let spot { try session.mustBe(spot.folder, of: spot.pc) }
        let target = spot?.folder.path ?? "/"
        let previous = location
        func stillAuthorized() -> Bool {
            Self.retainRestore(authorized: authorized()) {
                session.disconnect()
                guard case let .webdav(active, _) = location, active === session else { return }
                generation = UUID()
                busy = false
                rows = []
                marked.removeAll()
                retryableListing = false
                location = previous
                message = NXProblem.hint("The PC connection is no longer approved.", doing: .openFolder, at: .pc(.wifi), why: .notTrusted)
            }
        }
        guard stillAuthorized() else { return false }
        NXDiagnostics.shared.event("webdav_first_listing")
        await WebDAVSession.$restoringPane.withValue(record != nil) {
            await open(.webdav(session, target), recordHistory: recordHistory)
        }
        guard stillAuthorized() else { return false }
        if record != nil, retryableListing, session.capabilities.rootStamp != nil,
           case let .webdav(active, path) = location, active === session, path == target {
            let listingTicket = generation
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard stillAuthorized() else { return false }
            guard !Task.isCancelled, generation == listingTicket else { return true }
            NXDiagnostics.shared.event("restore_read_retry")
            // A full refresh also reconciles interrupted writes. Retry only the listing.
            busy = true
            defer { if generation == listingTicket { busy = false } }
            do {
                let result = try await WebDAVSession.$restoringPane.withValue(true) {
                    try await session.entries(target)
                }
                guard stillAuthorized() else { return false }
                guard !Task.isCancelled, generation == listingTicket else { return true }
                rows = result
                message = nil
            } catch {
                guard stillAuthorized() else { return false }
                if generation == listingTicket { message = "Couldn’t open \(location.title). \(NXProblem.text(error, doing: .openFolder, at: .of(location)))" }
            }
        }
        return true
    }
    // Connects to a remembered SFTP server. False when its credentials or pinned host key are missing.
    @discardableResult
    func connectSFTP(_ saved: SavedSFTPServer, path: [String] = [], recordHistory: Bool = true) async throws -> Bool {
        guard !saved.hostPublicKey.isEmpty, let auth = SavedSFTPServers.shared.auth(for: saved) else { return false }
        let ticket = generation
        busy = true
        defer { if generation == ticket { busy = false } }
        let session = try await SFTPSession.connect(
            host: saved.host,
            port: saved.port,
            user: saved.user,
            auth: auth,
            pinnedHostKey: saved.hostPublicKey,
            displayName: saved.title
        )
        guard generation == ticket else {
            await session.disconnect()
            return false
        }
        busy = false
        let target = path.isEmpty ? session.homePath : "/" + path.joined(separator: "/")
        await open(.sftp(session, target), recordHistory: recordHistory)
        return true
    }
    // Connects to a remembered Windows share. False when its password isn't in the Keychain.
    @discardableResult
    func connect(_ saved: SavedShare, path: [String] = [], recordHistory: Bool = true) async throws -> Bool {
        guard let password = SavedShares.shared.password(for: saved) else { return false }
        let ticket = generation
        busy = true
        defer { if generation == ticket { busy = false } }
        let server = try Share(host: saved.host, share: saved.share, user: saved.user, password: password)
        do {
            try await Share.checkAnswering(server.host)
            guard generation == ticket else { return false }
            try await server.backend.connect(share: server.name)
        } catch {
            throw WiFiStatus.explain(error)
        }
        guard generation == ticket else {
            try? await server.backend.disconnect()
            return false
        }
        var known = saved
        if known.name == nil, LocalNetwork.isAddress(saved.host), let name = await LocalNetwork.netbiosName(saved.host) {
            known.name = name
            SavedShares.shared.update(known)
        }
        guard generation == ticket else {
            try? await server.backend.disconnect()
            return false
        }
        server.displayName = known.name ?? saved.host
        busy = false
        await open(.share(server, path.isEmpty ? "/" : "/" + path.joined(separator: "/")), recordHistory: recordHistory)
        return true
    }
    func reopenFolder(recordHistory: Bool = true) async {
        let defaults = UserDefaults.standard
        do {
            guard let data = defaults.data(forKey: savedFolderKey) else { throw ExplorerError("Select the folder in Files again.", why: .noAccess) }
            let (grant, stale) = try FolderGrant.restore(data)
            await useFolder(grant, saveBookmark: stale, recordHistory: recordHistory)
        } catch {
            defaults.set(false, forKey: restoreKey)
            message = "Choose the saved folder again in Files. \(NXProblem.text(error, doing: .restore, at: .iphone))"
        }
    }
    // Acquire security-scoped grants while the picker's callback still owns the URLs.
    @discardableResult
    func finishPicking(_ urls: [URL], mode: FilesPickerMode) -> Task<Void, Never>? {
        guard let url = urls.first else { return nil }
        switch mode {
        case .folder:
            let grant = FolderGrant(url)
            return Task { await useFolder(grant, saveBookmark: true) }
        case .files:
            var seen = Set<URL>()
            let grants = urls.filter { seen.insert($0).inserted }.map(FolderGrant.init)
            return Task { await open(.selectedFiles(grants)) }
        case let .placeRoot(place), let .placeFolders(place):
            return Task { await addToPlace(place, urls) }
        }
    }

    func useFolder(_ grant: FolderGrant, saveBookmark: Bool, recordHistory: Bool = true) async {
        // The top of On My iPhone or iCloud Drive opens as the combined list.
        if Place.root(of: grant.url) != nil {
            do {
                if let place = try Places.shared.setRoot(grant.url) { await open(.place(place), recordHistory: recordHistory) }
            } catch {
                message = "Couldn’t keep access to \(grant.url.lastPathComponent). \(NXProblem.text(error, doing: .addFolder, at: .iphone))"
            }
            return
        }
        await open(.folder(grant, grant.url), recordHistory: recordHistory)
        guard case let .folder(current, _) = location, current === grant, message == nil else { return }
        let defaults = UserDefaults.standard
        if saveBookmark {
            do {
                defaults.set(try grant.bookmark(), forKey: savedFolderKey)
                savedFolderName = grant.url.lastPathComponent
                defaults.set(savedFolderName, forKey: savedFolderKey + ".name")
            } catch {
                NXProblem.note(error, doing: .addFolder, at: .iphone)
                bookmarkWarning = "Folder opened for this session. Files could not save a shortcut."
                return
            }
        }
        defaults.set(true, forKey: restoreKey)
        saveSpot()
    }
    func addToPlace(_ place: Place, _ urls: [URL]) async {
        let result = await Places.shared.add(urls, to: place)
        newFolderAliases.append(contentsOf: result.aliases)
        await open(.place(place))
        var parts: [String] = []
        if result.added > 0 { parts.append(result.added == 1 ? "Added 1 folder." : "Added \(result.added) folders.") }
        for root in result.roots { parts.append("\(root.title) top level saved.") }
        if result.already > 0 { parts.append(result.already == 1 ? "1 was already in the list." : "\(result.already) were already in the list.") }
        if result.failed > 0 { parts.append("\(result.failed) couldn’t be saved. Add again.") }
        info = parts.isEmpty ? nil : parts.joined(separator: " ")
    }
    func open(_ next: Location, fromRowID: String? = nil, recordHistory: Bool = true) async {
        dropOpening()
        let previous = location
        let previousKey = previous.navigationKey
        let nextKey = next.navigationKey

        // Remember the current folder's anchor row and loaded photo page before leaving.
        let outgoingAnchor = fromRowID ?? visibleTopRowID()
        if outgoingAnchor != nil || photoLimit != 150 {
            folderStates[previousKey] = FolderNavigationState(anchorID: outgoingAnchor, photoLimit: photoLimit)
        }
        if recordHistory && previousKey != nextKey {
            backStack.append(previous)
            if backStack.count > 50 { backStack.removeFirst(backStack.count - 50) }
            forwardStack.removeAll()
            syncHistoryFlags()
        }

        let savedState = folderStates[nextKey]
        let inferredChild = previous.childRowID(inside: next)
        let restoreTarget: ScrollRestore? = {
            if let childID = inferredChild {
                return ScrollRestore(rowID: childID, highlight: true)
            }
            if let anchorID = savedState?.anchorID {
                return ScrollRestore(rowID: anchorID, highlight: false)
            }
            return nil
        }()

        let defaults = UserDefaults.standard
        if case let .folder(old, _) = previous.base, case let .folder(new, _) = next.base, old === new {
            // Navigating inside a connected folder, or into an archive there, keeps its saved root.
        } else {
            defaults.set(false, forKey: restoreKey)
        }
        // A pane left in On My iPhone or iCloud Drive reopens it on launch.
        switch next.base {
        case let .place(place): defaults.set(place.rawValue, forKey: placeKey)
        case let .folder(grant, _) where grant.place != nil: break
        default: defaults.removeObject(forKey: placeKey)
        }
        bookmarkWarning = nil
        info = nil
        notHereFolder = nil
        query = ""
        location = next
        saveSpot()
        photoLimit = savedState?.photoLimit ?? 150
        photosComplete = true
        await refresh(restoreScrollTo: restoreTarget)
    }
    // Adds the next photos below the ones shown, so the list keeps its place.
    func loadMorePhotos() async { await loadPhotos(limit: photoLimit == .max ? nil : photoLimit + 150) }
    // Searching needs the whole folder, so the rest of it is loaded in the background.
    func loadAllPhotos() async { await loadPhotos(limit: nil) }
    private func loadPhotos(limit: Int?) async {
        guard case let .photos(folder?) = location, !loadingMore, !busy, !photosComplete else { return }
        loadingMore = true
        defer { loadingMore = false }
        let ticket = generation
        let order = sortOrder
        do {
            let result = try await PhotosAccess.list(folder, limit: limit, oldestFirst: order.key == .date && order.reversed)
            guard generation == ticket else { return }
            // Int.max marks a folder loaded in full, so a reload keeps all of it.
            photoLimit = limit ?? .max
            photosComplete = limit == nil || result.count < photoLimit
            rows = result
        } catch {
            if generation == ticket { info = "Couldn’t load more photos. \(NXProblem.text(error, doing: .photos, at: .photos))" }
        }
    }
    // Lists the location. Photos come in date order from Photos itself; sorting by name or kind needs them all.
    private func fetch() async throws -> [Entry] {
        guard case let .photos(folder) = location else { return try await Directory.list(location) }
        guard let folder else { return try await PhotosAccess.folders() }
        let order = sortOrder
        let limit = order.key != .date || photoLimit == .max ? nil : photoLimit
        let result = try await PhotosAccess.list(folder, limit: limit, oldestFirst: order.key == .date && order.reversed)
        photosComplete = limit == nil || result.count < photoLimit
        return result
    }
    // Reloads in place after a change, keeping the list's position and the selection that still exists.
    func reload() async {
        guard !busy else { return }
        let ticket = generation, op = NXDiagnostics.newID(), began = ProcessInfo.processInfo.systemUptime
        do {
            let result = try await NXDiagnostics.$operation.withValue(op) { try await fetch() }
            guard generation == ticket else { return }
            message = nil
            rows = result
            if found == nil { marked.formIntersection(result.map(\.id)) } else { searchDeeply() }
            if case .photos(nil) = location { countPhotoFolders(ticket) }
        } catch {
            if generation == ticket { message = "Couldn’t open \(location.title). \(NXProblem.text(error, doing: .refresh, at: .of(location), began: began, id: op))" }
        }
    }
    // Pictures and Others need a look at every image, so their counts arrive after the list.
    private func countPhotoFolders(_ ticket: UUID) {
        Task {
            let counts = await PhotosAccess.splitCounts()
            guard generation == ticket, case .photos(nil) = location else { return }
            rows = rows.map { row in
                var row = row
                if row.id == PhotoFolder.pictures.id { row.note = PhotosAccess.itemCount(counts.pictures) }
                if row.id == PhotoFolder.others.id { row.note = PhotosAccess.itemCount(counts.others) }
                return row
            }
        }
    }
    private var retryableListing = false
    /// `near`: rows to go back to, the best one first. The first one that is still there counts.
    func refresh(restoreScrollTo: ScrollRestore? = nil, near: [String] = [], doing: NXDoing = .openFolder) async {
        retryableListing = false
        let ticket = UUID(), op = NXDiagnostics.newID(), began = ProcessInfo.processInfo.systemUptime
        generation = ticket
        busy = true
        rows = []
        visibleRowIDs.removeAll()
        pendingScrollTarget = nil
        marked.removeAll()
        message = nil
        defer { if generation == ticket { busy = false } }
        do {
            let parts = NXParts()
            let result = try await NXDiagnostics.$operation.withValue(op) { try await NXParts.$current.withValue(parts) { try await fetch() } }
            if case .photos = location {
                NXDiagnostics.shared.event("photos_pane_refreshed", item: result.count, code: generation == ticket ? 1 : 0)
            }
            if generation == ticket {
                parts.measure(.sort) { rows = result }
                NXStep.ended(doing, at: .of(location), count: result.count, began: began, parts: parts, id: op)
                if let restoreScrollTo, listed.contains(where: { $0.id == restoreScrollTo.rowID }) {
                    pendingScrollTarget = restoreScrollTo
                } else if !near.isEmpty {
                    let there = Set(listed.map(\.id))
                    pendingScrollTarget = near.first(where: there.contains).map { ScrollRestore(rowID: $0, highlight: false) }
                }
            }
            if case .photos(nil) = location, generation == ticket { countPhotoFolders(ticket) }
        } catch let pwError as ArchivePasswordError {
            if generation == ticket {
                message = NXProblem.text(pwError, doing: .openFolder, at: .archive, id: op)
                if case let .archive(ref, _) = location { askForPassword(of: ref, message: message ?? "") }
            }
        } catch {
            if generation == ticket { retryableListing = Self.retryListing(error); message = "Couldn’t open \(location.title). \(NXProblem.text(error, doing: doing, at: .of(location), began: began, id: op))" }
        }
    }
    /// Where the list stood at the last tap on Refresh, and in which folder.
    private var refreshedFrom: (folder: String, near: [String])?
    /// The Refresh button. A refreshed folder has a new list, so this goes back to the file that was at the top. Build 85: when that one is
    /// gone, to the next one that is still there. A second tap comes while the list is empty, so the place of the first one counts.
    func refreshInPlace() async {
        let folder = location.navigationKey, waiting = pendingScrollTarget.flatMap { $0.highlight ? nil : $0.rowID }
        if let top = waiting ?? visibleTopRowID(), let at = listed.firstIndex(where: { $0.id == top }) {
            let ids = listed.map(\.id)
            refreshedFrom = at == 0 ? nil : (folder, Array(ids[at...]) + ids[..<at].reversed())
        } else if !busy || refreshedFrom?.folder != folder {
            refreshedFrom = nil
        }
        await refresh(near: refreshedFrom?.near ?? [], doing: .refresh)
    }
}

@main
struct NewexplorerApp: App {
    init() {
        #if DEBUG
        DebugScreens.prepare()
        #endif
        NXStep.launched()
        NXMetricCollector.shared.start()
        OldSpots.bind(in: .standard, servers: SavedWebDAVServers.shared.all, trusted: Set(TrustedPCs.shared.records.keys))
        // Build 81: "Delete" and the other red words on iOS's questions can be read.
        QuestionRed.start()
        // Build 75 (NX075-05): transfers with a PC may move between the cable and Wi-Fi.
        CompanionTransportRouter.source = USBCompanionRouteSource()
        // Build 76 (NX076-04): test files a crash or a forced quit left behind are removed at start.
        CopyCleanup.sweepOldBenchAndTuning()
        CopyCleanup.shared.scheduleSweep()
        // Build 81: previews of locked 7z pictures don't stay on the disk any more.
        ThumbnailDiskCache.forgetOldPictures()
    }
    var body: some Scene { WindowGroup { ExplorerView().accentOnEveryPage() } }
}

struct ExplorerView: View {
    @StateObject private var first = Pane(label: "A")
    @StateObject private var second = Pane(label: "B")
    @StateObject private var tabs = ExtraTabs()
    @ObservedObject private var usbBridge = USBBridgeService.shared
    @ObservedObject private var wakeLock = ScreenWakeLock.shared
    @State private var workingWakeToken: UUID?
    @State private var showingSFTP = false
    /// Build 79 (NX079-09): the gear's page, with Testing and Logs below it. The test belongs to this screen, so there is
    /// one at a time and it outlives every page.
    @State private var showingSettings = false
    @State private var sftpAfterSettings = false
    @StateObject private var logs = NXLogsModel()
    /// Build 85: the panel at the left with every PC.
    @ObservedObject private var devices = MyDevices.shared
    @State private var diagnosticsFile: SharedFile?
    @StateObject private var transfers = TransferCenter()
    @StateObject private var bgOps = BackgroundOpCenter()
    @State private var picker: FilesPickerRequest?
    @State private var shelf: Shelf?
    @State private var transferStatus: String?
    @State private var notice: String?
    @State private var cleanUps = CleanUpNotice()
    @State private var reportSession: ReportSession?
    @State private var reportOtherPane: Pane?
    @State private var working = false
    @State private var actionLine = ActionLine()
    @State private var receiving: Receiving?
    @State private var incomingPreview: IncomingPreview?
    @State private var incomingPreviewDiscard: [URL]?
    @State private var editingFile: TextEditorRequest?
    @State private var remoteEditWorkspace: URL?
    @State private var compareRequest: PaneCompareRequest?
    @State private var batchRenameRequest: BatchRenameRequest?
    @State private var batchRenamePane: Pane?
    @State private var folderAliasSession: FolderAliasSession?
    @State private var pendingFolderAliases: [FolderAliasRequest] = []
    @State private var pickerShowing = false
    // Tab mode shows one pane at a time over the whole screen, with a tab for each pane at the bottom.
    @AppStorage("tabMode") private var tabMode = false
    @AppStorage("activeTab") private var activeTab = 0
    @AppStorage(Motion.key) private var motion = Motion.standard
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.scenePhase) private var scenePhase
    // A delete or rename that can still be undone for a few seconds.
    @State private var undoOffer: UndoOffer?
    @ObservedObject private var shortcuts = ShortcutRequests.shared
    @ObservedObject private var background = AppBackground.shared
    @State private var panesStarted = false
    @State private var routeRevision = 0
    @State private var routeSyncTask: Task<Void, Never>?

    /// Build 79 (NX079-09): what stands in the way of deleting diagnostic records: anything currently
    /// copying, paused in a batch, or running a background operation would have its records cut in half.
    private func testBlocker() -> String? {
        if transfers.batchPause == .paused { return "A copy is paused. Resume or cancel it first." }
        if transfers.running { return "Finish or stop the transfer first." }
        if !usbBridge.pcSaves.isEmpty || usbBridge.pcTransfer != nil || usbBridge.pcCopying { return "The PC is copying to or from this iPhone. Wait until it has finished, or cancel it first." }
        if bgOps.running { return "Finish or cancel “\(bgOps.title)” first." }
        if working { return "NewExplorer is still busy. Try again in a moment." }
        return nil
    }

    /// Something runs that may be using the temporary files.
    private var usesTemporaryFiles: Bool {
        working || transfers.running || bgOps.running
    }

    private func clearTemporaryFiles() async throws {
        guard !usesTemporaryFiles else { throw ExplorerError("Something is using the temporary files. Try again when it has finished.") }
        working = true
        defer { working = false }
        try await FileActions.clearTemporaryFiles()
    }

    /// The report from the menu at the top: the share sheet opens over the panes.
    private func shareDiagnosticsReport() {
        Task {
            do { diagnosticsFile = SharedFile(url: try await makeDiagnosticsReport()) }
            catch {
                NXProblem.note(error, doing: .exportLog, at: .iphone)
                notice = "Could not make the diagnostics report. Check storage and try again."
            }
        }
    }

    /// Build 80 (NX080-05): the PC for Send report, found as `makeDiagnosticsReport()` finds it: a Companion pane, the
    /// cable first, else a session made over the cable or the paired Wi-Fi link (closed afterwards). Build 80 (R1-06):
    /// `fresh` leaves the panes out, for a second try when an open pane's connection gave no answer. Build 86: only a trusted PC,
    /// and never over Away. With `only` no other PC than this one, because it may have the report already.
    private func findReportCompanion(fresh: Bool, only: String?) async -> NXReportTarget? {
        if !fresh {
            let panes: [Pane] = [first, second] + tabs.entries.map(\.pane)
            var sessions: [WebDAVSession] = []
            for pane in panes {
                if case let .webdav(session, _) = pane.location, session.capabilities.isCompanion { sessions.append(session) }
            }
            let may = NXReportTarget.panes(sessions, way: { $0.activeLink }, pc: { $0.capabilities.peerID }, only: only, trust: .shared)
            if let session = may.first { return NXReportTarget(session: session, fromPane: true, made: false) }
        }
        func target(_ made: WebDAVSession) -> NXReportTarget? {
            guard NXReportTarget.mayGo(to: made.capabilities.peerID, only: only, .shared) else { made.disconnect(); return nil }
            return NXReportTarget(session: made, fromPane: false, made: true)
        }
        if usbBridge.usbOutboundReady, let made = try? await usbBridge.makeUSBWebDAVSession(), let found = target(made) { return found }
        if usbBridge.wifiOutboundReady, let made = try? await usbBridge.makeWiFiLinkWebDAVSession(), let found = target(made) { return found }
        // The Wi-Fi link goes to another PC.
        if let only, let made = await usbBridge.wifiSession(to: only), let found = target(made) { return found }
        return nil
    }

    /// Build 80 (NX080-05): the body that Send report sends and `GET /_nx_usb/diagnostics` gives: the summary, then the
    /// newest records that fit in 900,000 bytes. Crash reports only as a count. Build 85: `screen` is from the tap.
    private func makeReportBody(screen: NXReportScreen?) async -> Data {
        let panes: [Pane] = [first, second] + tabs.entries.map(\.pane)
        let versions: [String?] = panes.compactMap { pane in
            if case let .webdav(session, _) = pane.location, session.capabilities.isCompanion { return session.capabilities.companionName }
            return nil
        }
        let browsing = usbBridge.isServing && (usbBridge.lastActivity.map { Date().timeIntervalSince($0) < 8 } ?? false)
        let connections = NXConnectionFacts(routes: connectionRoutes(), usbCable: usbBridge.usbOutboundReady,
                                            wifiLink: usbBridge.wifiOutboundReady, pcBrowsing: browsing, companionVersions: versions,
                                            away: TrustedPCs.shared.awayWord(inUse: connectionRoutes().contains(.away)))
        let device = await NXDeviceFacts.collect()
        let crashes = NXMetricCollector.shared.saved().count
        let records = (try? await NXDiagnostics.shared.records()) ?? Data()
        let summary = NXDiagnosticsReport.reportSummary(device: device, connections: connections, advanced: false,
                                                        savedSettings: 0, crashReports: crashes, screen: screen)
        return NXDiagnosticsReport.body(summary: summary, records: records)
    }

    /// Build 85: what the screen shows now, for the report.
    private func reportScreen() -> NXReportScreen {
        NXReportScreen(panes: visiblePanes().map { NXPaneFacts($0.location, usbConnected: usbBridge.usbOutboundReady) },
                       routes: connectionRoutes(),
                       copies: NXReportScreen.copies(own: transfers.running, pc: usbBridge.pcCopies, saves: usbBridge.pcSaves))
    }

    // Build 74: every route that is open now, from the cable, the Wi-Fi link and each pane's location.
    /// Build 74: one ZIP with the iPhone's records, device facts, crash and freeze reports, the open
    /// connections and, when Companion is connected, the PC's records. The share sheet lets the user look first.
    private func makeDiagnosticsReport() async throws -> URL {
        let panes: [Pane] = [first, second] + tabs.entries.map(\.pane)
        var sessions: [WebDAVSession] = []
        for pane in panes {
            if case let .webdav(session, _) = pane.location, session.capabilities.isCompanion { sessions.append(session) }
        }
        // The USB cable first, since it is the steadier route.
        sessions = sessions.filter { $0.link == .usb }
            + sessions.filter { $0.link != .usb }
        let browsing = usbBridge.isServing && (usbBridge.lastActivity.map { Date().timeIntervalSince($0) < 8 } ?? false)
        let routes = connectionRoutes()
        let usbConnected = usbBridge.usbOutboundReady
        let wifiLink = usbBridge.wifiOutboundReady
        NXDiagnostics.shared.event("export_requested", item: routes.count)
        var companion = sessions.first
        var made: WebDAVSession?
        if companion == nil, usbConnected { made = try? await usbBridge.makeUSBWebDAVSession() }
        // Build 75 (B74-7): no pane and no cable, but the paired Wi-Fi link is up: ask that PC.
        if companion == nil, made == nil, wifiLink { made = try? await usbBridge.makeWiFiLinkWebDAVSession() }
        if companion == nil { companion = made }
        defer { made?.disconnect() }
        // Build 74 review: versions are read after the USB session is made, so a report shared with
        // no PC pane open still names the PC's version.
        var versions = sessions.map(\.capabilities.companionName)
        if let companion, !sessions.contains(where: { $0 === companion }) { versions.append(companion.capabilities.companionName) }
        let connections = NXConnectionFacts(routes: routes, usbCable: usbConnected, wifiLink: wifiLink,
                                            pcBrowsing: browsing, companionVersions: versions,
                                            away: TrustedPCs.shared.awayWord(inUse: routes.contains(.away)))
        let device = await NXDeviceFacts.collect()
        return try await NXDiagnosticsReport.make(device: device, connections: connections, companion: companion)
    }

    /// Build 75 (NX075-11): USB Cable Mode is on and a power cable is in, but the PC Companion isn't linked.
    /// Battery monitoring is on only while USB Cable Mode runs. iOS can't tell a PC from a charger.
    /// Build 75 review (MED-10): this only reads; `syncBatteryMonitoring` turns monitoring on and off outside `body`.
    private func cableInWithoutCompanion() -> Bool {
        let device = UIDevice.current
        guard usbBridge.isRunning, device.isBatteryMonitoringEnabled else { return false }
        let powered = device.batteryState == .charging || device.batteryState == .full
        return ConnectionIndicator.cableOnly(usbModeOn: true, startedAutomatically: usbBridge.startedAutomatically,
                                             companionLinked: usbBridge.connectedPeer != nil, powerConnected: powered)
    }

    /// Build 75 review (MED-10): battery monitoring follows USB Cable Mode. Set from onAppear, onChange and
    /// onDisappear, never while SwiftUI computes `body`.
    private func syncBatteryMonitoring(_ on: Bool) {
        let device = UIDevice.current
        if device.isBatteryMonitoringEnabled != on { device.isBatteryMonitoringEnabled = on }
    }

    /// Build 83 (section 4): panes currently visible on screen (both panes in split mode; front tab only in tab mode).
    private func visiblePanes() -> [Pane] {
        if tabMode {
            if activeTab == 0 { return [first] }
            if activeTab == 1 { return [second] }
            if let tab = tabs.entries.first(where: { $0.index == activeTab }) { return [tab.pane] }
            return [first]
        }
        return [first, second]
    }

    /// All open Companion sessions across both panes and every extra tab.
    private func openCompanionSessions() -> [WebDAVSession] {
        let panes: [Pane] = [first, second] + tabs.entries.map(\.pane)
        return panes.compactMap { pane in
            if case let .webdav(session, _) = pane.location, session.capabilities.isCompanion { return session }
            return nil
        }
    }

    /// Build 83 (review repair 2, rule 1): moves every idle open folder of the cable PC onto the cable as soon
    /// as `usbOutboundReady` is true, and back to Wi-Fi when the cable goes out, without reloading any list.
    private func syncOpenPCFolders() {
        let sessions = openCompanionSessions()
        guard !sessions.isEmpty else { return }
        let ready = usbBridge.usbOutboundReady
        let peerID = usbBridge.connectedPeer?.fingerprint
        routeSyncTask?.cancel()
        routeSyncTask = Task {
            // Build 85: with Wi-Fi chosen by hand, the open folders stay on it or go over to it.
            await WebDAVSession.syncOpenRoutes(sessions, cableReady: ready && !ChosenWay.shared.wantsWiFi(peerID), cablePeerID: peerID)
            guard !Task.isCancelled else { return }
            routeRevision &+= 1
        }
    }

    /// Build 85: for the steps in the report.
    private var openPages: [String: Bool] {
        ["settings": showingSettings, "my_devices": devices.panel, "device": devices.page != nil, "sftp_transfer": showingSFTP, "compare": compareRequest != nil,
         "batch_rename": batchRenameRequest != nil, "text_editor": editingFile != nil]
    }

    /// Build 86: the way that a pane uses now. Away counts as long as the PC can be used from outside (`TrustedPCs.awayUntil`), and a PC that
    /// doesn't answer any more isn't connected, though its folder is still open.
    private func wayOf(_ pane: Pane, usbReady: Bool) -> ConnectionRoute? {
        let route = ConnectionIndicator.route(for: pane.location, usbConnected: usbReady)
        if route == .away, case let .webdav(session, _) = pane.location, TrustedPCs.shared.awayUntil(session.capabilities.peerID) == nil { return nil }
        if route == .companionWiFi, case let .webdav(session, _) = pane.location, PCAnswers.shared.isSilent(session.capabilities.peerID, over: .wifi) { return nil }
        return route
    }

    private func connectionRoutes() -> [ConnectionRoute] {
        _ = routeRevision
        let usbReady = usbBridge.usbOutboundReady
        let panes: [Pane] = [first, second] + tabs.entries.map(\.pane)
        var paneRoutes = panes.map { wayOf($0, usbReady: usbReady) }
        #if DEBUG
        if DebugScreens.value("connected") == "all" {
            paneRoutes.append(contentsOf: [.smb, .sftp])
        }
        #endif
        return ConnectionIndicator.routes(usbConnected: usbReady,
                                          wifiLinkReady: usbBridge.wifiLinkReady,
                                          paneRoutes: paneRoutes)
    }

    /// Build 83 (section 4, rules 3-4; review repair 2, rule 3): routes currently in use across visible panes and active transfers.
    private func activeConnectionRoutes(routes: [ConnectionRoute], pcBrowsing: Bool) -> Set<ConnectionRoute> {
        _ = routeRevision
        let usbReady = usbBridge.usbOutboundReady
        var visible = visiblePanes().map { wayOf($0, usbReady: usbReady) }
        var activeTransfers = transfers.activeConnectionRoutes
        if usbBridge.pcTransfer != nil || !usbBridge.pcSaves.isEmpty || usbBridge.pcCopying {
            if usbReady { activeTransfers.append(.usb) }
            else if usbBridge.wifiLinkReady { activeTransfers.append(.companionWiFi) }
        }
        #if DEBUG
        if DebugScreens.value("connected") == "all" {
            visible.append(.smb)
            activeTransfers.append(.usb)
        }
        #endif
        return ConnectionIndicator.activeRoutes(routes: routes, visiblePaneRoutes: visible,
                                                transferRoutes: activeTransfers, pcBrowsing: pcBrowsing,
                                                wantsWiFi: ChosenWay.shared.wantsWiFi(usbBridge.connectedPeer?.fingerprint))
    }

    /// Build 86: how long each PC that a pane has open from outside stays open, by its name in the bubble.
    private func awayUntil(_ pcs: [PCRow]) -> [String: Date] {
        Dictionary(pcs.compactMap { pc in pc.away ? TrustedPCs.shared.awayUntil(pc.fingerprint).map { (pc.titleWithTag, $0) } : nil }, uniquingKeysWith: min)
    }

    /// Build 85: the PCs that a pane has open over Wi-Fi, by certificate.
    private func pcsInPanes() -> Set<String> {
        guard WiFiStatus.shared.isOnWiFi else { return [] }
        return Set(openCompanionSessions().filter { $0.activeLink == .wifi }.compactMap { CompanionPeer.normalized($0.capabilities.peerID) }
            .filter { !PCAnswers.shared.isSilent($0, over: .wifi) })
    }

    /// Build 86: the same for the way in from outside. What nobody may use any more, what is closed by now, or a PC that
    /// didn't answer the last try isn't open.
    private func pcsFromOutside() -> Set<String> {
        foldersFromOutside().filter { TrustedPCs.shared.awayUntil($0) != nil }
    }
    private func foldersFromOutside() -> Set<String> {
        guard Away.isBuilt else { return [] }
        return Set(openCompanionSessions().filter { $0.activeLink == .away }.compactMap { CompanionPeer.normalized($0.capabilities.peerID) })
    }

    /// Build 87: the saved servers that a pane has open.
    private func serversInPanes() -> Set<String> {
        Set(([first, second] + tabs.entries.map(\.pane)).compactMap { SavedServer.of($0.location)?.id })
    }
    /// The panes on the screen that have a folder of this PC open, by the letter or number that they listen to. A way from outside goes to them,
    /// and their folder stays open.
    private func foldersOf(_ pc: String) -> [(pane: String, folder: PCFolder)] {
        visiblePanes().compactMap { pane -> (pane: String, folder: PCFolder)? in
            guard case let .webdav(session, path) = pane.location, session.capabilities.isCompanion,
                  CompanionPeer.same(session.capabilities.peerID, pinned: pc) else { return nil }
            let name = tabs.entries.first { $0.pane === pane }.map { String($0.index + 1) } ?? pane.label
            return (name, PCFolder(place: session.capabilities.placeID, root: session.capabilities.rootID, path: path))
        }
    }

    /// Build 76 (NX076-08): the device each open pane reaches, for the connection details. Only reads.
    /// Build 86: a PC outside is named as in My devices, so that two with the same name are two.
    private func connectionPanePeers(_ pcs: [PCRow], _ servers: ServersOnPCs.Sorted) -> [(ConnectionRoute, String)] {
        _ = routeRevision
        let usbReady = usbBridge.usbOutboundReady
        let panes: [Pane] = [first, second] + tabs.entries.map(\.pane)
        var peers: [(ConnectionRoute, String)] = panes.compactMap { pane in
            guard let route = wayOf(pane, usbReady: usbReady), let name = ConnectionIndicator.peer(for: pane.location) else { return nil }
            if route == .away, case let .webdav(session, _) = pane.location,
               let pc = pcs.first(where: { CompanionPeer.same(session.capabilities.peerID, pinned: $0.fingerprint) }) { return (route, pc.titleWithTag) }
            // Build 87: a share or a server on a PC of the list is a way to that PC.
            if let server = SavedServer.of(pane.location), let on = servers.on.first(where: { $0.value.contains(server) })?.key,
               let pc = pcs.first(where: { $0.fingerprint == on }) { return (route, pc.titleWithTag) }
            return (route, name)
        }
        #if DEBUG
        if DebugScreens.value("connected") == "all" {
            peers.append((.smb, "WORKSHOP"))
            peers.append((.sftp, "printer.example.com"))
        }
        #endif
        return peers
    }

    var body: some View {
        GeometryReader { geo in
            // Build 59: everything is edge to edge with no gaps; glass over the chosen background.
            VStack(alignment: .leading, spacing: 0) {
                let liveRoutes = connectionRoutes()
                let titleWidth = ("NewExplorer" as NSString).size(withAttributes: [.font: UIFont.preferredFont(forTextStyle: .headline)]).width
                let showAppTitle = ConnectionIndicator.showsTitle(barWidth: geo.size.width, routeCount: liveRoutes.count,
                                                                  working: working, titleWidth: titleWidth)
                HStack {
                    // Build 85: the panel with the devices.
                    Button { devices.panel = true } label: {
                        Image(systemName: "rectangle.split.2x1.fill")
                            .frame(width: 36, height: 36)
                            .background(Seaglass.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("My devices")
                    .accessibilityIdentifier("my-devices-button")
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
                    if showAppTitle {
                        Text("NewExplorer")
                            .font(.headline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                            .layoutPriority(0)
                    }
                    Spacer(minLength: showAppTitle ? ConnectionIndicator.titleGap : 4)
                    if working { ProgressView() }
                    // Build 58/74/76/83: shows every connected route side by side and highlights those in use.
                    TimelineView(.periodic(from: .now, by: 3)) { context in
                        let browsing = usbBridge.isServing && (usbBridge.lastActivity.map { context.date.timeIntervalSince($0) < 8 } ?? false)
                        let routes = connectionRoutes()
                        let active = activeConnectionRoutes(routes: routes, pcBrowsing: browsing)
                        let pcs = devices.rows(bridge: usbBridge), servers = devices.servers(pcs)
                        ConnectionIndicatorButton(routes: routes, activeRoutes: active, pcBrowsing: browsing,
                                                  usbPeer: usbBridge.usbOutboundReady ? pcs.first(where: \.cable)?.titleWithTag ?? usbBridge.connectedPeer?.pcName : nil,
                                                  wifiPC: pcs.first(where: \.linked)?.titleWithTag ?? usbBridge.wifiLinkPCName,
                                                  cableOnly: cableInWithoutCompanion(), panePeers: connectionPanePeers(pcs, servers),
                                                  pcs: PCRow.onTheSign(pcs), servers: servers,
                                                  offline: PCRow.lastHere(pcs), awayUntil: awayUntil(pcs))
                    }
                    .layoutPriority(2)
                    .onAppear { syncBatteryMonitoring(usbBridge.isRunning && !usbBridge.startedAutomatically) }
                    .onChange(of: usbBridge.isRunning) { _, running in syncBatteryMonitoring(running && !usbBridge.startedAutomatically) }
                    .onChange(of: usbBridge.startedAutomatically) { _, auto in syncBatteryMonitoring(usbBridge.isRunning && !auto) }
                    .onDisappear { syncBatteryMonitoring(false) }
                    // Build 87: texts to and from a PC, in the place of the sun. That one is behind the three dashes now.
                    TextsButton()
                    Button { tabMode.toggle() } label: {
                        Image(systemName: tabMode ? "rectangle.split.1x2" : "rectangle.on.rectangle")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(tabMode ? "Show both panes" : "Show one pane with tabs")
                    .accessibilityIdentifier("view-mode")
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
                    // Build 85: the three dashes in the gear's place.
                    Menu {
                        Button("Settings", systemImage: "gearshape") { showingSettings = true }
                            .disabled(working)
                            .accessibilityIdentifier("settings-button")
                        // Build 79 (NX079-10): the screen stays on while this is set, with or without a transfer.
                        Toggle("Keep screen awake", systemImage: wakeLock.manual ? "sun.max.fill" : "sun.max", isOn: $wakeLock.manual)
                            .accessibilityHint("Stays on until you leave NewExplorer")
                            .accessibilityIdentifier("keep-awake-now")
                        Button("Send report to PC", systemImage: "paperplane") { NXReportSender.shared.send(from: .menu) }
                            .accessibilityIdentifier("menu-send-report")
                        Button("Share diagnostics report…", systemImage: "stethoscope") { shareDiagnosticsReport() }
                            .accessibilityIdentifier("menu-export-diagnostics")
                    } label: {
                        Image(systemName: "line.3.horizontal").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .menuOrder(.fixed)
                    .accessibilityLabel("Menu")
                    .accessibilityIdentifier("app-menu")
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
                }
                .padding(.horizontal, 4)
                .seaglassSurface()
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Seaglass.hairline).frame(height: 0.5).allowsHitTesting(false)
                }
                // One layout for both modes: panes A and B stay the same views and only move and resize,
                // so switching between two panes and tabs, and between tabs, springs smoothly with a tap.
                // Both panes stay loaded, so each tab keeps its folder and scroll position. Inactive tabs move
                // off-screen inside the clipped area, so they never overlap or catch taps on the active pane.
                GeometryReader { area in
                    paneArea(size: area.size)
                }
                .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: activeTab)
                .sensoryFeedback(.impact(flexibility: .solid, intensity: 0.8), trigger: tabMode)
                // Bars slide up from the bottom when they appear and slide away when they finish.
                VStack(alignment: .leading, spacing: 0) {
                    TextFromPCBar()
                    if let snapshot = usbBridge.pcTransfer { USBPCTransferBar(snapshot: snapshot).transition(motion.bar(reduceMotion)) }
                    ForEach(usbBridge.pcSaves) { USBPCTransferBar(snapshot: $0.snapshot, save: $0).transition(motion.bar(reduceMotion)) }
                    if bgOps.running { BackgroundOpBar(center: bgOps).transition(motion.bar(reduceMotion)) }
                    if let offer = undoOffer {
                        UndoBar(offer: offer) { undo(offer) }.transition(motion.bar(reduceMotion))
                    }
                    if transfers.running { TransferBar(center: transfers).transition(motion.bar(reduceMotion)) }
                    else if let status = transferStatus {
                        HStack {
                            Text(status)
                            Spacer()
                            Button("OK") { transferStatus = nil }
                        }.font(.footnote).padding(.horizontal, 16).padding(.vertical, 8).seaglassSurface()
                        .transition(motion.bar(reduceMotion))
                    }
                    // Build 87: what waits to be pasted stays visible, also beside a copy that runs.
                    if let shelf {
                        HStack {
                            Label("\(shelf.items.count) selected for \(shelf.move ? "moving" : "copying")",
                                  systemImage: shelf.move ? "scissors" : "doc.on.clipboard")
                                .contentTransition(.numericText())
                            Spacer()
                            Button("Clear") { self.shelf = nil }
                        }.font(.footnote).padding(.horizontal, 16).padding(.vertical, 8).seaglassSurface()
                        .transition(motion.bar(reduceMotion))
                    }
                }
                .animation(motion.spring(reduceMotion), value: usbBridge.pcTransfer != nil)
                .animation(motion.spring(reduceMotion), value: usbBridge.pcSaves.count)
                .animation(motion.spring(reduceMotion), value: bgOps.running)
                .animation(motion.spring(reduceMotion), value: transfers.running)
                .animation(motion.spring(reduceMotion), value: transferStatus)
                .animation(motion.spring(reduceMotion), value: shelf?.items.count)
                .animation(motion.spring(reduceMotion), value: undoOffer?.id)
                if tabMode {
                    HStack {
                        PaneTabs(first: first, second: second, active: $activeTab)
                        Menu {
                            Button("New tab") { activeTab = tabs.add().index }
                            ForEach(tabs.entries) { entry in
                                Button("Tab " + String(entry.index + 1)) { activeTab = entry.index }
                            }
                            if activeTab >= 2 {
                                Button("Close current tab", role: .destructive) {
                                    let old = activeTab
                                    activeTab = 0
                                    tabs.remove(old)
                                }
                            }
                        } label: {
                            Label(activeTab >= 2 ? "Tab " + String(activeTab + 1) : "Tabs", systemImage: "rectangle.on.rectangle")
                        }
                    }
                    .padding(.trailing, 10)
                    .padding(.vertical, 6)
                    .seaglassSurface()
                }
                // Glass under the home indicator, so the last bar reaches the bottom edge.
                Color.clear.frame(height: 0).background(Seaglass.glass(reduceTransparency, over: background.shown))
            }
        }
        .background { SeaglassBackdrop() }
        .tint(Seaglass.accent)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                ScrollSample.shared.stop()
                expireUndo()
                // Build 79 (NX079-01): a search holds files, which iOS doesn't allow for long outside the app.
                bgOps.leftApp()
                // Build 79 (NX079-10): keeping the screen awake by hand ends here; the next time is a new choice.
                wakeLock.leftScreen()
                // Build 75 (NX075-08, F-14): with nothing copying, the idle Wi-Fi link pauses in the background.
                usbBridge.enterBackground()
            }
            if phase == .active {
                usbBridge.enterForeground()
                // Build 58: back in the app, the link to a trusted PC starts again by itself.
                usbBridge.startTrustedLinkIfPossible()
            }
        }
        .onChange(of: transfers.moving) { _, moving in
            // Build 75 (NX075-08): a copy that ends in the background lets the idle link pause then. Build 79
            // (NX079-06): so does a batch that pauses there.
            if !moving, usbBridge.inBackground { usbBridge.enterBackground() }
        }
        .onChange(of: working) { _, isWorking in
            if isWorking {
                if workingWakeToken == nil { workingWakeToken = wakeLock.acquire() }
            } else {
                if let token = workingWakeToken {
                    wakeLock.release(token)
                    workingWakeToken = nil
                }
                // Other work (a speed test, a sync) also sets `working`; a file action waiting for it goes next.
                actionLine.wake()
            }
        }
        .task {
            async let a: Void = first.start(); async let b: Void = second.start(); _ = await (a, b)
            panesStarted = true
        }
        .task {
            // Build 58: a trusted PC is reached over Wi-Fi as soon as NewExplorer opens (the Wi-Fi
            // check gets a moment to learn the network first).
            try? await Task.sleep(nanoseconds: 600_000_000)
            usbBridge.watchNetwork()
            usbBridge.startTrustedLinkIfPossible()
        }
        // Build 80 (NX080-05): Send report's hooks, in one modifier so that the compiler can still check this body.
        .modifier(SendReportHooks(bridge: usbBridge, scenePhase: scenePhase, makeBody: { await makeReportBody(screen: $0) },
                                  screen: { reportScreen() },
                                  findPC: { await findReportCompanion(fresh: $0, only: $1) }))
        .modifier(StepHooks(scenePhase: scenePhase, tab: activeTab, pages: openPages))
        // Build 83 (review repair 2): move open PC folders onto the cable as soon as it is ready, and back when out.
        .modifier(RouteSyncHooks(bridge: usbBridge, transfersMoving: transfers.moving, panesStarted: panesStarted,
                                 sessionIDs: openCompanionSessions().map(ObjectIdentifier.init), fromOutside: openCompanionSessions().contains { $0.activeLink == .away },
                                 sync: { syncOpenPCFolders() }))
        // Build 85: the panel, the page of a PC, and which PC is here.
        .modifier(MyDevicesHost(scenePhase: scenePhase, panes: { pcsInPanes() }, panesAway: { pcsFromOutside() }, foldersOutside: { foldersFromOutside() }, serversInPanes: { serversInPanes() }, foldersOf: { foldersOf($0) }, copies: { transfers.running }, show: { if tabMode, let tab = ["A": 0, "B": 1][$0] { activeTab = tab } }))
        // A Shortcut or Siri asked to open a favorite location: it opens in the pane in front once the panes are ready.
        .onChange(of: panesStarted) { _, _ in openShortcutRequest() }
        .onChange(of: shortcuts.favorite) { _, _ in openShortcutRequest() }
        .task {
            if activeTab >= 2 && !tabs.entries.contains(where: { $0.index == activeTab }) { activeTab = 0 }
            for tab in tabs.entries { await tab.pane.start() }
        }
        .sheet(isPresented: $showingSFTP, onDismiss: { Task { await reloadPanes(showing: [.appFiles]) } }) { SFTPBrowser() }
        .sheet(isPresented: $showingSettings, onDismiss: {
            ScrollSample.shared.begin(currentActivePane, transfers: transfers)
            // One sheet at a time: the SFTP page opens once Settings has closed.
            if sftpAfterSettings { sftpAfterSettings = false; showingSFTP = true }
        }) {
            SettingsView(logs: logs, makeReport: { try await makeDiagnosticsReport() },
                         quickSFTP: { sftpAfterSettings = true },
                         clearTemporaryFiles: { try await clearTemporaryFiles() }, busy: usesTemporaryFiles)
                .tint(Seaglass.accent)
        }
        .sheet(item: $picker, onDismiss: {
            pickerShowing = false
            presentFolderAliases()
        }) { request in
            FilesPicker(mode: request.mode) { urls in
                picker = nil
                if let task = request.pane.finishPicking(urls, mode: request.mode) {
                    Task {
                        await task.value
                        pendingFolderAliases.append(contentsOf: request.pane.takeFolderAliases())
                        presentFolderAliases()
                    }
                }
            }
        }
        // Files from other apps: Open in or Copy to Newexplorer, or a file opened from Files.
        .onOpenURL { url in
            if receiving == nil { receiving = Receiving(urls: [url]) }
            else if receiving?.urls.contains(url) == false { receiving?.urls.append(url) }
        }
        .sheet(item: $receiving) { item in
            let previewable = Incoming.previewableURLs(item.urls)
            let archiveURL = Incoming.browsableArchive(item.urls)
            SaveToView(urls: item.urls, choices: saveChoices(for: item.urls), transfers: transfers,
                       preview: previewable.isEmpty ? nil : { previewIncoming(item.urls, previewable: previewable) },
                       browseArchive: archiveURL.map { url in { browseIncomingArchive(url) } },
                       save: { saveIncoming(item.urls, to: $0) },
                       cancel: { Incoming.discard(item.urls); receiving = nil })
        }
        .fullScreenCover(item: $incomingPreview, onDismiss: {
            if let discarded = incomingPreviewDiscard {
                transfers.whenIdle { Incoming.discard(discarded) }
                incomingPreviewDiscard = nil
            }
        }) { preview in
            ViewerView(request: preview.request, other: currentActivePane, transfers: transfers)
        }
        .accentOnEveryPage()
        .alert("NewExplorer", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK") { notice = nil }
        } message: { Text(notice ?? "") }
        .questionWords()
        .modifier(CleanUpHooks(cleanUps: cleanUps, notice: $notice, isReady: panesStarted))
        .sheet(item: $diagnosticsFile) { file in ActivityView(items: [file.url]) }
        .sheet(item: $reportSession) { session in
            ReportView(session: session, otherPane: reportOtherPane ?? second, transfers: transfers) {
                await reloadScannedPanes(for: session.roots)
            }
        }
        .sheet(item: $editingFile, onDismiss: {
            if let ws = remoteEditWorkspace {
                Files.releaseWorkspace(ws)
                try? Files.fm.removeItem(at: ws)
                remoteEditWorkspace = nil
            }
        }) { TextEditorSheet(request: $0) }
        .sheet(item: $compareRequest) { req in
            PaneCompareSheet(request: req, transfers: transfers) { items, fromPane, toPane in
                send(items, from: fromPane, to: toPane)
            }
        }
        .sheet(item: $batchRenameRequest) { req in
            BatchRenameSheet(request: req) { changes in
                executeBatchRename(changes, in: req.location, pane: batchRenamePane)
            }
        }
        .sheet(item: $folderAliasSession, onDismiss: { presentFolderAliases() }) { FolderAliasSheet(session: $0) }
        .onAppear {
            logs.connect(blocker: { testBlocker() })
            usbBridge.isBusy = { transfers.moving || working }
            usbBridge.registerPaneProvider { [first, second] in
                var out: [USBPaneFolderSnapshot] = []
                for (id, label, pane) in [("pane_a", "Pane A", first), ("pane_b", "Pane B", second)] {
                    if case let .folder(grant, url) = pane.location, !pane.location.isAppFiles {
                        out.append(USBPaneFolderSnapshot(id: id, title: "\(label) · \(pane.location.title)", url: url, grant: grant))
                    }
                }
                return out
            }
            #if DEBUG
            showDebugScreen()
            #endif
        }
    }

    private func presentFolderAliases() {
        guard !pickerShowing, picker == nil, folderAliasSession == nil, !pendingFolderAliases.isEmpty else { return }
        let requests = pendingFolderAliases
        pendingFolderAliases = []
        folderAliasSession = FolderAliasSession(requests: requests)
    }

    private func openShortcutRequest() {
        guard panesStarted, let id = shortcuts.favorite else { return }
        shortcuts.favorite = nil
        guard let item = FavoriteLocations.shared.items.first(where: { $0.id == id }) else {
            notice = "That favorite location is no longer saved."
            return
        }
        let pane = currentActivePane
        Task { await pane.openFavorite(item) }
    }
    private var currentActivePane: Pane {
        guard tabMode else { return first }
        if activeTab == 1 { return second }
        if let tab = tabs.entries.first(where: { $0.index == activeTab }) { return tab.pane }
        return first
    }

    private var allTabTargets: [SendTarget] {
        [SendTarget(id: "A", label: "Tab 1", pane: first),
         SendTarget(id: "B", label: "Tab 2", pane: second)]
        + tabs.entries.map { SendTarget(id: String($0.index + 1), label: "Tab \($0.index + 1)", pane: $0.pane) }
    }

    private func paneArea(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            placedPane(first, label: "A", index: 0, size: size)
            placedPane(second, label: "B", index: 1, size: size)
            if tabMode {
                ForEach(tabs.entries) { entry in
                    placedPane(entry.pane, label: String(entry.index + 1), index: entry.index, size: size)
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        #if DEBUG
        .background(SlideMarker(label: SlideMarker.area, place: CGRect(origin: .zero, size: size), area: size))
        #endif
        .clipped()
        .animation(motion.bouncy(reduceMotion), value: tabMode)
        .animation(motion.bouncy(reduceMotion), value: activeTab)
    }

    private func placedPane(_ model: Pane, label: String, index: Int, size: CGSize) -> some View {
        // Keep inactive panes off-screen without toggling opacity, allowsHitTesting, or
        // accessibilityHidden: on iOS 26 SwiftUI, transitioning those modifiers from hidden to
        // visible re-wraps icon-only Buttons around orphaned child Images (parent == nil),
        // breaking hit-testing on the active tab.
        let place: CGRect = Self.paneFrame(index: index, active: activeTab, tabMode: tabMode, size: size, gap: Self.paneGap)
        let sideBySide = size.width > size.height
        return pane(model, label: label)
            .frame(width: place.width, height: place.height)
            #if DEBUG
            .background(SlideMarker(label: label, place: place, area: size))
            #endif
            // Build 59: panes touch; a hairline marks where pane B starts.
            .overlay(alignment: sideBySide ? .leading : .top) {
                if index == 1 && !tabMode {
                    Rectangle().fill(Seaglass.hairline)
                        .frame(width: sideBySide ? 0.5 : nil, height: sideBySide ? nil : 0.5)
                        .allowsHitTesting(false)
                }
            }
            // Build 81: the pane is one piece while it slides, so its files, its path and its menus come in with it.
            .geometryGroup()
            .modifier(PaneSlide(x: place.minX, y: place.minY))
    }

    /// Build 59: no space between the panes.
    nonisolated static let paneGap: CGFloat = 0
    /// Where a pane sits. With two panes, A and B share the screen (side by side when it is wide,
    /// one above the other otherwise); in tab mode each tab fills it, with earlier tabs off to the
    /// left and later ones off to the right.
    nonisolated static func paneFrame(index: Int, active: Int, tabMode: Bool, size: CGSize, gap: CGFloat = 8) -> CGRect {
        if tabMode {
            return CGRect(x: tabOffset(index: index, active: active, width: size.width + 40), y: 0, width: size.width, height: size.height)
        }
        if index > 1 { return CGRect(x: size.width + 40, y: 0, width: size.width, height: size.height) }
        if size.width > size.height {
            let half: CGFloat = max((size.width - gap) / 2, 0)
            return CGRect(x: index == 0 ? 0 : half + gap, y: 0, width: half, height: size.height)
        }
        let half: CGFloat = max((size.height - gap) / 2, 0)
        return CGRect(x: 0, y: index == 0 ? 0 : half + gap, width: size.width, height: half)
    }
    /// Where a tab sits: the active one on screen, earlier ones to the left and later ones to the right.
    nonisolated static func tabOffset(index: Int, active: Int, width: CGFloat) -> CGFloat {
        index == active ? 0 : (index < active ? -width : width)
    }

    private func pane(_ model: Pane, label: String) -> some View {
        let other = model === first ? second : first
        let otherLabel = model === first ? "B" : "A"
        let targets: [SendTarget] = tabMode
            ? allTabTargets.filter { $0.pane !== model }
            : [SendTarget(id: otherLabel, label: "Pane " + otherLabel, pane: other)]
        return PaneView(pane: model, other: other, targets: targets, transfers: transfers, label: label, off: working, canPaste: shelf != nil,
                        renameAlias: { request in
                            pendingFolderAliases.append(request)
                            presentFolderAliases()
                        },
                        pick: { pickerShowing = true; picker = FilesPickerRequest(mode: $0, pane: model) },
                        copy: { move in
                            model.take(model.selectedListedRows, move: move) { selection in
                                guard !move || selection.canCut else {
                                    notice = NXProblem.hint("Some selected items can only be copied. Deselect them to cut.", doing: .cut, at: .of(model.location))
                                    return
                                }
                                shelf = selection
                                NXStep.did(move ? .cut : .copy, at: .of(selection.from), count: selection.items.count)
                                transferStatus = nil
                            }
                        },
                        paste: { transfer(into: model) },
                        scan: { scan(model, other: other) },
                        comparePanes: { compareRequest = PaneCompareRequest(model, other) },
                        batchRename: { rows in
                            batchRenamePane = model
                            batchRenameRequest = BatchRenameRequest(entries: rows, allSiblings: model.rows.map(\.name), location: model.location)
                        },
                        send: { items, target in send(items, from: model, to: target) },
                        receive: { items, source in send(items, from: source, to: model) },
                        archive: { archive($0, extract: $1, pane: model, password: $2) },
                        compress: { compress($0, named: $1, pane: model) },
                        createFile: { createAndEditTextFile($0, pane: model) },
                        editText: { openTextEditor($0, at: $1) },
                        exportSCAD: { exportSCAD($0, format: $1, pane: model) },
                        action: { edit($0, pane: model) },
                        confirmDelete: { confirmDelete($0, in: model) })
    }

    private func executeBatchRename(_ changes: [(entry: Entry, target: String)], in location: Location, pane: Pane?) {
        guard !changes.isEmpty else { return }
        inLine {
            transferStatus = nil
            do {
                let began = ProcessInfo.processInfo.systemUptime
                let count = try await BatchRenameExecutor.execute(changes, at: location)
                NXStep.ended(.batchRename, at: .of(location), count: count, began: began)
                pane?.setSelecting(false)
                await reloadPanes(showing: [location])
                transferStatus = "Renamed \(count) \(count == 1 ? "item" : "items")."
            } catch {
                await reloadPanes(showing: [location])
                notice = NXProblem.text(error, doing: .batchRename, at: .of(location))
            }
        }
    }

    private func previewIncoming(_ allURLs: [URL], previewable: [URL]) {
        receiving = nil
        let grants = previewable.map(FolderGrant.init)
        let entries = previewable.map(Incoming.entry(for:))
        incomingPreviewDiscard = allURLs
        let preview = IncomingPreview(request: ViewerRequest(items: entries, start: 0, source: .selectedFiles(grants), outcome: ViewerOutcome()),
                                      inboxURLs: allURLs)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            incomingPreview = preview
        }
    }

    private func browseIncomingArchive(_ url: URL) {
        receiving = nil
        let target = currentActivePane
        Task {
            do {
                if Incoming.isInbox(url) {
                    let tempFolder = try Files.workspace()
                    do {
                        let moved = tempFolder.appendingPathComponent(try safeName(url.lastPathComponent))
                        try Files.fm.moveItem(at: url, to: moved)
                        await target.openArchive(ArchiveRef(url: moved, parent: target.location, temporaryWorkspace: tempFolder))
                    } catch {
                        try? Files.fm.removeItem(at: tempFolder)
                        throw error
                    }
                } else {
                    let grant = FolderGrant(url)
                    await target.openArchive(ArchiveRef(url: grant.url, parent: .selectedFiles([grant])))
                }
            } catch {
                Incoming.discard([url])
                notice = NXProblem.text(error, doing: .openFile, at: .iphone)
            }
        }
    }

    // Where a received file can go: App files, and each pane's location that accepts it.
    private func saveChoices(for urls: [URL]) -> [SaveChoice] {
        var choices = [SaveChoice(title: "App files", symbol: "iphone", location: .appFiles)]
        let panes = [("A", first), ("B", second)] + tabs.entries.map { (String($0.index + 1), $0.pane) }
        for (label, pane) in panes where pane.message == nil && accepts(pane.location, urls) {
            choices.append(SaveChoice(title: "Pane \(label) · \(pane.location.title)", symbol: pane.location.symbol, location: pane.location))
        }
        return choices
    }
    private func accepts(_ location: Location, _ urls: [URL]) -> Bool {
        switch location {
        case .folder: return !location.isAppFiles
        case let .place(place): return Places.shared.hasRoot(place)
        case .share, .sftp, .webdav: return true
        case .photos:
            return urls.allSatisfy { url in
                UTType(filenameExtension: url.pathExtension).map { $0.conforms(to: .image) || $0.conforms(to: .movie) } ?? false
            }
        case .selectedFiles, .archive: return false
        }
    }
    private func saveIncoming(_ urls: [URL], to destination: Location) {
        receiving = nil
        let grants = urls.map(FolderGrant.init)
        transferStatus = nil
        transfers.start(urls.map(Incoming.entry(for:)), from: .selectedFiles(grants), to: destination, move: false) { report in
            // iOS's own copies in the Inbox go once saved; a file opened from Files stays where it is.
            if report.failure == nil && !report.cancelled && !report.stopped { Incoming.discard(urls) }
            transferStatus = summary(report, move: false, to: destination)
            if let words = report.message { notice = words }
            Task { await reloadPanes(showing: [destination, .appFiles]) }
        }
    }

    // Reloads, in place, only the panes that show one of the changed locations.
    private func reloadPanes(showing locations: [Location]) async {
        let keys = locations.reduce(into: Set<String>()) { $0.formUnion($1.spotKeys) }
        for pane in [first, second] + tabs.entries.map(\.pane) where !keys.isDisjoint(with: pane.location.spotKeys) { await pane.reload() }
    }
    private func reloadScannedPanes(for roots: [ScanRoot]) async {
        for pane in [first, second] + tabs.entries.map(\.pane) {
            switch pane.location.base {
            case .place:
                await pane.reload()
            case let .folder(_, url):
                if roots.contains(where: { Files.samePath(url, $0.url) || Files.isInside(url, $0.url) || Files.isInside($0.url, url) }) {
                    await pane.reload()
                }
            default:
                break
            }
        }
    }
    private func summary(_ report: TransferCenter.Report, move: Bool, to destination: Location) -> String {
        var parts = ["\(move ? "Moved" : "Copied") \(report.done) to \(destination.title)"]
        if report.done > 0, let rate = report.averageBytesPerSecond {
            parts.append(TransferRate.speedText(rate) + " avg")
        }
        if report.skipped > 0 { parts.append("skipped \(report.skipped)") }
        if report.cancelled { parts.append("cancelled") }
        if report.stopped { parts.append("stopped") }
        if let kept = report.oldFolders { parts.append(kept) }
        return parts.joined(separator: " · ")
    }
    private func transfer(into pane: Pane) {
        guard let selection = shelf else { return }
        guard !selection.move || selection.canCut else { notice = NXProblem.hint("Some selected items can only be copied.", doing: .cut, at: .of(selection.from)); return }
        shelf = nil
        let destination = pane.location
        NXStep.did(.paste, at: .of(selection.from, destination), count: selection.items.count)
        transferStatus = nil
        transfers.start(selection.items, from: selection.from, homes: selection.homes, to: destination, move: selection.move) { report in
            if shelf == nil {
                if report.failure == nil && !report.cancelled && !report.stopped { shelf = nil }
                // Only the unfinished items stay on the clipboard, so Paste carries on from there.
                else { shelf = selection.remaining(after: report.finished) }
            }
            transferStatus = summary(report, move: selection.move, to: destination)
            if let words = report.message { notice = words }
            Task { await reloadPanes(showing: selection.move ? [destination, selection.from] + selection.homes.values : [destination]) }
        }
    }
    private func send(_ items: [Entry], from source: Pane, to target: Pane) {
        guard !items.isEmpty else { return }
        let possible = source.send(items, to: target, notice: { notice = $0 }) { plan in
            transferStatus = nil
            transfers.start(plan.items, from: plan.origin, homes: plan.homes, to: plan.destination, move: false) { report in
                transferStatus = summary(report, move: false, to: plan.destination)
                if let words = report.message { notice = words }
                Task { await reloadPanes(showing: [plan.destination]) }
            }
        }
        if !possible {
            notice = NXProblem.hint("Some selected items cannot be sent to this folder. Check the selection and destination.",
                                    doing: .copy, at: .of(source.location, target.location))
        }
    }
    private func localFolder(_ location: Location) -> URL? {
        switch location {
        case let .folder(_, url): return url
        case let .place(place): return Places.shared.root(place)?.url
        default: return nil
        }
    }
    private func edit(_ action: FileAction, pane: Pane) {
        let location = pane.location
        switch action {
        case .delete:
            // Never accept bare names from a dialog. Only confirmDelete has the original binding.
            notice = NXProblem.text(DeleteSelection.refused, doing: .delete, at: .of(location))
        case let .rename(entry, name):
            guard let folder = localFolder(location) else {
                // Remote rename has no conditional inverse. Never offer a name-only undo.
                run(action, at: location)
                return
            }
            let context = pane.deleteContext
            Task {
                guard let before = try? await FileActions.renameSnapshot(entry, in: folder),
                      pane.deleteContext == context else {
                    notice = NXProblem.text(LocalRevision.refused, doing: .rename, at: .of(location))
                    await reloadPanes(showing: [location])
                    return
                }
                run(action, at: location, pending: before) { done in
                    guard done, !name.utf8.elementsEqual(entry.name.utf8) else { return }
                    let renamed = Entry(id: name, name: name, isFolder: entry.isFolder, bytes: entry.bytes, date: entry.date,
                                        isPhoto: entry.isPhoto, placeRole: entry.placeRole)
                    guard let after = try? await FileActions.renameSnapshot(renamed, in: folder, undo: true),
                          let initial = before.revisions[entry.name], initial.stable == after.revisions[name]?.stable else { return }
                    offerUndo(UndoOffer(text: "Renamed to “\(name)”", undo: {
                        run(.rename(renamed, entry.name), at: location, pending: after)
                    }))
                }
            }
        default:
            run(action, at: location)
        }
    }
    /// Work on files that isn't a FileAction, after any action already running. A tap for it can come while the app works,
    /// because a page or a question stays open then.
    private func inLine(_ work: @escaping @MainActor () async -> Void) {
        NXDiagnostics.asOne { Task {
            await actionLine.turn { working }
            working = true
            defer {
                working = false
                actionLine.wake()
            }
            await work()
        } }
    }
    // Runs a file action at a fixed location, after any action already running, then reloads the panes showing it.
    private func run(_ action: FileAction, at location: Location, pending: PendingLocalAction? = nil, mark: String? = nil, requireIdle: Bool = false, then finished: (@MainActor (Bool) async -> Void)? = nil) {
        let shelfID = shelf?.id
        if requireIdle {
            do { try DeleteConfirmation.requireIdle(busy: working, waiting: actionLine.waiting) }
            catch {
                notice = NXProblem.text(error, doing: action.doing, at: .of(location))
                Task { await reloadPanes(showing: [location]) }
                return
            }
            working = true // Reserve synchronously, before another action can take the line.
        }
        NXDiagnostics.asOne { Task {
            if !requireIdle {
                await actionLine.turn { working }
                working = true
            }
            transferStatus = nil
            let began = ProcessInfo.processInfo.systemUptime
            defer {
                working = false
                actionLine.wake()
            }
            #if DEBUG
            // Time for a tap while the app works: UITests/SlideRowTests.swift.
            if ProcessInfo.processInfo.environment["NX_SLOW_WORK"] != nil { try? await Task.sleep(nanoseconds: 5_000_000_000) }
            #endif
            var done = false
            do {
                if let note = try await FileActions.perform(action, at: location, pending: pending, mark: mark) { notice = note }
                if case let .delete(deleted) = action, shelf?.id == shelfID {
                    shelf = shelf?.removing(deleted, at: location)
                }
                done = true
                NXStep.ended(action.doing, at: .of(location), count: action.count, began: began)
            } catch { notice = NXProblem.text(error, doing: action.doing, at: .of(location), began: began) }
            await reloadPanes(showing: [location])
            await finished?(done)
        } }
    }
    private func confirmDelete(_ request: DeleteConfirmation, in pane: Pane) {
        if request.selection.isRemote {
            do {
                try request.selection.validate(pane)
                guard scenePhase == .active else { throw DeleteSelection.refused }
                run(.delete(request.selection.items), at: request.selection.location, mark: request.mark, requireIdle: true)
            } catch {
                notice = NXProblem.text(error, doing: .delete, at: .of(request.selection.location))
                Task { await reloadPanes(showing: [request.selection.location]) }
            }
            return
        }
        Task {
            do {
                try await request.confirm(in: pane)
                guard scenePhase == .active else { throw DeleteSelection.refused }
                stageDelete(request)
            } catch {
                notice = NXProblem.text(error, as: error is ExplorerError ? error : DeleteSelection.refused, doing: .delete,
                                        at: .of(request.selection.location))
                await reloadPanes(showing: [request.selection.location])
            }
        }
    }

    private func stageDelete(_ request: DeleteConfirmation) {
        let panes = [first, second] + tabs.entries.map(\.pane)
        offerUndo(request.offer(in: panes) { action, location, pending, restore in
            run(action, at: location, pending: pending) { _ in restore() }
        })
    }
    private func offerUndo(_ offer: UndoOffer) {
        expireUndo()
        undoOffer = offer
        Task {
            try? await Task.sleep(nanoseconds: UInt64(UndoOffer.seconds * 1_000_000_000))
            expireUndo(offer.id)
        }
    }
    private func expireUndo(_ id: UUID? = nil) {
        UndoOffer.take(&undoOffer, matching: id)?.expire()
    }
    private func undo(_ offer: UndoOffer) {
        guard undoOffer?.id == offer.id else { return }
        undoOffer = nil
        offer.undo()
    }
    private func createAndEditTextFile(_ name: String, pane: Pane) {
        let location = pane.location
        inLine {
            transferStatus = nil
            do {
                if case let .sftp(session, path) = location {
                    let normalized = try PlainTextFile.normalizedNewName(name)
                    try await FileActions.perform(.createFile(normalized), at: location)
                    await reloadPanes(showing: [location])
                    let entry = Entry(id: normalized, name: normalized, isFolder: false, bytes: 0, date: Date())
                    // The editor takes the next turn.
                    openRemoteSFTPTextEditor(entry, session: session, path: path, location: location)
                    return
                }
                if case let .webdav(session, path) = location {
                    let normalized = try PlainTextFile.normalizedNewName(name)
                    try await FileActions.perform(.createFile(normalized), at: location)
                    await reloadPanes(showing: [location])
                    let entry = Entry(id: normalized, name: normalized, isFolder: false, bytes: 0, date: Date())
                    openRemoteWebDAVTextEditor(entry, session: session, path: path, location: location)
                    return
                }
                let created = try await FileActions.createTextFile(named: name, at: location)
                await reloadPanes(showing: [location])
                editingFile = TextEditorRequest(url: created.url, keep: created.keep) {
                    Task { await reloadPanes(showing: [location]) }
                }
            } catch { notice = NXProblem.text(error, doing: .newFile, at: .of(location)) }
        }
    }
    private func openTextEditor(_ row: Entry, at location: Location) {
        if case let .sftp(session, path) = location {
            openRemoteSFTPTextEditor(row, session: session, path: path, location: location)
            return
        }
        if case let .webdav(session, path) = location {
            openRemoteWebDAVTextEditor(row, session: session, path: path, location: location)
            return
        }
        Task {
            guard let spot = container(of: row, in: location) else { return }
            let (folder, keep) = spot
            let url = folder.appendingPathComponent(row.name)
            editingFile = TextEditorRequest(url: url, keep: keep) {
                Task { await reloadPanes(showing: [location]) }
            }
        }
    }
    private func openRemoteWebDAVTextEditor(_ row: Entry, session: WebDAVSession, path: String, location: Location) {
        inLine {
            do {
                let ws = try Files.workspace()
                Files.protectWorkspace(ws)
                let local = ws.appendingPathComponent(try safeName(row.name))
                let remotePath = session.child(path, try safeName(row.name))
                // Build 74: note the file's state before downloading, so Save can tell if it changed.
                let remote = RemoteTextTarget.webDAV(session: session, folder: path, name: try safeName(row.name))
                await remote.open()
                do {
                    try await session.downloadFile(atPath: remotePath, to: local, knownSize: row.bytes)
                    await remote.downloaded(local)
                } catch {
                    Files.releaseWorkspace(ws)
                    try? Files.fm.removeItem(at: ws)
                    throw error
                }
                remoteEditWorkspace = ws
                editingFile = TextEditorRequest(url: local, displayName: row.name, remote: remote, place: .of(location), onSaved: {
                    Task { await reloadPanes(showing: [location]) }
                })
            } catch {
                notice = NXProblem.text(error, doing: .openFile, at: .of(location))
            }
        }
    }
    private func openRemoteSFTPTextEditor(_ row: Entry, session: SFTPSession, path: String, location: Location) {
        inLine {
            do {
                let ws = try Files.workspace()
                Files.protectWorkspace(ws)
                let local = ws.appendingPathComponent(try safeName(row.name))
                let remotePath = session.child(path, try safeName(row.name))
                // Build 74: note the file's state before downloading, so Save can tell if it changed.
                let remote = RemoteTextTarget.sftp(session: session, folder: path, name: try safeName(row.name))
                await remote.open()
                do {
                    try await session.downloadFile(atPath: remotePath, to: local)
                    await remote.downloaded(local)
                } catch {
                    Files.releaseWorkspace(ws)
                    try? Files.fm.removeItem(at: ws)
                    throw error
                }
                remoteEditWorkspace = ws
                editingFile = TextEditorRequest(url: local, displayName: row.name, remote: remote, place: .of(location), onSaved: {
                    Task { await reloadPanes(showing: [location]) }
                })
            } catch {
                notice = NXProblem.text(error, doing: .openFile, at: .of(location))
            }
        }
    }
    @MainActor private func scan(_ pane: Pane, other: Pane) {
        let roots: [ScanRoot]
        var missingTopLevel: String?
        switch pane.location {
        case let .folder(grant, url):
            roots = [ScanRoot(label: "", grant: grant, url: url)]
        case let .place(place):
            roots = Places.shared.scanRoots(for: place)
            if !Places.shared.hasRoot(place) { missingTopLevel = place.title }
            guard !roots.isEmpty else {
                notice = "Open the top of \(place.title) or add app folders before checking for duplicates."
                return
            }
        default:
            return
        }
        let title = pane.location.title
        bgOps.search(roots, title: "Checking \(title)…", onSuccess: { found in
            reportOtherPane = other
            reportSession = ReportSession(title: title, roots: roots, missingTopLevelTitle: missingTopLevel, initial: found)
        }, onFailure: { msg in
            notice = msg
        })
    }
    // The folder that holds a row's file, for actions that write next to it.
    @MainActor private func container(of row: Entry, in location: Location) -> (URL, AnyObject)? {
        switch location {
        case let .folder(grant, url): return (url, grant)
        case let .place(place):
            guard row.placeRole == .rootItem, let root = Places.shared.root(place) else { return nil }
            return (root.url, root)
        default: return nil
        }
    }
    // Start in order. Both ways of making a ZIP hold the line until the last read finishes.
    private func archive(_ row: Entry, extract: Bool, pane: Pane, password: String = "") {
        let location = pane.location
        guard let spot = container(of: row, in: location) else { return }
        let (folder, keep) = spot
        let progress = Progress(totalUnitCount: 0)
        inLine {
            bgOps.start(title: (extract ? "Extracting " : "Compressing ") + row.name, doing: extract ? .unpack : .zip, at: .of(location), onCancel: { progress.cancel() }, reportsCommit: !extract, zipLine: extract ? nil : actionLine, work: {
                try await Task.detached {
                    try Task.checkCancellation()
                    try withExtendedLifetime(keep) {
                        let item = folder.appendingPathComponent(row.name)
                        if row.inCloud { try? Files.fm.startDownloadingUbiquitousItem(at: item) }
                        if extract { try ArchiveTools.extract(item, password: password) } else { _ = try Files.zip(item, progress: progress) }
                    }
                }.value
            }, onSuccess: {
                Task { await reloadPanes(showing: [location]) }
            }, onFailure: { msg in
                notice = msg
            })
        }
    }
    private func compress(_ rows: [Entry], named name: String, pane: Pane) {
        guard let row = rows.first else { return }
        let location = pane.location
        guard let spot = container(of: row, in: location),
              rows.allSatisfy({ $0.placeRole == nil || $0.placeRole == .rootItem }) else {
            notice = NXProblem.hint("Only items stored in this folder can be put in a ZIP here.", doing: .zip, at: .of(location))
            return
        }
        let (folder, keep) = spot
        let progress = Progress(totalUnitCount: 0)
        inLine {
            bgOps.start(title: "Compressing \(rows.count) \(rows.count == 1 ? "item" : "items")…", doing: .zip, at: .of(location), onCancel: { progress.cancel() }, reportsCommit: true, zipLine: actionLine, work: {
                try await Task.detached {
                    try Task.checkCancellation()
                    try withExtendedLifetime(keep) {
                        _ = try Files.zip(rows.map { folder.appendingPathComponent($0.name) }, named: name, in: folder, progress: progress)
                    }
                }.value
            }, onSuccess: {
                pane.setSelecting(false)
                Task { await reloadPanes(showing: [location]) }
            }, onFailure: { msg in
                notice = msg
            })
        }
    }
    private func exportSCAD(_ row: Entry, format: SCADExportFormat, pane: Pane) {
        let location = pane.location
        guard let spot = container(of: row, in: location) else { return }
        let (folder, keep) = spot
        let cancel = try? CADCancellation()
        var exportedName: String?
        bgOps.start(title: "Exporting \(row.name) as .\(format.fileExtension)…", doing: .scad, at: .of(location), onCancel: {
            cancel?.cancel()
        }, work: {
            let saved = try await Task.detached(priority: .userInitiated) {
                let item = folder.appendingPathComponent(row.name)
                return try SCADDocument.exportBeside(sourceURL: item, keep: keep, format: format, cancellation: cancel)
            }.value
            exportedName = saved.lastPathComponent
        }, onSuccess: {
            Task { await reloadPanes(showing: [location]) }
            if let exportedName { notice = "Exported “\(exportedName)”." }
        }, onFailure: { msg in
            notice = msg
        })
    }
}

// A change that can be undone for a few seconds from the bar at the bottom.
struct UndoOffer: Identifiable {
    #if DEBUG
    // 15 seconds, or more when a test says so: UITests/UnpackTouchTests.swift.
    static let seconds = ProcessInfo.processInfo.environment["NX_SLOW_WORK"].map { max(Double($0) ?? 0, 15) } ?? 5.0
    #else
    static let seconds = 5.0
    #endif
    let id = UUID()
    let text: String
    var symbol = "arrow.uturn.backward"
    let undo: @MainActor () -> Void
    var expire: @MainActor () -> Void = {}

    static func take(_ active: inout Self?, matching id: UUID? = nil) -> Self? {
        guard let offer = active, id == nil || offer.id == id else { return nil }
        active = nil
        return offer
    }
}

extension DeleteConfirmation {
    func offer(in panes: [Pane], submit: @escaping @MainActor
               (FileAction, Location, PendingLocalAction?, @escaping @MainActor () -> Void) -> Void) -> UndoOffer {
        let items = selection.items, location = selection.location
        let ids = Set(items.map(\.id))
        for pane in panes { pane.hidePending(ids, at: location) }
        let restore: @MainActor () -> Void = { for pane in panes { pane.showPending(ids, at: location) } }
        let text = items.count == 1 ? "Deleting “\(items[0].name)”" : "Deleting \(items.count) items"
        return UndoOffer(text: text, symbol: "trash", undo: restore,
                         expire: { submit(.delete(items), location, pending, restore) })
    }
}

struct UndoBar: View {
    let offer: UndoOffer
    let undo: () -> Void
    var body: some View {
        HStack {
            Label(offer.text, systemImage: offer.symbol).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Undo", action: undo).fontWeight(.semibold).accessibilityIdentifier("undo-bar-button")
        }
        .font(.footnote)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .seaglassSurface()
        .sensoryFeedback(.impact(weight: .light), trigger: offer.id)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("undo-bar")
    }
}

// An empty folder or search: a large quiet symbol over the message, like the system's empty screens.
struct EmptyStateLabel: View {
    let symbol: String
    let text: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Seaglass.accent.opacity(0.7))
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .listRowSeparator(.hidden)
    }
}

private struct SharedSelection: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// Build 84: what a clean-up on a server has left, in the app's own notice.
@MainActor private final class CleanUpNotice {
    private var shown: [OperationRecovery.Unseen] = []
    private var words: String?

    func say(_ unseen: [OperationRecovery.Unseen]) -> String? {
        shown = unseen
        words = ReplaceWords.together(unseen.map(\.words))
        return words
    }
    /// Only an OK under exactly these words counts.
    func closed(_ notice: String?) {
        guard let words, notice == words else { return }
        // Of more than three, the others are said next.
        OperationRecovery.shared.saw(shown)
        shown = []
        self.words = nil
    }
}

/// Says it when the panes are there, no other message is open and no page lies over them. A Replace that was interrupted has its names in
/// its record, so they come after a restart of the app too.
private struct CleanUpHooks: ViewModifier {
    let cleanUps: CleanUpNotice
    @Binding var notice: String?
    let isReady: Bool
    @State private var place = QuestionPlace()
    @State private var round = 0

    func body(content: Content) -> some View {
        content
            .background { QuestionPlace.Marker(place: place).accessibilityHidden(true).allowsHitTesting(false) }
            .onReceive(NotificationCenter.default.publisher(for: OperationRecovery.itemsKept).receive(on: DispatchQueue.main)) { _ in round += 1 }
            .onChange(of: notice) { was, now in
                guard now == nil else { return }
                cleanUps.closed(was)
                round += 1
            }
            .task(id: isReady ? round : -1) { await say() }
    }
    private func say() async {
        guard isReady else { return }
        let unseen = await Task.detached(priority: .utility) { OperationRecovery.shared.unseen() }.value
        guard !unseen.isEmpty else { return }
        while !Task.isCancelled {
            if notice == nil, QuestionPlace.isAppActive, place.over == .nothing {
                notice = cleanUps.say(Array(unseen.prefix(3)))
                return
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }
}

/// Build 80 (NX080-05): how Send report finds the PC and makes its body (also for the PC's GET /_nx_usb/diagnostics),
/// and its answers on the main screen. A waiting "Send when the PC connects" goes once the cable or Wi-Fi link is ready
/// with the app in front.
/// Build 83 (review repair 2): keeps open Companion folders on a single route per PC without reloading lists.
private struct RouteSyncHooks: ViewModifier {
    @ObservedObject var bridge: USBBridgeService
    @ObservedObject private var ways = WaySwitch.shared
    let transfersMoving: Bool
    let panesStarted: Bool
    let sessionIDs: [ObjectIdentifier]
    /// Build 86: a pane has a PC open from outside.
    let fromOutside: Bool
    let sync: () -> Void

    init(bridge: USBBridgeService, transfersMoving: Bool, panesStarted: Bool, sessionIDs: [ObjectIdentifier], fromOutside: Bool,
         sync: @escaping () -> Void) {
        self.bridge = bridge
        self.transfersMoving = transfersMoving
        self.panesStarted = panesStarted
        self.sessionIDs = sessionIDs
        self.fromOutside = fromOutside
        self.sync = sync
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: ways.switched) { _, _ in sync() }
            .onChange(of: bridge.usbOutboundReady) { _, _ in sync() }
            .onChange(of: bridge.connectedPeer?.fingerprint) { _, _ in sync() }
            // Build 86: at home again, a folder that was opened from outside goes over to the Wi-Fi by itself.
            .onChange(of: bridge.wifiOutboundReady) { _, ready in if ready, fromOutside { sync() } }
            .onChange(of: panesStarted) { _, ready in if ready { sync() } }
            .onChange(of: transfersMoving) { _, moving in if !moving { sync() } }
            .onChange(of: sessionIDs) { _, _ in if bridge.usbOutboundReady { sync() } }
    }
}

private struct SendReportHooks: ViewModifier {
    @ObservedObject var bridge: USBBridgeService
    let scenePhase: ScenePhase
    let makeBody: @MainActor (NXReportScreen?) async -> Data
    let screen: @MainActor () -> NXReportScreen
    let findPC: @MainActor (Bool, String?) async -> NXReportTarget?

    func body(content: Content) -> some View {
        content
            .onAppear {
                NXReportSource.shared.set(screen: { screen() }, makeBody)
                NXReportSender.shared.configure(findPC: findPC)
            }
            .onChange(of: bridge.usbLinkReady) { _, ready in if ready, scenePhase == .active { NXReportSender.shared.linkReady() } }
            .onChange(of: bridge.wifiLinkReady) { _, ready in if ready, scenePhase == .active { NXReportSender.shared.linkReady() } }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active, bridge.usbLinkReady || bridge.wifiLinkReady { NXReportSender.shared.linkReady() }
            }
            .modifier(SendReportNotice(sender: NXReportSender.shared) { $0 == .menu })
    }
}

/// Build 85: the steps of the whole screen for the report: in front or behind, the tab, and the pages that open over the panes. In a
/// modifier of its own, like the hooks above.
struct StepHooks: ViewModifier {
    let scenePhase: ScenePhase
    let tab: Int
    /// The word of each page and whether it is open.
    let pages: [String: Bool]

    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                switch phase {
                case .active:
                    NXStep.front()
                    NXStuckWatch.shared.start()
                case .background:
                    NXStuckWatch.shared.stop()
                    NXStep.behind()
                default:
                    // When iOS takes the screen away for a moment, for example for the app switcher, nothing is stuck.
                    NXStuckWatch.shared.stop()
                }
            }
            .onChange(of: tab) { _, tab in NXStep.did(.tab, kind: "tab_\(tab + 1)") }
            .onChange(of: pages) { old, new in
                for (word, open) in new where open && old[word] != true { NXStep.did(.sheet, kind: word) }
            }
    }
}

/// Build 80 (NX080-02): moves a pane. SwiftUI asks this modifier for every step of the spring, on the main thread, so
/// the native parts of the pane (its menus, address, search text and rows) move with it. With .offset alone, iOS 27
/// left them blank in a pane that slides in until the spring had settled, 0.9 s later.
struct PaneSlide: ViewModifier, Animatable {
    var x: CGFloat
    var y: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(x, y) }
        set { x = newValue.first; y = newValue.second }
    }
    func body(content: Content) -> some View { content.offset(x: x, y: y) }
}

/// Puts a menu or a preview together when it opens, not when its row is built.
struct WhenOpened<Content: View>: View {
    private let content: () -> Content
    init(@ViewBuilder _ content: @escaping () -> Content) { self.content = content }
    var body: some View { content() }
}

struct PaneView: View {
    @Namespace private var viewerZoom
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var pane: Pane
    @ObservedObject var places = Places.shared
    @ObservedObject var shares = SavedShares.shared
    @ObservedObject var sftpServers = SavedSFTPServers.shared
    @ObservedObject var webdavServers = SavedWebDAVServers.shared
    @ObservedObject var onPCs = ServersOnPCs.shared
    @ObservedObject var other: Pane
    let targets: [SendTarget]
    @ObservedObject var transfers: TransferCenter
    let label: String
    /// The app works on something: the pane takes no taps. The pages that lie over it still do.
    let off: Bool
    let canPaste: Bool
    let renameAlias: (FolderAliasRequest) -> Void
    let pick: (FilesPickerMode) -> Void
    // true for Cut, false for Copy.
    let copy: (Bool) -> Void
    let paste, scan: () -> Void
    let comparePanes: () -> Void
    let batchRename: ([Entry]) -> Void
    let send: ([Entry], Pane) -> Void
    // Rows dropped here from another pane: what they are and the pane they came from.
    let receive: ([Entry], Pane) -> Void
    let archive: (Entry, Bool, String) -> Void
    let compress: ([Entry], String) -> Void
    let createFile: (String) -> Void
    let editText: (Entry, Location) -> Void
    let exportSCAD: (Entry, SCADExportFormat) -> Void
    let action: (FileAction) -> Void
    let confirmDelete: (DeleteConfirmation) -> Void
    @ObservedObject var favorites = FavoriteLocations.shared
    @ObservedObject var recents = RecentFiles.shared
    @ObservedObject var layouts = PaneLayouts.shared
    @ObservedObject var background = AppBackground.shared
    @AppStorage(Motion.key) private var motion = Motion.standard
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var dropTargeted = false
    /// Build 63: the search box gives up the keyboard after Search, on a scroll and on a tap in the list.
    @FocusState private var searchFocused: Bool
    @State private var connecting = false
    @State private var prefill: SavedShare?
    @State private var connectingSFTP = false
    @State private var sftpPrefill: SavedSFTPServer?
    @State private var connectingWebDAV = false
    /// Build 58: the connect sheet opens as "Add a PC" or as "WebDAV server".
    @State private var webdavPCMode = true
    @State private var webdavPrefill: SavedWebDAVServer?
    @State private var viewing: ViewerRequest?
    @State private var viewerOutcome: ViewerOutcome?
    @State private var info: InfoRequest?
    @State private var sharing: SharedSelection?
    @State private var shareTemporaries: [URL] = []
    @State private var decrypting: Entry?
    @State private var archivePassword = ""
    @State private var zipNaming = false
    @State private var zipName = ""
    @State private var newName = ""
    @State private var renaming: Entry?
    @State private var naming = false
    @State private var creatingFile = false
    @State private var newFileName = ""
    @State private var deletion: DeleteConfirmation?
    /// The row that was swiped or long-pressed for "Delete …?". Nil when it belongs to the pane's menu.
    @State private var deletionRow: String?
    @State private var preparingDelete: UUID?

    private func requestDelete(_ rows: [Entry], at row: Entry? = nil) {
        guard preparingDelete == nil, deletion == nil else { return }
        let ticket = UUID()
        preparingDelete = ticket
        let selection = try? DeleteSelection(rows, in: pane)
        NXDiagnostics.asOne { Task {
            defer { if preparingDelete == ticket { preparingDelete = nil } }
            do {
                guard let selection else { throw DeleteSelection.refused }
                let request = try await selection.prepare(in: pane)
                guard preparingDelete == ticket, scenePhase == .active else { return }
                // A row that has left the list meanwhile can't carry the question.
                deletionRow = row.flatMap { pane.isInView($0.id) ? $0.id : nil }
                deletion = request
            } catch {
                guard preparingDelete == ticket else { return }
                pane.info = NXProblem.text(error, as: DeleteSelection.refused, doing: .delete, at: .of(pane.location))
                await pane.reload()
            }
        } }
    }
    /// Build 81: since iOS 26 a question points to the view it belongs to. So the row that was swiped or long-pressed
    /// carries "Delete …?", or the pane's menu, and only while it is asked: no other row has anything of it.
    @ViewBuilder private func deleteQuestion(at row: String?) -> some View {
        if let deletion, deletionRow == row {
            Color.clear
                .confirmationDialog(
                    deletion.title,
                    isPresented: Binding(get: { self.deletion != nil }, set: { if !$0 { self.deletion = nil } }),
                    titleVisibility: .visible, presenting: deletion
                ) { request in
                    Button("Delete", role: .destructive) { confirmDelete(request) }
                    Button("Cancel", role: .cancel) {}
                } message: { request in
                    Text(request.fromPhotos ? "Deleting from Photos also deletes the items from iCloud Photos and synced devices. Photos controls recovery in Recently Deleted." : "Files and folders will be permanently removed from this location. Check your selection before continuing.")
                }
                // A row that leaves the list takes its question along.
                .onDisappear { if deletionRow == row { self.deletion = nil } }
        }
    }
    @State private var downloading: String?
    @State private var highlightedRowID: String?
    @State private var highlightTask: Task<Void, Never>?

    private var local: Bool { if case .folder = pane.location { return true }; return false }
    private var photoLocation: Bool { if case .photos = pane.location { return true }; return false }
    // The Photos folder list itself, before a folder is opened.
    private var photosTop: Bool { if case .photos(nil) = pane.location { return true }; return false }
    private var archiveLocation: Bool { pane.location.isArchive }
    private var isShare: Bool { if case .share = pane.location { return true }; return false }
    private var isSFTP: Bool { if case .sftp = pane.location { return true }; return false }
    private var isWebDAV: Bool { if case .webdav = pane.location { return true }; return false }
    private func selectable(_ row: Entry) -> Bool { pane.isSelectable(row) }
    private var currentPlace: Place? { if case let .place(place) = pane.location { return place }; return nil }
    // Under a row's name: its note, then for files and photos the date and time, then a file's size.
    private func caption(_ row: Entry) -> String? {
        var parts: [String] = []
        if let note = row.note { parts.append(note) }
        if !row.isFolder, let date = row.date { parts.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if !row.isFolder, !row.isPhoto, let size = row.bytes { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    private var selectedRows: [Entry] { pane.selectedListedRows }
    private func beginCompressSelected() {
        let rows = selectedRows
        guard !rows.isEmpty else { return }
        zipName = Pane.defaultArchiveName(for: rows)
        zipNaming = true
    }
    // The folder a search result is in; nil for rows of this folder.
    private func home(_ row: Entry) -> Location? { pane.found == nil ? nil : pane.homes[row.id] }
    private func base(_ row: Entry) -> Location { home(row) ?? pane.location }
    // In a NewExplorer Companion folder on a PC, the PC makes the thumbnails.
    private func remoteThumbnail(_ row: Entry) -> RemoteThumbnailSource? {
        guard !row.isFolder, case let .webdav(session, folder) = base(row), session.capabilities.supportsThumbnails else { return nil }
        return RemoteThumbnailSource(session: session, path: session.child(folder, row.name))
    }
    private func open(_ location: Location, fromRowID: String? = nil) {
        Task { await pane.open(location, fromRowID: fromRowID) }
    }
    private func choose(_ mode: FilesPickerMode) {
        pane.query = ""
        pick(mode)
    }
    // The folder a row's file is in, so Send isn't offered into that same folder.
    private func sourceFolder(_ row: Entry) -> URL? {
        switch base(row) {
        case .photos, .archive, .share, .sftp, .webdav: return nil
        default: return base(row).fileURL(for: row)?.deletingLastPathComponent()
        }
    }
    private func sendTargets(for row: Entry) -> [SendTarget] {
        sendTargets(forRows: [row])
    }
    private func sendTargets(forRows rows: [Entry]) -> [SendTarget] {
        targets.filter { pane.canSend(rows, to: $0.pane) }
    }
    private func restoreScroll(using proxy: ScrollViewProxy) {
        guard let target = pane.pendingScrollTarget, !pane.busy else { return }
        guard pane.listed.contains(where: { $0.id == target.rowID }) else { return }
        pane.consumePendingScrollTarget(target.token)
        let anchor: UnitPoint = target.highlight ? .center : .top
        // Build 81: a line of the grid holds several files under the name of its first one, and the list knows only lines.
        let line = grid ? gridChunks.first { $0.rows.contains { $0.id == target.rowID } }?.id ?? target.rowID : target.rowID
        proxy.scrollTo(line, anchor: anchor)
        DispatchQueue.main.async {
            proxy.scrollTo(line, anchor: anchor)
            if target.highlight {
                withAnimation(motion.animation(.easeIn(duration: 0.15))) {
                    highlightedRowID = target.rowID
                }
                highlightTask?.cancel()
                highlightTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(motion.animation(.easeOut(duration: 0.45))) {
                        if highlightedRowID == target.rowID { highlightedRowID = nil }
                    }
                }
            }
        }
    }
    private var canCreateTextFile: Bool {
        if local || isSFTP || isWebDAV { return pane.location.allows >= .add }
        if let place = currentPlace { return places.hasRoot(place) }
        return false
    }
    private func canEditText(_ row: Entry) -> Bool {
        guard !row.isFolder, !row.inCloud, PlainTextFile.canEdit(row.name),
              (row.bytes ?? 0) <= Int64(PlainTextFile.maxBytes) else { return false }
        switch base(row) {
        case .folder, .sftp: return true
        case .webdav: return base(row).allows == .all
        case .place: return row.placeRole == .rootItem
        default: return false
        }
    }
    // Extract and Create ZIP write next to the item, so they need a folder on disk.
    private func writesNext(to row: Entry) -> Bool {
        home(row) == nil && (local || (currentPlace != nil && row.placeRole == .rootItem))
    }
    private func connectSaved(_ item: SavedShare) {
        NXDiagnostics.asOne { Task {
            do {
                if try await pane.connect(item) == false {
                    prefill = item
                    connecting = true
                } else { NXStep.did(.connect, at: .of(pane.location)) }
            } catch {
                pane.info = "Couldn’t connect to \(item.title). \(NXProblem.text(error, doing: .connect, at: NXPlace(.smb)))"
            }
        } }
    }
    private func connectSavedSFTP(_ item: SavedSFTPServer) {
        NXDiagnostics.asOne { Task {
            do {
                if try await pane.connectSFTP(item) == false {
                    sftpPrefill = item
                    connectingSFTP = true
                } else { NXStep.did(.connect, at: .of(pane.location)) }
            } catch {
                pane.info = "Couldn’t connect to \(item.title). \(NXProblem.text(error, doing: .connect, at: NXPlace(.sftp)))"
            }
        } }
    }
    private func connectSavedWebDAV(_ item: SavedWebDAVServer, place: String? = nil) {
        NXDiagnostics.asOne { Task {
            do {
                if try await pane.connectWebDAV(item, place: place) == false {
                    webdavPrefill = item
                    connectingWebDAV = true
                } else { NXStep.did(.connect, at: .of(pane.location)) }
            } catch {
                pane.info = "Couldn’t connect to \(item.title). \(NXProblem.text(error, doing: .connect, at: item.isCompanion ? .pc(.wifi) : NXPlace(.webdav)))"
            }
        } }
    }

    /// Build 85: what was chosen on My devices for this pane.
    private func opens(_ what: MyDevices.Opening.What) {
        switch what {
        case let .pc(item), let .webdav(item): connectSavedWebDAV(item)
        case let .place(item, place): connectSavedWebDAV(item, place: place)
        case .away:
            // Build 86: the page of the PC has made the connection already.
            NXDiagnostics.asOne { Task {
                guard let (session, folder, keeps) = AwayOpening.shared.take(label) else { return }
                await pane.open(.webdav(session, keeps ? pane.location.folder(for: session) : folder?.path ?? "/"))
            } }
        case let .share(item): connectSaved(item)
        case let .sftp(item): connectSavedSFTP(item)
        case .cable:
            NXDiagnostics.asOne { Task {
                do { await pane.open(.webdav(try await USBBridgeService.shared.makeUSBWebDAVSession(), "/")) }
                catch { pane.info = NXProblem.text(error, doing: .connect, at: .pc(.usb)) }
            } }
        }
    }

    @ViewBuilder private var locationChoices: some View {
        ForEach(Place.allCases, id: \.self) { place in
            Button(place.title, systemImage: place.symbol) { open(.place(place)) }
                .accessibilityIdentifier("place-\(place.rawValue)-" + label)
        }
        Button("Open a folder in this pane", systemImage: "folder") { choose(.folder) }
            .accessibilityIdentifier("choose-folder-" + label)
        Button("Browse Files locations", systemImage: "externaldrive") { choose(.files) }
            .accessibilityIdentifier("browse-files-" + label)
        Button("Open Photos", systemImage: "photo.on.rectangle") { open(.photos(nil)) }
            .accessibilityIdentifier("open-photos-" + label)
        // Same rows as the menu's PC section and "Other connections"; the network share row stays
        // near the top so it shows without scrolling in a half-height pane.
        otherConnectionChoices
        pcChoices
    }

    // MARK: Build 58: one PC section, the rest under "Other connections"

    /// Saved NewExplorer Companion PCs.
    private var savedPCs: [SavedWebDAVServer] { webdavServers.all.filter(\.isCompanion) }

    /// The saved servers that aren't on one of the PCs above (the same PC once as "Office-PC" and once as "Office-PC/shared" was confusing).
    /// Build 87: a server on a PC is one of the ways to it, on its page and behind the sign at the top. A share that may be on one stays out
    /// too, as before, until somebody has said that it isn't.
    private var otherServers: [SavedServer] {
        let sorted = MyDevices.shared.servers(MyDevices.shared.rows())
        return sorted.others.filter { server in
            if case .share = server { return sorted.asks[server.id] == nil }
            return true
        }
    }

    private func addPC() { webdavPrefill = nil; webdavPCMode = true; connectingWebDAV = true }

    @ViewBuilder private var pcChoices: some View {
        ForEach(savedPCs) { item in
            let places = PCPlace.toChoose(TrustedPCs.shared.record(for: item)?.places)
            if places.isEmpty {
                Button(item.title, systemImage: "laptopcomputer") { connectSavedWebDAV(item) }
                    .accessibilityIdentifier("saved-pc-" + label)
            } else {
                // Build 87: the PC opens more than one folder for this iPhone.
                Menu {
                    ForEach(places) { place in
                        Button(place.name, systemImage: "folder") { connectSavedWebDAV(item, place: place.id) }
                            .accessibilityIdentifier("saved-pc-place-" + label)
                    }
                } label: { Label(item.title, systemImage: "laptopcomputer") }
                    .accessibilityIdentifier("saved-pc-" + label)
            }
        }
        Button("My devices", systemImage: "laptopcomputer.and.iphone") { MyDevices.shared.panel = true }
            .accessibilityIdentifier("connect-usb-" + label)
        Button("Add a PC", systemImage: "qrcode.viewfinder") { addPC() }
            .accessibilityIdentifier("add-pc-" + label)
    }

    @ViewBuilder private var otherConnectionChoices: some View {
        Button("Network share (SMB)", systemImage: "network") { prefill = nil; connecting = true }
            .accessibilityIdentifier("connect-windows-" + label)
        Button("SFTP / SSH", systemImage: "server.rack") { sftpPrefill = nil; connectingSFTP = true }
            .accessibilityIdentifier("connect-sftp-" + label)
        Button("WebDAV server", systemImage: "globe") { webdavPrefill = nil; webdavPCMode = false; connectingWebDAV = true }
            .accessibilityIdentifier("connect-webdav-" + label)
        let servers = otherServers
        ForEach(servers) { item in
            Button(servers.contains { $0.id != item.id && $0.shortName == item.shortName } ? item.shortName + " · " + item.line(beside: servers) : item.shortName,
                   systemImage: item.symbol) { opens(item.what) }
        }
    }

    private var settingsButton: some View {
        Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }

    @ViewBuilder private var emptyRows: some View {
        if !pane.query.isEmpty {
            EmptyStateLabel(symbol: "magnifyingglass", text: "No matches for “\(pane.query)”.")
            Button("Clear search") { pane.query = "" }
        } else if pane.location.isAppFiles {
            locationChoices
            if !pane.rows.isEmpty {
                Button("Show hidden files") { pane.showHidden = true }
            }
        } else if !pane.rows.isEmpty {
            Button("Show hidden files") { pane.showHidden = true }
        } else if photoLocation {
            EmptyStateLabel(symbol: "photo.on.rectangle", text: "No photos or videos are available to NewExplorer.")
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited { settingsButton }
        } else if currentPlace != nil {
            EmptyView()
        } else if local {
            EmptyStateLabel(symbol: "folder", text: "No files were returned for this folder. Files may show additional locations.")
            Button("Browse Files locations", systemImage: "externaldrive") { choose(.files) }
                .accessibilityIdentifier("browse-empty-" + label)
            Button("Open another folder", systemImage: "folder") { choose(.folder) }
        } else {
            EmptyStateLabel(symbol: "folder", text: "This folder is empty.")
        }
    }
    // The pane is split into three parts because one `body` this long is past the type checker's limit on iOS 18.
    private var paneStack: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Menu {
                    // The main places first, above a divider.
                    Section {
                        ForEach(Place.allCases, id: \.self) { place in
                            Button(place.title, systemImage: place.symbol) { open(.place(place)) }
                                .accessibilityIdentifier("place-\(place.rawValue)-" + label)
                        }
                        Button("Open Photos", systemImage: "photo.on.rectangle") { open(.photos(nil)) }
                            .accessibilityIdentifier("open-photos-" + label)
                    }
                    Section("PC") { pcChoices }
                    Menu("Other connections", systemImage: "network") { otherConnectionChoices }
                        .accessibilityIdentifier("other-connections-" + label)
                    Section {
                        Button("App files", systemImage: "iphone") { open(.appFiles) }
                        if let name = pane.savedFolderName {
                            Button("Reopen \(name)", systemImage: "bookmark") {
                                Task { await pane.reopenFolder() }
                            }
                        }
                        Button("Open a folder in this pane", systemImage: "folder") { choose(.folder) }
                            .accessibilityIdentifier("choose-folder-" + label)
                        Button("Browse Files locations", systemImage: "externaldrive") { choose(.files) }
                            .accessibilityIdentifier("browse-files-" + label)
                    }
                    Menu("Favorite locations") {
                        Button("Add current location") {
                            do { try favorites.add(from: pane) } catch { pane.info = NXProblem.text(error, doing: .settings, at: .of(pane.location)) }
                        }.disabled(pane.favoriteSpot == nil)
                        ForEach(favorites.items) { item in
                            Button(item.title) { Task { await pane.openFavorite(item) } }
                        }
                        if !favorites.items.isEmpty {
                            Menu("Remove favorite") {
                                ForEach(favorites.items) { item in
                                    Button(item.title, role: .destructive) { favorites.remove(item) }
                                }
                            }
                        }
                    }
                    if !recents.items.isEmpty {
                        Menu("Recent files") {
                            ForEach(recents.items) { item in
                                Button(item.name + " · " + item.folder.title) { openRecent(item) }
                            }
                            Divider()
                            Button("Clear recent files", role: .destructive) { recents.clear() }
                        }
                        .accessibilityIdentifier("recent-files-" + label)
                    }
                } label: {
                    // A bigger icon with a visible border, so it reads as a button.
                    HStack(spacing: 3) {
                        Image(systemName: pane.location.symbol).font(.title3)
                        Text(label).font(.caption2.weight(.bold)).monospacedDigit()
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    // Build 59: a solid button, like the mockup.
                    .foregroundStyle(Seaglass.onAccent)
                    .background(Seaglass.accent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .menuOrder(.fixed)
                .accessibilityLabel("Pane \(label) location").accessibilityValue(pane.location.title)
                AddressBar(crumbs: pane.location.crumbs, owner: ObjectIdentifier(pane)) { open($0) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { pane.setSelecting(!pane.selecting) } label: {
                    Image(systemName: pane.selecting ? "checkmark.circle.fill" : "checkmark.circle")
                }.accessibilityLabel(pane.selecting ? "Stop selecting in pane \(label)" : "Select items in pane \(label)")
                .accessibilityIdentifier("select-mode-" + label)
                Button { Task { await pane.goBack() } } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!pane.canGoBack)
                .accessibilityLabel("Back")
                .accessibilityIdentifier("nav-back-" + label)
                Button { Task { await pane.goToParent() } } label: {
                    Image(systemName: "arrow.up")
                }
                .disabled(pane.location.parent == nil)
                .accessibilityLabel("Parent folder")
                Menu {
                    if pane.canGoForward {
                        Button("Forward", systemImage: "chevron.right") { Task { await pane.goForward() } }
                    }
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await pane.refreshInPlace() } }
                    Button("Compare with \(other.location.title)…", systemImage: "arrow.left.arrow.right.square") {
                        comparePanes()
                    }
                    .disabled(pane.busy || other.busy || pane.message != nil || other.message != nil
                              || pane.location.isFileSelection || other.location.isFileSelection || photosTop)
                    .accessibilityIdentifier("compare-panes-" + label)
                    Toggle("Show hidden files", isOn: $pane.showHidden)
                    Toggle("Grid view", systemImage: "square.grid.3x3", isOn: Binding(
                        get: { layouts.isGrid(label) },
                        set: { layouts.setGrid($0, for: label); NXStep.did(.view, kind: $0 ? "grid" : "list") }
                    ))
                    .accessibilityIdentifier("grid-view-" + label)
                    if grid {
                        Menu {
                            ForEach(Array(PaneLayouts.columnRange), id: \.self) { count in
                                Button { setGridColumns(count) } label: {
                                    if count == gridColumns { Label("\(count) per row", systemImage: "checkmark") }
                                    else { Text("\(count) per row") }
                                }.accessibilityIdentifier("grid-size-\(count)-" + label)
                            }
                        } label: { Label("Grid size", systemImage: "square.grid.2x2") }
                        .accessibilityIdentifier("grid-size-" + label)
                    }
                    if !photosTop {
                        Menu {
                            ForEach(pane.sortKeys, id: \.self) { key in
                                let order = pane.sortOrder
                                Button { pane.sort(by: key) } label: {
                                    if key == order.key { Label(key.title + " · " + key.direction(reversed: order.reversed), systemImage: "checkmark") }
                                    else { Text(key.title) }
                                }.accessibilityIdentifier("sort-\(key.rawValue)-" + label)
                            }
                            if !photoLocation {
                                Divider()
                                Toggle("Folders on top", isOn: Binding(
                                    get: { pane.sortOrder.foldersFirst },
                                    set: { pane.setFoldersFirst($0) }
                                ))
                                .accessibilityIdentifier("sort-folders-first-" + label)
                            }
                            Divider()
                            Button(photoLocation ? "Use as default for Photos" : "Use as default for all folders",
                                   systemImage: "checkmark.circle") {
                                pane.applySortAsDefault(clearOverrides: true)
                            }
                            .accessibilityIdentifier("sort-set-default-" + label)
                            if pane.hasFolderSortOverride {
                                Button(photoLocation ? "Reset album to default" : "Reset folder to default",
                                       systemImage: "arrow.uturn.backward") {
                                    pane.resetFolderSort()
                                }
                                .accessibilityIdentifier("sort-reset-folder-" + label)
                            }
                        } label: { Label("Sort by", systemImage: "arrow.up.arrow.down") }
                    }
                    Button("Select visible items") { pane.selecting = true; pane.marked = Set(pane.listed.filter(selectable).map(\.id)) }
                    Button("Clear selection") { pane.marked.removeAll() }
                    if !photoLocation && !pane.location.isFileSelection && !archiveLocation {
                        Button("Batch rename selected…", systemImage: "character.cursor.ibeam") {
                            batchRename(selectedRows)
                        }
                        .disabled(selectedRows.isEmpty || pane.found != nil || pane.location.allows < .all)
                        .accessibilityIdentifier("batch-rename-" + label)
                    }
                    if local || currentPlace != nil {
                        Button("Compress selected items…", systemImage: "archivebox") {
                            beginCompressSelected()
                        }.disabled(selectedRows.isEmpty || pane.found != nil)
                    }
                    if !photoLocation && !pane.location.isFileSelection && !archiveLocation {
                        Button("New folder", systemImage: "folder.badge.plus") {
                            renaming = nil
                            newName = ""
                            naming = true
                        }
                        .disabled(pane.location.allows < .add)
                        if canCreateTextFile {
                            Button("New text file", systemImage: "doc.badge.plus") {
                                newFileName = ""
                                creatingFile = true
                            }
                        }
                    }
                    Button("Delete selected…", systemImage: "trash", role: .destructive) {
                        requestDelete(pane.deleteTargets(forContextRow: nil))
                    }.disabled(selectedRows.isEmpty || pane.location.isFileSelection || archiveLocation || pane.found != nil || pane.location.allows < .all)
                    if local || currentPlace != nil {
                        Button("Find duplicates and empty folders", systemImage: "magnifyingglass") { scan() }
                    }
                } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Pane options")
                    // Build 75 review (MED-01): the menu button itself carries the pane, for UI tests.
                    .accessibilityIdentifier("pane-options-" + label)
                    .background { deleteQuestion(at: nil) }
            }.padding(.horizontal, 10).padding(.vertical, 8)
            .background(Seaglass.accent.opacity(0.055))
            Divider()
            HStack(spacing: 6) {
                // Build 61: a darker, bolder magnifier and a visible border make the search box easy to find.
                Image(systemName: "magnifyingglass").fontWeight(.semibold).foregroundStyle(.primary)
                TextField("Search this location", text: $pane.query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .onSubmit { searchFocused = false }
                // Build 63: a button beside the box puts the keyboard away (a tap gesture on the list stopped its buttons working).
                if searchFocused {
                    Button { searchFocused = false } label: { Image(systemName: "keyboard.chevron.compact.down") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Hide keyboard")
                        .accessibilityIdentifier("hide-keyboard-" + label)
                }
                if !pane.query.isEmpty { Button { pane.query = "" } label: { Image(systemName: "xmark.circle.fill") } }
                if DeepSearch.supports(pane.location) {
                    Button { pane.deepSearch.toggle() } label: {
                        Label("Subfolders", systemImage: pane.deepSearch ? "checkmark.square.fill" : "square")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Search subfolders too")
                    .accessibilityValue(pane.deepSearch ? "On" : "Off")
                    .accessibilityIdentifier("deep-search-" + label)
                }
                if DeepSearch.supportsContentSearch(pane.location) {
                    Button { pane.contentSearch.toggle() } label: {
                        Image(systemName: pane.contentSearch ? "doc.text.magnifyingglass" : "doc.text")
                            .foregroundStyle(pane.contentSearch ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Search inside files and pictures")
                    .accessibilityValue(pane.contentSearch ? "On" : "Off")
                    .accessibilityIdentifier("content-search-" + label)
                }
            }.font(.subheadline).padding(.horizontal, 10).padding(.vertical, 6)
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.28), lineWidth: 1))
            .padding(.horizontal, 8).padding(.vertical, 4)
            if pane.busy { Spacer(); ProgressView(); Spacer() }
            else if let message = pane.message {
                List {
                    Group {
                        Text(message).font(.callout)
                        if photoLocation && PHPhotoLibrary.authorizationStatus(for: .readWrite) == .denied {
                            settingsButton
                        }
                        if case let .archive(ref, _) = pane.location, ref.isSevenZip {
                            Button("Enter archive password…") { pane.askForPassword(of: ref, message: message) }
                        }
                        Button("Try again") { Task { await pane.refresh() } }
                        if let place = currentPlace {
                            Button("Open the top of \(place.title) again") { choose(.placeRoot(place)) }
                        } else if archiveLocation, let parent = pane.location.parent {
                            Button("Go back") { open(parent) }
                        } else if !photoLocation {
                            Button("Choose a folder again") { choose(.folder) }
                            Button("Browse Files locations") { choose(.files) }
                        }
                    }.listRowBackground(Color.clear)
                }.listStyle(.plain).scrollContentBackground(.hidden)
            } else {
                ScrollViewReader { proxy in
                    List {
                        // What isn't a file lies on the glass too, like the files.
                        Group {
                            if let warning = pane.bookmarkWarning { Text(warning).font(.footnote) }
                            if let folder = pane.notHereFolder, let pc = folder.pc { NotHereLine(pane: pane, pc: pc, folder: folder.folder, label: label) }
                            else if let info = pane.info { Text(info).font(.footnote) }
                            if SavedServer.of(pane.location) != nil { PaneAsksForItsPC(pane: pane) }
                            if let place = currentPlace, pane.found == nil { placeHeader(place) }
                            if pane.searching {
                                HStack {
                                    Text(pane.contentSearch ? "Searching files, contents and pictures…" : "Searching subfolders…")
                                    Spacer()
                                    ProgressView()
                                }.font(.footnote).foregroundStyle(.secondary)
                            } else if let found = pane.found, !found.isEmpty {
                                Text(found.count >= DeepSearch.limit ? "Showing the first \(DeepSearch.limit) matches in this folder and its subfolders."
                                                                     : "\(found.count) \(found.count == 1 ? "match" : "matches") in this folder and its subfolders.")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            if pane.listed.isEmpty && !pane.searching { emptyRows }
                        }.listRowBackground(Color.clear)
                        if grid {
                            // Grid view: rows of cells, so the list still loads only what's in view.
                            ForEach(gridChunks) { chunk in
                                HStack(alignment: .top, spacing: 8) {
                                    ForEach(chunk.rows) { row in cell(row) }
                                    ForEach(0..<max(0, gridColumns - chunk.rows.count), id: \.self) { _ in
                                        Color.clear.frame(maxWidth: .infinity)
                                    }
                                }
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                                .listRowBackground(Color.clear)
                            }
                        } else {
                            ForEach(pane.listed) { row in rowView(row) }
                        }
                        Group {
                            if case .photos(.some) = pane.location, !pane.photosComplete {
                                if pane.query.isEmpty {
                                    Button { Task { await pane.loadMorePhotos() } } label: {
                                        HStack {
                                            Text("Show more photos")
                                            if pane.loadingMore { Spacer(); ProgressView() }
                                        }
                                    }.disabled(pane.loadingMore).accessibilityIdentifier("show-more-" + label)
                                } else {
                                    // A search covers the whole folder, so the rest of it is loaded first.
                                    Button { Task { await pane.loadAllPhotos() } } label: {
                                        HStack {
                                            Text(pane.loadingMore ? "Searching all photos…" : "Search all photos")
                                            if pane.loadingMore { Spacer(); ProgressView() }
                                        }
                                    }.disabled(pane.loadingMore).accessibilityIdentifier("search-all-" + label)
                                }
                            }
                        }.listRowBackground(Color.clear)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .refreshable { await pane.reload() }
                    .animation(motion.quick(reduceMotion), value: pane.selecting)
                    .animation(motion.quick(reduceMotion), value: grid)
                    .animation(motion.quick(reduceMotion), value: gridColumns)
                    // Build 61: pinch the grid to change how many tiles fit in a row.
                    .simultaneousGesture(MagnifyGesture().onEnded { value in
                        guard grid else { return }
                        if value.magnification > 1.15 { setGridColumns(gridColumns - 1) }
                        else if value.magnification < 0.87 { setGridColumns(gridColumns + 1) }
                    })
                    .sensoryFeedback(.selection, trigger: pane.marked)
                    .scrollDismissesKeyboard(.immediately)
                    .onAppear { restoreScroll(using: proxy) }
                    .onChange(of: pane.pendingScrollTarget) { _, _ in restoreScroll(using: proxy) }
                }
                // Build 81: every listing has a list of its own. Without this, SwiftUI took the old one back while it faded, and a new folder started scrolled down.
                .id(pane.generation)
                .transition(.opacity)
            }
            let has = barButtons
            if has.isThere {
                Divider()
                HStack(spacing: 16) {
                    if has.copy {
                        Button { copy(false) } label: { Label("Copy \(selectedRows.count)", systemImage: "doc.on.doc") }.accessibilityIdentifier("copy-" + label)
                    }
                    if has.cut { Button { copy(true) } label: { Label("Cut", systemImage: "scissors") }.accessibilityIdentifier("cut-" + label) }
                    if has.send { sendBarButton }
                    Spacer()
                    if has.paste {
                        Button { paste() } label: { Label("Paste here", systemImage: "doc.on.clipboard") }
                            .disabled(pane.busy || pane.message != nil)
                            .accessibilityIdentifier("paste-" + label)
                    }
                }.font(.subheadline.weight(.semibold)).padding(10)
            }
        }
    }
    private var barButtons: PaneBarButtons {
        let rows = selectedRows
        guard !rows.isEmpty || canPaste else { return PaneBarButtons(ticked: false, canCut: false, canSend: false, waits: false, takes: false) }
        return PaneBarButtons(ticked: !rows.isEmpty, canCut: pane.makeShelf(move: true).canCut, canSend: !sendTargets(forRows: rows).isEmpty, waits: canPaste,
                              takes: !pane.location.isFileSelection && !archiveLocation && pane.location.allows >= .add)
    }
    // Send in the bottom bar: the ticked rows go to the other pane, or to the pane picked from the menu.
    @ViewBuilder private var sendBarButton: some View {
        let sending = selectedRows
        let destinations = sendTargets(forRows: sending)
        if destinations.count > 1 {
            Menu {
                ForEach(destinations) { target in
                    Button("\(target.label) · \(target.pane.location.addressText)", systemImage: target.pane.location.symbol) {
                        send(sending, target.pane)
                    }
                }
            } label: { Label("Send", systemImage: "paperplane") }
            .accessibilityIdentifier("send-" + label)
        } else {
            Button {
                if let only = destinations.first { send(sending, only.pane) }
            } label: { Label("Send", systemImage: "paperplane") }
            .accessibilityIdentifier("send-" + label)
        }
    }
    private var framedPane: some View {
        paneStack
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Build 59: the pane is edge-to-edge glass, with no rounded card or gap around it.
        .background(Seaglass.glass(reduceTransparency, over: background.shown))
        .clipped()
        .overlay {
            if dropTargeted {
                Rectangle()
                    .strokeBorder(Seaglass.accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        // A folder's rows fade in once loaded, instead of appearing all at once.
        .animation(motion.quick(reduceMotion), value: pane.busy)
        // Rows dragged from the other pane are sent here, like Send to.
        .dropDestination(for: String.self) { tokens, _ in
            receiveDrop(tokens)
        } isTargeted: { targeted in
            dropTargeted = targeted
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { preparingDelete = nil; deletion = nil }
            guard phase == .active, photoLocation, !pane.busy,
                  pane.message != nil || pane.rows.isEmpty else { return }
            Task { await pane.refresh() }
        }
        // Build 81: here and not around the pages in `body`. SwiftUI switches a page off together with the view it belongs to, so Done, Close and the
        // keyboard of an open page stopped while a deleted file really went.
        .disabled(off)
    }
    var body: some View {
        framedPane
        .fullScreenCover(item: $viewing, onDismiss: {
            if viewerOutcome?.downloaded == true || viewerOutcome?.modified == true { Task { await pane.reload() } }
            viewerOutcome = nil
        }) { request in
            viewer(request)
        }
        .sheet(item: $info) { InfoView($0) }
        .sheet(item: $sharing, onDismiss: {
            for temporary in shareTemporaries {
                Files.releaseWorkspace(temporary)
                CopyCleanup.shared.discard(temporary)
            }
            shareTemporaries.removeAll()
        }) { ActivityView(items: $0.urls).presentationDetents([.medium, .large]) }
        .accentOnEveryPage()
        .modifier(AsksWhichPC(pane: pane))
        .alert("Compress selected items", isPresented: $zipNaming) {
            TextField("ZIP name", text: $zipName)
            Button("Cancel", role: .cancel) { }
            Button("Create ZIP") { compress(selectedRows, zipName) }
                .disabled(zipName.trimmingCharacters(in: .whitespaces).isEmpty)
        } message: { Text("One ZIP with the \(selectedRows.count) selected items is made in this folder.") }
        .questionWords()
        .sheet(item: $renaming) { row in
            ItemRenameSheet(name: row.name) { action(.rename(row, $0)) }
        }
        .accentOnEveryPage()
        .alert("New folder", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) { }
            Button("Save") { action(.createFolder(newName.trimmingCharacters(in: .whitespacesAndNewlines))) }
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("New text file", isPresented: $creatingFile) {
            TextField("File name (e.g. notes.txt or printer.cfg)", text: $newFileName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) { }
            Button("Create") { createFile(newFileName) }
                .disabled(newFileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Adds .txt when no file extension is entered.")
        }
        .questionWords()
        .onChange(of: places.revision) { _, _ in
            if currentPlace != nil { Task { await pane.reload() } }
        }
        .accentOnEveryPage()
        .alert("Extract archive", isPresented: Binding(get: { decrypting != nil }, set: { if !$0 { decrypting = nil } }), presenting: decrypting) { row in
            // No saved passwords, as in `archivePasswordQuestion`.
            SecureField("Password", text: $archivePassword).textContentType(.oneTimeCode)
            Button("Extract") { archive(row, true, archivePassword); archivePassword = "" }
            Button("Cancel", role: .cancel) { archivePassword = "" }
        }
        .archivePasswordQuestion(pane, hasPage: hasPage)
        .questionWords()
        // Each page gets its values by name: a value that is read only inside the page's closure can be the one from before the
        // tap when the page opens for the first time (Build 81: "WebDAV server" opened as "Add a PC").
        .sheet(isPresented: $connecting) { [prefill] in ConnectionView(prefill: prefill) { server in open(.share(server, "/")) } }
        .sheet(isPresented: $connectingSFTP) { [sftpPrefill] in
            SFTPConnectionSheet(prefill: sftpPrefill) { session in
                open(.sftp(session, session.homePath))
            }
        }
        .sheet(isPresented: $connectingWebDAV) { [webdavPrefill, webdavPCMode] in
            WebDAVConnectionSheet(prefill: webdavPrefill, pcMode: webdavPCMode) { session in
                open(.webdav(session, "/"))
            }
        }
        .modifier(HearsMyDevices(pane: label, opens: opens))
    }
    private func toggle(_ id: String) {
        if !pane.marked.insert(id).inserted { pane.marked.remove(id) }
    }

    // MARK: Rows, grid cells, swipe actions, drag and drop

    private var grid: Bool { layouts.isGrid(label) }
    private var gridColumns: Int { layouts.columns(label) }
    // The tile follows the number per row: 3 per row keeps the old size.
    private var gridSide: CGFloat { Thumbnail.gridTile(columns: gridColumns) }
    private func setGridColumns(_ count: Int) { layouts.setColumns(count, for: label) }
    private struct GridChunk: Identifiable {
        let id: String
        let rows: [Entry]
    }
    private var gridChunks: [GridChunk] {
        let rows = pane.listed
        let columns = gridColumns
        return stride(from: 0, to: rows.count, by: columns).map { start in
            let part = Array(rows[start..<min(start + columns, rows.count)])
            return GridChunk(id: part[0].id, rows: part)
        }
    }
    /// A page of this pane is open: something else than an archive that is still being read.
    private var hasPage: Bool {
        viewing != nil || info != nil || sharing != nil || connecting || connectingSFTP || connectingWebDAV
    }
    private func isWaiting(_ row: Entry) -> Bool { downloading == row.id || pane.waitingRow == row.id }
    private func marked(_ row: Entry) -> Bool { pane.selecting && pane.marked.contains(row.id) }
    private func tap(_ row: Entry) {
        if pane.selecting && selectable(row) { toggle(row.id) } else { activate(row) }
    }
    @ViewBuilder private func thumbnail(_ row: Entry, side: CGFloat) -> some View {
        if row.isPhoto { PhotoThumbnail(id: row.id, name: row.name, side: side) }
        else { FileThumbnail(row: row, url: row.isFolder ? nil : base(row).fileURL(for: row), remote: remoteThumbnail(row), fetched: FetchedThumbnailSource.of(row, in: base(row)), side: side) }
    }
    // The viewer zooms out of this thumbnail and back into it.
    private func zoomThumbnail(_ row: Entry, side: CGFloat) -> some View {
        thumbnail(row, side: side)
            .matchedTransitionSource(id: row.id, in: viewerZoom) { $0.clipShape(Thumbnail.shape(side)) }
    }
    // Build 81: no `.id` here. ForEach gives a row its identity already, and with a second one the list builds every row, not only those in view.
    @ViewBuilder private func rowView(_ row: Entry) -> some View {
        let listing = pane.generation
        #if DEBUG
        let _ = SlideCheck.shared.builtRow()
        #endif
        HStack {
            if pane.selecting && selectable(row) {
                Button { toggle(row.id) } label: {
                    Image(systemName: pane.marked.contains(row.id) ? "checkmark.circle.fill" : "circle")
                        .contentTransition(.symbolEffect(.replace))
                }
                .accessibilityLabel("Select \(row.name)").buttonStyle(.borderless)
                .transition(motion.bar(reduceMotion, edge: .leading))
            }
            Button { tap(row) } label: {
                HStack(spacing: 12) {
                    thumbnail(row, side: Thumbnail.rowSide)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name).foregroundStyle(.primary).lineLimit(2)
                        if let caption = caption(row) { Text(caption).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                    }
                    // The separator lines up with the names, not the thumbnails.
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                    Spacer()
                    if isWaiting(row) { ProgressView() }
                    else if row.inCloud { Image(systemName: "icloud.and.arrow.down").foregroundStyle(.secondary).accessibilityLabel("Not downloaded") }
                    if row.isFolder { Image(systemName: "chevron.right").font(.caption).foregroundStyle(Seaglass.faint) }
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("item-" + label + "-" + row.name)
        }
        .listRowBackground(Seaglass.accent.opacity(highlightedRowID == row.id ? 0.16 : marked(row) ? 0.10 : 0))
        .onAppear { pane.rowAppeared(row.id, in: listing) }
        .onDisappear { pane.rowDisappeared(row.id, in: listing) }
        .contextMenu { WhenOpened { menu(for: row) } } preview: { WhenOpened { preview(row) } }
        .background { deleteQuestion(at: row.id) }
        .swipeActions(edge: .leading, allowsFullSwipe: false) { swipeSend(row) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { swipeTrailing(row) }
        .onDrag { dragItem(for: row) }
    }
    @ViewBuilder private func cell(_ row: Entry) -> some View {
        let listing = pane.generation
        #if DEBUG
        let _ = SlideCheck.shared.builtRow()
        #endif
        Button { tap(row) } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    zoomThumbnail(row, side: gridSide)
                    if pane.selecting && selectable(row) {
                        Image(systemName: pane.marked.contains(row.id) ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(pane.marked.contains(row.id) ? Seaglass.accent : Color.white)
                            .shadow(color: .black.opacity(0.35), radius: 2)
                            .padding(4)
                            .contentTransition(.symbolEffect(.replace))
                            .accessibilityLabel("Select \(row.name)")
                    }
                }
                Text(row.name)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if isWaiting(row) { ProgressView().controlSize(.small) }
            }
            .frame(maxWidth: .infinity)
            .padding(6)
            .background(Seaglass.accent.opacity(highlightedRowID == row.id ? 0.16 : marked(row) ? 0.14 : 0),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("item-" + label + "-" + row.name)
        .onAppear { pane.rowAppeared(row.id, in: listing) }
        .onDisappear { pane.rowDisappeared(row.id, in: listing) }
        .contextMenu { WhenOpened { menu(for: row) } } preview: { WhenOpened { preview(row) } }
        .background { deleteQuestion(at: row.id) }
        .onDrag { dragItem(for: row) }
    }
    // The long-press preview: a large thumbnail with the name and details. Build 79 (NX079-07): with several items
    // selected it stands for all of them, so it shows how many there are and nothing of the one under the finger.
    @ViewBuilder private func preview(_ row: Entry) -> some View {
        let plan = pane.selectionMenuPlan(for: row, hasPlaceRoot: currentPlace.map { places.hasRoot($0) })
        if plan.isGroupSelection, plan.count > 1 {
            VStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 72, weight: .light))
                    .foregroundStyle(Seaglass.accent)
                    .frame(height: 110)
                Text("\(plan.count) items selected").font(.headline)
            }
            .padding(20)
            .frame(width: 280)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(plan.count) items selected")
        } else {
            VStack(spacing: 12) {
                thumbnail(row, side: 220)
                VStack(spacing: 2) {
                    Text(row.name).font(.headline).lineLimit(2).multilineTextAlignment(.center)
                    if let caption = caption(row) { Text(caption).font(.caption).foregroundStyle(.secondary) }
                }
            }
            .padding(20)
            .frame(width: 280)
        }
    }
    // Swipe right: send to the other pane. Swipe left: delete (asked first, then undoable) and Info.
    @ViewBuilder private func swipeSend(_ row: Entry) -> some View {
        let destinations = sendTargets(for: row)
        if let target = destinations.first(where: { $0.pane === other }) ?? destinations.first {
            Button { send([row], target.pane) } label: { Label("Send", systemImage: "paperplane") }
                .tint(Seaglass.accent)
        }
    }
    @ViewBuilder private func swipeTrailing(_ row: Entry) -> some View {
        if home(row) == nil && !pane.location.isFileSelection && !archiveLocation && selectable(row) && (row.placeRole ?? .rootItem) == .rootItem {
            Button { requestDelete(pane.deleteTargets(forContextRow: row), at: row) } label: { Label("Delete", systemImage: "trash") }
                .tint(.red)
        }
        if row.placeRole != .unavailable {
            Button { info = MediaInfo.request(for: row, in: base(row)) } label: { Label("Info", systemImage: "info.circle") }
                .tint(.gray)
        }
    }
    // Dragging a ticked row takes all ticked rows; otherwise just that row.
    private func dragItem(for row: Entry) -> NSItemProvider {
        let rows = marked(row) ? selectedRows : [row]
        let token = PaneDrag.begin(PaneDrag.Payload(items: rows, source: pane, folder: sourceFolder(row), origin: base(row)))
        return NSItemProvider(object: token as NSString)
    }
    private func receiveDrop(_ tokens: [String]) -> Bool {
        guard let token = tokens.first, let drag = PaneDrag.payload(for: token), drag.source !== pane,
              !drag.items.isEmpty, drag.isStillThere, pane.message == nil, !pane.busy,
              SendRule.allows(pane.location, sourceFolder: drag.folder, origin: drag.origin) else { return false }
        receive(drag.items, drag.source)
        return true
    }
    // Opens a recently viewed file: its folder in this pane, then the file in the viewer.
    private func openRecent(_ item: RecentFile) {
        Task {
            await pane.openFavorite(item.folder) {
                if let row = pane.shown.first(where: { $0.name == item.name && !$0.isFolder }) { activate(row) }
                else { pane.info = "“\(item.name)” is no longer in \(item.folder.title)." }
            }
        }
    }
    // The long-press menu of a row or grid cell.
    @ViewBuilder private func menu(for row: Entry) -> some View {
        let plan = pane.selectionMenuPlan(for: row, hasPlaceRoot: currentPlace.map { places.hasRoot($0) })
        if plan.isGroupSelection {
            let destinations = sendTargets(forRows: plan.sendItems)
            if destinations.count == 1, let only = destinations.first {
                Button(plan.sendTitle + " " + only.pane.location.addressText, systemImage: "paperplane") {
                    send(plan.sendItems, only.pane)
                }
                .disabled(!plan.canCopy)
            } else if destinations.count > 1 {
                Menu(plan.sendTitle, systemImage: "paperplane") {
                    ForEach(destinations) { target in
                        Button("\(target.label) · \(target.pane.location.addressText)", systemImage: target.pane.location.symbol) {
                            send(plan.sendItems, target.pane)
                        }
                    }
                }
                .disabled(!plan.canCopy)
            }
            if !plan.canCut && plan.canCopy { Text("Deselect copy-only items to cut.") }
            if destinations.isEmpty && !targets.isEmpty { Text("No available pane can receive the whole selection.") }
            Button(plan.copyTitle, systemImage: "doc.on.doc") { copy(false) }
                .disabled(!plan.canCopy)
            Button(plan.cutTitle, systemImage: "scissors") { copy(true) }
                .disabled(!plan.canCut)
            Button(plan.compressTitle, systemImage: "archivebox") { beginCompressSelected() }
                .disabled(!plan.canCompress)
            Button(plan.shareTitle, systemImage: "square.and.arrow.up") { share(plan.items) }
                .disabled(!plan.canShare || downloading != nil)
            Button(plan.deleteTitle, systemImage: "trash", role: .destructive) {
                requestDelete(plan.deleteTargets, at: row)
            }
            .disabled(!plan.canDelete)
        } else {
            let sending = plan.sendItems
            let destinations = sendTargets(forRows: sending)
            let sendTitle = plan.sendTitle
            if destinations.count == 1, let only = destinations.first {
                Button(sendTitle + " " + only.pane.location.addressText, systemImage: "paperplane") { send(sending, only.pane) }
            } else if destinations.count > 1 {
                Menu(sendTitle, systemImage: "paperplane") {
                    ForEach(destinations) { target in
                        Button("\(target.label) · \(target.pane.location.addressText)", systemImage: target.pane.location.symbol) {
                            send(sending, target.pane)
                        }
                    }
                }
            }
            if plan.canShare {
                Button("Share", systemImage: "square.and.arrow.up") { share(row) }
            }
            if plan.showsIndividualInfo {
                Button("Info", systemImage: "info.circle") { info = MediaInfo.request(for: row, in: base(row)) }
            }
            if canEditText(row) {
                Button("Edit text", systemImage: "square.and.pencil") { editText(row, base(row)) }
            }
            if let folder = home(row) {
                Button("Show in folder", systemImage: "folder") { open(folder) }
            } else if let place = currentPlace, let role = row.placeRole, role != .rootItem {
                if role == .savedFolder || role == .unavailable {
                    Button("Rename in list", systemImage: "pencil") {
                        if let request = places.aliasRequest(for: row, in: place) { renameAlias(request) }
                    }
                    Button("Remove from list", systemImage: "minus.circle", role: .destructive) {
                        places.remove(row, from: place)
                    }
                }
            } else if plan.showsIndividualRename {
                Button("Rename", systemImage: "pencil") {
                    renaming = row
                }
            }
            if plan.canDelete {
                Button("Delete…", systemImage: "trash", role: .destructive) {
                    requestDelete(pane.deleteTargets(forContextRow: row), at: row)
                }
            }
            if writesNext(to: row) {
                if !row.isFolder && !row.inCloud && SCADDocument.handles(row.name) {
                    Menu("Export 3D model", systemImage: "cube.transparent") {
                        ForEach(SCADExportFormat.allCases) { format in
                            Button(format.menuTitle) { exportSCAD(row, format) }
                        }
                    }
                }
                if !row.isFolder && (ArchiveTools.isBrowsable(row.name) || row.name.lowercased().hasSuffix(".7z")) {
                    Button("Extract here", systemImage: "folder.badge.plus") { archive(row, true, "") }
                }
                if !row.isFolder && ["7z", "zip"].contains((row.name as NSString).pathExtension.lowercased()) {
                    Button("Extract with password…") { archivePassword = ""; decrypting = row }
                }
                Button("Create ZIP", systemImage: "archivebox") { archive(row, false, "") }
            }
        }
    }
    // Kept out of `body`, which is near the type checker's limit.
    private func viewer(_ request: ViewerRequest) -> ViewerView {
        ViewerView(request: request, other: other, transfers: transfers, zoom: viewerZoom)
    }
    // The viewer zooms out of the tapped thumbnail (see ViewerZoom), so the cover's slide-up is replaced.
    private func present(_ request: ViewerRequest) {
        viewing = request
    }
    private func activate(_ row: Entry) {
        // Its archive is being read, or its password is being tried.
        guard pane.waitingRow != row.id else { return }
        pane.dropOpening()
        if let folder = home(row) {
            if row.isFolder { open(folder.subdirectory(row.name)) }
            else if !folder.isArchive && ArchiveTools.isBrowsable(row.name), let url = folder.fileURL(for: row) { pane.openArchive(row, at: url, from: folder) }
            else { view(row) }
            return
        }
        if row.isFolder {
            if let place = currentPlace {
                if let next = places.location(for: row, in: place) { open(next, fromRowID: row.id) }
            } else if photosTop {
                if let folder = PhotoFolder(entry: row) { open(.photos(folder), fromRowID: row.id) }
            } else { open(pane.location.subdirectory(row.name), fromRowID: row.id) }
        } else if !photoLocation && !archiveLocation && ArchiveTools.isBrowsable(row.name), let url = pane.location.fileURL(for: row) {
            pane.openArchive(row, at: url)
        } else if photoLocation || archiveLocation || isShare || isSFTP || isWebDAV || pane.location.fileURL(for: row) != nil {
            recents.note(row.name, in: pane)
            view(row)
        } else {
            // Files that can't be previewed here are selected instead.
            pane.selecting = true
            toggle(row.id)
        }
    }
    private func view(_ row: Entry) {
        pane.view(row) { files in
            let outcome = ViewerOutcome()
            viewerOutcome = outcome
            present(ViewerRequest(items: files.items, start: files.start, source: files.source, outcome: outcome))
        }
    }

    @ViewBuilder private func placeHeader(_ place: Place) -> some View {
        if !places.hasRoot(place) {
            Button("Open the top of \(place.title)", systemImage: place.symbol) { choose(.placeRoot(place)) }
                .accessibilityIdentifier("place-root-" + label)
        }
        Button("Add app folders", systemImage: "folder.badge.plus") { choose(.placeFolders(place)) }
            .accessibilityIdentifier("place-add-" + label)
        if !places.hasFolders(place) {
            Text("Each app’s folder is kept separate by iOS. Add the ones you want once; you can pick several together.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    // Shares the file(s) directly when on disk, or temporary copies for Photos, archive, SFTP, WebDAV and Windows share items.
    private func share(_ row: Entry) { share([row]) }
    private func share(_ rows: [Entry]) {
        guard !rows.isEmpty, downloading == nil else { return }
        pane.take(rows, opensPage: true) { shareNow($0) }
    }
    private func shareNow(_ taken: Shelf) {
        let rows = taken.items
        guard !rows.isEmpty, downloading == nil else { return }
        downloading = rows[0].id
        NXDiagnostics.asOne { Task {
            defer { downloading = nil }
            var urls: [URL] = []
            var temporaries: [URL] = []
            do {
                for item in rows {
                    downloading = item.id
                    let (url, temporary) = try await Transfer.localFile(item, from: taken.homes[item.id] ?? taken.from)
                    if let temporary {
                        Files.protectWorkspace(temporary)
                        temporaries.append(temporary)
                    }
                    urls.append(url)
                }
                for previous in shareTemporaries {
                    Files.releaseWorkspace(previous)
                    CopyCleanup.shared.discard(previous)
                }
                shareTemporaries = temporaries
                sharing = SharedSelection(urls: urls)
            } catch {
                for temporary in temporaries {
                    Files.releaseWorkspace(temporary)
                    CopyCleanup.shared.discard(temporary)
                }
                let subject = rows.count == 1 ? rows[0].name : "\(rows.count) items"
                pane.info = "Couldn’t share \(subject). \(NXProblem.text(error, doing: .share, at: .of(taken.from)))"
            }
        } }
    }
}

// One opt-in capture after dismissing Testing. Never record row IDs, names or paths.
struct ScrollWindow {
    var frames = 0
    var delayed = 0
    var worstMS = 0
    var thumbnails = 0
    mutating func add(gap: Double, interval: Double) {
        guard gap > 0, interval > 0 else { return }
        frames += 1
        if gap > 1.5 * interval { delayed += 1 }
        worstMS = max(worstMS, Int(min(60, gap) * 1000))
    }
}

@MainActor
final class ScrollSample: NSObject {
    static let shared = ScrollSample()
    var armed = false
    private var link: CADisplayLink?
    private weak var pane: Pane?
    private weak var transfers: TransferCenter?
    private var window = ScrollWindow()
    private var previous = 0.0, next = 0.0, end = 0.0
    private var operation = ""
    private(set) var summary = ""
    private var delayed = 0, frames = 0, worst = 0

    func thumbnail() {
        if link != nil { window.thumbnails += 1 }
    }

    func begin(_ pane: Pane, transfers: TransferCenter) {
        guard armed else { return }
        stop()
        armed = false
        self.pane = pane
        self.transfers = transfers
        previous = 0
        next = CACurrentMediaTime() + 1
        end = next + 29
        summary = ""
        frames = 0; delayed = 0; worst = 0
        operation = NXDiagnostics.newID()
        let display = CADisplayLink(target: self, selector: #selector(tick(_:)))
        display.add(to: .main, forMode: .common)
        link = display
    }

    func stop() {
        guard let link else { return }
        link.invalidate()
        self.link = nil
        summary = "\(delayed) delayed frames of \(frames), longest interval \(worst) ms."
        window = ScrollWindow()
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let pane else { stop(); return }
        let now = link.timestamp
        if previous != 0 { window.add(gap: now - previous, interval: link.targetTimestamp - now) }
        previous = now
        guard now >= next || now >= end else { return }
        let type: Int
        switch pane.location {
        case .photos: type = 1
        case .webdav: type = 2
        case .share: type = 3
        case .sftp: type = 4
        case .archive: type = 5
        default: type = 0
        }
        let active = transfers?.running == true || USBBridgeService.shared.pcCopying
        NXDiagnostics.shared.event("scroll_window", id: operation, bytes: Int64(window.frames), total: Int64(pane.listed.count),
                                   item: window.delayed, code: type + (active ? 10 : 0), elapsed: Double(window.worstMS) / 1000)
        NXDiagnostics.shared.event("scroll_thumbnails", id: operation, item: window.thumbnails)
        frames += window.frames; delayed += window.delayed; worst = max(worst, window.worstMS)
        window = ScrollWindow()
        next = now + 1
        if now >= end { stop() }
    }
}

#if DEBUG
extension ExplorerView {
    /// For the pictures of every screen: what `DebugScreens` was asked for, in this screen's own bars and pages. And for the
    /// tests of the slide: this screen's panes.
    private func showDebugScreen() {
        SlideCheck.shared.screen = SlideCheck.Screen(
            panes: { [(label: "A", pane: first), (label: "B", pane: second)] },
            show: { tabMode = $0.tabs; activeTab = $0.active })
        guard DebugScreens.on else { return }
        let bridge = usbBridge
        if let kind = DebugScreens.value("connected") {
            // Once more after the app has looked for its trusted PC, which could change these values.
            Task {
                bridge.showForScreens(kind)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                bridge.showForScreens(kind)
                if kind == "failed" { WaySwitch.shared.showForScreens(.init(pc: DebugScreens.fingerprint, link: .wifi, otherStays: true)) }
            }
        }
        if DebugScreens.has("text") {
            TextsFromPCs.shared.receive("1", text: "https://example.com/workshop/shelf-drawing-3 and the width of the long bracket: 184 mm", from: DebugScreens.fingerprint)
        }
        if DebugScreens.has("pc-transfer") { bridge.showTransferForScreens() }
        if DebugScreens.has("transfer") { transfers.showForScreens() }
        if DebugScreens.has("work") {
            bgOps.start(title: "Find duplicates and empty folders in “Long names”", doing: .duplicates,
                        status: { BackgroundOpStatus(line: "Comparing contents · 1,204 of 3,870 files · 6.4 GB read", fraction: 0.31) },
                        work: { try await DebugScreens.hold() })
        }
        if DebugScreens.has("undo") {
            undoOffer = UndoOffer(text: "Deleting “\(DebugScreens.longName)”", symbol: "trash", undo: {})
        }
        if DebugScreens.has("message") {
            transferStatus = "Copied 12 to Drawings and models of the workshop · 48.2 MB/s avg · skipped 2"
        }
        if DebugScreens.has("notice") {
            notice = "Copied, but could not verify every source item. The original was kept. Verify both locations.\n“\(DebugScreens.longName)” already exists. Choose a different folder."
        }
        if DebugScreens.has("testing-notice") {
            logs.notice = "The PC is copying to or from this iPhone. Wait until it has finished, or cancel it first."
        }
        if DebugScreens.has("report") { NXReportSender.shared.notice = NXReportSender.words(new: .said(.nameTaken), on: nil) }
        if let request = DebugScreens.value("sheet") {
            Task {
                try? await Task.sleep(nanoseconds: 700_000_000)
                showDebugSheet(request)
            }
        }
        // A real connection to the Companion that runs on the same Mac.
        let environment = ProcessInfo.processInfo.environment
        if DebugScreens.has("companion"), let url = environment["NX_SCREEN_PC"], let token = environment["NX_SCREEN_TOKEN"] {
            let pane = second
            Task {
                if let session = try? await WebDAVSession.connect(url: url, link: .wifi, auth: .token(token)) {
                    await pane.open(.webdav(session, "/"))
                }
            }
        }
    }

    private func showDebugSheet(_ request: String) {
        let files = Location.documents
        switch request {
        case "alias":
            folderAliasSession = FolderAliasSession(requests: [
                FolderAliasRequest(id: "screen", place: .onMyIPhone, name: "Documents", original: "Documents", suggested: true),
                FolderAliasRequest(id: "screen-2", place: .iCloudDrive, name: "Workshop", original: "Workshop", suggested: false),
            ])
        case "receive-one":
            receiving = Receiving(urls: [files.appendingPathComponent("Long names").appendingPathComponent(DebugScreens.longName)])
        case "receive-many":
            let folder = files.appendingPathComponent("Long names")
            let names = ((try? Files.fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted().prefix(6)
            receiving = Receiving(urls: names.map { folder.appendingPathComponent($0) })
        case "edit-fails", "edit-changed":
            // The file on this iPhone is a copy; saving it to its server is what fails.
            let name = "Notes about the workshop shelf and its brackets.txt"
            guard let copy = try? Files.workspace().appendingPathComponent(name) else { return }
            try? Data("One line of text.\n".utf8).write(to: copy)
            if request == "edit-changed" {
                editingFile = TextEditorRequest(url: copy, keep: nil, displayName: name, remoteSave: { _ in
                    throw RemoteFileChanged(name: name, reason: .unknown)
                }, remoteSaveCopy: { _ in name }, onSaved: {})
            } else {
                editingFile = TextEditorRequest(url: copy, keep: nil, displayName: name, remoteSave: { _ in
                    throw ExplorerError("The connection to the server was lost while the file was sent. The file on the server wasn’t changed, and your edits are still here.", why: .connectionLost)
                }, onSaved: {})
            }
        default:
            break
        }
    }
}
#endif
