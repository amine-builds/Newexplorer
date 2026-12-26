import XCTest

/// Build 81: archives, with a finger. Every test brings its own files along (NX_FILES, App/DebugScreens.swift), so it also runs
/// on a real iPhone without any preparation.
final class ArchiveTouchTests: XCTestCase {
    /// App/DebugScreens.swift puts the files there.
    private let fixture = ".nx-made"
    private let app = XCUIApplication()

    /// "Create ZIP" and "Extract" that are tapped while the app deletes begin when the deletion has ended.
    func testCompressAndExtractWaitForADeletion() {
        // A deletion then takes 5 seconds, and it begins 15 seconds after "Delete": time for the taps.
        app.launchEnvironment["NX_SLOW_WORK"] = "1"
        openFiles(["one.txt": Data("one".utf8), "two.txt": Data("two".utf8), "three.txt": Data("three".utf8)], shows: "one.txt")

        step("Create ZIP")
        var deleted = delete("one.txt")
        chooseInPaneMenu("Select visible items")
        chooseInPaneMenu("Compress selected items…")
        tapWhileTheAppDeletes(app.buttons["Create ZIP"], deleted: deleted, makes: "Archive.zip")
        XCTAssertFalse(row("one.txt").exists, app.debugDescription)

        step("Extract")
        deleted = delete("two.txt")
        row("Archive.zip").press(forDuration: 1.2)
        let extract = app.buttons["Extract with password…"]
        XCTAssertTrue(extract.waitForExistence(timeout: 5), app.debugDescription)
        extract.tap()
        tapWhileTheAppDeletes(app.buttons["Extract"], deleted: deleted, makes: "Archive.zip - extracted")
        XCTAssertFalse(row("two.txt").exists, app.debugDescription)
        XCTAssertTrue(row("three.txt").exists, app.debugDescription)
    }

    // MARK: Steps

    /// Taps the button of a question 17 seconds after "Delete", so in the middle of the deletion. Its work would be done at
    /// once, and the new row would come at once, if it didn't wait.
    private func tapWhileTheAppDeletes(_ button: XCUIElement, deleted: Date, makes name: String) {
        XCTAssertTrue(button.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertLessThan(Date().timeIntervalSince(deleted), 15, "this test was too slow to be in time")
        pause(deleted.addingTimeInterval(17).timeIntervalSinceNow)
        button.tap()
        while Date().timeIntervalSince(deleted) < 19.4 {
            XCTAssertFalse(row(name).exists, "\(name) came \(Date().timeIntervalSince(deleted)) s after Delete")
            pause(0.2)
        }
        XCTAssertTrue(row(name).waitForExistence(timeout: 15), name + ". " + app.debugDescription)
    }

    /// Opens the app in tab mode with these files in a folder of their own.
    private func openFiles(_ files: [String: Data], shows first: String) {
        continueAfterFailure = false
        let words = (try? JSONEncoder().encode(files.mapValues { $0.base64EncodedString() })) ?? Data()
        app.launchEnvironment["NX_FILES"] = String(decoding: words, as: UTF8.self)
        app.launchArguments += ["-transferNotificationsAsked.v1", "YES"]
        app.launch()
        let mode = app.buttons["view-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(waitUntil { mode.isHittable }, app.debugDescription)
        if mode.label != "Show both panes" { mode.tap() }
        XCTAssertTrue(waitUntil { mode.label == "Show both panes" }, app.debugDescription)
        app.buttons["tab-0"].tap()
        XCTAssertTrue(waitUntil { self.app.buttons["select-mode-A"].isHittable }, app.debugDescription)
        step("Open the files")
        let place = app.buttons["Pane A location"]
        // A saved folder may still be reopening after the launch.
        pause(2)
        if (place.value as? String) != "App files" {
            place.tap()
            app.buttons["App files"].firstMatch.tap()
        }
        XCTAssertTrue(waitUntil { (place.value as? String) == "App files" }, app.debugDescription)
        if !row(fixture).waitForExistence(timeout: 3) {
            let hidden = NSPredicate(format: "label == %@", "Show hidden files")
            if let inList = app.buttons.matching(hidden).allElementsBoundByIndex.first(where: { $0.isHittable }) {
                inList.tap()
            } else {
                openPaneMenu()
                var item = app.buttons.matching(hidden).firstMatch
                if !item.waitForExistence(timeout: 5) { item = app.switches.matching(hidden).firstMatch }
                XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription)
                item.tap()
            }
        }
        XCTAssertTrue(row(fixture).waitForExistence(timeout: 10), app.debugDescription)
        row(fixture).tap()
        XCTAssertTrue(row(first).waitForExistence(timeout: 10), app.debugDescription)
    }

    private func row(_ name: String) -> XCUIElement { app.buttons["item-A-" + name] }

    /// Swipes the row, taps "Delete" and answers the question. Says when that was.
    private func delete(_ name: String) -> Date {
        let delete = app.buttons.matching(NSPredicate(format: "label == %@", "Delete"))
        for attempt in 1...3 {
            row(name).swipeLeft()
            if waitUntil(timeout: 3, { delete.allElementsBoundByIndex.contains { $0.isHittable } }) { break }
            step("No swipe buttons, attempt \(attempt)")
        }
        delete.allElementsBoundByIndex.first { $0.isHittable }?.tap()
        XCTAssertTrue(app.staticTexts["Delete “\(name)”?"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(waitUntil { delete.allElementsBoundByIndex.contains { $0.isHittable } }, app.debugDescription)
        delete.allElementsBoundByIndex.last { $0.isHittable }?.tap()
        let now = Date()
        XCTAssertTrue(waitUntil { !self.row(name).exists }, app.debugDescription)
        return now
    }

    // The menu's label sits inside the button, so its centre on the screen is tapped.
    private func openPaneMenu() {
        let options = app.buttons["pane-options-A"]
        XCTAssertTrue(options.waitForExistence(timeout: 10), app.debugDescription)
        let frame = options.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
    }

    /// A menu that is taller than the screen allows scrolls, so its item may have to come into view first.
    private func chooseInPaneMenu(_ label: String) {
        openPaneMenu()
        let item = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), label + ". " + app.debugDescription)
        for _ in 0..<3 where !waitUntil(timeout: 1.5, { item.isHittable }) {
            let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: item.frame.midX, dy: app.frame.height * 0.55))
            from.press(forDuration: 0.01, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -app.frame.height * 0.3)), withVelocity: .fast, thenHoldForDuration: 0)
            pause(0.8)
        }
        item.tap()
    }

    private func pause(_ seconds: TimeInterval) { if seconds > 0 { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) } }

    private func waitUntil(timeout: TimeInterval = 8, _ done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            if done() { return true }
            pause(0.2)
        } while Date() < end
        return done()
    }

    private func step(_ name: String) { XCTContext.runActivity(named: "Step: " + name) { _ in } }
}
