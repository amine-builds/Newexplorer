import XCTest

/// Build 81: archives, with a finger. Every test brings its own files along (NX_FILES, App/DebugScreens.swift), so it also runs
/// on a real iPhone without any preparation.
/// The name starts with U because the classes run in the order of the alphabet and this one has to come last. It leaves the app in
/// tab mode, with a folder open and hidden files shown, and LocationChoiceTests needs the app as it was installed.
final class UnpackTouchTests: XCTestCase {
    /// App/DebugScreens.swift puts the files there.
    private let fixture = ".nx-made"
    private let app = XCUIApplication()

    /// A deletion begins this many seconds after "Delete", or up to a tenth later: time for the taps. On GitHub's Mac XCTest waits a
    /// minute after a long press and another one before the tap in the menu that it opens. On an iPhone they take 1 or 2 seconds.
    #if targetEnvironment(simulator)
    private let timeForTheTaps = 200.0
    #else
    private let timeForTheTaps = 20.0
    #endif

    /// "Create ZIP" and "Extract" that are tapped while the app deletes begin when the deletion has ended.
    func testCompressAndExtractWaitForADeletion() {
        // The deletion itself then takes 5 seconds.
        app.launchEnvironment["NX_SLOW_WORK"] = String(Int(timeForTheTaps))
        openFiles(["one.txt": Data("one".utf8), "two.txt": Data("two".utf8), "three.txt": Data("three".utf8)], shows: "one.txt")

        step("Create ZIP")
        delete("one.txt")
        chooseInPaneMenu("Select visible items")
        chooseInPaneMenu("Compress selected items…")
        tapWhileTheAppDeletes(app.buttons["Create ZIP"], makes: "Archive.zip")
        XCTAssertFalse(row("one.txt").exists, app.debugDescription)

        step("Extract")
        delete("two.txt")
        row("Archive.zip").press(forDuration: 1.2)
        let extract = app.buttons["Extract with password…"]
        XCTAssertTrue(extract.waitForExistence(timeout: 5), app.debugDescription)
        extract.tap()
        tapWhileTheAppDeletes(app.buttons["Extract"], makes: "Archive.zip - extracted")
        XCTAssertFalse(row("two.txt").exists, app.debugDescription)
        XCTAssertTrue(row("three.txt").exists, app.debugDescription)
    }

    // MARK: A 7z with a password

    /// The names are locked too, and the password is "fox". In it: sample.txt.
    private let lockedNames = "N3q8ryccAARTzkldoAAAAAAAAAAvAAAAAAAAAMzm9TsEqWh5jO+EpvjJvdSqLusuJVytChwyispabVfvHVznVWEWWH8beUyq3hCUKZeQYiwJTSyKBqW4BtF0L/9za9UsIRNE7mncfWDiAU0DIU6C9Ky9XzMbq1iz3oBOInvzpWxlf9b/LiYSao5kNy6PsEnG4z8DKUzE9J/taRC4F2BEAzLVj11OMwqu7/MmCkndXaiK4jyRPQUYNfg2+t37wg7UFwYgAQmAgAAHCwEAASQG8QcBElMPooBbtfv3GvAGik/oDmdS2AxyCgFvkI9XAAA="
    /// Made with 7-Zip as it is: the names are readable and the files are locked with "fox". In it: letter.txt, picture.png and
    /// a folder.
    private let lockedFiles = "N3q8ryccAAQFcT9gWAEAAAAAAAAjAAAAAAAAAG9rovPdxWAty35/rFI486dJ1tTb3Zx2mDpaF9MtUyQZ3lvCMp8AYubC8KAsiEViZBSe+c3hlehuTsjKObpB3AyxdWwqMAL8zBeuEGrwmAX1uPtK9tDJreFI2ULbYjEEsTgNiyzT2TnDdaWfFN4VIaZgaoVpH3EWmx5nEvNb+I2C9cw0cEXmb0yCM7UL51V6o0mqIZNVUF+C9xUE8ZiNhu8xKcBoAACBMweuD9UwXPkXJNHP5AQoBS8Xg5No7JcD5DORhzK/gLipcMlOL44mYkMlWTjzp/yc3caGeDTg5AA81CZtH9o4+n8b8pls67uYVNmtURw76PdaOyuWqDOw9USwIlG6nowJOU7gGPhY/VyFpuRFINqhFYbC9DHrpH4lReHGYdmXlGEXEERy7jOiRUfvX4QnLs+xgot+yL9i8iqf1P+CtpBLo6xl70KzqYmci6ehj8xBnbWceAAAABcGgKABCYC4AAcLAQABIwMBAQVdABAAAAyBKgoB51KcIwAA"
    private var question: XCUIElement { app.alerts["Archive password"] }

    /// The question comes over the folder. After Cancel the folder is as it was, and a wrong password asks again.
    func testALockedArchiveAsksOverItsFolder() throws {
        openFiles(["Locked.7z": try XCTUnwrap(Data(base64Encoded: lockedNames)), "beside.txt": Data("beside".utf8)], shows: "Locked.7z")
        step("Cancel")
        row("Locked.7z").tap()
        answer(nil)
        checkTheFolder()
        step("A wrong password")
        row("Locked.7z").tap()
        answer("wrong")
        answer("fox", says: "Check the password")
        step("The right password")
        XCTAssertTrue(row("sample.txt").waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(question.exists, app.debugDescription)
        look(at: "sample.txt", shows: "NewExplorer archive fixture")
        step("Back")
        app.buttons["nav-back-A"].tap()
        checkTheFolder()
    }

    /// The list opens without a question. A tap, Copy, Send and Share ask for the password, and then no file asks any more.
    func testLockedFilesAskOverTheirList() throws {
        let archive = try XCTUnwrap(Data(base64Encoded: lockedFiles))
        openFiles(["Files.7z": archive, "beside.txt": Data("beside".utf8)], shows: "Files.7z") {
            // "Send" needs a second place.
            self.app.buttons["tab-1"].tap()
            self.showAppFiles(in: "B")
        }
        func openTheArchive() {
            row("Files.7z").tap()
            XCTAssertTrue(row("letter.txt").waitForExistence(timeout: 15), app.debugDescription)
            XCTAssertFalse(question.exists, app.debugDescription)
        }
        step("Tap a locked file")
        openTheArchive()
        row("letter.txt").tap()
        answer(nil)
        XCTAssertTrue(waitUntil { self.row("letter.txt").isHittable && self.row("picture.png").isHittable }, app.debugDescription)
        row("letter.txt").tap()
        answer("wrong")
        answer("fox", says: "Check the password")
        look(at: nil, shows: "The password opened this letter.")
        step("The next file")
        row("picture.png").tap()
        XCTAssertTrue(app.buttons["viewer-close"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(question.exists, app.debugDescription)
        app.buttons["viewer-close"].tap()

        // Opened again, the archive asks again.
        step("Copy")
        XCTAssertTrue(waitUntil { self.row("letter.txt").isHittable }, app.debugDescription)
        app.buttons["nav-back-A"].tap()
        checkTheFolder("Files.7z")
        openTheArchive()
        app.buttons["select-mode-A"].tap()
        XCTAssertTrue(waitUntil { self.app.buttons["Select letter.txt"].exists }, app.debugDescription)
        row("letter.txt").tap()
        let copy = app.buttons["copy-A"]
        XCTAssertTrue(waitUntil { copy.exists && copy.isEnabled }, app.debugDescription)
        copy.tap()
        answer(nil)
        app.buttons["select-mode-A"].tap()
        XCTAssertTrue(waitUntil { !self.app.buttons["Select letter.txt"].exists }, app.debugDescription)
        step("Send")
        row("letter.txt").swipeRight()
        // The row's own button, not the pane's at the bottom.
        let send = app.buttons.matching(NSPredicate(format: "label == %@ AND NOT identifier BEGINSWITH %@", "Send", "send-"))
        XCTAssertTrue(waitUntil { send.allElementsBoundByIndex.contains { $0.isHittable } }, app.debugDescription)
        send.allElementsBoundByIndex.first { $0.isHittable }?.tap()
        answer(nil)
        XCTAssertFalse(app.buttons["transfer-cancel"].exists, "no copy has started. " + app.debugDescription)
        step("Share")
        XCTAssertTrue(waitUntil { self.row("letter.txt").isHittable }, app.debugDescription)
        row("letter.txt").press(forDuration: 1.2)
        let share = app.buttons.matching(NSPredicate(format: "label == %@", "Share")).firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 5), app.debugDescription)
        share.tap()
        answer(nil)
        step("Nothing was copied")
        app.buttons["nav-back-A"].tap()
        checkTheFolder("Files.7z")
        XCTAssertFalse(app.buttons["paste-A"].exists, app.debugDescription)
        app.buttons["tab-1"].tap()
        XCTAssertTrue(waitUntil { self.app.buttons["Pane B location"].isHittable }, app.debugDescription)
        XCTAssertFalse(app.buttons["item-B-letter.txt"].exists, app.debugDescription)
    }

    /// "Compare with…" copies from an archive too, so its locked files ask as well. After Cancel nothing was copied.
    func testCompareAsksForThePasswordToo() throws {
        openFiles(["Files.7z": try XCTUnwrap(Data(base64Encoded: lockedFiles)), "beside.txt": Data("beside".utf8)], shows: "Files.7z")
        step("The same folder in the other pane")
        app.buttons["tab-1"].tap()
        openTheFolder(in: "B")
        XCTAssertTrue(row("beside.txt", in: "B").waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["tab-0"].tap()
        XCTAssertTrue(waitUntil { self.row("Files.7z").isHittable }, app.debugDescription)
        row("Files.7z").tap()
        XCTAssertTrue(row("letter.txt").waitForExistence(timeout: 15), app.debugDescription)
        func copyWhatIsMissing() {
            chooseInPaneMenu("Compare with \(fixture)…")
            let copy = app.buttons["compare-sync-right"]
            XCTAssertTrue(copy.waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(waitUntil { copy.isEnabled && copy.isHittable }, app.debugDescription)
            copy.tap()
        }
        step("Cancel")
        copyWhatIsMissing()
        answer(nil)
        XCTAssertFalse(app.buttons["transfer-cancel"].exists, "no copy has started. " + app.debugDescription)
        app.buttons["tab-1"].tap()
        XCTAssertTrue(waitUntil { self.row("beside.txt", in: "B").isHittable }, app.debugDescription)
        for name in ["letter.txt", "picture.png"] { XCTAssertFalse(row(name, in: "B").exists, name + ". " + app.debugDescription) }
        app.buttons["tab-0"].tap()
        step("The password")
        XCTAssertTrue(waitUntil { self.row("letter.txt").isHittable }, app.debugDescription)
        copyWhatIsMissing()
        answer("fox")
        XCTAssertTrue(question.waitForNonExistence(timeout: 5), app.debugDescription)
        app.buttons["tab-1"].tap()
        for name in ["letter.txt", "picture.png"] { XCTAssertTrue(row(name, in: "B").waitForExistence(timeout: 15), name + ". " + app.debugDescription) }
        row("letter.txt", in: "B").tap()
        look(at: nil, shows: "The password opened this letter.")
    }

    /// Answers "Archive password": with a password and "Open", or with "Cancel".
    private func answer(_ password: String?, says words: String = "") {
        XCTAssertTrue(waitUntil(timeout: 15) { self.question.exists && (words.isEmpty || self.question.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch.exists) },
                      "Archive password \(words). " + app.debugDescription)
        if let password {
            let field = question.secureTextFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
            pause(0.8)
            field.tap()
            field.typeText(password)
            question.buttons["Open"].tap()
        } else {
            question.buttons["Cancel"].tap()
            XCTAssertTrue(question.waitForNonExistence(timeout: 5), app.debugDescription)
        }
    }

    /// The folder with the archive and "beside.txt", without a message.
    private func checkTheFolder(_ archive: String = "Locked.7z") {
        XCTAssertTrue(waitUntil { self.row(archive).isHittable && self.row("beside.txt").isHittable }, app.debugDescription)
        XCTAssertEqual(app.buttons["Pane A location"].value as? String, fixture)
        XCTAssertFalse(app.buttons["Enter archive password…"].exists, app.debugDescription)
        XCTAssertFalse(question.exists, app.debugDescription)
    }

    /// Opens the file, or waits for the one that opens, reads it and closes it.
    private func look(at name: String?, shows words: String) {
        if let name { row(name).tap() }
        XCTAssertTrue(app.buttons["viewer-close"].waitForExistence(timeout: 15), app.debugDescription)
        let text = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", words, words)
        XCTAssertTrue(app.descendants(matching: .any).matching(text).firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        app.buttons["viewer-close"].tap()
        XCTAssertTrue(app.buttons["viewer-close"].waitForNonExistence(timeout: 5), app.debugDescription)
    }

    // MARK: Steps

    /// Taps the button of a question as soon as the deletion has begun. Its work would be done at once, and the new row would come
    /// at once, if it didn't wait.
    private func tapWhileTheAppDeletes(_ button: XCUIElement, makes name: String) {
        XCTAssertTrue(button.waitForExistence(timeout: 5), app.debugDescription)
        // The panes are off while the app works.
        let select = app.buttons["select-mode-A"]
        XCTAssertTrue(select.isEnabled, "this test was too slow to be in time")
        // The deletion begins after this moment and takes 5 seconds, however long a look at the screen takes.
        var before = Date()
        XCTAssertTrue(waitUntil(timeout: timeForTheTaps + 30) {
            let now = Date()
            if select.isEnabled { before = now }
            return before != now
        }, "The deletion never began. " + app.debugDescription)
        button.tap()
        while Date().timeIntervalSince(before) < 3.5 {
            let isThere = row(name).exists, after = Date().timeIntervalSince(before)
            XCTAssertFalse(isThere && after < 5, "\(name) came \(after) s after the deletion began")
            pause(0.2)
        }
        XCTAssertTrue(row(name).waitForExistence(timeout: 15), name + ". " + app.debugDescription)
    }

    /// Opens the app in tab mode with these files in a folder of their own.
    private func openFiles(_ files: [String: Data], shows first: String, before: () -> Void = {}) {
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
        before()
        app.buttons["tab-0"].tap()
        XCTAssertTrue(waitUntil { self.app.buttons["select-mode-A"].isHittable }, app.debugDescription)
        step("Open the files")
        openTheFolder(in: "A")
        XCTAssertTrue(row(first).waitForExistence(timeout: 10), app.debugDescription)
    }

    /// Opens the folder with the files of this test.
    private func openTheFolder(in pane: String) {
        showAppFiles(in: pane)
        if !row(fixture, in: pane).waitForExistence(timeout: 3) {
            let hidden = NSPredicate(format: "label == %@", "Show hidden files")
            if let inList = app.buttons.matching(hidden).allElementsBoundByIndex.first(where: { $0.isHittable }) {
                inList.tap()
            } else {
                openPaneMenu(of: pane)
                var item = app.buttons.matching(hidden).firstMatch
                if !item.waitForExistence(timeout: 5) { item = app.switches.matching(hidden).firstMatch }
                XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription)
                item.tap()
            }
        }
        XCTAssertTrue(row(fixture, in: pane).waitForExistence(timeout: 10), app.debugDescription)
        row(fixture, in: pane).tap()
    }

    private func showAppFiles(in pane: String) {
        let place = app.buttons["Pane \(pane) location"]
        XCTAssertTrue(waitUntil { place.isHittable }, app.debugDescription)
        // A saved folder may still be reopening after the launch.
        pause(2)
        if (place.value as? String) != "App files" {
            place.tap()
            let files = app.buttons["App files"].firstMatch
            XCTAssertTrue(files.waitForExistence(timeout: 5), app.debugDescription)
            files.tap()
        }
        XCTAssertTrue(waitUntil { (place.value as? String) == "App files" }, app.debugDescription)
    }

    private func row(_ name: String, in pane: String = "A") -> XCUIElement { app.buttons["item-\(pane)-" + name] }

    /// Swipes the row, taps "Delete" and answers the question.
    private func delete(_ name: String) {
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
        XCTAssertTrue(waitUntil { !self.row(name).exists }, app.debugDescription)
    }

    // The menu's label sits inside the button, so its centre on the screen is tapped.
    private func openPaneMenu(of pane: String = "A") {
        let options = app.buttons["pane-options-" + pane]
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
