import CryptoKit
import Network
import Security
import XCTest
@testable import Newexplorer

/// Build 86: what only runs with the iPhone's own network and Keychain. No test calls an address in the internet: it has to be refused
/// before anything is sent. The door itself is tried on the PC's side (`Companion/src/away/door/tests.rs`).
final class Build86WayTests: XCTestCase {
    /// No password, no token, and not even a question without one.
    func testB86NothingGoesUnencryptedIntoTheInternet() async {
        for auth in [WebDAVAuth.basic(username: "name", password: "secret"), .token("K7JK-8BAZ-577T"), .none] {
            for address in ["http://203.0.113.7:8080/dav", "203.0.113.7:8080", "http://dav.example.com", "HTTP://dav.example.com/files", "http://0xCB007107"] {
                let began = ProcessInfo.processInfo.systemUptime
                do {
                    let session = try await WebDAVSession.connect(url: address, link: .wifi, auth: auth)
                    session.disconnect()
                    XCTFail(address)
                } catch { XCTAssertEqual(error.localizedDescription, PlainHTTP.refused, address) }
                XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 1, "it asks nobody")
            }
        }
    }

    /// A server at home that sends the app on to the internet without encryption.
    func testB86AServerCantSendTheAppOnWithoutEncryption() async throws {
        let server = try PlainWebDAVServer()
        defer { server.stop() }
        server.write("/a.txt", "hello")
        let session = try await server.start()
        defer { session.disconnect() }
        server.way = { $0.method == "PROPFIND" ? .sendsTo("http://203.0.113.7/dav/") : nil }
        do { _ = try await session.entries("/"); XCTFail("it went on") } catch { XCTAssertEqual(error.localizedDescription, PlainHTTP.refusedRedirect) }
        server.way = nil
        let rows = try await session.entries("/")
        XCTAssertEqual(rows.map(\.name), ["a.txt"], "the server itself stays open")
    }

    /// From outside there is no way without the key, whoever asks for it, and a key goes nowhere else.
    func testB86NoWayFromOutsideWithoutTheKey() async {
        do {
            _ = try await WebDAVSession.connect(url: "https://203.0.113.7:28431", link: .away, auth: .token("x"), pinnedCertSHA256: String(repeating: "A", count: 64))
            XCTFail("without a key")
        } catch { XCTAssertEqual(error.localizedDescription, AwayWords.isOff) }
        let server = SavedWebDAVServer(urlString: "https://192.168.1.50:8443", authKind: .token, username: "", pinnedCertSHA256: String(repeating: "A", count: 64), isCompanion: true)
        do { _ = try await AwayWay.open(server); XCTFail("before Face ID") } catch { XCTAssertEqual(error.localizedDescription, AwayWords.locked) }
    }

    /// The network goes while a copy reads a subfolder. It waits and asks, as it does in the middle of a file, and it ends well when the PC
    /// answers again. This takes about 10 seconds: so long the copy waits before it asks.
    func testB86ACopyThatLosesTheNetworkInASubfolderAsks() async throws {
        /// Nothing answers at home, and Away is open.
        struct OnlyOutside: CompanionRouteSource {
            func session(_ link: CompanionLink, peerID: String) async -> WebDAVSession? { nil }
            func trustedOverWiFi(_ session: WebDAVSession) async -> Bool { true }
            func isOpenFromOutside(_ peerID: String) async -> Bool { true }
        }
        let before = CompanionTransportRouter.source
        CompanionTransportRouter.source = OnlyOutside()
        defer { CompanionTransportRouter.source = before }
        let pc = try PlainWebDAVServer(), local = try Files.workspace(), line = Line86()
        defer { pc.stop(); try? Files.fm.removeItem(at: local) }
        for folder in ["/Photos", "/Photos/Summer", "/Photos/Summer/Beach"] { pc.write(folder, nil) }
        pc.way = { request in
            if request.method == "PROPFIND", request.path == "/Photos/Summer" { line.breaksOnce() }
            if line.isGone { return .hangsUp(applies: false) }
            return MadeUpDoor.companion(request.method, request.path).map { .says($0.headers, $0.text) }
        }
        let session = try await pc.start()
        defer { session.disconnect() }
        XCTAssertNotNil(session.router, "the made-up PC is a Companion")
        let meter = TransferMeter()
        meter.away = AwayChoice(began: "another network")
        let copying = Task {
            try await Transfer.downloadWebDAV(Entry(id: "Photos", name: "Photos", isFolder: true, bytes: nil, date: nil), session: session, from: "/",
                                              to: local.appendingPathComponent("Photos"), meter: meter)
        }
        for _ in 0..<300 where meter.away?.isAsking != true { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(meter.away?.isAsking == true, "it asks")
        XCTAssertTrue(line.isGone)
        line.comesBack()
        try await copying.value
        XCTAssertTrue(Files.fm.fileExists(atPath: local.appendingPathComponent("Photos/Summer/Beach").path))
        XCTAssertFalse(meter.away?.isWaiting == true)
    }

    /// The whole way through a door on this iPhone itself, with TLS 1.3 and a certificate as the PC makes it: a name that says nothing, and
    /// nothing else in it. iOS has to take it, and ask for the key only after it. Somebody else's door gets no key, and no door sends the app on.
    func testB86ThroughAMadeUpDoor() async throws {
        let store = AwayKeychain.shared, number = "test" + AwayKey.newNumber(), signer = try MadeUpCertificate.key()
        defer { store.remove(number); MadeUpDoor.forgetKey() }
        let publicKey: String
        do { publicKey = try store.make(number) } catch { throw XCTSkip("This test app has no Keychain.") }
        let certificate = try MadeUpCertificate.make(for: MadeUpCertificate.data(hex: publicKey), name: "phone", signedBy: signer)
        try store.keep(certificate, number)
        let identity = try XCTUnwrap(store.identity(certificate)), lock = try MadeUpDoor.newKey()
        let door = try MadeUpDoor(lock.identity), port = try door.start(), pc = MadeUpDoor.peer
        defer { door.stop() }
        func pass(_ certificate: Data) -> AwayPass { AwayPass(pin: SHA256.hash(data: certificate).map { String(format: "%02X", $0) }.joined(), identity: identity) }
        func open(_ pass: AwayPass) async throws {
            try await WebDAVSession.connect(url: "https://127.0.0.1:\(port)", link: .away, auth: .token("token"), pinnedCertSHA256: pc, pass: pass).disconnect()
        }
        let right = pass(lock.certificate)
        XCTAssertNil(right.show(), "nobody has looked at the door yet")
        try await open(right)
        XCTAssertTrue(right.wasShown)
        XCTAssertEqual(Set(door.keys), [certificate])

        door.forget()
        let wrong = pass(Data([1, 2, 3]))
        do { try await open(wrong); XCTFail("another door") } catch { XCTAssertTrue(error is WebDAVCertificateChallenge, "\(error)") }
        XCTAssertFalse(wrong.wasShown)
        XCTAssertEqual(door.keys, [])
        XCTAssertEqual(door.paths, [], "nothing was sent")

        door.sendsOn = true
        do { try await open(pass(lock.certificate)); XCTFail("it went on") } catch {}
        XCTAssertFalse(door.paths.isEmpty)
        XCTAssertFalse(door.paths.contains("/elsewhere"), "\(door.paths)")
    }

    /// "Turn off", "Disconnect" and "Revoke trust", as the page calls them, each end a "Set up" that waits for the PC. The PC here isn't saved.
    @MainActor
    func testB86ThreeButtonsEndASetUp() async throws {
        let pc = String(repeating: "E6", count: 32), bridge = USBBridgeService.shared
        let server = SavedWebDAVServer(urlString: "https://192.168.1.50:8443", authKind: .token, username: "", pinnedCertSHA256: pc, isCompanion: true)
        for end in [{ bridge.turnOffAway(pc) }, { bridge.setTrustDisconnected(true, for: server) }, { bridge.revokeTrust(server) }] as [@MainActor () -> Void] {
            let steps = Steps86()
            let task = AwaySetUp.shared.begin(pc) { step in
                steps.all.append(step.method)
                return AwayKeyAnswer(state: step.method == "DELETE" ? .cancelled : .waiting)
            }
            for _ in 0..<100 where steps.all.isEmpty && AwaySetUp.shared.states[pc] == .waiting { try await Task.sleep(nanoseconds: 10_000_000) }
            if steps.all.isEmpty { AwaySetUp.shared.seen(pc); throw XCTSkip("This test app has no Keychain.") }
            end()
            XCTAssertNil(AwaySetUp.shared.states[pc])
            await task?.value
            for _ in 0..<100 where steps.all.last != "DELETE" { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertEqual(steps.all.last, "DELETE", "the PC hears it too")
        }
    }

    /// Info.plist names the public addresses one block at a time, so that what was so at home stays so: there iOS still knows only its own
    /// rule for local networks.
    func testB86InfoPlistNamesThePublicAddressesAndNoneAtHome() throws {
        let setting = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any])
        XCTAssertEqual(setting["NSAllowsLocalNetworking"] as? Bool, true)
        XCTAssertNil(setting["NSAllowsArbitraryLoads"])
        let blocks = try XCTUnwrap(setting["NSExceptionDomains"] as? [String: [String: Any]])
        var ranges: [ClosedRange<UInt32>] = []
        for (name, rules) in blocks {
            let parts = name.split(separator: "/"), ip = try XCTUnwrap(PlainHTTP.ipv4(String(parts[0])), name), bits = try XCTUnwrap(UInt32(parts[1]), name)
            let first = ip.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, size = UInt32.max >> bits
            XCTAssertEqual(first & size, 0, name)
            ranges.append(first...(first | size))
            XCTAssertEqual(rules.keys.sorted(), ["NSExceptionAllowsInsecureHTTPLoads"], name)
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        for (one, next) in zip(ranges, ranges.dropFirst()) { XCTAssertLessThan(one.upperBound, next.lowerBound) }
        func isNamed(_ ip: [UInt8]) -> Bool {
            let number = ip.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return ranges.contains { $0.contains(number) }
        }
        // The first and the last address of each block of 65536, up to where the addresses for one computer end.
        for a in UInt8(1)...223 {
            for b in UInt8.min...255 {
                for ip in [[a, b, 0, 0], [a, b, 255, 255]] { XCTAssertEqual(isNamed(ip), !PlainHTTP.isHomeIPv4(ip), "\(ip)") }
            }
        }
        XCTAssertNotNil(Bundle.main.object(forInfoDictionaryKey: "NSFaceIDUsageDescription"), "without it the app ends when it asks")
    }

    /// The real Keychain, where the test app may use it. The PC's certificate is missing here, so the last step is only tried with a wrong one.
    func testB86TheKeyInTheKeychain() throws {
        let store = AwayKeychain.shared, number = "test" + AwayKey.newNumber()
        defer { store.remove(number) }
        let publicKey: String
        do { publicKey = try store.make(number) } catch { throw XCTSkip("This test app has no Keychain.") }
        XCTAssertEqual(publicKey.count, 130)
        XCTAssertTrue(publicKey.hasPrefix("04") && publicKey.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        XCTAssertNotEqual(try store.make(number), publicKey, "a new one each time")
        XCTAssertThrowsError(try store.keep(Data([1, 2, 3]), number))
        XCTAssertNil(store.identity(Data([1, 2, 3])))
    }

    func testB86ANameBecomesItsAddress() async {
        let address = await AwayWay.ipv4(of: "203.0.113.7"), here = await AwayWay.ipv4(of: "localhost"), nothing = await AwayWay.ipv4(of: "nothing.invalid", within: 5)
        XCTAssertEqual([address, here], ["203.0.113.7", "127.0.0.1"])
        XCTAssertNil(nothing)
        XCTAssertEqual(AwayWay.url("203.0.113.7", 28_431, path: "/"), "https://203.0.113.7:28431")
        XCTAssertEqual(AwayPass.withColons("ABCDEF"), "AB:CD:EF")
    }
}

// MARK: - Made up

@MainActor
private final class Steps86 { var all: [String] = [] }

private final class Line86: @unchecked Sendable {
    private let lock = NSLock()
    private var gone = false, was = false
    var isGone: Bool { lock.withLock { gone } }
    func breaksOnce() { lock.withLock { if !was { gone = true; was = true } } }
    func comesBack() { lock.withLock { gone = false } }
}

/// A certificate as the PC makes it (`Companion/src/away/keys.rs`): P-256, one name, no extensions.
private enum MadeUpCertificate {
    static func key(_ more: [CFString: Any] = [:]) throws -> SecKey {
        let all: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256].merging(more) { $1 }
        return try XCTUnwrap(SecKeyCreateRandomKey(all as CFDictionary, nil))
    }
    static func data(hex: String) -> Data {
        Data(stride(from: 0, to: hex.count, by: 2).compactMap { UInt8(hex.dropFirst($0).prefix(2), radix: 16) })
    }
    private static func part(_ tag: UInt8, _ inside: Data...) -> Data {
        let all = inside.reduce(Data(), +), n = all.count
        return Data([tag]) + (n < 128 ? Data([UInt8(n)]) : n < 256 ? Data([0x81, UInt8(n)]) : Data([0x82, UInt8(n >> 8), UInt8(n & 255)])) + all
    }
    static func make(for publicKey: Data, name: String, signedBy key: SecKey) throws -> Data {
        let signature = part(0x30, Data([0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
        func named(_ name: String) -> Data { part(0x30, part(0x31, part(0x30, Data([0x06, 0x03, 0x55, 0x04, 0x03]), part(0x0C, Data(name.utf8))))) }
        let time = part(0x30, part(0x17, Data("260101000000Z".utf8)), part(0x18, Data("99991231235959Z".utf8)))
        let itsKey = part(0x30, part(0x30, Data([0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])),
                          part(0x03, Data([0]), publicKey))
        let number = part(0x02, Data([0x01] + (0..<15).map { _ in UInt8.random(in: 0...255) }))
        let all = part(0x30, part(0xA0, part(0x02, Data([2]))), number, signature, named("made up"), time, named(name), itsKey)
        let signed = try XCTUnwrap(SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, all as CFData, nil)) as Data
        return part(0x30, all, signature, part(0x03, Data([0]), signed))
    }
}

/// A door on 127.0.0.1 that asks for a key and lets everybody in who has one. Behind it a Companion answers.
private final class MadeUpDoor: @unchecked Sendable {
    static let peer = String(repeating: "AB", count: 32)
    private static let mark = Data("NewExplorer.Test.Door".utf8)
    private let listener: NWListener
    private let lock = NSLock()
    private var seen: [Data] = [], asked: [String] = [], isSendingOn = false
    /// The certificates that somebody has shown, and what was asked behind the door.
    var keys: [Data] { lock.withLock { seen } }
    var paths: [String] { lock.withLock { asked } }
    var sendsOn: Bool {
        get { lock.withLock { isSendingOn } }
        set { lock.withLock { isSendingOn = newValue } }
    }
    func forget() { lock.withLock { seen = []; asked = [] } }

    /// What a Companion says to the two questions with which a session begins.
    static func companion(_ method: String, _ path: String) -> (headers: [String], text: String)? {
        if method == "OPTIONS" {
            return (["DAV: 1, 2", "X-NewExplorer-Companion: 1", "X-NewExplorer-Version: 2.0.86", "X-NewExplorer-Capabilities: resumable-switch", "X-NX-Root: RUN-1",
                     "X-NX-Peer-Id: " + peer, "X-NX-Root-Id: " + String(repeating: "CD", count: 32)], "")
        }
        return path == "/_nx/v1/caps" ? (["Content-Type: application/json"], #"{"protocol":1,"version":"2.0.86","features":["resumable-switch"]}"#) : nil
    }

    static func newKey() throws -> (identity: SecIdentity, certificate: Data) {
        forgetKey()
        let key = try MadeUpCertificate.key([kSecPrivateKeyAttrs: [kSecAttrIsPermanent: true, kSecAttrApplicationTag: mark] as [CFString: Any]])
        let own = try XCTUnwrap(SecKeyCopyPublicKey(key).flatMap { SecKeyCopyExternalRepresentation($0, nil) }) as Data
        let certificate = try MadeUpCertificate.make(for: own, name: "qwertz", signedBy: key)
        let one = try XCTUnwrap(SecCertificateCreateWithData(nil, certificate as CFData))
        let status = SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: one, kSecAttrLabel: String(decoding: mark, as: UTF8.self)] as [CFString: Any] as CFDictionary, nil)
        guard status == errSecSuccess, let identity = AwayKeychain.shared.identity(certificate) else { throw ExplorerError("no identity") }
        return (identity, certificate)
    }
    static func forgetKey() {
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrApplicationTag: mark] as [CFString: Any] as CFDictionary)
        SecItemDelete([kSecClass: kSecClassCertificate, kSecAttrLabel: String(decoding: mark, as: UTF8.self)] as [CFString: Any] as CFDictionary)
    }

    init(_ identity: SecIdentity) throws {
        final class Door { weak var it: MadeUpDoor? }
        let tls = NWProtocolTLS.Options(), options = tls.securityProtocolOptions, door = Door()
        sec_protocol_options_set_local_identity(options, try XCTUnwrap(sec_identity_create(identity)))
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            if let first = chain?.first, let it = door.it { it.lock.withLock { it.seen.append(SecCertificateCopyData(first) as Data) } }
            complete(chain?.isEmpty == false)
        }, DispatchQueue(label: "MadeUpDoor"))
        let params = NWParameters(tls: tls)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        door.it = self
    }
    func start() throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            self?.read(connection)
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else { throw ExplorerError("listener did not start") }
        return port
    }
    func stop() { listener.cancel() }

    private func read(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, _, _ in
            guard let self, let data else { return connection.cancel() }
            let words = String(decoding: data, as: UTF8.self).components(separatedBy: " ")
            guard words.count > 1 else { return connection.cancel() }
            let goesOn = self.lock.withLock { () -> Bool in self.asked.append(words[1]); return self.isSendingOn }
            let answer = Self.companion(words[0], words[1])
            let status = goesOn ? "302 X" : answer == nil ? "404 X" : "200 X"
            let headers = goesOn ? ["Location: /elsewhere"] : answer?.headers ?? [], text = goesOn ? "" : answer?.text ?? ""
            let all = (["HTTP/1.1 " + status, "Content-Length: \(text.utf8.count)", "Connection: close"] + headers).joined(separator: "\r\n") + "\r\n\r\n" + text
            connection.send(content: Data(all.utf8), isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
