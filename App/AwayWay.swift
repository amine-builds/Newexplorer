import Foundation
import LocalAuthentication
import Security

// Build 86: the way in from outside. The iPhone calls the PC at its address in the internet, looks at the door's own certificate, and shows
// its key only to that door. Behind it the PC has to say that it is the PC of this pairing, and then everything goes as at home, with the
// iPhone's own grant. The PC has the other half in `Companion/src/away/door.rs`.

/// The iPhone's Keychain. Keys and certificates are found by this app's own marks, never "all keys".
struct AwayKeychain: AwayKeyStoring {
    static let shared = AwayKeychain()
    private static let mark = "NewExplorer.Away."

    private func tag(_ number: String) -> Data { Data((Self.mark + number).utf8) }

    func make(_ number: String) throws -> String {
        remove(number)
        // In the Secure Enclave, where nobody can copy it. An iPhone always has one; the simulator of an older Mac hasn't.
        let key = create(number, inEnclave: true) ?? create(number, inEnclave: false)
        guard let key, let publicKey = SecKeyCopyPublicKey(key), let raw = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              raw.count == 65 else {
            remove(number)
            throw ExplorerError("This iPhone couldn’t make its key. Tap Set up again.", why: .otherKey)
        }
        return raw.map { String(format: "%02x", $0) }.joined()
    }

    private func create(_ number: String, inEnclave: Bool) -> SecKey? {
        // It is needed while a copy runs with the screen locked, and it stays on this iPhone: no backup and no iCloud.
        var own: [CFString: Any] = [kSecAttrIsPermanent: true, kSecAttrApplicationTag: tag(number)]
        var all: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256]
        if inEnclave {
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil) else { return nil }
            own[kSecAttrAccessControl] = access
            all[kSecAttrTokenID] = kSecAttrTokenIDSecureEnclave
        } else {
            own[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        all[kSecPrivateKeyAttrs] = own
        return SecKeyCreateRandomKey(all as CFDictionary, nil)
    }

    func keep(_ certificate: Data, _ number: String) throws {
        guard let one = SecCertificateCreateWithData(nil, certificate as CFData) else { throw ExplorerError(AwayWords.tryAgain, why: .certificate) }
        let status = SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: one, kSecAttrLabel: Self.mark + number,
                                 kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as [CFString: Any] as CFDictionary, nil)
        // iOS puts the two together itself. When it finds none, the certificate isn't for this key.
        guard status == errSecSuccess || status == errSecDuplicateItem, identity(certificate) != nil else {
            throw ExplorerError(AwayWords.tryAgain, why: .certificate)
        }
    }

    /// The certificate together with its key.
    func identity(_ certificate: Data) -> SecIdentity? {
        var found: CFTypeRef?
        guard SecItemCopyMatching([kSecClass: kSecClassIdentity, kSecMatchLimit: kSecMatchLimitAll, kSecReturnRef: true] as [CFString: Any] as CFDictionary, &found) == errSecSuccess,
              let all = found as? [SecIdentity] else { return nil }
        return all.first { one in
            var its: SecCertificate?
            guard SecIdentityCopyCertificate(one, &its) == errSecSuccess, let its else { return false }
            return SecCertificateCopyData(its) as Data == certificate
        }
    }

    func remove(_ number: String) {
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrApplicationTag: tag(number)] as [CFString: Any] as CFDictionary)
        SecItemDelete([kSecClass: kSecClassCertificate, kSecAttrLabel: Self.mark + number] as [CFString: Any] as CFDictionary)
    }

    func keepOnly(_ numbers: Set<String>) {
        func marks(_ kind: CFString, _ field: CFString) -> [String] {
            var found: CFTypeRef?
            guard SecItemCopyMatching([kSecClass: kind, kSecMatchLimit: kSecMatchLimitAll, kSecReturnAttributes: true] as [CFString: Any] as CFDictionary, &found) == errSecSuccess,
                  let all = found as? [[String: Any]] else { return [] }
            return all.compactMap { one in
                let value = one[field as String]
                return value as? String ?? (value as? Data).flatMap { String(data: $0, encoding: .utf8) }
            }
        }
        let all = Set(marks(kSecClassKey, kSecAttrApplicationTag) + marks(kSecClassCertificate, kSecAttrLabel))
        for one in all where one.hasPrefix(Self.mark) {
            let number = String(one.dropFirst(Self.mark.count))
            if !numbers.contains(number) { remove(number) }
        }
    }
}

extension AwayLock {
    static let askThePerson: @Sendable () async -> Answer = {
        let context = LAContext()
        var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            return problem?.code == LAError.passcodeNotSet.rawValue ? .noCode : .no
        }
        let yes = try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Open your PC from outside your home.")
        return yes == true ? .yes : .no
    }
}

/// One door, for the connection that goes through it: which certificate it has to show, and the key for it.
final class AwayPass: @unchecked Sendable {
    /// "AB:CD:…", as the app writes certificates of servers.
    let pin: String
    private let identity: SecIdentity
    private let lock = NSLock()
    private var isRight = false
    private var shown = false

    init(pin: String, identity: SecIdentity) {
        self.pin = Self.withColons(pin)
        self.identity = identity
    }

    static func withColons(_ hex: String) -> String {
        stride(from: 0, to: hex.count, by: 2).map { String(hex.dropFirst($0).prefix(2)) }.joined(separator: ":")
    }

    /// The right door has answered and got the key. What breaks after that is the door's no, or the network.
    var wasShown: Bool { lock.withLock { shown } }
    /// It has shown the certificate that the PC has named at home.
    func isRightDoor() { lock.withLock { isRight = true } }
    /// The key, and only for the right door.
    func show() -> SecIdentity? {
        lock.withLock {
            guard isRight else { return nil }
            shown = true
            return identity
        }
    }
}

enum AwayWay {
    enum No: Equatable, Sendable { case noAnswer, notLetIn }

    /// The PC's port and address, as it has said them at home.
    static func url(_ ip: String, _ port: Int, path: String) -> String { "https://\(ip):\(port)" + (path == "/" ? "" : path) }

    /// Opens the shared folder of this PC from outside. Only after `AwayLock`, and never by itself.
    static func open(_ server: SavedWebDAVServer, place: String? = nil) async throws -> WebDAVSession {
        guard AwayLock.shared.lets else { throw ExplorerError(AwayWords.locked, why: .noAccess) }
        guard let pc = CompanionPeer.normalized(server.pinnedCertSHA256), let door = AwayDoors.shared.door(to: pc),
              let grant = TrustedPCGrants.shared.grant(for: pc) else { throw ExplorerError(AwayWords.isOff, why: .notTrusted) }
        guard let address = door.address, let port = door.port, let pin = door.pin else { throw ExplorerError(AwayWords.noAddress, why: .cantConnect) }
        // A new iPhone from a backup has the list but not the key.
        guard let identity = AwayKeychain.shared.identity(door.certificate) else { throw Refused(no: .notLetIn, isSure: true) }
        guard let ip = await ipv4(of: address) else { throw Refused(no: .noAnswer, isSure: false) }
        let path = URL(string: server.urlString).map { WebDAVSession.normalizePath($0.path) } ?? "/"
        var turnedAway = false, pins = [pin] + (door.nextPin.map { [$0] } ?? [])
        while true {
            let pass = AwayPass(pin: pins[0], identity: identity)
            do {
                return try await WebDAVSession.connect(url: url(ip, port, path: path), link: .away, auth: .token(grant), pinnedCertSHA256: server.pinnedCertSHA256,
                                                       displayName: server.title, pass: pass, place: place)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
                if takesNext(&pins, after: error) { continue }
                guard let (no, isSure) = meaning(of: error, wasShown: pass.wasShown) else { throw error }
                // The door's no can get lost on the way. Then the line just breaks after the key was shown, so it is asked once more.
                if no == .notLetIn, !isSure, !turnedAway {
                    turnedAway = true
                    try await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                throw Refused(no: no, isSure: isSure)
            }
        }
    }

    /// The door has shown another certificate than the one it had. Always open, it can be the next one, which the PC has named at home too.
    /// Any other certificate stays a stranger's.
    static func takesNext(_ pins: inout [String], after error: Error) -> Bool {
        guard error is WebDAVCertificateChallenge, pins.count > 1 else { return false }
        pins.removeFirst()
        return true
    }

    /// Why it didn't work, in the words of the app.
    struct Refused: LocalizedError, NXOwnError {
        let no: No
        /// False: the line broke after the key was shown, twice. Then the button stays, because it can be the network after all.
        let isSure: Bool
        var errorDescription: String? { no == .notLetIn ? AwayWords.notLetIn : AwayWords.noAnswer }
        var nxWord: String { "away" }
        var nxWhy: NXWhy? { no == .notLetIn ? .notTrusted : .noAnswer }
    }

    /// Nil: an error that has its own words, such as no internet on this iPhone.
    static func meaning(of error: Error, wasShown: Bool) -> (no: No, isSure: Bool)? {
        // Another certificate: somebody else has this address now.
        if error is WebDAVCertificateChallenge { return (.noAnswer, true) }
        // Behind the lock: the key was right, and the PC doesn't take the pairing.
        if let one = error as? ExplorerError { return one.why == .notTrusted || one.status == 401 ? (.notLetIn, true) : one.why == .otherKey ? (.noAnswer, true) : nil }
        let one = error as NSError
        guard one.domain == NSURLErrorDomain else { return (.noAnswer, false) }
        switch one.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff, NSURLErrorCallIsActive: return nil
        case NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired: return (.notLetIn, true)
        case NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return (.noAnswer, true)
        default: return wasShown ? (.notLetIn, saysNo(one)) : (.noAnswer, true)
        }
    }

    /// The TLS alerts by which a door says no to a key: from errSSLPeerBadCert to errSSLPeerUnknownCA, and errSSLPeerAccessDenied.
    private static func saysNo(_ error: NSError) -> Bool {
        var one: NSError? = error
        for _ in 0..<4 {
            guard let now = one else { return false }
            let codes = [now.userInfo["_kCFStreamErrorCodeKey"] as? Int, now.domain == NSOSStatusErrorDomain ? now.code : nil]
            if codes.contains(where: { $0.map { (-9831 ... -9825).contains($0) || $0 == -9832 } ?? false }) { return true }
            one = now.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// A name is turned into its address first: Apple's setting for the app names addresses, and a name isn't one of them.
    static func ipv4(of address: String, within seconds: Double = 8) async -> String? {
        if let ip = PlainHTTP.ipv4(address) { return ip.map(String.init).joined(separator: ".") }
        let once = NXOnce()
        return await withCheckedContinuation { (answer: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let found = lookUp(address)
                if once.claim() { answer.resume(returning: found) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { if once.claim() { answer.resume(returning: nil) } }
        }
    }

    private static func lookUp(_ name: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &list) == 0 else { return nil }
        defer { freeaddrinfo(list) }
        guard let first = list?.pointee.ai_addr else { return nil }
        var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(first, socklen_t(MemoryLayout<sockaddr_in>.size), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: text)
    }

    /// What would change or take away something that is there already. The PC refuses it anyway (`only_looks_and_copies` in server.rs); here
    /// it isn't sent at all. Whether a name is taken only the PC knows.
    static func changes(_ request: URLRequest, level: PCLevel = .add) -> Bool {
        let path = request.url?.path ?? "/"
        func header(_ name: String) -> String? { request.value(forHTTPHeaderField: name) }
        func folder(_ path: String) -> String { path.split(separator: "/").dropLast().joined(separator: "/") }
        // A copy's own file that isn't finished gets its real name, or it goes when the copy didn't work.
        let isUnfinished = (path.split(separator: "/").last ?? "").hasPrefix(unfinished)
        if path.hasPrefix("/_nx/v1/") {
            let call = path.dropFirst("/_nx/v1/".count)
            return request.httpMethod != "GET" && ["clipboard", "companion/update", "phone-key", "pairing/revoke", "diagnostics/report"].contains(String(call))
        }
        // Build 87: the PC has this iPhone's switch for it on.
        guard level < .all else { return false }
        switch request.httpMethod {
        case "DELETE": return !isUnfinished
        case "MOVE":
            let to = header("Destination").flatMap { URL(string: $0)?.path } ?? ""
            return !isUnfinished || folder(to) != folder(path) || header("Overwrite") != "F" || header("X-NX-Dest-Revision") != nil
        case "COPY", "PROPPATCH": return true
        default: return header("X-NX-Dest-Revision") != nil
        }
    }
    private static let unfinished = ".NX-put-"
}
