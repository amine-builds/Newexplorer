import XCTest

/// Build 81: every row acts on its own file, both panes take taps after a fast double tap, a list stands where it
/// belongs, and the open folder's name can be read in the address bar, with real touches.
final class SlideRowTests: XCTestCase {
    /// Scripts/prepare_picker_test.sh puts alpha, bravo, charlie, delta and echo there.
    private let fixture = ".nx-slide-fixture"
    /// And here 40 folders, folder-00 to folder-39. In folder-33 are 60 files, in-00.txt to in-59.txt.
    private let longFixture = ".nx-list-fixture"

    /// The long-press menu and the swipe buttons of a row act on that row's file after sorting, searching and deleting.
    func testRowsActOnTheirOwnFileAfterSortingSearchingAndDeleting() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FILES_FIXTURE"] == "1", "Requires the simulator fixture files")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        useTabs(true, in: app)
        step("Open the fixture")
        openFixture(fixture, shows: "echo.txt", in: app)
        XCTAssertLessThan(row("alpha.txt", in: app).frame.minY, row("echo.txt", in: app).frame.minY)

        step("Sort Z to A")
        sortByName(in: app)
        XCTAssertTrue(waitUntil { self.row("echo.txt", in: app).frame.minY < self.row("alpha.txt", in: app).frame.minY }, app.debugDescription)
        menuInfoIsAbout("delta.txt", in: app)
        swipeInfoIsAbout("bravo.txt", in: app)

        step("Search")
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Search this location")).allElementsBoundByIndex.first { $0.isHittable }
        let search = try XCTUnwrap(field, app.debugDescription)
        search.tap()
        let intro = app.otherElements["UIContinuousPathIntroductionView"].buttons["Continue"]
        if intro.waitForExistence(timeout: 1) { intro.tap() }
        search.typeText("l\n")
        XCTAssertTrue(waitUntil { !self.row("bravo.txt", in: app).exists && self.row("charlie.txt", in: app).exists }, app.debugDescription)
        menuInfoIsAbout("charlie.txt", in: app)
        swipeInfoIsAbout("alpha.txt", in: app)
        search.tap()
        search.typeText(XCUIKeyboardKey.delete.rawValue + "\n")
        XCTAssertTrue(waitUntil { self.row("bravo.txt", in: app).exists }, app.debugDescription)

        step("Delete charlie")
        swipe("charlie.txt", button: "Delete", in: app)
        XCTAssertTrue(app.staticTexts["Delete “charlie.txt”?"].waitForExistence(timeout: 5), app.debugDescription)
        try XCTUnwrap(app.buttons.matching(NSPredicate(format: "label == %@", "Delete")).allElementsBoundByIndex.last { $0.isHittable }, app.debugDescription).tap()
        XCTAssertTrue(waitUntil { !self.row("charlie.txt", in: app).exists }, app.debugDescription)

        step("The rows that moved up")
        menuInfoIsAbout("bravo.txt", in: app)
        swipe("bravo.txt", button: "Delete", in: app)
        XCTAssertTrue(app.staticTexts["Delete “bravo.txt”?"].waitForExistence(timeout: 5), app.debugDescription)
        let cancel = app.buttons["Cancel"]
        // The app's name in the top bar: no button, and below the Dynamic Island, where a touch doesn't reach the app.
        if cancel.exists && cancel.isHittable { cancel.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.09)).tap() }
        XCTAssertTrue(waitUntil { !app.staticTexts["Delete “bravo.txt”?"].exists }, app.debugDescription)
        XCTAssertTrue(row("bravo.txt", in: app).exists, app.debugDescription)
        swipeInfoIsAbout("alpha.txt", in: app)
        useTabs(false, in: app)
    }

    /// While the app really deletes a file, the panes are switched off. A page over them is not, so Done closes it.
    func testInfoClosesWhileTheAppDeletes() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FILES_FIXTURE"] == "1", "Requires the simulator fixture files")
        continueAfterFailure = false
        let app = XCUIApplication()
        // The Undo offer then stays for 15 seconds and the deletion takes 5, so there is time for the taps.
        app.launchEnvironment["NX_SLOW_WORK"] = "1"
        app.launch()
        useTabs(true, in: app)
        openFixture(longFixture, shows: "folder-00", in: app)
        swipe("folder-01", button: "Delete", in: app)
        XCTAssertTrue(app.staticTexts["Delete “folder-01”?"].waitForExistence(timeout: 5), app.debugDescription)
        try XCTUnwrap(app.buttons.matching(NSPredicate(format: "label == %@", "Delete")).allElementsBoundByIndex.last { $0.isHittable }, app.debugDescription).tap()
        swipe("folder-02", button: "Info", in: app)
        XCTAssertTrue(app.navigationBars["folder-02"].waitForExistence(timeout: 10), app.debugDescription)
        // The panes are off while the app works.
        let select = app.buttons["select-mode-A"]
        XCTAssertTrue(waitUntil(timeout: 25) { !select.isEnabled }, "The deletion never began. " + app.debugDescription)
        app.buttons["info-done"].tap()
        XCTAssertTrue(waitUntil(timeout: 2) { !app.navigationBars["folder-02"].exists }, "Done did nothing. " + app.debugDescription)
        XCTAssertTrue(waitUntil(timeout: 15) { select.isEnabled && !self.row("folder-01", in: app).exists }, app.debugDescription)
        useTabs(false, in: app)
    }

    /// Two taps right after each other end where they began, and both panes take taps then.
    func testBothPanesTakeTapsAfterADoubleTap() {
        let app = XCUIApplication()
        app.launch()
        useTabs(false, in: app)
        let mode = app.buttons["view-mode"]
        XCTAssertTrue(waitUntil { mode.isHittable }, app.debugDescription)
        mode.doubleTap()
        if !waitUntil(timeout: 3, { mode.label == "Show one pane with tabs" }) {
            // SlideTests shows that both taps count. Here the simulator's double tap may arrive as one.
            step("One of the two taps arrived")
            mode.tap()
        }
        XCTAssertTrue(waitUntil { mode.label == "Show one pane with tabs" }, "two panes. " + app.debugDescription)
        for pane in ["A", "B"] {
            let select = app.buttons["select-mode-" + pane]
            XCTAssertTrue(waitUntil { select.exists && select.isHittable }, app.debugDescription)
            select.tap()
            XCTAssertTrue(waitUntil { select.label == "Stop selecting in pane " + pane }, "pane \(pane) takes a tap")
            select.tap()
            XCTAssertTrue(waitUntil { select.label == "Select items in pane " + pane }, "pane \(pane) takes a tap")
        }
    }

    /// A folder that is opened for the first time from a list that is scrolled down starts at its first file.
    func testAFolderOpenedFromAScrolledListShowsItsFirstFile() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FILES_FIXTURE"] == "1", "Requires the simulator fixture files")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        useTabs(true, in: app)
        openFixture(longFixture, shows: "folder-00", in: app)
        XCTAssertEqual(try rowsInView(in: app).first?.name, "folder-00")
        let folder = row("folder-33", in: app)
        scrollDown(in: app) { folder.exists && folder.isHittable }
        XCTAssertNotEqual(try rowsInView(in: app).first?.name, "folder-00", "the list is scrolled down")
        folder.tap()
        XCTAssertTrue(waitUntil { (try? self.rowsInView(in: app).first?.name.hasPrefix("in-")) == true }, app.debugDescription)
        // The old list has faded out.
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(try rowsInView(in: app).first?.name, "in-00.txt", app.debugDescription)
        useTabs(false, in: app)
    }

    /// The Refresh button in a list that is scrolled down leaves the list at its place.
    func testRefreshInAScrolledListStaysAtItsPlace() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FILES_FIXTURE"] == "1", "Requires the simulator fixture files")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        useTabs(true, in: app)
        openFixture(longFixture, shows: "folder-00", in: app)
        scrollDown(in: app) { (try? self.rowsInView(in: app).first?.name) != "folder-00" }
        // Refresh takes the ticks away. That shows when the new list is there.
        app.buttons["select-mode-A"].tap()
        XCTAssertTrue(waitUntil { app.buttons["select-mode-A"].label == "Stop selecting in pane A" }, app.debugDescription)
        let before = try rowsInView(in: app).map(\.name)
        XCTAssertGreaterThan(before.count, 4)
        row(before[3], in: app).tap()
        let copy = app.buttons["copy-A"]
        XCTAssertTrue(waitUntil { copy.exists && copy.label == "Copy 1" }, app.debugDescription)
        paneMenu(in: app)
        let refresh = app.buttons["Refresh"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 5), app.debugDescription)
        refresh.tap()
        XCTAssertTrue(waitUntil { !copy.exists }, app.debugDescription)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        let after = try rowsInView(in: app).map(\.name)
        // A folder that was cut off at the top is there in full now, so the first one can be the one before it.
        let first = try XCTUnwrap(before.first.flatMap { Int($0.suffix(2)) }), now = try XCTUnwrap(after.first.flatMap { Int($0.suffix(2)) })
        XCTAssertLessThanOrEqual(abs(now - first), 1, "before \(before), after \(after)")
        app.buttons["select-mode-A"].tap()
        useTabs(false, in: app)
    }

    /// The name of the open folder ends inside the address bar: after a tap on a folder, with a ticked file, after a turn and
    /// back, and right after the start.
    func testTheOpenFoldersNameEndsInsideTheAddressBar() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FILES_FIXTURE"] == "1", "Requires the simulator fixture files")
        continueAfterFailure = false
        let app = XCUIApplication(), device = XCUIDevice.shared, folder = "folder-33"
        device.orientation = .portrait
        defer { device.orientation = .portrait }
        app.launch()
        useTabs(true, in: app)
        openFixture(longFixture, shows: "folder-00", in: app)
        nameEndsInTheBar(longFixture, "after a tap on a folder", in: app)
        scrollDown(in: app) { self.row(folder, in: app).exists && self.row(folder, in: app).isHittable }
        row(folder, in: app).tap()
        XCTAssertTrue(row("in-00.txt", in: app).waitForExistence(timeout: 10), app.debugDescription)
        nameEndsInTheBar(folder, "after a tap on a folder in it", in: app)

        app.buttons["select-mode-A"].tap()
        XCTAssertTrue(waitUntil { app.buttons["select-mode-A"].label == "Stop selecting in pane A" }, app.debugDescription)
        row("in-00.txt", in: app).tap()
        XCTAssertTrue(waitUntil { app.buttons["copy-A"].exists && app.buttons["copy-A"].label == "Copy 1" }, app.debugDescription)
        nameEndsInTheBar(folder, "with a ticked file", in: app)

        // Side by side the panes and their bars are narrow.
        useTabs(false, in: app)
        nameEndsInTheBar(folder, "with both panes", in: app)
        for (turn, wide) in [(UIDeviceOrientation.landscapeLeft, true), (.portrait, false)] {
            device.orientation = turn
            XCTAssertTrue(waitUntil(timeout: 15) { (app.frame.width > app.frame.height) == wide }, app.debugDescription)
            nameEndsInTheBar(folder, wide ? "after a turn" : "after the turn back", in: app)
        }
        app.buttons["select-mode-A"].tap()
        useTabs(true, in: app)

        app.terminate()
        app.launch()
        XCTAssertTrue(row("in-00.txt", in: app).waitForExistence(timeout: 20), app.debugDescription)
        nameEndsInTheBar(folder, "after the start", in: app)
        useTabs(false, in: app)
    }

    // MARK: Steps

    /// The path has a moment to move there, and then it has to stay.
    private func nameEndsInTheBar(_ name: String, _ when: String, in app: XCUIApplication) {
        step("The name “\(name)” " + when)
        func inside() -> Bool {
            guard let found = addressBar(with: name, in: app) else { return false }
            return found.name.maxX <= found.bar.maxX + 1 && (found.name.minX >= found.bar.minX - 1 || found.name.width > found.bar.width)
        }
        XCTAssertTrue(waitUntil(timeout: 6, inside), "\(when): \(String(describing: addressBar(with: name, in: app))). " + app.debugDescription)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(inside(), "\(when), a second later: \(String(describing: addressBar(with: name, in: app))). " + app.debugDescription)
    }

    /// The bar on the screen whose path ends with this name. Read in one go, so both frames are from the same moment.
    private func addressBar(with name: String, in app: XCUIApplication) -> (bar: CGRect, name: CGRect)? {
        guard let screen = try? app.snapshot() else { return nil }
        var open: [any XCUIElementSnapshot] = [screen]
        while let view = open.popLast() {
            // The bar is one line high. The list of the files is a scroll view too.
            if view.elementType == .scrollView, view.frame.height < 60, view.frame.width > 1, screen.frame.contains(view.frame) {
                var parts: [any XCUIElementSnapshot] = [view]
                while let part = parts.popLast() {
                    if part.elementType == .staticText, part.label == name { return (view.frame, part.frame) }
                    parts += part.children
                }
            }
            open += view.children
        }
        return nil
    }

    private func scrollDown(in app: XCUIApplication, until done: () -> Bool) {
        for _ in 0..<8 where !done() { app.swipeUp() }
        XCTAssertTrue(done(), app.debugDescription)
    }

    /// The rows of pane A below its search box, from top to bottom. Read in one go, so all of it is from the same moment.
    private func rowsInView(in app: XCUIApplication) throws -> [(name: String, frame: CGRect)] {
        let screen = try app.snapshot()
        var open: [any XCUIElementSnapshot] = [screen], rows: [(name: String, frame: CGRect)] = [], top = CGFloat.infinity
        while let view = open.popLast() {
            if view.elementType == .textField, view.placeholderValue == "Search this location", screen.frame.contains(view.frame) { top = view.frame.maxY }
            if view.identifier.hasPrefix("item-A-") { rows.append((String(view.identifier.dropFirst("item-A-".count)), view.frame)) }
            open += view.children
        }
        return rows.filter { $0.frame.midY > top }.sorted { $0.frame.minY < $1.frame.minY }
    }

    private func useTabs(_ tabs: Bool, in app: XCUIApplication) {
        let mode = app.buttons["view-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(waitUntil { mode.isHittable }, app.debugDescription)
        if (mode.label == "Show both panes") != tabs { mode.tap() }
        XCTAssertTrue(waitUntil { (mode.label == "Show both panes") == tabs }, app.debugDescription)
        guard tabs else { return }
        app.buttons["tab-0"].tap()
        XCTAssertTrue(waitUntil { app.buttons["select-mode-A"].isHittable }, app.debugDescription)
    }

    private func row(_ name: String, in app: XCUIApplication) -> XCUIElement { app.buttons["item-A-" + name] }

    private func openFixture(_ fixture: String, shows first: String, in app: XCUIApplication) {
        let pane = app.buttons["Pane A location"]
        XCTAssertTrue(pane.waitForExistence(timeout: 15), app.debugDescription)
        // A saved folder may still be reopening after the launch.
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        if (pane.value as? String) != "App files" {
            pane.tap()
            app.buttons["App files"].firstMatch.tap()
        }
        XCTAssertTrue(waitUntil { (pane.value as? String) == "App files" }, app.debugDescription)
        let folder = row(fixture, in: app)
        if !folder.waitForExistence(timeout: 3) {
            let hidden = NSPredicate(format: "label == %@", "Show hidden files")
            if let inList = app.buttons.matching(hidden).allElementsBoundByIndex.first(where: { $0.isHittable }) {
                inList.tap()
            } else {
                paneMenu(in: app)
                var item = app.buttons.matching(hidden).firstMatch
                if !item.waitForExistence(timeout: 5) { item = app.switches.matching(hidden).firstMatch }
                XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription)
                item.tap()
            }
        }
        XCTAssertTrue(folder.waitForExistence(timeout: 10), app.debugDescription)
        folder.tap()
        XCTAssertTrue(row(first, in: app).waitForExistence(timeout: 10), app.debugDescription)
    }

    // The menu's label sits inside the button, so its centre on the screen is tapped.
    private func paneMenu(in app: XCUIApplication) {
        let options = app.buttons["pane-options-A"]
        XCTAssertTrue(options.waitForExistence(timeout: 10), app.debugDescription)
        let frame = options.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
    }

    // The rows start A to Z. Choosing the same key again turns the order round.
    private func sortByName(in app: XCUIApplication) {
        for attempt in 1...3 {
            paneMenu(in: app)
            let sort = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Sort by")).firstMatch
            if sort.waitForExistence(timeout: 5) {
                sort.tap()
                let name = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Name")).firstMatch
                if name.waitForExistence(timeout: 5) { name.tap(); return }
            }
            step("No sort menu, attempt \(attempt)")
            // The app's name in the top bar, which is no button and closes a menu on every iPhone.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.09)).tap()
        }
        XCTFail("The sort menu never opened. " + app.debugDescription)
    }

    private func menuInfoIsAbout(_ name: String, in app: XCUIApplication) {
        step("Menu of " + name)
        let info = app.buttons["Info"]
        for attempt in 1...3 {
            row(name, in: app).press(forDuration: 1.2)
            if info.waitForExistence(timeout: 5) { break }
            step("No menu, attempt \(attempt)")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.09)).tap()
        }
        info.firstMatch.tap()
        closeInfo(name, in: app)
    }

    private func swipeInfoIsAbout(_ name: String, in app: XCUIApplication) {
        step("Swipe buttons of " + name)
        swipe(name, button: "Info", in: app)
        closeInfo(name, in: app)
    }

    private func swipe(_ name: String, button: String, in app: XCUIApplication) {
        let label = NSPredicate(format: "label == %@", button)
        for attempt in 1...3 {
            row(name, in: app).swipeLeft()
            var found: XCUIElement?
            _ = waitUntil(timeout: 3) {
                found = app.buttons.matching(label).allElementsBoundByIndex.first { $0.isHittable }
                return found != nil
            }
            if let found { found.tap(); return }
            step("No swipe buttons, attempt \(attempt)")
        }
        XCTFail("The swipe buttons of \(name) never showed. " + app.debugDescription)
    }

    // The page names the file it is about.
    private func closeInfo(_ name: String, in app: XCUIApplication) {
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10), "Info is about \(name). " + app.debugDescription)
        app.buttons["info-done"].tap()
        XCTAssertTrue(waitUntil { !app.navigationBars[name].exists }, app.debugDescription)
    }

    private func waitUntil(timeout: TimeInterval = 8, _ done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            if done() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < end
        return done()
    }

    private func step(_ name: String) { XCTContext.runActivity(named: "Step: " + name) { _ in } }
}
