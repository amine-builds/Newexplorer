import UIKit
import XCTest

/// The pictures of every screen: light and dark, portrait and landscape. Three jobs of their own run this class on an iPhone
/// 17 Pro Max, each a part of it (.github/workflows/simulator.yml). Scripts/check_screen_tour.py divides it, looks for missing
/// pictures and makes the overviews; the class isn't part of the other tests. Every state is opened as a finger opens it.
/// What the simulator can't reach comes from App/DebugScreens.swift, with the files of Scripts/make_screen_files.py.
///
/// The text of a state's name is the name of its pictures, so each name stands here once and whole.
final class ScreenTourTests: XCTestCase {
    private struct Look {
        let name: String
        let appearance: XCUIDevice.Appearance
        let direction: UIDeviceOrientation
    }
    private static let looks = [
        Look(name: "light-portrait", appearance: .light, direction: .portrait),
        Look(name: "dark-portrait", appearance: .dark, direction: .portrait),
        Look(name: "dark-landscape", appearance: .dark, direction: .landscapeLeft),
        Look(name: "light-landscape", appearance: .light, direction: .landscapeLeft),
    ]
    private static func setting(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name].flatMap { $0.isEmpty ? nil : $0 }
    }
    private static let folder = setting("NX_SCREENS_DIR").map { URL(fileURLWithPath: $0, isDirectory: true) }

    private var app = XCUIApplication()

    override func setUp() {
        super.setUp()
        continueAfterFailure = true
        _ = Self.start
    }
    override func tearDown() {
        app.terminate()
        look(Self.looks[0])
        super.tearDown()
    }

    // MARK: One state

    private struct NotThere: Error { let what: String }
    /// A way to a state inside the running app. A type of its own, so that the steps after `shoot(…)` stay the steps.
    private struct Go {
        let steps: () throws -> Void
        init(_ steps: @escaping () throws -> Void) { self.steps = steps }
    }

    /// After this the tour opens nothing more, so that it ends by itself before the job's time is over, with a list of what
    /// is missing.
    private static let start = Date(), limit: TimeInterval = 150 * 60, states = Int(setting("NX_SCREEN_STATES") ?? "") ?? 200
    private static var shot = 0
    private static var spent: TimeInterval { Date().timeIntervalSince(start) }
    /// What the app was started with, while it still shows the state before.
    private var standing: String?

    /// Starts the app for a state, opens it with `steps` and takes its four pictures. The screen stays open while the
    /// appearance and the direction change; what iOS closes by itself then (a menu) is opened again with `again`.
    /// `going` saves a start of the app: it leads from the state before to this one.
    private func shoot(_ name: String, _ screen: String, until ready: @escaping () -> Bool, going: Go? = nil, again: Go? = nil,
                       steps: () throws -> Void = {}) {
        Self.shot += 1
        guard Self.spent < Self.limit else { return note("open", name, "no time left") }
        defer { clearQuestion(name) }
        let begun = Date()
        var checking: TimeInterval = 0
        reading = 0
        // The pictures come first: Apple's check runs while the tour is in time, and on the dark picture too when it has
        // time to spare. The list names the states without a check.
        let share = Self.limit * Double(Self.shot) / Double(Self.states)
        let early = Self.spent <= 0.7 * share, inTime = Self.spent <= 0.95 * share
        look(Self.looks[0])
        var opened = standing == screen && goOn(going, ready)
        standing = nil
        for attempt in 1...2 where !opened {
            look(Self.looks[0])
            opened = open(name, screen, ready, steps, attempt)
        }
        guard opened else { return }
        let opening = Date().timeIntervalSince(begun)
        // A question or a menu keeps the colours it was opened with. So that its dark pictures show what a person sees who uses
        // the dark look, it is opened anew after the change, upright, and both light pictures come first.
        var light = 0.0
        let anew = ["35-", "36-", "37-"].contains(where: name.hasPrefix) || name == "24-info-copy-menu"
        for one in anew ? [Self.looks[0], Self.looks[3], Self.looks[1], Self.looks[2]] : Self.looks {
            look(one)
            if anew, one.name == Self.looks[1].name {
                if !open(name, screen, ready, steps, 3), !open(name, screen, ready, steps, 4) { break }
            } else if !wait(2, ready), !goOn(again, ready), !open(name, screen, ready, steps, 3) { continue }
            pause(0.4)
            save(name + "_" + one.name)
            if one.name == Self.looks[0].name { light = brightness }
            // On a busy Mac the screen can still show the light look, as 33-gcode-code did in run 356. The list is checked the same way.
            for _ in 0..<3 where one.name == Self.looks[1].name && light > 60 && brightness > light - 15 {
                pause(2)
                save(name + "_" + one.name)
            }
            guard one.direction == .portrait, one.appearance == .light ? inTime : early else { continue }
            let from = Date()
            audit(name + "_" + one.name)
            checking += Date().timeIntervalSince(from)
        }
        standing = screen
        if !inTime { note("audit", name, "no time left for it") }
        note("time", name, String(format: "%.0f s to open, %.0f s for Apple's check (%.0f s to read what it found), %.0f s in all",
                                  opening, checking, reading, Date().timeIntervalSince(begun)))
    }

    private func goOn(_ way: Go?, _ ready: () -> Bool) -> Bool {
        guard let way, (try? way.steps()) != nil, wait(6, ready) else { return false }
        pause(0.8)
        return true
    }

    private func open(_ name: String, _ screen: String, _ ready: () -> Bool, _ steps: () throws -> Void, _ attempt: Int) -> Bool {
        launch(screen)
        do { try steps() } catch {
            note("open", name, "try \(attempt): " + ((error as? NotThere).map { "“\($0.what)” isn’t there" } ?? "\(error)") + shown())
            save("failed-\(name)-\(attempt)")
            return false
        }
        if wait(12, ready) { pause(0.8); return true }
        note("open", name, "try \(attempt): the screen didn’t show" + shown())
        save("failed-\(name)-\(attempt)")
        return false
    }

    /// What the screen shows instead, for the list: titles, texts and buttons, from the front to the back.
    private func shown() -> String {
        guard let page = try? app.snapshot() else { return "" }
        let kinds: Set<XCUIElement.ElementType> = [.navigationBar, .alert, .staticText, .button, .textField]
        var words: [String] = []
        func look(at element: XCUIElementSnapshot) {
            let name = element.label.isEmpty || element.identifier.isEmpty ? element.label + element.identifier
                : element.label.prefix(60) + " [" + element.identifier + "]"
            if kinds.contains(element.elementType), !name.isEmpty, page.frame.intersects(element.frame), words.last != name { words.append(name) }
            element.children.forEach(look(at:))
        }
        look(at: page)
        return ". It shows: " + String(words.reversed().map { $0.prefix(90) }.joined(separator: " / ").prefix(1_500))
    }

    /// A question of iOS itself stays on the screen when the app is closed. It must not cover the next state as well.
    private func clearQuestion(_ state: String) {
        let question = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        guard question.exists else { return }
        note("question", state, "iOS asked: " + question.label)
        let no = question.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ OR label IN %@", "Don", ["Not Now", "Cancel"])).firstMatch
        (no.exists ? no : question.buttons.firstMatch).tap()
        pause(0.5)
    }

    private func launch(_ screen: String) {
        app.terminate()
        app = XCUIApplication()
        app.launchEnvironment["NX_SCREEN"] = screen
        for (key, value) in [("NX_SCREEN_FILES", Self.setting("NX_SCREEN_FILES")), ("NX_SCREEN_PC", Self.setting("NX_WEBDAV_PORT").map { "http://127.0.0.1:" + $0 }),
                             ("NX_SCREEN_TOKEN", Self.setting("NX_WEBDAV_TOKEN"))] {
            if let value { app.launchEnvironment[key] = value }
        }
        app.launch()
        _ = app.buttons["view-mode"].waitForExistence(timeout: 20)
        pause(0.5)
    }

    private func look(_ one: Look) {
        let device = XCUIDevice.shared
        change(to: one.appearance)
        if device.orientation != one.direction {
            device.orientation = one.direction
            pause(1.4)
        }
    }

    /// What the simulator shows, "light" or "dark".
    private static var appearance = "light"
    /// Light or dark. On iOS 27.2 XCUIDevice.appearance changes nothing when xcodebuild runs the tests: every dark picture of
    /// run 354 was a light one. So the Mac switches the simulator: the tour writes the word into a file and waits for the
    /// answer in a second one. Without that folder XCUIDevice has to do.
    private func change(to appearance: XCUIDevice.Appearance) {
        guard let folder = Self.setting("NX_LOOK_DIR").map({ URL(fileURLWithPath: $0, isDirectory: true) }) else {
            guard XCUIDevice.shared.appearance != appearance else { return }
            XCUIDevice.shared.appearance = appearance
            return pause(0.8)
        }
        let word = appearance == .dark ? "dark" : "light", answer = folder.appendingPathComponent("is")
        guard Self.appearance != word else { return }
        try? word.write(to: folder.appendingPathComponent("want"), atomically: true, encoding: .utf8)
        if wait(20, { (try? String(contentsOf: answer, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == word }) {
            Self.appearance = word
        } else {
            note("look", word, "the Mac didn’t switch the simulator")
        }
        pause(0.8)
    }

    // MARK: Pictures and lists

    /// How bright the last picture is, from 0 to 255.
    private var brightness = 0.0
    private func measure(_ picture: UIImage) {
        let side = 40
        guard let image = picture.cgImage, let small = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                                                 space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
        small.interpolationQuality = .medium
        small.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = small.data else { return }
        let sum = UnsafeRawBufferPointer(start: data, count: side * side).reduce(0) { $0 + Int($1) }
        brightness = Double(sum) / Double(side * side)
    }

    /// The screen as a person sees it, upright, large enough for the smallest text.
    private func save(_ name: String) {
        autoreleasepool {
            let shot = XCUIScreen.main.screenshot().image
            measure(shot)
            let sideways = XCUIDevice.shared.orientation.isLandscape && shot.size.width < shot.size.height
            let scale = 1_912 / max(shot.size.width, shot.size.height)
            let drawn = CGSize(width: (shot.size.width * scale).rounded(), height: (shot.size.height * scale).rounded())
            let size = sideways ? CGSize(width: drawn.height, height: drawn.width) : drawn
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let data = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { context in
                if sideways {
                    context.cgContext.translateBy(x: 0, y: size.height)
                    context.cgContext.rotate(by: -.pi / 2)
                }
                shot.draw(in: CGRect(origin: .zero, size: drawn))
            }
            keep(data, name + ".jpg")
        }
    }

    private func keep(_ data: Data, _ name: String) {
        if let folder = Self.folder {
            do { try data.write(to: folder.appendingPathComponent(name)); return }
            catch { print("NX-SCREENS couldn’t write \(name): \(error.localizedDescription)") }
        }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: name.hasSuffix(".jpg") ? "public.jpeg" : "public.plain-text")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// One line in list.txt, which the workflow prints: what didn't open and what Apple's check says.
    private func note(_ kind: String, _ state: String, _ text: String) {
        let line = [kind, state, text.replacingOccurrences(of: "\n", with: " ")].joined(separator: " | ")
        print("NX-SCREENS " + line)
        guard let file = Self.folder?.appendingPathComponent("list.txt") else { return }
        let old = (try? Data(contentsOf: file)) ?? Data()
        try? (old + Data((line + "\n").utf8)).write(to: file)
    }

    private var reading: TimeInterval = 0
    private func audit(_ state: String) {
        do {
            try app.performAccessibilityAudit(for: [.contrast, .textClipped]) { [weak self] issue in
                let from = Date()
                defer { self?.reading += Date().timeIntervalSince(from) }
                var what = "no element"
                if let element = try? issue.element?.snapshot() {
                    let frame = element.frame
                    let place = "\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))"
                    what = "“" + String(element.label.prefix(80)) + "” " + String(element.identifier.prefix(60)) + " at " + place
                }
                self?.note(issue.auditType == .contrast ? "contrast" : "clipped", state, issue.compactDescription + " | " + what)
                return true
            }
        } catch { note("audit", state, "didn’t run: \(error.localizedDescription)") }
    }

    // MARK: What a finger does

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    private func wait(_ seconds: TimeInterval, _ ready: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if ready() { return true }
            pause(0.25)
        } while Date() < end
        return ready()
    }

    private func item(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@", id)).firstMatch
    }
    private func button(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }
    private func button(starting label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
    }
    /// By its words alone, for what iOS doesn't list as a button with the app's own name.
    private func named(_ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }
    private func text(_ part: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch
    }
    private func row(_ name: String, _ pane: String = "A") -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@", "item-" + pane + "-" + name)).firstMatch
    }
    /// A text field by the words that stand in it while it is empty.
    private func field(_ hint: String) -> XCUIElement {
        let kinds: [XCUIElement.ElementType] = [.textField, .textView, .secureTextField]
        return app.descendants(matching: .any).matching(NSPredicate(format: "elementType IN %@ AND (placeholderValue == %@ OR label == %@ OR value == %@)",
                                                                    kinds.map { NSNumber(value: $0.rawValue) }, hint, hint, hint)).firstMatch
    }
    private func bar(_ title: String) -> () -> Bool { { [unowned self] in app.navigationBars[title].exists } }

    /// Taps the middle of an element: XCTest calls a SwiftUI menu's button not hittable, though a finger opens it.
    private func tap(_ any: XCUIElement, _ what: String, timeout: TimeInterval = 10) throws {
        let element = any.firstMatch
        guard element.waitForExistence(timeout: timeout) else { throw NotThere(what: what) }
        _ = wait(1.5) { element.isHittable }
        if element.isHittable { element.tap() } else { point(element).tap() }
        pause(0.5)
    }
    private func point(_ element: XCUIElement, dx: CGFloat = 0.5, dy: CGFloat = 0.5) -> XCUICoordinate {
        let frame = element.frame
        return app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.minX + frame.width * dx, dy: frame.minY + frame.height * dy))
    }
    private func at(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
    }
    /// Moves the page in front by most of its height until the element can be tapped.
    private func scroll(to any: XCUIElement, _ what: String, times: Int = 12) throws {
        let element = any.firstMatch
        for _ in 0..<times {
            if element.exists, element.isHittable { pause(0.4); return }
            let low: CGFloat = keyboard() ? 0.48 : 0.72
            at(0.5, low).press(forDuration: 0.05, thenDragTo: at(0.5, low - 0.3))
            pause(0.3)
        }
        guard element.exists else { throw NotThere(what: what) }
    }
    private func scroll(times: Int) {
        for _ in 0..<times {
            let low: CGFloat = keyboard() ? 0.48 : 0.75
            at(0.5, low).press(forDuration: 0.05, thenDragTo: at(0.5, low - 0.35))
        }
        pause(0.8)
    }
    private func type(_ words: String, into field: XCUIElement, _ what: String) throws {
        try tap(field, what)
        field.typeText(words)
        pause(0.4)
    }
    private func options(_ pane: String = "A") throws { try tap(app.buttons["pane-options-" + pane], "pane options") }
    /// A menu that is taller than the screen allows scrolls, so its item may have to come into view first.
    private func choose(_ label: String) throws {
        let item = button(label)
        guard item.waitForExistence(timeout: 10) else { throw NotThere(what: label) }
        let listed = app.collectionViews.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch.exists
        for _ in 0..<3 where listed && !wait(1, { item.isHittable }) {
            let x = item.frame.midX, height = app.frame.height
            let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: height * 0.55))
            from.press(forDuration: 0.01, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -height * 0.3)), withVelocity: .fast, thenHoldForDuration: 0)
            pause(0.8)
        }
        try tap(item, label)
    }
    /// Closes a menu or a question: the app's name in the top bar, which is no button.
    private func beside() {
        at(0.25, 0.09).tap()
        pause(0.6)
    }
    private func places(_ pane: String = "A") throws { try tap(app.buttons["Pane \(pane) location"], "places") }
    private func tick(_ names: [String], _ pane: String = "A") throws {
        try tap(app.buttons["select-mode-" + pane], "select")
        for name in names { try tap(row(name, pane), name) }
    }
    private func settings(_ page: String? = nil) throws {
        try tap(app.buttons["settings-button"], "settings")
        if let page {
            try scroll(to: item(page), page)
            try tap(item(page), page)
            pause(0.8)
        }
    }
    private func alert(_ title: String) -> () -> Bool {
        { [unowned self] in app.alerts.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch.exists }
    }
    private func keyboard() -> Bool { app.keyboards.firstMatch.exists }
    /// iOS shows the keyboard with a message that has a field. Where it doesn't, or after a turn, a tap in the field does.
    private func field() throws {
        let first = app.alerts.firstMatch
        guard first.waitForExistence(timeout: 6) else { throw NotThere(what: "the message") }
        pause(0.8)
        if !keyboard() { try tap(first.textFields.firstMatch.exists ? first.textFields.firstMatch : first.secureTextFields.firstMatch, "the field") }
    }
    private var turned: Go { Go { [unowned self] in try field() } }

    private static let long = "Drawing of the bracket for the workshop shelf, third version with rounded corners and longer slots (final)"
    private static let three = ["A.txt", "Annual overview of all measurements in the workshop including the corrections from the second half of the year.pdf",
                                "Backup of the settings of the printer before the update to the new version of its software.zip"]
    private static let asked = [long + ".txt", "Drawing.txt", "Letter.txt"]
    private static let otherSide = "Questions, the other side"

    // MARK: The main screen

    func test01PanesAndTabs() {
        shoot("01-panes-long-names", "left=Long names;right=Long names", until: { [unowned self] in row("A.txt").exists && row("A.txt", "B").exists })
        shoot("01-panes-empty", "empty", until: { [unowned self] in app.buttons["open-photos-A"].exists })
        shoot("02-tabs-first", "tabs=0;left=Long names;right=Questions", until: { [unowned self] in row("A.txt").exists })
        shoot("02-tabs-second", "tabs=1;left=Long names;right=Questions", until: { [unowned self] in row("Letter.txt", "B").exists })
        shoot("02-tabs-third", "tabs=2;third=Compare A;left=Long names;right=Questions", until: { [unowned self] in app.buttons["select-mode-3"].exists })
    }

    func test03Pane() {
        let ticked = { [unowned self] in app.buttons["copy-A"].label.contains("3") }
        shoot("03-ticked-list", "tabs=0;left=Long names", until: ticked) { [unowned self] in try tick(Self.three) }
        shoot("03-ticked-grid", "tabs=0;left=Long names;grid=3", until: ticked) { [unowned self] in try tick(Self.three) }
        shoot("03-ticked-list-pane", "left=Long names;right=Questions", until: { [unowned self] in app.buttons["copy-A"].label.contains("1") }) { [unowned self] in
            try tick(["A.txt"])
        }
        shoot("03-grid-2", "left=Long names;right=Viewer/Pictures;grid=2", until: { [unowned self] in row("A.txt").exists })
        shoot("03-grid-6", "left=Long names;right=Viewer/Pictures;grid=6", until: { [unowned self] in row("A.txt").exists })
        shoot("03-on-my-iphone", "left=place;right=Questions", until: { [unowned self] in app.buttons["place-root-A"].exists })
        shoot("03-photos-folders", "tabs=0;left=photos", until: { [unowned self] in rows("A") > 0 }) { [unowned self] in allowPhotos() }
        shoot("03-photos-pictures", "tabs=0;left=photos", until: { [unowned self] in app.buttons["nav-back-A"].isEnabled && rows("A") > 0 }) { [unowned self] in
            allowPhotos()
            _ = wait(20) { rows("A") > 0 }
            try tap(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "item-A-")).firstMatch, "a folder of Photos")
            pause(2)
        }
        shoot("03-closed-folder", "left=;right=Questions", until: { [unowned self] in button("Try again").exists }) { [unowned self] in
            try tap(row("Closed folder"), "Closed folder")
        }
    }
    private func rows(_ pane: String) -> Int {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "item-" + pane + "-")).count
    }
    private func allowPhotos() {
        let question = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        guard question.waitForExistence(timeout: 2) else { return }
        for label in ["Allow Full Access", "Allow Access to All Photos", "OK"] where question.buttons[label].exists {
            question.buttons[label].tap()
            return
        }
    }

    func test04Search() {
        func search(_ number: Int) -> XCUIElement {
            app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Search this location")).element(boundBy: number)
        }
        shoot("04-search-keyboard-a", "left=Long names;right=Questions", until: { [unowned self] in app.buttons["hide-keyboard-A"].exists && keyboard() }) { [unowned self] in
            try type("shelf", into: search(0), "search field A")
        }
        shoot("04-search-keyboard-b", "left=Long names;right=Questions", until: { [unowned self] in app.buttons["hide-keyboard-B"].exists && keyboard() }) { [unowned self] in
            try type("draw", into: search(1), "search field B")
        }
        shoot("04-search-subfolders", "tabs=0;left=", until: { [unowned self] in text("in this folder and its subfolders").exists }) { [unowned self] in
            try type("shelf", into: search(0), "search field")
            try tap(app.buttons["deep-search-A"], "Subfolders")
            if app.buttons["hide-keyboard-A"].exists { app.buttons["hide-keyboard-A"].tap() }
        }
        shoot("04-search-no-match", "left=Long names;right=Questions", until: { [unowned self] in text("No matches for").exists }) { [unowned self] in
            try type("nothing like this", into: search(0), "search field")
            if app.buttons["hide-keyboard-A"].exists { app.buttons["hide-keyboard-A"].tap() }
        }
    }

    func test05Bars() {
        let two = "left=Long names;right=Questions", tabs = "tabs=0;left=Long names;right=Questions"
        let copy: () throws -> Void = { [unowned self] in
            try tick(["A.txt", Self.three[1]])
            try tap(app.buttons["copy-A"], "Copy")
        }
        let copied = { [unowned self] in text("selected for copying").exists }
        shoot("05-copied-panes", two, until: copied, steps: copy)
        shoot("05-copied-tabs", tabs, until: copied, steps: copy)
        let message = { [unowned self] in button("OK").exists }
        shoot("05-message-panes", two + ";message", until: message)
        shoot("05-message-tabs", tabs + ";message", until: message)
        let undo = { [unowned self] in app.buttons["undo-bar-button"].exists }
        shoot("05-undo-panes", two + ";undo", until: undo)
        shoot("05-undo-tabs", tabs + ";undo", until: undo)
        let work = { [unowned self] in app.buttons["background-op-cancel"].exists }
        shoot("05-work-panes", two + ";work", until: work)
        shoot("05-work-tabs", tabs + ";work", until: work)
        let transfer = { [unowned self] in app.buttons["transfer-pause"].exists }
        shoot("05-transfer-panes", two + ";transfer", until: transfer)
        shoot("05-transfer-tabs", tabs + ";transfer", until: transfer)
        let fromPC = { [unowned self] in button("Cancel Save to PC").exists }
        shoot("05-pc-transfer-panes", two + ";connected=pc;pc-transfer", until: fromPC)
        shoot("05-pc-transfer-tabs", tabs + ";connected=pc;pc-transfer", until: fromPC)
        let three = { [unowned self] in work() && undo() && transfer() && app.buttons["view-mode"].exists }
        shoot("05-three-bars-panes", two + ";work;undo;transfer", until: three)
        shoot("05-three-bars-tabs", tabs + ";work;undo;transfer", until: three)
    }

    func test06Backgrounds() {
        let two = "left=Long names;right=Questions", tabs = "tabs=0;left=Long names;right=Questions"
        let list = { [unowned self] in row("A.txt").exists }
        shoot("06-plain-panes", two + ";background=plain", until: list)
        shoot("06-plain-tabs", tabs + ";background=plain", until: list)
        shoot("06-dark-photo-panes", two + ";background=dark", until: list)
        shoot("06-dark-photo-tabs", tabs + ";background=dark", until: list)
        shoot("06-bright-photo-panes", two + ";background=bright", until: list)
        shoot("06-bright-photo-tabs", tabs + ";background=bright", until: list)
    }

    func test07Menus() {
        let two = "left=Long names;right=Questions;servers"
        /// A menu closes when the iPhone is turned, and one tap opens the next one.
        func menu(_ steps: @escaping () throws -> Void) -> (going: Go, again: Go, steps: () throws -> Void) {
            (Go { [unowned self] in beside(); try steps() }, Go(steps), steps)
        }
        let first = menu { [unowned self] in try places() }
        shoot("07-menu-places", two, until: { [unowned self] in button("PC Connection").exists }, again: first.again, steps: first.steps)
        let second = menu { [unowned self] in try places("B") }
        shoot("07-menu-places-b", two, until: { [unowned self] in button("PC Connection").exists }, going: second.going, again: second.again, steps: second.steps)
        let other = menu { [unowned self] in
            try places()
            try choose("Other connections")
        }
        shoot("07-menu-other-connections", two, until: { [unowned self] in button("SFTP / SSH").exists }, going: other.going, again: other.again, steps: other.steps)
        let choices = menu { [unowned self] in try options() }
        shoot("07-menu-options", two, until: { [unowned self] in button("Refresh").exists }, going: choices.going, again: choices.again, steps: choices.steps)
        let sort = menu { [unowned self] in
            try options()
            try choose("Sort by")
        }
        shoot("07-menu-sort", two, until: { [unowned self] in button("Folders on top").exists }, going: sort.going, again: sort.again, steps: sort.steps)
        let grid = menu { [unowned self] in
            try options()
            try choose("Grid size")
        }
        shoot("07-menu-grid-size", two + ";grid=3", until: { [unowned self] in button("6 per row").exists }, again: grid.again, steps: grid.steps)
        let tabs = menu { [unowned self] in try choose("Tab 3") }
        shoot("07-menu-tabs", "tabs=2;third=Compare A;left=Long names;right=Questions", until: { [unowned self] in button("New tab").exists }, again: tabs.again, steps: tabs.steps)
        shoot("07-menu-send", "tabs=0;third=Compare A;left=Long names;right=Questions", until: { [unowned self] in button(starting: "Tab 2 ·").exists },
              again: Go { [unowned self] in try tap(app.buttons["send-A"], "Send") }) { [unowned self] in
            try tick(["A.txt"])
            try tap(app.buttons["send-A"], "Send")
        }
    }

    func test08LongPressAndSwipe() {
        let two = "left=Long names;right=Questions"
        let one: () throws -> Void = { [unowned self] in try press(row("A.txt")) }
        shoot("08-long-press-one", two, until: { [unowned self] in button("Create ZIP").exists }, again: Go(one), steps: one)
        let oneB: () throws -> Void = { [unowned self] in try press(row("Letter.txt", "B")) }
        shoot("08-long-press-one-b", two, until: { [unowned self] in button("Create ZIP").exists }, going: Go { [unowned self] in beside(); try oneB() }, again: Go(oneB), steps: oneB)
        // The ticks stay when the iPhone is turned; not every row of the three is on the screen then.
        shoot("08-long-press-three", "tabs=0;left=Long names;right=Questions", until: { [unowned self] in button("Copy 3").exists && button(starting: "Delete").exists }, again: Go(one)) { [unowned self] in
            try tick(Self.three)
            try one()
        }
        let left: () throws -> Void = { [unowned self] in try swipe(row("A.txt"), left: true) }
        shoot("08-swipe-to-the-left", two, until: { [unowned self] in button("Info").exists && button("Delete").exists }, again: Go(left), steps: left)
        let right: () throws -> Void = { [unowned self] in try swipe(row("A.txt"), left: false) }
        shoot("08-swipe-to-the-right", two, until: { [unowned self] in app.buttons.matching(NSPredicate(format: "label == %@", "Send")).count > 2 }, again: Go(right), steps: right)
    }
    private func press(_ element: XCUIElement) throws {
        guard element.waitForExistence(timeout: 10) else { throw NotThere(what: "the row for a long press") }
        element.press(forDuration: 1.2)
        pause(0.8)
    }
    private func swipe(_ element: XCUIElement, left: Bool) throws {
        guard element.waitForExistence(timeout: 10) else { throw NotThere(what: "the row for a swipe") }
        point(element, dx: left ? 0.7 : 0.2).press(forDuration: 0.05, thenDragTo: point(element, dx: left ? 0.25 : 0.65))
        pause(0.8)
    }

    // MARK: Sheets

    func test09Settings() {
        shoot("09-settings-top", "left=Long names;background=bright", until: { [unowned self] in item("heic-to-jpeg-toggle").exists }) { [unowned self] in try settings() }
        shoot("09-settings-bottom", "left=Long names", until: { [unowned self] in text("Version").exists }) { [unowned self] in
            try settings()
            scroll(times: 3)
        }
        shoot("09-settings-test-running", "target", until: { [unowned self] in named("Stop").exists && app.navigationBars["Settings"].exists }) { [unowned self] in
            try settings("testing-screen")
            try scroll(to: app.buttons["testing-start-benchmark"], "Start test")
            try tap(app.buttons["testing-start-benchmark"], "Start test")
            try tap(app.navigationBars["Testing"].buttons.firstMatch, "back to Settings")
            pause(0.8)
        }
    }

    func test10Testing() {
        shoot("10-testing-no-pc", "left=Long names", until: { [unowned self] in text("to run tests").exists }) { [unowned self] in try settings("testing-screen") }
        shoot("10-testing-pc", "target", until: { [unowned self] in text("Workshop PC").exists }) { [unowned self] in try settings("testing-screen") }
        let more: () throws -> Void = { [unowned self] in
            let advanced = app.switches["testing-advanced-toggle"]
            try scroll(to: advanced, "Advanced")
            if (advanced.value as? String) != "1" { point(advanced, dx: 0.9).tap() }
            pause(0.8)
            let one = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "iPhone to PC · One file")).firstMatch
            try scroll(to: one, "iPhone to PC · One file")
            try tap(one, "iPhone to PC · One file")
            scroll(times: 1)
        }
        shoot("10-testing-advanced", "target", until: { [unowned self] in text("Memory for pieces").exists }, going: Go(more)) { [unowned self] in
            try settings("testing-screen")
            try more()
        }
        shoot("10-testing-running", "target", until: { [unowned self] in app.buttons["testing-stop"].exists }) { [unowned self] in
            try settings("testing-screen")
            try scroll(to: app.buttons["testing-start-optimize"], "Find the best setting")
            try tap(app.buttons["testing-start-optimize"], "Find the best setting")
            try scroll(to: app.buttons["testing-stop"], "Stop")
        }
        shoot("10-testing-result", "target;recommendation", until: { [unowned self] in app.buttons["testing-apply-recommendation"].exists }) { [unowned self] in
            try settings("testing-screen")
            try scroll(to: app.buttons["testing-apply-recommendation"], "Apply")
        }
        shoot("10-testing-result-list", "target;recommendation", until: { [unowned self] in item("testing-result").exists }) { [unowned self] in
            try settings("testing-screen")
            try scroll(to: item("testing-result"), "the result")
        }
    }

    func test11Logs() {
        shoot("11-logs-empty", "left=Long names", until: { [unowned self] in text("No tests yet").exists }) { [unowned self] in try settings("logs-screen") }
        shoot("11-logs-entries", "results", until: { [unowned self] in text("To PC").exists }) { [unowned self] in try settings("logs-screen") }
        let down: () throws -> Void = { [unowned self] in try scroll(to: app.buttons["logs-delete-records"], "Delete diagnostic records") }
        shoot("11-logs-bottom", "results", until: { [unowned self] in app.buttons["logs-delete-records"].exists }, going: Go(down)) { [unowned self] in
            try settings("logs-screen")
            try down()
        }
    }

    func test12Connection() {
        let open: () throws -> Void = { [unowned self] in try tap(app.buttons["connection-status"], "the connection's icon") }
        let up: () throws -> Void = { [unowned self] in try pullUp(app.navigationBars["Connection"], "Connection") }
        let full: () throws -> Void = {
            try open()
            try up()
        }
        shoot("12-connection-none-half", "left=Long names", until: bar("Connection"), steps: open)
        shoot("12-connection-none-full", "left=Long names", until: bar("Connection"), going: Go(up), steps: full)
        shoot("12-connection-pc-half", "left=Long names;connected=pc", until: { [unowned self] in text("Workshop PC").exists }) { [unowned self] in
            pause(2)
            try open()
        }
        shoot("12-connection-pc-full", "left=Long names;connected=pc", until: { [unowned self] in text("Workshop PC").exists }, going: Go(up)) { [unowned self] in
            pause(2)
            try full()
        }
    }

    /// A half sheet becomes a full one when its title bar is pulled to the top.
    private func pullUp(_ bar: XCUIElement, _ what: String) throws {
        guard bar.waitForExistence(timeout: 5) else { throw NotThere(what: what) }
        point(bar).press(forDuration: 0.05, thenDragTo: at(0.5, 0.06))
        pause(1)
    }

    private func pcConnection() throws {
        try places()
        try choose("PC Connection")
    }
    func test13PCConnection() {
        shoot("13-pc-off", "left=Long names;background=bright", until: { [unowned self] in app.buttons["usb-start-button"].exists }) { [unowned self] in try pcConnection() }
        shoot("13-pc-off-bottom", "left=Long names;servers", until: bar("PC Connection")) { [unowned self] in
            try pcConnection()
            scroll(times: 3)
        }
        shoot("13-pc-on", "left=Long names", until: { [unowned self] in item("usb-pairing-pin").exists }) { [unowned self] in
            try pcConnection()
            try tap(app.buttons["usb-start-button"], "Start USB Cable Mode")
        }
        let connected = "left=Long names;servers;connected=pc;pc-transfer"
        shoot("13-pc-connected", connected, until: { [unowned self] in app.buttons["usb-stop-button"].exists }) { [unowned self] in
            pause(2)
            try pcConnection()
        }
        let saved: () throws -> Void = { [unowned self] in try scroll(to: named("Revoke trust"), "Revoke trust") }
        shoot("13-pc-connected-saved", connected, until: { [unowned self] in named("Revoke trust").exists }, going: Go(saved)) { [unowned self] in
            pause(2)
            try pcConnection()
            try saved()
        }
        shoot("13-pc-error", "left=Long names;connected=error", until: { [unowned self] in text("another app uses its port").exists }) { [unowned self] in
            pause(2)
            try pcConnection()
            scroll(times: 4)
        }
    }

    func test14Scan() {
        func scan(allow: Bool) throws {
            let question = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
            try places()
            try choose("Add a PC")
            try tap(app.buttons["webdav-scan-qr"], "Scan QR code")
            if question.waitForExistence(timeout: 4) {
                let answer = question.buttons.matching(NSPredicate(format: allow ? "label IN {'Allow', 'OK'}" : "label BEGINSWITH %@", "Don")).firstMatch
                if answer.exists { answer.tap() }
            }
            pause(1)
        }
        app.resetAuthorizationStatus(for: .camera)
        shoot("14-scan-no-camera", "left=Long names", until: { [unowned self] in text("no camera that can scan").exists }) { try scan(allow: true) }
        app = XCUIApplication()
        app.resetAuthorizationStatus(for: .camera)
        shoot("14-scan-camera-off", "left=Long names", until: { [unowned self] in button("Open Settings").exists }) { try scan(allow: false) }
    }

    private func otherConnection(_ label: String) throws {
        try places()
        try choose("Other connections")
        try choose(label)
    }
    func test15WindowsShare() {
        shoot("15-share-empty", "left=Long names", until: bar("Windows share")) { [unowned self] in try otherConnection("Network share (SMB)") }
        let filled = "left=Long names;servers;devices"
        let search: () throws -> Void = { [unowned self] in
            try otherConnection("Network share (SMB)")
            try tap(app.buttons["find-devices"], "Find devices")
            try tap(button(starting: "WORKSHOP"), "a saved share")
        }
        shoot("15-share-filled", filled, until: { [unowned self] in text("Network storage in the cellar").exists }, steps: search)
        let error: () throws -> Void = { [unowned self] in try scroll(to: text("Enter the password for"), "the error") }
        shoot("15-share-error", filled, until: { [unowned self] in text("Enter the password for").exists }, going: Go(error)) {
            try search()
            try error()
        }
    }

    func test16SFTP() {
        shoot("16-sftp-server", "left=Long names;servers", until: bar("SFTP server")) { [unowned self] in try otherConnection("SFTP / SSH") }
        let wrong: () throws -> Void = { [unowned self] in
            try tap(button(starting: "maker@printer"), "a saved server")
            try scroll(to: text("Enter the credentials for"), "the error")
        }
        shoot("16-sftp-server-error", "left=Long names;servers", until: { [unowned self] in text("Enter the credentials for").exists }, going: Go(wrong)) { [unowned self] in
            try otherConnection("SFTP / SSH")
            try wrong()
        }
        shoot("16-quick-sftp", "left=Long names", until: bar("SFTP")) { [unowned self] in try quickSFTP() }
        shoot("16-quick-sftp-files", "left=Long names", until: { [unowned self] in button("Upload file…").exists }, going: Go { [unowned self] in try signInSFTP() }) { [unowned self] in
            try quickSFTP()
            try signInSFTP()
        }
        let refused: () throws -> Void = { [unowned self] in
            try scroll(to: button(Self.long + ".txt"), "the file with the long name")
            try tap(button(Self.long + ".txt"), "the file with the long name")
        }
        shoot("37-sftp", "left=Long names", until: alert("SFTP"), going: Go(refused)) { [unowned self] in
            try quickSFTP()
            try signInSFTP()
            try refused()
        }
    }
    /// The page of Settings > Quick SFTP transfer.
    private func quickSFTP() throws {
        try settings()
        try scroll(to: button("Quick SFTP transfer…"), "Quick SFTP transfer")
        try choose("Quick SFTP transfer…")
    }
    /// Signs in to the SFTP test server of this Mac.
    private func signInSFTP() throws {
        guard let port = Self.setting("NX_SFTP_PORT"), let key = Self.setting("NX_SFTP_KEY") else { throw NotThere(what: "the SFTP test server") }
        try type("127.0.0.1", into: field("Hostname or IP address"), "host")
        let number = app.textFields.matching(NSPredicate(format: "value == %@", "22")).firstMatch
        try tap(number, "port")
        point(number, dx: 0.95).tap()
        number.typeText(XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue + port)
        try type("fixture", into: field("Username"), "user")
        try type("simulator-only", into: field("Account password"), "password")
        let identity = field("OpenSSH host public key")
        try scroll(to: identity, "key")
        try type(key, into: identity, "key")
        try scroll(to: button("Connect"), "Connect")
        try choose("Connect")
        guard button("Upload file…").waitForExistence(timeout: 15) else { throw NotThere(what: "the files of the SFTP test server") }
        // iOS may offer to keep the password.
        if button("Not Now").waitForExistence(timeout: 2) { button("Not Now").tap() }
        try tap(button("Screens"), "the folder with the files")
        pause(1)
    }

    func test17Servers() {
        shoot("17-add-pc", "left=Long names;servers", until: bar("Add a PC")) { [unowned self] in
            try places()
            try choose("Add a PC")
        }
        let wrong: () throws -> Void = { [unowned self] in
            try type("https://127.0.0.1:9", into: item("webdav-url-field"), "address")
            app.typeText("\n")
            try scroll(to: app.buttons["webdav-connect-button"], "Connect")
            try tap(app.buttons["webdav-connect-button"], "Connect")
            pause(3)
        }
        let failed = { [unowned self] in app.buttons["webdav-connect-button"].exists && app.buttons["webdav-connect-button"].label == "Connect" }
        shoot("17-add-pc-error", "left=Long names;servers", until: failed, going: Go(wrong)) { [unowned self] in
            try places()
            try choose("Add a PC")
            try wrong()
        }
        shoot("17-webdav-server", "left=Long names;servers", until: bar("WebDAV server")) { [unowned self] in try otherConnection("WebDAV server") }
        shoot("17-webdav-server-error", "left=Long names;servers", until: failed, going: Go(wrong)) { [unowned self] in
            try otherConnection("WebDAV server")
            try wrong()
        }
        let certificate: () throws -> Void = { [unowned self] in
            try otherConnection("WebDAV server")
            try wrong()
        }
        shoot("37-certificate", "left=Long names;certificate=new", until: alert("certificate"), steps: certificate)
        shoot("37-certificate-changed", "left=Long names;certificate=changed", until: alert("certificate"), steps: certificate)
        let hostKey: () throws -> Void = { [unowned self] in
            try otherConnection("SFTP / SSH")
            try type("printer.example.com", into: field("Hostname or IP address"), "host")
            try type("maker", into: field("Username"), "user")
            app.typeText("\n")
            try scroll(to: button("Connect"), "Connect")
            try choose("Connect")
        }
        shoot("37-server-key", "left=Long names;hostkey=new", until: alert("Fingerprint"), steps: hostKey)
        shoot("37-server-key-changed", "left=Long names;hostkey=changed", until: alert("Host Key Changed"), steps: hostKey)
    }

    private func review() throws {
        try options()
        try choose("Find duplicates and empty folders")
        guard app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH %@", "Storage review")).firstMatch.waitForExistence(timeout: 20) else {
            throw NotThere(what: "Storage review")
        }
        pause(0.8)
    }
    func test18StorageReview() {
        let files = "left=Storage review;right=Questions"
        shoot("18-storage-review-top", files, until: { [unowned self] in app.buttons["report-select-extras"].exists }) { [unowned self] in try review() }
        shoot("18-storage-review-groups", files, until: { [unowned self] in text(" copies · ").exists }, going: Go { [unowned self] in scroll(times: 1) }) { [unowned self] in
            try review()
            scroll(times: 1)
        }
        shoot("18-storage-review-selected", files, until: { [unowned self] in app.buttons["report-delete-selected"].exists }) { [unowned self] in
            try review()
            try tap(app.buttons["report-select-extras"], "Select extra copies")
        }
        shoot("18-storage-review-end", files, until: { [unowned self] in app.buttons["report-delete-selected"].exists }) { [unowned self] in
            try review()
            try tap(app.buttons["report-select-empty"], "Select all empty folders")
            scroll(times: 9)
        }
        let delete: () throws -> Void = { [unowned self] in try tap(app.buttons["report-delete-selected"], "Delete selected") }
        shoot("35-delete-storage-review", files, until: { [unowned self] in button("Delete 3 items").exists }, going: Go(delete)) { [unowned self] in
            try review()
            try tap(app.buttons["report-select-empty"], "Select all empty folders")
            try delete()
        }
        shoot("18-storage-review-searching", files + ";search-again", until: { [unowned self] in app.buttons["background-op-cancel"].exists }) { [unowned self] in
            try review()
            try tap(app.buttons["report-select-empty"], "Select all empty folders")
            try tap(app.buttons["report-delete-selected"], "Delete selected")
            try choose("Delete 3 items")
        }
        shoot("37-storage-review", "left=Read-only folder with a long name", until: alert("Storage review")) { [unowned self] in
            try review()
            try tap(app.buttons["report-select-extras"], "Select extra copies")
            try tap(app.buttons["report-delete-selected"], "Delete selected")
            try tap(button(starting: "Delete 5 items"), "Delete 5 items")
        }
    }

    func test19Compare() {
        let files = "left=Compare A;right=Compare B"
        let compare: () throws -> Void = { [unowned self] in
            try options()
            try tap(button(starting: "Compare with"), "Compare with")
            pause(1)
        }
        shoot("19-compare-top", files, until: bar("Compare & Sync"), steps: compare)
        shoot("19-compare-ticked", files, until: { [unowned self] in button(starting: "Copy 8").exists || button(starting: "Copy 7").exists },
              going: Go { [unowned self] in scroll(times: 1) }) { [unowned self] in
            try compare()
            scroll(times: 1)
        }
        shoot("19-compare-end", files, until: bar("Compare & Sync"), going: Go { [unowned self] in scroll(times: 6) }) { [unowned self] in
            try compare()
            scroll(times: 6)
        }
    }

    func test20Rename() {
        let batch: () throws -> Void = { [unowned self] in
            try tick(Self.asked)
            try options()
            try choose("Batch rename selected…")
        }
        shoot("20-batch-rename-top", "tabs=0;left=Questions", until: { [unowned self] in item("batch-rename-find").exists }, steps: batch)
        let number: () throws -> Void = { [unowned self] in
            let toggle = app.switches["Add sequence number"]
            try scroll(to: toggle, "Add sequence number")
            point(toggle, dx: 0.9).tap()
            pause(0.6)
            scroll(times: 1)
        }
        shoot("20-batch-rename-numbering", "tabs=0;left=Questions", until: { [unowned self] in text("Placement").exists || button(starting: "Placement").exists }, going: Go(number)) {
            try batch()
            try number()
        }
        shoot("20-batch-rename-conflict", "tabs=0;left=Questions", until: { [unowned self] in app.navigationBars.firstMatch.exists && !item("batch-rename-apply").isEnabled && !keyboard() }) { [unowned self] in
            try batch()
            try type("Drawing", into: item("batch-rename-find"), "Find text")
            try type("Letter\n", into: item("batch-rename-replace"), "Replace with")
            scroll(times: 3)
        }
        shoot("20-rename", "left=Questions;right=Long names", until: { [unowned self] in item("item-rename-name").exists && keyboard() }) { [unowned self] in
            try press(row(Self.long + ".txt"))
            try choose("Rename")
        }
        shoot("20-name-shortcut", "sheet=alias", until: { [unowned self] in item("alias-editor-name").exists && keyboard() })
    }

    func test21SpeedTests() {
        let start: () throws -> Void = { [unowned self] in
            try scroll(to: button("Start speed test"), "Start speed test")
            try choose("Start speed test")
        }
        shoot("21-smb-speed-before", "sheet=smb-speed", until: bar("SMB speed test"))
        shoot("21-smb-speed-running", "sheet=smb-speed;speed=running", until: { [unowned self] in button("Cancel test").exists }, steps: start)
        shoot("21-smb-speed-results", "sheet=smb-speed;speed=done", until: { [unowned self] in text("Request timings").exists || text("SHA-256 verified").exists }) { [unowned self] in
            let compare = app.switches["Compare SMB read sizes"]
            try scroll(to: compare, "Compare SMB read sizes")
            point(compare, dx: 0.9).tap()
            pause(0.5)
            try start()
            try scroll(to: text("SHA-256 verified"), "the end of the results")
        }
        let open: () throws -> Void = { [unowned self] in
            // Pane B opens the Companion that runs on this Mac.
            guard wait(20, { app.buttons["Pane B location"].exists && (app.buttons["Pane B location"].value as? String).map { $0 != "App files" && $0 != "Questions" } == true }) else {
                throw NotThere(what: "the Companion of this Mac")
            }
            pause(1.5)
            try options("B")
            try choose("WebDAV speed test…")
        }
        shoot("21-webdav-speed-before", "left=Questions;companion", until: bar("WebDAV speed test"), steps: open)
        let run: () throws -> Void = { [unowned self] in
            try start()
            guard wait(60, { !button("Cancel test").exists }) else { throw NotThere(what: "the end of the speed test") }
            try scroll(to: text("Measured throughput"), "the results")
        }
        shoot("21-webdav-speed-results", "left=Questions;companion", until: { [unowned self] in !button("Cancel test").exists && text("Measured throughput").exists }, going: Go(run)) {
            try open()
            try run()
        }
        shoot("21-webdav-speed-running", "left=Questions;companion;speed=running", until: { [unowned self] in button("Cancel test").exists }) {
            try open()
            try start()
        }
    }

    func test22OpenOrSave() {
        shoot("22-open-one-file", "sheet=receive-one", until: bar("Open or save file"))
        shoot("22-open-six-files", "sheet=receive-many", until: bar("Open or save 6 files"))
    }

    private func edit(_ name: String) throws {
        try press(row(name))
        try choose("Edit text")
        guard item("text-editor-find").waitForExistence(timeout: 10) else { throw NotThere(what: "the text editor") }
        pause(1)
    }
    func test23TextEditor() {
        let files = "left=Viewer/Text;right=Questions", code = "Shelf planner for the workshop.py"
        let editor = { [unowned self] in item("text-editor-save").exists }
        shoot("23-editor-code", files, until: editor) { [unowned self] in try edit(code) }
        shoot("23-editor-keyboard", files, until: { [unowned self] in keyboard() && editor() }, going: Go { [unowned self] in at(0.5, 0.4).tap() }) { [unowned self] in
            try edit(code)
            at(0.5, 0.4).tap()
        }
        let line: () throws -> Void = { [unowned self] in
            try tap(button("Editor options"), "Editor options")
            try choose("Go to line…")
        }
        shoot("36-go-to-line", files, until: { [unowned self] in alert("Go to line")() && keyboard() }, going: Go(line), again: turned) { [unowned self] in
            try edit(code)
            try line()
        }
        shoot("23-editor-find", files, until: { [unowned self] in item("text-editor-replace-field").exists }) { [unowned self] in
            try edit(code)
            try tap(item("text-editor-find"), "Find and replace")
            try type("width\n", into: item("text-editor-find-field"), "Find")
        }
        shoot("35-discard-changes", files, until: { [unowned self] in button("Discard changes").exists }) { [unowned self] in
            try edit("Notes.txt")
            at(0.5, 0.4).tap()
            app.typeText("One more line. ")
            pause(0.6)
            try tap(item("text-editor-cancel"), "Cancel")
        }
        let change: () throws -> Void = { [unowned self] in
            guard item("text-editor-find").waitForExistence(timeout: 10) else { throw NotThere(what: "the text editor") }
            at(0.5, 0.4).tap()
            app.typeText("One more line. ")
            pause(0.6)
            try tap(item("text-editor-save"), "Save")
        }
        shoot("37-file-not-saved", "sheet=edit-fails", until: alert("Couldn’t save"), steps: change)
        shoot("37-file-not-replaced", "sheet=edit-changed", until: alert("wasn’t replaced"), steps: change)
    }

    func test24Info() {
        let files = "tabs=0;left=Long names;right=Questions"
        let open: () throws -> Void = { [unowned self] in
            try swipe(row(Self.long + ".step"), left: true)
            try choose("Info")
        }
        let info = { [unowned self] in app.buttons["info-done"].exists }
        shoot("24-info-half", files, until: info, steps: open)
        let up: () throws -> Void = { [unowned self] in try pullUp(app.navigationBars.firstMatch, "Info") }
        let full: () throws -> Void = {
            try open()
            try up()
        }
        shoot("24-info-full", files, until: info, going: Go(up), steps: full)
        // Asked anew each time, because every state starts the app again.
        let sum = { [unowned self] in app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "[0-9a-fA-F]{64}")).firstMatch }
        // A long press on the sum still offers "Copy SHA-256", though the text can be selected.
        let press: () throws -> Void = { [unowned self] in
            try scroll(to: item("info-verify-checksum-input"), "Verify checksum")
            guard sum().waitForExistence(timeout: 5) else { throw NotThere(what: "SHA-256") }
            sum().press(forDuration: 1.2)
        }
        shoot("24-info-copy-menu", files, until: { [unowned self] in button("Copy SHA-256").exists }, going: Go(press), again: Go(press)) {
            try full()
            try press()
        }
        let check: (Bool) throws -> Void = { [unowned self] right in
            try full()
            try scroll(to: item("info-verify-checksum-input"), "Verify checksum")
            let shown = sum()
            guard shown.waitForExistence(timeout: 5) else { throw NotThere(what: "SHA-256") }
            let value = shown.label
            try type((right ? value : String(value.dropLast(2)) + "00") + "\n", into: item("info-verify-checksum-input"), "Verify checksum")
            scroll(times: 2)
        }
        // Turned to landscape, the page shows its top again. The answer has to be in the picture.
        let answer: (String) -> () -> Bool = { [unowned self] name in
            { [unowned self] in item(name).exists && app.frame.contains(item(name).frame) }
        }
        let down = Go { [unowned self] in scroll(times: 3) }
        shoot("24-info-checksum-matches", files, until: answer("info-verify-checksum-match"), again: down) { try check(true) }
        shoot("24-info-checksum-differs", files, until: answer("info-verify-checksum-mismatch"), again: down) { try check(false) }
    }

    // MARK: The viewer

    private func view(_ name: String, _ seconds: TimeInterval = 1.5) throws {
        try scroll(to: row(name), name)
        try tap(row(name), name)
        guard app.buttons["viewer-close"].waitForExistence(timeout: 15) else { throw NotThere(what: "the viewer") }
        pause(seconds)
    }
    private func open(_ name: String, _ seconds: TimeInterval = 1.5) -> () throws -> Void { { [unowned self] in try view(name, seconds) } }
    private func viewer() -> Bool { app.buttons["viewer-close"].exists }

    func test25Pictures() {
        let files = "tabs=0;left=Viewer/Pictures;right=Questions", big = "Photo 1 of the workshop shelf with its new light.png"
        shoot("25-picture-whole", files, until: viewer, steps: open("Photo 2.jpg"))
        let zoom: () throws -> Void = { [unowned self] in
            at(0.5, 0.5).doubleTap()
            pause(1)
        }
        shoot("25-picture-zoomed", files, until: viewer, going: Go(zoom)) { [unowned self] in
            try view("Photo 2.jpg")
            try zoom()
        }
        shoot("25-picture-bars-hidden", files, until: { [unowned self] in !viewer() && app.scrollViews["viewer-photo"].exists }) { [unowned self] in
            try view("Photo 2.jpg")
            at(0.5, 0.5).tap()
            pause(1.2)
        }
        shoot("25-picture-original", files, until: { [unowned self] in app.buttons["viewer-load-original"].exists }, steps: open(big, 2.5))
        shoot("37-original-not-loaded", files + ";page=original", until: alert("Couldn’t load the original")) { [unowned self] in
            try view(big, 2.5)
            try tap(app.buttons["viewer-load-original"], "Original")
        }
    }

    func test26Documents() {
        let files = "tabs=0;left=Viewer/Documents;right=Questions", report = "Report about the workshop shelf and its brackets, second edition.pdf"
        // As much time as the document below: a page that came late wasn't in the picture.
        shoot("26-pdf-top", files, until: viewer, steps: open(report, 12))
        let down: () throws -> Void = { [unowned self] in
            at(0.5, 0.7).press(forDuration: 0.05, thenDragTo: at(0.5, 0.45))
            pause(1)
        }
        shoot("26-pdf-scrolled", files, until: viewer, going: Go(down)) { [unowned self] in
            try view(report, 4)
            try down()
        }
        // The first document takes iOS longer: after 4 seconds the picture showed "Loading…".
        shoot("26-document", files, until: viewer, steps: open("Letter.docx", 12))
        shoot("26-document-scrolled", files, until: viewer, going: Go(down)) { [unowned self] in
            try view("Letter.docx", 4)
            try down()
        }
    }

    func test27Media() {
        let files = "tabs=0;left=Viewer/Media;right=Questions", film = "Film of the workshop shelf being put up.mp4"
        shoot("27-video", files, until: viewer) { [unowned self] in
            try view(film, 3)
        }
        shoot("27-sound", files, until: viewer, steps: open("Sound of the saw.wav", 3))
        shoot("27-cannot-be-played", files + ";page=unplayable", until: { [unowned self] in app.buttons["viewer-save-to-iphone"].exists }, steps: open(film))
        let keep: () throws -> Void = { [unowned self] in try tap(app.buttons["viewer-save-to-iphone"], "Save to iPhone") }
        shoot("37-picture-not-saved", files + ";page=unplayable", until: alert("Couldn’t save"), going: Go(keep)) { [unowned self] in
            try view(film)
            try keep()
        }
        shoot("27-connection-lost", files + ";page=lost", until: { [unowned self] in app.buttons["viewer-stream-try-again"].exists }, steps: open(film, 3))
    }

    func test28Text() {
        let files = "tabs=0;left=Viewer/Text;right=Questions", code = "Shelf planner for the workshop.py"
        let plan = "Plan for the workshop shelf with brackets.md"
        shoot("28-text-top", files, until: viewer, steps: open(code))
        shoot("28-text-middle", files, until: viewer, going: Go { [unowned self] in scroll(times: 3) }) { [unowned self] in
            try view(code)
            scroll(times: 3)
        }
        let toTheEnd: () throws -> Void = { [unowned self] in
            for _ in 0..<14 { app.swipeUp(velocity: .fast) }
            pause(1.5)
        }
        shoot("28-text-end", files, until: viewer, going: Go(toTheEnd)) { [unowned self] in
            try view(code)
            try toTheEnd()
        }
        shoot("29-markdown-preview-top", files, until: viewer, steps: open(plan, 12))
        shoot("29-markdown-preview-middle", files, until: viewer, going: Go { [unowned self] in scroll(times: 2) }) { [unowned self] in
            try view(plan, 2.5)
            scroll(times: 2)
        }
        let raw: () throws -> Void = { [unowned self] in
            try view(plan, 2.5)
            try tap(app.segmentedControls["markdown-mode-switch"].buttons["Raw"], "Raw")
        }
        shoot("29-markdown-raw-top", files, until: viewer, steps: raw)
        shoot("29-markdown-raw-middle", files, until: viewer, going: Go { [unowned self] in scroll(times: 2) }) { [unowned self] in
            try raw()
            scroll(times: 2)
        }
    }

    func test30Drawing() {
        let files = "tabs=0;left=Viewer/Drawings;right=Questions", drawing = "Drawing of the bracket with two sheets.dxf"
        let ready = { [unowned self] in item("dxf-mode").exists }
        shoot("30-dxf-2d", files, until: ready, steps: open(drawing))
        let solid: () throws -> Void = { [unowned self] in
            try tap(app.segmentedControls["dxf-mode"].buttons["3D"], "3D")
            pause(1.5)
        }
        shoot("30-dxf-3d", files, until: ready, going: Go(solid)) { [unowned self] in
            try view(drawing)
            try solid()
        }
        shoot("30-dxf-ruler", files, until: ready) { [unowned self] in
            try view(drawing)
            try tap(app.buttons["dxf-ruler"], "Measure distance")
            at(0.35, 0.47).tap()
            pause(0.6)
            at(0.65, 0.53).tap()
            pause(0.8)
        }
        let layers: () throws -> Void = { [unowned self] in
            try view(drawing)
            try tap(app.buttons["dxf-layers"], "Layers")
            pause(0.8)
        }
        let list = { [unowned self] in button("Hide All").exists }
        shoot("30-dxf-layers-half", files, until: list, steps: layers)
        let up: () throws -> Void = { [unowned self] in
            try pullUp(app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH %@", "Layers")).firstMatch, "Layers")
        }
        shoot("30-dxf-layers-full", files, until: list, going: Go(up)) {
            try layers()
            try up()
        }
    }

    func test31Models() {
        let files = "tabs=0;left=Viewer/Models;right=Questions", gauge = "Hole gauge.stl", assembly = "Assembly of the shelf with coloured parts.step"
        let tools = { [unowned self] in app.buttons["cad-measure"].exists }
        let measured: () throws -> Void = { [unowned self] in
            try tap(app.buttons["cad-measure"], "Measure")
            at(0.5, 0.45).tap()
            pause(0.8)
            at(0.42, 0.5).tap()
            pause(1)
        }
        func measure(_ name: String) -> () throws -> Void {
            { [unowned self] in
                try view(name, 3)
                try measured()
            }
        }
        func cut(_ name: String) -> () throws -> Void {
            { [unowned self] in
                try view(name, 3)
                try tap(app.buttons["cad-section"], "Section cut")
                try choose("X Axis")
                pause(1.2)
            }
        }
        let measuring = { [unowned self] in app.buttons["cad-measure-done"].exists }
        shoot("31-stl-tools", files, until: tools, steps: open(gauge, 3))
        shoot("31-stl-measuring", files, until: measuring, going: Go(measured), steps: measure(gauge))
        shoot("31-stl-section", files, until: tools, steps: cut(gauge))
        shoot("31-step-tools", files, until: tools, steps: open(assembly, 5))
        shoot("31-step-measuring", files, until: measuring, going: Go(measured), steps: measure(assembly))
        shoot("31-step-section", files, until: tools, steps: cut(assembly))
        shoot("31-step-parts", files, until: { [unowned self] in app.navigationBars["Assembly"].exists }) { [unowned self] in
            try view(assembly, 5)
            try tap(app.buttons["cad-parts"], "Assembly tree")
            pause(0.8)
        }
    }

    func test32OpenSCAD() {
        let files = "tabs=0;left=Viewer/OpenSCAD;right=Questions", bracket = "Bracket for the shelf.scad"
        let ready = { [unowned self] in app.buttons["scad-parameters"].exists }
        shoot("32-scad-3d", files, until: ready, steps: open(bracket, 3))
        let written: () throws -> Void = { [unowned self] in try tap(app.segmentedControls["scad-mode"].buttons["Code"], "Code") }
        shoot("32-scad-code", files, until: ready, going: Go(written)) { [unowned self] in
            try view(bracket, 3)
            try written()
        }
        let parameters: () throws -> Void = { [unowned self] in
            try view(bracket, 3)
            try tap(app.buttons["scad-parameters"], "Parameters")
            pause(0.8)
        }
        let up: () throws -> Void = { [unowned self] in try pullUp(app.navigationBars["Parameters"], "Parameters") }
        let full: () throws -> Void = {
            try parameters()
            try up()
        }
        shoot("32-scad-parameters-half", files, until: bar("Parameters"), steps: parameters)
        shoot("32-scad-parameters-full", files, until: bar("Parameters"), going: Go(up), steps: full)
        let preset: () throws -> Void = { [unowned self] in try choose("Save Current as Preset…") }
        shoot("36-save-preset", files, until: { [unowned self] in alert("Save Preset")() && keyboard() }, going: Go(preset), again: turned) {
            try full()
            try preset()
        }
        shoot("32-scad-console", files, until: { [unowned self] in button("Copy All").exists }) { [unowned self] in
            try view(bracket, 3)
            try tap(app.buttons["scad-console"], "OpenSCAD console")
        }
        shoot("32-scad-error", files, until: { [unowned self] in button("View OpenSCAD Code").exists }, steps: open("Bracket with a mistake.scad", 3))
        shoot("32-scad-exported", files, until: { [unowned self] in ready() && (text("Exported").exists) }) { [unowned self] in
            try view(bracket, 3)
            try tap(app.buttons["scad-export"], "Export")
            try choose("Export STL (.stl)")
            pause(4)
        }
        // The bar of this page takes room from the 3D view: with the iPhone on its side, the bars above the tools have to fit as well.
        shoot("32-scad-measuring", files, until: { [unowned self] in app.buttons["cad-measure-done"].exists }) { [unowned self] in
            try view(bracket, 3)
            try tap(app.buttons["cad-measure"], "Measure")
            at(0.4, 0.5).tap()
            pause(0.8)
            at(0.6, 0.55).tap()
            pause(1)
        }
        shoot("32-scad-section", files, until: { [unowned self] in app.buttons["cad-measure"].exists }) { [unowned self] in
            try view(bracket, 3)
            try tap(app.buttons["cad-section"], "Section cut")
            try choose("X Axis")
            pause(1.2)
        }
        shoot("37-presets", "tabs=0;left=Read-only folder with a long name", until: alert("Presets")) { [unowned self] in
            try full()
            try preset()
            app.typeText("Wide shelf")
            try tap(app.alerts.firstMatch.buttons["Save"], "Save")
        }
    }

    func test33GCode() {
        let files = "tabs=0;left=Viewer/Print;right=Questions", code = "Bracket for the shelf, 40 layers.gcode", plates = "Brackets on two plates.gcode.3mf"
        let ready = { [unowned self] in item("gcode-mode").exists }
        shoot("33-gcode-preview", files, until: ready, steps: open(code, 2.5))
        let written: () throws -> Void = { [unowned self] in try tap(app.segmentedControls["gcode-mode"].buttons["Code"], "Code") }
        shoot("33-gcode-code", files, until: ready, going: Go(written)) { [unowned self] in
            try view(code, 2.5)
            try written()
        }
        shoot("33-gcode-two-plates", files, until: { [unowned self] in app.buttons["gcode-plate"].exists }, steps: open(plates, 3))
        let menu: () throws -> Void = { [unowned self] in try tap(app.buttons["gcode-plate"], "Plate") }
        shoot("33-gcode-plates-menu", files, until: { [unowned self] in button("Plate 2").exists }, going: Go(menu), again: Go(menu)) { [unowned self] in
            try view(plates, 3)
            try menu()
        }
    }

    func test34ViewerBar() {
        let files = "left=Viewer/Pictures;right=", photo = "Photo 2.jpg"
        shoot("34-viewer-send", files, until: { [unowned self] in app.buttons["viewer-send"].exists }, steps: open(photo))
        let send: () throws -> Void = { [unowned self] in
            _ = wait(5) { app.buttons["viewer-send"].isEnabled }
            try tap(app.buttons["viewer-send"], "Send to")
        }
        shoot("34-viewer-sent", files, until: { [unowned self] in app.buttons["viewer-send"].label.hasPrefix("Sent") }, going: Go(send)) { [unowned self] in
            try view(photo)
            try send()
        }
        shoot("34-viewer-transfer", files + ";transfer", until: { [unowned self] in app.buttons["transfer-cancel"].exists && viewer() }, steps: open(photo))
        shoot("34-viewer-error", "left=Viewer/Pictures;right=Read-only folder with a long name", until: { [unowned self] in app.buttons["viewer-send"].exists && app.buttons["viewer-send"].isEnabled }) { [unowned self] in
            try view(photo)
            try send()
            pause(3)
        }
    }

    // MARK: Questions and messages

    /// Among the first ones, because these are the likeliest to need a repair.
    func test02Questions() {
        let files = "left=Questions;right=" + Self.otherSide
        let delete = { [unowned self] in text("permanently removed").exists }
        let swiped: (String, String) throws -> Void = { [unowned self] name, pane in
            try swipe(row(name, pane), left: true)
            try tap(app.buttons.matching(NSPredicate(format: "label == %@", "Delete")).firstMatch, "Delete")
        }
        shoot("35-delete-swiped", files, until: delete) { try swiped("Drawing.txt", "A") }
        /// A tap beside the question before closes it.
        func next(_ steps: @escaping () throws -> Void) -> Go { Go { [unowned self] in beside(); try steps() } }
        shoot("35-delete-swiped-b", files, until: delete, going: next { try swiped("Letter.txt", "B") }) { try swiped("Letter.txt", "B") }
        let pressed: () throws -> Void = { [unowned self] in
            try press(row(Self.long + ".txt"))
            try choose("Delete…")
        }
        shoot("35-delete-long-pressed", files, until: delete, going: next(pressed), steps: pressed)
        let ticked: () throws -> Void = { [unowned self] in
            try tick(["Drawing.txt", Self.long + ".txt"])
            try options()
            try choose("Delete selected…")
        }
        shoot("35-delete-ticked", files, until: delete, going: next(ticked), steps: ticked)
        let exists = { [unowned self] in text("already exists in").exists }
        let send: () throws -> Void = { [unowned self] in
            try tick(["Drawing.txt", Self.long + ".txt"])
            try tap(app.buttons["send-A"], "Send")
        }
        shoot("35-name-exists", files, until: exists, going: next { [unowned self] in try tap(app.buttons["send-A"], "Send") }, steps: send)
        shoot("35-delete-grid", files + ";grid=3", until: delete) { [unowned self] in
            try press(row("Drawing.txt"))
            try choose("Delete…")
        }
        shoot("35-name-exists-tabs", "tabs=0;left=Questions;right=" + Self.otherSide, until: exists) { [unowned self] in
            try tick(Self.asked)
            try tap(app.buttons["send-A"], "Send")
        }
        shoot("35-name-exists-viewer", files, until: { [unowned self] in exists() && button("Skip").exists }) { [unowned self] in
            try view("Drawing.txt")
            _ = wait(5) { app.buttons["viewer-send"].isEnabled }
            try tap(app.buttons["viewer-send"], "Send to")
        }
        let noPC = { [unowned self] in button("Send when the PC connects").exists }
        shoot("35-no-pc", files, until: noPC) { [unowned self] in
            try options()
            try choose("Send report to PC")
        }
        let fromSettings: () throws -> Void = { [unowned self] in
            try settings()
            try scroll(to: button("Send report to PC"), "Send report to PC")
            try choose("Send report to PC")
        }
        shoot("35-no-pc-settings", files, until: noPC, going: next(fromSettings), steps: fromSettings)
        shoot("35-clear-results", "results", until: { [unowned self] in button("Clear results").exists }) { [unowned self] in
            try settings("logs-screen")
            try scroll(to: app.buttons["logs-clear-results"], "Clear results")
            try tap(app.buttons["logs-clear-results"], "Clear results")
        }
        let records: () throws -> Void = { [unowned self] in
            try scroll(to: app.buttons["logs-delete-records"], "Delete diagnostic records")
            try tap(app.buttons["logs-delete-records"], "Delete diagnostic records")
        }
        shoot("35-delete-records", "results", until: { [unowned self] in button("Delete records").exists }, going: next(records)) { [unowned self] in
            try settings("logs-screen")
            try records()
        }
        let startFull: () throws -> Void = { [unowned self] in
            try scroll(to: app.buttons["testing-start-benchmark"], "Start test")
            try tap(app.buttons["testing-start-benchmark"], "Start test")
        }
        // Turned to landscape, the row can end up below the screen and its question with it. A tap beside closes it, and it is asked again.
        let fullAgain: () throws -> Void = { [unowned self] in
            if button("Start the full test").exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap(); pause(0.8) }
            try startFull()
        }
        shoot("35-full-test", "target", until: { [unowned self] in
            let start = button("Start the full test")
            return start.exists && app.frame.contains(start.frame)
        }, again: Go(fullAgain)) { [unowned self] in
            try settings("testing-screen")
            let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Test files")).firstMatch
            try scroll(to: picker, "Test files")
            try tap(picker, "Test files")
            try tap(button(starting: "Full · one 4 GB file"), "Full · one 4 GB file")
            try startFull()
        }
        shoot("35-revoke-trust", "left=Long names;servers", until: { [unowned self] in text("can no longer reach this iPhone").exists }) { [unowned self] in
            try pcConnection()
            try scroll(to: named("Revoke trust"), "Revoke trust")
            try tap(named("Revoke trust"), "Revoke trust")
        }
    }

    func test36MessagesWithAField() {
        let files = "left=Questions;right=Long names"
        func ready(_ title: String) -> () -> Bool { { [unowned self] in alert(title)() && keyboard() } }
        shoot("36-compress", files, until: ready("Compress selected items"), again: turned) { [unowned self] in
            try tick(["Drawing.txt", Self.long + ".txt"])
            try options()
            try choose("Compress selected items…")
            try field()
        }
        /// Closes the message before with its Cancel.
        func next(_ steps: @escaping () throws -> Void) -> Go {
            Go { [unowned self] in
                try tap(app.alerts.firstMatch.buttons["Cancel"], "Cancel")
                try steps()
            }
        }
        func make(_ label: String) -> () throws -> Void {
            { [unowned self] in
                try options()
                try choose(label)
                try field()
            }
        }
        shoot("36-new-folder", files, until: ready("New folder"), going: next(make("New folder")), again: turned, steps: make("New folder"))
        shoot("36-new-text-file", files, until: ready("New text file"), going: next(make("New text file")), again: turned, steps: make("New text file"))
        shoot("36-extract-archive", "tabs=0;" + files, until: ready("Extract archive"), again: turned) { [unowned self] in
            try press(row("Packed drawings.zip"))
            try choose("Extract with password…")
            try field()
        }
        let locked: () throws -> Void = { [unowned self] in
            try tap(row("Locked drawings of the workshop.7z"), "Locked drawings of the workshop.7z")
            try field()
        }
        shoot("36-archive-password", "tabs=0;" + files, until: ready("Archive password"), going: next(locked), again: turned, steps: locked)
    }

    func test37Messages() {
        shoot("37-newexplorer", "left=Long names;right=Questions;notice", until: alert("NewExplorer"))
        shoot("37-settings", "left=Long names;testing-notice", until: alert("Settings")) { [unowned self] in try settings() }
        shoot("37-send-report", "left=Long names;report", until: alert("Send report"))
    }

    // MARK: Apple's own pages only have to open and close

    func test38ApplePages() {
        look(Self.looks[0])
        func check(_ name: String, _ screen: String, opened: () -> Bool, close: () throws -> Void, steps: () throws -> Void) {
            launch(screen)
            do {
                try steps()
                guard wait(15, opened) else { throw NotThere(what: name) }
                pause(1)
                save("apple-" + name)
                try close()
                guard wait(10, { !opened() && app.buttons["view-mode"].exists }) else { throw NotThere(what: "the app after " + name) }
                note("apple", name, "opened and closed")
            } catch {
                note("apple", name, "FAILED: " + ((error as? NotThere).map { "“\($0.what)” isn’t there" } ?? "\(error)"))
                save("failed-apple-" + name)
            }
        }
        check("share-sheet", "left=Questions", opened: { app.otherElements["ActivityListView"].exists || app.navigationBars["UIActivityContentView"].exists }, close: {
            if app.buttons["header.closeButton"].exists { app.buttons["header.closeButton"].tap() }
            else if button("Close").exists { button("Close").tap() }
            else { at(0.5, 0.12).tap() }
        }) {
            try press(row("Letter.txt"))
            try choose("Share")
        }
        check("files", "left=Questions", opened: { button("Cancel").exists }, close: { try choose("Cancel") }) {
            try places()
            try choose("Open a folder in this pane")
        }
        check("photo-picker", "left=Questions", opened: { button("Cancel").exists && !button("Choose photo…").isHittable }, close: {
            try choose("Cancel")
            pause(1)
            try tap(app.buttons["settings-done"], "Done")
        }) {
            try settings()
            try scroll(to: item("choose-background-photo"), "Choose photo")
            try tap(item("choose-background-photo"), "Choose photo")
        }
    }
}
