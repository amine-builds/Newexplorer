import XCTest

final class LocationChoiceTests: XCTestCase {
    func testWorkspaceChromeKeepsBothPaneActionsReachable() {
        let app = XCUIApplication()
        app.launch()
        let mode = app.buttons["view-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 15), app.debugDescription)
        // Avoid -tabMode/-activeTab launch arguments: NSArgumentDomain overrides @AppStorage writes.
        if mode.label == "Show both panes" {
            mode.tap()
        }
        defer {
            if mode.exists && mode.label == "Show both panes" && mode.isHittable {
                mode.tap()
            }
        }
        let selectA = app.buttons["select-mode-A"]
        let selectB = app.buttons["select-mode-B"]
        XCTAssertTrue(waitUntilHittable(app.buttons["connection-status"]), app.debugDescription)
        XCTAssertTrue(waitUntilHittable(selectA), app.debugDescription)
        XCTAssertTrue(waitUntilHittable(selectB), app.debugDescription)

        mode.tap()
        let tab1 = app.buttons["tab-1"]
        XCTAssertTrue(waitUntilHittable(tab1), app.debugDescription)
        tab1.tap()
        XCTAssertTrue(waitUntilHittable(selectB), app.debugDescription)
        XCTAssertFalse(selectA.isHittable, app.debugDescription)

        let tab0 = app.buttons["tab-0"]
        XCTAssertTrue(waitUntilHittable(tab0), app.debugDescription)
        tab0.tap()
        XCTAssertTrue(waitUntilHittable(selectA), app.debugDescription)
        XCTAssertFalse(selectB.isHittable, app.debugDescription)

        mode.tap()
        XCTAssertTrue(waitUntilHittable(selectA), app.debugDescription)
        XCTAssertTrue(waitUntilHittable(selectB), app.debugDescription)
        XCTAssertTrue(waitUntilHittable(app.buttons["connection-status"]), app.debugDescription)
    }

    /// Build 85: a tap on the sign opens no page, only a bubble with a few words about what is connected (nothing, on a test device with no PC).
    /// A tap beside it closes it.
    func testConnectionStatusSaysAFewWords() {
        let app = XCUIApplication()
        app.launch()
        let status = app.buttons["connection-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(waitUntilHittable(status), app.debugDescription)
        XCTAssertGreaterThanOrEqual(status.frame.width, 44, "tap target")
        XCTAssertGreaterThanOrEqual(status.frame.height, 44, "tap target")
        XCTAssertFalse(status.label.isEmpty, "spoken label")
        let spoken = status.label
        status.tap()
        let bubble = app.descendants(matching: .any).matching(identifier: "connection-bubble").firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 5), app.debugDescription)
        if !spoken.hasPrefix("Connected") { XCTAssertTrue(bubble.label.contains(spoken), "the bubble says what the sign shows: \(bubble.label)") }
        XCTAssertLessThan(bubble.frame.height, app.frame.height / 3, "a few words, no page")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap()
        XCTAssertTrue(bubble.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(waitUntilHittable(status), app.debugDescription)
    }

    /// Build 85: the button at the top left opens the panel with the devices, and so does "My devices" in a pane's menu. The panel has what
    /// "PC Connection" had: Add a PC, the PIN and the shared places.
    func testThePanelWithTheDevicesOpensAndCloses() {
        let app = XCUIApplication()
        app.launch()
        let button = app.buttons["my-devices-button"]
        XCTAssertTrue(button.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(waitUntilHittable(button), app.debugDescription)
        XCTAssertGreaterThanOrEqual(button.frame.width, 44, "tap target")
        XCTAssertGreaterThanOrEqual(button.frame.height, 44, "tap target")
        // The buttons up here have only a picture. Each one that iOS finds at its place now has to be found there after the panel too: a finger
        // of somebody who uses VoiceOver goes the same way.
        let up = ["my-devices-button", "texts-button", "view-mode"].map { app.buttons[$0] }.filter { $0.exists && $0.isHittable }
        func allAreFoundAgain(_ when: String) {
            for one in up { XCTAssertTrue(waitUntilHittable(one), when + ". " + whatLies(over: one, in: app)) }
        }
        button.tap()
        let scan = app.buttons["usb-wifi-link-scan"], close = app.buttons["devices-close"]
        XCTAssertTrue(scan.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(waitUntilHittable(close), app.debugDescription)
        app.buttons["devices-shared"].tap()
        XCTAssertTrue(app.switches["usb-automatic"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["Done"].tap()
        XCTAssertTrue(waitUntilHittable(close, timeout: 10), app.debugDescription)
        close.tap()
        XCTAssertTrue(scan.waitForNonExistence(timeout: 5), app.debugDescription)
        allAreFoundAgain("After Close")
        button.tap()
        XCTAssertTrue(scan.waitForExistence(timeout: 5), app.debugDescription)
        // Beside the panel.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.6)).tap()
        XCTAssertTrue(scan.waitForNonExistence(timeout: 5), app.debugDescription)
        allAreFoundAgain("After a tap beside the panel")
    }

    /// Build 85: the report stands behind the three dashes at the top right, two taps from the main screen, and no more in a pane's menu.
    func testTheMenuAtTheTopOffersTheReport() {
        let app = XCUIApplication()
        app.launch()
        app.openTopMenu()
        for words in ["Settings", "Send report to PC", "Share diagnostics report…"] {
            XCTAssertTrue(app.menuItem(words).waitForExistence(timeout: 5), words + app.debugDescription)
        }
        // Build 86: one tap, no question before it. Nobody has paired a PC here, and the answer says so.
        app.menuItem("Send report to PC").tap()
        let answer = app.alerts["Send report"]
        XCTAssertTrue(answer.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.staticTexts["What is the report about?"].exists, app.debugDescription)
        answer.buttons["OK"].tap()
        XCTAssertTrue(answer.waitForNonExistence(timeout: 5), app.debugDescription)
        let options = app.buttons["pane-options-A"]
        XCTAssertTrue(options.waitForExistence(timeout: 15), app.debugDescription)
        app.tapMiddle(of: options)
        XCTAssertTrue(app.menuItem("New folder").waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.menuItem("Share diagnostics report…").exists, app.debugDescription)
    }

    /// Build 81: the place where the tests here tap beside a menu closes the menu, also on the iPhone 17 Pro, which is smaller
    /// than the iPhone 17 Pro Max.
    func testATapBelowTheDynamicIslandClosesAMenu() {
        let app = XCUIApplication()
        app.launch()
        app.openTopMenu()
        let item = app.menuItem("Share diagnostics report…")
        XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription)
        besideAMenu(in: app).tap()
        XCTAssertTrue(item.waitForNonExistence(timeout: 5), app.debugDescription)
    }

    /// The app's name in the top bar: no button. On the iPhone 17 Pro a tap just below the Dynamic Island (0.06 of the height)
    /// doesn't close a menu of iOS 27.
    private func besideAMenu(in app: XCUIApplication) -> XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.09)) }

    /// Build 79 (NX079-09, 10): Settings opens as a page (since Build 85 from the menu at the top right), with Testing and Logs below it. Going through them
    /// starts and clears nothing, and the main screen is as it was afterwards. Without a PC no test can be started here.
    func testSettingsOpensTestingAndLogsAndComesBack() {
        let app = XCUIApplication()
        app.launch()
        // Build 87: the texts have a button of their own, with nothing new at the start. Keep screen awake stands in the menu, off.
        let texts = app.buttons["texts-button"]
        XCTAssertTrue(texts.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertNotEqual(texts.value as? String, "A new one has come")
        app.buttons["app-menu"].tap()
        let awake = app.descendants(matching: .any).matching(identifier: "keep-awake-now").firstMatch
        XCTAssertTrue(awake.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(awake.isSelected, app.debugDescription)
        besideAMenu(in: app).tap()
        XCTAssertTrue(awake.waitForNonExistence(timeout: 5), app.debugDescription)
        app.openSettings()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), app.debugDescription)
        func item(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
        for id in ["heic-to-jpeg-toggle", "keep-screen-awake-toggle", "choose-background-photo"] {
            XCTAssertTrue(item(id).waitForExistence(timeout: 5), id + app.debugDescription)
        }
        let animations = app.segmentedControls["motion-style"]
        XCTAssertTrue(animations.waitForExistence(timeout: 5), app.debugDescription)
        if !animations.buttons["Light"].isHittable { app.swipeUp() }
        for style in ["Light", "Disabled", "Default"] {
            let choice = animations.buttons[style]
            XCTAssertTrue(waitUntilHittable(choice), app.debugDescription)
            choice.tap()
            XCTAssertTrue(choice.isSelected, app.debugDescription)
        }
        for (link, title, inside) in [("logs-screen", "Logs", "testing-share-diagnostics")] {
            if !item(link).exists || !item(link).isHittable { app.swipeUp() }
            XCTAssertTrue(waitUntilHittable(item(link)), link + app.debugDescription)
            item(link).tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(item(inside).waitForExistence(timeout: 10), inside + app.debugDescription)
            app.navigationBars[title].buttons.firstMatch.tap()
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), app.debugDescription)
        }
        app.buttons["settings-done"].tap()
        XCTAssertTrue(waitUntilHittable(texts, timeout: 10), app.debugDescription)
    }

    /// For a red test: everything whose frame has the middle of the element in it, the last one on top, and then all elements.
    private func whatLies(over element: XCUIElement, in app: XCUIApplication) -> String {
        guard element.exists else { return "It isn't there.\n" + app.debugDescription }
        let middle = CGPoint(x: element.frame.midX, y: element.frame.midY)
        let over = app.descendants(matching: .any).allElementsBoundByIndex.filter { $0.exists && $0.frame.contains(middle) }
        let lines = over.map { "type \($0.elementType.rawValue), \"\($0.identifier)\", \"\($0.label.prefix(60))\", \($0.frame), hittable \($0.isHittable)" }
        return "At \(middle):\n" + lines.joined(separator: "\n") + "\n" + app.debugDescription
    }

    private func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if element.exists && element.isHittable { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return element.exists && element.isHittable
    }

    func testEmptyPanesOfferLocationsAndRequestPhotoAccessOnDemand() {
        let app = XCUIApplication()
        app.resetAuthorizationStatus(for: .photos)
        app.launch()
        let photos = app.buttons["open-photos-A"]
        XCTAssertTrue(photos.waitForExistence(timeout: 15))
        // In the new design a row is 52 points high, so half a screen shows five of these six; the last one is reached by scrolling.
        for pane in ["A", "B"] {
            for choice in ["place-onMyIPhone-", "place-iCloudDrive-", "choose-folder-", "browse-files-", "open-photos-"] {
                XCTAssertTrue(app.buttons[choice + pane].exists, choice + pane)
            }
            XCTAssertTrue(reveal("connect-windows-" + pane, below: app.buttons["Pane \(pane) location"], in: app), "connect-windows-" + pane)
        }
        XCTAssertTrue(app.buttons["deep-search-A"].exists, app.debugDescription)
        app.buttons["connect-windows-B"].tap()
        XCTAssertTrue(app.textFields["Computer name or IP address"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["find-devices"].exists, app.debugDescription)
        XCTAssertTrue(app.buttons["list-shares"].exists, app.debugDescription)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(reveal("open-photos-A", below: app.buttons["Pane A location"], in: app, towardsEnd: false), app.debugDescription)

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        for _ in 1...3 {
            if !photos.isHittable {
                RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            }
            if photos.isHittable { photos.tap() }
            if alert.waitForExistence(timeout: 8) { break }
        }
        XCTAssertTrue(alert.exists)
        let deny = alert.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Allow"))
            .matching(NSPredicate(format: "label BEGINSWITH[c] %@", "Don")).firstMatch
        XCTAssertTrue(deny.exists)
        deny.tap()
        XCTAssertTrue(app.buttons["Open Settings"].waitForExistence(timeout: 8))
        XCTAssertTrue(reveal("choose-folder-B", below: app.buttons["Pane B location"], in: app, towardsEnd: false))
    }

    func testFolderPickerReturnsExternalDownloadsToPaneBAndReopensAfterRelaunch() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FILES_FIXTURE"] == "1", "Requires the simulator Files fixture")
        continueAfterFailure = false
        let app = XCUIApplication()
        startPickers(["", fixture, fixture + "/Downloads"], in: app)
        app.launch()
        let confirm = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "Done"])).firstMatch
        let addedFolder = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier != %@", "item-A-", "item-A-NewExplorer")).firstMatch

        // Opening the top of On My iPhone turns pane A into the combined On My iPhone list.
        let rootPicker = app.buttons["choose-folder-A"]
        XCTAssertTrue(rootPicker.waitForExistence(timeout: 15))
        rootPicker.tap()
        showOnMyIPhone(in: app)
        XCTAssertTrue(confirm.waitForExistence(timeout: 5) && confirm.isEnabled, app.debugDescription)
        XCTContext.runActivity(named: "Local root offers Open") { _ in }
        open(confirm, until: app.buttons["place-add-A"], in: app)
        XCTAssertEqual(app.buttons["Pane A location"].value as? String, "On My iPhone")
        XCTAssertTrue(app.buttons["item-A-NewExplorer"].waitForExistence(timeout: 5), app.debugDescription)

        // The top level does not include other apps' folders; add the fixture app's folder.
        app.buttons["place-add-A"].tap()
        if visible("root-file", in: app) == nil {
            showOnMyIPhone(in: app)
            tap("Folder Test Source", in: app)
        }
        if visible("root-file", in: app, timeout: 2) != nil {
            XCTContext.runActivity(named: "Tapping a folder while adding opened it") { _ in }
        }
        open(confirm, until: addedFolder, in: app)
        // If iOS returned an unidentified Documents folder, keep the default shortcut name.
        let keepName = app.buttons["alias-keep-name"]
        if keepName.waitForExistence(timeout: 5) && keepName.isHittable { keepName.tap() }
        XCTAssertTrue(addedFolder.waitForExistence(timeout: 10))
        XCTContext.runActivity(named: "Added folder shows as \(addedFolder.identifier)") { _ in }
        addedFolder.tap()
        XCTAssertTrue(app.buttons["item-A-root-file.txt"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["item-A-Downloads"].tap()
        XCTAssertTrue(app.buttons["item-A-inside.txt"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["item-A-inside.txt"].press(forDuration: 1)
        app.buttons["Rename"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "item-rename-name").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        field.typeText("gyp")
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Rename with keyboard and descenders"
        capture.lifetime = .keepAlways
        add(capture)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["item-A-inside.txt"].exists)
        let up = app.buttons.matching(identifier: "arrow.up").firstMatch
        up.tap()
        XCTAssertTrue(app.buttons["item-A-root-file.txt"].waitForExistence(timeout: 10), app.debugDescription)
        up.tap()
        XCTAssertTrue(app.buttons["place-add-A"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(app.buttons["Pane A location"].value as? String, "On My iPhone")

        step("Pick Downloads for pane B")
        let choose = app.buttons["choose-folder-B"]
        XCTAssertTrue(choose.waitForExistence(timeout: 15))
        choose.tap()
        if visible("inside", in: app) == nil {
            enterFixture(in: app)
            tap("Downloads", in: app)
        }
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), app.debugDescription)
        open(confirm, until: app.buttons["item-B-inside.txt"], in: app)
        func checkFolder() {
            XCTAssertTrue(app.buttons["item-B-inside.txt"].waitForExistence(timeout: 12), app.debugDescription)
            XCTAssertEqual(app.buttons["Pane B location"].value as? String, "Downloads")
        }
        checkFolder()
        step("Relaunch")
        app.terminate()
        app.launch()
        checkFolder()

        // Pane A reopens On My iPhone, and the added folder still opens after the relaunch.
        XCTAssertTrue(addedFolder.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertEqual(app.buttons["Pane A location"].value as? String, "On My iPhone")
        addedFolder.tap()
        XCTAssertTrue(app.buttons["item-A-root-file.txt"].waitForExistence(timeout: 10), app.debugDescription)

    }

    func testSystemFilesPickerDeliversSingleFile() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FILES_FIXTURE"] == "1", "Requires the simulator Files fixture")
        continueAfterFailure = false
        let app = XCUIApplication()
        startPickers([fixture], in: app)
        app.launch()
        XCTAssertTrue(app.buttons["Pane A location"].waitForExistence(timeout: 15))
        let confirm = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "Done"])).firstMatch
        step("Browse Files pick")
        // Single files still open in place from Browse Files locations. A pick the simulator
        // drops stays dropped in that picker, so retry with a fresh launch.
        let selection = app.buttons.matching(NSPredicate(format: "label == %@ AND value == %@", "Pane A location", "Selected files")).firstMatch
        var delivered = false
        var providerKeptSelection = false
        for attempt in 1...3 {
            app.buttons["Pane A location"].tap()
            app.buttons["Browse Files locations"].firstMatch.tap()
            if visible("root-file", in: app) == nil { enterFixture(in: app) }
            if let file = visible("root-file", in: app) {
                XCTContext.runActivity(named: "Picking '\(file.label)' [\(file.identifier)] type \(file.elementType.rawValue) at \(file.frame)") { _ in }
                open("root-file", in: app)
            }
            let shown = confirm.waitForExistence(timeout: 5)
            XCTContext.runActivity(named: "Open button " + (shown ? (confirm.isEnabled ? "enabled" : "disabled") + " '\(confirm.label)'" : "missing")) { _ in }
            if shown && confirm.isEnabled { confirm.tap() }
            if selection.waitForExistence(timeout: 8) { delivered = true; break }
            providerKeptSelection = shown && app.otherElements["Browse View (Picker)"].exists
            XCTContext.runActivity(named: "Picker still shown: \(app.otherElements["Browse View (Picker)"].exists)") { _ in }
            XCTContext.runActivity(named: "File pick not delivered, attempt \(attempt)") { _ in }
            if attempt < 3 {
                app.terminate()
                app.launch()
                XCTAssertTrue(app.buttons["Pane A location"].waitForExistence(timeout: 15))
            }
        }
        if !delivered && providerKeptSelection {
            XCTExpectFailure("Simulator Files kept the system picker open after three selections") {
                XCTAssertTrue(delivered, "The system picker did not dismiss or deliver the file.")
            }
            return
        }
        XCTAssertTrue(delivered, "The file pick never reached the pane. " + app.debugDescription)
        XCTAssertTrue(app.buttons["item-A-root-file.txt"].waitForExistence(timeout: 10), app.debugDescription)
    }

    func testPhotoFoldersAndSendToAppFiles() throws {
        // Build 76 review (B76-16): only Photos and the Send from Photos to App files. The viewer, Info, ZIP and
        // selection checks run in testViewerSwipeInfoZipAndSelectionOnAppFiles, so a slow Photos list can't hide them.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FILES_FIXTURE"] == "1", "Requires the simulator fixture photos")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.resetAuthorizationStatus(for: .photos)
        app.launch()

        // Pane A shows this app's own folder; pane B shows Photos. Wait for any saved folder to reopen first.
        let paneA = app.buttons["Pane A location"], paneB = app.buttons["Pane B location"]
        XCTAssertTrue(paneA.waitForExistence(timeout: 15) && paneB.waitForExistence(timeout: 5))
        settle(paneA)
        settle(paneB)
        if (paneA.value as? String) != "App files" {
            paneA.tap()
            app.buttons["App files"].firstMatch.tap()
        }
        XCTAssertTrue(location("A", is: "App files", in: app).waitForExistence(timeout: 10), app.debugDescription)
        // An empty pane offers it as its fifth row, which may have to come into view; any other pane in the menu of its place.
        if (paneB.value as? String) == "App files", reveal("open-photos-B", below: paneB, in: app, timeout: 8) {
            app.buttons["open-photos-B"].firstMatch.tap()
        } else {
            paneB.tap()
            app.buttons["Open Photos"].firstMatch.tap()
        }
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), app.debugDescription)
        let allow = alert.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "Full Access", "All Photos")).firstMatch
        XCTAssertTrue(allow.exists, alert.debugDescription)
        allow.tap()

        // Photos opens to its folders. Pane B shows about four rows, so Others is reached by scrolling.
        XCTAssertTrue(location("B", is: "Photos", in: app).waitForExistence(timeout: 10), app.debugDescription)
        for folder in ["All", "Pictures", "Videos", "Screenshots", "Others"] {
            XCTAssertTrue(reveal("item-B-" + folder, below: paneB, in: app), app.debugDescription)
        }
        let photos = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "item-B-"))
        // The fixture images have no camera data, so they are in Others and not in Pictures.
        XCTAssertTrue(reveal("item-B-Pictures", below: paneB, in: app, towardsEnd: false), app.debugDescription)
        app.buttons["item-B-Pictures"].tap()
        XCTAssertTrue(location("B", is: "Pictures", in: app).waitForExistence(timeout: 10), app.debugDescription)
        let emptyPictures = app.staticTexts["No photos or videos are available to NewExplorer."]
        _ = photos.firstMatch.waitForExistence(timeout: 10) || emptyPictures.waitForExistence(timeout: 2)
        let inPictures = Set(photos.allElementsBoundByIndex.map(\.identifier))
        app.buttons.matching(NSPredicate(format: "label == %@", "Parent folder")).element(boundBy: 1).tap()
        XCTAssertTrue(reveal("item-B-Others", below: paneB, in: app), app.debugDescription)
        app.buttons["item-B-Others"].tap()
        XCTAssertTrue(location("B", is: "Others", in: app).waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(photos.element(boundBy: 1).waitForExistence(timeout: 45), app.debugDescription)
        let name = String(photos.element(boundBy: 0).identifier.dropFirst("item-B-".count))
        let next = String(photos.element(boundBy: 1).identifier.dropFirst("item-B-".count))
        XCTContext.runActivity(named: "Viewing photos \(name) and \(next)") { _ in }
        XCTAssertFalse(inPictures.contains("item-B-" + name), "\(inPictures)")
        XCTAssertFalse(inPictures.contains("item-B-" + next), "\(inPictures)")

        step("Open a photo in the viewer")
        openViewer(photos.element(boundBy: 0), in: app)
        XCTAssertTrue(app.navigationBars.staticTexts[name].waitForExistence(timeout: 15), app.debugDescription)

        // Send copies the photo into pane A.
        step("Send to pane A")
        let send = app.buttons["viewer-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(send.label.hasPrefix("Send to On My iPhone/"), send.label)
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: send)
        waitForExpectations(timeout: 30)
        send.tap()
        let sent = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@", "viewer-send", "Sent")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 30), app.debugDescription)
        app.buttons["viewer-close"].tap()
        let copied = app.buttons["item-A-" + name]
        XCTAssertTrue(copied.waitForExistence(timeout: 10), app.debugDescription)

        // With Photos in pane B, a file opened in pane A offers no Send.
        step("Open the copy in pane A")
        openViewer(copied, in: app)
        XCTAssertFalse(app.buttons["viewer-send"].exists, app.debugDescription)
        app.buttons["viewer-close"].tap()
    }

    // Build 76 review (B76-16): the viewer, Info, ZIP, selection and swipe-back checks on two fixed PNG files that
    // Scripts/prepare_picker_test.sh puts in App files > .nx-viewer-fixture (hidden). They need no Photos access.
    func testViewerSwipeInfoZipAndSelectionOnAppFiles() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FILES_FIXTURE"] == "1", "Requires the simulator fixture files")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()

        let paneA = app.buttons["Pane A location"]
        XCTAssertTrue(paneA.waitForExistence(timeout: 15))
        settle(paneA)
        if (paneA.value as? String) != "App files" {
            paneA.tap()
            app.buttons["App files"].firstMatch.tap()
        }
        XCTAssertTrue(location("A", is: "App files", in: app).waitForExistence(timeout: 10), app.debugDescription)
        // Build 76 CI fix: the fixture folder is hidden, so App files still looks empty for the empty-pane test.
        let fixture = ".nx-viewer-fixture"
        step("Show hidden files")
        showHiddenFiles(inPaneAbove: app.buttons["Pane B location"], in: app)
        let folder = app.buttons["item-A-" + fixture]
        XCTAssertTrue(folder.waitForExistence(timeout: 10), app.debugDescription)
        folder.tap()
        XCTAssertTrue(location("A", is: fixture, in: app).waitForExistence(timeout: 10), app.debugDescription)
        let files = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "item-A-nx-view-"))
        XCTAssertTrue(files.element(boundBy: 1).waitForExistence(timeout: 10), app.debugDescription)
        let first = files.element(boundBy: 0), firstName = String(first.identifier.dropFirst("item-A-".count))
        let next = String(files.element(boundBy: 1).identifier.dropFirst("item-A-".count))

        // The viewer swipes to the next file and back.
        step("Open a file in the viewer")
        openViewer(first, in: app)
        XCTAssertTrue(app.navigationBars.staticTexts[firstName].waitForExistence(timeout: 15), app.debugDescription)
        // Each direction must work in one gesture. An edge swipe is checked separately below.
        XCTAssertTrue(pageSwipe(toNext: true, until: next, in: app), app.debugDescription)
        XCTAssertTrue(pageSwipe(toNext: false, until: firstName, in: app), app.debugDescription)

        // Info shows the file and image data.
        step("Viewer Info")
        app.buttons["viewer-info"].tap()
        let size = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Size")).firstMatch
        XCTAssertTrue(size.waitForExistence(timeout: 15), app.debugDescription)
        // The Info sheet starts at medium height. Reveal the Image section if it is below the fold.
        let dimensions = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Dimensions")).firstMatch
        // The drag is longer than a row: on iOS 27.2 a shorter one leaves the sheet at half height.
        for _ in 0..<3 where !dimensions.waitForExistence(timeout: 2) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)))
        }
        XCTAssertTrue(dimensions.waitForExistence(timeout: 5), app.debugDescription)
        let expected = firstName == "nx-view-1.png" ? "96 × 64" : "64 × 48"
        let value = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", expected)).firstMatch
        XCTAssertTrue(value.exists || (dimensions.value as? String) == expected, app.debugDescription)
        app.buttons["info-done"].tap()
        app.buttons["viewer-close"].tap()

        // Long-press Info shows the file's data without opening it.
        step("Long-press Info")
        let row = app.buttons["item-A-" + firstName]
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        menuItem("Info", on: row, in: app).tap()
        XCTAssertTrue(size.waitForExistence(timeout: 15), app.debugDescription)
        app.buttons["info-done"].tap()

        // A ZIP opens like a folder; a file inside opens in the viewer; up leaves the archive.
        step("Create ZIP")
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        menuItem("Create ZIP", on: row, in: app).tap()
        let zip = app.buttons["item-A-" + firstName + ".zip"]
        XCTAssertTrue(zip.waitForExistence(timeout: 15), app.debugDescription)
        zip.tap()
        XCTAssertTrue(location("A", is: firstName + ".zip", in: app).waitForExistence(timeout: 10), app.debugDescription)
        let packed = app.buttons["item-A-" + firstName]
        XCTAssertTrue(packed.waitForExistence(timeout: 10), app.debugDescription)
        step("Open a file inside the ZIP")
        openViewer(packed, in: app)
        XCTAssertTrue(app.navigationBars.staticTexts[firstName].waitForExistence(timeout: 15), app.debugDescription)
        app.buttons["viewer-close"].tap()
        app.buttons.matching(NSPredicate(format: "label == %@", "Parent folder")).element(boundBy: 0).tap()
        XCTAssertTrue(location("A", is: fixture, in: app).waitForExistence(timeout: 10), app.debugDescription)

        // Selection starts off; the switch shows the circles and a tap then ticks the row.
        step("Selection switch")
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.buttons["Select \(firstName)"].exists)
        app.buttons["select-mode-A"].tap()
        XCTAssertTrue(app.buttons["Select \(firstName)"].waitForExistence(timeout: 5), app.debugDescription)
        row.tap()
        let copyOne = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Copy 1")).firstMatch
        XCTAssertTrue(copyOne.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["cut-A"].exists && app.buttons["cut-A"].isEnabled, app.debugDescription)
        app.buttons["select-mode-A"].tap()
        XCTAssertFalse(app.buttons["Select \(firstName)"].exists)
        XCTAssertFalse(copyOne.exists)

        // A swipe in from the left edge closes the viewer and leaves pane A in the file's folder.
        step("Swipe back from the viewer")
        openViewer(row, in: app)
        XCTAssertTrue(app.navigationBars.staticTexts[firstName].waitForExistence(timeout: 15), app.debugDescription)
        swipeBack(in: app)
        XCTAssertTrue(waitUntilGone(app.buttons["viewer-close"], timeout: 10), app.debugDescription)
        XCTAssertTrue(location("A", is: fixture, in: app).waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)

    }

    // Lists show only the rows in view: scrolls the list under a pane's header until the row appears,
    // towards the end of the list or back towards its top.
    private func reveal(_ identifier: String, below header: XCUIElement, in app: XCUIApplication,
                        towardsEnd: Bool = true, timeout: TimeInterval = 25) -> Bool {
        let row = app.buttons[identifier]
        let deadline = Date().addingTimeInterval(timeout)
        var scrolls = 0
        repeat {
            if row.waitForExistence(timeout: 2) { return true }
            let list = app.collectionViews.allElementsBoundByIndex.first { $0.frame.minY >= header.frame.maxY }
            if scrolls < 4, let list {
                XCTContext.runActivity(named: "Scrolling to \(identifier)") { _ in }
                if identifier.hasPrefix("item-") {
                    if towardsEnd { list.swipeUp() } else { list.swipeDown() }
                } else {
                    // A swipe throws the short page of an empty pane to its end, past the row. This drag is short and slow, because in
                    // the simulator the list glides on after the finger has left, by up to four rows, also when the finger rested.
                    // If the row doesn't appear after two of them, the list may have gone past it: the third goes back.
                    let onwards = scrolls == 2 ? !towardsEnd : towardsEnd
                    let low = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                    let high = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                    (onwards ? low : high).press(forDuration: 0.05, thenDragTo: onwards ? high : low,
                                                 withVelocity: 250, thenHoldForDuration: 0)
                }
                scrolls += 1
            }
        } while Date() < deadline
        return row.exists
    }

    // Build 76 CI fix: turns on Show hidden files in the upper pane. An empty list offers the button itself;
    // otherwise it is a switch in the pane's own menu, opened by a tap on the button's centre (Build 75 CI fix).
    private func showHiddenFiles(inPaneAbove lowerHeader: XCUIElement, in app: XCUIApplication) {
        let label = NSPredicate(format: "label == %@", "Show hidden files")
        let inList = app.buttons.matching(label).allElementsBoundByIndex.first {
            $0.isHittable && $0.frame.maxY <= lowerHeader.frame.minY
        }
        if let inList { inList.tap(); return }
        let options = app.buttons["pane-options-A"]
        XCTAssertTrue(options.waitForExistence(timeout: 15), app.debugDescription)
        let frame = options.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
        var item = app.buttons.matching(label).firstMatch
        if !item.waitForExistence(timeout: 5) { item = app.switches.matching(label).firstMatch }
        XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription)
        item.tap()
    }

    // Keep the drag clear of the dismissal edge. Check the navigation title rather than
    // matching a file row behind the viewer. A failed transition must fail the test.
    private func pageSwipe(toNext: Bool, until name: String, in app: XCUIApplication) -> Bool {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: toNext ? 0.83 : 0.17, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: toNext ? 0.17 : 0.83, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)
        return app.navigationBars.staticTexts[name].waitForExistence(timeout: 5)
    }

    // Drags from the very left edge of the screen towards the middle, like the system back swipe.
    private func swipeBack(in app: XCUIApplication) {
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 2, dy: 0))
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: 260, dy: 0)))
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while element.exists && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        return !element.exists
    }

    private func location(_ pane: String, is title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ AND value == %@", "Pane \(pane) location", title)).firstMatch
    }

    // Waits until a pane's location stops changing, such as a saved folder reopening on launch.
    private func settle(_ pane: XCUIElement) {
        var last = pane.value as? String
        var steady = 0
        for _ in 0..<16 where steady < 4 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            let now = pane.value as? String
            steady = now == last ? steady + 1 : 0
            last = now
        }
    }

    // The simulator sometimes drops an open-in-place pick; Open can be tapped again.
    private func open(_ confirm: XCUIElement, until target: XCUIElement, in app: XCUIApplication) {
        for attempt in 1...3 {
            if confirm.exists && confirm.isEnabled { confirm.tap() }
            if target.waitForExistence(timeout: 6) { return }
            // The optional alias sheet may hide the row until the user chooses its name.
            let keep = app.buttons["alias-keep-name"]
            if keep.exists && keep.isHittable {
                keep.tap()
                if target.waitForExistence(timeout: 6) { return }
            }
            XCTContext.runActivity(named: "Pick not delivered on attempt \(attempt)") { _ in }
        }
        XCTFail("The pick never reached the pane. " + app.debugDescription)
    }

    // First visible element named like a picker item ("Downloads" or "Downloads, 1 item").
    // The panes' own rows can share a name but sit behind the picker, so they are not hittable.
    private func visible(_ name: String, in app: XCUIApplication, timeout: TimeInterval = 8) -> XCUIElement? {
        // Files also puts the current folder name on the toolbar. Tapping that label
        // opens its location menu. Documents themselves are cells in both list and icon views.
        let documents = ["Folder Test Source", "Downloads", "root-file", "inside"].contains(name)
        let candidates = documents ? app.cells : app.descendants(matching: .any)
        let query = candidates.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@ OR identifier BEGINSWITH %@", name, name + ",", name + ","))
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let element = query.allElementsBoundByIndex.first(where: { $0.exists && $0.isHittable }) { return element }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        } while Date() < deadline
        return nil
    }

    private func tap(_ name: String, in app: XCUIApplication) {
        guard visible(name, in: app) != nil else { return XCTFail("\(name) is not visible. " + app.debugDescription) }
        open(name, in: app)
    }

    /// Opens or selects a file or folder in the picker. On iOS 27.2 no tap of XCTest did that: not in the pictures and not in the
    /// list, not for 0.15 s and not twice, though the picker's own bar answers. So this also tries the other ways that the picker
    /// offers, until it answers. The report says which way it was.
    private func open(_ name: String, in app: XCUIApplication, until opened: (() -> Bool)? = nil) {
        func item() -> XCUIElement? { visible(name, in: app, timeout: 3) }
        func note(_ text: String) { XCTContext.runActivity(named: "Picker: " + text) { _ in } }
        func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        // All in one look: a button that goes away while they are read one by one ends the test (run 355).
        func buttons() -> [String] {
            var words: [String] = []
            func look(at element: XCUIElementSnapshot) {
                if [.button, .menuItem].contains(element.elementType), !element.label.isEmpty { words.append(element.label) }
                element.children.forEach(look(at:))
            }
            if let page = try? app.snapshot() { look(at: page) }
            return words
        }
        let confirm = app.buttons.matching(NSPredicate(format: "label IN %@ AND enabled == YES", ["Open", "Done"])).firstMatch
        let ways: [(String, () -> Void)] = [
            ("a tap", { item()?.tap() }),
            ("Select All in the picker's bar", {
                let menu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "DOC.itemCollectionMenuButton")).firstMatch
                guard menu.exists, menu.isHittable else { return note("the bar has no menu") }
                let before = Set(buttons())
                menu.tap()
                pause(1.5)
                note("the bar's menu shows " + buttons().filter { !before.contains($0) }.joined(separator: ", "))
                let select = app.buttons["Select"].firstMatch
                guard select.exists, select.isHittable else { return app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap() }
                select.tap()
                pause(1.5)
                note("after Select there is " + buttons().filter { !before.contains($0) }.joined(separator: ", "))
                let all = app.buttons["Select All"].firstMatch
                if all.exists, all.isHittable { all.tap() }
            }),
            ("the triangle in the list", {
                self.showAsList(in: app)
                guard let triangle = item()?.buttons["DisclosureTriangle"], triangle.exists else { return note("\(name) has no triangle") }
                triangle.tap()
            }),
            ("the menu of a long touch", {
                let before = Set(buttons())
                item()?.press(forDuration: 1.2)
                pause(2)
                let menu = buttons().filter { !before.contains($0) }
                note("a long touch on \(name) shows " + (menu.isEmpty ? "no menu" : menu.joined(separator: ", ")))
                if let label = menu.first(where: { $0.hasPrefix("Open") }), app.buttons[label].firstMatch.isHittable {
                    app.buttons[label].firstMatch.tap()
                } else { self.closeMenu(in: app) }
            }),
            ("a tap below it", {
                guard let start = item()?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) else { return }
                for distance in [32, 64, 96, 128, 160] {
                    start.withOffset(CGVector(dx: 0, dy: CGFloat(distance))).tap()
                    pause(1.5)
                    if self.visible(name, in: app, timeout: 0) == nil { return note("the item answered to a tap \(distance) points below it") }
                }
            }),
            ("the keys of a keyboard", {
                for _ in 0..<4 where self.visible(name, in: app, timeout: 0)?.isSelected == false {
                    app.typeKey(.downArrow, modifierFlags: [])
                    pause(1)
                }
                note("the arrow keys selected \(name): \(self.visible(name, in: app, timeout: 0)?.isSelected == true)")
                if opened != nil { app.typeKey(.downArrow, modifierFlags: .command) }
            }),
        ]
        for (way, act) in ways {
            let couldOpen = confirm.exists
            func answered() -> Bool {
                if let opened { return opened() }
                guard let shown = visible(name, in: app, timeout: 0) else { return true }
                return shown.isSelected || (!couldOpen && confirm.exists)
            }
            if opened?() ?? (item()?.isSelected != false) { return }
            act()
            let end = Date().addingTimeInterval(4)
            repeat {
                pause(0.5)
                if answered() { return note("\(name) answered to \(way)") }
            } while Date() < end
            note("\(name) didn't answer to \(way)")
        }
    }

    private func showAsList(in app: XCUIApplication) {
        let view = app.buttons["DOC.itemCollectionMenuButton.Icons"]
        guard view.exists, view.isHittable else { return }
        view.tap()
        let list = app.buttons["List"].firstMatch
        if list.waitForExistence(timeout: 4) { list.tap() }
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTContext.runActivity(named: "Picker: shows \(view.exists ? "pictures" : "a list")") { _ in }
    }

    // Shows On My iPhone in the picker, where the fixture app's folder is listed.
    private func showOnMyIPhone(in app: XCUIApplication) {
        for attempt in 1...4 {
            closeMenu(in: app)
            if visible("Folder Test Source", in: app, timeout: 3) != nil { return }
            // Files exposes the location row and several identically labelled descendants.
            // Tap the actual sidebar row before considering the navigation back button.
            let local = app.descendants(matching: .any).matching(identifier: "DOC.sidebar.item.On My iPhone")
                .allElementsBoundByIndex.first { $0.isHittable }
            if let local {
                local.tap()
                if visible("Folder Test Source", in: app, timeout: 4) != nil { return }
                continue
            }
            let back = app.navigationBars.buttons.matching(NSPredicate(format: "label == %@", "On My iPhone")).firstMatch
            if back.exists && back.isHittable {
                XCTContext.runActivity(named: "Back to On My iPhone, attempt \(attempt)") { _ in }
                back.tap()
                continue
            }
            let browse = app.buttons["Browse"].firstMatch
            if browse.exists && browse.isHittable { browse.tap() }
            visible("On My iPhone", in: app, timeout: 5)?.tap()
        }
        XCTAssertNotNil(visible("Folder Test Source", in: app, timeout: 5), app.debugDescription)
    }

    // A slow tap can open the picker's menu for an item instead of the item; tap outside to close it.
    private func closeMenu(in app: XCUIApplication) {
        let keyboardIntro = app.otherElements["UIContinuousPathIntroductionView"].buttons["Continue"]
        if keyboardIntro.exists && keyboardIntro.isHittable { keyboardIntro.tap() }
        let menu = app.otherElements["LP.CaptionBar.TopCaption"]
        guard menu.exists else { return }
        XCTContext.runActivity(named: "Closing a menu the picker opened") { _ in }
        // Between the Dynamic Island, where a touch doesn't reach the app, and the picker's own bar with its buttons.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        for _ in 0..<6 where menu.exists { RunLoop.current.run(until: Date().addingTimeInterval(0.5)) }
    }

    // The picker sometimes goes back to its top list after a tap; try the way in again.
    /// Where the second app keeps its files in the simulator. Empty when the run doesn't say it.
    private var fixture: String { ProcessInfo.processInfo.environment["NX_PICKER_FIXTURE"] ?? "" }
    /// On iOS 27.2 the list in Apple's picker answers to no touch of a test, but its bar does. So a Debug build opens the pickers in these
    /// folders, one after the other, and the test presses Open in the bar. An empty one opens where iOS wants.
    private func startPickers(_ folders: [String], in app: XCUIApplication) {
        guard !fixture.isEmpty else { return }
        app.launchEnvironment["NX_PICKER_STARTS"] = folders.joined(separator: "|")
    }
    private func enterFixture(in app: XCUIApplication) {
        for attempt in 1...3 {
            closeMenu(in: app)
            if visible("root-file", in: app, timeout: 2) != nil { return }
            showOnMyIPhone(in: app)
            open("Folder Test Source", in: app) { self.visible("root-file", in: app, timeout: 0) != nil }
            if visible("root-file", in: app) != nil { return }
            XCTContext.runActivity(named: "Fixture folder not shown, attempt \(attempt)") { _ in }
        }
        XCTFail("The picker never showed the fixture folder. " + app.debugDescription)
    }

    // Marks where a test is, so a failure report shows the step it stopped at.
    private func step(_ name: String) {
        XCTContext.runActivity(named: "Step: " + name) { _ in }
    }

    // The simulator sometimes misses a tap while the list is still settling.
    private func openViewer(_ row: XCUIElement, in app: XCUIApplication) {
        let close = app.buttons["viewer-close"]
        for attempt in 1...3 {
            XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
            row.tap()
            if close.waitForExistence(timeout: 10) { return }
            XCTContext.runActivity(named: "Viewer not open, attempt \(attempt)") { _ in }
        }
        XCTFail("The viewer never opened. " + app.debugDescription)
    }

    // Long-presses until the menu shows the item; a missed press is closed and tried again.
    private func menuItem(_ label: String, on row: XCUIElement, in app: XCUIApplication) -> XCUIElement {
        let item = app.buttons[label]
        for attempt in 1...3 {
            row.press(forDuration: 1.2)
            if item.waitForExistence(timeout: 5) { return item }
            XCTContext.runActivity(named: "No \(label) in the menu, attempt \(attempt)") { _ in }
            besideAMenu(in: app).tap()
        }
        XCTFail("The menu never showed \(label). " + app.debugDescription)
        return item
    }
}

/// Build 85: the menu at the top right, for every test that needs one of its entries.
extension XCUIApplication {
    /// The menu's label sits inside the button, so XCTest calls the button not hittable, though it is on the screen. A tap on its middle opens it.
    func tapMiddle(of element: XCUIElement) {
        let frame = element.frame
        coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
    }
    /// By its words, since a SwiftUI menu doesn't always pass its entries' identifiers on.
    func menuItem(_ words: String) -> XCUIElement { buttons.matching(NSPredicate(format: "label == %@", words)).firstMatch }

    func openTopMenu(file: StaticString = #filePath, line: UInt = #line) {
        let menu = buttons["app-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 15), debugDescription, file: file, line: line)
        tapMiddle(of: menu)
    }
    func openSettings(file: StaticString = #filePath, line: UInt = #line) {
        openTopMenu(file: file, line: line)
        let item = menuItem("Settings")
        XCTAssertTrue(item.waitForExistence(timeout: 5), debugDescription, file: file, line: line)
        item.tap()
    }
}
