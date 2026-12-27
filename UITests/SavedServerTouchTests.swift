import XCTest

/// Build 81, after the review: a password stays with its server. On the pages for WebDAV, PCs and SFTP, a tap on a saved server
/// whose password isn't on the iPhone any more leaves the secret fields empty. The one of the server before must not stay there,
/// because "Connect" would send it to the wrong server. The same goes for a tap on a server that was found on the Wi-Fi.
///
/// The app gets the saved servers when it is opened and only for this test. Nothing is saved, and nothing is sent.
final class SavedServerTouchTests: XCTestCase {
    private let app = XCUIApplication()
    private var pageBar: XCUIElement?

    func testAWebDAVPasswordStaysWithItsServer() throws {
        launch("savedWebDAVServers.v1", ["one", "two"].map {
            ["urlString": "http://\($0).invalid:8088", "authKind": "basic", "username": "user-" + $0, "displayName": "Fixture " + $0, "isCompanion": false]
        })
        openPage("WebDAV server", inOtherConnections: true)
        tapServer("Fixture one")
        let password = app.secureTextFields.firstMatch
        type("nx-fixture-secret", into: password)
        XCTAssertFalse(isEmpty(password, "Password"), app.debugDescription)
        tapServer("Fixture two")
        waitForAField("user-two")
        scroll(to: password)
        XCTAssertTrue(isEmpty(password, "Password"), "the password of the server before is gone. " + app.debugDescription)
    }

    func testAPairingTokenStaysWithItsPC() throws {
        launch("savedWebDAVServers.v1", ["one", "two"].map {
            ["urlString": "https://\($0).invalid:8443", "authKind": "token", "username": "", "displayName": "Fixture " + $0, "isCompanion": true]
        })
        openPage("Add a PC", inOtherConnections: false)
        tapServer("Fixture one")
        let token = app.textFields["webdav-token-field"]
        type("NXFIXTURE", into: token)
        XCTAssertFalse(isEmpty(token, "Companion pairing token (e.g. K7JK-8BAZ-577T)"), app.debugDescription)
        tapServer("Fixture two")
        waitForAField("Fixture two")
        scroll(to: token)
        XCTAssertTrue(isEmpty(token, "Companion pairing token (e.g. K7JK-8BAZ-577T)"), "the token of the PC before is gone. " + app.debugDescription)
    }

    func testAnSFTPPasswordStaysWithItsServer() throws {
        launch("savedSFTPServers.v1", ["one", "two"].map { sftpServer($0, "password") })
        openPage("SFTP / SSH", inOtherConnections: true)
        tapServer("user-one@one.invalid")
        waitForAField("user-one")
        let password = app.secureTextFields.firstMatch
        type("nx-fixture-secret", into: password)
        XCTAssertFalse(isEmpty(password, "Password"), app.debugDescription)
        tapServer("user-two@two.invalid")
        waitForAField("user-two")
        scroll(to: password)
        XCTAssertTrue(isEmpty(password, "Password"), "the password of the server before is gone. " + app.debugDescription)
    }

    func testAnSFTPKeyAndItsPassphraseStayWithTheirServer() throws {
        launch("savedSFTPServers.v1", ["one", "two"].map { sftpServer($0, "privateKey") })
        openPage("SFTP / SSH", inOtherConnections: true)
        tapServer("user-one@one.invalid")
        waitForAField("user-one")
        // The field for the key has several lines, so iOS lists it as a text view.
        let hint = "Paste OpenSSH private key (Ed25519 / RSA / ECDSA)"
        let kinds = [XCUIElement.ElementType.textView, .textField].map { NSNumber(value: $0.rawValue) }
        let key = app.descendants(matching: .any).matching(NSPredicate(format: "elementType IN %@ AND (placeholderValue == %@ OR label == %@)", kinds, hint, hint)).firstMatch
        type("nx-fixture-key", into: key)
        // With words in it, this field has no hint any more, so "key" finds it only while it is empty.
        let filledKey = app.descendants(matching: .any).matching(NSPredicate(format: "elementType IN %@ AND value == %@", kinds, "nx-fixture-key")).firstMatch
        XCTAssertTrue(filledKey.waitForExistence(timeout: 5), app.debugDescription)
        let passphrase = app.secureTextFields.firstMatch
        type("nx-fixture-secret", into: passphrase)
        XCTAssertFalse(isEmpty(passphrase, "Key passphrase (optional)"), app.debugDescription)
        tapServer("user-two@two.invalid")
        waitForAField("user-two")
        scroll(to: key)
        XCTAssertFalse(filledKey.exists, "the key of the server before is gone. " + app.debugDescription)
        scroll(to: passphrase)
        XCTAssertTrue(isEmpty(passphrase, "Key passphrase (optional)"), "and its passphrase too. " + app.debugDescription)
    }

    // MARK: A server that was found on the Wi-Fi

    func testAFoundWebDAVServerGetsNoPasswordOfAnother() {
        launchWithFoundServers("savedWebDAVServers.v1")
        openPage("WebDAV server", inOtherConnections: true)
        type("nx-user\n", into: hint("Username"))
        let password = app.secureTextFields.firstMatch
        type("nx-fixture-secret\n", into: password)
        tapFound("Fixture one")
        find("http://192.0.2.21:8088", further: .up)
        find("Fixture one", further: .up)
        checkStays(password, "Password", "it was typed before an address was there")
        tapFound("Fixture one")
        checkStays(password, "Password", "the same address again")
        tapFound("Fixture two")
        says("Enter the password for Fixture two.")
        bring(password, further: .up)
        XCTAssertTrue(isEmpty(password, "Password"), "the password for the server before is gone. " + app.debugDescription)
        find("nx-user", further: .up)
        find("Fixture two", further: .up)
        find("http://192.0.2.22:8088", further: .up)
        // Its address is deleted, but the password was for it.
        type("nx-fixture-secret\n", into: password)
        empty("http://192.0.2.22:8088")
        checkStays(password, "Password", "only the address was deleted", further: .down)
        tapFound("Fixture one")
        says("Enter the password for Fixture one.")
        bring(password, further: .up)
        XCTAssertTrue(isEmpty(password, "Password"), "the password for the deleted address is gone. " + app.debugDescription)
        find("http://192.0.2.21:8088", further: .up)
    }

    func testAFoundPCGetsNoTokenOfAnother() {
        launchWithFoundServers("savedWebDAVServers.v1")
        openPage("Add a PC", inOtherConnections: false)
        let token = app.textFields["webdav-token-field"], words = "Companion pairing token (e.g. K7JK-8BAZ-577T)"
        type("NXFIXTURE\n", into: token)
        tapFound("Fixture one")
        find("http://192.0.2.21:8088", further: .up)
        checkStays(token, words, "it was typed before an address was there")
        tapFound("Fixture one")
        checkStays(token, words, "the same address again")
        tapFound("Fixture two")
        says("Enter the pairing token of Fixture two, or scan its QR code.")
        bring(token, further: .up)
        XCTAssertTrue(isEmpty(token, words), "the token for the PC before is gone. " + app.debugDescription)
        find("Fixture two", further: .up)
        find("http://192.0.2.22:8088", further: .up)
        // Its address is deleted, but the token was for it.
        type("NXFIXTURE\n", into: token)
        empty("http://192.0.2.22:8088")
        checkStays(token, words, "only the address was deleted", further: .down)
        tapFound("Fixture one")
        says("Enter the pairing token of Fixture one, or scan its QR code.")
        bring(token, further: .up)
        XCTAssertTrue(isEmpty(token, words), "the token for the deleted address is gone. " + app.debugDescription)
        find("http://192.0.2.21:8088", further: .up)
    }

    func testAFoundWindowsShareGetsNoPasswordOfAnother() {
        launchWithFoundServers("savedShares.v1")
        openPage("Network share (SMB)", inOtherConnections: true)
        type("nx-user\n", into: hint("Windows username"))
        let password = app.secureTextFields.firstMatch
        type("nx-fixture-secret\n", into: password)
        let search = app.buttons["find-devices"]
        bring(search, further: .up)
        search.tap()
        tapFound("Fixture one", further: .up)
        find("192.0.2.21", further: .up)
        checkStays(password, "Password", "it was typed before an address was there", further: .down)
        tapFound("Fixture one", further: .up)
        checkStays(password, "Password", "the same address again", further: .down)
        tapFound("Fixture two", further: .up)
        bring(password, further: .down)
        XCTAssertTrue(isEmpty(password, "Password"), "the password for the device before is gone. " + app.debugDescription)
        says("Enter the password for Fixture two.")
        find("nx-user", further: .up)
        find("192.0.2.22", further: .up)
        // Its address is deleted, but the password was for it.
        type("nx-fixture-secret\n", into: password)
        empty("192.0.2.22")
        checkStays(password, "Password", "only the address was deleted", further: .down)
        tapFound("Fixture one", further: .up)
        bring(password, further: .down)
        XCTAssertTrue(isEmpty(password, "Password"), "the password for the deleted address is gone. " + app.debugDescription)
        says("Enter the password for Fixture one.")
        find("192.0.2.21", further: .up)
    }

    /// Two servers are found on the Wi-Fi, whatever is really there, and none is saved.
    private func launchWithFoundServers(_ key: String) {
        app.launchEnvironment["NX_FOUND"] = "Fixture one=http://192.0.2.21:8088;Fixture two=http://192.0.2.22:8088"
        launch(key, [])
    }

    private func tapFound(_ name: String, further way: Way = .down) {
        step("Tap \(name)")
        let server = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        bring(server, further: way)
        server.tap()
        pause(0.8)
    }

    private func checkStays(_ field: XCUIElement, _ hint: String, _ why: String, further way: Way = .up) {
        bring(field, further: way)
        XCTAssertFalse(isEmpty(field, hint), why + ". " + app.debugDescription)
    }

    /// The page's own words near its end.
    private func says(_ words: String) { bring(app.staticTexts[words], further: .down) }

    /// A field with these words in it.
    private func find(_ words: String, further way: Way) {
        bring(app.textFields.matching(NSPredicate(format: "value == %@", words)).firstMatch, further: way)
    }

    /// Deletes the words of the field that has them.
    private func empty(_ words: String) {
        step("Delete \(words)")
        let field = app.textFields.matching(NSPredicate(format: "value == %@", words)).firstMatch
        bring(field, further: .up)
        // XCTest also takes a field for tappable that lies under the page's title, and then the tap hits the title.
        let title = app.navigationBars.allElementsBoundByIndex.map(\.frame.maxY).max() ?? 0
        for _ in 0..<4 where field.frame.minY < title { move(by: 0.25) }
        // Behind the last letter.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        pause(0.5)
        app.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: words.count) + "\n")
        pause(0.5)
        XCTAssertFalse(field.exists, app.debugDescription)
    }

    /// A field that is still empty.
    private func hint(_ words: String) -> XCUIElement {
        app.textFields.matching(NSPredicate(format: "placeholderValue == %@ OR label == %@", words, words)).firstMatch
    }

    private enum Way { case up, down }

    /// Moves the page until this can be tapped.
    private func bring(_ element: XCUIElement, further way: Way) {
        for _ in 0..<8 where !waitUntil(timeout: 1.5, { element.exists && element.isHittable }) { move(by: way == .up ? 0.25 : -0.2) }
        XCTAssertTrue(element.exists && element.isHittable, "\(element). " + app.debugDescription)
    }

    // MARK: Steps

    /// Opens the app with these saved servers, for this launch only: iOS reads the value of a launch argument before the saved one.
    private func launch(_ key: String, _ servers: [[String: Any]]) {
        continueAfterFailure = false
        let data = (try? JSONSerialization.data(withJSONObject: servers)) ?? Data()
        app.launchArguments += ["-" + key, "<" + data.map { String(format: "%02x", $0) }.joined() + ">"]
        app.launch()
        XCTAssertTrue(app.buttons["view-mode"].waitForExistence(timeout: 15), app.debugDescription)
    }

    private func sftpServer(_ name: String, _ kind: String) -> [String: Any] {
        ["host": name + ".invalid", "port": 22, "user": "user-" + name, "authKind": kind, "hostPublicKey": "", "fingerprint": "SHA256:fixture"]
    }

    private func openPage(_ name: String, inOtherConnections: Bool) {
        step("Open \(name)")
        let tab = app.buttons["tab-0"]
        if tab.exists && tab.isHittable { tab.tap() }
        let place = app.buttons["Pane A location"]
        XCTAssertTrue(place.waitForExistence(timeout: 15), app.debugDescription)
        // A saved folder may still be reopening after the launch.
        pause(2)
        place.tap()
        if inOtherConnections { choose("Other connections") }
        choose(name)
        let title = ["SFTP / SSH": "SFTP server", "Network share (SMB)": "Windows share"][name] ?? name
        let bar = app.navigationBars[title]
        XCTAssertTrue(bar.waitForExistence(timeout: 10), app.debugDescription)
        pageBar = bar
    }

    /// A menu that is taller than the screen allows scrolls, so its item may have to come into view first.
    private func choose(_ label: String) {
        let item = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 10), label + ". " + app.debugDescription)
        for _ in 0..<3 where !waitUntil(timeout: 1.5, { item.isHittable }) {
            let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: item.frame.midX, dy: app.frame.height * 0.55))
            from.press(forDuration: 0.01, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -app.frame.height * 0.3)), withVelocity: .fast, thenHoldForDuration: 0)
            pause(0.8)
        }
        item.tap()
        pause(0.5)
    }

    /// After typing, a saved server can sit partly behind the sheet title. Querying
    /// isHittable there can itself fail the test. Tap only a settled row inside the form.
    private func tapServer(_ name: String) {
        step("Tap \(name)")
        guard let bar = pageBar else { return XCTFail("The server form has no title bar.") }
        let server = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        let keyboard = app.keyboards.firstMatch
        let screen = app.frame
        var previous: CGRect?
        for _ in 0..<12 {
            guard bar.exists, !bar.frame.isEmpty else { pause(0.2); continue }
            let top = bar.frame.maxY + 6
            let bottom = keyboard.exists ? keyboard.frame.minY - 6 : screen.maxY
            let row = server.exists ? server.frame : .zero
            if row.isEmpty || row.minY < top {
                // Both saved rows precede all input fields.
                previous = nil
                move(by: 0.25)
            } else if row.maxY > bottom {
                previous = nil
                move(by: -0.12)
            } else if row == previous, screen.contains(row), server.isEnabled {
                let center = CGVector(dx: row.midX - screen.minX, dy: row.midY - screen.minY)
                app.coordinate(withNormalizedOffset: .zero).withOffset(center).tap()
                pause(0.5)
                return
            } else {
                previous = row
                pause(0.2)
            }
        }
        XCTFail("The saved server did not settle between the title and the keyboard.")
    }

    /// The form shows the server that was tapped.
    private func waitForAField(_ words: String) {
        let field = app.textFields.matching(NSPredicate(format: "value == %@", words)).firstMatch
        for _ in 0..<4 where !waitUntil(timeout: 2, { field.exists }) { move(by: -0.15) }
        XCTAssertTrue(field.exists, words + ". " + app.debugDescription)
    }

    private func type(_ words: String, into field: XCUIElement) {
        scroll(to: field)
        field.tap()
        pause(0.5)
        field.typeText(words)
        pause(0.5)
    }

    private func scroll(to field: XCUIElement) {
        for _ in 0..<8 where !waitUntil(timeout: 1.5, { field.exists && field.isHittable }) { move(by: -0.2) }
        XCTAssertTrue(field.exists && field.isHittable, app.debugDescription)
    }

    /// Moves the page in front, by a part of the screen's height. More than 0 shows what is further up.
    private func move(by part: CGFloat) {
        let from: CGFloat = app.keyboards.firstMatch.exists ? (part > 0 ? 0.25 : 0.48) : (part > 0 ? 0.4 : 0.7)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from + part)))
        pause(0.4)
    }

    /// An empty field says what belongs in it.
    private func isEmpty(_ field: XCUIElement, _ hint: String) -> Bool {
        let value = field.value as? String ?? ""
        return value.isEmpty || value == hint || value == field.placeholderValue
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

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
