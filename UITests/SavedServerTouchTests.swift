import XCTest

/// Build 81, after the review: a password stays with its server. On the pages for WebDAV, PCs and SFTP, a tap on a saved server
/// whose password isn't on the iPhone any more leaves the secret fields empty. The one of the server before must not stay there,
/// because "Connect" would send it to the wrong server.
///
/// The app gets the saved servers when it is opened and only for this test. Nothing is saved, and nothing is sent.
final class SavedServerTouchTests: XCTestCase {
    private let app = XCUIApplication()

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
        XCTAssertTrue(app.navigationBars[name == "SFTP / SSH" ? "SFTP server" : name].waitForExistence(timeout: 10), app.debugDescription)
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

    /// The saved servers are at the top of the page.
    private func tapServer(_ name: String) {
        step("Tap \(name)")
        let server = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        for _ in 0..<8 where !waitUntil(timeout: 1.5, { server.exists && server.isHittable }) { move(by: 0.25) }
        XCTAssertTrue(server.exists && server.isHittable, name + ". " + app.debugDescription)
        server.tap()
        pause(0.5)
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
