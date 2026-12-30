import CryptoKit
import Foundation
import Network
import Security
import UIKit

// MARK: - "Let my PC browse over Wi-Fi"
//
// NewExplorer's server for the PC listens only on this iPhone's loopback (127.0.0.1), which the PC
// normally reaches through the USB cable. Over Wi-Fi the iPhone dials out instead: it keeps a few
// HTTPS connections open to NewExplorer Companion on the PC (`POST /_nx/v1/phone-tunnel`, with the
// Companion's token, and only to the certificate saved when the PC was added). When the PC's
// dashboard needs the iPhone, it sends "G" on one of them; the iPhone connects that connection to
// its own loopback server, answers "K", and passes the bytes through unchanged. Nothing listens on
// Wi-Fi. The PC needs the pairing PIN, unless both sides approved a pairing (build 76): the PC then
// sends that pairing's key in place of the PIN. The link itself carries no key.

/// Where the Wi-Fi link goes: a NewExplorer Companion saved in NewExplorer over https.
struct PhoneWiFiLinkTarget: Sendable, Equatable {
    var host: String
    var port: UInt16
    var token: String
    /// SHA-256 of the PC's certificate, as saved when it was added ("AB:CD:…").
    var pinnedSHA256: String
    var pcName: String
    /// Plain TCP, for tests against this iPhone's own loopback only.
    var plainLoopbackForTests = false

    /// The saved Companions the link can use: https, a token, and a saved certificate.
    static func eligible(_ server: SavedWebDAVServer) -> Bool {
        guard server.isCompanion, server.authKind == .token,
              let url = URL(string: server.urlString), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false,
              let pin = server.pinnedCertSHA256, !pin.isEmpty else { return false }
        return true
    }

    init(host: String, port: UInt16, token: String, pinnedSHA256: String, pcName: String, plainLoopbackForTests: Bool = false) {
        self.host = host
        self.port = port
        self.token = token
        self.pinnedSHA256 = pinnedSHA256.uppercased()
        self.pcName = pcName
        self.plainLoopbackForTests = plainLoopbackForTests
    }

    init?(server: SavedWebDAVServer, token: String) {
        guard Self.eligible(server), let url = URL(string: server.urlString), let host = url.host else { return nil }
        self.init(host: host, port: UInt16(url.port ?? 443), token: token,
                  pinnedSHA256: server.pinnedCertSHA256 ?? "", pcName: server.title)
    }
}

/// This iPhone, as the PC shows it.
struct PhoneWiFiLinkIdentity: Sendable, Equatable {
    var id: String
    var name: String
    var version: String

    @MainActor
    static func current(defaults: UserDefaults = .standard) -> PhoneWiFiLinkIdentity {
        let key = "wifiLinkPhoneID.v1"
        let id: String
        if let saved = defaults.string(forKey: key), !saved.isEmpty {
            id = saved
        } else {
            id = UUID().uuidString
            defaults.set(id, forKey: key)
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return PhoneWiFiLinkIdentity(id: id, name: UIDevice.current.name, version: version)
    }
}

enum PhoneWiFiLinkState: Sendable, Equatable {
    case off
    case connecting
    /// Connections open to the PC right now: waiting ones plus ones serving a request.
    case ready(Int)
    case failed(String)
}

/// Keeps `slots` connections waiting at the PC and serves each one when the PC asks.
final class PhoneWiFiLink: @unchecked Sendable {
    /// Enough waiting connections for a page of photo thumbnails (the PC loads 6 at a time).
    static let defaultSlots = 8

    let target: PhoneWiFiLinkTarget
    private let identity: PhoneWiFiLinkIdentity
    private let localPort: UInt16
    private let slots: Int
    private let canServe: @Sendable () -> Bool
    private let onLocalFailure: @Sendable () -> Void
    private let onState: @Sendable (PhoneWiFiLinkState) -> Void
    /// Build 76 (NX076-09): the PC turned the link away because of this iPhone's pairing: "paused"
    /// (Disconnect on the PC) or "check" (ask the PC how the pairing stands).
    private let onPairing: (@Sendable (String) -> Void)?
    private let queue = DispatchQueue(label: "newexplorer.wifi-link")

    // Touched only on `queue`.
    private var stopped = false
    private var waiting = Set<Int>()
    /// Connections the PC is using for a request right now.
    private var busy = Set<Int>()
    private var connections: [Int: [NWConnection]] = [:]
    /// Build 75: how many directions of each exchange have ended (2 = done).
    private var endedDirections: [Int: Int] = [:]
    private var nextID = 0
    /// Build 75 (NX075-08): which lane each connection belongs to, so a pause can give the lane back later.
    private var laneOf: [Int: Int] = [:]
    /// Build 75 (NX075-08, F-14): in the background with nothing to send, no connection waits at the PC and
    /// no lane reconnects; the lanes that would have opened open again on `resume()`.
    private var paused = false
    private var pausedLanes = Set<Int>()
    /// Build 75 review (FIX-08): goes up on every pause and resume. A lane's open timer carries the value it
    /// was set with, so a timer set before a pause or a resume does nothing when it fires; the lane is opened
    /// by `resume()` instead, and never twice.
    private var pauseGeneration = 0
    private var failures = 0
    /// Build 76 (NX076-09): the PC said Disconnect. No lane opens again until the link is started anew.
    private var heldByPC = false
    private var lastState: PhoneWiFiLinkState = .off
    /// Pending switch away from `.ready` when every connection closed at once (build 56).
    private var leaveReady: DispatchWorkItem?
    private var pendingLeave: PhoneWiFiLinkState?
    /// How long the state stays `.ready` with no connection open. The PC closes unused connections
    /// after 50 seconds, all at about the same time, and the lanes replace them within a second, so
    /// the status doesn't blink to "Connecting…" each time.
    static let reconnectGrace: TimeInterval = 5

    init(target: PhoneWiFiLinkTarget, identity: PhoneWiFiLinkIdentity, localPort: UInt16,
         slots: Int = PhoneWiFiLink.defaultSlots,
         onPairing: (@Sendable (String) -> Void)? = nil,
         canServe: @escaping @Sendable () -> Bool = { true },
         onLocalFailure: @escaping @Sendable () -> Void = {},
         onState: @escaping @Sendable (PhoneWiFiLinkState) -> Void) {
        self.target = target
        self.identity = identity
        self.localPort = localPort
        self.slots = max(1, slots)
        self.onPairing = onPairing
        self.canServe = canServe
        self.onLocalFailure = onLocalFailure
        self.onState = onState
    }

    func start() {
        queue.async {
            self.publish(.connecting)
            for lane in 0..<self.slots {
                self.open(lane: lane, after: Double(lane) * 0.1)
            }
        }
    }

    /// Build 76 review (B76-10): the PC said Disconnect and this link opens nothing more. Read from the main actor
    /// so the link can be started anew once the PC says Connect.
    var isHeldByPC: Bool { queue.sync { heldByPC } }

    func stop() {
        queue.async {
            self.stopped = true
            self.leaveReady?.cancel()
            self.leaveReady = nil
            for list in self.connections.values { list.forEach { $0.stateUpdateHandler = nil; $0.cancel() } }
            self.connections.removeAll()
            self.endedDirections.removeAll()
            self.laneOf.removeAll()
            self.pausedLanes.removeAll()
            self.waiting.removeAll()
            self.busy.removeAll()
            self.lastState = .off
            self.onState(.off)
        }
    }

    /// Build 75 (NX075-08, F-14): the app went to the background with no transfer running. The connections
    /// waiting at the PC close and no lane reconnects, so the iPhone isn't kept busy retrying; a connection
    /// already serving the PC finishes first.
    func pause() {
        queue.async {
            guard !self.stopped, !self.paused else { return }
            self.paused = true
            self.pauseGeneration += 1
            // Build 75 review (FIX-08): every connection that isn't serving the PC closes, the ones still being
            // made included, and every lane is given back. Each lane has exactly one such connection or open
            // timer (a busy connection's lane already opened its replacement), so all lanes open again on resume.
            self.retireIdle()
            NXDiagnostics.shared.event("wifi_paused", item: self.pausedLanes.count)
        }
    }

    private func retireIdle() {
        leaveReady?.cancel()
        leaveReady = nil
        pendingLeave = nil
        for id in Array(connections.keys) where !busy.contains(id) {
            connections[id]?.forEach { $0.stateUpdateHandler = nil; $0.cancel() }
            connections[id] = nil
            endedDirections[id] = nil
            laneOf[id] = nil
        }
        waiting.removeAll()
        pausedLanes = Set(0..<slots)
        if busy.isEmpty { publish(.connecting) }
    }

    /// A transfer can keep the link unpaused through sleep. Renew just the
    /// idle lanes in that case, leaving every in-flight exchange alone.
    func resume(refreshIdle: Bool = false) {
        queue.async {
            guard !self.stopped, !self.heldByPC, self.paused || refreshIdle else { return }
            if !self.paused { self.retireIdle() }
            self.paused = false
            self.pauseGeneration += 1
            self.failures = 0
            let lanes = self.pausedLanes.sorted()
            self.pausedLanes.removeAll()
            NXDiagnostics.shared.event("wifi_resumed", item: lanes.count)
            for (index, lane) in lanes.enumerated() { self.open(lane: lane, after: Double(index) * 0.1) }
        }
    }

    /// Whether the link is paused (for tests).
    func isPaused() -> Bool { queue.sync { paused } }

    /// Connections that aren't serving the PC: waiting at it or still being made (for tests). Never more than `slots`.
    func laneConnectionCount() -> Int { queue.sync { connections.keys.filter { !busy.contains($0) }.count } }

    // MARK: Request

    /// The request that leaves a connection at the PC. The name is percent-encoded, since it can hold any character.
    static func tunnelRequest(target: PhoneWiFiLinkTarget, identity: PhoneWiFiLinkIdentity) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let enc: (String) -> String = { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        let hostHeader = target.host.contains(":") ? "[\(target.host)]:\(target.port)" : "\(target.host):\(target.port)"
        let text = "POST /_nx/v1/phone-tunnel HTTP/1.1\r\n"
            + "Host: \(hostHeader)\r\n"
            + "Authorization: Bearer \(target.token)\r\n"
            + "X-NX-Phone-Id: \(enc(identity.id))\r\n"
            + "X-NX-Phone-Name: \(enc(identity.name))\r\n"
            + "X-NX-Phone-Version: \(enc(identity.version))\r\n"
            + "X-NX-Phone-System: ios\r\n"
            + "Content-Length: 0\r\n\r\n"
        return Data(text.utf8)
    }

    /// SHA-256 of a certificate in the "AB:CD:…" form NewExplorer saves.
    static func fingerprint(of der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Build 76 (NX076-09): why the PC turned the link away for this iPhone's pairing (`X-NX-Pairing`),
    /// "paused" or "check", from the answer's head. Nil when it didn't say.
    static func pairingHold(ofHead head: Data) -> String? {
        guard let text = String(data: head, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "x-nx-pairing" else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces).lowercased()
            return value == "paused" || value == "check" ? value : nil
        }
        return nil
    }

    /// The PC's answer, from its status line: 200 to wait for "G", anything else is an error.
    static func status(ofHead head: Data) -> Int? {
        guard let line = String(data: head.prefix(64), encoding: .utf8)?.split(separator: "\r\n").first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1.") else { return nil }
        return Int(parts[1])
    }

    // MARK: Connections
    //
    // Each of the `slots` lanes keeps one connection waiting at the PC. When the PC uses it, the lane
    // opens the next one at once, and the used connection carries its exchange until it ends.

    private func parameters() -> NWParameters {
        if target.plainLoopbackForTests, target.host == "127.0.0.1" {
            return .tcp
        }
        let tls = NWProtocolTLS.Options()
        let pinned = target.pinnedSHA256
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate], let leaf = chain.first else {
                complete(false)
                return
            }
            // Only the certificate saved when this PC was added; nothing else is trusted.
            complete(Self.fingerprint(of: SecCertificateCopyData(leaf) as Data) == pinned)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        return NWParameters(tls: tls, tcp: tcp)
    }

    private func open(lane: Int, after delay: Double) {
        let generation = pauseGeneration
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            guard !self.stopped, !self.heldByPC, let port = NWEndpoint.Port(rawValue: self.target.port) else { return }
            // Set before a pause or a resume: that pause gave the lane back and the resume opens it.
            guard generation == self.pauseGeneration else { return }
            if self.paused {
                self.pausedLanes.insert(lane)
                return
            }
            self.nextID += 1
            let id = self.nextID
            self.laneOf[id] = lane
            let conn = NWConnection(host: NWEndpoint.Host(self.target.host), port: port, using: self.parameters())
            self.connections[id] = [conn]
            conn.stateUpdateHandler = { [weak self] state in
                guard let self, self.connections[id] != nil, !self.busy.contains(id) else { return }
                switch state {
                case .ready:
                    conn.send(content: Self.tunnelRequest(target: self.target, identity: self.identity),
                              completion: .contentProcessed { _ in })
                    self.readHead(lane: lane, id: id, conn: conn, head: Data())
                case let .failed(error), let .waiting(error):
                    // .waiting: no route (Wi-Fi off, PC away); try again later instead of waiting forever.
                    // A certificate that doesn't match won't fix itself soon, so that waits longer.
                    var badCertificate = false
                    if case .tls = error { badCertificate = true }
                    self.retry(lane: lane, id: id, reason: Self.describe(error), slow: badCertificate)
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
            // A half-open TCP connection or an incomplete tunnel response may
            // never report .failed. Never time out a parked or busy exchange.
            self.queue.asyncAfter(deadline: .now() + 12) { [weak self] in
                guard let self, self.connections[id] != nil, !self.waiting.contains(id),
                      !self.busy.contains(id) else { return }
                NXDiagnostics.shared.event("tunnel_open_timeout")
                self.retry(lane: lane, id: id, reason: nil)
            }
        }
    }

    private func readHead(lane: Int, id: Int, conn: NWConnection, head: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] data, _, done, error in
            // Build 75 review (FIX-08): a connection closed by a pause reports an error here; it opens nothing.
            guard let self, !self.stopped, self.connections[id] != nil else { return }
            var head = head
            if let data { head.append(data) }
            guard let end = head.range(of: Data("\r\n\r\n".utf8)) else {
                if done || error != nil || head.count > 8192 {
                    self.retry(lane: lane, id: id, reason: nil)
                } else {
                    self.readHead(lane: lane, id: id, conn: conn, head: head)
                }
                return
            }
            let code = Self.status(ofHead: head) ?? 0
            if code == 403, let hold = Self.pairingHold(ofHead: head) {
                self.onPairing?(hold)
                if hold == "paused" {
                    // Disconnect on the PC: stop here, with no reconnect, until the link is started again.
                    self.heldByPC = true
                    self.drop(id: id)
                    self.queue.async {
                        if self.openCount == 0 {
                            self.settle(.failed("Disconnected on the PC. Choose Connect for this iPhone in NewExplorer Companion, then open PC Connection here."))
                        }
                    }
                    return
                }
                self.retry(lane: lane, id: id, reason: "The PC is checking this iPhone's pairing.", slow: true)
                return
            }
            guard code == 200 else {
                let reason = code == 401 ? "The PC didn't accept this iPhone's saved token. Add the PC again in NewExplorer."
                    : "NewExplorer Companion on the PC is too old for Wi-Fi browsing. Update it to 1.0.50 or later."
                self.retry(lane: lane, id: id, reason: reason, slow: true)
                return
            }
            self.failures = 0
            // Paused while this connection was being made: it doesn't wait at the PC.
            if self.paused {
                self.pausedLanes.insert(lane)
                self.drop(id: id)
                return
            }
            self.waiting.insert(id)
            self.publishReady()
            self.waitForGo(lane: lane, id: id, conn: conn, early: Data(head[end.upperBound...]))
        }
    }

    private func waitForGo(lane: Int, id: Int, conn: NWConnection, early: Data) {
        if let first = early.first {
            serve(lane: lane, id: id, tunnel: conn, go: first)
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] data, _, _, _ in
            // Build 75 review (FIX-08): a connection closed by a pause ends here without opening another.
            guard let self, !self.stopped, self.connections[id] != nil else { return }
            guard let first = data?.first else {
                // The PC closed a connection it didn't need (it closes unused ones after a while).
                self.drop(id: id)
                self.open(lane: lane, after: 0.2)
                return
            }
            self.serve(lane: lane, id: id, tunnel: conn, go: first)
        }
    }

    private func serve(lane: Int, id: Int, tunnel: NWConnection, go: UInt8) {
        waiting.remove(id)
        // A connection serving the PC still counts as connected, so the state doesn't flicker
        // to .connecting while every waiting connection is busy (build 55).
        busy.insert(id)
        publishReady()
        // The PC always gets a fresh waiting connection.
        open(lane: lane, after: 0)
        guard go == UInt8(ascii: "G"), let port = NWEndpoint.Port(rawValue: localPort) else {
            drop(id: id)
            return
        }
        guard canServe() else {
            tunnel.send(content: Data("N".utf8), completion: .contentProcessed { [weak self] _ in self?.drop(id: id) })
            return
        }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 3 // Finish the local dial within Companion's four-second handshake.
        let local = NWConnection(host: "127.0.0.1", port: port, using: NWParameters(tls: nil, tcp: tcp))
        connections[id] = [tunnel, local]
        var answered = false
        local.stateUpdateHandler = { [weak self] state in
            guard let self, !answered, self.connections[id] != nil else { return }
            switch state {
            case .ready where self.canServe():
                answered = true
                tunnel.send(content: Data("K".utf8), completion: .contentProcessed { _ in })
                self.pipe(id: id, from: tunnel, to: local, endsExchange: false)
                self.pipe(id: id, from: local, to: tunnel, endsExchange: true)
            case .ready, .failed, .waiting:
                answered = true
                NXDiagnostics.shared.event("tunnel_local_failed")
                self.onLocalFailure()
                tunnel.send(content: Data("N".utf8), completion: .contentProcessed { [weak self] _ in self?.drop(id: id) })
            default:
                break
            }
        }
        local.start(queue: queue)
    }

    /// Passes bytes one way. The iPhone's answer ending (`endsExchange`) ends the whole exchange.
    private func pipe(id: Int, from: NWConnection, to: NWConnection, endsExchange: Bool) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            let over = done || error != nil
            // Build 75 review (MED-09): an error ends the exchange at once; nothing more is passed either way.
            if error != nil, data?.isEmpty ?? true {
                self.drop(id: id)
                return
            }
            guard let data, !data.isEmpty else {
                if over {
                    self.closeWrite(id: id, to: to, endsExchange: endsExchange || error != nil)
                } else {
                    self.pipe(id: id, from: from, to: to, endsExchange: endsExchange)
                }
                return
            }
            to.send(content: data, completion: .contentProcessed { [weak self] sendError in
                guard let self else { return }
                if sendError != nil || error != nil {
                    self.drop(id: id)
                } else if over {
                    self.closeWrite(id: id, to: to, endsExchange: endsExchange)
                } else {
                    self.pipe(id: id, from: from, to: to, endsExchange: endsExchange)
                }
            })
        }
    }

    /// Build 75 (NX075-02, F-07): closes one direction only. Before, the iPhone's answer ending cancelled
    /// both connections at once, which could cut off bytes still on their way to the PC. Now the exchange
    /// ends when both directions have ended, or `postFinDrain` after the iPhone's answer ended, so the
    /// PC has time to take the last bytes. An error still ends it at once.
    private func closeWrite(id: Int, to: NWConnection, endsExchange: Bool) {
        to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            guard error == nil, self.connections[id] != nil else {
                self.drop(id: id)
                return
            }
            let ended = (self.endedDirections[id] ?? 0) + 1
            self.endedDirections[id] = ended
            if ended >= 2 {
                self.drop(id: id)
            } else if endsExchange {
                self.queue.asyncAfter(deadline: .now() + Self.postFinDrain) { [weak self] in
                    guard let self, self.connections[id] != nil else { return }
                    self.drop(id: id)
                }
            }
        })
    }

    /// How long the PC gets to finish after the iPhone's answer ended.
    static let postFinDrain: TimeInterval = 2

    /// All callbacks run on the link queue. Retire the ID before scheduling a
    /// replacement, so a queued EOF, timeout or state change cannot replace it twice.
    private func drop(id: Int) {
        let wasWaiting = waiting.remove(id) != nil
        let wasBusy = busy.remove(id) != nil
        connections.removeValue(forKey: id)?.forEach { $0.stateUpdateHandler = nil; $0.cancel() }
        endedDirections[id] = nil
        laneOf[id] = nil
        if wasWaiting || wasBusy { publishReady() }
    }

    // MARK: State

    private func retry(lane: Int, id: Int, reason: String?, slow: Bool = false) {
        guard !stopped, connections[id] != nil, !busy.contains(id) else { return }
        drop(id: id)
        failures += 1
        // Build 85: only the first of a row, because a PC that is off is tried again and again.
        if let reason, failures == 1 { _ = NXProblem.hint(reason, doing: .wifiLink, at: .pc(.wifi), why: .cantConnect) }
        queue.async {
            if self.openCount == 0 {
                self.settle(reason.map { .failed($0) } ?? .connecting)
            }
        }
        let delay = slow ? 30 : min(15, 1.5 * Double(min(failures, 10)))
        open(lane: lane, after: delay)
    }

    /// Waiting connections plus connections serving a request.
    private var openCount: Int { waiting.count + busy.count }

    private func publishReady() {
        if openCount == 0 {
            settle(.connecting)
        } else {
            leaveReady?.cancel()
            leaveReady = nil
            pendingLeave = nil
            publish(.ready(openCount))
        }
    }

    /// Leaves `.ready` only if no connection comes back within `reconnectGrace`; then shows `state`
    /// (the real error, or "Connecting…"). From any other state it shows `state` at once.
    private func settle(_ state: PhoneWiFiLinkState) {
        guard case .ready = lastState else {
            publish(state)
            return
        }
        // The newest reason wins, but the wait isn't started over, so a real failure still shows.
        if case .failed = state { pendingLeave = state } else if pendingLeave == nil { pendingLeave = state }
        guard leaveReady == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.leaveReady = nil
            let next = self.pendingLeave ?? .connecting
            self.pendingLeave = nil
            guard !self.stopped, self.openCount == 0 else { return }
            self.publish(next)
        }
        leaveReady = work
        queue.asyncAfter(deadline: .now() + Self.reconnectGrace, execute: work)
    }

    private func publish(_ state: PhoneWiFiLinkState) {
        guard !stopped, state != lastState else { return }
        // Ready stays ready while the number of open connections changes, so the screen doesn't redraw.
        if case .ready = lastState, case .ready = state { return }
        // A failure message stays until a connection succeeds.
        if case .failed = lastState, state == .connecting { return }
        switch state {
        case .off: NXDiagnostics.shared.event("wifi_off")
        case .connecting: NXDiagnostics.shared.event("wifi_connecting")
        case .ready: NXDiagnostics.shared.event("wifi_ready")
        case .failed: NXDiagnostics.shared.event("wifi_failed", item: failures)
        }
        lastState = state
        onState(state)
    }

    /// How many connections wait at the PC (for tests).
    func waitingCount() -> Int { queue.sync { waiting.count } }

    static func describe(_ error: NWError) -> String {
        if case .tls = error {
            return "The PC's certificate doesn't match the one saved in NewExplorer, so nothing was sent."
        }
        return "Can't reach the PC over Wi-Fi. Check that both are on the same network and NewExplorer Companion has Share over Wi-Fi on."
    }
}
