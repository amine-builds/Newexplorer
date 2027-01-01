import XCTest

/// Build 81: the questions that iOS shows at the view they belong to, with a finger.
final class QuestionTouchTests: XCTestCase {
    /// Scripts/prepare_picker_test.sh puts the folders Here and There with a file "note.txt" each there.
    private let fixture = ".nx-question-fixture"
    private let app = XCUIApplication()

    /// "Name already exists": Stop can be seen and ends the copy, a tap beside the question does the same, and the file
    /// that was there stays.
    func testStopCanBeSeenAndATapBesideStopsToo() throws {
        try openFixture()
        for (name, close) in [("Stop", { self.app.buttons["Stop"].tap() }), ("a tap beside", { self.besideTheQuestion.tap() })] {
            step(name)
            send("note.txt")
            let question = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "already exists in")).firstMatch
            XCTAssertTrue(question.waitForExistence(timeout: 15), app.debugDescription)
            for choice in ["Replace", "Keep both", "Skip", "Stop"] {
                XCTAssertTrue(waitUntil { self.app.buttons[choice].exists && self.app.buttons[choice].isHittable }, "\(choice) can be tapped. " + app.debugDescription)
            }
            // Build 87: size and date of both, and no switch for all with one file.
            for side in ["name-new", "name-there"] { XCTAssertTrue(app.descendants(matching: .any)[side].exists, app.debugDescription) }
            XCTAssertFalse(app.switches["name-for-all"].exists, app.debugDescription)
            close()
            XCTAssertTrue(waitUntil { !question.exists && !self.app.buttons["transfer-cancel"].exists }, "the copy has ended. " + app.debugDescription)
        }
        step("The file that was there")
        app.buttons["tab-1"].tap()
        XCTAssertTrue(waitUntil { self.row("note.txt", "B").exists && self.row("note.txt", "B").isHittable }, app.debugDescription)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "item-B-")).count, 1, "nothing was added")
        row("note.txt", "B").tap()
        XCTAssertTrue(app.buttons["viewer-close"].waitForExistence(timeout: 10), app.debugDescription)
        let words = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "the file that was there", "the file that was there")
        XCTAssertTrue(app.descendants(matching: .any).matching(words).firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["viewer-close"].tap()
    }

    /// The same question for a file that is sent from the viewer, which lies over the main screen and its bar.
    func testTheQuestionOpensInTheViewer() throws {
        try openFixture()
        step("Both panes")
        let mode = app.buttons["view-mode"]
        mode.tap()
        XCTAssertTrue(waitUntil { mode.label != "Show both panes" && self.row("note.txt", "B").isHittable }, app.debugDescription)
        step("Send from the viewer")
        row("note.txt", "A").tap()
        let send = app.buttons["viewer-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(waitUntil { send.isEnabled && send.isHittable }, app.debugDescription)
        send.tap()
        let question = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "already exists in")).firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 15), app.debugDescription)
        for choice in ["Replace", "Keep both", "Skip", "Stop"] {
            XCTAssertTrue(waitUntil { self.app.buttons[choice].exists && self.app.buttons[choice].isHittable }, "\(choice) can be tapped. " + app.debugDescription)
        }
        app.buttons["Stop"].tap()
        XCTAssertTrue(waitUntil { !question.exists && !self.app.buttons["transfer-cancel"].exists }, "the copy has ended. " + app.debugDescription)
        step("Back on the main screen")
        app.buttons["viewer-close"].tap()
        XCTAssertTrue(waitUntil { self.row("note.txt", "B").exists && self.row("note.txt", "B").isHittable }, app.debugDescription)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "item-B-")).count, 1, "nothing was added")
    }

    /// The question comes while Settings is open: Settings stays open, the copy waits, and the question comes when Settings
    /// is closed.
    func testTheQuestionWaitsUntilSettingsIsClosed() throws {
        // The app then asks 20 seconds after Send, so there is time to open Settings on a slow Mac too.
        try openFixtureAndSend(asksAfter: 20)
        let asks = Date().addingTimeInterval(20)
        step("Open Settings")
        app.openSettings()
        let done = app.buttons["settings-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 6), app.debugDescription)
        let question = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "already exists in")).firstMatch
        XCTAssertFalse(question.exists, "Settings was open before the question came. " + app.debugDescription)
        step("Settings stays open")
        RunLoop.current.run(until: asks.addingTimeInterval(3))
        XCTAssertTrue(done.exists && done.isHittable, "Settings is still open. " + app.debugDescription)
        XCTAssertFalse(question.exists, app.debugDescription)
        step("The question comes")
        done.tap()
        XCTAssertTrue(question.waitForExistence(timeout: 10), "the copy waited. " + app.debugDescription)
        for choice in ["Replace", "Keep both", "Skip", "Stop"] {
            XCTAssertTrue(waitUntil { self.app.buttons[choice].exists && self.app.buttons[choice].isHittable }, "\(choice) can be tapped. " + app.debugDescription)
        }
        app.buttons["Skip"].tap()
        XCTAssertTrue(waitUntil { !question.exists && !self.app.buttons["transfer-cancel"].exists }, "the copy has ended. " + app.debugDescription)
    }

    /// The copy would ask while the app isn't on the screen: it waits, the question is there when the app is opened again, and
    /// it can be answered.
    func testTheQuestionWaitsWhileTheAppIsAway() throws {
        // The app then asks 12 seconds after Send, so it is away by then.
        try openFixtureAndSend(asksAfter: 12)
        step("Home")
        let question = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "already exists in")).firstMatch
        XCTAssertFalse(question.exists, "the app is away before the question comes. " + app.debugDescription)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(waitUntil { self.app.state != .runningForeground })
        RunLoop.current.run(until: Date().addingTimeInterval(10))
        step("Open the app again")
        app.activate()
        XCTAssertTrue(question.waitForExistence(timeout: 20), "the copy waited. " + app.debugDescription)
        for choice in ["Replace", "Keep both", "Skip", "Stop"] {
            XCTAssertTrue(waitUntil { self.app.buttons[choice].exists && self.app.buttons[choice].isHittable }, "\(choice) can be tapped. " + app.debugDescription)
        }
        app.buttons["Skip"].tap()
        XCTAssertTrue(waitUntil { !question.exists && !self.app.buttons["transfer-cancel"].exists }, "the copy has ended. " + app.debugDescription)
    }

    /// "Delete …?" is near the row that was swiped, and a tap beside it deletes nothing. Before iOS 26 an iPhone shows such a
    /// question at the bottom edge, so there only the second half counts.
    func testTheDeleteQuestionIsNearItsRow() throws {
        try openFixture()
        let note = row("note.txt", "A")
        note.swipeLeft()
        let delete = app.buttons.matching(NSPredicate(format: "label == %@", "Delete"))
        XCTAssertTrue(waitUntil { delete.allElementsBoundByIndex.contains { $0.isHittable } }, app.debugDescription)
        delete.allElementsBoundByIndex.first { $0.isHittable }?.tap()
        let title = app.staticTexts["Delete “note.txt”?"]
        XCTAssertTrue(title.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(waitUntil { delete.allElementsBoundByIndex.contains { $0.isHittable } }, app.debugDescription)
        if #available(iOS 26, *) {
            // The question's text begins right under its row or ends right above it.
            let (row, text) = (note.frame, title.frame)
            let gap = text.minY >= row.maxY ? text.minY - row.maxY : row.minY - text.maxY
            XCTAssertLessThan(gap, 250, "row \(row), question \(text)")
        }
        besideTheQuestion.tap()
        XCTAssertTrue(waitUntil { !title.exists }, app.debugDescription)
        XCTAssertTrue(self.row("note.txt", "A").exists, app.debugDescription)
    }

    // MARK: Steps

    /// The app's name in the top bar: no button, and below the Dynamic Island, where a touch doesn't reach the app.
    private var besideTheQuestion: XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.09)) }

    /// Tab 1 shows the folder Here, tab 2 the folder There.
    private func openFixture() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FILES_FIXTURE"] == "1", "Requires the simulator fixture files")
        continueAfterFailure = false
        // The app has asked about notifications already. Otherwise iOS asks over the question that this test is about.
        app.launchArguments += ["-transferNotificationsAsked.v1", "YES"]
        app.launch()
        let mode = app.buttons["view-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(waitUntil { mode.isHittable }, app.debugDescription)
        if mode.label != "Show both panes" { mode.tap() }
        XCTAssertTrue(waitUntil { mode.label == "Show both panes" }, app.debugDescription)
        for (tab, pane, folder) in [("tab-1", "B", "There"), ("tab-0", "A", "Here")] {
            step("Open \(folder) in pane \(pane)")
            app.buttons[tab].tap()
            XCTAssertTrue(waitUntil { self.app.buttons["select-mode-" + pane].isHittable }, app.debugDescription)
            open(folder, pane)
        }
    }

    private func open(_ folder: String, _ pane: String) {
        let place = app.buttons["Pane \(pane) location"]
        XCTAssertTrue(place.waitForExistence(timeout: 15), app.debugDescription)
        // A saved folder may still be reopening after the launch.
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        place.tap()
        let files = app.buttons.matching(NSPredicate(format: "label == %@", "App files"))
        XCTAssertTrue(waitUntil { files.allElementsBoundByIndex.contains { $0.isHittable } }, app.debugDescription)
        files.allElementsBoundByIndex.first { $0.isHittable }?.tap()
        XCTAssertTrue(waitUntil { (place.value as? String) == "App files" }, app.debugDescription)
        if !row(fixture, pane).waitForExistence(timeout: 3) {
            let hidden = NSPredicate(format: "label == %@", "Show hidden files")
            if let inList = app.buttons.matching(hidden).allElementsBoundByIndex.first(where: { $0.isHittable }) {
                inList.tap()
            } else {
                // The menu's label sits inside the button, so its centre on the screen is tapped.
                let frame = app.buttons["pane-options-" + pane].frame
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
                var item = app.buttons.matching(hidden).firstMatch
                if !item.waitForExistence(timeout: 5) { item = app.switches.matching(hidden).firstMatch }
                XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription)
                item.tap()
            }
        }
        for name in [fixture, folder] {
            XCTAssertTrue(row(name, pane).waitForExistence(timeout: 10), app.debugDescription)
            row(name, pane).tap()
        }
        XCTAssertTrue(row("note.txt", pane).waitForExistence(timeout: 10), app.debugDescription)
    }

    /// Opens the folders and sends the file, and the app waits this long before it asks. In trial runs 2 and 4 on older iOS it once
    /// asked at once, as if it had been started without this test's environment. Then there is no time to open something first, so
    /// the app is started again. What a test proves begins after this.
    private func openFixtureAndSend(asksAfter seconds: Int) throws {
        app.launchEnvironment["NX_SLOW_WORK"] = String(seconds)
        for time in 1...3 {
            try openFixture()
            step("Send, time \(time)")
            send("note.txt")
            if !app.buttons["Keep both"].waitForExistence(timeout: 3) { return }
        }
        XCTFail("The app asked at once three times. " + app.debugDescription)
    }

    /// Swipes the row in pane A and taps Send there.
    private func send(_ name: String) {
        row(name, "A").swipeRight()
        // The row's own button, not the pane's at the bottom.
        let send = app.buttons.matching(NSPredicate(format: "label == %@ AND NOT identifier BEGINSWITH %@", "Send", "send-"))
        XCTAssertTrue(waitUntil { send.allElementsBoundByIndex.contains { $0.isHittable } }, app.debugDescription)
        send.allElementsBoundByIndex.first { $0.isHittable }?.tap()
    }

    private func row(_ name: String, _ pane: String) -> XCUIElement { app.buttons["item-\(pane)-" + name] }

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
