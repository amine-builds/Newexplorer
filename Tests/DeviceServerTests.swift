import CryptoKit
import XCTest
@testable import Newexplorer

/// Build 85: this iPhone's own server answers a trusted PC about the iPhone and takes a text from it. The PIN isn't enough for that.
@MainActor
final class DeviceServerTests: XCTestCase {
    private let key = "device-server-key-0123456789abcdefghijklmnop"
    private let pc = String(repeating: "AB", count: 32)

    override func tearDown() {
        TrustedPCKeys.shared.set([])
        TextsFromPCs.shared.keep([])
        super.tearDown()
    }

    func testDetailsAndTextOnlyForATrustedPC() async throws {
        let bridge = USBBridgeService.shared
        bridge.stop()
        try bridge.start(iphonePort: 0, reversePort: 0)
        defer { bridge.stop() }
        let port = bridge.iphonePort, pin = bridge.pairingPin
        TrustedPCKeys.shared.set(owned: [(key, pc)])
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        func send(_ path: String, _ method: String = "GET", secret: String, item: String? = nil, body: Data? = nil) async throws -> (Data, Int) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = method
            request.httpBody = body
            request.setValue(secret, forHTTPHeaderField: "X-NX-Pin")
            if let item { request.setValue(item, forHTTPHeaderField: PassedText.header) }
            let (data, answer) = try await client.data(for: request)
            return (data, try XCTUnwrap(answer as? HTTPURLResponse).statusCode)
        }
        let device = "/_nx_usb/device", clipboard = "/_nx_usb/clipboard", item = "0123456789abcdef"

        // The caps say that both are here.
        let (caps, _) = try await send("/_nx_usb/caps", secret: pin)
        let words = try XCTUnwrap((JSONSerialization.jsonObject(with: caps) as? [String: Any])?["features"] as? [String])
        XCTAssertTrue(words.contains("device-v1") && words.contains("clipboard-v1"))

        // The PIN opens the shared places, and neither of these.
        let noDevice = try await send(device, secret: pin).1, noText = try await send(clipboard, "POST", secret: pin, item: item, body: Data("x".utf8)).1
        XCTAssertEqual([noDevice, noText], [403, 403])
        let nobody = try await send(device, secret: "wrong").1
        XCTAssertEqual(nobody, 401)
        XCTAssertTrue(TextsFromPCs.shared.items.isEmpty)

        // The trusted PC gets what is agreed.
        let (body, status) = try await send(device, secret: key)
        XCTAssertEqual(status, 200)
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(answer["system"] as? String, "ios")
        XCTAssertFalse((answer["model"] as? String ?? "").isEmpty)
        XCTAssertNil(answer["name"])
        XCTAssertNil(answer["network"])
        XCTAssertGreaterThan(answer["total"] as? Int64 ?? 0, 0)

        // A text: once, whole, and only one that fits.
        let long = String(repeating: "Grüße, ", count: 9000)
        for _ in 0..<2 {
            let sent = try await send(clipboard, "POST", secret: key, item: item, body: Data(long.utf8)).1
            XCTAssertEqual(sent, 200)
        }
        XCTAssertEqual(TextsFromPCs.shared.items[pc]?.text, long)
        TextsFromPCs.shared.taken(item)
        let again = try await send(clipboard, "POST", secret: key, item: item, body: Data(long.utf8)).1
        XCTAssertEqual(again, 200)
        XCTAssertNil(TextsFromPCs.shared.items[pc], "it was copied already")
        let codes = [try await send(clipboard, "POST", secret: key, body: Data("x".utf8)).1,
                     try await send(clipboard, "POST", secret: key, item: "0123456789abcdee", body: Data("  \n".utf8)).1,
                     try await send(clipboard, "POST", secret: key, item: "0123456789abcdee", body: Data([0xFF, 0xFE, 0x00])).1,
                     try await send(clipboard, "POST", secret: key, item: "0123456789abcdee", body: Data(repeating: 0x78, count: PassedText.mostCharacters + 1)).1]
        XCTAssertEqual(codes, [400, 400, 400, 413])
        XCTAssertNil(TextsFromPCs.shared.items[pc])
    }

    /// A text that comes in slowly: the PC is revoked or disconnected here before it is whole. Then nothing of it is shown.
    func testB85ATextIsTurnedDownWhenTheTrustEndedMeanwhile() async throws {
        let bridge = USBBridgeService.shared
        bridge.stop()
        try bridge.start(iphonePort: 0, reversePort: 0)
        defer { bridge.stop() }
        let port = bridge.iphonePort, key = self.key
        for ends in [false, true] {
            TrustedPCKeys.shared.set(owned: [(key, pc)])
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { Darwin.close(fd) }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            XCTAssertEqual(connected, 0)
            var wait = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            func put(_ text: String) { XCTAssertEqual(Darwin.send(fd, text, text.utf8.count, 0), text.utf8.count) }
            put("POST /_nx_usb/clipboard HTTP/1.1\r\nHost: 127.0.0.1\r\nX-NX-Pin: \(key)\r\n\(PassedText.header): 00112233445566778\(ends ? 1 : 0)\r\nContent-Length: 10\r\nConnection: close\r\n\r\nfirst")
            try await Task.sleep(nanoseconds: 400_000_000)
            if ends { TrustedPCKeys.shared.set(owned: []) }
            put(" half")
            let answer = await Task.detached { () -> String in
                var buffer = [UInt8](repeating: 0, count: 512)
                let count = Darwin.recv(fd, &buffer, buffer.count, 0)
                return String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
            }.value
            XCTAssertTrue(answer.hasPrefix(ends ? "HTTP/1.1 403" : "HTTP/1.1 200"), answer)
            XCTAssertEqual(TextsFromPCs.shared.items[pc]?.text, ends ? nil : "first half")
            TextsFromPCs.shared.keep([])
        }
    }

    /// The report of a copy says nothing about its PC. The key that it came with does, and with the PIN it stays unknown.
    func testB85ACopyIsKnownByThePCItCameFrom() async throws {
        let bridge = USBBridgeService.shared
        bridge.stop()
        try bridge.start(iphonePort: 0, reversePort: 0)
        defer { bridge.stop() }
        let port = bridge.iphonePort, pin = bridge.pairingPin
        TrustedPCKeys.shared.set(owned: [(key, pc)])
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        func report(_ id: String, secret: String, save: Bool, state: String = "copying") async throws {
            let words = ["id": id, "started": "1", "name": "film.mov", "index": "1", "count": "1", "bytes": "5", "total": "10", "speed": "1", "state": state,
                         "direction": save ? "iPhone to PC" : "PC to iPhone", "report": state == "copying" ? "1" : "2", "attempt": "0"]
                .merging(save ? ["control": "1", "saved": "0"] : [:]) { $1 }
            var url = URLComponents(string: "http://127.0.0.1:\(port)/_nx_usb/transfer-status")!
            url.queryItems = words.map { URLQueryItem(name: $0.key, value: $0.value) }
            var request = URLRequest(url: try XCTUnwrap(url.url))
            request.httpMethod = "POST"
            request.setValue(secret, forHTTPHeaderField: "X-NX-Pin")
            let (_, answer) = try await client.data(for: request)
            XCTAssertEqual((answer as? HTTPURLResponse)?.statusCode, 200)
        }
        let save = String(repeating: "5", count: 32), other = String(repeating: "6", count: 32), copy = String(repeating: "7", count: 32)
        try await report(save, secret: key, save: true)
        try await report(other, secret: pin, save: true)
        try await report(copy, secret: key, save: false)
        for _ in 0..<50 where bridge.pcSaves.count < 2 || bridge.pcTransfer == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(bridge.pcSaves.first { $0.id == save }?.snapshot.pc, pc)
        let unknown = try XCTUnwrap(bridge.pcSaves.first { $0.id == other })
        XCTAssertNil(unknown.snapshot.pc)
        XCTAssertEqual(bridge.pcTransfer?.pc, pc)
        try await report(save, secret: key, save: true, state: "done")
        try await report(other, secret: pin, save: true, state: "done")
        bridge.receiveTransferStatusForTests(nil)
    }

    /// Two saved PCs, and nobody answers at their addresses. While the first one copies, the link stays with it. Then it goes to the second one.
    func testB85TheLinkGoesToTheSecondPCAfterTheCopy() throws {
        let bridge = USBBridgeService.shared, settings = USBSettings.shared, saved = SavedWebDAVServers.shared
        let before = (settings.wifiLink, settings.wifiLinkServerID)
        bridge.stopAll()
        func made(_ name: String, _ pin: String, _ port: Int) -> SavedWebDAVServer {
            SavedWebDAVServer(urlString: "https://127.0.0.1:\(port)", authKind: .token, username: "", displayName: name, pinnedCertSHA256: pin, isCompanion: true)
        }
        let first = made("Fixture one", pc, 9), second = made("Fixture two", String(repeating: "CD", count: 32), 19)
        defer {
            bridge.receiveTransferStatusForTests(nil)
            bridge.stopAll()
            for one in [first, second] { saved.forget(one) }
            (settings.wifiLink, settings.wifiLinkServerID) = before
        }
        for one in [first, second] { XCTAssertTrue(saved.remember(one, auth: .token("fixture-token-0123456789"))) }
        settings.wifiLinkServerID = first.id
        settings.wifiLink = true
        bridge.refreshWiFiLink()
        XCTAssertEqual(bridge.linkedServerID, first.id)

        var copy = try XCTUnwrap(USBPCTransferSnapshot(query: ["id": "job1", "started": "1", "name": "film.mov", "index": "1", "count": "1", "bytes": "5",
                                                               "total": "10", "speed": "1", "state": "copying", "direction": "PC to iPhone"]))
        copy.pc = pc
        bridge.receiveTransferStatusForTests(copy)
        settings.wifiLinkServerID = second.id
        bridge.refreshWiFiLink()
        XCTAssertEqual(bridge.linkedServerID, first.id, "its copy goes on")
        XCTAssertEqual(bridge.linkWaitsFor, second.id)
        let rows = MyDevices().rows(bridge: bridge)
        XCTAssertEqual(rows.first { $0.server?.id == first.id }?.waits, false)
        XCTAssertEqual(rows.first { $0.server?.id == second.id }?.waits, true)

        // The second one is given up again: the link stays, and nobody waits.
        bridge.leaveLink(to: second)
        XCTAssertEqual(settings.wifiLinkServerID, first.id)
        XCTAssertTrue(settings.wifiLink)
        XCTAssertNil(bridge.linkWaitsFor)
        XCTAssertEqual(bridge.linkedServerID, first.id)

        settings.wifiLinkServerID = second.id
        bridge.refreshWiFiLink()
        XCTAssertEqual(bridge.linkWaitsFor, second.id)
        bridge.receiveTransferStatusForTests(nil)
        XCTAssertEqual(bridge.linkedServerID, second.id, "the copy has ended")
        XCTAssertNil(bridge.linkWaitsFor)
    }

    /// One PC sends a film and a photo to this iPhone at the same time, each in pieces and through this iPhone's own server. Another PC waits for the
    /// Wi-Fi link. Whichever ends first, the other one counts until its own end, and only then the link goes to the PC that waits.
    func testB85TwoSendsEachCountUntilTheirOwnEnd() async throws {
        let bridge = USBBridgeService.shared, settings = USBSettings.shared, saved = SavedWebDAVServers.shared
        let before = (settings.wifiLink, settings.wifiLinkServerID, settings.shareAppFiles)
        let mark = "two-sends-" + UUID().uuidString, client = URLSession(configuration: .ephemeral)
        bridge.stopAll()
        let servers = [("Fixture one", pc, 9), ("Fixture two", String(repeating: "CD", count: 32), 19)].map { name, pin, port in
            SavedWebDAVServer(urlString: "https://127.0.0.1:\(port)", authKind: .token, username: "", displayName: name, pinnedCertSHA256: pin, isCompanion: true)
        }
        defer {
            client.invalidateAndCancel()
            bridge.receiveTransferStatusForTests(nil)
            bridge.stopAll()
            for one in servers { saved.forget(one) }
            (settings.wifiLink, settings.wifiLinkServerID, settings.shareAppFiles) = before
            for one in (try? FileManager.default.contentsOfDirectory(at: Location.documents, includingPropertiesForKeys: nil)) ?? [] where one.lastPathComponent.hasPrefix(mark) {
                try? FileManager.default.removeItem(at: one)
            }
        }
        for one in servers { XCTAssertTrue(saved.remember(one, auth: .token("fixture-token-0123456789"))) }
        settings.shareAppFiles = true
        let bytes = Data(repeating: 7, count: 64), sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

        @discardableResult
        func call(_ method: String, _ route: String, _ code: Int, piece: Data? = nil) async throws -> [String: Any] {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(bridge.iphonePort)/_nx_usb/upload/" + route)))
            request.httpMethod = method
            request.httpBody = piece
            request.setValue(key, forHTTPHeaderField: "X-NX-Pin")
            if method == "POST" { request.setValue(sha, forHTTPHeaderField: USBUploadDigest.header) }
            let (data, answer) = try await client.data(for: request)
            XCTAssertEqual((answer as? HTTPURLResponse)?.statusCode, code, route)
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
        func begin(_ file: String) async throws -> String {
            let start = try await call("POST", "init?root=app_files&path=/\(mark)-\(file).bin&size=\(bytes.count)&job=\(file)&index=1&count=1", 201)
            return try XCTUnwrap(start["id"] as? String)
        }
        func until(_ what: String, _ met: () -> Bool) async throws {
            for _ in 0..<80 where !met() { try await Task.sleep(nanoseconds: 100_000_000) }
            XCTAssertTrue(met(), what)
        }

        for filmFirst in [false, true] {
            let round = filmFirst ? "b" : "a"
            settings.wifiLinkServerID = servers[0].id
            settings.wifiLink = true
            bridge.refreshWiFiLink()
            XCTAssertEqual(bridge.linkedServerID, servers[0].id)
            TrustedPCKeys.shared.set(owned: [(key, pc)])
            let film = try await begin("film-" + round), photo = try await begin("photo-" + round)
            try await until("both are known") { bridge.pcCopies.filter(\.runs).count == 2 }
            XCTAssertEqual(Set(bridge.pcCopies.map(\.pc)), [pc])
            // The other PC asks for the link.
            settings.wifiLinkServerID = servers[1].id
            bridge.refreshWiFiLink()
            XCTAssertEqual(bridge.linkWaitsFor, servers[1].id)

            let short = filmFirst ? film : photo, long = filmFirst ? photo : film
            try await call("PUT", short + "?offset=0", 200, piece: bytes)
            try await call("POST", short + "/commit", 201)
            // The other one goes on for longer than the bar of the short one stays.
            for step in 0..<12 {
                try await call("PUT", "\(long)?offset=\(step)", 200, piece: bytes.prefix(1))
                try await Task.sleep(nanoseconds: 400_000_000)
                XCTAssertTrue(bridge.pcCopying && bridge.holdsWakeToken, "step \(step) of round \(round)")
                XCTAssertEqual(bridge.linkedServerID, servers[0].id, "step \(step) of round \(round)")
            }
            XCTAssertEqual(NXReportScreen.copies(own: false, pc: bridge.pcCopies, saves: bridge.pcSaves), 1)
            try await call("PUT", long + "?offset=12", 200, piece: bytes.dropFirst(12))
            try await call("POST", long + "/commit", 201)
            try await until("nothing runs any more") { !bridge.pcCopying }
            try await until("the PC that waited has the link") { bridge.linkedServerID == servers[1].id }
            XCTAssertNil(bridge.linkWaitsFor)
        }
    }

    /// The app went to the background while a PC was copying, so the link stayed. After the last copy it pauses there, as it does when the app goes there
    /// with nothing to do. No other PC waits for it. A copy of this iPhone keeps it.
    func testB85TheLinkPausesInTheBackgroundAfterTheLastCopy() async throws {
        let bridge = USBBridgeService.shared, settings = USBSettings.shared, saved = SavedWebDAVServers.shared
        let before = (settings.wifiLink, settings.wifiLinkServerID), isBusy = bridge.isBusy
        let server = SavedWebDAVServer(urlString: "https://127.0.0.1:9", authKind: .token, username: "", displayName: "Fixture one", pinnedCertSHA256: pc, isCompanion: true)
        bridge.stopAll()
        defer {
            bridge.isBusy = isBusy
            bridge.enterForeground()
            bridge.receiveTransferStatusForTests(nil)
            bridge.stopAll()
            saved.forget(server)
            (settings.wifiLink, settings.wifiLinkServerID) = before
        }
        XCTAssertTrue(saved.remember(server, auth: .token("fixture-token-0123456789")))
        settings.wifiLinkServerID = server.id
        settings.wifiLink = true
        bridge.refreshWiFiLink()
        TrustedPCKeys.shared.set(owned: [(key, pc)])
        var own = false
        bridge.isBusy = { own }

        func words(_ id: String, _ started: Int, _ state: String, save: Bool = false) -> [String: String] {
            ["id": id, "started": String(started), "name": id, "index": "1", "count": "1", "bytes": state == "done" ? "10" : "5", "total": "10", "speed": "1", "state": state,
             "attempt": "0", "report": save ? (state == "done" ? "2" : "1") : "0", "control": save ? "1" : "0", "direction": save ? "iPhone to PC" : "PC to iPhone"]
        }
        func send(_ id: String, _ started: Int, _ state: String) throws {
            var snapshot = try XCTUnwrap(USBPCTransferSnapshot(query: words(id, started, state)))
            snapshot.pc = pc
            bridge.receiveTransferStatusForTests(snapshot)
        }
        func leave() {
            bridge.enterBackground(busy: own)
            XCTAssertFalse(bridge.isWiFiLinkPaused, "something runs")
        }
        func wait(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        func pauses(within seconds: Double, _ what: String) async throws {
            for _ in 0..<Int(seconds * 10) where !bridge.isWiFiLinkPaused { try await wait(0.1) }
            XCTAssertTrue(bridge.isWiFiLinkPaused, what)
            bridge.enterForeground()
            XCTAssertFalse(bridge.isWiFiLinkPaused)
        }

        // Two sends, whichever ends last.
        let starts = ["film": 1, "photo": 2]
        for (first, last) in [("film", "photo"), ("photo", "film")] {
            bridge.receiveTransferStatusForTests(nil)
            for id in ["film", "photo"] { try send(id, starts[id]!, "copying") }
            leave()
            try send(first, starts[first]!, "done")
            try await wait(3.5)
            XCTAssertFalse(bridge.isWiFiLinkPaused, "the \(last) still runs")
            try send(last, starts[last]!, "done")
            try await wait(1)
            XCTAssertFalse(bridge.isWiFiLinkPaused, "the last answer goes first")
            try await pauses(within: 6, "the \(last) was the last one")
        }

        // The PC goes away.
        bridge.receiveTransferStatusForTests(nil)
        try send("film", 1, "copying")
        leave()
        try await wait(6)
        XCTAssertFalse(bridge.isWiFiLinkPaused, "it may be heard again")
        try await pauses(within: 8, "nothing was heard for 8 seconds")

        // A save to the PC, through this iPhone's own server.
        let client = URLSession(configuration: .ephemeral), save = NXDiagnostics.newID()
        defer { client.invalidateAndCancel() }
        func report(_ state: String) async throws {
            var url = try XCTUnwrap(URLComponents(string: "http://127.0.0.1:\(bridge.iphonePort)/_nx_usb/transfer-status"))
            url.queryItems = words(save, 3, state, save: true).map { URLQueryItem(name: $0.key, value: $0.value) }
            var request = URLRequest(url: try XCTUnwrap(url.url))
            request.httpMethod = "POST"
            request.setValue(key, forHTTPHeaderField: "X-NX-Pin")
            let (_, answer) = try await client.data(for: request)
            XCTAssertEqual((answer as? HTTPURLResponse)?.statusCode, 200)
        }
        try await report("copying")
        for _ in 0..<50 where !bridge.pcCopying { try await wait(0.1) }
        leave()
        try await report("done")
        try await wait(1)
        XCTAssertFalse(bridge.pcCopying)
        XCTAssertFalse(bridge.isWiFiLinkPaused, "the last answer goes first")
        try await pauses(within: 6, "the save was the last one")

        // This iPhone copies too. Its own end asks again, as the main screen does.
        own = true
        bridge.receiveTransferStatusForTests(nil)
        try send("film", 1, "copying")
        leave()
        try send("film", 1, "done")
        try await wait(4.5)
        XCTAssertTrue(bridge.pcCopies.isEmpty)
        XCTAssertFalse(bridge.isWiFiLinkPaused, "this iPhone's own copy still runs")
        own = false
        bridge.enterBackground(busy: false)
        try await pauses(within: 1, "now nothing runs")
    }
}
