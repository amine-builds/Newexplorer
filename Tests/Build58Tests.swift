import Foundation
import Network
import XCTest
@testable import Newexplorer

/// An address that shows itself in the search on Wi-Fi, then the end of the search.
private func announced(_ url: String?, after wait: UInt64 = 0) -> AsyncStream<String> {
    AsyncStream { found in
        Task {
            if wait > 0 { try? await Task.sleep(nanoseconds: wait) }
            if let url { found.yield(url) }
            found.finish()
        }
    }
}

/// A tiny NewExplorer Companion stand-in on loopback: answers OPTIONS like a Companion and serves
/// byte ranges of one file. The first request for `freezeStart` gets its headers and then nothing,
/// like the piece that hung in build 57 ("Waiting for data…").
final class FreezingCompanion: @unchecked Sendable {
    let listener: NWListener
    let body: Data
    let freezeStart: Int
    /// Build 83 (NX083-01): the first piece of this length freezes, wherever it begins.
    let freezeLength: Int?
    private let lock = NSLock()
    private var froze = false
    private var frozeAt: Int?
    private var held: [NWConnection] = []
    private(set) var rangeRequests: [String] = []
    private(set) var port: UInt16 = 0

    init(body: Data, freezeStart: Int, freezeLength: Int? = nil) throws {
        self.body = body
        self.freezeStart = freezeStart
        self.freezeLength = freezeLength
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global())
            self?.serve(conn, buffer: Data())
        }
    }

    func start() throws {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            throw ExplorerError("listener did not start")
        }
        self.port = port
    }

    func stop() {
        listener.cancel()
        lock.withLock { held.forEach { $0.cancel() }; held.removeAll() }
    }

    var frozeOnce: Bool { lock.withLock { froze } }
    var frozenStart: Int? { lock.withLock { frozeAt } }
    var requestedRanges: [String] { lock.withLock { rangeRequests } }

    private func serve(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var all = buffer
            if let data { all.append(data) }
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else {
                if complete || error != nil { conn.cancel() } else { self.serve(conn, buffer: all) }
                return
            }
            let head = String(decoding: all[..<end.lowerBound], as: UTF8.self)
            let rest = Data(all[end.upperBound...])
            let lines = head.components(separatedBy: "\r\n")
            let method = lines.first?.split(separator: " ").first.map(String.init) ?? ""
            var range: String?
            for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
                range = line.dropFirst("range:".count).trimmingCharacters(in: .whitespaces)
            }
            let requestPath = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            self.answer(conn, method: method, path: requestPath, range: range) { keepGoing in
                if keepGoing { self.serve(conn, buffer: rest) }
            }
        }
    }

    private func answer(_ conn: NWConnection, method: String, path: String, range: String?, then: @escaping @Sendable (Bool) -> Void) {
        func send(_ status: String, _ headers: [String], _ payload: Data) {
            var text = "HTTP/1.1 \(status)\r\n"
            for h in headers { text += h + "\r\n" }
            text += "Content-Length: \(payload.count)\r\n\r\n"
            var out = Data(text.utf8)
            out.append(payload)
            conn.send(content: out, completion: .contentProcessed { _ in then(true) })
        }
        switch method {
        case "OPTIONS":
            send("200 OK", ["DAV: 1, 2", "Accept-Ranges: bytes",
                            "X-NewExplorer-Companion: 1", "X-NewExplorer-Version: 1.0.58",
                            "X-NewExplorer-Capabilities: range-download, measure"], Data())
        case "GET" where path.hasPrefix("/_nx/v1/measure?"):
            let query = URLComponents(string: path)?.queryItems?.first { $0.name == "path" }?.value
            if query == "/work/Folder A" {
                send("200 OK", [], Data(#"{"bytes":17,"files":3,"folders":1}"#.utf8))
            } else if query == "/work/Complete" {
                send("200 OK", [], Data(#"{"bytes":17,"files":3,"folders":1,"complete":true}"#.utf8))
            } else if query == "/work/Partial" {
                send("200 OK", [], Data(#"{"bytes":17,"files":3,"folders":1,"complete":false}"#.utf8))
            } else { send("404 Not Found", [], Data()) }
        case "GET":
            guard let range, range.hasPrefix("bytes=") else {
                send("404 Not Found", [], Data())
                return
            }
            let parts = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
            guard parts.count == 2, parts[0] <= parts[1], parts[1] < body.count else {
                send("416 Range Not Satisfiable", [], Data())
                return
            }
            let start = parts[0], last = parts[1]
            let shouldFreeze: Bool = lock.withLock {
                rangeRequests.append(range)
                if (start == freezeStart || last - start + 1 == freezeLength) && !froze {
                    froze = true
                    frozeAt = start
                    held.append(conn)
                    return true
                }
                return false
            }
            if shouldFreeze {
                // Headers, then silence: the connection stays open and no data comes.
                let text = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(last)/\(body.count)\r\nContent-Length: \(last - start + 1)\r\n\r\n"
                conn.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
                return
            }
            send("206 Partial Content", ["Content-Range: bytes \(start)-\(last)/\(body.count)"],
                 body.subdata(in: start..<(last + 1)))
        default:
            send("405 Method Not Allowed", [], Data())
        }
    }
}

final class Build58Tests: MadeUpCableTestCase {

    // MARK: Trust this PC

    func testTrustedKeysMatchOnlyExactly() {
        let keys = TrustedPCKeys()
        let key = TrustedPCs.newKey()
        XCTAssertEqual(key.count, 43)
        XCTAssertFalse(key.contains("+") || key.contains("/") || key.contains("="))
        XCTAssertFalse(keys.matches(key))
        keys.set([key])
        XCTAssertTrue(keys.matches(key))
        XCTAssertFalse(keys.matches(String(key.dropLast()) + "x"))
        XCTAssertFalse(keys.matches(""))
        keys.set([])
        XCTAssertFalse(keys.matches(key))
    }

    /// Build 76 (NX076-09): the Wi-Fi link carries no key. The PC uses the key of a pairing both sides
    /// approved; Build 58-75 sent it here, which the PC no longer saves.
    func testTheWiFiLinkRequestNeverCarriesAKey() {
        let target = PhoneWiFiLinkTarget(host: "192.168.1.20", port: 8443, token: "TOKEN-1",
                                         pinnedSHA256: "AB:CD", pcName: "MSI")
        let identity = PhoneWiFiLinkIdentity(id: "A1", name: "iPhone", version: "2.0.76")
        let request = String(decoding: PhoneWiFiLink.tunnelRequest(target: target, identity: identity), as: UTF8.self)
        XCTAssertFalse(request.contains("X-NX-Phone-Key"))
        XCTAssertTrue(request.contains("X-NX-Phone-Id: A1\r\n"))
    }

    /// Build 76 (NX076-09): trust needs the PC's approval, and it follows the certificate.
    @MainActor func testTrustNeedsThePCsApprovalAndFollowsTheCertificate() throws {
        let suite = "Build58Trust.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fp = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined(separator: ":")
        let pc = SavedWebDAVServer(urlString: "https://192.168.1.20:8443", authKind: .token, username: "",
                                   displayName: "MSI", pinnedCertSHA256: fp, isCompanion: true)
        let plainWebDAV = SavedWebDAVServer(urlString: "http://nas.local:8080", authKind: .basic, username: "a")
        let trust = TrustedPCs(defaults: defaults, keys: MemoryKeyStore())
        defer { trust.revoke(pc) }

        // Saved, not trusted: nothing is trusted by itself.
        XCTAssertFalse(trust.isTrusted(pc))
        XCTAssertNil(trust.beginPairing(for: plainWebDAV))
        let record = try XCTUnwrap(trust.beginPairing(for: pc))
        XCTAssertEqual(record.state, .pending)
        XCTAssertFalse(trust.isTrusted(pc))
        XCTAssertNil(trust.key(for: pc))
        let cred = try XCTUnwrap(trust.credentials(for: record.fingerprint))
        XCTAssertFalse(TrustedPCKeys.shared.matches(cred.key), "a pending key is never accepted")
        XCTAssertNotNil(trust.code(for: pc))

        XCTAssertTrue(trust.apply(PairingAnswer(state: .approved), fingerprint: record.fingerprint, pairingID: record.pairingID))
        XCTAssertTrue(trust.isTrusted(pc))
        let key = try XCTUnwrap(trust.key(for: pc))
        XCTAssertEqual(key, cred.key)
        XCTAssertTrue(TrustedPCKeys.shared.matches(key))

        // The PC got a new IP address: still the same certificate, so still trusted, same key.
        let moved = SavedWebDAVServer(urlString: "https://192.168.1.37:8443", authKind: .token, username: "",
                                      displayName: "MSI", pinnedCertSHA256: fp.uppercased(), isCompanion: true)
        XCTAssertTrue(trust.isTrusted(moved))
        XCTAssertEqual(trust.key(for: moved), key)

        // Revoked here: at once nothing is accepted from it, and it isn't the link's PC any more.
        trust.revoke(pc)
        XCTAssertFalse(trust.isTrusted(pc))
        XCTAssertNil(trust.key(for: pc))
        XCTAssertFalse(TrustedPCKeys.shared.matches(key))
        XCTAssertEqual(trust.preferredServer(in: [pc], lastUsedID: pc.id), nil)
    }

    // MARK: Fewer settings

    func testSMBAlwaysUsesTheRustEngineAndWebDAVAlwaysTheFastMode() throws {
        let suite = "Build58Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(SMBEngine.legacy.rawValue, forKey: SMBSettings.engineKey)
        defaults.set(WebDAVTransportMode.standard.rawValue, forKey: WebDAVSettings.modeKey)
        XCTAssertEqual(SMBSettings.currentEngine(defaults: defaults), .rust)
        XCTAssertEqual(WebDAVSettings.currentMode(defaults: defaults), .auto)
    }

    func testTheTopIconOnlyDescribesTheConnection() {
        XCTAssertEqual(USBBridgeStatusText.connectionLabel(usbPeer: nil, wifiReady: false, wifiPC: nil, pcBrowsing: false),
                       "Not connected to a PC")
        XCTAssertEqual(USBBridgeStatusText.connectionLabel(usbPeer: "MSI", wifiReady: true, wifiPC: "MSI", pcBrowsing: true),
                       "Connected to MSI over USB")
        XCTAssertEqual(USBBridgeStatusText.connectionLabel(usbPeer: nil, wifiReady: true, wifiPC: "MSI", pcBrowsing: false),
                       "Connected to MSI over Wi-Fi")
        XCTAssertEqual(USBBridgeStatusText.connectionLabel(usbPeer: nil, wifiReady: true, wifiPC: "MSI", pcBrowsing: true),
                       "MSI is browsing this iPhone over Wi-Fi")
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: false, wifiReady: true, pcBrowsing: true), "laptopcomputer.and.iphone")
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: true, wifiReady: true, pcBrowsing: true), "cable.connector.horizontal")
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: false, wifiReady: false, pcBrowsing: false), "conn-off")
    }

    // MARK: Find the PC again

    @MainActor func testAPCWithANewAddressIsTriedAtItsSavedPortFirst() {
        let pc = SavedWebDAVServer(urlString: "https://192.168.1.20:8443", authKind: .token, username: "",
                                   displayName: "MSI", pinnedCertSHA256: "AB", isCompanion: true)
        let urls = PCRefinder.candidateURLs(for: pc, resolved: [
            "https://192.168.1.37:8088", "https://192.168.1.37:8088", "http://192.168.1.40:8088",
            "https://192.168.1.20:8443", "https://192.168.1.20:9000", "https://127.0.0.1:8088"
        ])
        XCTAssertEqual(urls, ["https://192.168.1.37:8443", "https://192.168.1.37:8088", "https://192.168.1.20:9000"])
        for (kind, scheme) in [("_newexplorer._tcp", "https"), ("_webdavs._tcp", "https"), ("_webdav._tcp", "http")] {
            let server = DiscoveredWebDAVServer(id: kind, name: "Office", serviceType: kind,
                isCompanion: kind == "_newexplorer._tcp", endpoint: .service(name: "Office", type: kind, domain: "local.", interface: nil))
            XCTAssertEqual(server.scheme, scheme)
        }
    }

    @MainActor func testCompanionRediscoveryKeepsSameNamedPCsSeparate() throws {
        let suite = "rediscovery-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SavedWebDAVServers(defaults: defaults)
        func pc(_ host: String, _ byte: String) -> SavedWebDAVServer {
            SavedWebDAVServer(urlString: "https://\(host).invalid:8088", authKind: .token, username: "",
                displayName: "Office", pinnedCertSHA256: String(repeating: byte, count: 32), isCompanion: true)
        }
        let old = pc("old", "AB"), other = pc("other", "CD"), moved = pc("moved", "AB")
        defer { for record in [old, other, moved] { store.forget(record) } }
        let auth = WebDAVAuth.token("fixture")
        store.rememberConnection(old, auth: auth)
        store.rememberConnection(other, auth: auth)
        store.rememberConnection(moved, auth: auth)
        store.rememberConnection(moved, auth: auth)
        XCTAssertTrue(store.all.contains(other))
        XCTAssertTrue(store.all.contains(moved))
        if store.savedAuth(for: moved) != nil {
            XCTAssertEqual(store.all.count, 2)
            XCTAssertFalse(store.all.contains(old))
        } else {
            XCTAssertTrue(store.all.contains(old), "Keep the old record when saving the new token fails")
        }
    }

    /// Build 83, part 2 (3.2): when two panes restore the same moved PC at once, the first pane moves
    /// the saved entry and the second pane uses the moved same-certificate entry instead of failing.
    @MainActor func testBothPanesReconnectWhenFirstPaneMovesThePCEntry() async throws {
        let suite = "two-panes-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = MemoryKeyStore()
        let store = SavedWebDAVServers(defaults: defaults, keys: keys)
        let trust = TrustedPCs(defaults: defaults, keys: MemoryKeyStore())

        let fp = String(repeating: "AB", count: 32)
        let old = SavedWebDAVServer(urlString: "https://192.168.1.20:8443", authKind: .token, username: "",
                                    displayName: "Office", pinnedCertSHA256: fp, isCompanion: true)
        let auth = WebDAVAuth.token("secret-token")
        XCTAssertTrue(store.remember(old, auth: auth))

        let server = try FreezingCompanion(body: Data(), freezeStart: -1)
        try server.start()
        defer { server.stop() }
        let port = server.port
        let newURL = "https://192.168.1.37:8443"

        func connectMoved(_ url: String, _ auth: WebDAVAuth, _ pin: String, _ title: String) async -> (session: WebDAVSession, baseURL: String)? {
            guard url == newURL, pin == fp else { return nil }
            guard let session = try? await WebDAVSession.connect(url: "http://127.0.0.1:\(port)", link: .wifi, auth: .none, displayName: title) else { return nil }
            return (session, newURL)
        }

        // Pane 1 finishes discovery quickly and moves `old` -> `moved`; Pane 2 finishes discovery after the move.
        async let pane1 = PCRefinder.reconnect(old, auth: auth, store: store, trust: trust,
                                               search: { announced(newURL) }, connect: connectMoved)
        async let pane2 = PCRefinder.reconnect(old, auth: auth, store: store, trust: trust,
                                               search: { announced(newURL, after: 120_000_000) }, connect: connectMoved)
        let (s1, s2) = await (pane1, pane2)
        defer { s1?.disconnect(); s2?.disconnect() }
        XCTAssertNotNil(s1)
        XCTAssertNotNil(s2, "second pane must follow the moved same-certificate entry")
        XCTAssertEqual(store.all.count, 1)
        XCTAssertEqual(store.all.first?.urlString, newURL)

        // A pane restoring after the move finds the PC by its certificate and skips discovery. Build 87: also after the next start of the app.
        let spot = PaneSpot(kind: .webdav, place: PCPlace.shared, id: old.id, pc: fp)
        for one in [store, SavedWebDAVServers(defaults: defaults, keys: keys)] { XCTAssertEqual(spot.owner(in: one.all), one.all.first.map(PaneSpot.Owner.server)) }
        var discoveredAgain = false
        let s3 = await PCRefinder.reconnect(old, auth: auth, store: store, trust: trust,
                                            search: { discoveredAgain = true; return announced(nil) }, connect: connectMoved)
        defer { s3?.disconnect() }
        XCTAssertNotNil(s3)
        XCTAssertFalse(discoveredAgain, "already-moved entry should be tried directly without re-discovering")

        // Forgetting the moved entry clears both lookup paths.
        if let moved = store.all.first { store.forget(moved) }
        XCTAssertNil(PCRefinder.currentEntry(for: old, in: store))
        XCTAssertEqual(spot.owner(in: store.all), .gone)
    }

    /// Build 83, part 2 (3.4): QR pairing replaces older Companion entries without a certificate on the same host,
    /// while leaving entries with another certificate, non-Companion servers, and other hosts untouched.
    @MainActor func testQRCodePairingReplacesUnencryptedCompanionEntryAtSameHost() throws {
        let suite = "qr-replace-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = MemoryKeyStore()
        let store = SavedWebDAVServers(defaults: defaults, keys: keys)
        let settings = USBSettings(defaults: defaults)

        let fpA = String(repeating: "AA", count: 32)
        let fpB = String(repeating: "BB", count: 32)
        let plainSameHost = SavedWebDAVServer(urlString: "http://192.168.1.20:8088", authKind: .token, username: "",
                                              displayName: "Old PC", pinnedCertSHA256: nil, isCompanion: true)
        let otherCertSameHost = SavedWebDAVServer(urlString: "https://192.168.1.20:8443", authKind: .token, username: "",
                                                  displayName: "Other PC", pinnedCertSHA256: fpB, isCompanion: true)
        let webdavSameHost = SavedWebDAVServer(urlString: "http://192.168.1.20:8080", authKind: .basic, username: "u",
                                               displayName: "NAS", pinnedCertSHA256: nil, isCompanion: false)
        let plainOtherHost = SavedWebDAVServer(urlString: "http://192.168.1.99:8088", authKind: .token, username: "",
                                               displayName: "Other Plain", pinnedCertSHA256: nil, isCompanion: true)
        let scanned = SavedWebDAVServer(urlString: "https://192.168.1.20:8444", authKind: .token, username: "",
                                        displayName: "My PC", pinnedCertSHA256: fpA, isCompanion: true)

        XCTAssertTrue(store.remember(plainSameHost, auth: .token("old")))
        XCTAssertTrue(store.remember(otherCertSameHost, auth: .token("other")))
        XCTAssertTrue(store.remember(webdavSameHost, auth: .basic(username: "u", password: "p")))
        XCTAssertTrue(store.remember(plainOtherHost, auth: .token("other-plain")))

        // Key storage failure must not remove the old entry.
        keys.failSets = true
        CompanionPairing.savePaired(scanned, auth: .token("new"), in: store, settings: settings)
        XCTAssertTrue(store.all.contains(plainSameHost))
        keys.failSets = false

        CompanionPairing.savePaired(scanned, auth: .token("new"), in: store, settings: settings)
        XCTAssertFalse(store.all.contains(plainSameHost), "unencrypted Companion entry at same host must go away")
        XCTAssertTrue(store.all.contains(scanned))
        XCTAssertTrue(store.all.contains(otherCertSameHost), "entry with another certificate must stay")
        XCTAssertTrue(store.all.contains(webdavSameHost), "non-Companion WebDAV server must stay")
        XCTAssertTrue(store.all.contains(plainOtherHost), "other host must stay")
        XCTAssertEqual(settings.wifiLinkServerID, scanned.id)
    }

    func testCompanionFolderProgressAddsFilesAndLeavesFailedMeasurementsUnknown() async throws {
        let server = try FreezingCompanion(body: Data(), freezeStart: -1)
        try server.start()
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(server.port)", link: .usb, auth: .none)
        defer { session.disconnect() }
        let origin = Location.webdav(session, "/work")
        let folder = Entry(id: "a", name: "Folder A", isFolder: true, bytes: nil, date: nil)
        let file = Entry(id: "b", name: "one", isFolder: false, bytes: 5, date: nil)
        let planned = await Transfer.plannedBytes([file, folder], from: origin)
        XCTAssertEqual(planned, 22)
        let missing = await Transfer.plannedBytes([folder], from: .webdav(session, "/missing"))
        XCTAssertNil(missing)
        let huge = Entry(id: "c", name: "big", isFolder: false, bytes: Int64.max, date: nil)
        let overflow = await Transfer.plannedBytes([huge, file], from: origin)
        XCTAssertNil(overflow)
    }

    @MainActor func testIncompleteCompanionMeasureShowsInfoNumbersWithoutBarTotal() async throws {
        let server = try FreezingCompanion(body: Data(), freezeStart: -1)
        try server.start()
        defer { server.stop() }
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(server.port)", link: .usb, auth: .none)
        defer { session.disconnect() }
        let origin = Location.webdav(session, "/work")
        let partial = Entry(id: "p", name: "Partial", isFolder: true, bytes: nil, date: nil)
        let complete = Entry(id: "c", name: "Complete", isFolder: true, bytes: nil, date: nil)
        let file = Entry(id: "f", name: "one", isFolder: false, bytes: 5, date: nil)

        // Info still shows numbers when the PC returned a partial count.
        let sections = try await MediaInfo.folderSections(partial, in: origin)
        let rows = sections.flatMap(\.rows)
        XCTAssertEqual(rows.first { $0.label == "Contains" }?.value, "3 files, 1 folder")
        XCTAssertNotNil(rows.first { $0.label == "Size" }?.value)

        // The transfer bar drops the total for an incomplete folder, and uses it when complete.
        let plannedPartial = await Transfer.plannedBytes([file, partial], from: origin)
        XCTAssertNil(plannedPartial)
        let plannedComplete = await Transfer.plannedBytes([file, complete], from: origin)
        XCTAssertEqual(plannedComplete, 22)
    }

    // MARK: A frozen piece

    /// Build 57 could sit on "Waiting for data…" when one piece of a parallel download hung: it waited
    /// 35 s for that piece. Now a piece that gets no data is dropped and asked for again in about 12 s.
    func testAFrozenPieceIsAskedForAgainAndTheFileArrivesWhole() async throws {
        let size = 8 * 1024 * 1024
        let body = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let server = try FreezingCompanion(body: body, freezeStart: 4_194_304)
        try server.start()
        defer { server.stop() }

        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(server.port)", link: .usb, auth: .none)
        defer { session.disconnect() }
        XCTAssertTrue(session.capabilities.isCompanion)
        XCTAssertTrue(session.capabilities.supportsRangeDownload)

        let out = FileManager.default.temporaryDirectory.appendingPathComponent("frozen-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: out) }
        let started = Date()
        try await session.downloadFile(atPath: "/frozen.bin", to: out, knownSize: Int64(size), mode: .auto)
        let took = Date().timeIntervalSince(started)

        XCTAssertTrue(server.frozeOnce)
        XCTAssertEqual(server.requestedRanges.filter { $0 == "bytes=4194304-8388607" }.count, 2,
                       "the frozen piece is asked for a second time")
        XCTAssertEqual(try Data(contentsOf: out), body)
        XCTAssertLessThan(took, 30, "the frozen piece is retried in seconds, not after a long wait")
    }

    /// Build 83 (NX083-01): over Wi-Fi a large piece that gets no answer isn't asked for again as a whole. Its range comes in
    /// small pieces, beginning at the same place.
    func testOverWiFiAFrozenPieceComesAgainInSmallPieces() async throws {
        let size = 8 * 1024 * 1024
        let body = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let server = try FreezingCompanion(body: body, freezeStart: -1, freezeLength: 1_048_576)
        try server.start()
        defer { server.stop() }

        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(server.port)", link: .wifi, auth: .none)
        defer { session.disconnect() }

        let out = FileManager.default.temporaryDirectory.appendingPathComponent("frozen-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: out) }
        let meter = TransferMeter()
        let started = Date()
        try await session.downloadFile(atPath: "/frozen.bin", to: out, knownSize: Int64(size), meter: meter, mode: .auto)
        let took = Date().timeIntervalSince(started)

        XCTAssertTrue(server.requestedRanges.contains("bytes=0-131071"), "the first pieces are small")
        let start = try XCTUnwrap(server.frozenStart, "the pieces grew to 1 MiB")
        XCTAssertEqual(server.requestedRanges.filter { $0.hasPrefix("bytes=\(start)-") },
                       ["bytes=\(start)-\(start + 1_048_575)", "bytes=\(start)-\(start + 131_071)"])
        XCTAssertEqual(try Data(contentsOf: out), body)
        XCTAssertEqual(meter.bytes, Int64(size))
        XCTAssertGreaterThan(took, 11, "the frozen piece had its 12 seconds")
        XCTAssertLessThan(took, 30)
    }
}

/// The trusted PCs' keys kept in memory, so the test doesn't depend on the simulator's Keychain.
/// Build 76: `failSets` makes every save fail, like a Keychain that refuses.
final class MemoryKeyStore: TrustKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]
    var failSets = false
    var locked = false
    var accounts: [String] { lock.withLock { Array(items.keys) } }
    func get(account: String) -> String? { lock.withLock { locked ? nil : items[account] } }
    @discardableResult func set(_ secret: String, account: String) -> Bool {
        lock.withLock {
            if failSets { return false }
            items[account] = secret
            return true
        }
    }
    func remove(account: String) { lock.withLock { items[account] = nil } }
}
