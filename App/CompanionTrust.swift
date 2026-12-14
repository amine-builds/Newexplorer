import Foundation
import Network
import Security
import SwiftUI

// MARK: - Trust this PC (build 58)
//
// A PC added with its QR code (a saved NewExplorer Companion over https with its certificate saved)
// can be trusted. This iPhone then makes a random key for that PC, keeps it in the Keychain and
// hands it to the PC over the encrypted Wi-Fi link (`X-NX-Phone-Key`) or the USB tunnel
// (`POST /_nx/v1/phone-key`). The PC sends the key in place of the pairing PIN, so a trusted PC
// needs no PIN, and the Wi-Fi link to it starts by itself when NewExplorer opens on Wi-Fi.
// Turning trust off deletes the key: the PC is then turned down and asks for the PIN again.
//
// Trust is kept by the PC's certificate fingerprint, so it stays when the PC's address changes.

/// The keys of trusted PCs, readable from the iPhone's server threads.
final class TrustedPCKeys: @unchecked Sendable {
    static let shared = TrustedPCKeys()
    private let lock = NSLock()
    private var keys: [String] = []

    func set(_ list: [String]) { lock.withLock { keys = list } }

    /// True when `supplied` is one of the trusted keys (compared in constant time).
    func matches(_ supplied: String) -> Bool {
        let list = lock.withLock { keys }
        var found = false
        for key in list where Self.constantTimeEqual(supplied, key) { found = true }
        return found
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}

/// Where the trusted PCs' keys are kept: the Keychain in the app, memory in tests.
protocol TrustKeyStoring: Sendable {
    func get(account: String) -> String?
    @discardableResult func set(_ secret: String, account: String) -> Bool
    func remove(account: String)
}

extension KeychainStore: TrustKeyStoring {}

@MainActor
final class TrustedPCs: ObservableObject {
    static let shared = TrustedPCs()
    nonisolated static let keychain = KeychainStore(service: "Newexplorer.TrustedPC")
    nonisolated static let listKey = "trustedPCs.v1"
    nonisolated static let migratedKey = "trustedPCs.migrated.v1"

    private let defaults: UserDefaults
    private let keys: any TrustKeyStoring
    /// Fingerprints ("AB:CD:…") of the trusted PCs' certificates.
    @Published private(set) var fingerprints: Set<String>

    init(defaults: UserDefaults = .standard, keys: any TrustKeyStoring = TrustedPCs.keychain) {
        self.defaults = defaults
        self.keys = keys
        fingerprints = Set(defaults.stringArray(forKey: Self.listKey) ?? [])
    }

    /// Build 58 upgrade: PCs already added with their QR code are trusted once, so the PC stops
    /// asking for a PIN without pairing again. Turning trust off later sticks.
    func migrateOnce(_ servers: [SavedWebDAVServer]) {
        guard !defaults.bool(forKey: Self.migratedKey) else { publishKeys(); return }
        defaults.set(true, forKey: Self.migratedKey)
        for server in servers where PhoneWiFiLinkTarget.eligible(server) {
            setTrusted(true, for: server)
        }
        publishKeys()
    }

    static func fingerprint(of server: SavedWebDAVServer) -> String? {
        guard PhoneWiFiLinkTarget.eligible(server), let pin = server.pinnedCertSHA256 else { return nil }
        return pin.uppercased()
    }

    func isTrusted(_ server: SavedWebDAVServer) -> Bool {
        guard let fp = Self.fingerprint(of: server) else { return false }
        return fingerprints.contains(fp)
    }

    func setTrusted(_ on: Bool, for server: SavedWebDAVServer) {
        guard let fp = Self.fingerprint(of: server) else { return }
        if on {
            if keys.get(account: fp)?.isEmpty ?? true, !keys.set(Self.newKey(), account: fp) {
                // No key could be kept, so the PC would still ask for a PIN: don't show it as trusted.
                NSLog("Trust this PC: the key couldn't be saved in the Keychain")
                return
            }
            fingerprints.insert(fp)
        } else {
            keys.remove(account: fp)
            fingerprints.remove(fp)
        }
        defaults.set(Array(fingerprints).sorted(), forKey: Self.listKey)
        publishKeys()
    }

    /// The key for a trusted PC, or nil when it isn't trusted.
    func key(for server: SavedWebDAVServer) -> String? {
        guard let fp = Self.fingerprint(of: server), fingerprints.contains(fp) else { return nil }
        return keys.get(account: fp)
    }

    /// The trusted PC among the saved ones: the one the Wi-Fi link last used, else the first.
    func preferredServer(in servers: [SavedWebDAVServer], lastUsedID: String) -> SavedWebDAVServer? {
        let trusted = servers.filter { isTrusted($0) }
        return trusted.first { $0.id == lastUsedID } ?? trusted.first
    }

    private func publishKeys() {
        TrustedPCKeys.shared.set(fingerprints.compactMap { keys.get(account: $0) })
    }

    /// 32 random bytes as base64url: 43 characters the PC accepts as a key.
    nonisolated static func newKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Wi-Fi check

/// Whether this iPhone is on Wi-Fi now, so a PC that doesn't answer can be explained plainly.
final class WiFiStatus: @unchecked Sendable {
    static let shared = WiFiStatus()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var onWiFi = true
    private var known = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let wifi = path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            self.lock.withLock {
                self.onWiFi = wifi
                self.known = true
            }
        }
        monitor.start(queue: DispatchQueue(label: "WiFiStatus"))
    }

    /// False only when the iPhone is known to be off Wi-Fi.
    var isOnWiFi: Bool { lock.withLock { !known || onWiFi } }

    static let notOnWiFiMessage = "This iPhone isn’t on Wi-Fi (it’s using mobile data or no network). Join the same Wi-Fi as the PC and try again."

    /// The plain reason when a computer on this network can't be reached because the iPhone is off Wi-Fi.
    static func explain(_ error: Error) -> Error {
        shared.isOnWiFi ? error : ExplorerError(notOnWiFiMessage)
    }
}

// MARK: - Find the PC again (build 58)

/// A saved PC that no longer answers at its saved address may have a new IP address. Its
/// Companion still announces itself on Wi-Fi, so look for it there for a few seconds and try each
/// address found with the PC's saved certificate. Only the same PC (the same certificate) passes.
@MainActor
enum PCRefinder {
    /// The addresses to try for `server` from what the Wi-Fi search found.
    static func candidateURLs(for server: SavedWebDAVServer, resolved: [String]) -> [String] {
        guard let saved = URLComponents(string: server.urlString) else { return [] }
        var out: [String] = []
        for found in resolved {
            guard let comps = URLComponents(string: found), let host = comps.host,
                  host.lowercased() != saved.host?.lowercased() else { continue }
            // The saved scheme and port first (the Companion's HTTPS port), then the announced one.
            var same = saved
            same.host = host
            if let url = same.string, !out.contains(url) { out.append(url) }
            if !out.contains(found) { out.append(found) }
        }
        return out
    }

    /// Looks for the PC on Wi-Fi and reconnects at its new address. The saved PC is moved to the
    /// new address (trust is kept by certificate, so it stays). Nil when it isn't found.
    static func reconnect(_ server: SavedWebDAVServer, auth: WebDAVAuth, seconds: Double = 4) async -> WebDAVSession? {
        guard server.isCompanion, let pin = server.pinnedCertSHA256, WiFiStatus.shared.isOnWiFi else { return nil }
        let discovery = WebDAVDiscovery()
        discovery.start()
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        let found = discovery.found.filter(\.isCompanion)
        discovery.stop()
        var resolved: [String] = []
        for item in found {
            if let url = await WebDAVDiscovery.resolveURL(for: item) { resolved.append(url) }
        }
        for url in candidateURLs(for: server, resolved: resolved) {
            guard let session = try? await WebDAVSession.connect(url: url, auth: auth, pinnedCertSHA256: pin, displayName: server.title) else { continue }
            let moved = SavedWebDAVServer(
                urlString: session.baseURLString,
                authKind: server.authKind,
                username: server.username,
                displayName: server.displayName,
                pinnedCertSHA256: pin,
                isCompanion: true
            )
            let store = SavedWebDAVServers.shared
            if moved.id != server.id {
                store.forget(server)
                store.remember(moved, auth: auth)
                if USBSettings.shared.wifiLinkServerID == server.id {
                    USBSettings.shared.wifiLinkServerID = moved.id
                }
                USBBridgeService.shared.refreshWiFiLink()
            }
            return session
        }
        return nil
    }
}
