import Combine
import Foundation

// Build 87: one PC is one device, whatever way it is connected. An SMB share, an SFTP server or a WebDAV server on a PC of the list stands on
// the page of that PC, beside Cable, Wi-Fi and Away. Here stands only which one belongs to which PC. Passwords, keys, shares and favorites
// stay where they are, and nothing of them changes.

/// A server that is saved in the app and isn't a PC with NewExplorer Companion.
enum SavedServer: Identifiable, Equatable {
    case share(SavedShare), sftp(SavedSFTPServer), webdav(SavedWebDAVServer)

    var id: String {
        switch self {
        case let .share(one): return Self.id(one)
        case let .sftp(one): return Self.id(one)
        case let .webdav(one): return Self.id(one)
        }
    }
    static func id(_ one: SavedShare) -> String { "smb:" + one.id }
    static func id(_ one: SavedSFTPServer) -> String { "sftp:" + one.id }
    static func id(_ one: SavedWebDAVServer) -> String { "webdav:" + one.id }

    var kind: String {
        switch self {
        case .share: return "SMB"
        case .sftp: return "SFTP"
        case .webdav: return "WebDAV"
        }
    }
    var symbol: String {
        switch self {
        case .share: return "externaldrive.connected.to.line.below"
        case .sftp: return "server.rack"
        case .webdav: return "globe"
        }
    }
    var host: String {
        switch self {
        case let .share(one): return one.host
        case let .sftp(one): return one.host
        case let .webdav(one): return URL(string: one.urlString)?.host ?? one.urlString
        }
    }
    /// The name that came with it, a PC's own one for example.
    var name: String? {
        let name: String?
        switch self {
        case let .share(one): name = one.name
        case let .sftp(one): name = one.displayName
        case let .webdav(one): name = one.displayName
        }
        return name.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
    }
    private var user: String {
        switch self {
        case let .share(one): return one.user
        case let .sftp(one): return one.port == 22 ? one.user : "\(one.user), port \(one.port)"
        case let .webdav(one): return one.username
        }
    }
    /// What no other device can show: the key of an SFTP server, the certificate of a WebDAV server. SMB shows nothing of that kind.
    var key: String? {
        switch self {
        case .share: return nil
        case let .sftp(one): return one.fingerprint.isEmpty ? nil : one.fingerprint
        case let .webdav(one): return CompanionPeer.normalized(one.pinnedCertSHA256)
        }
    }

    /// For its row: no user name and no "@".
    var shortName: String {
        let name = self.name.flatMap { $0.contains("@") ? nil : $0 }
        if case let .share(one) = self { return Self.bare(name ?? one.host) + "/" + one.share }
        return name ?? Self.bare(host)
    }
    /// On the page of its PC, beside "Cable" and "Wi-Fi".
    var wayName: String {
        if case let .share(one) = self { return "SMB · " + one.share }
        return kind
    }
    /// Two rows that read the same say the user too.
    func line(beside all: [SavedServer]) -> String {
        let twins = all.filter { $0.kind == kind && $0.shortName.caseInsensitiveCompare(shortName) == .orderedSame }
        return twins.count > 1 && !user.isEmpty ? kind + " · " + user : kind
    }

    /// A name without what a home network puts behind it. An address stays as it is.
    static func bare(_ host: String) -> String {
        var name = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasSuffix(".") { name.removeLast() }
        for end in [".local", ".lan", ".home", ".home.arpa", ".internal", ".fritz.box"] where name.lowercased().hasSuffix(end) && name.count > end.count {
            return String(name.dropLast(end.count))
        }
        return name
    }

    /// The saved server that is open there. Nil for a PC with its Companion, and for one that isn't saved.
    @MainActor static func of(_ location: Location) -> SavedServer? {
        switch location {
        case let .share(server, _): return SavedShares.shared.match(server).map(SavedServer.share)
        case let .sftp(session, _): return SavedSFTPServers.shared.match(session).map(SavedServer.sftp)
        case let .webdav(session, _):
            guard !session.capabilities.isCompanion else { return nil }
            return SavedWebDAVServers.shared.match(session).flatMap { $0.isCompanion ? nil : .webdav($0) }
        default: return nil
        }
    }
    @MainActor static var all: [SavedServer] {
        SavedShares.shared.all.map(SavedServer.share) + SavedSFTPServers.shared.all.map(SavedServer.sftp)
            + SavedWebDAVServers.shared.all.filter { !$0.isCompanion }.map(SavedServer.webdav)
    }
}

@MainActor
final class ServersOnPCs: ObservableObject {
    /// What is known of a PC in the list.
    struct PC: Equatable {
        /// Its certificate.
        let id: String
        let name: String
        /// Where it is now, or was last.
        var host: String?
        /// The keys of its own SSH server, as the PC itself says them over its trusted connection.
        var keys: Set<String> = []
    }
    /// What somebody has said about a server. `key`: what the server showed then. With another one it can be another device, so the yes ends.
    struct Answer: Codable, Equatable {
        var pc: String?
        var key: String?
        var not: [String] = []
    }
    enum Match: Equatable { case on(String), ask(String), none }
    struct Sorted: Equatable {
        /// By the PC's certificate.
        var on: [String: [SavedServer]] = [:]
        var others: [SavedServer] = []
        /// The PC that one of the others may be on, by the id of the server.
        var asks: [String: String] = [:]
    }

    static let shared = ServersOnPCs()
    nonisolated static let storeKey = "serversOnPCs.v1"
    private let defaults: UserDefaults
    @Published private(set) var answers: [String: Answer]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        answers = defaults.data(forKey: Self.storeKey).flatMap { try? JSONDecoder().decode([String: Answer].self, from: $0) } ?? [:]
    }

    /// Certain is only what no other device can show: a key that the PC names as its own, or its certificate. The same name, or an address that
    /// another device can get later, is only a reason to ask.
    nonisolated static func match(_ server: SavedServer, pcs: [PC], answer: Answer?) -> Match {
        if let pc = answer?.pc, answer?.key == server.key, pcs.contains(where: { $0.id == pc }) { return .on(pc) }
        let left = pcs.filter { answer?.not.contains($0.id) != true }
        let sure = left.filter { pc in server.key.map { $0 == pc.id || pc.keys.contains($0) } ?? false }
        // Two PCs made from one copy of Windows have the same keys.
        if let pc = sure.first { return sure.count == 1 ? .on(pc.id) : .ask(pc.id) }
        func same(_ a: String?, _ b: String?) -> Bool {
            guard let a, let b, !a.isEmpty else { return false }
            return SavedServer.bare(a).caseInsensitiveCompare(SavedServer.bare(b)) == .orderedSame
        }
        let maybe = left.first { same(server.host, $0.host) } ?? left.first { same(server.host, $0.name) || same(server.name, $0.name) }
        return maybe.map { .ask($0.id) } ?? .none
    }

    nonisolated static func sort(_ servers: [SavedServer], pcs: [PC], answers: [String: Answer]) -> Sorted {
        var out = Sorted()
        for server in servers {
            switch match(server, pcs: pcs, answer: answers[server.id]) {
            case let .on(pc): out.on[pc, default: []].append(server)
            case let .ask(pc): out.others.append(server); out.asks[server.id] = pc
            case .none: out.others.append(server)
            }
        }
        return out
    }

    /// "Is this …?" was answered with Yes, or somebody has chosen the PC.
    func yes(_ server: SavedServer, _ pc: String) {
        var answer = answers[server.id] ?? Answer()
        answer.pc = pc
        answer.key = server.key
        answer.not.removeAll { $0 == pc }
        set(answer, of: server.id)
    }
    /// No, or it was taken apart on the page of the PC. Nobody asks about these two again.
    func no(_ server: SavedServer, _ pc: String) {
        var answer = answers[server.id] ?? Answer()
        answer.pc = nil
        answer.key = nil
        if !answer.not.contains(pc) { answer.not.append(pc) }
        set(answer, of: server.id)
    }
    /// The server isn't saved any more. One that is saved again later is a new one.
    func forgot(_ id: String) { if answers[id] != nil { set(nil, of: id) } }
    /// The same server at its new address.
    func moved(from old: String, to new: String) {
        guard old != new, let answer = answers[old] else { return }
        set(nil, of: old)
        set(answer, of: new)
    }

    private func set(_ answer: Answer?, of id: String) {
        answers[id] = answer
        if let data = try? JSONEncoder().encode(answers) { defaults.set(data, forKey: Self.storeKey) }
    }
}

extension PCRow {
    /// Nil for one that is only on the cable, or was saved without its certificate.
    var known: ServersOnPCs.PC? {
        guard let server, let fingerprint else { return nil }
        return .init(id: fingerprint, name: title, host: URL(string: server.urlString)?.host, keys: Set(last.details?.sshKeys ?? []))
    }

    /// One way to this PC, for the bubble under the sign. `canChoose`: false is grey, or it is the one in use.
    struct Way: Identifiable, Equatable {
        enum What: Equatable { case link(CompanionLink), server(SavedServer) }
        let what: What
        let title: String
        let line: String
        var inUse = false
        var canChoose = false
        var id: String {
            switch what {
            case let .link(link): return link.rawValue
            case let .server(server): return server.id
            }
        }
    }

    /// All ways to this PC. `servers`: those on it. `open`: the servers that a pane has open.
    func ways(servers: [SavedServer], open inPanes: Set<String>, onWiFi: Bool, built: Bool = Away.isBuilt, now: Date = Date()) -> [Way] {
        let used = open ? inUse : nil, noWiFi = "This iPhone isn’t on Wi-Fi", inUseNow = "In use now"
        let outside = AwayRow(record?.away, hasKey: record?.awayKey != nil, inUse: used == .away, built: built, now: now)
        var ways = [
            Way(what: .link(.usb), title: "Cable", line: used == .usb ? inUseNow : cable ? "Ready" : "Not plugged in", inUse: used == .usb,
                canChoose: open && cable && used != .usb),
            Way(what: .link(.wifi), title: "Wi-Fi", line: used == .wifi ? inUseNow : wifi ? "Ready" : onWiFi ? "Not connected" : noWiFi, inUse: used == .wifi,
                canChoose: open && atHome && onWiFi && used != .wifi),
            Way(what: .link(.away), title: "Away", line: outside.words(atHome: atHome, now: now), inUse: used == .away,
                canChoose: self.outside(built: built, now: now).button != nil),
        ]
        for server in servers {
            let isOpen = inPanes.contains(server.id), canReach = onWiFi || !PlainHTTP.isAtHome(server.host)
            ways.append(Way(what: .server(server), title: server.wayName, line: isOpen ? inUseNow : canReach ? "Saved" : noWiFi, inUse: isOpen, canChoose: canReach))
        }
        return ways
    }

    /// The PCs whose ways the sign shows: those that are here, or else the one that was here last.
    static func onTheSign(_ rows: [PCRow]) -> [PCRow] {
        let here = rows.filter { $0.here && $0.open }
        guard here.isEmpty else { return here }
        return rows.filter(\.open).max { ($0.last.seen ?? .distantPast) < ($1.last.seen ?? .distantPast) }.map { [$0] } ?? []
    }
}
