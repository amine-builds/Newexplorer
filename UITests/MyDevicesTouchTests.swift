import XCTest

/// Build 85, after the review: what is chosen on My devices opens in the pane that was chosen, and the other pane stays as it is.
/// The test before only looked whether the choice was sent. No pane listened.
///
/// The app gets a made-up PC and a made-up server when it is opened, and only for this launch. A small WebDAV server inside this test
/// answers for both, at an address that only this iPhone can reach. Nothing is saved but the folder that each pane has open.
final class MyDevicesTouchTests: XCTestCase {
    private let app = XCUIApplication()
    private var paneA: XCUIElement { app.buttons["Pane A location"] }
    private var paneB: XCUIElement { app.buttons["Pane B location"] }

    func testOpenFilesOpensThePCInTheChosenPane() throws {
        continueAfterFailure = false
        let web = try FixtureWeb(["/pc": "On the PC.txt", "/files": "On the server.txt"])
        defer { web.stop() }
        let saved: [[String: Any]] = [
            ["urlString": "http://127.0.0.1:\(web.port)/pc", "authKind": "none", "username": "", "displayName": "Fixture PC", "isCompanion": true],
            ["urlString": "http://127.0.0.1:\(web.port)/files", "authKind": "none", "username": "", "displayName": "Fixture files", "isCompanion": false],
        ]
        let data = try JSONSerialization.data(withJSONObject: saved)
        app.launchArguments += ["-savedWebDAVServers.v1", "<" + data.map { String(format: "%02x", $0) }.joined() + ">"]
        app.launchEnvironment["NX_HERE"] = "Fixture PC"
        app.launch()
        let mode = app.buttons["view-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 15), app.debugDescription)
        if mode.label == "Show both panes" { mode.tap() }
        XCTAssertTrue(wait(10) { self.paneA.isHittable && self.paneB.isHittable }, app.debugDescription)
        openAppFiles(in: paneA)
        openAppFiles(in: paneB)

        // My devices > the PC > Open files > Open in pane B.
        openMyDevices()
        let row = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "device-row", "Fixture PC")).firstMatch
        tap(row, "the PC")
        tap(app.buttons["device-open-files"].firstMatch, "Open files")
        tap(app.menuItem("Open in pane B"), "Open in pane B")
        XCTAssertTrue(wait(20) { self.value(self.paneB) == "Fixture PC" }, "pane B still shows \(value(paneB)). " + app.debugDescription)
        XCTAssertTrue(app.buttons["item-B-On the PC.txt"].waitForExistence(timeout: 10), "the PC's files are in pane B. " + app.debugDescription)
        XCTAssertFalse(app.buttons["item-A-On the PC.txt"].exists, app.debugDescription)
        XCTAssertEqual(value(paneA), "App files", "pane A stays as it was")

        // The short menu of the same row, for the other pane.
        openMyDevices()
        XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
        row.press(forDuration: 1.2)
        tap(app.menuItem("Open in pane A"), "Open in pane A in the short menu")
        XCTAssertTrue(wait(20) { self.value(self.paneA) == "Fixture PC" }, "pane A still shows \(value(paneA)). " + app.debugDescription)
        XCTAssertTrue(app.buttons["item-A-On the PC.txt"].waitForExistence(timeout: 10), app.debugDescription)

        // Other servers.
        openMyDevices()
        let other = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Fixture files")).firstMatch
        for _ in 0..<5 where !(other.exists && other.isHittable) { app.swipeUp() }
        tap(other, "the other server")
        tap(app.menuItem("Open in pane B"), "Open in pane B")
        XCTAssertTrue(wait(20) { self.value(self.paneB) == "Fixture files" }, "pane B still shows \(value(paneB)). " + app.debugDescription)
        XCTAssertTrue(app.buttons["item-B-On the server.txt"].waitForExistence(timeout: 10), "the server's files are in pane B. " + app.debugDescription)
        XCTAssertEqual(value(paneA), "Fixture PC", "pane A stays as it was")

        // The next start doesn't look for the made-up server.
        openAppFiles(in: paneA)
        openAppFiles(in: paneB)
    }

    /// Build 87: a server at the address of a PC in the list. After one Yes it stands on the page of that PC, opens from there, and can be taken
    /// apart again. What was said about this made-up server stays in the settings of the app that is tested, and it concerns nothing else.
    func testB87AServerOnAPCStandsOnThePageOfThatPC() throws {
        continueAfterFailure = false
        let web = try FixtureWeb(["/files": "On the server.txt"])
        defer { web.stop() }
        let saved: [[String: Any]] = [
            ["urlString": "https://127.0.0.1:9", "authKind": "none", "username": "", "displayName": "Fixture PC", "isCompanion": true,
             "pinnedCertSHA256": String(repeating: "AB", count: 32)],
            ["urlString": "http://127.0.0.1:\(web.port)/files", "authKind": "none", "username": "", "displayName": "Fixture files", "isCompanion": false],
        ]
        let data = try JSONSerialization.data(withJSONObject: saved)
        app.launchArguments += ["-savedWebDAVServers.v1", "<" + data.map { String(format: "%02x", $0) }.joined() + ">"]
        app.launch()
        let mode = app.buttons["view-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 15), app.debugDescription)
        if mode.label == "Show both panes" { mode.tap() }
        XCTAssertTrue(wait(10) { self.paneA.isHittable && self.paneB.isHittable }, app.debugDescription)
        openAppFiles(in: paneA)
        openAppFiles(in: paneB)

        openMyDevices()
        let other = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "other-server-row", "Fixture files")).firstMatch
        let yes = app.buttons["is-this-pc-yes"]
        for _ in 0..<5 where !(yes.exists && yes.isHittable) { app.swipeUp() }
        XCTAssertTrue(other.exists, "until the answer it stands under Other servers. " + app.debugDescription)
        tap(yes, "Yes")
        XCTAssertTrue(wait(5) { !yes.exists && !other.exists }, "it goes to its PC. " + app.debugDescription)

        let row = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "device-row", "Fixture PC")).firstMatch
        let server = app.buttons["device-server"].firstMatch
        func openItsPage() {
            for _ in 0..<5 where !(row.exists && row.isHittable) { app.swipeDown() }
            tap(row, "the PC")
            XCTAssertTrue(app.buttons["device-back"].waitForExistence(timeout: 10), app.debugDescription)
            for _ in 0..<5 where !(server.exists && server.isHittable) { app.swipeUp() }
        }
        openItsPage()
        tap(server, "the server on the page of the PC")
        tap(app.menuItem("Open in pane B"), "Open in pane B")
        XCTAssertTrue(wait(20) { self.value(self.paneB) == "Fixture files" }, "pane B still shows \(value(paneB)). " + app.debugDescription)
        XCTAssertTrue(app.buttons["item-B-On the server.txt"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.buttons["is-this-pc-yes"].exists, "it was asked once")

        openMyDevices()
        openItsPage()
        tap(server, "the server on the page of the PC")
        tap(app.menuItem("This isn’t on this PC"), "This isn’t on this PC")
        XCTAssertTrue(wait(5) { !server.exists }, app.debugDescription)
        tap(app.buttons["device-back"], "My devices")
        XCTAssertTrue(app.buttons["devices-close"].waitForExistence(timeout: 5), app.debugDescription)
        for _ in 0..<5 where !(other.exists && other.isHittable) { app.swipeUp() }
        XCTAssertTrue(other.exists, "it stands under Other servers again. " + app.debugDescription)
        XCTAssertFalse(yes.exists, "nobody asks again")
        tap(app.buttons["devices-close"], "Close")
        openAppFiles(in: paneA)
        openAppFiles(in: paneB)
    }

    // MARK: Steps

    private func openMyDevices() {
        tap(app.buttons["my-devices-button"], "My devices")
        XCTAssertTrue(app.buttons["devices-close"].waitForExistence(timeout: 5), app.debugDescription)
    }

    private func openAppFiles(in pane: XCUIElement) {
        guard value(pane) != "App files" else { return }
        tap(pane, "the pane's location")
        let files = app.buttons["App files"].firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 5), app.debugDescription)
        files.tap()
        XCTAssertTrue(wait(10) { self.value(pane) == "App files" }, app.debugDescription)
    }

    private func value(_ pane: XCUIElement) -> String { pane.value as? String ?? "" }

    private func tap(_ element: XCUIElement, _ what: String) {
        XCTContext.runActivity(named: "Step: tap " + what) { _ in }
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(what) isn't there. " + app.debugDescription)
        // A button inside a menu's label is on the screen and still not "hittable" for XCTest.
        if !wait(3, { element.isHittable }) { return app.tapMiddle(of: element) }
        element.tap()
    }

    private func wait(_ seconds: TimeInterval, _ met: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !met() {
            guard Date() < end else { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return true
    }
}

/// A WebDAV server with one file in each folder. It listens on 127.0.0.1 alone.
private final class FixtureWeb {
    let port: UInt16
    private let listener: Int32
    private let folders: [String: String]

    init(_ folders: [String: String]) throws {
        self.folders = folders
        let door = socket(AF_INET, SOCK_STREAM, 0)
        listener = door
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) { one in
            one.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(door, $0, length) == 0 && listen(door, 16) == 0 && getsockname(door, $0, &length) == 0 }
        }
        port = UInt16(bigEndian: address.sin_port)
        guard ready, port != 0 else { throw XCTSkip("No port on this iPhone for the made-up server") }
        Thread.detachNewThread { [weak self] in
            while true {
                let one = accept(door, nil, nil)
                guard one >= 0 else { return }
                var on: Int32 = 1
                setsockopt(one, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { self?.answer(one); close(one) }
            }
        }
    }

    func stop() { close(listener) }

    private func answer(_ one: Int32) {
        var got = Data(), part = [UInt8](repeating: 0, count: 8192)
        let gap = Data("\r\n\r\n".utf8)
        // The head, and as many bytes after it as it says.
        while true {
            if let end = got.range(of: gap)?.upperBound {
                let head = String(decoding: got[..<end], as: UTF8.self).lowercased()
                let size = head.components(separatedBy: "content-length:").dropFirst().first.flatMap { Int($0.prefix { $0 != "\r" }.trimmingCharacters(in: .whitespaces)) } ?? 0
                if got.count - got.distance(from: got.startIndex, to: end) >= size { break }
            }
            let n = read(one, &part, part.count)
            guard n > 0 else { return }
            got.append(contentsOf: part[0..<n])
        }
        let head = String(decoding: got, as: UTF8.self), words = head.prefix { $0 != "\r" }.split(separator: " ")
        guard words.count > 1 else { return }
        send(one, Self.reply(method: String(words[0]), path: String(words[1]), deep: head.lowercased().contains("depth: 1"), folders: folders))
    }

    static func reply(method: String, path: String, deep: Bool, folders: [String: String]) -> String {
        let folder = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let file = folders[folder] else { return whole("404 Not Found", "") }
        switch method {
        case "OPTIONS": return whole("200 OK", "")
        case "PROPFIND":
            func entry(_ href: String, _ kind: String) -> String {
                "<D:response><D:href>\(href)</D:href><D:propstat><D:prop>\(kind)</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
            }
            let name = file.replacingOccurrences(of: " ", with: "%20")
            return whole("207 Multi-Status", "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
                + entry(folder + "/", "<D:resourcetype><D:collection/></D:resourcetype>")
                + (deep ? entry(folder + "/" + name, "<D:resourcetype/><D:getcontentlength>12</D:getcontentlength>") : "") + "</D:multistatus>")
        default: return whole("405 Method Not Allowed", "")
        }
    }

    private static func whole(_ status: String, _ body: String) -> String {
        "HTTP/1.1 \(status)\r\nDAV: 1\r\nContent-Type: application/xml; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
    }

    private func send(_ one: Int32, _ words: String) {
        let bytes = Array(words.utf8)
        var at = 0
        while at < bytes.count {
            let n = bytes[at...].withUnsafeBytes { write(one, $0.baseAddress, $0.count) }
            guard n > 0 else { return }
            at += n
        }
    }
}
