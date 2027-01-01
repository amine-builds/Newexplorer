import CryptoKit
import Darwin
import Foundation
import Network
import Security
import SwiftUI
import UIKit

// MARK: - Auth, Settings & Capabilities

enum WebDAVAuthKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case token
    case basic
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .token: return "Companion Token"
        case .basic: return "Username & Password"
        case .none: return "No Authentication"
        }
    }
}

enum WebDAVAuth: Sendable, Equatable {
    case none
    case token(String)
    case basic(username: String, password: String)

    var kind: WebDAVAuthKind {
        switch self {
        case .none: return .none
        case .token: return .token
        case .basic: return .basic
        }
    }

    var username: String {
        if case let .basic(u, _) = self { return u }
        return ""
    }

    var secret: String {
        switch self {
        case .none: return ""
        case let .token(t): return t
        case let .basic(_, p): return p
        }
    }

    var authorizationHeader: String? {
        switch self {
        case .none:
            return nil
        case let .token(t):
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : "Bearer \(trimmed)"
        case let .basic(u, p):
            let raw = "\(u):\(p)"
            return "Basic " + Data(raw.utf8).base64EncodedString()
        }
    }
}

enum WebDAVTransportMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case standard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Auto (Fast Companion)"
        case .standard: return "Standard WebDAV"
        }
    }

    var shortTitle: String {
        switch self {
        case .auto: return "Fast Companion"
        case .standard: return "Standard WebDAV"
        }
    }

    var detail: String {
        switch self {
        case .auto:
            return "Automatically uses 4-stream parallel downloads/uploads, JSON listing, server-side search and SHA-256 when connected to NewExplorer Companion; falls back to standard RFC 4918 WebDAV on any other server."
        case .standard:
            return "Forces standard single-stream RFC 4918 WebDAV (PROPFIND/GET/PUT) for direct speed comparison or third-party servers."
        }
    }
}

@MainActor
final class WebDAVSettings: ObservableObject {
    static let shared = WebDAVSettings()
    nonisolated static let modeKey = "webdavTransportMode.v1"

    private let defaults: UserDefaults
    @Published var mode: WebDAVTransportMode {
        didSet { defaults.set(mode.rawValue, forKey: Self.modeKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode = Self.currentMode(defaults: defaults)
    }

    /// Build 58: always the fast Companion mode (Auto); the mode picker is gone and an older saved
    /// choice is ignored. Plain WebDAV servers still work, since Auto falls back to standard WebDAV.
    nonisolated static func currentMode(defaults: UserDefaults = .standard) -> WebDAVTransportMode {
        .auto
    }
}

struct WebDAVCapabilities: Sendable, Equatable {
    var isCompanion: Bool = false
    var companionVersion: String? = nil
    var companionBuild: String? = nil
    var companionName: String? {
        guard let version = companionVersion else { return nil }
        return CompanionBundle.checkedName(companionBuild, version: version) ?? version
    }
    var serverHostname: String? = nil
    var rootName: String? = nil
    var rootStamp: String? = nil
    var maxStreams: Int = 1
    var chunkSize: Int = 4 * 1024 * 1024
    var supportsRanges: Bool = false
    var supportsFastList: Bool = false
    var supportsRangeDownload: Bool = false
    var supportsChunkedUpload: Bool = false
    var supportsSearch: Bool = false
    var supportsMeasure: Bool = false
    var supportsSHA256: Bool = false
    /// The PC sends its own thumbnails (NewExplorer Companion on Windows, `/_nx/v1/thumb`).
    var supportsThumbnails: Bool = false
    /// The PC Companion takes a newer version of itself over the USB cable (`/_nx/v1/companion/update`).
    var supportsSelfUpdate: Bool = false
    /// The PC refuses a Replace when the file changed after it was approved (`dest-revision`:
    /// MOVE `X-NX-Dest-Revision` and upload/init `revision`). Older Companions don't offer it.
    var supportsDestRevision: Bool = false
    /// Build 74: the PC hands its diagnostic records to the iPhone's report (`/_nx/v1/diagnostics`).
    var supportsDiagnostics: Bool = false
    /// Build 80 (NX080-05): Send report: `POST /_nx/v1/diagnostics/report` writes a report into the PC's report folder.
    var supportsReport: Bool = false
    /// Build 86: a report has the number of its tap, and the PC confirms one that it has saved already.
    var knowsReportsAgain: Bool = false
    /// Build 76 (NX076-09): trusting this iPhone needs Approve on the PC, with a matching code (`pairing-v2`).
    /// An iPhone asks to trust only a PC that offers it; older Companions trusted any key they were sent.
    var supportsPairing: Bool = false
    /// Build 75 (NX075-03): which PC this is: its certificate's SHA-256, 64 upper-case hex digits
    /// (`X-NX-Peer-Id`). The same over the cable and over Wi-Fi. Nil from an older Companion.
    var peerID: String? = nil
    /// Build 75 (NX075-03): which shared folder, the same after a restart (`X-NX-Root-Id`), unlike `rootStamp`.
    var rootID: String? = nil
    /// Build 75: the PC can carry on a transfer on another route (cable or Wi-Fi) from where it stopped.
    var supportsResumableSwitch: Bool = false
    /// Build 75: resumable chunked uploads with a status and a commit receipt.
    var supportsUploadV2: Bool = false
    /// Build 75: screen-size picture previews (`/_nx/v1/preview`).
    var supportsPreview: Bool = false
    /// Build 83 (section 2): PC-side file copy between folders in the same share (`/_nx/v1/copy`).
    var supportsServerCopy: Bool = false
    /// Build 83 (section 3): inline X-NX-SHA256 on < 4 MiB GETs and revision-checked stat?sha256=1.
    var supportsInlineSHA256: Bool = false
    /// Build 85: the PC says its model, drives and battery to this iPhone (`/_nx/v1/device`).
    var supportsDevice: Bool = false
    /// Build 85: the PC takes a text from this iPhone (`/_nx/v1/clipboard`), once its owner has switched that on.
    var supportsText: Bool = false
    /// Build 87: the folder of the PC that this session is in, by the PC's own name for it. Nil from an older Companion.
    var placeID: String? = nil
    /// Build 87: all folders that the PC opens for this iPhone. Nil from an older Companion, and without the iPhone's own key.
    var places: [PCPlace]? = nil
    /// Build 87: what may be done in this one. Nil from an older Companion.
    var rules: PCRules? = nil

    var summaryText: String {
        if isCompanion {
            let ver = companionVersion.map { " v\($0)" } ?? ""
            return "NewExplorer Companion\(ver) · \(maxStreams)-stream fast mode"
        }
        return "Standard WebDAV (RFC 4918)"
    }
}

/// Build 75 (NX075-03): which PC a Companion is. Its peer id is its certificate's SHA-256, the value the
/// iPhone already pins (written there with colons), so two PCs are told apart by their keys, never by
/// their names: two PCs called the same are two peers.
enum CompanionPeer {
    /// 64 upper-case hex digits, with any colons taken out, or nil.
    static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let raw = value.replacingOccurrences(of: ":", with: "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard raw.count == 64, raw.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return raw
    }

    /// Build 85: the short hint in the PC's announcement (`trust::found_hint` in the Companion), so that the app doesn't knock at every
    /// PC of a network. It is no secret and proves nothing: only the pinned certificate counts.
    static func foundHint(_ fingerprint: String) -> String {
        let fp = fingerprint.replacingOccurrences(of: ":", with: "").uppercased()
        return SHA256.hash(data: Data("NX85-found|\(fp)".utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The Companion's peer id is this saved PC's pin, byte for byte once the colons are out.
    static func same(_ peerID: String?, pinned: String?) -> Bool {
        guard let a = normalized(peerID), let b = normalized(pinned) else { return false }
        return a == b
    }

    /// The trusted PC on the other end of the cable. A Companion that gives its peer id is matched only
    /// by it: no pin equal to it, no PC. An older Companion (no peer id) is matched the Build 58 way, by
    /// name or as the only trusted PC; that match is never used to move a transfer between routes.
    static func trustedMatch(peerID: String?, pcName: String, trusted: [SavedWebDAVServer]) -> SavedWebDAVServer? {
        if let peerID {
            guard normalized(peerID) != nil else { return nil }
            return trusted.first { same(peerID, pinned: $0.pinnedCertSHA256) }
        }
        let name = pcName.lowercased()
        guard !name.isEmpty else { return trusted.count == 1 ? trusted.first : nil }
        return trusted.first { $0.title.lowercased().contains(name) || name.contains($0.title.lowercased()) }
            ?? (trusted.count == 1 ? trusted.first : nil)
    }
}

// MARK: - TLS Self-Signed TOFU Verification

struct WebDAVCertificateChallenge: Error, LocalizedError, Sendable {
    let host: String
    let port: Int
    let fingerprint: String
    let previousFingerprint: String?

    var isMismatch: Bool { previousFingerprint != nil && previousFingerprint != fingerprint }

    var errorDescription: String? {
        if isMismatch {
            return "The HTTPS certificate for \(host):\(port) has changed (SHA-256: \(fingerprint))."
        }
        return "Untrusted HTTPS certificate for \(host):\(port) (SHA-256: \(fingerprint))."
    }
}

final class StreamingDownloadState: @unchecked Sendable {
    private let lock = NSLock()
    let localURL: URL
    let meter: TransferMeter?
    let completion: (Result<(HTTPURLResponse, Int64), Error>) -> Void
    private var response: HTTPURLResponse?
    private var fileDescriptor: Int32 = -1
    private var bytesWritten: Int64 = 0
    private var hasher: SHA256?
    private var digestHex: String?
    private var failed: Error?
    private var finished = false
    /// Replaced by a test on its own task, to make a save fail.
    @TaskLocal static var flushForTests: (@Sendable (Int32) -> Int32)?
    private let flush: @Sendable (Int32) -> Int32

    init(localURL: URL, meter: TransferMeter?, hashBytes: Bool = false,
         completion: @escaping (Result<(HTTPURLResponse, Int64), Error>) -> Void) {
        self.localURL = localURL
        self.meter = meter
        self.hasher = hashBytes ? SHA256() : nil
        self.flush = Self.flushForTests ?? { Darwin.fsync($0) }
        self.completion = completion
    }

    var computedSHA256: String? { lock.withLock { digestHex } }

    func receiveResponse(_ http: HTTPURLResponse) -> Bool {
        lock.withLock {
            response = http
            guard (200...299).contains(http.statusCode) else {
                if http.statusCode == 412 {
                    failed = ExplorerError("The source changed during download.", status: 412, why: .sourceChanged)
                } else {
                    failed = WebDAVSession.httpError(for: http, data: nil)
                }
                return false
            }
            if meter?.isCancelled == true {
                failed = CancellationError()
                return false
            }
            let fd = Darwin.open(localURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard fd >= 0 else {
                failed = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                return false
            }
            fileDescriptor = fd
            return true
        }
    }

    /// Bytes this attempt wrote and counted (build 75 review, FIX-07: taken off the bar when it is sent again).
    var written: Int64 { lock.withLock { bytesWritten } }
    /// Build 83, part 2: true when the server refused the GET before sending any body because X-NX-Root is stale.
    var refusedRootChanged: Bool { lock.withLock { response.map { WebDAVSession.refusal(of: $0) == "root-changed" } ?? false } }

    func receiveData(_ data: Data) -> Bool {
        lock.withLock {
            guard failed == nil, !finished, fileDescriptor >= 0 else { return false }
            if meter?.isCancelled == true {
                failed = CancellationError()
                return false
            }
            do {
                try data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var written = 0
                    while written < raw.count {
                        let n = Darwin.write(fileDescriptor, base.advanced(by: written), raw.count - written)
                        if n < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        written += n
                    }
                }
                hasher?.update(data: data)
                let count = Int64(data.count)
                bytesWritten += count
                meter?.add(count)
                return true
            } catch {
                failed = error
                return false
            }
        }
    }

    func complete(error: Error?, certChallenge: WebDAVCertificateChallenge?) {
        let outcome: Result<(HTTPURLResponse, Int64), Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            if fileDescriptor >= 0 {
                // What couldn't be saved is never "checked": a move would remove the original.
                if flush(fileDescriptor) != 0, failed == nil { failed = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                if Darwin.close(fileDescriptor) != 0, errno != EINTR, failed == nil {
                    failed = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                fileDescriptor = -1
            }
            if let h = hasher {
                hasher = nil
                digestHex = h.finalize().map { String(format: "%02x", $0) }.joined()
            }

            if let certChallenge {
                try? Files.fm.removeItem(at: localURL)
                return .failure(certChallenge)
            }
            if let prior = failed {
                try? Files.fm.removeItem(at: localURL)
                return .failure(prior)
            }
            if let error {
                try? Files.fm.removeItem(at: localURL)
                return .failure(meter?.isCancelled == true ? CancellationError() : error)
            }
            if meter?.isCancelled == true {
                try? Files.fm.removeItem(at: localURL)
                return .failure(CancellationError())
            }
            guard let response else {
                try? Files.fm.removeItem(at: localURL)
                return .failure(ExplorerError("Unexpected non-HTTP response from WebDAV server."))
            }
            return .success((response, bytesWritten))
        }
        if let outcome { completion(outcome) }
    }
}

private final class WebDAVSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private let pinnedCertSHA256: String?
    private let lock = NSLock()
    private var lastChallenge: WebDAVCertificateChallenge?
    private var uploadProgressHandlers: [Int: @Sendable (Int64, Int64) -> Void] = [:]
    private var streamDownloads: [Int: StreamingDownloadState] = [:]
    /// Build 86: from outside, the door's own certificate counts here, and it gets the iPhone's key.
    private let pass: AwayPass?

    init(pinnedCertSHA256: String?, pass: AwayPass? = nil) {
        self.pinnedCertSHA256 = pass?.pin ?? pinnedCertSHA256?.uppercased()
        self.pass = pass
    }

    func consumeCertificateChallenge() -> WebDAVCertificateChallenge? {
        lock.withLock {
            let c = lastChallenge
            lastChallenge = nil
            return c
        }
    }

    func registerUploadProgress(taskID: Int, handler: @escaping @Sendable (Int64, Int64) -> Void) {
        lock.withLock { uploadProgressHandlers[taskID] = handler }
    }

    func unregisterUploadProgress(taskID: Int) {
        _ = lock.withLock { uploadProgressHandlers.removeValue(forKey: taskID) }
    }

    func registerStreamDownload(taskID: Int, state: StreamingDownloadState) {
        lock.withLock { streamDownloads[taskID] = state }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        let handler = lock.withLock { uploadProgressHandlers[task.taskIdentifier] }
        handler?(totalBytesSent, totalBytesExpectedToSend)
    }

    /// Build 86: a server at home, or an encrypted one, can send the app on to another address. Not without encryption into the internet:
    /// then this answer of the server is the last one (`httpError` says why).
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // The PC's door never sends the app on, so an answer that does isn't followed.
        completionHandler(pass == nil && PlainHTTP.mayGo(to: request.url) ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let state = lock.withLock({ streamDownloads[dataTask.taskIdentifier] }) else {
            completionHandler(.allow)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        completionHandler(state.receiveResponse(http) ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let state = lock.withLock({ streamDownloads[dataTask.taskIdentifier] }) else { return }
        if !state.receiveData(data) {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let state = lock.withLock { streamDownloads.removeValue(forKey: task.taskIdentifier) }
        guard let state else { return }
        let cert = error != nil ? consumeCertificateChallenge() : nil
        state.complete(error: error, certChallenge: cert)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if let pass, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate {
            // iOS asks for it after the door's certificate. Should that ever be otherwise, nobody gets to see the key.
            guard let identity = pass.show() else {
                NXDiagnostics.shared.event("away_key_kept")
                return (.performDefaultHandling, nil)
            }
            return (.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        }
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        let systemAccepted = SecTrustEvaluateWithError(trust, nil)
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return (.cancelAuthenticationChallenge, nil)
        }
        let der = SecCertificateCopyData(leaf) as Data
        let fp = Self.formatFingerprint(SHA256.hash(data: der))
        if WebDAVSession.accepts(systemAccepted: systemAccepted, fingerprint: fp, saved: pinnedCertSHA256) {
            pass?.isRightDoor()
            return (.useCredential, URLCredential(trust: trust))
        }
        let host = challenge.protectionSpace.host
        let port = challenge.protectionSpace.port
        let certChallenge = WebDAVCertificateChallenge(
            host: host,
            port: port,
            fingerprint: fp,
            previousFingerprint: pinnedCertSHA256?.isEmpty == false ? pinnedCertSHA256 : nil
        )
        lock.withLock { lastChallenge = certChallenge }
        return (.cancelAuthenticationChallenge, nil)
    }

    static func formatFingerprint(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

// MARK: - Keychain & Saved WebDAV Servers

struct SavedWebDAVServer: Codable, Hashable, Identifiable, Sendable {
    let urlString: String
    let authKind: WebDAVAuthKind
    let username: String
    var displayName: String? = nil
    var pinnedCertSHA256: String? = nil
    var isCompanion: Bool = false

    var id: String {
        "\(urlString.lowercased())|\(authKind.rawValue)|\(username.lowercased())"
    }

    var title: String {
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let url = URL(string: urlString), let host = url.host {
            let trimmedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return trimmedPath.isEmpty ? host : "\(host)/\(trimmedPath)"
        }
        return urlString
    }
}

@MainActor
final class SavedWebDAVServers: ObservableObject {
    static let shared = SavedWebDAVServers()
    nonisolated static let storeKey = "savedWebDAVServers.v1"

    private let defaults: UserDefaults
    private let keys: any TrustKeyStoring
    @Published private(set) var all: [SavedWebDAVServer] = []

    init(defaults: UserDefaults = .standard, keys: any TrustKeyStoring = KeychainStore.webDAV) {
        self.defaults = defaults
        self.keys = keys
        if let data = defaults.data(forKey: Self.storeKey),
           let list = try? JSONDecoder().decode([SavedWebDAVServer].self, from: data) {
            var seen = Set<String>()
            all = list.filter { seen.insert($0.id).inserted }
        }
    }

    @discardableResult
    func remember(_ server: SavedWebDAVServer, auth: WebDAVAuth) -> Bool {
        let stored: Bool
        switch auth {
        case .none:
            keys.remove(account: server.id)
            stored = true
        case let .token(t):
            stored = keys.set(t, account: server.id)
        case let .basic(_, p):
            stored = keys.set(p, account: server.id)
        }
        all.removeAll { $0.id == server.id }
        all.append(server)
        all.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        persist()
        return stored
    }

    /// How to open this server's files. Build 76 review (B76-03): a NewExplorer Companion this iPhone is
    /// paired with is opened with this iPhone's own grant; the saved Wi-Fi password then only pairs.
    func auth(for server: SavedWebDAVServer) -> WebDAVAuth? {
        if server.isCompanion, server.authKind == .token,
           let fp = TrustedPCs.fingerprint(of: server),
           let grant = TrustedPCGrants.shared.grant(for: fp) {
            return .token(grant)
        }
        return savedAuth(for: server)
    }

    /// The password or token saved for this server, as typed or scanned. Pairing with the PC, the Wi-Fi
    /// link and editing the server use it; opening files uses `auth(for:)`.
    func savedAuth(for server: SavedWebDAVServer) -> WebDAVAuth? {
        switch server.authKind {
        case .none:
            return WebDAVAuth.none
        case .token:
            guard let tok = keys.get(account: server.id), !tok.isEmpty else { return nil }
            return .token(tok)
        case .basic:
            guard let pw = keys.get(account: server.id) else { return nil }
            return .basic(username: server.username, password: pw)
        }
    }

    /// Replace an obsolete address only after TLS verification and successful key storage.
    /// Two PCs can share a name or successively occupy the same IP.
    @discardableResult
    func rememberConnection(_ server: SavedWebDAVServer, auth: WebDAVAuth) -> Bool {
        guard remember(server, auth: auth) else { return false }
        guard let pin = TrustedPCs.fingerprint(of: server) else { return true }
        for old in all where old.id != server.id && TrustedPCs.fingerprint(of: old) == pin
            && URL(string: old.urlString)?.path == URL(string: server.urlString)?.path {
            if USBSettings.shared.wifiLinkServerID == old.id { USBSettings.shared.wifiLinkServerID = server.id }
            ServersOnPCs.shared.moved(from: SavedServer.id(old), to: SavedServer.id(server))
            forget(old)
        }
        return true
    }

    func forget(_ server: SavedWebDAVServer) {
        keys.remove(account: server.id)
        all.removeAll { $0.id == server.id }
        NXRouteSpeeds.shared.forget(peerID: server.pinnedCertSHA256)
        persist()
        ServersOnPCs.shared.forgot(SavedServer.id(server))
    }

    func match(_ session: WebDAVSession) -> SavedWebDAVServer? {
        let byAddress = all.first {
            $0.urlString.caseInsensitiveCompare(session.baseURLString) == .orderedSame
                && $0.authKind == session.auth.kind
                && $0.username.caseInsensitiveCompare(session.auth.username) == .orderedSame
        }
        guard session.capabilities.isCompanion, let pc = CompanionPeer.normalized(session.capabilities.peerID) else { return byAddress }
        // Build 87: on the cable and from outside a PC has another address, and its address at home can belong to another PC by now.
        func isIt(_ server: SavedWebDAVServer) -> Bool { PCRow.fingerprint(of: server) == pc }
        if let byAddress, isIt(byAddress) || PCRow.fingerprint(of: byAddress) == nil { return byAddress }
        return all.first { $0.isCompanion && isIt($0) && WebDAVSession.samePath(URL(string: $0.urlString)?.path ?? "/", session.basePath) }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: Self.storeKey)
        }
    }
}

// MARK: - RFC 4918 WebDAV XML Parser

final class WebDAVXMLParser: NSObject, XMLParserDelegate {
    private struct RawResponse {
        var href: String = ""
        var isCollection: Bool = false
        var contentLength: Int64? = nil
        var modified: Date? = nil
        var displayName: String? = nil
        /// Build 84: a strong version (a folder's counts only for "Replace all"), and the server's word about this one thing when it isn't about single properties.
        var version: String? = nil
        var status = ""

        var look: ServerLook {
            ServerLook(kind: isCollection ? .folder : .file, size: isCollection ? nil : contentLength,
                       date: modified?.timeIntervalSince1970, version: version)
        }
    }

    private var responses: [RawResponse] = []
    private var currentResponse: RawResponse?
    private var inPropstat = false
    private var propstatStatus = ""
    private var propstatIsCollection = false
    private var propstatContentLength: Int64?
    private var propstatModified: Date?
    private var propstatDisplayName: String?
    private var propstatVersion: String?
    private var inResourceType = false
    private var textBuffer = ""

    static func parse(data: Data, requestedPath: String, basePath: String) throws -> [Entry] {
        let delegate = WebDAVXMLParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse() else {
            throw ExplorerError("Could not read the WebDAV folder listing.", why: .damaged)
        }

        let normBase = WebDAVSession.normalizePath(basePath)
        let normReq = WebDAVSession.normalizePath(requestedPath)
        let fullReq: String = {
            if normBase == "/" { return normReq }
            if normReq == "/" { return normBase }
            return normBase + normReq
        }()

        var entries: [Entry] = []
        var seen = Set<String>()
        for row in delegate.responses {
            guard !row.href.isEmpty else { continue }
            let rawPath: String
            if let u = URL(string: row.href), u.scheme != nil {
                rawPath = u.path
            } else {
                rawPath = row.href.removingPercentEncoding ?? row.href
            }
            let normHref = WebDAVSession.normalizePath(rawPath)
            // Skip the directory itself.
            if normHref == fullReq || normHref == normReq { continue }
            // Extract immediate child name.
            let name = (normHref as NSString).lastPathComponent
            guard !name.isEmpty, name != ".", name != "..", !HiddenNames.isLeftOut(name),
                  (try? safeName(name)) != nil else { continue }
            guard seen.insert(name).inserted else { continue }
            entries.append(Entry(
                id: name,
                name: name,
                isFolder: row.isCollection,
                bytes: row.isCollection ? nil : row.contentLength,
                date: row.modified,
                look: row.look
            ))
        }
        return entries
    }

    /// Build 84: only a strong version (`"…"`) tells one state of a file from every other one. A weak one (`W/"…"`) counts as none.
    static func strongVersion(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > 2 && text.hasPrefix("\"") && text.hasSuffix("\"") ? text : nil
    }

    /// The single item a Depth 0 lookup answers for, under the name that was asked for.
    static func parseItem(data: Data, name: String) throws -> Entry? {
        let delegate = WebDAVXMLParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse() else { throw ExplorerError("Could not read the WebDAV answer.", why: .damaged) }
        // Build 84: an answer that can't be read isn't the answer that nothing is there. Some servers name what is inside a folder too.
        let rows = delegate.responses.filter { !$0.href.isEmpty }
        func isAsked(_ row: RawResponse) -> Bool {
            let path = URL(string: row.href).flatMap { $0.scheme == nil ? nil : $0.path } ?? row.href.removingPercentEncoding ?? row.href
            return (WebDAVSession.normalizePath(path) as NSString).lastPathComponent == name
        }
        guard let row = rows.count == 1 ? rows.first : rows.filter(isAsked).min(by: { $0.href.count < $1.href.count }) else {
            throw ExplorerError("Could not read the WebDAV answer.", why: .damaged)
        }
        // "This one isn't there", said inside an answer about several things.
        guard row.status.isEmpty || row.status.contains(" 200") else {
            if row.status.contains(" 404") { return nil }
            throw ExplorerError("Could not read the WebDAV answer.", why: .damaged)
        }
        return Entry(id: name, name: name, isFolder: row.isCollection,
                     bytes: row.isCollection ? nil : row.contentLength, date: row.modified, look: row.look)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.lowercased()
        textBuffer = ""
        switch local {
        case "response":
            currentResponse = RawResponse()
        case "propstat":
            inPropstat = true
            propstatStatus = ""
            propstatIsCollection = false
            propstatContentLength = nil
            propstatModified = nil
            propstatDisplayName = nil
            propstatVersion = nil
        case "resourcetype":
            inResourceType = true
        case "collection":
            if inResourceType { propstatIsCollection = true }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.lowercased()
        let text = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch local {
        case "href":
            if currentResponse != nil && !inPropstat {
                currentResponse?.href = text
            }
        case "status":
            if inPropstat { propstatStatus = text } else { currentResponse?.status = text }
        case "getcontentlength":
            if inPropstat, let n = Int64(text) { propstatContentLength = n }
        case "getlastmodified":
            if inPropstat, let d = Self.parseDate(text) { propstatModified = d }
        case "displayname":
            if inPropstat, !text.isEmpty { propstatDisplayName = text }
        case "getetag":
            if inPropstat { propstatVersion = Self.strongVersion(text) }
        case "resourcetype":
            inResourceType = false
        case "propstat":
            let ok = propstatStatus.isEmpty || propstatStatus.contains(" 200")
            if ok {
                if propstatIsCollection { currentResponse?.isCollection = true }
                if let len = propstatContentLength { currentResponse?.contentLength = len }
                if let mod = propstatModified { currentResponse?.modified = mod }
                if let dn = propstatDisplayName { currentResponse?.displayName = dn }
                if let version = propstatVersion { currentResponse?.version = version }
            }
            inPropstat = false
        case "response":
            if let resp = currentResponse { responses.append(resp) }
            currentResponse = nil
        default:
            break
        }
        textBuffer = ""
    }

    static func parseDate(_ raw: String) -> Date? {
        let rfc1123 = DateFormatter()
        rfc1123.locale = Locale(identifier: "en_US_POSIX")
        rfc1123.timeZone = TimeZone(secondsFromGMT: 0)
        for fmt in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ] {
            rfc1123.dateFormat = fmt
            if let d = rfc1123.date(from: raw) { return d }
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: raw) { return d }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: raw)
    }
}

// MARK: - Companion JSON Models

private struct CompanionUpdateReplyJSON: Decodable {
    let ok: Bool?
    let version: String?
    let restarting: Bool?
}

private struct CompanionCapsJSON: Decodable {
    let protocolVersion: Int?
    let version: String?
    let hostname: String?
    let root_name: String?
    let max_streams: Int?
    let chunk_size: Int?
    let features: [String]?
    /// Build 75 (NX075-03).
    let peer_id: String?
    let root_id: String?
    /// Build 87.
    struct Place: Decodable { let id: String; let name: String; let level: String; let home: String? }
    let place: String?
    let level: String?
    let home: String?
    let places: [Place]?

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case version, hostname, root_name, max_streams, chunk_size, features, peer_id, root_id, place, level, home, places
    }

    var allPlaces: [PCPlace]? {
        places?.prefix(12).map { PCPlace(id: $0.id, name: String($0.name.prefix(80)), level: PCLevel.read($0.home ?? $0.level) ?? .look) }
    }
}

extension PCRules {
    /// Nil: an older Companion, which says nothing about it.
    init?(level: String?, home: String?) {
        guard let now = PCLevel.read(level) else { return nil }
        self.init(level: now, home: max(now, PCLevel.read(home) ?? now))
    }
}

private struct CompanionListJSON: Decodable {
    struct Row: Decodable {
        let name: String
        let is_dir: Bool
        let size: Int64
        let mtime: Double?
    }
    let entries: [Row]
    /// Build 87.
    let level: String?
    let home: String?
}

private struct CompanionStatJSON: Decodable {
    let name: String
    let path: String
    let is_dir: Bool
    let size: Int64
    let mtime: Double?
    let sha256: String?
    let revision: String?
}

private struct CompanionMeasureJSON: Decodable {
    let bytes: Int64
    let files: Int
    let folders: Int
    let complete: Bool?
}

private struct CompanionSearchJSON: Decodable {
    struct Hit: Decodable {
        let name: String
        let parent: String
        let is_dir: Bool
        let size: Int64
        let mtime: Double?
    }
    let results: [Hit]
}

private struct CompanionUploadInitJSON: Decodable {
    let id: String
    let chunk_size: Int
    let max_streams: Int?
}

/// The PC refused a Replace because the file there changed after the person chose Replace
/// (HTTP 409/412 with `X-NX-Refusal: destination-changed`). Nothing was replaced; the source is kept.
struct ReplaceRefused: LocalizedError, Equatable {
    var name: String?
    var errorDescription: String? {
        if let name { return "“\(name)” changed on the PC after you chose Replace. Nothing was replaced." }
        return "The file changed on the PC after you chose Replace. Nothing was replaced."
    }
}

/// Build 75 (NX075-02): HTTP 409 or 412 with no refusal header, which is how a server (the Companion
/// included) says the name is already there. Typed, so a transfer that used a listing kept from earlier
/// in its batch can list the folder again and ask. The text is the same as before.
struct NameTakenOnServer: LocalizedError, Equatable {
    var message = "That name already exists on the server."
    var errorDescription: String? { message }
}

private struct CompanionUploadCommitJSON: Decodable {
    let ok: Bool
    let size: Int64
    let sha256: String
}

/// Build 75 (NX075-04): `GET /_nx/v1/upload/{id}/status`.
struct CompanionUploadStatusJSON: Decodable {
    let state: String
    let expected_size: Int64
    let received_ranges: [[Int64]]
    let commit_sha256: String?

    var received: USBByteRanges? { USBByteRanges(json: received_ranges) }
}

/// Build 83 (section 2): PC does not handle `/_nx/v1/copy` (404 or 405), so fall back to download+upload.
struct ServerCopyUnavailable: Error {}

/// Build 83 (section 3, rule 4): downloaded copy failed SHA-256 comparison against the original on the PC.
struct DownloadChecksumMismatch: LocalizedError, Equatable {
    let name: String
    var errorDescription: String? {
        "The copy of “\(name)” isn’t the same as the original. Nothing was changed."
    }
}

/// Build 83 (section 2): `POST/GET/DELETE /_nx/v1/copy`.
struct CompanionCopyStatusJSON: Decodable {
    let id: String
    let state: String
    let bytes: Int64
    let total: Int64
    let sha256: String?
    let status: Int?
    let refusal: String?
    let error: String?
}

// MARK: - WebDAV Session (Standard RFC 4918 + Automatic Fast Companion Extensions)

final class WebDAVSession: @unchecked Sendable {
    static func accepts(systemAccepted: Bool, fingerprint: String, saved: String?) -> Bool {
        guard let saved, !saved.isEmpty else { return systemAccepted }
        return saved == fingerprint
    }

    let baseURL: URL
    let baseURLString: String
    let basePath: String
    let auth: WebDAVAuth
    let pinnedCertSHA256: String?
    let displayName: String
    let capabilities: WebDAVCapabilities

    private let urlSession: URLSession
    private let delegate: WebDAVSessionDelegate
    private let sessionLock = NSLock()
    private var isDisconnected = false
    /// Build 83, part 2: the live X-NX-Root stamp, updated once after a Companion restart with the same rootID.
    private var currentRootStamp: String?
    private var rootRefresh: (id: UInt64, from: String, task: Task<String?, Never>)?
    private var nextRootRefreshID: UInt64 = 0
    var activeRootStamp: String? { sessionLock.withLock { currentRootStamp } }
    private var restartFoundAt: TimeInterval?
    /// Build 87: what the PC has said last about this folder.
    private var currentRules: PCRules
    var rules: PCRules { sessionLock.withLock { currentRules } }
    /// Build 75 (NX075-05): another session to the same PC and the same shared folder that requests go over
    /// now, on the cable or on Wi-Fi. Nil: this session's own route. This session's address and key still
    /// name the PC and the folder; only the way there changes.
    private var detour: WebDAVSession?
    /// Earlier detours, kept until this session ends so a request still running on one finishes there.
    private var retired: [WebDAVSession] = []
    /// Build 75 (NX075-05): moves this session's transfers between the cable and Wi-Fi. Nil for a plain
    /// WebDAV server or a Companion that can't carry a transfer over to the other route.
    let router: CompanionTransportRouter?
    /// Build 84: the way that this session itself was opened on, said by whoever opened it.
    let link: CompanionLink
    /// Build 86: only from outside. `pinnedCertSHA256` is then the certificate of the PC, which has said behind the door who it is.
    private let pass: AwayPass?

    private init(baseURL: URL, baseURLString: String, link: CompanionLink, auth: WebDAVAuth,
                 pinnedCertSHA256: String?, displayName: String,
                 capabilities: WebDAVCapabilities, urlSession: URLSession,
                 delegate: WebDAVSessionDelegate, pass: AwayPass?) {
        self.pass = pass
        self.baseURL = baseURL
        self.baseURLString = baseURLString
        self.basePath = Self.normalizePath(baseURL.path)
        self.link = link
        self.auth = auth
        self.pinnedCertSHA256 = pinnedCertSHA256
        self.displayName = displayName
        self.capabilities = capabilities
        self.currentRootStamp = capabilities.rootStamp
        self.currentRules = capabilities.rules ?? (capabilities.isCompanion ? .before87(link) : PCRules())
        self.urlSession = urlSession
        self.delegate = delegate
        self.router = capabilities.supportsResumableSwitch && capabilities.peerID != nil && capabilities.rootID != nil
            ? CompanionTransportRouter() : nil
    }

    deinit {
        disconnect()
    }

    // MARK: Path Helpers

    /// A Companion's answer to plain HTTP over Wi-Fi: 426 Upgrade Required, marked as the Companion's.
    static func companionWantsHTTPS(_ response: HTTPURLResponse, url: URL) -> Bool {
        response.statusCode == 426
            && url.scheme?.lowercased() == "http"
            && response.value(forHTTPHeaderField: "X-NewExplorer-Companion") == "1"
    }

    /// The token of a PC, or this iPhone's own grant, would go over the network without encryption. The USB cable is this iPhone itself.
    private static func wouldShowItsToken(_ auth: WebDAVAuth, to url: URL) -> Bool {
        auth.kind == .token && url.scheme?.lowercased() == "http" && !isLoopbackHost(url.host)
    }

    /// The first request to a server. A Companion answers it with "use https" when it comes over plain HTTP, and needs no token
    /// for that. So the token waits for the encrypted connection.
    static func firstRequest(to url: URL, auth: WebDAVAuth) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "OPTIONS"
        if !wouldShowItsToken(auth, to: url), let header = auth.authorizationHeader {
            request.setValue(header, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// The same server, however the two addresses are written.
    static func isSameAddress(_ one: String, _ other: String) -> Bool {
        guard let one = try? canonicalBaseURL(one).string, let other = try? canonicalBaseURL(other).string else { return false }
        return one.caseInsensitiveCompare(other) == .orderedSame
    }

    static func canonicalBaseURL(_ rawInput: String) throws -> (url: URL, string: String) {
        var trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ExplorerError("Enter a WebDAV or Companion URL (for example http://192.168.1.50:8088).")
        }
        if !trimmed.contains("://") {
            trimmed = "http://" + trimmed
        }
        guard var comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty else {
            throw ExplorerError("Enter a valid http:// or https:// WebDAV URL.")
        }
        comps.scheme = scheme
        comps.query = nil
        comps.fragment = nil
        var path = comps.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        comps.path = path == "/" ? "" : path
        guard let url = comps.url else {
            throw ExplorerError("Enter a valid WebDAV URL.")
        }
        return (url, url.absoluteString)
    }

    static func normalizePath(_ path: String) -> String {
        let parts = path.split(separator: "/").filter { !$0.isEmpty && $0 != "." }
        return "/" + parts.joined(separator: "/")
    }

    static func samePath(_ a: String, _ b: String) -> Bool {
        normalizePath(a) == normalizePath(b)
    }

    static func isInside(_ path: String, _ folder: String) -> Bool {
        let inner = normalizePath(path), outer = normalizePath(folder)
        return inner != outer && (outer == "/" || inner.hasPrefix(outer + "/"))
    }

    func child(_ base: String, _ name: String) -> String {
        let norm = Self.normalizePath(base)
        return norm == "/" ? "/" + name : norm + "/" + name
    }

    /// Build 87: the folder that was saved, on the PC that was meant (by certificate), or none.
    func mustBe(_ folder: PCFolder?, of pc: String? = nil) throws {
        func stop(_ words: String, _ why: NXWhy) -> ExplorerError { disconnect(); return ExplorerError(words, why: why) }
        // The connection itself has checked a pinned certificate already.
        if let pc, !CompanionPeer.same(capabilities.peerID ?? pinnedCertSHA256, pinned: pc) { throw stop(PCWords.notSaved, .otherKey) }
        if let words = folder?.whyNot(capabilities.rootID) { throw stop(words, .notFound) }
    }

    func sameServer(as other: WebDAVSession) -> Bool {
        if self === other { return true }
        if let id = capabilities.rootID, !id.isEmpty, let otherID = other.capabilities.rootID, !otherID.isEmpty {
            guard id == otherID, capabilities.peerID == other.capabilities.peerID else { return false }
        } else {
            guard activeRootStamp == other.activeRootStamp else { return false }
        }
        return baseURLString.caseInsensitiveCompare(other.baseURLString) == .orderedSame
            && auth.kind == other.auth.kind
            && auth.username.caseInsensitiveCompare(other.auth.username) == .orderedSame
    }

    func itemURL(forPath path: String, trailingSlash: Bool = false) -> URL {
        let rel = Self.normalizePath(path)
        var url = baseURL
        for segment in rel.split(separator: "/").map(String.init) {
            url.appendPathComponent(segment, isDirectory: false)
        }
        if trailingSlash && !url.absoluteString.hasSuffix("/") {
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comps?.percentEncodedPath += "/"
            if let withSlash = comps?.url { return withSlash }
        }
        return url
    }

    private func companionPath(_ path: String) -> String {
        let norm = Self.normalizePath(path)
        if basePath == "/" { return norm }
        if norm == "/" { return basePath }
        return basePath + norm
    }

    private func companionAPIURL(_ endpoint: String, queryItems: [URLQueryItem] = []) -> URL {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        comps.path = "/_nx/v1/" + endpoint
        if !queryItems.isEmpty {
            comps.queryItems = queryItems
            // The PC reads a plus sign in a query as a space, and URLComponents leaves it as it is.
            comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return comps.url!
    }

    var supportsTransferStatus: Bool {
        guard capabilities.isCompanion, let version = capabilities.companionVersion else { return false }
        return version.compare("1.0.42", options: .numeric) != .orderedAscending
    }

    /// Over Wi-Fi: a small request that tells NewExplorer Companion this iPhone still shows the PC,
    /// so the PC's "Your iPhone is browsing this PC" stays steady. Not sent over the USB cable.
    /// Build 86: from outside it never makes Face ID ask.
    func companionPing() async {
        guard capabilities.isCompanion, link != .usb, activeLink != .away || AwayLock.shared.holds else { return }
        await askRules()
    }

    /// Build 87: what may be done in this folder now, and which folders there are.
    private func askRules() async {
        let req = makeRequest(url: companionAPIURL("caps"), method: "GET", timeout: 5, withMark: false)
        guard let (data, http) = try? await sendDataOnce(req), (200...299).contains(http.statusCode),
              let caps = try? JSONDecoder().decode(CompanionCapsJSON.self, from: data) else { return }
        heard(PCRules(level: caps.level, home: caps.home))
        Self.tell(caps.allPlaces, of: capabilities.peerID)
    }

    private func heard(_ rules: PCRules?) { if let rules { sessionLock.withLock { currentRules = rules } } }

    private static func tell(_ places: [PCPlace]?, of peerID: String?) {
        guard let places, let pc = CompanionPeer.normalized(peerID) else { return }
        Task { @MainActor in TrustedPCs.shared.heard(places, of: pc) }
    }

    /// Build 87: which folder of the PC a request means.
    static let placeHeader = "X-NX-Place"
    /// The PC has said no because of its rules for this iPhone.
    static func isAboutRules(_ refusal: String?) -> Bool { ["level", "away", "place-closed", "place-gone"].contains(refusal) }

    /// Build 83 (second review): asks NewExplorer Companion for its mark just before "Delete …?" opens. If the PC was
    /// restarted earlier, the yes counts; if it restarts while it is asked, it doesn't. Without an answer the old mark stays,
    /// also when a slow PC needs longer than `limit`: the question doesn't wait for it (third review).
    func renewMark(within limit: TimeInterval = 3) async {
        guard capabilities.isCompanion else { return }
        await withCheckedContinuation { (goOn: CheckedContinuation<Void, Never>) in
            let once = NXOnce()
            Task { [self] in
                _ = try? await sendData(makeRequest(url: companionAPIURL("caps"), method: "GET", timeout: 2))
                if once.claim() { goOn.resume() }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                if once.claim() { goOn.resume() }
            }
        }
    }

    /// This iPhone itself. A name such as "127.local" can be another computer, so of all others only the addresses 127.x.x.x count,
    /// without a zero in front of a number ("127.0.0.09" isn't an address).
    static func isLoopbackHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        if host == "localhost" || host == "::1" { return true }
        let numbers = host.split(separator: ".", omittingEmptySubsequences: false)
        return numbers.count == 4 && numbers[0] == "127" && numbers.allSatisfy { number in UInt8(number).map { "\($0)" } == String(number) }
    }

    // MARK: Build 75 (NX075-05): the route requests go over

    /// Active transfers and media streams holding this session; while > 0, route switches happen only at piece boundaries.
    private var activeUseCount = 0

    func beginActiveUse() {
        sessionLock.withLock { activeUseCount += 1 }
    }

    func endActiveUse() {
        sessionLock.withLock { activeUseCount = max(0, activeUseCount - 1) }
    }

    /// True when no copy or film is actively using this session, so an idle route sync may move it.
    var isIdleForRouteSwitch: Bool {
        sessionLock.withLock { activeUseCount == 0 && !isDisconnected }
    }

    /// The way requests go over now.
    var activeLink: CompanionLink { sessionLock.withLock { (detour ?? self).link } }

    /// Build 84: over the cable each PC has its own entrance, a port on this iPhone.
    var cableEntrance: Int? {
        let way = sessionLock.withLock { detour ?? self }
        return way.link == .usb ? way.baseURL.port : nil
    }

    /// Build 83 (NX083-01): the next piece goes to a Companion over Wi-Fi, so its size fits the Wi-Fi.
    private var piecesFitWiFi: Bool { capabilities.isCompanion && activeLink != .usb }

    /// Sends requests over `other` from now on. The router checks first that `other` is the same PC, the
    /// same run of NewExplorer Companion and the same shared folder. A session on this session's own
    /// address and key ends the detour.
    func adoptRoute(_ other: WebDAVSession) {
        // Take over the mark of the run that answers on the adopted route (same mark for a running copy).
        let mark = other.activeRootStamp, rules = other.rules
        let unused: WebDAVSession? = sessionLock.withLock {
            guard !isDisconnected else { return other }
            // Build 87: from outside the same folder may allow less.
            currentRules = rules
            if let mark, !mark.isEmpty { currentRootStamp = mark }
            if let current = detour { retired.append(current) }
            if other.baseURLString == baseURLString && other.auth == auth {
                detour = nil
                return other
            }
            detour = other
            return nil
        }
        unused?.disconnect()
    }

    /// The URLSession and delegate of the route requests go over now, with the request pointed at it.
    /// Called with `sessionLock` held.
    private func routedLocked(_ req: URLRequest) -> (URLSession, WebDAVSessionDelegate, URLRequest) {
        guard let via = detour else { return (urlSession, delegate, req) }
        return (via.urlSession, via.delegate, Self.pointed(req, to: via.baseURL, auth: via.auth))
    }

    /// The same request on another route to the same PC: only the scheme, host and port change, and the
    /// key is that route's. The path stays, since both routes share the same base path.
    static func pointed(_ req: URLRequest, to route: URL, auth: WebDAVAuth) -> URLRequest {
        var out = req
        func moved(_ url: URL) -> URL? {
            guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            comps.scheme = route.scheme
            comps.host = route.host
            comps.port = route.port
            return comps.url
        }
        if let url = req.url, let to = moved(url) { out.url = to }
        if let destination = req.value(forHTTPHeaderField: "Destination"),
           let url = URL(string: destination), let to = moved(url) {
            out.setValue(to.absoluteString, forHTTPHeaderField: "Destination")
        }
        out.setValue(auth.authorizationHeader, forHTTPHeaderField: "Authorization")
        return out
    }

    /// A short check that the route requests go over now still answers.
    func activeRouteAnswers(_ refused: RefusedMark? = nil) async -> Bool {
        let req = makeRequest(url: companionAPIURL("caps"), method: "GET", timeout: 3)
        guard let (_, http) = try? await sendData(req, refreshRoot: false) else { return false }
        if Self.refusal(of: http) == "root-changed" { refused?.set(req.value(forHTTPHeaderField: "X-NX-Root")) }
        return (200...299).contains(http.statusCode)
    }

    /// Build 86: from outside it never makes Face ID ask.
    func publishTransferStatus(_ query: [URLQueryItem]) async {
        guard supportsTransferStatus, activeLink != .away || AwayLock.shared.lets else { return }
        let req = makeRequest(url: companionAPIURL("transfer/status", queryItems: query), method: "POST", timeout: 2, withMark: false)
        _ = try? await sendData(req, refreshRoot: false)
    }

    /// `withMark` is false only for the two small calls that touch no file ("still here" and the window's progress): with the
    /// mark from before a restart the PC would refuse each of them.
    private func makeRequest(url: URL, method: String, timeout: TimeInterval = 30, rootStamp: String? = nil, withMark: Bool = true) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        if withMark, let root = rootStamp ?? activeRootStamp { req.setValue(root, forHTTPHeaderField: "X-NX-Root") }
        // Build 87: always by its name. Without one the PC takes the first folder, and which one that is can change.
        if let place = capabilities.placeID { req.setValue(place, forHTTPHeaderField: Self.placeHeader) }
        if capabilities.isCompanion, !NXDiagnostics.operation.isEmpty {
            req.setValue(NXDiagnostics.operation, forHTTPHeaderField: "X-NX-Operation")
        }
        if let hdr = auth.authorizationHeader {
            req.setValue(hdr, forHTTPHeaderField: "Authorization")
        }
        return req
    }

    /// Build 83, part 2: validates an identity probe after `root-changed`. Returns the new `X-NX-Root`
    /// stamp only when the same PC serves the same `rootID` under a fresh stamp.
    static func refreshedRootStamp(current: WebDAVCapabilities, probed: WebDAVCapabilities,
                                   pinnedCertSHA256: String?, staleStamp: String) -> String? {
        guard current.isCompanion, probed.isCompanion,
              let currentRoot = current.rootID, !currentRoot.isEmpty,
              probed.rootID == currentRoot,
              let newStamp = probed.rootStamp, !newStamp.isEmpty,
              newStamp != staleStamp else { return nil }
        if let currentPeer = current.peerID {
            guard probed.peerID == currentPeer else { return nil }
        } else {
            guard probed.peerID == nil, let pin = pinnedCertSHA256, !pin.isEmpty else { return nil }
        }
        return newStamp
    }

    /// Build 83, part 2: asks the PC once who it is after `root-changed` at the same address, certificate
    /// and key. Concurrent requests with the same stale stamp share the single probe.
    private func refreshRootStamp(after staleStamp: String) async -> String? {
        guard capabilities.isCompanion, let rootID = capabilities.rootID, !rootID.isEmpty else { return nil }
        enum Action {
            case already(String)
            case wait(Task<String?, Never>)
            case run(UInt64, Task<String?, Never>)
            case none
        }
        let action: Action = sessionLock.withLock {
            guard !isDisconnected else { return .none }
            if let live = currentRootStamp, live != staleStamp {
                return .already(live)
            }
            if let running = rootRefresh, running.from == staleStamp {
                return .wait(running.task)
            }
            let via = detour
            let targetURL = via?.baseURLString ?? baseURLString
            let targetAuth = via?.auth ?? auth
            let targetPin = via?.pinnedCertSHA256 ?? pinnedCertSHA256
            let targetPass = (via ?? self).pass
            let targetTitle = displayName
            // The way of the session that asks, not a new guess.
            let targetLink = (via ?? self).link
            let expectedCaps = capabilities
            nextRootRefreshID &+= 1
            let refreshID = nextRootRefreshID
            let task = Task<String?, Never> { [weak self] in
                guard let probe = try? await WebDAVSession.connect(
                    url: targetURL,
                    link: targetLink,
                    auth: targetAuth,
                    pinnedCertSHA256: targetPin,
                    displayName: targetTitle,
                    pass: targetPass,
                    place: expectedCaps.placeID
                ) else { return nil }
                defer { probe.disconnect() }
                guard probe.baseURLString.caseInsensitiveCompare(targetURL) == .orderedSame,
                      let fresh = WebDAVSession.refreshedRootStamp(
                          current: expectedCaps,
                          probed: probe.capabilities,
                          pinnedCertSHA256: targetPin,
                          staleStamp: staleStamp
                      ) else { return nil }
                if let self {
                    let updateDetour: WebDAVSession? = self.sessionLock.withLock {
                        guard !self.isDisconnected else { return nil }
                        if self.currentRootStamp == staleStamp {
                            self.currentRootStamp = fresh
                        }
                        return self.detour === via ? via : nil
                    }
                    if let updateDetour {
                        updateDetour.sessionLock.withLock {
                            if updateDetour.currentRootStamp == staleStamp {
                                updateDetour.currentRootStamp = fresh
                            }
                        }
                    }
                }
                return fresh
            }
            rootRefresh = (refreshID, staleStamp, task)
            return .run(refreshID, task)
        }
        switch action {
        case let .already(live):
            return live
        case let .wait(task):
            return await task.value
        case let .run(refreshID, task):
            let result = await task.value
            sessionLock.withLock {
                if rootRefresh?.id == refreshID { rootRefresh = nil }
            }
            return result
        case .none:
            return nil
        }
    }

    private func sendData(_ req: URLRequest, refreshRoot: Bool = true, meter: TransferMeter? = nil,
                          onBytesReceived: ((Int64) -> Void)? = nil) async throws -> (Data, HTTPURLResponse) {
        let result = try await sendDataOnce(req, meter: meter, onBytesReceived: onBytesReceived)
        if refreshRoot,
           Self.refusal(of: result.1) == "root-changed",
           let stale = req.value(forHTTPHeaderField: "X-NX-Root"),
           let fresh = await refreshRootStamp(after: stale) {
            var retry = req
            retry.setValue(fresh, forHTTPHeaderField: "X-NX-Root")
            return try await sendDataOnce(retry, meter: meter, onBytesReceived: onBytesReceived)
        }
        // Build 87: the PC allows less here than the app knew, so what can't be done is grey from now on.
        if capabilities.rules != nil, Self.isAboutRules(Self.refusal(of: result.1)) { await askRules() }
        return result
    }

    /// No request goes into a cable that has no live connection (Rule 3 of Build 83 review repair 1).
    /// Build 86: from outside only while the iPhone has its key and Face ID has said yes, and only to look and to copy.
    private func ensureWayIsOpen(_ req: URLRequest) async throws {
        switch activeLink {
        case .usb:
            if CompanionTransportRouter.source?.cableIsOut(for: capabilities.peerID, entrance: cableEntrance) == true {
                throw URLError(.networkConnectionLost)
            }
        case .wifi: break
        case .away:
            guard AwayDoors.shared.door(to: capabilities.peerID) != nil else { throw ExplorerError(AwayWords.isOff, why: .notTrusted) }
            guard !AwayWay.changes(req, level: rules.level) else { throw ExplorerError(rules.whyNot(.all) ?? AwayWords.onlyLooks, status: 403, why: .refused) }
            try await AwayLock.shared.open()
        }
    }

    /// Build 86: the PC has answered this session. "Last seen" is the time of such an answer, and a PC that was silent is here again. Over Away 401
    /// is the answer of one that doesn't let this iPhone in.
    private func hearAgain(_ http: HTTPURLResponse) {
        let pc = capabilities.peerID, link = activeLink
        guard capabilities.isCompanion, link != .away || http.statusCode != 401 else { return }
        let (isNews, isDue) = PCAnswers.shared.heard(pc, over: link), wasSilent = AwayDoors.shared.isNews(http.statusCode, over: link, from: pc)
        guard isNews || isDue || wasSilent else { return }
        Task { @MainActor in MyDevices.shared.answered(pc, over: link, isNews: isNews || wasSilent) }
    }

    /// Build 86: nobody has answered this request. An open folder stays, and the page of the PC doesn't say "Connected" any more.
    private func hearNothing(_ error: Error, over link: CompanionLink, since began: TimeInterval) {
        let pc = capabilities.peerID
        guard capabilities.isCompanion, PCAnswers.isNoAnswer(error), PCAnswers.shared.noAnswer(pc, over: link, since: began) else { return }
        Task { @MainActor in MyDevices.shared.isSilent(pc, over: link) }
    }

    private func sendDataOnce(_ req: URLRequest, meter: TransferMeter? = nil,
                              onBytesReceived: ((Int64) -> Void)? = nil) async throws -> (Data, HTTPURLResponse) {
        try await ensureWayIsOpen(req)
        let began = ProcessInfo.processInfo.systemUptime, link = activeLink
        let taskHolder = TaskBox<URLSessionDataTask>()
        let cancelWatcher = TaskBox<Task<Void, Never>>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let created: URLSessionDataTask? = autoreleasepool {
                    sessionLock.withLock {
                        guard !isDisconnected else { return nil }
                        let (wire, wireDelegate, routed) = routedLocked(req)
                        let task = wire.dataTask(with: routed) { [wireDelegate] data, response, error in
                            cancelWatcher.get()?.cancel()
                            autoreleasepool {
                                if let error {
                                    // Build 83 (repair 2.5): capture real bytes received from URLSessionTask before throwing.
                                    let taskGot = taskHolder.get()?.countOfBytesReceived ?? 0
                                    let got = taskGot > 0 ? taskGot : Int64(data?.count ?? 0)
                                    onBytesReceived?(got)
                                    if let challenge = wireDelegate.consumeCertificateChallenge() {
                                        continuation.resume(throwing: challenge)
                                    } else {
                                        self.hearNothing(error, over: link, since: began)
                                        continuation.resume(throwing: error)
                                    }
                                    return
                                }
                                guard let http = response as? HTTPURLResponse else {
                                    continuation.resume(throwing: ExplorerError("Unexpected non-HTTP response from WebDAV server."))
                                    return
                                }
                                self.hearAgain(http)
                                continuation.resume(returning: (data ?? Data(), http))
                            }
                        }
                        taskHolder.set(task)
                        task.resume()
                        return task
                    }
                }
                guard let task = created else {
                    continuation.resume(throwing: ExplorerError("WebDAV session disconnected.", why: .connectionLost))
                    return
                }
                if Task.isCancelled || meter?.isCancelled == true {
                    task.cancel()
                } else if let meter {
                    cancelWatcher.set(Task.detached {
                        while !Task.isCancelled && task.state != .completed && task.state != .canceling {
                            if meter.isCancelled {
                                task.cancel()
                                break
                            }
                            try? await Task.sleep(nanoseconds: 50_000_000)
                        }
                    })
                }
            }
        } onCancel: {
            cancelWatcher.get()?.cancel()
            taskHolder.get()?.cancel()
        }
    }

    private func sendUploadChunk(_ req: URLRequest, body: Data) async throws -> (Data, HTTPURLResponse) {
        try await ensureWayIsOpen(req)
        let began = ProcessInfo.processInfo.systemUptime, link = activeLink
        let taskHolder = TaskBox<URLSessionUploadTask>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let created: URLSessionUploadTask? = autoreleasepool {
                    sessionLock.withLock {
                        guard !isDisconnected else { return nil }
                        let (wire, wireDelegate, routed) = routedLocked(req)
                        let task = wire.uploadTask(with: routed, from: body) { [wireDelegate] data, response, error in
                            autoreleasepool {
                                if let error {
                                    if let challenge = wireDelegate.consumeCertificateChallenge() {
                                        continuation.resume(throwing: challenge)
                                    } else {
                                        self.hearNothing(error, over: link, since: began)
                                        continuation.resume(throwing: error)
                                    }
                                    return
                                }
                                guard let http = response as? HTTPURLResponse else {
                                    continuation.resume(throwing: ExplorerError("Unexpected non-HTTP response from WebDAV server."))
                                    return
                                }
                                self.hearAgain(http)
                                continuation.resume(returning: (data ?? Data(), http))
                            }
                        }
                        taskHolder.set(task)
                        task.resume()
                        return task
                    }
                }
                guard let task = created else {
                    continuation.resume(throwing: ExplorerError("WebDAV session disconnected.", why: .connectionLost))
                    return
                }
                if Task.isCancelled {
                    task.cancel()
                }
            }
        } onCancel: {
            taskHolder.get()?.cancel()
        }
    }

    static func shouldRetryChunkStatus(_ statusCode: Int) -> Bool {
        statusCode == 408 || statusCode == 500 || statusCode == 502 || statusCode == 503 || statusCode == 504
    }

    static func shouldRetryChunkError(_ error: Error) -> Bool {
        if error is CancellationError || error is WebDAVCertificateChallenge { return false }
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost,
                 .cannotFindHost, .notConnectedToInternet, .badServerResponse,
                 .zeroByteResource, .resourceUnavailable, .callIsActive:
                return true
            default:
                return false
            }
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            return ns.code == Int(ECONNRESET) || ns.code == Int(EPIPE) || ns.code == Int(ETIMEDOUT)
        }
        return false
    }

    /// Build 75 review (FIX-01): a broken piece on a movable session whose cable has no live connection
    /// left: retrying on the cable only waits; the caller moves the transfer instead.
    static func cableIsOut(hasRouter: Bool, link: CompanionLink, error: Error, standbyLive: () -> Bool) -> Bool {
        hasRouter && link == .usb && mayResume(error) && !standbyLive()
    }

    /// Build 58: how long a piece of a parallel transfer may go without data before it is retried. Build 80: the
    /// media player's `readRange` keeps it; copies use `pieceTimeout`, which gives a slow link more time.
    static let pieceIdleTimeout: TimeInterval = 12

    /// Build 80 (R1-08): this PC and the route in use now, the key a copy's speed is kept under.
    func speedKey() -> String? {
        NXPieceTimeout.key(peer: capabilities.peerID, route: activeLink.rawValue)
    }

    /// Build 80 (NX080-06 f): how long a copy's piece may go without news on this try. The speed is this copy's own
    /// once 1 MiB and 2 s have passed, else the last one measured with this PC over this route since the app started.
    /// Build 80 (R1-08): the copy's speed is kept only while the route is the one it started on (`startKey`).
    func pieceTimeout(pieceBytes: Int64, connections: Int, meter: TransferMeter?, attempt: Int, startKey: String?) -> TimeInterval {
        let key = speedKey()
        var speed: Double?
        if let meter, let own = NXPieceTimeout.speed(of: meter) {
            if let startKey, startKey == key { NXPieceTimeout.remember(own, for: key) }
            speed = own
        } else {
            speed = NXPieceTimeout.last(for: key)
        }
        return NXPieceTimeout.seconds(pieceBytes: pieceBytes, connections: connections, speed: speed, attempt: attempt)
    }

    /// Test helper for Build 83 repairs 2.5 & 2.6: runs `runChunkWithRetry` against an isolated `NXDiagnostics`.
    func runChunkWithRetryForTests(
        allowed: ClosedRange<Int> = 200...299,
        maxAttempts: Int = 4,
        offset: Int64 = 0,
        pieceBytes: Int64 = 0,
        isDownload: Bool = false,
        diagnostics: NXDiagnostics,
        request: URLRequest,
        uploadBody: Data? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let lastGot = TaskBox<Int64>()
        return try await runChunkWithRetry(
            allowed: allowed,
            maxAttempts: maxAttempts,
            offset: offset,
            pieceBytes: pieceBytes,
            isDownload: isDownload,
            receivedBytes: { lastGot.get() },
            diagnostics: diagnostics,
            meter: nil
        ) {
            lastGot.clear()
            if let body = uploadBody {
                return try await self.sendUploadChunk(request, body: body)
            }
            return try await self.sendData(request, refreshRoot: false, onBytesReceived: { lastGot.set($0) })
        }
    }

    /// Build 83 (section 5 + repair 2.6 + last points #10): maps a transport/local piece failure to one of the five fixed reason words.
    /// Returns nil for HTTP answers (which carry their HTTP status in `code` instead of a connection `reason`).
    static func pieceFailureReason(_ error: Error, cancelled: Bool) -> String? {
        if cancelled || error is CancellationError { return "cancelled" }
        if let exp = error as? ExplorerError, exp.status != nil { return nil }
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .timedOut: return "timed_out"
            case .cannotConnectToHost, .cannotFindHost, .notConnectedToInternet: return "route_lost"
            default: return "body_ended"
            }
        }
        let posixCode: Int32?
        if let posix = error as? POSIXError {
            posixCode = posix.code.rawValue
        } else {
            let ns = error as NSError
            posixCode = ns.domain == NSPOSIXErrorDomain ? Int32(ns.code) : nil
        }
        if let code = posixCode {
            switch code {
            case ETIMEDOUT:
                return "timed_out"
            case ENOTCONN, ENETDOWN, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH:
                return "route_lost"
            case ENOSPC, EDQUOT, EIO, EROFS:
                return "disk"
            default:
                return "body_ended"
            }
        }
        return "body_ended"
    }

    private struct ChunkHTTPError: NXOwnError {
        let wrapped: Error
        var nxWord: String { "piece" }
        var nxWhy: NXWhy? { (wrapped as? NXOwnError)?.nxWhy }
        var nxStatus: Int? { (wrapped as? NXOwnError)?.nxStatus }
        var nxPlace: NXCodePlace? { (wrapped as? NXOwnError)?.nxPlace }
    }

    /// Build 76 (NX076-01): `pieceBytes` is the piece's length, counted in the timing record each time
    /// the piece has to be asked for or sent again.
    /// Build 83 (NX083-01): `tooLarge` hears of every try without an answer in time. When it says that the piece is larger than
    /// the pieces cut now, the piece isn't tried again as a whole: `PieceTooLarge` is thrown, and the caller cuts its range anew.
    private func runChunkWithRetry(
        allowed: ClosedRange<Int> = 200...299,
        maxAttempts: Int = 4,
        offset: Int64 = 0,
        pieceBytes: Int64 = 0,
        isDownload: Bool = false,
        receivedBytes: (() -> Int64?)? = nil,
        diagnostics: NXDiagnostics = .shared,
        meter: TransferMeter?,
        copyStamp: String? = nil,
        tooLarge: (_ attempt: Int) -> Bool = { _ in false },
        operation: () async throws -> (Data, HTTPURLResponse)
    ) async throws -> (Data, HTTPURLResponse) {
        let backoffsNs: [UInt64] = [250_000_000, 750_000_000, 1_500_000_000]
        var attempt = 0
        while true {
            try meter?.check()
            try Task.checkCancellation()
            attempt += 1
            let attemptStart = ProcessInfo.processInfo.systemUptime
            do {
                let (data, http) = try await operation()
                if allowed.contains(http.statusCode) {
                    return (data, http)
                }
                let durMs = Int64((max(ProcessInfo.processInfo.systemUptime - attemptStart, 0) * 1000).rounded())
                // Build 83 (repairs 2.5 & 2.6 + last points #12): HTTP answer writes `code` without `reason`
                // and omits `received` (the refusal text is not file bytes); every repeated or refused piece writes one `piece_failed`.
                diagnostics.pieceFailed(offset: offset, length: pieceBytes,
                                        received: nil,
                                        durationMs: durMs, attempt: attempt,
                                        reason: nil, code: http.statusCode)
                let err: Error
                if Self.refusal(of: http) == "root-changed" {
                    err = await rootChangedError(after: copyStamp ?? activeRootStamp, status: http.statusCode)
                } else {
                    err = Self.httpError(for: http, data: data)
                }
                if attempt < maxAttempts && Self.shouldRetryChunkStatus(http.statusCode) {
                    diagnostics.event("retry_http", item: attempt, code: http.statusCode)
                    NXRunFacts.shared.retried(bytes: pieceBytes)
                    let delay = backoffsNs[min(attempt - 1, backoffsNs.count - 1)]
                    try await Task.sleep(nanoseconds: delay)
                    continue
                }
                throw ChunkHTTPError(wrapped: err)
            } catch let httpErr as ChunkHTTPError {
                throw httpErr.wrapped
            } catch {
                let durMs = Int64((max(ProcessInfo.processInfo.systemUptime - attemptStart, 0) * 1000).rounded())
                let isCanc = meter?.isCancelled == true || Task.isCancelled
                let reason = Self.pieceFailureReason(error, cancelled: isCanc)
                let httpCode = (error as? ExplorerError)?.status
                diagnostics.pieceFailed(offset: offset, length: pieceBytes,
                                        received: isDownload ? receivedBytes?() : nil,
                                        durationMs: durMs, attempt: attempt,
                                        reason: reason, code: httpCode)
                if isCanc {
                    throw CancellationError()
                }
                let disconnected = sessionLock.withLock { isDisconnected }
                // Build 75 review (FIX-01): the cable is out (the PC has no live connection waiting on it),
                // so the piece goes straight to the route settle instead of three tries on a dead cable.
                if Self.cableIsOut(hasRouter: router != nil, link: activeLink, error: error,
                                   standbyLive: { USBBridgeService.cableStandbyLive(entrance: self.cableEntrance) }) {
                    throw error
                }
                if (error as? URLError)?.code == .timedOut {
                    NSLog("NewExplorer: a transfer piece got no data in time (try %d), asking for it again", attempt)
                    if !disconnected && tooLarge(attempt) {
                        NXDiagnostics.shared.event("retry_io", bytes: pieceBytes, item: attempt, code: (error as NSError).code)
                        throw PieceTooLarge()
                    }
                }
                if !disconnected && attempt < maxAttempts && Self.shouldRetryChunkError(error) {
                    NXDiagnostics.shared.event("retry_io", bytes: pieceBytes, item: attempt, code: (error as NSError).code)
                    NXRunFacts.shared.retried(bytes: pieceBytes)
                    let delay = backoffsNs[min(attempt - 1, backoffsNs.count - 1)]
                    try await Task.sleep(nanoseconds: delay)
                    continue
                }
                throw error
            }
        }
    }

    /// The Companion's comma-separated feature list from OPTIONS `X-NewExplorer-Capabilities`.
    /// Unknown names are kept and simply never asked about.
    static func companionFeatures(_ header: String?) -> Set<String> {
        Set((header ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty })
    }

    /// A revision as the Companion sends it in `X-NX-Revision`: exactly 64 hex digits.
    static func isRevision(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102) }
    }

    /// Why the Companion refused a request, from its `X-NX-Refusal` header (never from the text).
    static func refusal(of response: HTTPURLResponse) -> String? {
        // Build 87: 403 and 404 too, for the rules of a PC.
        guard [403, 404, 409, 412].contains(response.statusCode) else { return nil }
        return response.value(forHTTPHeaderField: "X-NX-Refusal")?
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// Build 76 review (B76-03): how the PC says why it refused the share.
    static let shareHeader = "X-NX-Share"
    static let sharePairMessage = "This PC opens its shared folder only for iPhones it approved. Open My devices, tap the PC, then Trust this PC, and approve it in NewExplorer Companion on the PC."
    static let shareCheckMessage = "This PC no longer accepts this iPhone. Open My devices to see whether the PC revoked or disconnected it."

    static let sharedFolderChangedMessage = "Shared folder changed. Reconnect to the PC."
    static let restartStoppedCopyMessage = "NewExplorer Companion was closed or restarted on the PC, so the copy stopped. Start it again."
    /// Build 84: the same, but the answer that got lost may have been a yes.
    static let restartUncertainMessage = "NewExplorer Companion was closed or restarted on the PC before it confirmed the final result. Check both locations before retrying."
    static let restartStoppedDeleteMessage = "NewExplorer Companion was closed or restarted on the PC, so deleting stopped. Look at the folder before you delete the rest."

    /// Build 83 (review repair 4): when the PC refuses the mark (`root-changed`) in the middle of a copy or
    /// delete, asks once who it is (`refreshRootStamp(after:)`). Same PC + same shared folder means Companion
    /// was closed or restarted; everything else keeps the shared-folder wording. The operation still stops.
    func rootChangedError(after staleStamp: String?, restarted: String = restartStoppedCopyMessage, status: Int = 409) async -> Error {
        if let staleStamp, !staleStamp.isEmpty, await refreshRootStamp(after: staleStamp) != nil {
            sessionLock.withLock { restartFoundAt = ProcessInfo.processInfo.systemUptime }
            return ExplorerError(restarted, status: status, why: .otherFolder)
        }
        return ExplorerError(Self.sharedFolderChangedMessage, status: status, why: .otherFolder)
    }

    /// Build 84: the PC has refused a request that belonged to an earlier run, and it is the same PC with the same shared folder. The
    /// copy may still end with the words of the broken connection that came first.
    func foundRestart(since time: TimeInterval) -> Bool { sessionLock.withLock { restartFoundAt.map { $0 >= time } ?? false } }

    /// Build 84: the PC has refused this mark. Is it the same PC with the same shared folder, in a new run of NewExplorer Companion?
    func wasStartedAgain(since mark: String) async -> Bool { await refreshRootStamp(after: mark) != nil }

    /// Build 84: a copy broke off without an answer. True only when the PC has answered since, in a new run of NewExplorer Companion
    /// and with the same shared folder. It may just be starting, so it is asked again for a few seconds.
    func wasStartedAgain(within limit: TimeInterval = 5) async -> Bool {
        guard capabilities.isCompanion, let stamp = activeRootStamp, !stamp.isEmpty else { return false }
        let end = ProcessInfo.processInfo.systemUptime + limit
        repeat {
            let ask = makeRequest(url: companionAPIURL("caps"), method: "GET", timeout: 2, rootStamp: stamp)
            if let (_, answer) = try? await sendDataOnce(ask) {
                // Any other answer comes from the same run.
                return Self.refusal(of: answer) == "root-changed" ? await wasStartedAgain(since: stamp) : false
            }
            guard (try? await Task.sleep(nanoseconds: 500_000_000)) != nil else { return false }
        } while ProcessInfo.processInfo.systemUptime < end
        return false
    }

    private func checkHTTPForCopy(_ response: HTTPURLResponse, data: Data? = nil,
                                  allowed: ClosedRange<Int> = 200...299,
                                  copyStamp: String?, restarted: String = restartStoppedCopyMessage) async throws {
        guard !allowed.contains(response.statusCode) else { return }
        if Self.refusal(of: response) == "root-changed" {
            throw await rootChangedError(after: copyStamp, restarted: restarted, status: response.statusCode)
        }
        throw Self.httpError(for: response, data: data)
    }

    static func httpError(for response: HTTPURLResponse, data: Data? = nil) -> Error {
        let body = data.flatMap { String(data: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch refusal(of: response) {
        case "destination-changed": return ReplaceRefused(name: nil)
        case "root-changed": return ExplorerError(sharedFolderChangedMessage, status: response.statusCode, why: .otherFolder)
        case "source-changed": return ExplorerError(body.isEmpty ? "The source changed during the copy." : body, status: response.statusCode, why: .sourceChanged)
        // Build 84: not a name that is taken, so a copy doesn't ask its question again.
        case "place-gone": return ExplorerError(PCWords.gone, status: response.statusCode, why: .notFound)
        case "in-use": return ExplorerError(body.isEmpty ? "A program on the PC has it open." : body, status: response.statusCode, why: .inUse)
        default: break
        }
        let status = response.statusCode
        switch status {
        case 300...399 where !PlainHTTP.mayGo(to: response.value(forHTTPHeaderField: "Location").flatMap { URL(string: $0, relativeTo: response.url) }):
            return ExplorerError(PlainHTTP.refusedRedirect, status: status, why: .refused)
        case 401:
            // B76-03: the PC no longer takes this iPhone's grant (revoked, disconnected or replaced there):
            // ask it how the pairing stands, so Trust this PC shows it.
            if response.value(forHTTPHeaderField: shareHeader)?.lowercased() == "check" {
                Task { @MainActor in await USBBridgeService.shared.syncTrust() }
                return ExplorerError(shareCheckMessage, status: status, why: .notTrusted)
            }
            return ExplorerError("Authentication failed (401). Check your token or username and password.", status: status, why: .wrongPassword)
        case 403:
            if response.value(forHTTPHeaderField: shareHeader)?.lowercased() == "pair" {
                // A PC paired before it gave grants: fetch this iPhone's grant if it has one now.
                Task { @MainActor in await USBBridgeService.shared.syncTrust() }
                return ExplorerError(sharePairMessage, status: status, why: .notTrusted)
            }
            return ExplorerError(body.isEmpty ? "Access denied by server (403)." : body, status: status, why: .refused)
        case 404:
            return ExplorerError("Item not found on server (404).", status: status, why: .notFound)
        case 409:
            return NameTakenOnServer(message: body.isEmpty ? "Conflict on server (409). That name may already exist." : body)
        case 412:
            return NameTakenOnServer()
        case 507:
            return ExplorerError(body.isEmpty ? "Not enough space on the destination drive." : body, status: status)
        default:
            return ExplorerError(body.isEmpty ? "WebDAV server returned HTTP \(status)." : "HTTP \(status): \(body)", status: status)
        }
    }

    private static func checkHTTP(_ response: HTTPURLResponse, data: Data? = nil, allowed: ClosedRange<Int> = 200...299) throws {
        guard allowed.contains(response.statusCode) else {
            throw httpError(for: response, data: data)
        }
    }

    // MARK: Connect & Capability Detection

    static func connect(url rawURL: String, link: CompanionLink, auth: WebDAVAuth,
                        pinnedCertSHA256: String? = nil,
                        displayName: String? = nil, pass: AwayPass? = nil, place: String? = nil) async throws -> WebDAVSession {
        let (canonicalURL, canonicalString) = try canonicalBaseURL(rawURL)
        // Build 86: every session begins here, so nothing goes unencrypted into the internet, whatever Info.plist allows.
        guard PlainHTTP.mayGo(to: canonicalURL) else { throw ExplorerError(PlainHTTP.refused, why: .refused) }
        #if DEBUG
        try DebugScreens.certificate(for: canonicalString)
        #endif
        // Build 86: nothing goes from outside without the key, and with it only to the door that it belongs to.
        guard (link == .away) == (pass != nil), pass == nil || canonicalURL.scheme == "https" else {
            throw ExplorerError(AwayWords.isOff, why: .notTrusted)
        }
        let delegate = WebDAVSessionDelegate(pinnedCertSHA256: pinnedCertSHA256, pass: pass)
        let cfg = URLSessionConfiguration.ephemeral
        if pass != nil { cfg.tlsMinimumSupportedProtocolVersion = .TLSv13 }
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 86400
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        let urlSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        var caps = WebDAVCapabilities()
        let probeURL = canonicalURL.absoluteString.hasSuffix("/") ? canonicalURL : canonicalURL.appendingPathComponent("")
        var optReq = firstRequest(to: probeURL, auth: auth)
        // Build 87: one folder of the PC. Without a name it is the first one.
        if let place { optReq.setValue(place, forHTTPHeaderField: placeHeader) }

        let optResp: HTTPURLResponse
        var upgradeToHTTPS = false
        do {
            let (data, resp) = try await urlSession.data(for: optReq)
            guard let http = resp as? HTTPURLResponse else {
                urlSession.invalidateAndCancel()
                throw ExplorerError("The server did not return a valid HTTP response.", why: .cantConnect)
            }
            // NewExplorer Companion 1.0.49 and later answers Wi-Fi requests only over HTTPS.
            upgradeToHTTPS = Self.companionWantsHTTPS(http, url: canonicalURL)
            if !upgradeToHTTPS, wouldShowItsToken(auth, to: canonicalURL) {
                throw ExplorerError("No NewExplorer Companion with HTTPS answered at this address, so the token wasn't sent. Check the address, or update the Companion on the PC.", why: .cantConnect)
            }
            // Some third-party WebDAV servers answer 405 to OPTIONS; verify via PROPFIND Depth: 0 if needed.
            if http.statusCode == 401 || http.statusCode == 403 {
                urlSession.invalidateAndCancel()
                try checkHTTP(http, data: data)
            }
            optResp = http
        } catch {
            urlSession.invalidateAndCancel()
            if let challenge = delegate.consumeCertificateChallenge() { throw challenge }
            throw error
        }
        if upgradeToHTTPS, var secure = URLComponents(url: canonicalURL, resolvingAgainstBaseURL: false) {
            urlSession.invalidateAndCancel()
            secure.scheme = "https"
            guard let secureURL = secure.url else { throw ExplorerError("Enter a valid WebDAV URL.") }
            return try await connect(url: secureURL.absoluteString, link: link, auth: auth,
                                     pinnedCertSHA256: pinnedCertSHA256, displayName: displayName, pass: pass, place: place)
        }

        let acceptRanges = (optResp.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
        caps.supportsRanges = acceptRanges.contains("bytes")

        let companionFlag = optResp.value(forHTTPHeaderField: "X-NewExplorer-Companion")
        if companionFlag == "1" {
            caps.isCompanion = true
            caps.rootStamp = optResp.value(forHTTPHeaderField: "X-NX-Root")
            caps.companionVersion = optResp.value(forHTTPHeaderField: "X-NewExplorer-Version")
            caps.companionBuild = optResp.value(forHTTPHeaderField: "X-NewExplorer-Build")
            let set = companionFeatures(optResp.value(forHTTPHeaderField: "X-NewExplorer-Capabilities"))
            caps.supportsFastList = set.contains("fast-list")
            caps.supportsRangeDownload = set.contains("range-download")
            caps.supportsChunkedUpload = set.contains("chunked-upload")
            caps.supportsSearch = set.contains("search")
            caps.supportsMeasure = set.contains("measure")
            caps.supportsSHA256 = set.contains("sha256")
            caps.supportsThumbnails = set.contains("thumbnail")
            caps.supportsSelfUpdate = set.contains("self-update")
            caps.supportsDestRevision = set.contains("dest-revision")
            caps.supportsDiagnostics = set.contains("diagnostics")
            caps.supportsPairing = set.contains("pairing-v2")
            caps.supportsResumableSwitch = set.contains("resumable-switch")
            caps.supportsUploadV2 = set.contains("upload-v2")
            caps.supportsPreview = set.contains("preview")
            caps.supportsReport = set.contains("report-v1")
            caps.knowsReportsAgain = set.contains("report-known-again")
            caps.supportsServerCopy = set.contains("copy-v1")
            caps.supportsInlineSHA256 = set.contains("download-sha256")
            caps.supportsDevice = set.contains("device-v1")
            caps.supportsText = set.contains("clipboard-v1")
            caps.peerID = CompanionPeer.normalized(optResp.value(forHTTPHeaderField: "X-NX-Peer-Id"))
            caps.rootID = CompanionPeer.normalized(optResp.value(forHTTPHeaderField: "X-NX-Root-Id"))
            caps.maxStreams = 4

            // Query /_nx/v1/caps for exact stream count, chunk size, hostname, and root name.
            var comps = URLComponents(url: canonicalURL, resolvingAgainstBaseURL: false)!
            comps.path = "/_nx/v1/caps"
            if let capsURL = comps.url {
                var capsReq = URLRequest(url: capsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
                capsReq.httpMethod = "GET"
                if let hdr = auth.authorizationHeader {
                    capsReq.setValue(hdr, forHTTPHeaderField: "Authorization")
                }
                if let place { capsReq.setValue(place, forHTTPHeaderField: placeHeader) }
                if let (data, resp) = try? await urlSession.data(for: capsReq),
                   let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   let parsed = try? JSONDecoder().decode(CompanionCapsJSON.self, from: data) {
                    if let v = parsed.version { caps.companionVersion = v }
                    if let h = parsed.hostname, !h.isEmpty { caps.serverHostname = h }
                    if let r = parsed.root_name, !r.isEmpty { caps.rootName = r }
                    if let ms = parsed.max_streams { caps.maxStreams = max(1, min(ms, 8)) }
                    if let cs = parsed.chunk_size { caps.chunkSize = max(256 * 1024, min(cs, 16 * 1024 * 1024)) }
                    if let features = parsed.features.map({ Set($0.map { $0.lowercased() }) }) {
                        caps.supportsThumbnails = caps.supportsThumbnails || features.contains("thumbnail")
                        caps.supportsSelfUpdate = caps.supportsSelfUpdate || features.contains("self-update")
                        caps.supportsResumableSwitch = caps.supportsResumableSwitch || features.contains("resumable-switch")
                        caps.supportsUploadV2 = caps.supportsUploadV2 || features.contains("upload-v2")
                        caps.supportsPreview = caps.supportsPreview || features.contains("preview")
                        caps.supportsReport = caps.supportsReport || features.contains("report-v1")
                        caps.knowsReportsAgain = caps.knowsReportsAgain || features.contains("report-known-again")
                        caps.supportsServerCopy = caps.supportsServerCopy || features.contains("copy-v1")
                        caps.supportsInlineSHA256 = caps.supportsInlineSHA256 || features.contains("download-sha256")
                        caps.supportsDevice = caps.supportsDevice || features.contains("device-v1")
                        caps.supportsText = caps.supportsText || features.contains("clipboard-v1")
                    }
                    caps.placeID = parsed.place.flatMap { $0.isEmpty ? nil : $0 }
                    caps.places = parsed.allPlaces
                    caps.rules = PCRules(level: parsed.level, home: parsed.home)
                    // OPTIONS and /caps must agree; when they don't, neither is trusted.
                    if let id = parsed.peer_id.flatMap(CompanionPeer.normalized) {
                        if caps.peerID == nil { caps.peerID = id } else if caps.peerID != id { caps.peerID = nil }
                    }
                    if let id = parsed.root_id.flatMap(CompanionPeer.normalized) {
                        if caps.rootID == nil { caps.rootID = id } else if caps.rootID != id { caps.rootID = nil }
                    }
                }
            }
        } else {
            // Confirm standard WebDAV directory access (PROPFIND Depth: 0) and credentials before returning.
            var propReq = URLRequest(url: probeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            propReq.httpMethod = "PROPFIND"
            propReq.setValue("0", forHTTPHeaderField: "Depth")
            if let hdr = auth.authorizationHeader {
                propReq.setValue(hdr, forHTTPHeaderField: "Authorization")
            }
            do {
                let (data, resp) = try await urlSession.data(for: propReq)
                guard let http = resp as? HTTPURLResponse else {
                    urlSession.invalidateAndCancel()
                    throw ExplorerError("Unexpected response from WebDAV server.")
                }
                if !(200...299).contains(http.statusCode) {
                    urlSession.invalidateAndCancel()
                    try checkHTTP(http, data: data)
                }
            } catch {
                urlSession.invalidateAndCancel()
                if let challenge = delegate.consumeCertificateChallenge() { throw challenge }
                throw error
            }
        }

        // Build 86: the door has shown its certificate. Behind it the PC says which one it is, and only the one of this pairing counts.
        if pass != nil, !caps.isCompanion || !CompanionPeer.same(caps.peerID, pinned: pinnedCertSHA256) {
            urlSession.invalidateAndCancel()
            throw ExplorerError(CompanionTransportRouter.refusedMessage, why: .otherKey)
        }

        // Build 87: another folder than the one that was asked for, also one of an older Companion, never takes its place.
        if let place, caps.isCompanion {
            if let why = PCPlace.whyNot(place, opened: caps.placeID, places: caps.places) {
                urlSession.invalidateAndCancel()
                tell(caps.places, of: caps.peerID)
                let isGone = why == PCWords.gone
                throw ExplorerError(why, status: isGone ? 404 : 403, why: isGone ? .notFound : .refused)
            }
            // Every later request names it too, also when the PC is a newer one by then.
            caps.placeID = place
        }
        tell(caps.places, of: caps.peerID)

        let ownTitle: String = {
            if let d = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty { return d }
            if let host = caps.serverHostname, let root = caps.rootName { return "\(host)/\(root)" }
            if let host = canonicalURL.host {
                let path = canonicalURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return path.isEmpty ? host : "\(host)/\(path)"
            }
            return canonicalString
        }()
        // Build 87: with several folders of a PC its name alone doesn't say which one this is.
        let placeName = PCPlace.toChoose(caps.places).first { $0.id == caps.placeID }?.name

        return WebDAVSession(
            baseURL: canonicalURL,
            baseURLString: canonicalString,
            link: link,
            auth: auth,
            pinnedCertSHA256: pinnedCertSHA256,
            displayName: placeName.map { ownTitle + "/" + $0 } ?? ownTitle,
            capabilities: caps,
            urlSession: urlSession,
            delegate: delegate,
            pass: pass
        )
    }

    func disconnect() {
        let routes: [WebDAVSession] = sessionLock.withLock {
            guard !isDisconnected else { return [] }
            isDisconnected = true
            urlSession.invalidateAndCancel()
            rootRefresh?.task.cancel()
            rootRefresh = nil
            let all = retired + (detour.map { [$0] } ?? [])
            detour = nil
            retired = []
            return all
        }
        // Outside the lock: each detour has a lock of its own.
        for route in routes { route.disconnect() }
    }

    // MARK: Directory Listing & Metadata

    // Startup owns its one retry so it can validate the grant before repeating the read.
    @TaskLocal static var restoringPane = false
    /// `meter`: a copy reads this folder. Build 86: then it waits, asks and is cancelled here as it is while it reads a file.
    func entries(_ path: String, mode: WebDAVTransportMode? = nil, meter: TransferMeter? = nil) async throws -> [Entry] {
        if !Self.restoringPane { try await leaveDeadCable(meter: meter) }
        // As often as a file goes on after a broken connection (`downloadFile`).
        var left = meter == nil ? 1 : 2
        while true {
            do {
                return try await entriesOnce(path, mode: mode, meter: meter)
            } catch let error where Self.mayResume(error) {
                // Build 75 (NX075-05): a listing is safe to ask for again, once, on the route that answers now.
                guard left > 0, !Self.restoringPane, meter?.isCancelled != true, try await settleRoute(meter: meter, newRun: true) else { throw error }
                left -= 1
            }
        }
    }

    private func entriesOnce(_ path: String, mode: WebDAVTransportMode?, meter: TransferMeter?) async throws -> [Entry] {
        let effective = mode ?? WebDAVSettings.currentMode()
        let norm = Self.normalizePath(path)
        if effective == .auto && capabilities.supportsFastList {
            let url = companionAPIURL("list", queryItems: [URLQueryItem(name: "path", value: companionPath(norm))])
            let req = makeRequest(url: url, method: "GET")
            let (data, http) = try await sendData(req, meter: meter)
            try Self.checkHTTP(http, data: data)
            let decoded = try JSONDecoder().decode(CompanionListJSON.self, from: data)
            heard(PCRules(level: decoded.level, home: decoded.home))
            return decoded.entries.compactMap { row in
                guard (try? safeName(row.name)) != nil, !HiddenNames.isLeftOut(row.name) else { return nil }
                return Entry(
                    id: row.name,
                    name: row.name,
                    isFolder: row.is_dir,
                    bytes: row.is_dir ? nil : row.size,
                    date: row.mtime.map { Date(timeIntervalSince1970: $0) }
                )
            }
        }

        let url = itemURL(forPath: norm, trailingSlash: true)
        var req = makeRequest(url: url, method: "PROPFIND")
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:displayname/>
            <D:getcontentlength/>
            <D:getlastmodified/>
            <D:getetag/>
            <D:resourcetype/>
          </D:prop>
        </D:propfind>
        """.utf8)
        let (data, http) = try await sendData(req, meter: meter)
        try Self.checkHTTP(http, data: data, allowed: 200...299)
        return try WebDAVXMLParser.parse(data: data, requestedPath: norm, basePath: basePath)
    }

    /// One item by its path, including a hidden `.NX-` name that listings leave out. Nil when the server
    /// answers 404. Build 74 review: used by recovery to find a recorded backup or stage.
    func item(atPath path: String) async throws -> Entry? {
        let norm = Self.normalizePath(path)
        // Build 75 review (MED-05): where listings come from the Companion's fast list (dates to the
        // millisecond), the item comes from its stat too, so recovery compares like with like and can
        // prove a backup is the original.
        if capabilities.isCompanion, capabilities.supportsFastList, WebDAVSettings.currentMode() == .auto {
            let url = companionAPIURL("stat", queryItems: [URLQueryItem(name: "path", value: companionPath(norm))])
            let (data, http) = try await sendData(makeRequest(url: url, method: "GET"))
            if http.statusCode == 404 { return nil }
            try Self.checkHTTP(http, data: data)
            return try Self.entry(fromStat: data, name: (norm as NSString).lastPathComponent)
        }
        var req = makeRequest(url: itemURL(forPath: norm), method: "PROPFIND")
        req.setValue("0", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:getcontentlength/>
            <D:getlastmodified/>
            <D:getetag/>
            <D:resourcetype/>
          </D:prop>
        </D:propfind>
        """.utf8)
        let (data, http) = try await sendData(req)
        if http.statusCode == 404 { return nil }
        try Self.checkHTTP(http, data: data, allowed: 200...299)
        return try WebDAVXMLParser.parseItem(data: data, name: (norm as NSString).lastPathComponent)
    }

    /// One item from the Companion's `/_nx/v1/stat` answer, with the same fields a fast-list row gives.
    static func entry(fromStat data: Data, name: String) throws -> Entry {
        let row = try JSONDecoder().decode(CompanionStatJSON.self, from: data)
        return Entry(id: name, name: name, isFolder: row.is_dir,
                     bytes: row.is_dir ? nil : row.size,
                     date: row.mtime.map { Date(timeIntervalSince1970: $0) })
    }

    func fileSize(atPath path: String) async throws -> Int64? {
        let url = itemURL(forPath: path)
        let req = makeRequest(url: url, method: "HEAD")
        let (data, http) = try await sendData(req)
        try Self.checkHTTP(http, data: data)
        if let raw = http.value(forHTTPHeaderField: "Content-Length"), let len = Int64(raw) {
            return len
        }
        return http.expectedContentLength >= 0 ? http.expectedContentLength : nil
    }

    func remoteSHA256(atPath path: String) async throws -> String? {
        guard capabilities.supportsSHA256 else { return nil }
        let url = companionAPIURL("stat", queryItems: [
            URLQueryItem(name: "path", value: companionPath(path)),
            URLQueryItem(name: "sha256", value: "1"),
        ])
        let req = makeRequest(url: url, method: "GET", timeout: 600)
        let (data, http) = try await sendData(req)
        try Self.checkHTTP(http, data: data)
        let decoded = try JSONDecoder().decode(CompanionStatJSON.self, from: data)
        return decoded.sha256
    }

    /// The thumbnail the PC shows for a file (NewExplorer Companion on Windows), as a small JPEG.
    /// nil when the PC has none for it.
    func thumbnail(atPath path: String, pixels: Int) async throws -> Data? {
        guard WebDAVSettings.currentMode() == .auto, capabilities.supportsThumbnails else { return nil }
        let url = companionAPIURL("thumb", queryItems: [
            URLQueryItem(name: "path", value: companionPath(Self.normalizePath(path))),
            URLQueryItem(name: "px", value: String(max(16, min(pixels, 512)))),
        ])
        let (data, http) = try await sendData(makeRequest(url: url, method: "GET", timeout: 20))
        if http.statusCode == 404 { return nil }
        try Self.checkHTTP(http, data: data)
        return data.isEmpty ? nil : data
    }

    /// Build 75 (NX075-07): a screen-size JPEG of a picture, made on the PC (`/_nx/v1/preview`), at most
    /// `maxPixels` on its longer side (the PC caps it at 2048). nil when this PC has no previews, or none
    /// for this file, so the viewer reads the file itself instead. Cancelling the task cancels the request.
    func preview(atPath path: String, maxPixels: Int) async throws -> Data? {
        guard WebDAVSettings.currentMode() == .auto, capabilities.supportsPreview else { return nil }
        let url = companionAPIURL("preview", queryItems: [
            URLQueryItem(name: "path", value: companionPath(Self.normalizePath(path))),
            URLQueryItem(name: "max", value: String(max(256, min(maxPixels, 2048)))),
        ])
        let (data, http) = try await sendData(makeRequest(url: url, method: "GET", timeout: 30))
        if http.statusCode == 404 || http.statusCode == 501 { return nil }
        try Self.checkHTTP(http, data: data)
        return data.isEmpty ? nil : data
    }

    /// Build 76 (NX076-09): asks the PC to trust this iPhone, for one pairing (`pairingID`, `key`). The PC
    /// keeps the request as pending and shows the same 6-digit code as this iPhone; nothing is trusted
    /// until someone approves it in the Companion window. Asking again with the same pairing is safe.
    func offerPairing(pairingID: String, key: String, identity: PhoneWiFiLinkIdentity) async throws -> PairingAnswer {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let enc: (String) -> String = { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        var req = makeRequest(url: companionAPIURL("phone-key"), method: "POST", timeout: 10)
        req.setValue(enc(identity.id), forHTTPHeaderField: "X-NX-Phone-Id")
        req.setValue(enc(identity.name), forHTTPHeaderField: "X-NX-Phone-Name")
        req.setValue(enc(identity.version), forHTTPHeaderField: "X-NX-Phone-Version")
        req.setValue("ios", forHTTPHeaderField: "X-NX-Phone-System")
        req.setValue(pairingID, forHTTPHeaderField: "X-NX-Pairing-Id")
        req.setValue(key, forHTTPHeaderField: "X-NX-Phone-Key")
        let (data, http) = try await sendData(req)
        return try Self.pairingAnswer(http, data: data)
    }

    /// Build 76 (NX076-09): how this pairing stands on the PC. The key proves it is this iPhone's.
    func pairingStatus(pairingID: String, key: String) async throws -> PairingAnswer {
        var req = makeRequest(url: companionAPIURL("pairing"), method: "GET", timeout: 10)
        req.setValue(pairingID, forHTTPHeaderField: "X-NX-Pairing-Id")
        req.setValue(key, forHTTPHeaderField: "X-NX-Phone-Key")
        let (data, http) = try await sendData(req)
        return try Self.pairingAnswer(http, data: data)
    }

    /// Build 76 (NX076-09): tells the PC that this iPhone revoked the pairing. The PC ends it and the key.
    func revokePairing(pairingID: String, key: String) async throws -> PairingAnswer {
        var req = makeRequest(url: companionAPIURL("pairing/revoke"), method: "POST", timeout: 10)
        req.setValue(pairingID, forHTTPHeaderField: "X-NX-Pairing-Id")
        req.setValue(key, forHTTPHeaderField: "X-NX-Phone-Key")
        let (data, http) = try await sendData(req)
        return try Self.pairingAnswer(http, data: data)
    }

    /// The PC's answer about a pairing: 200 pending or approved, 403 revoked or declined, 404 unknown here,
    /// 409 a Companion that wants an update. Anything else is an error, and nothing changes.
    static func pairingAnswer(_ http: HTTPURLResponse, data: Data) throws -> PairingAnswer {
        struct Reply: Decodable {
            var state: String?; var code: String?; var paused: Bool?
            // B76-03: this iPhone's own grant to the share, given while approved.
            var share_grant: String?
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        switch http.statusCode {
        case 200:
            switch reply?.state {
            case "pending": return PairingAnswer(state: .pending, code: reply?.code)
            case "approved": return PairingAnswer(state: .approved, paused: reply?.paused ?? false,
                                                  grant: TrustedPCGrants.valid(reply?.share_grant))
            case "revoked": return PairingAnswer(state: .revoked)
            default: throw Self.httpError(for: http, data: data)
            }
        case 403: return PairingAnswer(state: .revoked)
        case 404: return PairingAnswer(state: .unknown)
        case 409: return PairingAnswer(state: .outdated)
        default: throw Self.httpError(for: http, data: data)
        }
    }

    /// Sends a newer NewExplorer Companion to the PC over the USB cable. The PC checks the file (SHA-256,
    /// Windows program, version, never older) before it replaces itself and restarts.
    /// Returns true when the PC said it restarts by itself.
    func installCompanionUpdate(_ exe: Data, version: String, build: String? = nil) async throws -> Bool {
        let digest = SHA256.hash(data: exe).map { String(format: "%02x", $0) }.joined()
        // Build 57: a PC Companion in Program Files waits up to 2 minutes for Yes on its administrator prompt.
        var req = makeRequest(url: companionAPIURL("companion/update"), method: "POST", timeout: 180)
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(version, forHTTPHeaderField: "X-Companion-Version")
        if let name = CompanionBundle.checkedName(build, version: version) {
            req.setValue(name, forHTTPHeaderField: "X-Companion-Build")
        }
        req.setValue(digest, forHTTPHeaderField: "X-Content-SHA256")
        let (data, http) = try await sendUploadChunk(req, body: exe)
        guard http.statusCode == 202 else { throw Self.httpError(for: http, data: data) }
        let reply = try? JSONDecoder().decode(CompanionUpdateReplyJSON.self, from: data)
        return reply?.restarting ?? true
    }

    /// Build 74: the PC's diagnostic records (JSONL) for the iPhone's diagnostics report.
    /// Only a Companion that advertises `diagnostics` is asked; older ones are left alone.
    func companionDiagnostics() async throws -> Data {
        guard capabilities.isCompanion, capabilities.supportsDiagnostics else {
            throw ExplorerError("This PC's Companion can't send diagnostics.")
        }
        let req = makeRequest(url: companionAPIURL("diagnostics"), method: "GET", timeout: 20)
        let (data, http) = try await sendData(req)
        guard http.statusCode == 200 else { throw Self.httpError(for: http, data: data) }
        return data
    }

    /// Build 86: one step on the way to this iPhone's key for the PC's door. Only at home; from outside the PC refuses it.
    func awayKey(_ step: AwayKeyStep) async throws -> AwayKeyAnswer {
        var req = makeRequest(url: companionAPIURL(step.path), method: step.method, timeout: 8, withMark: false)
        if let number = step.number { req.setValue(number, forHTTPHeaderField: "X-NX-Item") }
        if case let .ask(_, key) = step { req.setValue(key, forHTTPHeaderField: "X-NX-Away-Key") }
        let (data, http) = try await sendData(req, refreshRoot: false)
        guard http.statusCode == 200, let answer = AwayKeyAnswer(data) else { throw ExplorerError(AwayWords.tryAgain, status: http.statusCode, why: .refused) }
        return answer
    }

    /// Build 85: what the PC says of itself. Nil: an older Companion, or one that doesn't trust this iPhone (any more).
    func deviceDetails() async throws -> PCDetails? {
        guard capabilities.isCompanion, capabilities.supportsDevice else { return nil }
        let (data, http) = try await sendData(makeRequest(url: companionAPIURL("device"), method: "GET", timeout: 8, withMark: false), refreshRoot: false)
        if http.statusCode == 403 || http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else { throw Self.httpError(for: http, data: data) }
        return PCDetails(data)
    }

    /// Build 85: gives the PC a text. The same number again brings it only once. The answer is told in words by `PassedText.words`.
    func sendText(_ text: String, number: String) async throws -> (status: Int, error: String?) {
        guard capabilities.isCompanion, capabilities.supportsText else { return (404, nil) }
        var req = makeRequest(url: companionAPIURL("clipboard"), method: "POST", timeout: 15, withMark: false)
        req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue(number, forHTTPHeaderField: PassedText.header)
        req.httpBody = Data(text.utf8)
        let (data, http) = try await sendData(req, refreshRoot: false)
        let word = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        return (http.statusCode, word)
    }

    /// Build 80 (NX080-05): hands this iPhone's report body to the PC, which writes the report into its report folder.
    /// The PC's answer is told in words by `NXSendReport.outcome`. Build 86: `number` is the one of the tap, so that it is saved only once.
    func sendDiagnosticsReport(_ body: Data, number: String) async throws -> NXSendReport.Outcome {
        guard capabilities.isCompanion, capabilities.supportsReport else { return .olderCompanion }
        var req = makeRequest(url: companionAPIURL("diagnostics/report"), method: "POST", timeout: 30)
        req.setValue("application/x-ndjson", forHTTPHeaderField: "Content-Type")
        req.setValue(number, forHTTPHeaderField: PassedText.header)
        req.httpBody = body
        let (data, http) = try await sendData(req)
        return NXSendReport.outcome(status: http.statusCode, body: data)
    }

    func measure(atPath path: String) async throws -> Files.Measure {
        let norm = Self.normalizePath(path)
        if WebDAVSettings.currentMode() == .auto && capabilities.supportsMeasure {
            let url = companionAPIURL("measure", queryItems: [URLQueryItem(name: "path", value: companionPath(norm))])
            let req = makeRequest(url: url, method: "GET", timeout: 120)
            let (data, http) = try await sendData(req)
            try Self.checkHTTP(http, data: data)
            let decoded = try JSONDecoder().decode(CompanionMeasureJSON.self, from: data)
            return Files.Measure(files: decoded.files, folders: decoded.folders, bytes: decoded.bytes,
                                 complete: decoded.complete ?? true)
        }
        var result = Files.Measure()
        var pending = [norm]
        var visited = 0
        while let next = pending.popLast() {
            try Task.checkCancellation()
            visited += 1
            let children: [Entry]
            do {
                children = try await entries(next)
            } catch {
                if visited == 1 { throw error }
                result.complete = false
                continue
            }
            for item in children {
                if item.isFolder {
                    result.folders += 1
                    pending.append(child(next, item.name))
                } else {
                    result.files += 1
                    result.bytes += item.bytes ?? 0
                }
            }
        }
        return result
    }

    func search(query: String, below path: String, hidden: Bool, limit: Int = DeepSearch.limit) async throws -> [Found] {
        let norm = Self.normalizePath(path)
        if WebDAVSettings.currentMode() == .auto && capabilities.supportsSearch {
            let apiPath = companionPath(norm)
            let url = companionAPIURL("search", queryItems: [
                URLQueryItem(name: "path", value: apiPath),
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "hidden", value: hidden ? "1" : "0"),
                URLQueryItem(name: "limit", value: String(limit)),
            ])
            let req = makeRequest(url: url, method: "GET", timeout: 60)
            let (data, http) = try await sendData(req)
            try Self.checkHTTP(http, data: data)
            let decoded = try JSONDecoder().decode(CompanionSearchJSON.self, from: data)
            let baseParts = norm.split(separator: "/").map(String.init)
            let rootPrefixParts = basePath == "/" ? [] : basePath.split(separator: "/").map(String.init)
            return decoded.results.compactMap { hit in
                guard (try? safeName(hit.name)) != nil else { return nil }
                var rawParts = Self.normalizePath(hit.parent).split(separator: "/").map(String.init)
                if !rootPrefixParts.isEmpty && Array(rawParts.prefix(rootPrefixParts.count)) == rootPrefixParts {
                    rawParts = Array(rawParts.dropFirst(rootPrefixParts.count))
                }
                let hitParent = "/" + rawParts.joined(separator: "/")
                let relParts = rawParts.count >= baseParts.count ? Array(rawParts.dropFirst(baseParts.count)) : rawParts
                let entry = Entry(
                    id: (relParts + [hit.name]).joined(separator: "/"),
                    name: hit.name,
                    isFolder: hit.is_dir,
                    bytes: hit.is_dir ? nil : hit.size,
                    date: hit.mtime.map { Date(timeIntervalSince1970: $0) },
                    note: DeepSearch.note(relParts)
                )
                return Found(entry: entry, home: .webdav(self, hitParent))
            }
        }

        // Standard WebDAV BFS traversal fallback
        var results: [Found] = []
        var pending: [(String, [String])] = [(norm, [])]
        var visited = 0
        while visited < 1500, let (folder, names) = pending.popLast() {
            try Task.checkCancellation()
            visited += 1
            let children: [Entry]
            do {
                children = try await entries(folder)
            } catch {
                if visited == 1 { throw error }
                continue
            }
            for item in children {
                if !hidden && item.name.hasPrefix(".") { continue }
                let inner = child(folder, item.name)
                if item.name.localizedCaseInsensitiveContains(query) {
                    let entry = Entry(
                        id: (names + [item.name]).joined(separator: "/"),
                        name: item.name,
                        isFolder: item.isFolder,
                        bytes: item.bytes,
                        date: item.date,
                        note: DeepSearch.note(names)
                    )
                    results.append(Found(entry: entry, home: .webdav(self, folder)))
                    if results.count >= limit { return results }
                }
                if item.isFolder {
                    pending.insert((inner, names + [item.name]), at: 0)
                }
            }
        }
        return results
    }

    // MARK: Directory / File Mutations

    func createDirectory(atPath path: String) async throws {
        try await leaveDeadCable()
        let url = itemURL(forPath: path, trailingSlash: true)
        let req = makeRequest(url: url, method: "MKCOL")
        let (data, http) = try await sendData(req)
        try Self.checkHTTP(http, data: data)
    }

    /// Build 83 (part 3, small fix 3.4): poll cadence for PC-side copy jobs.
    /// 150 ms for the first 5 s, 1 s from 5 s to 60 s, then 2 s from 60 s onward.
    static func serverCopyPollIntervalNs(elapsed: TimeInterval) -> UInt64 {
        if elapsed < 5 { return 150_000_000 }
        if elapsed < 60 { return 1_000_000_000 }
        return 2_000_000_000
    }

    /// The PC remembers a finished copy for 10 minutes. A copy it doesn't know can have ended and been forgotten when it answered
    /// for it before, or when its start is long ago: the answer was lost and the app slept (build 83, third review).
    static func pcCanHaveForgotten(answered: Bool, after: Duration) -> Bool { answered || after >= .seconds(300) }

    /// Build 83 (section 2): copies a file between two folders in the same Companion share directly on the PC.
    /// Does not update piece sizes, piece timeouts, or cable speed history.
    func serverCopyFile(from sourcePath: String, to destinationPath: String,
                        replacing: Bool, expectedRevision: String?,
                        knownSize: Int64? = nil, meter: TransferMeter? = nil) async throws {
        beginActiveUse()
        defer { endActiveUse() }
        guard capabilities.isCompanion, capabilities.supportsServerCopy else {
            throw ServerCopyUnavailable()
        }
        let jobID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let apiFrom = companionPath(sourcePath)
        let apiTo = companionPath(destinationPath)
        var payload: [String: Any] = [
            "id": jobID,
            "from": apiFrom,
            "to": apiTo,
            "overwrite": replacing,
        ]
        if let expectedRevision { payload["revision"] = expectedRevision }
        let bodyData = try JSONSerialization.data(withJSONObject: payload)
        try await leaveDeadCable(meter: meter)
        var copyStamp = activeRootStamp
        var reportedBytes: Int64 = 0
        var answered = false
        let began = ContinuousClock.now
        defer {
            meter?.setVerifying(false)
            meter?.setReconnecting(false)
        }

        func buildStartRequest() -> URLRequest {
            var req = makeRequest(url: companionAPIURL("copy"), method: "POST", timeout: 30, rootStamp: copyStamp)
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData
            return req
        }

        func cancelRemote() async -> CompanionCopyStatusJSON? {
            // `known`: the PC can have had this copy. If it has forgotten it by now, it must not call it cancelled.
            let known = Self.pcCanHaveForgotten(answered: answered, after: began.duration(to: .now))
                ? [URLQueryItem(name: "known", value: "1")] : []
            let delReq = makeRequest(url: companionAPIURL("copy/\(jobID)", queryItems: known), method: "DELETE", timeout: 3, rootStamp: copyStamp)
            // On a detached task so a cancelled transfer task still waits up to 3 s for the PC's final answer.
            let user = AwayLock.user
            return await Task.detached { [self] () -> CompanionCopyStatusJSON? in
                await withTaskGroup(of: CompanionCopyStatusJSON?.self) { group in
                    group.addTask {
                        guard let (data, http) = try? await AwayLock.$user.withValue(user, operation: { try await self.sendData(delReq, refreshRoot: false) }),
                              (200...299).contains(http.statusCode) else { return nil }
                        return try? JSONDecoder().decode(CompanionCopyStatusJSON.self, from: data)
                    }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        return nil
                    }
                    let first = await group.next() ?? nil
                    group.cancelAll()
                    return first
                }
            }.value
        }

        /// After Cancel. Returns when the PC had finished the copy, so it counts as copied. No answer within
        /// 3 seconds: nobody knows whether the PC replaced the file.
        func endCancelled() async throws {
            guard let reply = await cancelRemote() else { throw TransferUncertain() }
            guard reply.state == "done" else { throw CancellationError() }
            finishDone(reply)
        }

        func finishDone(_ snap: CompanionCopyStatusJSON) {
            let finalTotal = max(snap.total, max(snap.bytes, knownSize ?? 0))
            let delta = max(0, finalTotal - reportedBytes)
            if delta > 0 {
                meter?.add(delta)
                reportedBytes += delta
            }
            meter?.setVerifying(false)
            NXRunFacts.shared.engine(.serverCopy, chunk: 0, workers: 1)
            NXRunFacts.shared.fileDone(checked: true)
        }

        func failureError(status: Int, refusal: String?, message: String?) async -> Error {
            let ref = refusal?.trimmingCharacters(in: .whitespaces).lowercased()
            switch ref {
            case "destination-changed":
                return Self.named(ReplaceRefused(name: nil), destinationPath)
            case "root-changed":
                return await rootChangedError(after: copyStamp, status: status)
            case "source-changed":
                return ExplorerError(message ?? "The source changed during the copy.", status: status, why: .sourceChanged)
            case "name-taken":
                return NameTakenOnServer(message: message ?? "That name already exists on the server.")
            default:
                break
            }
            switch status {
            case 409 where ref == nil, 412 where ref == nil:
                return NameTakenOnServer(message: message ?? "That name already exists on the server.")
            case 507:
                return ExplorerError(message ?? "Not enough space on the destination drive.", status: 507, why: .pcFull)
            case 403:
                return ExplorerError(message ?? "Access denied by server (403).", status: 403, why: .refused)
            default:
                return ExplorerError(message ?? "Copy failed on PC (HTTP \(status)).", status: status)
            }
        }

        func reconnectOrRetry(attempt: Int) async throws {
            let backoffsNs: [UInt64] = [250_000_000, 750_000_000, 1_500_000_000, 3_000_000_000]
            // Also when the connection itself answers: the PC may be stuck or dropping the copy start.
            guard attempt <= backoffsNs.count else { throw TransferUncertain() }
            do {
                if try await settleRoute(meter: meter, expectedStamp: copyStamp) {
                    return
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Build 84: the way to the PC is found again, in a new run of NewExplorer Companion. Then the app says that too.
                throw error.localizedDescription == Self.restartStoppedCopyMessage
                    ? TransferUncertain(text: Self.restartUncertainMessage) : TransferUncertain()
            }
            meter?.setReconnecting(true)
            defer { meter?.setReconnecting(false) }
            let delay = backoffsNs[attempt - 1]
            var slept: UInt64 = 0
            while slept < delay {
                if meter?.isCancelled == true || Task.isCancelled { throw CancellationError() }
                let step = min(UInt64(50_000_000), delay - slept)
                try await Task.sleep(nanoseconds: step)
                slept += step
            }
        }

        // 1. Start the copy (or re-send the same id after a lost reply).
        var currentSnap: CompanionCopyStatusJSON
        var startAttempts = 0
        // Build 84: the copy belongs to the access that has started it, and another way to the PC is another access.
        var startedOver: CompanionLink?
        while true {
            if meter?.isCancelled == true || Task.isCancelled {
                guard startedOver != nil else { throw CancellationError() }
                return try await endCancelled()
            }
            let isOverAnotherWay = startedOver.map { $0 != activeLink } ?? false
            startedOver = startedOver ?? activeLink
            meter?.sending()
            do {
                // It isn't started a second time over the new way. When the PC doesn't know it there, nobody can say what became of it.
                let request = isOverAnotherWay
                    ? makeRequest(url: companionAPIURL("copy/\(jobID)"), method: "GET", timeout: 15, rootStamp: copyStamp) : buildStartRequest()
                let (data, http) = try await sendData(request, refreshRoot: false, meter: meter)
                if isOverAnotherWay, !(200...299).contains(http.statusCode) { throw TransferUncertain() }
                if expectedRevision == nil,
                   startAttempts == 0,
                   Self.refusal(of: http) == "root-changed",
                   let stale = copyStamp,
                   let fresh = await refreshRootStamp(after: stale) {
                    copyStamp = fresh
                    startAttempts += 1
                    continue
                }
                if http.statusCode == 404 || http.statusCode == 405 {
                    let ref = http.value(forHTTPHeaderField: "X-NX-Refusal")?.trimmingCharacters(in: .whitespaces).lowercased()
                    if http.statusCode == 404 && ref == "source-not-found" {
                        throw ExplorerError("Item not found on server (404).", status: 404, why: .notFound)
                    }
                    throw ServerCopyUnavailable()
                }
                if !(200...299).contains(http.statusCode) {
                    if Self.refusal(of: http) == "root-changed" {
                        throw await rootChangedError(after: copyStamp, status: http.statusCode)
                    }
                    throw Self.named(Self.httpError(for: http, data: data), destinationPath)
                }
                currentSnap = try JSONDecoder().decode(CompanionCopyStatusJSON.self, from: data)
                answered = true
                break
            } catch {
                if error is ServerCopyUnavailable || error is ReplaceRefused || error is NameTakenOnServer || error is TransferUncertain {
                    throw error
                }
                if meter?.isCancelled == true || Task.isCancelled {
                    return try await endCancelled()
                }
                guard Self.mayResume(error) else { throw error }
                startAttempts += 1
                do {
                    try await reconnectOrRetry(attempt: startAttempts)
                } catch is CancellationError {
                    return try await endCancelled()
                }
            }
        }

        // 2. Poll progress until done, failed, or cancelled.
        let pollStarted = ProcessInfo.processInfo.systemUptime
        var pollErrors = 0
        while true {
            let delta = max(0, currentSnap.bytes - reportedBytes)
            if delta > 0 {
                meter?.add(delta)
                reportedBytes = currentSnap.bytes
            }
            meter?.setVerifying(currentSnap.state == "verifying")
            switch currentSnap.state {
            case "done":
                finishDone(currentSnap)
                return
            case "cancelled":
                if meter?.isCancelled == true || Task.isCancelled {
                    throw CancellationError()
                }
                throw ExplorerError(currentSnap.error ?? "The copy on the PC stopped before finishing.", status: currentSnap.status ?? 503)
            case "failed":
                throw await failureError(status: currentSnap.status ?? 500, refusal: currentSnap.refusal, message: currentSnap.error)
            default:
                break
            }

            // Poll slower on long copies (150 ms -> 1 s after 5 s -> 2 s after 60 s), sleeping in 50 ms steps so Cancel stays instant.
            let waitNs = Self.serverCopyPollIntervalNs(elapsed: ProcessInfo.processInfo.systemUptime - pollStarted)
            var sleptNs: UInt64 = 0
            while sleptNs < waitNs {
                if meter?.isCancelled == true || Task.isCancelled {
                    return try await endCancelled()
                }
                let step = min(UInt64(50_000_000), waitNs - sleptNs)
                try? await Task.sleep(nanoseconds: step)
                sleptNs += step
            }
            if meter?.isCancelled == true || Task.isCancelled {
                return try await endCancelled()
            }

            let pollReq = makeRequest(url: companionAPIURL("copy/\(jobID)"), method: "GET", timeout: 15, rootStamp: copyStamp)
            do {
                let (data, http) = try await sendData(pollReq, refreshRoot: false, meter: meter)
                if http.statusCode == 404 {
                    throw TransferUncertain()
                }
                if !(200...299).contains(http.statusCode) {
                    if Self.refusal(of: http) == "root-changed" {
                        throw await rootChangedError(after: copyStamp, status: http.statusCode)
                    }
                    throw Self.named(Self.httpError(for: http, data: data), destinationPath)
                }
                currentSnap = try JSONDecoder().decode(CompanionCopyStatusJSON.self, from: data)
                pollErrors = 0
            } catch {
                if error is ReplaceRefused || error is NameTakenOnServer || error is TransferUncertain {
                    throw error
                }
                if meter?.isCancelled == true || Task.isCancelled {
                    return try await endCancelled()
                }
                guard Self.mayResume(error) else { throw error }
                pollErrors += 1
                do {
                    try await reconnectOrRetry(attempt: pollErrors)
                } catch is CancellationError {
                    return try await endCancelled()
                }
            }
        }
    }

    func rename(at source: String, to destination: String, overwrite: Bool = false,
                refreshRoot: Bool = true, rootStamp: String? = nil) async throws {
        if refreshRoot && rootStamp == nil { try await leaveDeadCable() }
        let srcURL = itemURL(forPath: source)
        let dstURL = itemURL(forPath: destination)
        var req = makeRequest(url: srcURL, method: "MOVE", rootStamp: rootStamp)
        req.setValue(dstURL.absoluteString, forHTTPHeaderField: "Destination")
        req.setValue(overwrite ? "T" : "F", forHTTPHeaderField: "Overwrite")
        let (data, http) = try await sendData(req, refreshRoot: refreshRoot)
        if refreshRoot {
            try Self.checkHTTP(http, data: data)
        } else {
            try await checkHTTPForCopy(http, data: data, copyStamp: rootStamp ?? activeRootStamp)
        }
        guard Self.answer(http.statusCode, yes: [200, 201, 204]) == .done else { throw TransferUncertain() }
    }

    // MARK: Build 84: one name, one request

    /// A look at one name. 404 is the only way to say that nothing is there.
    func look(atPath path: String) async -> ServerSight {
        try? await leaveDeadCable()
        do {
            guard let entry = try await item(atPath: path) else { return .nothing }
            return .thing(entry.look ?? ServerLook(entry))
        } catch { return .noAnswer }
    }

    /// Only a clear yes is a yes. "Will be done later" (202), "done in part" (207), every other 2xx and every 5xx count like a lost
    /// answer, and a 4xx is a clear no.
    static func answer(_ status: Int, yes: Set<Int>) -> ServerAnswer {
        if yes.contains(status) { return .done }
        return (400...499).contains(status) ? .refused : .noAnswer(inPart: status == 207)
    }

    /// One request, sent once. `mark`: the run of the PC in which the work has begun. A PC that was restarted since refuses it, and
    /// it isn't sent again for the new run.
    private func once(_ request: URLRequest, yes: Set<Int>) async -> (reply: ServerReply, status: Int) {
        guard let (data, http) = try? await sendData(request, refreshRoot: false) else { return (ServerReply(.noAnswer(inPart: false)), 0) }
        let answer = Self.answer(http.statusCode, yes: yes)
        return (ServerReply(answer, answer == .refused ? Self.httpError(for: http, data: data).localizedDescription : nil), http.statusCode)
    }

    /// Without overwriting anything, and without a condition: servers don't treat one the same way, and the look after it shows
    /// what has moved.
    func moveOnce(from source: String, to destination: String, mark: String?) async -> ServerReply {
        try? await leaveDeadCable()
        var req = makeRequest(url: itemURL(forPath: source), method: "MOVE", rootStamp: mark)
        req.setValue(itemURL(forPath: destination).absoluteString, forHTTPHeaderField: "Destination")
        req.setValue("F", forHTTPHeaderField: "Overwrite")
        return await once(req, yes: [200, 201, 204]).reply
    }

    /// One file. `version`: only as long as it is this very version, on a server that checks it.
    func deleteOnce(atPath path: String, version: String?, mark: String?) async -> (reply: ServerReply, status: Int) {
        try? await leaveDeadCable()
        var req = makeRequest(url: itemURL(forPath: path), method: "DELETE", rootStamp: mark)
        if let version { req.setValue(version, forHTTPHeaderField: "If-Match") }
        return await once(req, yes: [200, 204])
    }

    /// Build 83 (second review): moves a file onto another one on the same PC. The PC compares the file there with the
    /// one the person was asked about and replaces it in the same step, so a newer one is never lost. `sourceRevision` does the
    /// same for the file that is moved (third review).
    ///
    /// Build 84: without `expectedRevision` the name has to be free. In both cases it is sent once, also when the PC was restarted.
    func moveOnPC(from source: String, to destination: String, expectedRevision: String?, sourceRevision: String? = nil) async throws {
        try await leaveDeadCable()
        let mark = activeRootStamp
        var req = makeRequest(url: itemURL(forPath: source), method: "MOVE", rootStamp: mark)
        req.setValue(itemURL(forPath: destination).absoluteString, forHTTPHeaderField: "Destination")
        req.setValue(expectedRevision == nil ? "F" : "T", forHTTPHeaderField: "Overwrite")
        if let expectedRevision { req.setValue(expectedRevision, forHTTPHeaderField: "X-NX-Dest-Revision") }
        if let sourceRevision { req.setValue(sourceRevision, forHTTPHeaderField: "X-NX-Revision") }
        let reply: (Data, HTTPURLResponse)
        // Without an answer nobody knows whether the PC has moved it.
        do { reply = try await sendData(req, refreshRoot: false) } catch { throw TransferUncertain() }
        do {
            try await checkHTTPForCopy(reply.1, data: reply.0, copyStamp: mark)
        } catch {
            throw Self.named(error, destination)
        }
    }

    func revision(at path: String, refreshRoot: Bool = true, rootStamp: String? = nil) async throws -> String? {
        if refreshRoot && rootStamp == nil { try await leaveDeadCable() }
        guard (rootStamp ?? activeRootStamp) != nil else { return nil }
        let (data, http) = try await sendData(makeRequest(url: itemURL(forPath: path), method: "HEAD", rootStamp: rootStamp),
                                              refreshRoot: refreshRoot)
        if refreshRoot {
            try Self.checkHTTP(http, data: data)
        } else {
            try await checkHTTPForCopy(http, data: data, copyStamp: rootStamp ?? activeRootStamp)
        }
        guard let result = http.value(forHTTPHeaderField: "X-NX-Revision"), !result.isEmpty else {
            throw ExplorerError("Could not verify the file on the PC.", why: .unverified)
        }
        return result
    }

    enum DestinationProbe: Equatable {
        case file(String)
        /// The server answered HEAD with 404: nothing is there now.
        case missing
    }

    /// The destination's revision before the Replace question, on a Companion that checks it.
    /// Throws when it can't be verified (no support, a folder, another status or a bad revision).
    func destinationRevision(at path: String) async throws -> DestinationProbe {
        guard capabilities.isCompanion, capabilities.supportsDestRevision else {
            throw ExplorerError("Could not verify the file on the PC.", why: .unverified)
        }
        try await leaveDeadCable()
        let (data, http) = try await sendData(makeRequest(url: itemURL(forPath: path), method: "HEAD"))
        if http.statusCode == 404 { return .missing }
        try Self.checkHTTP(http, data: data)
        guard let result = http.value(forHTTPHeaderField: "X-NX-Revision")?.trimmingCharacters(in: .whitespaces),
              Self.isRevision(result) else {
            throw ExplorerError("Could not verify the file on the PC.", why: .unverified)
        }
        return .file(result)
    }

    /// `mark`: the run of the Companion the person's list came from. With it the DELETE is never sent again for
    /// another run; without it only this app's own hidden parts are removed.
    func remove(atPath path: String, revision: String? = nil, mark: String? = nil) async throws {
        if revision == nil, let mark { return try await deleteByHand(atPath: path, mark: mark) }
        let allowRefresh = revision == nil
        if allowRefresh { try await leaveDeadCable() }
        let url = itemURL(forPath: path)
        var req = makeRequest(url: url, method: "DELETE", rootStamp: mark)
        if let revision { req.setValue(revision, forHTTPHeaderField: "X-NX-Revision") }
        let (data, http) = try await sendData(req, refreshRoot: allowRefresh)
        if allowRefresh {
            try Self.checkHTTP(http, data: data)
        } else {
            try await checkHTTPForCopy(http, data: data, copyStamp: mark ?? activeRootStamp)
        }
        guard Self.answer(http.statusCode, yes: [200, 204]) == .done else { throw NoClearAnswer(inPart: http.statusCode == 207) }
    }

    // MARK: Build 84: the person's own rename and deletion

    /// Without overwriting anything. `mark`: the run of the PC that the look at the folder came from.
    func moveByHand(from source: String, to destination: String, mark: String?) async throws {
        var req = makeRequest(url: itemURL(forPath: source), method: "MOVE", rootStamp: mark)
        req.setValue(itemURL(forPath: destination).absoluteString, forHTTPHeaderField: "Destination")
        req.setValue("F", forHTTPHeaderField: "Overwrite")
        try await byHand(req, yes: [200, 201, 204], mark: mark, restarted: ReplaceWords.renameRestarted)
    }

    /// `mark`: see `remove`.
    func deleteByHand(atPath path: String, mark: String?) async throws {
        try await byHand(makeRequest(url: itemURL(forPath: path), method: "DELETE", rootStamp: mark), yes: [200, 204], mark: mark,
                         restarted: Self.restartStoppedDeleteMessage)
    }

    /// Sent once. Throws the server's own no, or the error of a connection that broke, or `NoClearAnswer`. After the last two only a
    /// look at the folder says what has happened.
    private func byHand(_ request: URLRequest, yes: Set<Int>, mark: String?, restarted: String) async throws {
        let (data, http) = try await sendData(request, refreshRoot: false)
        switch Self.answer(http.statusCode, yes: yes) {
        case .done: return
        case .refused: try await checkHTTPForCopy(http, data: data, copyStamp: mark, restarted: restarted)
        case let .noAnswer(inPart):
            throw NoClearAnswer(inPart: inPart, words: (200...299).contains(http.statusCode) ? nil : Self.httpError(for: http, data: data).localizedDescription)
        }
    }

    // MARK: Build 75 NX075-06: byte ranges for the media player

    /// The file's size and version for the media player. A server that doesn't take byte ranges
    /// throws `notSupported`, and the viewer downloads the file as before.
    func mediaInfo(atPath path: String) async throws -> (size: Int64, revision: String) {
        let url = itemURL(forPath: path)
        let (data, http) = try await sendMediaRequest { self.makeRequest(url: url, method: "HEAD", timeout: 15) }
        try Self.checkHTTP(http, data: data)
        let ranges = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") == true
        guard capabilities.supportsRangeDownload || ranges,
              let raw = http.value(forHTTPHeaderField: "Content-Length"), let size = Int64(raw), size >= 0 else {
            throw RemoteMediaError.notSupported
        }
        return (size, Self.mediaRevision(http) ?? "size:\(size)")
    }

    /// One byte range for the media player. A piece from another version of the file is refused
    /// (`revisionChanged`), so two versions are never spliced together.
    func readRange(atPath path: String, offset: Int64, length: Int, revision: String) async throws -> RemoteChunk {
        guard offset >= 0, length > 0 else { throw RemoteMediaError.badRange }
        let url = itemURL(forPath: path)
        let last = offset + Int64(length) - 1
        let (data, http) = try await sendMediaRequest {
            var req = self.makeRequest(url: url, method: "GET", timeout: Self.pieceIdleTimeout)
            req.setValue("bytes=\(offset)-\(last)", forHTTPHeaderField: "Range")
            if Self.isRevision(revision) { req.setValue(revision, forHTTPHeaderField: "X-NX-Revision") }
            return req
        }
        switch http.statusCode {
        case 206:
            guard let range = Self.contentRange(http), range.start == offset,
                  range.end >= range.start, Int64(data.count) == range.end - range.start + 1 else {
                throw URLError(.networkConnectionLost)
            }
            if let now = Self.mediaRevision(http), now != revision { throw RemoteMediaError.revisionChanged }
            if revision.hasPrefix("size:"), revision != "size:\(range.total)" { throw RemoteMediaError.revisionChanged }
            return RemoteChunk(data: data, size: range.total, revision: revision)
        case 416:
            // Past the end: nothing to read. The size the server names is kept.
            let total = Self.contentRange(http)?.total ?? offset
            return RemoteChunk(data: Data(), size: total, revision: revision)
        case 409, 412:
            throw RemoteMediaError.revisionChanged
        case 200:
            // The server sent the whole file instead of the range asked for.
            throw RemoteMediaError.notSupported
        default:
            try Self.checkHTTP(http, data: data)
            throw RemoteMediaError.notSupported
        }
    }

    /// A media request over the route in use. On a Companion with both routes, a broken link waits for the
    /// cable or Wi-Fi to the same PC (NX075-05) and asks once more; anything else fails as it is.
    private func sendMediaRequest(_ build: () -> URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await leaveDeadCable()
        do {
            return try await sendData(build())
        } catch {
            guard router != nil, !Task.isCancelled, Self.mayResume(error) else { throw error }
            guard try await settleRoute(meter: nil, newRun: true) else { throw error }
            return try await sendData(build())
        }
    }

    /// The file's version as the server names it: the Companion's revision, else the ETag or the modified time.
    static func mediaRevision(_ http: HTTPURLResponse) -> String? {
        for key in ["X-NX-Revision", "ETag", "Last-Modified"] {
            if let value = http.value(forHTTPHeaderField: key)?.trimmingCharacters(in: .whitespaces), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    /// `Content-Range: bytes 0-99/1000` or `bytes */1000` (start and end are -1 for the second).
    static func contentRange(_ http: HTTPURLResponse) -> (start: Int64, end: Int64, total: Int64)? {
        guard let raw = http.value(forHTTPHeaderField: "Content-Range")?.trimmingCharacters(in: .whitespaces),
              raw.lowercased().hasPrefix("bytes ") else { return nil }
        let body = raw.dropFirst(6)
        let parts = body.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let total = Int64(parts[1]), total >= 0 else { return nil }
        if parts[0] == "*" { return (-1, -1, total) }
        let bounds = parts[0].split(separator: "-", maxSplits: 1)
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]) else { return nil }
        return (start, end, total)
    }

    // MARK: Streaming & Parallel Fast Downloads

    /// `version`: the version of the file a move removes afterwards (build 83, third review). Another file that lies there
    /// meanwhile is never saved in its place.
    @discardableResult
    func downloadFile(atPath path: String, to localURL: URL,
                      knownSize: Int64? = nil,
                      meter: TransferMeter? = nil,
                      mode: WebDAVTransportMode? = nil,
                      verify: Bool = false,
                      version: String? = nil,
                      trace: (@Sendable (String) -> Void)? = nil) async throws -> Bool {
        beginActiveUse()
        defer { endActiveUse() }
        try meter?.check()
        let effective = mode ?? WebDAVSettings.currentMode()
        let totalSize: Int64?
        if let knownSize {
            totalSize = knownSize
        } else {
            totalSize = try? await fileSize(atPath: path)
        }

        let parallelThreshold: Int64 = 4 * 1024 * 1024
        let verified: Bool
        if effective == .auto,
           capabilities.supportsRangeDownload,
           capabilities.maxStreams > 1,
           let size = totalSize,
           size >= parallelThreshold {
            verified = try await downloadParallel(atPath: path, to: localURL, totalSize: size,
                                                  meter: meter, verify: verify, only: version, trace: trace)
        } else {
            NXRunFacts.shared.engine(.downloadSingle, chunk: 0, workers: 1)
            verified = try await downloadStreaming(atPath: path, to: localURL,
                                                   meter: meter, verify: verify, only: version, trace: trace)
        }
        // Build 83 (section 3): copies from a Companion record whether SHA-256 verification succeeded.
        NXRunFacts.shared.fileDone(checked: verified)
        return verified
    }

    private struct SourceChangedDuringDownload: NXOwnError {
        var nxWord: String { "source_changed" }
        var nxWhy: NXWhy? { .sourceChanged }
    }

    /// Build 83 (section 3): computes the local file's SHA-256 in 1 MiB steps, checking Cancel on every step.
    static func localSHA256(of localURL: URL, meter: TransferMeter? = nil) async throws -> String {
        try await NXDiagnostics.detached {
            let fd = Darwin.open(localURL.path, O_RDONLY)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { Darwin.close(fd) }
            var hasher = SHA256()
            var buf = [UInt8](repeating: 0, count: 1024 * 1024)
            while true {
                if meter?.isCancelled == true || Task.isCancelled {
                    throw CancellationError()
                }
                let n = buf.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.read(fd, base, raw.count)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 { break }
                buf.withUnsafeBytes { raw in
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
                }
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }

    /// Build 83 (section 3, rules 2, 3, 6, 7): asks the Companion for the source file's SHA-256 with `copyStamp`
    /// (`refreshRoot: false`) and `X-NX-Revision`. Retries once over the working route on no-answer; returns nil
    /// if no answer arrives so a complete copy is kept with `verified: false`.
    private func remoteSHA256ForVerify(atPath path: String, copyStamp: String?,
                                       expectedRevision: String?,
                                       meter: TransferMeter?) async throws -> (sha256: String, revisionChecked: Bool)? {
        guard capabilities.isCompanion, capabilities.supportsSHA256 else { return nil }
        let url = companionAPIURL("stat", queryItems: [
            URLQueryItem(name: "path", value: companionPath(path)),
            URLQueryItem(name: "sha256", value: "1"),
        ])

        func askOnce() async throws -> (sha256: String, revisionChecked: Bool)? {
            try meter?.check()
            try Task.checkCancellation()
            var req = makeRequest(url: url, method: "GET", timeout: 600, rootStamp: copyStamp)
            if let expectedRevision { req.setValue(expectedRevision, forHTTPHeaderField: "X-NX-Revision") }
            let (data, http) = try await sendData(req, refreshRoot: false, meter: meter)
            if http.statusCode == 412 {
                throw SourceChangedDuringDownload()
            }
            if http.statusCode == 409, Self.refusal(of: http) == "root-changed" {
                throw await rootChangedError(after: copyStamp, status: 409)
            }
            if http.statusCode == 200 {
                let decoded = try JSONDecoder().decode(CompanionStatJSON.self, from: data)
                let gotRev = http.value(forHTTPHeaderField: "X-NX-Revision")?.trimmingCharacters(in: .whitespaces)
                    ?? decoded.revision?.trimmingCharacters(in: .whitespaces)
                if let expectedRevision, let gotRev, !gotRev.isEmpty,
                   gotRev.caseInsensitiveCompare(expectedRevision) != .orderedSame {
                    throw SourceChangedDuringDownload()
                }
                guard let sha = decoded.sha256?.trimmingCharacters(in: .whitespaces), Self.isRevision(sha) else {
                    return nil
                }
                return (sha256: sha, revisionChecked: gotRev != nil && !gotRev!.isEmpty)
            }
            // Retryable server error vs non-retryable missing endpoint/file.
            if (500...599).contains(http.statusCode) {
                throw ExplorerError("Companion returned HTTP \(http.statusCode).", status: http.statusCode)
            }
            return nil
        }

        for attempt in 1...2 {
            do {
                return try await askOnce()
            } catch is SourceChangedDuringDownload {
                throw ExplorerError("The source changed during download.", why: .sourceChanged)
            } catch {
                if meter?.isCancelled == true || Task.isCancelled || error is CancellationError {
                    throw CancellationError()
                }
                if let exp = error as? ExplorerError, exp.status == 409 {
                    throw exp
                }
                if attempt == 1 {
                    if Self.mayResume(error) {
                        _ = try? await settleRoute(meter: meter, expectedStamp: copyStamp)
                    }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    continue
                }
                return nil
            }
        }
        return nil
    }

    /// `wanted` is another version than the one the PC has there now (or than the one it sent).
    private static func isAnotherVersion(_ there: String?, than wanted: String?) -> Bool {
        guard let wanted else { return false }
        return there?.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(wanted) != .orderedSame
    }

    private func downloadStreaming(atPath path: String, to localURL: URL,
                                   meter: TransferMeter?,
                                   verify: Bool,
                                   only wanted: String?,
                                   trace: (@Sendable (String) -> Void)?) async throws -> Bool {
        // Build 75 review (FIX-07): a file under 4 MiB whose cable came out mid-way is asked for again on
        // Wi-Fi to the same PC, from the start, instead of failing. A GET is safe to send again.
        try await againOnNewRoute(meter: meter) {
            try await self.downloadStreamingOnce(atPath: path, to: localURL, meter: meter, verify: verify, only: wanted, trace: trace)
        }
    }

    private func downloadStreamingOnce(atPath path: String, to localURL: URL,
                                       meter: TransferMeter?,
                                       verify: Bool,
                                       only wanted: String?,
                                       trace: (@Sendable (String) -> Void)?) async throws -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        let url = itemURL(forPath: path)
        let shouldVerify = verify && capabilities.isCompanion && capabilities.supportsSHA256
        var req = makeRequest(url: url, method: "GET", timeout: 120)
        if shouldVerify && capabilities.supportsInlineSHA256 {
            req.setValue("1", forHTTPHeaderField: "X-NX-Want-SHA256")
        }
        if let wanted { req.setValue(wanted, forHTTPHeaderField: "X-NX-Revision") }
        var copyStamp = req.value(forHTTPHeaderField: "X-NX-Root")
        let taskHolder = TaskBox<URLSessionDataTask>()
        let stateHolder = TaskBox<StreamingDownloadState>()
        var finalState: StreamingDownloadState?
        let outcome: (HTTPURLResponse, Int64)
        do {
            outcome = try await streamDownload(req, to: localURL, meter: meter, hashBytes: shouldVerify,
                                               task: taskHolder, state: stateHolder)
            finalState = stateHolder.get()
        } catch {
            // What this attempt counted comes off the bar, so a second attempt doesn't count it twice.
            let written = stateHolder.get()?.written ?? 0
            if written > 0 { meter?.add(-written, transferred: false) }
            if written == 0,
               stateHolder.get()?.refusedRootChanged == true,
               let stale = req.value(forHTTPHeaderField: "X-NX-Root"),
               let fresh = await refreshRootStamp(after: stale) {
                var retry = req
                retry.setValue(fresh, forHTTPHeaderField: "X-NX-Root")
                copyStamp = fresh
                let retryTask = TaskBox<URLSessionDataTask>()
                let retryState = TaskBox<StreamingDownloadState>()
                do {
                    outcome = try await streamDownload(retry, to: localURL, meter: meter, hashBytes: shouldVerify,
                                                       task: retryTask, state: retryState)
                    finalState = retryState.get()
                } catch {
                    if let retryWritten = retryState.get()?.written, retryWritten > 0 {
                        meter?.add(-retryWritten, transferred: false)
                    }
                    throw error
                }
            } else {
                throw error
            }
        }
        let (response, bytesWritten) = outcome
        let elapsed = max(ProcessInfo.processInfo.systemUptime - started, 0.0001)
        if response.expectedContentLength >= 0 && bytesWritten != response.expectedContentLength {
            try? Files.fm.removeItem(at: localURL)
            throw ExplorerError("Incomplete download. The source has been kept.", why: .connectionLost)
        }
        // The PC refuses another version itself. This is for one that doesn't compare it.
        if Self.isAnotherVersion(response.value(forHTTPHeaderField: "X-NX-Revision"), than: wanted) {
            try? Files.fm.removeItem(at: localURL)
            throw ExplorerError("The source changed during download.", status: 412, why: .sourceChanged)
        }

        var verified = false
        if shouldVerify {
            let localHex: String
            if let computed = finalState?.computedSHA256 {
                localHex = computed
            } else {
                localHex = try await Self.localSHA256(of: localURL, meter: meter)
            }
            if let inlineHex = response.value(forHTTPHeaderField: "X-NX-SHA256")?.trimmingCharacters(in: .whitespaces),
               Self.isRevision(inlineHex) {
                guard localHex.caseInsensitiveCompare(inlineHex) == .orderedSame else {
                    try? Files.fm.removeItem(at: localURL)
                    throw DownloadChecksumMismatch(name: (path as NSString).lastPathComponent)
                }
                verified = true
            } else {
                // Older Companion with `sha256` but without inline `download-sha256`, or unknown-size file >= 4 MiB.
                meter?.setVerifying(true)
                defer { meter?.setVerifying(false) }
                let rev = response.value(forHTTPHeaderField: "X-NX-Revision")?.trimmingCharacters(in: .whitespaces)
                do {
                    if let remote = try await remoteSHA256ForVerify(atPath: path, copyStamp: copyStamp,
                                                                    expectedRevision: rev, meter: meter) {
                        if !remote.revisionChecked, let rev {
                            guard try await revision(at: path, refreshRoot: false, rootStamp: copyStamp) == rev else {
                                throw ExplorerError("The source changed during download.", why: .sourceChanged)
                            }
                        }
                        guard localHex.caseInsensitiveCompare(remote.sha256) == .orderedSame else {
                            throw DownloadChecksumMismatch(name: (path as NSString).lastPathComponent)
                        }
                        verified = true
                    }
                } catch {
                    try? Files.fm.removeItem(at: localURL)
                    throw error
                }
            }
        }
        trace?(String(format: "engine=webdav-standard (1 stream), bytes=%lld, total=%.3fs", bytesWritten, elapsed))
        return verified
    }

    private func streamDownload(_ req: URLRequest, to localURL: URL, meter: TransferMeter?,
                                hashBytes: Bool = false,
                                task taskHolder: TaskBox<URLSessionDataTask>,
                                state stateHolder: TaskBox<StreamingDownloadState>) async throws -> (HTTPURLResponse, Int64) {
        try await ensureWayIsOpen(req)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(HTTPURLResponse, Int64), Error>) in
                let created: URLSessionDataTask? = sessionLock.withLock {
                    guard !isDisconnected else { return nil }
                    let (wire, wireDelegate, routed) = routedLocked(req)
                    let task = wire.dataTask(with: routed)
                    taskHolder.set(task)
                    let state = StreamingDownloadState(localURL: localURL, meter: meter, hashBytes: hashBytes) { result in
                        if case let .success((http, _)) = result { self.hearAgain(http) }
                        continuation.resume(with: result)
                    }
                    stateHolder.set(state)
                    wireDelegate.registerStreamDownload(taskID: task.taskIdentifier, state: state)
                    task.resume()
                    return task
                }
                guard let task = created else {
                    continuation.resume(throwing: ExplorerError("WebDAV session disconnected.", why: .connectionLost))
                    return
                }
                if Task.isCancelled {
                    task.cancel()
                }
            }
        } onCancel: {
            taskHolder.get()?.cancel()
        }
    }

    /// Build 83 (review repair 11c): default piece size and connection count for PC -> iPhone downloads
    /// (1 MiB to 4 MiB pieces, 2 to 6 connections).
    static func defaultDownloadPlan(chunkSize: Int, maxStreams: Int) -> NXTransferPlan {
        NXTransferPlan(chunk: max(1_048_576, min(chunkSize, 4_194_304)),
                       workers: max(2, min(maxStreams, 6)))
    }

    /// Build 83 (review repair 11c): default piece size and connection count for iPhone -> PC uploads
    /// (512 KiB to 8 MiB pieces, 1 to 6 connections).
    static func defaultUploadPlan(chunkSize: Int, maxStreams: Int) -> NXTransferPlan {
        NXTransferPlan(chunk: max(524_288, min(chunkSize, 8_388_608)),
                       workers: max(1, min(maxStreams, 6)))
    }

    private func downloadParallel(atPath path: String, to localURL: URL, totalSize: Int64,
                                  meter: TransferMeter?,
                                  verify: Bool,
                                  only wanted: String?,
                                  trace: (@Sendable (String) -> Void)?) async throws -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        let startKey = speedKey()
        // Build 75 review (FIX-07): the first HEAD also waits for Wi-Fi when the cable came out between files.
        let version = try await againOnNewRoute(meter: meter) { try await self.revision(at: path) }
        if Self.isAnotherVersion(version, than: wanted) { throw ExplorerError("The source changed during download.", status: 412, why: .sourceChanged) }
        let copyStamp = activeRootStamp
        NXDiagnostics.shared.event("range_begin", total: totalSize)
        let plan = Self.defaultDownloadPlan(chunkSize: capabilities.chunkSize, maxStreams: capabilities.maxStreams)
        let streamCount = plan.workers
        let clampedChunk = plan.chunk
        let url = itemURL(forPath: path)
        NXRunFacts.shared.engine(.downloadRanges, chunk: clampedChunk, workers: streamCount)
        // Build 83 (NX083-01): over Wi-Fi the pieces fit the Wi-Fi, up to the plan's size.
        let sizes = pieceSizes(plan, direction: "to_iphone")
        defer { endPieces(sizes) }

        let fd = Darwin.open(localURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard Darwin.ftruncate(fd, off_t(totalSize)) == 0 else {
            let err = errno
            Darwin.close(fd)
            try? Files.fm.removeItem(at: localURL)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        // Build 75 (NX075-04): the pieces already written to the `.part` file. After a broken connection only
        // the rest is asked for, once the PC shows the file is still the same version.
        let written = RangeLedger()
        var resumes = 0
        var fdOpen = true
        func closeFDOnce() {
            if fdOpen {
                Darwin.close(fd)
                fdOpen = false
            }
        }

        do {
            while true {
                // Build 83 (NX083-01): the missing ranges. Each connection cuts its next piece once it is free.
                let rangeQueue = NXPieceQueue(written.missing(size: totalSize))
                do {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        for _ in 0..<streamCount {
                            group.addTask { [self] in
                                while !rangeQueue.isEmpty {
                                    try meter?.check()
                                    try Task.checkCancellation()
                                    // Build 75 (NX075-05): back to the cable at a piece boundary once it returns.
                                    await self.preferCableRoute()
                                    let cut = self.cutPiece(sizes)
                                    guard let piece = rangeQueue.next(cut.size) else { break }
                                    let (start, end) = (piece.start, piece.end - 1)
                                    let expectedLen = Int(piece.end - piece.start)
                                    // Build 76 (NX076-05): one memory budget for every piece in flight.
                                    let held = try await plan.hold(expectedLen)
                                    defer { plan.release(held) }
                                    // Build 76 (NX076-01): the copy phase starts when the first range is asked for.
                                    meter?.sending()
                                    var attempt = 0
                                    let lastGot = TaskBox<Int64>()
                                    let data: Data
                                    do {
                                        (data, _) = try await self.runChunkWithRetry(
                                            allowed: 200...206, offset: start, pieceBytes: Int64(expectedLen),
                                            isDownload: true, receivedBytes: { lastGot.get() }, meter: meter,
                                            copyStamp: copyStamp,
                                            tooLarge: { self.isTooLarge(cut, bytes: expectedLen, attempt: $0, sizes) }) {
                                            attempt += 1
                                            lastGot.clear()
                                            let timeout = self.pieceTimeout(pieceBytes: Int64(expectedLen), connections: streamCount,
                                                                            meter: meter, attempt: attempt, startKey: startKey)
                                            let req = autoreleasepool { () -> URLRequest in
                                                // Build 58: a piece that gets no data for 12 s is dropped and asked for
                                                // again (it used to wait 35 s, shown as "Waiting for data…"). Build 80: up to
                                                // 60 s on a slow link (NX080-06 f).
                                                var r = self.makeRequest(url: url, method: "GET", timeout: timeout, rootStamp: copyStamp)
                                                if let version { r.setValue(version, forHTTPHeaderField: "X-NX-Revision") }
                                                r.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                                                return r
                                            }
                                            let fits = self.piecesFitWiFi
                                            let sent = ProcessInfo.processInfo.systemUptime
                                            let pTok = meter?.beginPiece(size: expectedLen, timeout: timeout, connections: streamCount)
                                            defer { if let pTok { meter?.endPiece(pTok) } }
                                            let (chunkData, http) = try await self.sendData(req, refreshRoot: false, meter: meter, onBytesReceived: { lastGot.set($0) })
                                            let took = ProcessInfo.processInfo.systemUptime - sent
                                            if http.statusCode == 412 {
                                                throw ExplorerError("The source changed during download.", status: 412, why: .sourceChanged)
                                            }
                                            if (200...206).contains(http.statusCode) {
                                                guard http.statusCode == 206,
                                                      http.value(forHTTPHeaderField: "Content-Range") == "bytes \(start)-\(end)/\(totalSize)",
                                                      version == nil || http.value(forHTTPHeaderField: "X-NX-Revision") == version else {
                                                    throw ExplorerError("The requested range or file changed. No file was published.", why: .sourceChanged)
                                                }
                                            }
                                            if (200...206).contains(http.statusCode) && chunkData.count != expectedLen {
                                                throw URLError(.networkConnectionLost)
                                            }
                                            if fits, (200...206).contains(http.statusCode) {
                                                sizes.answered(cut, bytes: expectedLen, seconds: took, attempt: attempt)
                                            }
                                            return (chunkData, http)
                                        }
                                    } catch is PieceTooLarge {
                                        // Its range is asked for again in pieces that fit the Wi-Fi now.
                                        NXRunFacts.shared.retried(bytes: Int64(expectedLen))
                                        rangeQueue.putBack(piece)
                                        continue
                                    }
                                    guard data.count == expectedLen else {
                                        throw ExplorerError("Incomplete byte range from server (got \(data.count), expected \(expectedLen)).", why: .connectionLost)
                                    }
                                    do {
                                        try Self.pwriteAll(fd: fd, data: data, offset: start)
                                    } catch {
                                        let errCode = (error as? POSIXError).map { Int($0.code.rawValue) } ?? (error as NSError).code
                                        NXDiagnostics.shared.pieceFailed(offset: start, length: Int64(data.count),
                                                                         received: Int64(data.count), durationMs: 0,
                                                                         attempt: 1, reason: "disk", code: errCode)
                                        throw error
                                    }
                                    written.insert(start, length: Int64(data.count))
                                    meter?.add(Int64(data.count))
                                }
                            }
                        }
                        try await group.waitForAll()
                    }
                    break
                } catch {
                    // Only a broken connection is resumed, and only when the PC names the file's version.
                    guard let version, resumes < 2, Self.mayResume(error), meter?.isCancelled != true, !Task.isCancelled else {
                        throw error
                    }
                    resumes += 1
                    NXRunFacts.shared.retried(bytes: 0)
                    NXDiagnostics.shared.event("range_resume", bytes: written.bytes, total: totalSize, item: resumes)
                    // Build 75 (NX075-05): waits for the cable or Wi-Fi to the same PC; a plain server waits 1 s.
                    let rerouted = try await settleRoute(meter: meter, expectedStamp: copyStamp)
                    if !rerouted { try await Task.sleep(nanoseconds: 1_000_000_000) }
                    guard (try? await revision(at: path, refreshRoot: false, rootStamp: copyStamp)) == version else {
                        throw ExplorerError("The source changed during download.", why: .sourceChanged)
                    }
                }
            }
            try Self.verifyDownloadComplete(written: written, size: totalSize)
            guard Darwin.fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            closeFDOnce()
            let elapsed = max(ProcessInfo.processInfo.systemUptime - started, 0.0001)

            var verified = false
            if verify && capabilities.isCompanion && capabilities.supportsSHA256 {
                // Build 83 (section 3, rule 2): PC and iPhone calculate SHA-256 at the same time.
                meter?.setVerifying(true)
                defer { meter?.setVerifying(false) }
                do {
                    async let localHash = Self.localSHA256(of: localURL, meter: meter)
                    async let remoteHash = self.remoteSHA256ForVerify(atPath: path, copyStamp: copyStamp,
                                                                      expectedRevision: version, meter: meter)
                    let localHex = try await localHash
                    let remote = try await remoteHash
                    if let remote {
                        if !remote.revisionChecked, let version {
                            guard try await revision(at: path, refreshRoot: false, rootStamp: copyStamp) == version else {
                                throw ExplorerError("The source changed during download.", why: .sourceChanged)
                            }
                        }
                        guard localHex.caseInsensitiveCompare(remote.sha256) == .orderedSame else {
                            throw DownloadChecksumMismatch(name: (path as NSString).lastPathComponent)
                        }
                        verified = true
                    } else if let version {
                        guard try await revision(at: path, refreshRoot: false, rootStamp: copyStamp) == version else {
                            throw ExplorerError("The source changed during download.", why: .sourceChanged)
                        }
                    }
                } catch {
                    try? Files.fm.removeItem(at: localURL)
                    if meter?.isCancelled == true { throw CancellationError() }
                    throw error
                }
            } else if let version {
                do {
                    guard try await revision(at: path, refreshRoot: false, rootStamp: copyStamp) == version else {
                        throw ExplorerError("The source changed during download.", why: .sourceChanged)
                    }
                } catch {
                    try? Files.fm.removeItem(at: localURL)
                    if meter?.isCancelled == true { throw CancellationError() }
                    throw error
                }
            }

            // Build 80 (R1-08): the next copy to this PC over this route starts with this one's speed.
            let endKey = self.speedKey()
            NXPieceTimeout.keep(meter, startKey: startKey, endKey: endKey)
            // Build 83 (section 4): persist speed per PC, route, and direction for copies >= 32 MB and >= 2 s.
            if resumes == 0, let startKey, startKey == endKey {
                NXRouteSpeeds.shared.record(peerID: capabilities.peerID, route: activeLink,
                                            direction: .toIPhone, bytes: totalSize, seconds: elapsed)
            }
            trace?(String(
                format: "engine=webdav-companion (%d streams, %d chunks), chunk=%d, bytes=%lld, total=%.3fs",
                min(streamCount, written.count), written.count, sizes.last, totalSize, elapsed
            ))
            return verified
        } catch {
            closeFDOnce()
            try? Files.fm.removeItem(at: localURL)
            if meter?.isCancelled == true { throw CancellationError() }
            throw error
        }
    }

    /// Build 83, part 2 (3.6): safety net before fsync — a download ends only when no range is missing.
    static func verifyDownloadComplete(written: RangeLedger, size: Int64) throws {
        guard written.missing(size: size).isEmpty else {
            throw ExplorerError("Incomplete download. The source has been kept.", why: .connectionLost)
        }
    }

    private static func pwriteAll(fd: Int32, data: Data, offset: Int64) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.pwrite(fd, base.advanced(by: written), raw.count - written, off_t(offset) + off_t(written))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += n
            }
        }
    }

    /// Reads up to `maxBytes` via pure POSIX `Darwin.read` into a directly owned `malloc` buffer
    /// (zero Objective-C `NSFileHandle` / `NSData` autorelease accumulation across multi-GB loops).
    /// Build 76 review (B76-15): reads the file on from `offset` to `size` for its hash after a broken upload,
    /// one piece at a time, each piece held in `plan`'s memory budget while it is read and hashed. Returns the
    /// new offset (`size`).
    static func hashRest(fd: Int32, from offset: Int64, size: Int64, chunk: Int, plan: NXTransferPlan,
                         check: () throws -> Void, update: (Data) -> Void) async throws -> Int64 {
        var offset = offset
        while offset < size {
            try check()
            let toRead = Int(min(Int64(chunk), size - offset))
            let held = try await plan.hold(toRead)
            defer { plan.release(held) }
            let data = try readPOSIXChunk(fd: fd, maxBytes: toRead)
            guard !data.isEmpty else { throw ExplorerError("Unexpected end of local file during upload.", why: .sourceChanged) }
            update(data)
            offset += Int64(data.count)
        }
        return offset
    }

    static func readPOSIXChunk(fd: Int32, maxBytes: Int) throws -> Data {
        guard maxBytes > 0 else { return Data() }
        guard let ptr = Darwin.malloc(maxBytes) else {
            throw POSIXError(.ENOMEM)
        }
        var total = 0
        while total < maxBytes {
            let n = Darwin.read(fd, ptr.advanced(by: total), maxBytes - total)
            if n < 0 {
                if errno == EINTR { continue }
                let err = errno
                Darwin.free(ptr)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            if n == 0 { break }
            total += n
        }
        if total == 0 {
            Darwin.free(ptr)
            return Data()
        }
        return Data(bytesNoCopy: ptr, count: total, deallocator: .free)
    }

    // MARK: Streaming & Parallel Chunked Fast Uploads

    /// `expectedRevision` is the destination revision the person approved for Replace. The PC
    /// refuses the upload if that file changed since; nil keeps the earlier behaviour.
    /// Build 84, for another WebDAV server than the PC. `asked`: what the question about Replace was about. `inNewFolder`: the copy
    /// has just made the folder itself. `tell` takes the names that are left at the end. Without it the app's own notice says them.
    func uploadFile(at localURL: URL, toPath remotePath: String, replacing: Bool,
                    meter: TransferMeter? = nil,
                    mode: WebDAVTransportMode? = nil,
                    trace: (@Sendable (String) -> Void)? = nil,
                    expectedRevision: String? = nil,
                    reportsUnknownMove: Bool = false,
                    asked: ServerLook? = nil, inNewFolder: Bool = false,
                    tell: ((ReplaceEnd) -> Void)? = nil) async throws {
        beginActiveUse()
        defer { endActiveUse() }
        try meter?.check()
        try await leaveDeadCable(meter: meter)
        if let expectedRevision {
            guard replacing, capabilities.isCompanion, capabilities.supportsDestRevision,
                  Self.isRevision(expectedRevision) else {
                throw ExplorerError("Could not verify the file on the PC.", why: .unverified)
            }
        }
        let attrs = try localURL.resourceValues(forKeys: [.fileSizeKey])
        let fileSize = Int64(attrs.fileSize ?? 0)
        let effective = mode ?? WebDAVSettings.currentMode()
        let parallelThreshold: Int64 = 2 * 1024 * 1024

        if !capabilities.isCompanion {
            NXRunFacts.shared.engine(.uploadSingle, chunk: 0, workers: 1)
            try await uploadToOtherServer(at: localURL, toPath: remotePath, fileSize: fileSize, replacing: replacing,
                                          asked: asked, inNewFolder: inNewFolder, meter: meter, trace: trace, tell: tell)
            NXRunFacts.shared.fileDone(checked: false)
        } else if effective == .auto,
           capabilities.supportsChunkedUpload,
           fileSize >= parallelThreshold {
            try await uploadChunkedParallel(at: localURL, toPath: remotePath, fileSize: fileSize, replacing: replacing,
                                            expectedRevision: expectedRevision, meter: meter, trace: trace)
            // Build 76 (NX076-01): the PC compared the whole file's SHA-256 before it kept it.
            NXRunFacts.shared.fileDone(checked: true)
        } else {
            NXRunFacts.shared.engine(.uploadSingle, chunk: 0, workers: 1)
            try await uploadStandardStreaming(at: localURL, toPath: remotePath, fileSize: fileSize, replacing: replacing,
                                              expectedRevision: expectedRevision,
                                              reportsUnknownMove: reportsUnknownMove && capabilities.isCompanion,
                                              meter: meter, trace: trace)
            NXRunFacts.shared.fileDone(checked: false)
        }
    }

    /// Gives a refusal from the PC the name of the file it was about.
    /// Build 75 (NX075-02, F-08): clean-up after a failed or cancelled transfer. Cancel now cancels the
    /// transfer's task, and a request made from a cancelled task would be cancelled before it is sent, so
    /// the clean-up runs on its own task. After Cancel the transfer doesn't wait for it; after any other
    /// failure it does, as before.
    static func cleanUp(_ work: @escaping @Sendable () async -> Void) async {
        let user = AwayLock.user
        let task = Task.detached { await AwayLock.$user.withValue(user) { await work() } }
        if !Task.isCancelled { await task.value }
    }

    private static func named(_ error: Error, _ remotePath: String) -> Error {
        guard let refused = error as? ReplaceRefused, refused.name == nil else { return error }
        return ReplaceRefused(name: (normalizePath(remotePath) as NSString).lastPathComponent)
    }

    /// Build 84: on another WebDAV server than the PC a file arrives under a hidden name, and the five steps of `ServerReplace` give
    /// it its own.
    private func uploadToOtherServer(at localURL: URL, toPath remotePath: String, fileSize: Int64, replacing: Bool,
                                     asked: ServerLook?, inNewFolder: Bool, meter: TransferMeter?,
                                     trace: (@Sendable (String) -> Void)?, tell: ((ReplaceEnd) -> Void)?) async throws {
        let started = ProcessInfo.processInfo.systemUptime
        let norm = Self.normalizePath(remotePath)
        let name = (norm as NSString).lastPathComponent
        let folder = WebDAVOperationDirectory(session: self, path: (norm as NSString).deletingLastPathComponent)
        // Without a question of its own the look right before the upload is the question.
        let approved = replacing ? try await folder.whatIsThere(name, asked: asked) : nil
        try await OperationRecovery.shared.arrive(name, replacing: approved, in: folder, prefix: ".NX-put-",
                                                  inNewFolder: inNewFolder, tell: tell) { hidden, sent in
            try await self.put(localURL, toPath: self.child(folder.path, hidden), size: fileSize, sent: sent, meter: meter)
        }
        let elapsed = max(ProcessInfo.processInfo.systemUptime - started, 0.0001)
        trace?(String(format: "engine=webdav-standard (1 stream), bytes=%lld, total=%.3fs", fileSize, elapsed))
    }

    private func put(_ localURL: URL, toPath path: String, size: Int64, sent: SentBytes, meter: TransferMeter?) async throws {
        var req = makeRequest(url: itemURL(forPath: path), method: "PUT", timeout: 300)
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(String(size), forHTTPHeaderField: "Content-Length")
        sent.set(0, all: size == 0)
        let counter = ByteCounter()
        let data: Data, http: HTTPURLResponse
        do {
            (data, http) = try await uploadFileStream(req, fromFile: localURL, meter: meter,
                                                      stopped: { sent.set($0 ?? size, all: ($0 ?? size) >= size) }) { count in
                meter?.add(counter.delta(to: count))
            }
        } catch {
            if let challenge = delegate.consumeCertificateChallenge() { throw challenge }
            if meter?.isCancelled == true { throw CancellationError() }
            throw error
        }
        let answer = Self.answer(http.statusCode, yes: [200, 201, 204])
        sent.set(size, all: true, refused: answer == .refused)
        guard answer == .done else {
            if (200...299).contains(http.statusCode) { throw TransferUncertain() }
            throw Self.httpError(for: http, data: data)
        }
    }

    private func uploadStandardStreaming(at localURL: URL, toPath remotePath: String,
                                         fileSize: Int64, replacing: Bool,
                                         expectedRevision: String?,
                                         reportsUnknownMove: Bool,
                                         meter: TransferMeter?,
                                         trace: (@Sendable (String) -> Void)?) async throws {
        let started = ProcessInfo.processInfo.systemUptime
        let norm = Self.normalizePath(remotePath)
        let parent = (norm as NSString).deletingLastPathComponent
        let stagePath = child(parent.isEmpty ? "/" : parent, ".NX-put-" + UUID().uuidString)
        let putURL = itemURL(forPath: stagePath)

        var req = makeRequest(url: putURL, method: "PUT", timeout: 300)
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(String(fileSize), forHTTPHeaderField: "Content-Length")

        let counter = ByteCounter()
        let putReq = req
        do {
            let runPut: (URLRequest) async throws -> (Data, HTTPURLResponse) = { request in
                try await self.againOnNewRoute(meter: meter) {
                    try await self.uploadFileStream(request, fromFile: localURL, meter: meter) { sent in
                        meter?.add(counter.delta(to: sent))
                    }
                }
            }
            // Build 75 review (FIX-07): the PUT to the hidden staging name is safe to send again on Wi-Fi when
            // the cable came out (the counter keeps the bar from counting it twice). The MOVE below never is:
            // a lost MOVE answer stays "not sure".
            var (data, http) = try await runPut(putReq)
            var copyStamp = putReq.value(forHTTPHeaderField: "X-NX-Root")
            if expectedRevision == nil,
               Self.refusal(of: http) == "root-changed",
               let stale = copyStamp,
               let fresh = await refreshRootStamp(after: stale) {
                var retry = putReq
                retry.setValue(fresh, forHTTPHeaderField: "X-NX-Root")
                copyStamp = fresh
                (data, http) = try await runPut(retry)
            }
            try await checkHTTPForCopy(http, data: data, copyStamp: copyStamp)
            try meter?.check()
            if expectedRevision == nil && !reportsUnknownMove {
                // Third-party servers and editor saves keep the original final MOVE.
                try await rename(at: stagePath, to: norm, overwrite: replacing, refreshRoot: false, rootStamp: copyStamp)
            } else {
                var move = makeRequest(url: itemURL(forPath: stagePath), method: "MOVE", rootStamp: copyStamp)
                move.setValue(itemURL(forPath: norm).absoluteString, forHTTPHeaderField: "Destination")
                move.setValue(replacing ? "T" : "F", forHTTPHeaderField: "Overwrite")
                if let expectedRevision { move.setValue(expectedRevision, forHTTPHeaderField: "X-NX-Dest-Revision") }
                // From here a missing reply can't tell whether the PC published the file.
                let moved: (Data, HTTPURLResponse)
                do { moved = try await sendData(move, refreshRoot: false) }
                catch {
                    NXDiagnostics.shared.event("move_unknown", total: fileSize, code: (error as NSError).code)
                    throw TransferUncertain()
                }
                try await checkHTTPForCopy(moved.1, data: moved.0, copyStamp: copyStamp)
            }
            let elapsed = max(ProcessInfo.processInfo.systemUptime - started, 0.0001)
            trace?(String(format: "engine=webdav-standard (1 stream), bytes=%lld, total=%.3fs", fileSize, elapsed))
        } catch {
            await Self.cleanUp { [self] in try? await self.remove(atPath: stagePath) }
            if let challenge = delegate.consumeCertificateChallenge() { throw challenge }
            // A refusal or an unknown result is reported as such, even if Cancel was pressed meanwhile.
            if error is TransferUncertain || error is ReplaceRefused { throw Self.named(error, remotePath) }
            if meter?.isCancelled == true { throw CancellationError() }
            throw error
        }
    }

    private func uploadFileStream(_ request: URLRequest, fromFile fileURL: URL,
                                  meter: TransferMeter?,
                                  stopped: (@Sendable (Int64?) -> Void)? = nil,
                                  onSent: @escaping @Sendable (Int64) -> Void) async throws -> (Data, HTTPURLResponse) {
        try await ensureWayIsOpen(request)
        let taskHolder = TaskBox<URLSessionUploadTask>()
        let cancelWatcher = TaskBox<Task<Void, Never>>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let taskIDHolder = TaskBox<Int>()
                let created: URLSessionUploadTask? = sessionLock.withLock {
                    guard !isDisconnected else { return nil }
                    let (wire, wireDelegate, routed) = routedLocked(request)
                    let task = wire.uploadTask(with: routed, fromFile: fileURL) { [wireDelegate] data, response, error in
                        cancelWatcher.get()?.cancel()
                        if let tid = taskIDHolder.get() {
                            wireDelegate.unregisterUploadProgress(taskID: tid)
                        }
                        if let error {
                            // How many bytes have gone out before it broke off.
                            stopped?(taskHolder.get()?.countOfBytesSent)
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let http = response as? HTTPURLResponse else {
                            continuation.resume(throwing: ExplorerError("Unexpected response from WebDAV server."))
                            return
                        }
                        continuation.resume(returning: (data ?? Data(), http))
                    }
                    let tid = task.taskIdentifier
                    taskIDHolder.set(tid)
                    taskHolder.set(task)
                    wireDelegate.registerUploadProgress(taskID: tid) { sent, _ in
                        if meter?.isCancelled == true {
                            task.cancel()
                            return
                        }
                        onSent(sent)
                    }
                    let watcher = Task {
                        while !Task.isCancelled && task.state == .running {
                            if meter?.isCancelled == true {
                                task.cancel()
                                break
                            }
                            try? await Task.sleep(nanoseconds: 100_000_000)
                        }
                    }
                    cancelWatcher.set(watcher)
                    task.resume()
                    return task
                }
                guard let task = created else {
                    continuation.resume(throwing: ExplorerError("WebDAV session disconnected.", why: .connectionLost))
                    return
                }
                if Task.isCancelled {
                    task.cancel()
                }
            }
        } onCancel: {
            cancelWatcher.get()?.cancel()
            taskHolder.get()?.cancel()
        }
    }

    private func uploadChunkedParallel(at localURL: URL, toPath remotePath: String,
                                       fileSize: Int64, replacing: Bool,
                                       expectedRevision: String?,
                                       meter: TransferMeter?,
                                       trace: (@Sendable (String) -> Void)?) async throws {
        let started = ProcessInfo.processInfo.systemUptime
        let startKey = speedKey()
        let apiPath = companionPath(remotePath)

        // 1. Initialize upload session on Companion.
        var initReq = makeRequest(url: companionAPIURL("upload/init"), method: "POST")
        initReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        var initPayload: [String: Any] = ["path": apiPath, "size": fileSize, "overwrite": replacing]
        if let expectedRevision { initPayload["revision"] = expectedRevision }
        initReq.httpBody = try JSONSerialization.data(withJSONObject: initPayload)
        // Build 75 review (FIX-07): upload/init only opens a session, so it is asked again on Wi-Fi when the
        // cable came out between files; a session left behind by a lost answer expires on the PC.
        let initRequest = initReq
        let (initData, initHTTP) = try await againOnNewRoute(meter: meter) {
            try await self.sendData(initRequest, refreshRoot: expectedRevision == nil)
        }
        do {
            try await checkHTTPForCopy(initHTTP, data: initData, copyStamp: activeRootStamp)
        } catch {
            throw Self.named(error, remotePath)
        }
        let initInfo = try JSONDecoder().decode(CompanionUploadInitJSON.self, from: initData)
        let copyStamp = activeRootStamp

        NXDiagnostics.shared.event("upload_begin", total: fileSize)
        let uploadID = initInfo.id
        // The PC takes a piece of any length at any offset inside the file, so 1, 2 and 4 MiB all fit.
        let serverStreams = initInfo.max_streams ?? capabilities.maxStreams
        let plan = Self.defaultUploadPlan(chunkSize: initInfo.chunk_size, maxStreams: serverStreams)
        let chunkSize = plan.chunk
        let maxStreams = plan.workers
        NXRunFacts.shared.engine(.uploadChunked, chunk: chunkSize, workers: maxStreams)
        // Build 83 (NX083-01): over Wi-Fi the pieces fit the Wi-Fi, up to the plan's size.
        let sizes = pieceSizes(plan, direction: "to_pc")
        defer { endPieces(sizes) }

        let abortRemote: () async -> Void = {
            let delReq = self.makeRequest(url: self.companionAPIURL("upload/\(uploadID)"), method: "DELETE", rootStamp: copyStamp)
            await Self.cleanUp { [self] in _ = try? await self.sendData(delReq, refreshRoot: false) }
        }

        do {
            let fd = Darwin.open(localURL.path, O_RDONLY)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { Darwin.close(fd) }
            var hasher = SHA256()
            var chunkCount = 0
            var offset: Int64 = 0
            // Build 75 (NX075-04): a pass that breaks is not the end. The rest of the file is still read for
            // its hash, and the Companion's status says which pieces to send again.
            var broken: Error?

            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    var inFlight = 0
                    while offset < fileSize {
                        try meter?.check()
                        try Task.checkCancellation()

                        // Wait for a worker slot BEFORE reading the next chunk so RAM stays bounded at
                        // maxStreams * chunkSize (<= 16 MiB) even for 10+ GB uploads.
                        if inFlight >= maxStreams {
                            try await group.next()
                            inFlight -= 1
                        }

                        // Build 75 (NX075-05): back to the cable at a piece boundary once it returns. Build 83 (NX083-01):
                        // before the piece is cut, because its size depends on the route.
                        await preferCableRoute()
                        let cut = cutPiece(sizes)
                        let toRead = Int(min(Int64(cut.size), fileSize - offset))
                        // Build 76 (NX076-05): one memory budget for every piece in flight.
                        let held = try await plan.hold(toRead)
                        let chunk: Data
                        do { chunk = try Self.readPOSIXChunk(fd: fd, maxBytes: toRead) } catch {
                            plan.release(held)
                            throw error
                        }
                        guard !chunk.isEmpty else {
                            plan.release(held)
                            throw ExplorerError("Unexpected end of local file during upload.", why: .sourceChanged)
                        }
                        hasher.update(data: chunk)
                        let chunkOffset = offset
                        let chunkBytes = Int64(chunk.count)
                        offset += chunkBytes
                        chunkCount += 1

                        let body = TaskBox<Data>()
                        body.set(chunk)

                        inFlight += 1
                        // Build 76 (NX076-01): the copy phase starts when the first piece leaves, not when
                        // the PC confirms it, so a file of one piece has a real copy time.
                        meter?.sending()
                        group.addTask { [self] in
                            do {
                                defer { plan.release(held) }
                                var attempt = 0
                                _ = try await self.runChunkWithRetry(
                                    offset: chunkOffset, pieceBytes: chunkBytes, meter: meter,
                                    copyStamp: copyStamp,
                                    tooLarge: { self.isTooLarge(cut, bytes: Int(chunkBytes), attempt: $0, sizes) }) {
                                    attempt += 1
                                    let timeout = self.pieceTimeout(pieceBytes: chunkBytes, connections: maxStreams, meter: meter, attempt: attempt,
                                                                    startKey: startKey)
                                    let req = autoreleasepool { () -> URLRequest in
                                        let url = self.companionAPIURL("upload/\(uploadID)", queryItems: [
                                            URLQueryItem(name: "offset", value: String(chunkOffset)),
                                        ])
                                        var r = self.makeRequest(url: url, method: "PUT", timeout: timeout, rootStamp: copyStamp)
                                        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                                        return r
                                    }
                                    guard let piece = body.get() else { throw CancellationError() }
                                    meter?.addHanded(chunkBytes)
                                    let pTok = meter?.beginPiece(size: Int(chunkBytes), timeout: timeout, connections: maxStreams)
                                    defer { if let pTok { meter?.endPiece(pTok) } }
                                    return try await self.sendPiece(req, body: piece, cut: cut, attempt: attempt, sizes)
                                }
                                meter?.add(chunkBytes)
                            } catch is PieceTooLarge {
                                // Build 83 (NX083-01): the large piece leaves the memory. Its range is read again and sent in
                                // pieces that fit the Wi-Fi now.
                                body.clear()
                                let sent = SentRanges(start: chunkOffset, end: chunkOffset + chunkBytes)
                                try await self.sendPieces([USBByteRanges.Span(start: chunkOffset, end: chunkOffset + chunkBytes)],
                                                          uploadID: uploadID, fd: fd, sizes: sizes, connections: maxStreams,
                                                          sent: sent, meter: meter, plan: plan, rootStamp: copyStamp)
                            }
                        }
                    }
                    try await group.waitForAll()
                }
            } catch {
                guard capabilities.supportsUploadV2, Self.mayResume(error), meter?.isCancelled != true,
                      !Task.isCancelled else { throw error }
                broken = error
                NXDiagnostics.shared.event("upload_resume", bytes: offset, total: fileSize)
            }
            if let broken {
                let sent = SentRanges(start: 0, end: offset)
                // Build 76 review (B76-15): the rest of the file is read for its hash inside the same budget.
                offset = try await Self.hashRest(fd: fd, from: offset, size: fileSize, chunk: chunkSize, plan: plan,
                                                 check: { try meter?.check() }, update: { hasher.update(data: $0) })
                // Build 75 (NX075-05): the cable or Wi-Fi to the same PC first; a plain server goes on as before.
                _ = try await settleRoute(meter: meter, expectedStamp: copyStamp)
                try await sendMissingPieces(uploadID: uploadID, fd: fd, fileSize: fileSize, sizes: sizes,
                                            sent: sent, meter: meter, broken: broken, plan: plan, rootStamp: copyStamp)
            }

            try meter?.check()
            let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()

            // 3. Commit with SHA-256 verification and atomic rename on Companion (generous 10 min timeout for multi-GB SHA-256).
            var commitReq = makeRequest(url: companionAPIURL("upload/\(uploadID)/commit"), method: "POST", timeout: 600, rootStamp: copyStamp)
            commitReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            commitReq.httpBody = try JSONSerialization.data(withJSONObject: ["sha256": digestHex])
            NXDiagnostics.shared.event("commit_requested", total: fileSize)
            // Build 75 (NX075-08): the bar says "Verifying…" while the PC checks the file.
            meter?.setVerifying(true)
            defer { meter?.setVerifying(false) }
            let commitData: Data
            let commitHTTP: HTTPURLResponse
            do { (commitData, commitHTTP) = try await sendData(commitReq, refreshRoot: false) }
            catch {
                NXDiagnostics.shared.event("commit_unknown", total: fileSize, code: (error as NSError).code)
                // Build 75 (NX075-04): the Companion remembers how the upload ended, so a lost answer is
                // settled there and the file is never sent or published twice.
                guard capabilities.supportsUploadV2 else { throw TransferUncertain() }
                // Build 75 (NX075-05): asks on the route that answers now; the PC can't be asked otherwise.
                if Self.mayResume(error) {
                    do { _ = try await settleRoute(meter: meter, expectedStamp: copyStamp) } catch { throw TransferUncertain() }
                }
                guard try await confirmCommit(uploadID: uploadID, digest: digestHex, size: fileSize,
                                              commit: commitReq, meter: meter, rootStamp: copyStamp) else { throw TransferUncertain() }
                NXDiagnostics.shared.event("committed", bytes: fileSize)
                return
            }
            try await checkHTTPForCopy(commitHTTP, data: commitData, copyStamp: copyStamp)
            guard let commitInfo = try? JSONDecoder().decode(CompanionUploadCommitJSON.self, from: commitData),
                  commitInfo.ok, commitInfo.size == fileSize else { throw TransferUncertain() }
            NXDiagnostics.shared.event("committed", bytes: fileSize)

            let elapsed = max(ProcessInfo.processInfo.systemUptime - started, 0.0001)
            // Build 80 (R1-08): the next copy to this PC over this route starts with this one's speed.
            let endKey = self.speedKey()
            NXPieceTimeout.keep(meter, startKey: broken == nil ? startKey : nil, endKey: endKey)
            // Build 83 (section 4): persist speed per PC, route, and direction for copies >= 32 MB and >= 2 s.
            if broken == nil, let startKey, startKey == endKey {
                NXRouteSpeeds.shared.record(peerID: capabilities.peerID, route: activeLink,
                                            direction: .toPC, bytes: fileSize, seconds: elapsed)
            }
            trace?(String(
                format: "engine=webdav-companion (%d streams, %d chunks), chunk=%d, bytes=%lld, sha256=ok, total=%.3fs",
                min(maxStreams, max(chunkCount, 1)), chunkCount, sizes.last, fileSize, elapsed
            ))
        } catch is TransferUncertain {
            throw TransferUncertain()
        } catch let refused as ReplaceRefused {
            await abortRemote()
            throw Self.named(refused, remotePath)
        } catch {
            await abortRemote()
            if meter?.isCancelled == true { throw CancellationError() }
            throw error
        }
    }

    /// Build 75 (NX075-04): a broken connection or a piece that timed out can be resumed; a refusal can't.
    static func mayResume(_ error: Error) -> Bool {
        if error is CancellationError || error is ReplaceRefused { return false }
        if let url = error as? URLError {
            return [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed].contains(url.code)
        }
        return (error as NSError).domain == NSPOSIXErrorDomain
    }

    private func uploadStatus(uploadID: String, rootStamp: String? = nil) async throws -> CompanionUploadStatusJSON {
        let req = makeRequest(url: companionAPIURL("upload/\(uploadID)/status"), method: "GET", rootStamp: rootStamp)
        let (data, http) = try await sendData(req, refreshRoot: false)
        try await checkHTTPForCopy(http, data: data, copyStamp: rootStamp ?? activeRootStamp)
        return try JSONDecoder().decode(CompanionUploadStatusJSON.self, from: data)
    }

    /// Sends only the pieces the Companion says it is missing, up to three rounds. The pass's own error
    /// is thrown when the Companion can't say.
    private func sendMissingPieces(uploadID: String, fd: Int32, fileSize: Int64, sizes: NXPieceSizes,
                                   sent: SentRanges, meter: TransferMeter?, broken: Error, plan: NXTransferPlan,
                                   rootStamp: String? = nil) async throws {
        for _ in 0..<3 {
            try meter?.check()
            let status: CompanionUploadStatusJSON
            do {
                status = try await uploadStatus(uploadID: uploadID, rootStamp: rootStamp)
            } catch {
                // Build 75 (NX075-05): the route went away again; ask once the cable or Wi-Fi answers.
                guard Self.mayResume(error), try await settleRoute(meter: meter, expectedStamp: rootStamp) else { throw broken }
                continue
            }
            guard status.state == "open", status.expected_size == fileSize, let received = status.received else { throw broken }
            let missing = received.missing(size: fileSize)
            if missing.isEmpty { return }
            do {
                try await sendPieces(missing, uploadID: uploadID, fd: fd, sizes: sizes, connections: 1,
                                     sent: sent, meter: meter, plan: plan, rootStamp: rootStamp)
            } catch {
                guard Self.mayResume(error), try await settleRoute(meter: meter, expectedStamp: rootStamp) else { throw error }
            }
        }
        guard let status = try? await uploadStatus(uploadID: uploadID, rootStamp: rootStamp), status.state == "open",
              status.received?.isComplete(size: fileSize) == true else { throw broken }
    }

    /// Build 83 (NX083-01): also the range of a piece that got no answer in time. `connections` is how many pieces are under
    /// way at the same time. Build 83, part 2 (3.6): `sent` tracks bytes that already left, so only resent bytes are counted.
    private func sendPieces(_ missing: [USBByteRanges.Span], uploadID: String, fd: Int32, sizes: NXPieceSizes, connections: Int,
                            sent: SentRanges, meter: TransferMeter?, plan: NXTransferPlan, rootStamp: String? = nil) async throws {
        var cut = NXPieceSizes.Cut(size: 0, follows: false)
        func nextSize() -> Int {
            cut = cutPiece(sizes)
            return cut.size
        }
        try await Self.walkPieces(missing, chunkSize: nextSize(), check: { try meter?.check() },
                                  // Build 75 review (FIX-07): a resumed upload goes back to the cable once it returns.
                                  beforePiece: { await self.preferCableRoute() },
                                  send: { pieceOffset, count in
            let piece = cut
            do {
                // Build 76 review (B76-15): a piece sent again is held in the same memory budget as the first try.
                let held = try await plan.hold(count)
                defer { plan.release(held) }
                let body = try Self.preadPOSIX(fd: fd, offset: pieceOffset, count: count)
                // Build 76 (NX076-01), Build 83 part 2 (3.6): count only bytes that had left before.
                let resent = sent.record(offset: pieceOffset, count: count)
                if resent > 0 { NXRunFacts.shared.retried(bytes: resent) }
                var attempt = 0
                _ = try await self.runChunkWithRetry(offset: pieceOffset, pieceBytes: Int64(count), meter: meter,
                                                     copyStamp: rootStamp,
                                                     tooLarge: { self.isTooLarge(piece, bytes: count, attempt: $0, sizes) }) {
                    attempt += 1
                    let timeout = self.pieceTimeout(pieceBytes: Int64(count), connections: connections, meter: meter,
                                                    attempt: attempt, startKey: nil)
                    let url = self.companionAPIURL("upload/\(uploadID)", queryItems: [
                        URLQueryItem(name: "offset", value: String(pieceOffset)),
                    ])
                    var r = self.makeRequest(url: url, method: "PUT", timeout: timeout, rootStamp: rootStamp)
                    r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                    meter?.addHanded(Int64(count))
                    let pTok = meter?.beginPiece(size: count, timeout: timeout, connections: connections)
                    defer { if let pTok { meter?.endPiece(pTok) } }
                    return try await self.sendPiece(r, body: body, cut: piece, attempt: attempt, sizes)
                }
                meter?.add(Int64(count))
            } catch is PieceTooLarge {
                // The pieces have become smaller again: this range too is cut anew. It is always shorter than the one before.
                try await self.sendPieces([USBByteRanges.Span(start: pieceOffset, end: pieceOffset + Int64(count))], uploadID: uploadID,
                                          fd: fd, sizes: sizes, connections: connections, sent: sent,
                                          meter: meter, plan: plan, rootStamp: rootStamp)
            }
        })
    }

    /// Build 83 (NX083-01): the size of this copy's pieces, up to the plan's.
    private func pieceSizes(_ plan: NXTransferPlan, direction: String) -> NXPieceSizes {
        NXPieceSizes(top: plan.chunk, connections: plan.workers, fixed: false,
                     key: NXPieceMemory.key(peer: capabilities.peerID, link: activeLink, direction: direction))
    }

    /// Build 83 (NX083-01): the size of the next piece. NX083-03: the log gets it for the first piece and after a change.
    private func cutPiece(_ sizes: NXPieceSizes) -> NXPieceSizes.Cut {
        let cut = sizes.cut(onWiFi: piecesFitWiFi)
        if sizes.isNews(cut.size) { NXDiagnostics.shared.event("piece_size", bytes: Int64(cut.size), item: sizes.connections) }
        return cut
    }

    /// Build 83: the file has ended. The next one can start with its size, and the timing record names the size used last.
    private func endPieces(_ sizes: NXPieceSizes) {
        sizes.finish()
        NXRunFacts.shared.lastChunk(sizes.last)
    }

    /// Build 83 (NX083-01): sends one try of a piece. The time from its request to its answer says whether the size fits.
    private func sendPiece(_ req: URLRequest, body: Data, cut: NXPieceSizes.Cut, attempt: Int,
                           _ sizes: NXPieceSizes) async throws -> (Data, HTTPURLResponse) {
        let fits = piecesFitWiFi
        let sent = ProcessInfo.processInfo.systemUptime
        let answer = try await sendUploadChunk(req, body: body)
        if fits, (200...299).contains(answer.1.statusCode) {
            sizes.answered(cut, bytes: body.count, seconds: ProcessInfo.processInfo.systemUptime - sent, attempt: attempt)
        }
        return answer
    }

    /// Build 83 (NX083-01): a try got no answer in time. True when the piece is larger than the pieces cut now.
    private func isTooLarge(_ cut: NXPieceSizes.Cut, bytes: Int, attempt: Int, _ sizes: NXPieceSizes) -> Bool {
        let fits = piecesFitWiFi
        if fits { sizes.noAnswer(cut, attempt: attempt) }
        return sizes.isTooLarge(bytes, onWiFi: fits)
    }

    /// Build 75 review (FIX-07): the pieces of `missing`, `chunkSize` at most each, in order. `beforePiece`
    /// runs before every piece (a resumed upload switches back to the cable there). Build 83 (NX083-01): after it the size is
    /// asked for again, so every piece fits the route it goes over.
    static func walkPieces(_ missing: [USBByteRanges.Span], chunkSize: @autoclosure () -> Int,
                           check: () throws -> Void,
                           beforePiece: () async -> Void,
                           send: (_ offset: Int64, _ count: Int) async throws -> Void) async throws {
        for span in missing {
            var at = span.start
            while at < span.end {
                try check()
                await beforePiece()
                let count = Int(min(Int64(max(1, chunkSize())), span.end - at))
                try await send(at, count)
                at += Int64(count)
            }
        }
    }

    /// Build 75 review (FIX-07): runs a step that is safe to send again (a GET or HEAD, the PUT to a staging
    /// name, upload/init). When the route to a Companion broke, it waits for the cable or Wi-Fi to the same
    /// PC (`settle`) and sends the step again, at most `times` more. Cancel, a refusal, a plain server and
    /// any other error end it as before.
    static func againOnNewRoute<T>(times: Int = 2, hasRouter: Bool, meter: TransferMeter?,
                                   settle: () async throws -> Bool,
                                   _ step: () async throws -> T) async throws -> T {
        var left = times
        while true {
            do {
                return try await step()
            } catch {
                guard hasRouter, left > 0, mayResume(error), meter?.isCancelled != true, !Task.isCancelled else {
                    throw error
                }
                left -= 1
                guard try await settle() else { throw error }
            }
        }
    }

    private func againOnNewRoute<T>(meter: TransferMeter?, _ step: () async throws -> T) async throws -> T {
        try await leaveDeadCable(meter: meter)
        return try await Self.againOnNewRoute(hasRouter: router != nil, meter: meter,
                                              settle: { try await self.settleRoute(meter: meter, newRun: true) }, step)
    }

    /// After a lost commit answer: true when the Companion kept the upload with this digest. Throws
    /// `TransferUncertain` when it can't say, and the Companion's refusal when it refused.
    private func confirmCommit(uploadID: String, digest: String, size: Int64, commit: URLRequest,
                               meter: TransferMeter?, rootStamp: String? = nil) async throws -> Bool {
        let kept = try await Self.settleLostCommit(
            digest: digest, size: size,
            check: { try meter?.check() },
            status: {
                do { return try await self.uploadStatus(uploadID: uploadID, rootStamp: rootStamp) } catch {
                    if Self.mayResume(error) { _ = try? await self.settleRoute(meter: meter, expectedStamp: rootStamp) }
                    return nil
                }
            },
            recommit: {
                NXDiagnostics.shared.event("commit_requested", total: size)
                do {
                    let (data, http) = try await self.sendData(commit, refreshRoot: false)
                    try await self.checkHTTPForCopy(http, data: data, copyStamp: rootStamp ?? self.activeRootStamp)
                    guard let info = try? JSONDecoder().decode(CompanionUploadCommitJSON.self, from: data),
                          info.ok, info.size == size else { throw TransferUncertain() }
                    return true
                } catch {
                    guard Self.mayResume(error) else { throw error }
                    _ = try? await self.settleRoute(meter: meter, expectedStamp: rootStamp)
                    return nil
                }
            })
        if kept { NXDiagnostics.shared.event("commit_confirmed") }
        return kept
    }

    /// Build 75 review (FIX-06): what one look at the upload's status says after a lost commit answer.
    enum LostCommitStep: Equatable {
        /// Kept with our digest.
        case kept
        /// The Companion stopped the upload.
        case stopped
        /// Still hashing and saving: look again.
        case wait
        /// Every byte is there but the commit never arrived: send it again (it is idempotent).
        case recommit
        /// Anything else: the outcome can't be told.
        case unknown
    }

    static func lostCommitStep(_ status: CompanionUploadStatusJSON, digest: String, size: Int64) -> LostCommitStep {
        switch status.state {
        case "committed":
            return status.commit_sha256?.lowercased() == digest.lowercased() ? .kept : .unknown
        case "aborted":
            return .stopped
        case "committing":
            return .wait
        case "open":
            guard status.expected_size == size, status.received?.isComplete(size: size) == true else { return .unknown }
            return .recommit
        default:
            return .unknown
        }
    }

    /// Settles a commit whose answer was lost, from the upload's status: "committing" is waited on for up
    /// to `wait` (a large file takes a while to hash), Cancel is looked at between looks, and a commit that
    /// never arrived is sent again (at most twice). The file's bytes are never sent again.
    static func settleLostCommit(digest: String, size: Int64,
                                 poll: UInt64 = 1_500_000_000, wait: TimeInterval = 120,
                                 check: () throws -> Void,
                                 status: () async -> CompanionUploadStatusJSON?,
                                 recommit: () async throws -> Bool?) async throws -> Bool {
        let start = ProcessInfo.processInfo.systemUptime
        var unreachable = 0
        var resends = 0
        var first = true
        while true {
            if !first { try await Task.sleep(nanoseconds: poll) }
            first = false
            try check()
            try Task.checkCancellation()
            guard let look = await status() else {
                unreachable += 1
                if unreachable >= 4 { throw TransferUncertain() }
                continue
            }
            unreachable = 0
            switch lostCommitStep(look, digest: digest, size: size) {
            case .kept:
                return true
            case .stopped:
                throw ExplorerError("The PC didn't keep the file. It is still on this iPhone.", why: .checksumMismatch)
            case .wait:
                if ProcessInfo.processInfo.systemUptime - start >= wait { throw TransferUncertain() }
            case .recommit:
                guard resends < 2 else { throw TransferUncertain() }
                resends += 1
                if let kept = try await recommit() { return kept }
            case .unknown:
                throw TransferUncertain()
            }
        }
    }

    /// Reads `count` bytes at `offset` without moving the file position.
    static func preadPOSIX(fd: Int32, offset: Int64, count: Int) throws -> Data {
        var data = Data(count: count)
        let got = try data.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            var total = 0
            while total < count {
                let n = Darwin.pread(fd, base.advanced(by: total), count - total, off_t(offset) + off_t(total))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 { break }
                total += n
            }
            return total
        }
        guard got == count else { throw ExplorerError("The file on this iPhone got shorter during the upload.", why: .sourceChanged) }
        return data
    }
}

/// Build 83 (NX083-01): a piece got no answer in time and is larger than the pieces cut now. Only the copy itself sees this.
private struct PieceTooLarge: NXOwnError { var nxWord: String { "piece_too_large" } }

/// Build 75 (NX075-04): the starts of the byte ranges a download has written.
/// The pieces of a ranged download already in the `.part` file. B76-13: it also adds up their real
/// lengths, so a short last piece is never counted as a whole one. Build 83 (NX083-01): pieces have different sizes, so it
/// keeps the exact ranges and names the missing ones after a break.
final class RangeLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var starts = Set<Int64>()
    private var ranges = USBByteRanges()
    func insert(_ start: Int64, length: Int64) {
        lock.withLock {
            starts.insert(start)
            ranges.add(start, start + max(length, 0))
        }
    }
    /// The parts of a file of `size` bytes that aren't written yet.
    func missing(size: Int64) -> [USBByteRanges.Span] { lock.withLock { ranges.missing(size: size) } }
    func contains(_ start: Int64) -> Bool { lock.withLock { starts.contains(start) } }
    var count: Int { lock.withLock { starts.count } }
    /// The bytes written so far.
    var bytes: Int64 { lock.withLock { ranges.covered } }
}

/// Build 83, part 2 (3.6): tracks byte ranges already launched during an upload so resumed first-time
/// pieces are not counted as "Sent again".
private final class SentRanges: @unchecked Sendable {
    private let lock = NSLock()
    private var ranges = USBByteRanges()
    init(start: Int64, end: Int64) { ranges.add(start, end) }
    func record(offset: Int64, count: Int) -> Int64 {
        lock.withLock { ranges.recordSend(offset: offset, count: count) }
    }
}

private final class TaskBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    func get() -> T? { lock.withLock { value } }
    func clear() { lock.withLock { value = nil } }
}

// MARK: - LAN Bonjour WebDAV / Companion Discovery

struct DiscoveredWebDAVServer: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let serviceType: String
    let isCompanion: Bool
    let endpoint: NWEndpoint
    /// Build 85: which PC it says it is (`CompanionPeer.foundHint`). Nil from an older Companion.
    var hint: String? = nil

    /// Worth a try for the PC with this certificate.
    func mayBe(_ fingerprint: String) -> Bool { isCompanion && (hint == nil || hint == CompanionPeer.foundHint(fingerprint)) }

    /// Its name in the list. When another PC there has the same one, the short ID of a PC that is saved, or that it is new here.
    static func title(_ name: String, hint: String?, names: [String], saved: [SavedWebDAVServer]) -> String {
        guard names.filter({ $0.caseInsensitiveCompare(name) == .orderedSame }).count > 1, let hint else { return name }
        let known = saved.compactMap(\.pinnedCertSHA256).first { CompanionPeer.foundHint($0) == hint }
        return name + (known.map { " · ID " + NXShortID.of($0) } ?? " · not added yet")
    }

    var scheme: String { isCompanion || serviceType == "_webdavs._tcp" ? "https" : "http" }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

@MainActor
final class WebDAVDiscovery: ObservableObject {
    @Published private(set) var found: [DiscoveredWebDAVServer] = []
    @Published private(set) var searching = false
    private var browsers: [NWBrowser] = []
    private var scan = UUID()

    func start() {
        stop()
        #if DEBUG
        if let made = DebugScreens.foundServers { found = made; return }
        #endif
        searching = true
        let current = scan
        let services: [(String, Bool)] = [
            ("_newexplorer._tcp", true),
            ("_webdav._tcp", false),
            ("_webdavs._tcp", false),
        ]
        for (type, isComp) in services {
            let browser = NWBrowser(for: isComp ? .bonjourWithTXTRecord(type: type, domain: nil) : .bonjour(type: type, domain: nil), using: .tcp)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.scan == current else { return }
                    self.found.removeAll { $0.serviceType == type }
                    var seen = Set<String>()
                    for r in results {
                        var hint: String?
                        if case let .bonjour(record) = r.metadata { hint = record["id"] }
                        // Two PCs may have the same name. Their hints tell them apart.
                        if case let .service(name, _, _, _) = r.endpoint, seen.insert(name.lowercased() + "|" + (hint ?? "")).inserted {
                            self.found.append(DiscoveredWebDAVServer(
                                id: "\(type)|\(name)" + (hint.map { "|" + $0 } ?? ""),
                                name: name,
                                serviceType: type,
                                isCompanion: isComp,
                                endpoint: r.endpoint,
                                hint: hint
                            ))
                        }
                    }
                    self.found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                }
            }
            browser.start(queue: .main)
            browsers.append(browser)
        }
    }

    func stop() {
        scan = UUID()
        found.removeAll()
        for b in browsers { b.cancel() }
        browsers.removeAll()
        searching = false
    }

    private final class OnceResolver: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private let conn: NWConnection
        private let continuation: CheckedContinuation<String?, Never>

        init(conn: NWConnection, continuation: CheckedContinuation<String?, Never>) {
            self.conn = conn
            self.continuation = continuation
        }

        func finish(_ value: String?) {
            let shouldResume = lock.withLock { () -> Bool in
                guard !resumed else { return false }
                resumed = true
                return true
            }
            if shouldResume {
                conn.cancel()
                continuation.resume(returning: value)
            }
        }
    }

    static func resolveURL(for server: DiscoveredWebDAVServer) async -> String? {
        #if DEBUG
        if let made = DebugScreens.address(of: server) { return made }
        #endif
        let conn = NWConnection(to: server.endpoint, using: .tcp)
        // Build 85: when somebody else was faster, this one ends at once.
        return await withTaskCancellationHandler { await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let resolver = OnceResolver(conn: conn, continuation: continuation)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let endpoint = conn.currentPath?.remoteEndpoint,
                       case let .hostPort(host, port) = endpoint {
                        let scheme = server.scheme
                        let hostStr = "\(host)".split(separator: "%").first.map(String.init) ?? "\(host)"
                        let formatted = hostStr.contains(":") ? "[\(hostStr)]" : hostStr
                        resolver.finish("\(scheme)://\(formatted):\(port.rawValue)")
                    } else {
                        resolver.finish(nil)
                    }
                case .failed, .cancelled:
                    resolver.finish(nil)
                default:
                    break
                }
            }
            conn.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { resolver.finish(nil) }
        } } onCancel: { conn.cancel() }
    }
}

/// Build 81: the address that the password or token in a form is for. It still counts when the address field was emptied, so a
/// server that is tapped then doesn't get the password of another one.
struct SecretOwner: Equatable {
    /// The last address that stood in the form together with this secret.
    private var last = ""

    /// After every change in the form.
    mutating func note(address: String, secret: String) {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if secret.isEmpty { last = "" } else if !address.isEmpty { last = address }
    }
    /// What the form holds, or held before the field was emptied. Empty: the secret was typed before any address was there.
    func address(in field: String) -> String {
        let typed = field.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? last : typed
    }
}

// MARK: - Connect Sheet

struct WebDAVConnectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var saved = SavedWebDAVServers.shared
    @StateObject private var discovery = WebDAVDiscovery()

    // These four get their values in init. With Xcode 27 a value given here as well would win over a saved server's.
    @State private var urlString: String
    @State private var authKind: WebDAVAuthKind
    @State private var username: String
    @State private var displayName: String
    @State private var token = ""
    @State private var password = ""
    @State private var owner = SecretOwner()
    @State private var remember = true
    @State private var busy = false
    @State private var error: String?
    @State private var pendingCert: WebDAVCertificateChallenge?
    /// The try that the question about a certificate belongs to.
    @State private var asked: Attempt?
    @State private var connectTask: Task<Void, Never>?
    @State private var scanning = false
    @State private var scannedCode: CompanionPairingCode?

    /// Build 58: "Add a PC" (NewExplorer Companion: QR code, address and token only) or
    /// "WebDAV server" (any other WebDAV server: user name and password, or no sign-in).
    let pcMode: Bool
    let connected: (WebDAVSession) -> Void

    init(prefill: SavedWebDAVServer? = nil, pcMode: Bool = true, connected: @escaping (WebDAVSession) -> Void) {
        self.connected = connected
        self.pcMode = prefill?.isCompanion ?? pcMode
        _urlString = State(initialValue: prefill?.urlString ?? "")
        _authKind = State(initialValue: prefill?.authKind ?? (pcMode ? .token : .basic))
        _username = State(initialValue: prefill?.username ?? "")
        _displayName = State(initialValue: prefill?.displayName ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                if pcMode {
                    Section {
                        Button {
                            scanning = true
                        } label: {
                            Label("Scan QR code from PC", systemImage: "qrcode.viewfinder")
                        }
                        .disabled(busy)
                        .accessibilityIdentifier("webdav-scan-qr")
                    } footer: {
                        Text("The QR code is in NewExplorer Companion on the PC, in Settings under Pair over Wi-Fi. Scanning it fills in everything. Then tap Trust this PC on its page in My devices and approve it on the PC.")
                    }
                }

                if !savedHere.isEmpty {
                    Section(pcMode ? "Saved PCs" : "Saved WebDAV servers") {
                        ForEach(savedHere) { item in
                            Button {
                                applySaved(item)
                            } label: {
                                HStack {
                                    Image(systemName: item.isCompanion ? "bolt.horizontal.circle" : "globe")
                                        .foregroundStyle(item.isCompanion ? Seaglass.teal : .accentColor)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title).foregroundStyle(.primary)
                                        Text(item.urlString).font(.caption).foregroundStyle(Seaglass.grey)
                                    }
                                }
                            }
                            .swipeActions {
                                // Build 85: trust is ended on the PC's page first. Without its entry here nobody could do that.
                                if PCRow(server: item, title: item.title, record: TrustedPCs.shared.record(for: item)).ending == .remove {
                                    Button("Forget", role: .destructive) {
                                        TrustedPCs.shared.forget(item)
                                        saved.forget(item)
                                    }
                                }
                            }
                        }
                    }
                }

                Section(pcMode ? "Or type the PC's address" : "Server") {
                    TextField(pcMode ? "Address (e.g. https://192.168.1.50:8443)" : "URL (e.g. http://192.168.1.50:8088)", text: $urlString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("webdav-url-field")
                    TextField("Display name (optional)", text: $displayName)
                        .autocorrectionDisabled()
                }

                Section(pcMode ? "Pairing token" : "Sign-in") {
                    if !pcMode {
                        Picker("Method", selection: $authKind) {
                            ForEach(WebDAVAuthKind.allCases.filter { $0 != .token }) { kind in
                                Text(kind.title).tag(kind)
                            }
                        }
                    }
                    switch authKind {
                    case .token:
                        // Shown as typed: the token is on the PC's screen anyway, and it's easier to check.
                        // Lowercase and missing dashes are fine.
                        TextField("Companion pairing token (e.g. K7JK-8BAZ-577T)", text: $token)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                            .accessibilityIdentifier("webdav-token-field")
                        Text("The address and the pairing token are in NewExplorer Companion on the PC, in Settings under Pair over Wi-Fi.")
                            .font(.footnote).foregroundStyle(.secondary)
                    case .basic:
                        TextField("Username", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                    case .none:
                        Text("Connects without credentials (trusted local networks only).")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Toggle("Remember server in Keychain", isOn: $remember)
                }

                // Build 81: no Companion announces itself on the Wi-Fi yet, so "Add a PC" shows this only when it has something to say.
                if !pcMode || !foundHere.isEmpty || !WiFiStatus.shared.isOnWiFi {
                    Section(pcMode ? "PCs on this Wi-Fi" : "LAN discovery") {
                        if !WiFiStatus.shared.isOnWiFi {
                            Text(WiFiStatus.notOnWiFiMessage)
                                .font(.footnote).foregroundStyle(Seaglass.orange)
                        } else if foundHere.isEmpty {
                            HStack {
                                Text(discovery.searching ? "Looking on Wi-Fi…" : "Nothing found yet.")
                                    .font(.footnote).foregroundStyle(.secondary)
                                if discovery.searching { Spacer(); ProgressView().controlSize(.small) }
                            }
                        } else {
                            ForEach(foundHere) { item in
                                Button {
                                    Task {
                                        if let resolved = await WebDAVDiscovery.resolveURL(for: item) { applyFound(item, at: resolved) }
                                    }
                                } label: {
                                    Label(DiscoveredWebDAVServer.title(item.name, hint: item.hint, names: foundHere.map(\.name), saved: saved.all),
                                          systemImage: item.isCompanion ? "bolt.horizontal.circle" : "globe")
                                }
                            }
                        }
                    }
                }

                if let error {
                    Section {
                        Text(error).foregroundStyle(Seaglass.red).font(.callout)
                    }
                }

                Section {
                    Button {
                        startConnect(trustFingerprint: nil)
                    } label: {
                        HStack {
                            Spacer()
                            if busy { ProgressView().padding(.trailing, 6) }
                            Text(busy ? "Connecting…" : "Connect")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(busy || urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("webdav-connect-button")
                }
            }
            .onChange(of: [urlString, token + password], initial: true) { _, form in owner.note(address: form[0], secret: form[1]) }
            .navigationTitle(pcMode ? "Add a PC" : "WebDAV server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        connectTask?.cancel()
                        dismiss()
                    }
                }
            }
            .onAppear { discovery.start() }
            .onDisappear {
                discovery.stop()
                connectTask?.cancel()
            }
            .sheet(isPresented: $scanning, onDismiss: connectScannedCode) {
                CompanionQRScanSheet { code in scannedCode = code }
            }
            .accentOnEveryPage()
            .alert(
                pendingCert?.isMismatch == true ? "HTTPS certificate changed!" : "Trust self-signed HTTPS certificate?",
                isPresented: Binding(get: { pendingCert != nil }, set: { if !$0 { pendingCert = nil } }),
                presenting: pendingCert
            ) { cert in
                Button("Trust and connect", role: cert.isMismatch ? .destructive : nil) {
                    let fp = cert.fingerprint
                    pendingCert = nil
                    if let asked { connect(asked, trustFingerprint: fp) }
                }
                Button("Cancel", role: .cancel) { pendingCert = nil }
            } message: { cert in
                Text("\(cert.host):\(String(cert.port))\nSHA-256:\n\(cert.fingerprint)\n\nVerify this fingerprint on the server before sending credentials.")
            }
            .questionWords()
        }
    }

    /// The saved servers of this sheet's kind.
    private var savedHere: [SavedWebDAVServer] { saved.all.filter { $0.isCompanion == pcMode } }

    /// What LAN discovery found, of this sheet's kind.
    private var foundHere: [DiscoveredWebDAVServer] { discovery.found.filter { $0.isCompanion == pcMode } }

    // A scanned code carries everything: the address, the token and the certificate to trust.
    private func connectScannedCode() {
        guard let code = scannedCode else { return }
        scannedCode = nil
        urlString = code.url
        authKind = .token
        token = code.token
        if displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { displayName = code.pcName }
        remember = true
        startConnect(trustFingerprint: code.fingerprint)
    }

    private func applySaved(_ item: SavedWebDAVServer) {
        urlString = item.urlString
        authKind = item.authKind
        username = item.username
        displayName = item.displayName ?? ""
        // Empty first: the password of the server before must not go to this one when its own isn't on the iPhone any more.
        token = ""
        password = ""
        if let stored = saved.savedAuth(for: item) {
            switch stored {
            case .none: break
            case let .token(t): token = t
            case let .basic(_, p): password = p
            }
        }
    }

    /// A tap on a server that was found on this Wi-Fi. A password or token in the form that was typed for another address stays
    /// away from it.
    private func applyFound(_ item: DiscoveredWebDAVServer, at address: String) {
        if item.isCompanion { authKind = .token }
        let typed = owner.address(in: urlString)
        guard !typed.isEmpty, !WebDAVSession.isSameAddress(typed, address) else {
            if urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { urlString = address }
            if displayName.isEmpty { displayName = item.name }
            return
        }
        urlString = address
        displayName = item.name
        token = ""
        password = ""
        switch authKind {
        case .none: error = nil
        case .token: error = "Enter the pairing token of \(item.name), or scan its QR code."
        case .basic: error = "Enter the password for \(item.name)."
        }
    }

    private func buildAuth() -> WebDAVAuth {
        switch authKind {
        case .none: return .none
        case .token: return .token(CompanionPairingCode.normalizedToken(token))
        case .basic: return .basic(username: username.trimmingCharacters(in: .whitespacesAndNewlines), password: password)
        }
    }

    /// What a try began with. "Trust and connect" goes on with exactly this server and its own password or token, also when
    /// another server was tapped meanwhile.
    private struct Attempt {
        let url: String
        let auth: WebDAVAuth
        let name: String
        let remember: Bool
    }

    private func startConnect(trustFingerprint: String?) {
        connect(Attempt(url: urlString, auth: buildAuth(), name: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                        remember: remember), trustFingerprint: trustFingerprint)
    }

    private func connect(_ attempt: Attempt, trustFingerprint: String?) {
        error = nil
        busy = true
        let currentURL = attempt.url
        let auth = attempt.auth
        let customName = attempt.name
        let existingPin = saved.all.first {
            $0.urlString.caseInsensitiveCompare(currentURL.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
        }?.pinnedCertSHA256
        let pin = trustFingerprint ?? existingPin
        // B76-03: a PC this iPhone is paired with opens its folder with this iPhone's own grant; the
        // password typed here is what gets saved.
        let grant = auth.kind == .token ? pin.flatMap { TrustedPCGrants.shared.grant(for: $0) } : nil
        let connectAuth: WebDAVAuth = grant.map { .token($0) } ?? auth

        connectTask = NXDiagnostics.asOne { Task {
            defer { busy = false }
            do {
                let session = try await WebDAVSession.connect(
                    url: currentURL,
                    link: .wifi,
                    auth: connectAuth,
                    pinnedCertSHA256: pin,
                    displayName: customName.isEmpty ? nil : customName
                )
                if attempt.remember {
                    // Saved over plain HTTP before the Companion moved Wi-Fi to HTTPS: keep only the new address.
                    if let typed = try? WebDAVSession.canonicalBaseURL(currentURL).string,
                       typed.caseInsensitiveCompare(session.baseURLString) != .orderedSame {
                        for old in saved.all where old.urlString.caseInsensitiveCompare(typed) == .orderedSame {
                            saved.forget(old)
                        }
                    }
                    let record = SavedWebDAVServer(
                        urlString: session.baseURLString,
                        authKind: auth.kind,
                        username: auth.username,
                        displayName: customName.isEmpty ? session.displayName : customName,
                        pinnedCertSHA256: pin,
                        isCompanion: session.capabilities.isCompanion
                    )
                    saved.rememberConnection(record, auth: auth)
                    // Build 76 (NX076-09): a PC added here is not trusted by that alone (Build 58 trusted it);
                    // "Trust this PC" on its page in My devices asks, and someone approves it on the PC.
                    if PhoneWiFiLinkTarget.eligible(record) {
                        USBSettings.shared.wifiLinkServerID = record.id
                    }
                }
                connected(session)
                dismiss()
            } catch let cert as WebDAVCertificateChallenge {
                if cert.isMismatch { NXProblem.note(cert, doing: .connect, at: .pc(.wifi)) }
                asked = attempt
                pendingCert = cert
            } catch {
                if !Task.isCancelled {
                    self.error = NXProblem.text(error, as: WiFiStatus.explain(error), doing: .connect,
                                                at: pin == nil ? NXPlace(.webdav) : .pc(.wifi))
                }
            }
        } }
    }
}
