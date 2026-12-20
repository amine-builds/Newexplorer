import Foundation
import XCTest
@testable import Newexplorer

final class SelectionMenuTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        suites.removeAll()
        super.tearDown()
    }

    @MainActor private func makePane(label: String = "SelectionMenu-" + UUID().uuidString) -> Pane {
        let suite = "nx.selectionMenu." + UUID().uuidString
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        return Pane(label: label, sortStore: SortStore(defaults: defaults))
    }

    private func file(_ name: String, bytes: Int64 = 12, isPhoto: Bool = false, role: PlaceRole? = nil) -> Entry {
        Entry(id: name, name: name, isFolder: false, bytes: bytes, date: nil, isPhoto: isPhoto, placeRole: role)
    }

    private func folder(_ name: String, role: PlaceRole? = nil) -> Entry {
        Entry(id: name, name: name, isFolder: true, bytes: nil, date: nil, placeRole: role)
    }

    @MainActor func testSelectedRowPresentsGroupActionsWithCountsAndOmitsIndividualRenameAndInfo() {
        let root = Files.fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let label = "SelectionMenu-" + UUID().uuidString
        let pane = makePane(label: label)
        defer { UserDefaults.standard.removeObject(forKey: "savedFolder." + label + ".spot") }
        pane.location = .local(root)
        let a = file("a.txt")
        let b = file("b.txt")
        let c = file("c.txt")
        pane.rows = [a, b, c]
        pane.setSelecting(true)
        pane.marked = ["a.txt", "b.txt"]

        let plan = pane.selectionMenuPlan(for: a)
        XCTAssertTrue(plan.isGroupSelection)
        XCTAssertEqual(plan.count, 2)
        XCTAssertEqual(plan.items.map(\.id), ["a.txt", "b.txt"])
        XCTAssertEqual(plan.sendItems.map(\.id), ["a.txt", "b.txt"])
        XCTAssertEqual(plan.sendTitle, "Send 2 to")
        XCTAssertEqual(plan.copyTitle, "Copy 2")
        XCTAssertEqual(plan.cutTitle, "Cut 2")
        XCTAssertEqual(plan.compressTitle, "Compress 2…")
        XCTAssertEqual(plan.shareTitle, "Share 2")
        XCTAssertEqual(plan.deleteTitle, "Delete 2…")
        XCTAssertEqual(plan.defaultArchiveName, "Archive.zip")
        XCTAssertTrue(plan.canCopy)
        XCTAssertTrue(plan.canCut)
        XCTAssertTrue(plan.canCompress)
        XCTAssertTrue(plan.canShare)
        XCTAssertTrue(plan.canDelete)
        XCTAssertEqual(plan.deleteTargets.map(\.id), ["a.txt", "b.txt"])
        XCTAssertFalse(plan.showsIndividualInfo)
        XCTAssertFalse(plan.showsIndividualRename)

        // Single selected item in active selection mode still presents explicit count 1 and default "<name>.zip".
        pane.marked = ["b.txt"]
        let singleSelected = pane.selectionMenuPlan(for: b)
        XCTAssertTrue(singleSelected.isGroupSelection)
        XCTAssertEqual(singleSelected.count, 1)
        XCTAssertEqual(singleSelected.sendTitle, "Send 1 to")
        XCTAssertEqual(singleSelected.copyTitle, "Copy 1")
        XCTAssertEqual(singleSelected.cutTitle, "Cut 1")
        XCTAssertEqual(singleSelected.compressTitle, "Compress 1…")
        XCTAssertEqual(singleSelected.shareTitle, "Share 1")
        XCTAssertEqual(singleSelected.deleteTitle, "Delete 1…")
        XCTAssertEqual(singleSelected.defaultArchiveName, "b.txt.zip")
        XCTAssertFalse(singleSelected.showsIndividualInfo)
        XCTAssertFalse(singleSelected.showsIndividualRename)
    }

    @MainActor func testUnselectedRowAndNoSelectionRetainIndividualMenuAndPreserveSelection() {
        let root = Files.fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let pane = makePane()
        pane.location = .local(root)
        let a = file("a.txt")
        let b = file("b.txt")
        let c = file("c.txt")
        pane.rows = [a, b, c]
        pane.setSelecting(true)
        pane.marked = ["a.txt", "b.txt"]

        // Long-pressing unselected `c.txt` uses individual actions and leaves `a.txt` and `b.txt` marked.
        let unselected = pane.selectionMenuPlan(for: c)
        XCTAssertFalse(unselected.isGroupSelection)
        XCTAssertEqual(unselected.items.map(\.id), ["c.txt"])
        XCTAssertEqual(unselected.sendTitle, "Send to")
        XCTAssertTrue(unselected.showsIndividualInfo)
        XCTAssertTrue(unselected.showsIndividualRename)
        XCTAssertEqual(unselected.deleteTargets.map(\.id), ["c.txt"])
        XCTAssertTrue(pane.selecting)
        XCTAssertEqual(pane.marked, ["a.txt", "b.txt"])

        // Selection mode on with zero marked items keeps individual single-item menu.
        pane.marked.removeAll()
        let emptySelection = pane.selectionMenuPlan(for: a)
        XCTAssertFalse(emptySelection.isGroupSelection)
        XCTAssertTrue(emptySelection.showsIndividualInfo)
        XCTAssertTrue(emptySelection.showsIndividualRename)
        XCTAssertEqual(emptySelection.deleteTargets.map(\.id), ["a.txt"])

        // Selection mode off keeps individual single-item menu even if `marked` held stale IDs.
        pane.selecting = false
        pane.marked = ["a.txt", "b.txt"]
        let modeOff = pane.selectionMenuPlan(for: a)
        XCTAssertFalse(modeOff.isGroupSelection)
        XCTAssertTrue(modeOff.showsIndividualInfo)
        XCTAssertTrue(modeOff.showsIndividualRename)
        XCTAssertEqual(modeOff.deleteTargets.map(\.id), ["a.txt"])
    }

    @MainActor func testSingleRowSwipeDeleteRemainsSingleRowEvenWhenRowIsSelected() {
        let pane = makePane()
        let a = file("a.txt")
        let b = file("b.txt")
        let c = file("c.txt")
        pane.rows = [a, b, c]
        pane.setSelecting(true)
        pane.marked = ["a.txt", "b.txt"]

        // Swipe delete uses deleteTargets(forContextRow: row) and must remain single-row even on a selected item.
        XCTAssertEqual(pane.deleteTargets(forContextRow: a).map(\.id), ["a.txt"])
        XCTAssertEqual(pane.deleteTargets(forContextRow: c).map(\.id), ["c.txt"])
        XCTAssertEqual(pane.deleteTargets(forContextRow: nil).map(\.id), ["a.txt", "b.txt"])
        XCTAssertEqual(pane.marked, ["a.txt", "b.txt"])
    }

    @MainActor func testHiddenSearchFilteredAndPendingRemovalRowsAreExcludedFromCountsTargetsAndShelf() {
        let root = Files.fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let pane = makePane()
        pane.location = .local(root)
        let alphaOne = file("alpha1.txt")
        let alphaTwo = file("alpha2.txt")
        let beta = file("beta.txt")
        let hidden = file(".secret.txt")
        pane.showHidden = true
        pane.rows = [alphaTwo, alphaOne, beta, hidden]
        pane.setSelecting(true)
        pane.marked = ["alpha1.txt", "alpha2.txt", "beta.txt", ".secret.txt"]

        // Hiding dotfiles excludes `.secret.txt`.
        pane.showHidden = false
        // Re-inserting `.secret.txt` programmatically verifies hidden rows still cannot leak into group actions.
        pane.marked.insert(".secret.txt")
        pane.query = "alpha"

        let filteredPlan = pane.selectionMenuPlan(for: alphaOne)
        XCTAssertTrue(filteredPlan.isGroupSelection)
        XCTAssertEqual(filteredPlan.count, 2)
        XCTAssertEqual(filteredPlan.items.map(\.id), ["alpha1.txt", "alpha2.txt"])
        XCTAssertEqual(filteredPlan.copyTitle, "Copy 2")
        XCTAssertEqual(filteredPlan.deleteTitle, "Delete 2…")
        XCTAssertEqual(filteredPlan.deleteTargets.map(\.id), ["alpha1.txt", "alpha2.txt"])

        let copyShelf = pane.makeShelf(move: false)
        XCTAssertFalse(copyShelf.move)
        XCTAssertEqual(copyShelf.items.map(\.id), ["alpha1.txt", "alpha2.txt"])

        let cutShelf = pane.makeShelf(move: true)
        XCTAssertTrue(cutShelf.move)
        XCTAssertEqual(cutShelf.items.map(\.id), ["alpha1.txt", "alpha2.txt"])

        // Staged undoable delete removes pending IDs from visible selection counts immediately.
        pane.hidePending(["alpha2.txt"], at: pane.location)
        let afterPending = pane.selectionMenuPlan(for: alphaOne)
        XCTAssertEqual(afterPending.count, 1)
        XCTAssertEqual(afterPending.items.map(\.id), ["alpha1.txt"])
        XCTAssertEqual(afterPending.deleteTitle, "Delete 1…")
    }

    @MainActor func testMenuDismissalAndCancelledConfirmationPreserveSelection() {
        let root = Files.fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let pane = makePane()
        pane.location = .local(root)
        let a = file("a.txt")
        let b = file("b.txt")
        pane.rows = [a, b]
        pane.setSelecting(true)
        pane.marked = ["a.txt", "b.txt"]

        // Evaluating and dismissing the context menu mutates neither `selecting` nor `marked`.
        let plan = pane.selectionMenuPlan(for: a)
        XCTAssertEqual(plan.count, 2)
        XCTAssertTrue(pane.selecting)
        XCTAssertEqual(pane.marked, ["a.txt", "b.txt"])

        // Staging delete confirmation targets and cancelling confirmation preserves the marked set.
        var stagedConfirmationTargets = plan.deleteTargets
        XCTAssertEqual(stagedConfirmationTargets.count, 2)
        stagedConfirmationTargets = []
        XCTAssertTrue(pane.selecting)
        XCTAssertEqual(pane.marked, ["a.txt", "b.txt"])
    }

    @MainActor func testDisabledActionsAcrossFoldersArchivePhotosSelectedFilesDeepSearchPlacesAndShares() throws {
        let root = Files.fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let doc = file("doc.txt")
        let pic = file("pic.jpg")
        let dir = folder("Subfolder")

        // 1. Folder included in selection disables Share while allowing Copy, Cut, Compress and Delete locally.
        let localPane = makePane()
        localPane.location = .local(root)
        localPane.rows = [doc, dir]
        localPane.setSelecting(true)
        localPane.marked = [doc.id, dir.id]
        let mixedLocal = localPane.selectionMenuPlan(for: doc)
        XCTAssertTrue(mixedLocal.canCopy)
        XCTAssertTrue(mixedLocal.canCut)
        XCTAssertTrue(mixedLocal.canCompress)
        XCTAssertFalse(mixedLocal.canShare)
        XCTAssertTrue(mixedLocal.canDelete)

        // 2. Archive location allows Copy and file Share, but disables Cut, Compress and Delete.
        let archivePane = makePane()
        archivePane.location = .archive(ArchiveRef(url: root.appendingPathComponent("pack.zip"), parent: .local(root)), "")
        archivePane.rows = [doc, pic]
        archivePane.setSelecting(true)
        archivePane.marked = [doc.id, pic.id]
        let archivePlan = archivePane.selectionMenuPlan(for: doc)
        XCTAssertTrue(archivePlan.canCopy)
        XCTAssertFalse(archivePlan.canCut)
        XCTAssertFalse(archivePlan.canCompress)
        XCTAssertTrue(archivePlan.canShare)
        XCTAssertFalse(archivePlan.canDelete)
        XCTAssertTrue(archivePlan.deleteTargets.isEmpty)

        // 3. Photos top-level album folders are not selectable; Photos album items allow Copy, Share and Delete, but disable Cut and Compress.
        let photosTopPane = makePane()
        photosTopPane.location = .photos(nil)
        let albumRow = folder(PhotoFolder.pictures.id)
        photosTopPane.rows = [albumRow]
        photosTopPane.setSelecting(true)
        photosTopPane.marked = [albumRow.id]
        let topPlan = photosTopPane.selectionMenuPlan(for: albumRow)
        XCTAssertFalse(photosTopPane.isSelectable(albumRow))
        XCTAssertFalse(topPlan.isGroupSelection)
        XCTAssertFalse(topPlan.canDelete)
        XCTAssertFalse(topPlan.showsIndividualRename)

        let photosAlbumPane = makePane()
        photosAlbumPane.location = .photos(.pictures)
        let p1 = file("IMG_0001.JPG", isPhoto: true)
        let p2 = file("IMG_0002.JPG", isPhoto: true)
        photosAlbumPane.rows = [p1, p2]
        photosAlbumPane.setSelecting(true)
        photosAlbumPane.marked = [p1.id, p2.id]
        let albumPlan = photosAlbumPane.selectionMenuPlan(for: p1)
        XCTAssertTrue(albumPlan.isGroupSelection)
        XCTAssertTrue(albumPlan.canCopy)
        XCTAssertFalse(albumPlan.canCut)
        XCTAssertFalse(albumPlan.canCompress)
        XCTAssertTrue(albumPlan.canShare)
        XCTAssertTrue(albumPlan.canDelete)

        // 4. Selected-files location disables Cut, Compress and Delete while keeping Copy and file Share.
        let grants = [FolderGrant(root.appendingPathComponent("doc.txt")), FolderGrant(root.appendingPathComponent("pic.jpg"))]
        let pickedPane = makePane()
        pickedPane.location = .selectedFiles(grants)
        pickedPane.rows = [doc, pic]
        pickedPane.setSelecting(true)
        pickedPane.marked = [doc.id, pic.id]
        let pickedPlan = pickedPane.selectionMenuPlan(for: doc)
        XCTAssertTrue(pickedPlan.canCopy)
        XCTAssertFalse(pickedPlan.canCut)
        XCTAssertFalse(pickedPlan.canCompress)
        XCTAssertTrue(pickedPlan.canShare)
        XCTAssertFalse(pickedPlan.canDelete)

        // 5. Deep-search results across subfolders allow Copy, Cut (preserving per-item homes) and file Share, while disabling Compress and Delete.
        let searchPane = makePane()
        searchPane.location = .local(root)
        let subOne = root.appendingPathComponent("One")
        let subTwo = root.appendingPathComponent("Two")
        let hitOne = Entry(id: "One/doc.txt", name: "doc.txt", isFolder: false, bytes: 10, date: nil)
        let hitTwo = Entry(id: "Two/pic.jpg", name: "pic.jpg", isFolder: false, bytes: 20, date: nil)
        searchPane.setSearchResults([
            Found(entry: hitOne, home: .local(subOne)),
            Found(entry: hitTwo, home: .local(subTwo)),
        ])
        searchPane.setSelecting(true)
        searchPane.marked = [hitOne.id, hitTwo.id]
        let searchPlan = searchPane.selectionMenuPlan(for: hitOne)
        XCTAssertTrue(searchPlan.isGroupSelection)
        XCTAssertTrue(searchPlan.canCopy)
        XCTAssertTrue(searchPlan.canCut)
        XCTAssertFalse(searchPlan.canCompress)
        XCTAssertTrue(searchPlan.canShare)
        XCTAssertFalse(searchPlan.canDelete)
        let searchShelf = searchPane.makeShelf(move: true)
        XCTAssertEqual(searchShelf.homes.count, 2)
        XCTAssertTrue(searchShelf.homes[hitOne.id]?.sameContainer(as: .local(subOne)) == true)
        XCTAssertTrue(searchShelf.homes[hitTwo.id]?.sameContainer(as: .local(subTwo)) == true)

        // 6. Place location protects saved app-folder grants and disables actions on unavailable bookmarks.
        let placePane = makePane()
        placePane.location = .place(.onMyIPhone)
        let rootFileA = file("notes.txt", role: .rootItem)
        let rootFileB = file("todo.txt", role: .rootItem)
        let savedApp = folder("Pages", role: .savedFolder)
        let brokenApp = folder("MissingApp", role: .unavailable)
        placePane.rows = [rootFileA, rootFileB, savedApp, brokenApp]
        placePane.setSelecting(true)

        placePane.marked = [rootFileA.id, rootFileB.id]
        let placeRootPlan = placePane.selectionMenuPlan(for: rootFileA, hasPlaceRoot: true)
        XCTAssertTrue(placeRootPlan.canCopy)
        XCTAssertTrue(placeRootPlan.canCut)
        XCTAssertTrue(placeRootPlan.canCompress)
        XCTAssertTrue(placeRootPlan.canShare)
        XCTAssertTrue(placeRootPlan.canDelete)

        let placeWithoutRoot = placePane.selectionMenuPlan(for: rootFileA, hasPlaceRoot: false)
        XCTAssertFalse(placeWithoutRoot.canCompress)

        placePane.marked = [rootFileA.id, savedApp.id]
        let mixedPlacePlan = placePane.selectionMenuPlan(for: rootFileA, hasPlaceRoot: true)
        XCTAssertTrue(mixedPlacePlan.canCopy)
        XCTAssertFalse(mixedPlacePlan.canCut)
        XCTAssertFalse(mixedPlacePlan.canCompress)
        XCTAssertFalse(mixedPlacePlan.canShare)
        XCTAssertFalse(mixedPlacePlan.canDelete)

        placePane.marked = [rootFileA.id, brokenApp.id]
        let unavailablePlacePlan = placePane.selectionMenuPlan(for: rootFileA, hasPlaceRoot: true)
        XCTAssertFalse(unavailablePlacePlan.canCopy)
        XCTAssertFalse(unavailablePlacePlan.canCut)
        XCTAssertFalse(unavailablePlacePlan.canCompress)
        XCTAssertFalse(unavailablePlacePlan.canShare)
        XCTAssertFalse(unavailablePlacePlan.canDelete)

        // 7. Remote share allows Copy, Cut, file Share and Delete, while disabling local ZIP Compress.
        let server = try Share(host: "nas", share: "work", user: "amin", password: "pw")
        let remotePane = makePane()
        remotePane.location = .share(server, "/Docs")
        remotePane.rows = [doc, pic]
        remotePane.setSelecting(true)
        remotePane.marked = [doc.id, pic.id]
        let remotePlan = remotePane.selectionMenuPlan(for: doc)
        XCTAssertTrue(remotePlan.canCopy)
        XCTAssertTrue(remotePlan.canCut)
        XCTAssertFalse(remotePlan.canCompress)
        XCTAssertTrue(remotePlan.canShare)
        XCTAssertTrue(remotePlan.canDelete)
    }

    func testNarrowPortraitAndSideBySidePaneFramesRemainIntact() {
        let narrow = CGSize(width: 320, height: 568)
        let top = ExplorerView.paneFrame(index: 0, active: 0, tabMode: false, size: narrow, gap: ExplorerView.paneGap)
        let bottom = ExplorerView.paneFrame(index: 1, active: 0, tabMode: false, size: narrow, gap: ExplorerView.paneGap)
        XCTAssertEqual(top, CGRect(x: 0, y: 0, width: 320, height: 284))
        XCTAssertEqual(bottom, CGRect(x: 0, y: 284, width: 320, height: 284))

        let wide = CGSize(width: 844, height: 390)
        let left = ExplorerView.paneFrame(index: 0, active: 0, tabMode: false, size: wide, gap: ExplorerView.paneGap)
        let right = ExplorerView.paneFrame(index: 1, active: 0, tabMode: false, size: wide, gap: ExplorerView.paneGap)
        XCTAssertEqual(left, CGRect(x: 0, y: 0, width: 422, height: 390))
        XCTAssertEqual(right, CGRect(x: 422, y: 0, width: 422, height: 390))
    }
}

extension SelectionMenuTests {
    @MainActor func testAllRowsGateCutSendAndClipboardPruning() throws {
        let source = makePane(), target = makePane()
        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let a = file("a"), b = folder("b", role: .savedFolder)
        source.location = .local(root)
        target.location = .local(root.appendingPathComponent("out"))
        let mixed = Shelf(from: source.location, items: [a, b], move: true)
        XCTAssertFalse(mixed.canCut)
        XCTAssertFalse(source.canSend([a, folder("missing", role: .unavailable)], to: target))
        XCTAssertTrue(source.canSend([a], to: target))
        XCTAssertEqual(mixed.removing([a], at: target.location)?.id, mixed.id)
        XCTAssertEqual(mixed.removing([a], at: source.location)?.items.map(\.id), ["b"])
    }

    func testExpiredDeleteAndUndoRenameRejectReusedOrOccupiedNames() async throws {
        let folder = try Files.workspace()
        defer { try? Files.fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("new"), old = folder.appendingPathComponent("old")
        try Data([1]).write(to: file)
        let row = try XCTUnwrap(try Directory.localEntries(folder).first)
        let pending = try PendingLocalAction([row], in: folder, undoRename: true)
        try Data([2]).write(to: old)
        do { try await FileActions.perform(.rename(row, "old"), at: .local(folder), pending: pending); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: file), Data([1]))
        try Data([3]).write(to: file, options: .atomic)
        for action in [FileAction.delete([row]), .rename(row, "free")] {
            do { try await FileActions.perform(action, at: .local(folder), pending: pending); XCTFail() } catch {}
            XCTAssertEqual(try Data(contentsOf: file), Data([3]))
            XCTAssertEqual(try Data(contentsOf: old), Data([2]))
        }
    }
}

extension SelectionMenuTests {
    func testRestoreOnlyRetriesTransientReads() {
        XCTAssertTrue(Pane.retryListing(URLError(.networkConnectionLost)))
        XCTAssertFalse(Pane.retryListing(URLError(.userAuthenticationRequired)))
        XCTAssertFalse(Pane.retryListing(ExplorerError("Access denied")))
        var record = PCTrustRecord(fingerprint: "test", name: "PC", pairingID: "one", state: .pending)
        let pending = Pane.restoreRefusal(record)
        record.state = .revoked
        XCTAssertNotEqual(pending, Pane.restoreRefusal(record))
        var disconnected = false
        XCTAssertFalse(Pane.retainRestore(authorized: Pane.sameRestoreGrant(record, record)) { disconnected = true })
        XCTAssertTrue(disconnected)
        XCTAssertTrue(Pane.retainRestore(authorized: true) { XCTFail("Dropped an authorized session") })
        record.state = .trusted
        XCTAssertTrue(Pane.sameRestoreGrant(record, record))
        let other = PCTrustRecord(fingerprint: "different", name: "PC", pairingID: "one", state: .trusted)
        XCTAssertFalse(Pane.sameRestoreGrant(record, other))
        let fresh = PCTrustRecord(fingerprint: "test", name: "PC", pairingID: "new", state: .trusted)
        XCTAssertFalse(Pane.sameRestoreGrant(record, fresh))
        var revoked = record
        revoked.state = .revoked
        XCTAssertFalse(Pane.sameRestoreGrant(record, revoked))
    }
}

extension SelectionMenuTests {
    @MainActor func testDeleteDialogBindsSwipeMenuAndToolbarBeforeReplacementOrNavigation() async throws {
        let root = try Files.workspace(), other = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root); try? Files.fm.removeItem(at: other) }
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        let elsewhere = other.appendingPathComponent("a")
        try Data([8]).write(to: elsewhere)
        try Data([7]).write(to: b)
        let pane = makePane()
        for mode in ["swipe", "menu", "toolbar", "navigation"] {
            try Data([1]).write(to: a)
            pane.location = .local(root)
            pane.rows = try Directory.localEntries(root)
            pane.setSelecting(true)
            pane.marked = ["a", "b"]
            let row = try XCTUnwrap(pane.rows.first { $0.name == "a" })
            let rows = mode == "menu" ? pane.selectionMenuPlan(for: row).deleteTargets :
                pane.deleteTargets(forContextRow: mode == "toolbar" ? nil : row)
            let dialog = try await DeleteSelection(rows, in: pane).prepare(in: pane)
            XCTAssertEqual(dialog.selection.items.count, mode == "menu" || mode == "toolbar" ? 2 : 1)
            if mode == "navigation" {
                pane.location = .local(other)
                pane.rows = try Directory.localEntries(other)
            } else { try Data([2]).write(to: a, options: .atomic) }
            var active: UndoOffer?
            do {
                try await dialog.confirm(in: pane)
                active = dialog.offer(in: [pane]) { _, _, _, _ in XCTFail("Expired refused delete") }
                XCTFail("Accepted changed dialog in \(mode)")
            } catch {}
            UndoOffer.take(&active)?.expire()
            XCTAssertEqual(try Data(contentsOf: a), Data([mode == "navigation" ? 1 : 2]))
            XCTAssertEqual(try Data(contentsOf: b), Data([7]))
            XCTAssertEqual(try Data(contentsOf: elsewhere), Data([8]))
        }
    }

    @MainActor func testConfirmedDeleteExpiryUsesOriginalBatchForTimerBackgroundAndSecondAction() async throws {
        for mode in ["timer", "background", "second", "queued", "nested"] {
            let root = try Files.workspace()
            defer { try? Files.fm.removeItem(at: root) }
            let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
            let nested = root.appendingPathComponent("tree/sub"), leaf = nested.appendingPathComponent("leaf")
            try Data([1]).write(to: a)
            try Data([2]).write(to: b)
            try Files.fm.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data([3]).write(to: leaf)
            let pane = makePane()
            pane.location = .local(root)
            pane.rows = try Directory.localEntries(root).sorted { $0.name < $1.name }
            let dialog = try await DeleteSelection(pane.rows, in: pane).prepare(in: pane)
            try await dialog.confirm(in: pane)
            var submitted: (FileAction, Location, PendingLocalAction?, @MainActor () -> Void)?
            var active: UndoOffer? = dialog.offer(in: [pane]) { submitted = ($0, $1, $2, $3) }
            let first = try XCTUnwrap(active?.id)
            if mode == "nested" {
                let date = try leaf.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                try Data([4]).write(to: leaf)
                try Files.fm.setAttributes([.modificationDate: try XCTUnwrap(date)], ofItemAtPath: leaf.path)
            } else if mode == "background" || mode == "second" { try Data([5]).write(to: b, options: .atomic) }
            UndoOffer.take(&active, matching: mode == "timer" ? first : nil)?.expire()
            if mode == "second" {
                active = UndoOffer(text: "New", undo: {})
                XCTAssertNil(UndoOffer.take(&active, matching: first))
                XCTAssertNotNil(active)
            }
            if mode == "queued" { try Data([5]).write(to: b, options: .atomic) }
            let (action, location, pending, restore) = try XCTUnwrap(submitted)
            defer { restore() }
            do {
                try await FileActions.perform(action, at: location, pending: pending)
                XCTAssertEqual(mode, "timer")
            } catch { XCTAssertNotEqual(mode, "timer") }
            if mode == "timer" {
                XCTAssertTrue(try Files.fm.contentsOfDirectory(atPath: root.path).isEmpty)
            } else {
                XCTAssertEqual(try Data(contentsOf: a), Data([1]))
                XCTAssertEqual(try Data(contentsOf: b), Data([mode == "nested" ? 2 : 5]))
                XCTAssertEqual(try Data(contentsOf: leaf), Data([mode == "nested" ? 4 : 3]))
            }
        }
    }

    @MainActor func testRemoteDeleteNeverQueuesOrAcceptsChangedListing() throws {
        XCTAssertThrowsError(try DeleteConfirmation.requireIdle(busy: true, waiting: 0))
        XCTAssertThrowsError(try DeleteConfirmation.requireIdle(busy: false, waiting: 1))
        XCTAssertNoThrow(try DeleteConfirmation.requireIdle(busy: false, waiting: 0))
        let unknown = folder("unknown")
        XCTAssertThrowsError(try FileActions.checkRemoteDelete([unknown], against: [unknown]))
        let row = file("same")
        XCTAssertThrowsError(try FileActions.checkRemoteDelete([row], against: [file("same", bytes: 42)]))
        XCTAssertThrowsError(try FileActions.checkRemoteDelete([row], against: [row, row]))
        XCTAssertNoThrow(try FileActions.checkRemoteDelete([row], against: [row]))
    }
}

extension SelectionMenuTests {
    func testCoordinatedUndoRenameRefusesDanglingLinkAndSeparateHardLink() async throws {
        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Renamed")
        let target = root.appendingPathComponent("e\u{301}")
        try Data([7]).write(to: source)
        let row = try XCTUnwrap(try Directory.localEntries(root).first)
        let original = try await FileActions.renameSnapshot(row, in: root)
        let undo = try await FileActions.renameSnapshot(row, in: root, undo: true)
        XCTAssertEqual(original.revisions, undo.revisions)
        try Files.fm.createSymbolicLink(atPath: target.path, withDestinationPath: "missing")
        XCTAssertThrowsError(try FileActions.renameAlias(from: source, to: target))
        do {
            try await FileActions.perform(.rename(row, target.lastPathComponent), at: .local(root), pending: undo)
            XCTFail("Replaced a dangling link")
        } catch {}
        XCTAssertEqual(try Files.fm.destinationOfSymbolicLink(atPath: target.path), "missing")
        XCTAssertEqual(try Data(contentsOf: source), Data([7]))
        try Files.fm.removeItem(at: target)
        try Files.fm.linkItem(at: source, to: target)
        XCTAssertThrowsError(try FileActions.renameAlias(from: source, to: target))
    }
}
