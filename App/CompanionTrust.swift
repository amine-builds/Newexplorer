import CryptoKit
import Foundation
import Network
import Security
import SwiftUI

// MARK: - Trust this PC (build 58, two-sided from build 76)
//
// A PC added with its QR code (a saved NewExplorer Companion over https with its certificate saved)
// can be trusted. Build 76 (NX076-09): "Trust this PC" makes a new pairing: a random pairing id and a
// random key, kept in the Keychain, sent to the PC (`POST /_nx/v1/phone-key`). Both sides show the same
// 6-digit code (from the pairing, the key and the PC's certificate); the PC trusts this iPhone only
// after someone checks the code and approves it in the Companion window, and this iPhone accepts the
// key in place of the PIN only once the PC says it approved. Revoke here takes effect at once and the
// PC is told (with the key as proof) as soon as it can be reached; until then the PC shows
// "Revoked here · confirmation pending". A PC trusted by Build 58-75 is "awaiting confirmation": its
// old key is deleted and it must be paired again. Nothing is trusted automatically, not from a QR code,
// an old key, an app restart or the old migration.
//
// Trust is kept by the PC's certificate fingerprint, so it stays when the PC's address changes.

/// The keys of trusted PCs, readable from the iPhone's server threads.
final class TrustedPCKeys: @unchecked Sendable {
    static let shared = TrustedPCKeys()
    private let lock = NSLock()
    private var keys: [(key: String, pc: String)] = []

    func set(_ list: [String]) { set(owned: list.map { ($0, "") }) }
    /// Build 85: each key with the certificate of its PC.
    func set(owned list: [(key: String, pc: String)]) { lock.withLock { keys = list } }

    /// True when `supplied` is one of the trusted keys (compared in constant time).
    func matches(_ supplied: String) -> Bool { owner(of: supplied) != nil }

    /// Build 85: the certificate of the PC that this key belongs to, nil when the key isn't trusted.
    func owner(of supplied: String) -> String? {
        let list = lock.withLock { keys }
        var found: String?
        for one in list where Self.constantTimeEqual(supplied, one.key) { found = one.pc }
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

/// Build 76 review (B76-03): each trusted PC's grant to its shared folder, by the PC's certificate
/// fingerprint. The PC gives a grant to each iPhone it approved, so this iPhone opens the share with its
/// own grant instead of the PC's shared Wi-Fi password, and revoking it on the PC ends only this iPhone.
/// Readable from any thread (the USB session is made off the main actor).
final class TrustedPCGrants: @unchecked Sendable {
    static let shared = TrustedPCGrants()
    private let lock = NSLock()
    private var grants: [String: String] = [:]

    func set(_ byFingerprint: [String: String]) { lock.withLock { grants = byFingerprint } }

    /// The grant for the PC with this certificate fingerprint (any form), or nil.
    func grant(for fingerprint: String) -> String? {
        let fp = TrustedPCs.normalized(fingerprint)
        guard !fp.isEmpty else { return nil }
        return lock.withLock { grants[fp] }
    }

    /// 32 bytes as 64 lower-case hex digits, the form the PC makes.
    static func valid(_ grant: String?) -> String? {
        guard let g = grant?.trimmingCharacters(in: .whitespaces), g.count == 64,
              g.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else { return nil }
        return g
    }
}

/// Where the trusted PCs' keys are kept: the Keychain in the app, memory in tests.
protocol TrustKeyStoring: Sendable {
    func get(account: String) -> String?
    @discardableResult func set(_ secret: String, account: String) -> Bool
    func remove(account: String)
}

extension KeychainStore: TrustKeyStoring {}

/// Build 76 (NX076-09): what the PC said about a pairing.
struct PairingAnswer: Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// Waiting for Approve on the PC.
        case pending
        case approved
        /// Revoked or declined on the PC, or a pairing it refuses.
        case revoked
        /// The PC doesn't know this pairing (a request it dropped, or a pairing it lost).
        case unknown
        /// A Companion that needs updating before it can pair.
        case outdated
    }
    var state: State
    var code: String? = nil
    var paused: Bool = false
    /// Build 76 review (B76-03): this iPhone's own grant to the PC's shared folder, given when approved.
    var grant: String? = nil
}

/// Build 76 (NX076-09): how this iPhone's trust in one PC stands.
enum PCTrustState: String, Codable, Sendable {
    /// Asked; waits for Approve on the PC, where the same code shows.
    case pending
    /// Approved on the PC; this iPhone accepts its key in place of the PIN.
    case trusted
    /// Trusted by Build 58-75, before both sides had to approve: awaiting confirmation, pair again.
    case legacy
    /// Revoked on this iPhone; the PC hasn't been told yet. Nothing is accepted from it meanwhile.
    case revokedHere
    /// Revoked here and the PC was told, or revoked on the PC.
    case revoked
    /// The PC turned the request down.
    case declined
}

/// Build 76 review (B76-17): a short, stable ID shown beside a device name that another listed device also
/// has: the first four letters or digits of its id, in capitals (a PC's certificate fingerprint, this
/// iPhone's id). The same as the Companion's `trust::short_id`, so both sides show the same ID.
enum NXShortID {
    static func of(_ stable: String) -> String {
        String(stable.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(4)).uppercased()
    }

    /// "ID AB12" when another name in `names` is the same, ignoring case; nil when the name is unique.
    static func tag(name: String, id: String, names: [String]) -> String? {
        let same = names.filter { $0.caseInsensitiveCompare(name) == .orderedSame }.count
        let short = of(id)
        return same > 1 && !short.isEmpty ? "ID " + short : nil
    }
}

/// Build 76 (NX076-09): this iPhone's pairing with one PC. Public; the key is in the Keychain.
struct PCTrustRecord: Codable, Equatable, Sendable {
    /// The PC's certificate SHA-256: 64 upper-case hex digits, no colons.
    var fingerprint: String
    var name: String
    /// Empty for a Build 58-75 entry, which has no pairing.
    var pairingID: String
    var state: PCTrustState { didSet { if state != .trusted { away = nil; awayKey = nil; places = nil } } }
    /// "phone" (revoked on this iPhone) or "pc".
    var revokedBy: String? = nil
    /// Disconnect on this iPhone: trust stays, nothing is accepted from the PC and the link doesn't
    /// start by itself until Connect.
    var disconnected: Bool = false
    /// Disconnect on the PC: the PC doesn't use the pairing until Connect there.
    var pcPaused: Bool = false
    /// Build 86: what the PC said about Away. An optional field: a list that an earlier version has saved can be read, and one with a
    /// field that has to be there couldn't, so all PCs would be forgotten.
    var away: PCAway? = nil
    /// Build 86: this iPhone's key for the PC's door.
    var awayKey: AwayKey? = nil
    /// Build 86: Away was turned off here, and the PC doesn't know it yet.
    var awayIsOff: Bool? = nil
    /// Build 87: the folders that this PC opens for this iPhone, as it has said last. Nil: an older Companion.
    var places: [PCPlace]? = nil

    /// Build 76 review (B76-17): "Cancel request" on a pairing the PC never approved.
    var cancelledRequest: Bool { revokedBy == "request" }

    var keyAccount: String { "pair:" + pairingID }
    /// Build 76 review (B76-03): where this pairing's share grant is kept in the Keychain.
    var grantAccount: String { "grant:" + pairingID }
}

@MainActor
final class TrustedPCs: ObservableObject {
    static let shared = TrustedPCs()
    nonisolated static let keychain = KeychainStore(service: "Newexplorer.TrustedPC")
    /// Build 58-75: the trusted fingerprints ("AB:CD:…"), each with a key under its fingerprint.
    nonisolated static let legacyListKey = "trustedPCs.v1"
    nonisolated static let legacyMigratedKey = "trustedPCs.migrated.v1"
    /// Build 76: the pairings, as JSON.
    nonisolated static let listKey = "trustedPCs.v2"

    private let defaults: UserDefaults
    private let keys: any TrustKeyStoring
    /// Build 86: the keys for the doors.
    let doorKeys: any AwayKeyStoring
    private let doors: AwayDoors
    /// This iPhone's pairings, by the PC's fingerprint.
    @Published private(set) var records: [String: PCTrustRecord] = [:] {
        didSet {
            // Build 86: whatever ends it, a key that no PC has any more goes at once.
            let left = Set(records.values.compactMap(\.awayKey?.number))
            for number in Set(oldValue.values.compactMap(\.awayKey?.number)).subtracting(left) { doorKeys.remove(number) }
        }
    }

    /// Build 87: what each of them may see here.
    @Published private(set) var shares: [String: PCShare] = [:]
    /// The list was there and couldn't be read. Then nobody gets in by mistake.
    private var sharesAreBroken = false

    init(defaults: UserDefaults = .standard, keys: any TrustKeyStoring = TrustedPCs.keychain, doorKeys: any AwayKeyStoring = AwayKeychain.shared,
         doors: AwayDoors = .shared) {
        self.defaults = defaults
        self.keys = keys
        self.doorKeys = doorKeys
        self.doors = doors
        if let data = defaults.data(forKey: Self.listKey),
           let list = try? JSONDecoder().decode([PCTrustRecord].self, from: data) {
            for r in list { records[r.fingerprint] = r }
        }
        upgradeLegacy()
        let saved = PCShare.saved(defaults)
        shares = saved ?? [:]
        sharesAreBroken = saved == nil
        publishKeys()
    }

    /// Build 76: PCs trusted by Build 58-75 become "awaiting confirmation". Their old keys are deleted,
    /// never sent again and never accepted again, so the PC asks for the PIN until both sides approve a
    /// new pairing. The PC keeps such an entry as an earlier version's too and refuses its old key.
    private func upgradeLegacy() {
        guard let old = defaults.stringArray(forKey: Self.legacyListKey) else { return }
        for fp in old {
            keys.remove(account: fp)
            let id = Self.normalized(fp)
            guard !id.isEmpty, records[id] == nil else { continue }
            records[id] = PCTrustRecord(fingerprint: id, name: "", pairingID: "", state: .legacy)
        }
        guard save() else { return }
        defaults.removeObject(forKey: Self.legacyListKey)
        defaults.removeObject(forKey: Self.legacyMigratedKey)
    }

    @discardableResult
    private func save() -> Bool {
        guard let data = try? JSONEncoder().encode(records.values.sorted { $0.fingerprint < $1.fingerprint }) else { return false }
        defaults.set(data, forKey: Self.listKey)
        return true
    }

    /// "AB:CD:…" or any case → 64 upper-case hex digits; empty when it isn't a SHA-256.
    nonisolated static func normalized(_ fingerprint: String) -> String {
        let hex = fingerprint.replacingOccurrences(of: ":", with: "").uppercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { return "" }
        return hex
    }

    static func fingerprint(of server: SavedWebDAVServer) -> String? {
        guard PhoneWiFiLinkTarget.eligible(server), let pin = server.pinnedCertSHA256 else { return nil }
        let fp = normalized(pin)
        return fp.isEmpty ? nil : fp
    }

    func record(for server: SavedWebDAVServer) -> PCTrustRecord? {
        Self.fingerprint(of: server).flatMap { records[$0] }
    }

    /// Trusted on both sides.
    func isTrusted(_ server: SavedWebDAVServer) -> Bool {
        record(for: server)?.state == .trusted
    }

    /// Transfers may move to Wi-Fi for this PC (Build 75 route switching). Build 76 review (B76-10): only a PC
    /// trusted on both sides and not disconnected on either side; a pairing from an earlier version waits for
    /// confirmation first. Every connection still needs the PC's saved token and certificate.
    func allowsRoute(_ server: SavedWebDAVServer) -> Bool {
        guard let r = record(for: server) else { return false }
        return r.state == .trusted && !r.disconnected && !r.pcPaused
    }

    /// The key for a PC trusted on both sides and not disconnected here, or nil.
    func key(for server: SavedWebDAVServer) -> String? {
        guard let r = record(for: server), r.state == .trusted, !r.disconnected else { return nil }
        return keys.get(account: r.keyAccount)
    }

    /// The code both sides show for a pending pairing.
    func code(for server: SavedWebDAVServer) -> String? {
        guard let r = record(for: server), r.state == .pending, let key = keys.get(account: r.keyAccount) else { return nil }
        return Self.pairingCode(pairingID: r.pairingID, key: key, fingerprint: r.fingerprint)
    }

    /// The pairing id and key to send to the PC, when there is one to send.
    func credentials(for fingerprint: String) -> (pairingID: String, key: String)? {
        guard let r = records[fingerprint], !r.pairingID.isEmpty, let key = keys.get(account: r.keyAccount) else { return nil }
        return (r.pairingID, key)
    }

    /// "Trust this PC": a new pairing, pending until the PC approves it. Any earlier pairing with this
    /// PC is replaced (it was revoked, declined or from an earlier version). Nil when the key couldn't be kept.
    @discardableResult
    func beginPairing(for server: SavedWebDAVServer) -> PCTrustRecord? {
        guard let fp = Self.fingerprint(of: server) else { return nil }
        // Build 76 review (B76-17): a request cancelled here never trusted anything, so asking again replaces
        // it even before the PC is told; the PC drops an older request of this iPhone when the new one arrives.
        if let old = records[fp], old.state == .trusted || (old.state == .revokedHere && !old.cancelledRequest) { return nil }
        let record = PCTrustRecord(fingerprint: fp, name: server.title, pairingID: Self.newPairingID(), state: .pending)
        guard keys.set(Self.newKey(), account: record.keyAccount), keys.get(account: record.keyAccount) != nil else {
            NSLog("Trust this PC: the key couldn't be saved in the Keychain")
            return nil
        }
        if let old = records[fp], !old.pairingID.isEmpty {
            keys.remove(account: old.keyAccount)
            keys.remove(account: old.grantAccount)
        }
        records[fp] = record
        guard save() else {
            keys.remove(account: record.keyAccount)
            records[fp] = nil
            return nil
        }
        publishKeys()
        return record
    }

    /// What the PC said about this iPhone's pairing. Returns true when anything changed.
    @discardableResult
    func apply(_ answer: PairingAnswer, fingerprint fp: String, pairingID: String) -> Bool {
        guard var r = records[fp], r.pairingID == pairingID else { return false }
        let before = r
        var grantChanged = false
        switch (r.state, answer.state) {
        case (.pending, .approved), (.trusted, .approved):
            r.state = .trusted
            r.pcPaused = answer.paused
            // B76-03: the PC's grant for this iPhone, kept with the key.
            if let grant = TrustedPCGrants.valid(answer.grant), keys.get(account: r.grantAccount) != grant {
                grantChanged = keys.set(grant, account: r.grantAccount)
            }
        case (.pending, .revoked):
            keys.remove(account: r.keyAccount)
            keys.remove(account: r.grantAccount)
            r.state = .declined
        case (.trusted, .revoked), (.trusted, .unknown):
            // Revoked on the PC, or a pairing it no longer has: nothing is accepted from it any more.
            keys.remove(account: r.keyAccount)
            keys.remove(account: r.grantAccount)
            r.state = .revoked
            r.revokedBy = "pc"
            r.disconnected = false
            r.pcPaused = false
            Self.clearPreviews()
        case (.revokedHere, .revoked), (.revokedHere, .unknown):
            // The PC knows (or never had it): the revocation is settled and the key goes.
            keys.remove(account: r.keyAccount)
            keys.remove(account: r.grantAccount)
            r.state = .revoked
        default:
            return false
        }
        if grantChanged && r == before {
            publishKeys()
            return true
        }
        guard r != before else { return false }
        records[fp] = r
        save()
        publishKeys()
        return true
    }

    /// Build 86: how Away stands, for the report.
    func awayWord(inUse: Bool, now: Date = Date()) -> String? {
        AwayRow.reportWord(records.values.filter { $0.state == .trusted }.map { AwayRow($0.away, hasKey: $0.awayKey != nil, inUse: false, now: now) }
                           + (inUse ? [.inUse(now)] : []))
    }

    /// Build 86: this iPhone has its key for this PC and may use it.
    func hasDoor(to pc: String) -> Bool { doors.door(to: pc) != nil }

    /// Build 86: until when this PC stays open that is in use from outside. Nil: its time is over, somebody has turned Away off on this
    /// iPhone, disconnected it or ended the trust, or the last try went wrong and the PC hasn't answered since. Then nothing in the app shows
    /// Away for it, also while its folder is still open.
    func awayUntil(_ pc: String?, now: Date = Date()) -> Date? {
        guard let pc = CompanionPeer.normalized(pc), let door = doors.door(to: pc), !door.isSilent, let until = records[pc]?.away?.until, until > now else { return nil }
        return until
    }

    /// Build 86: the PC has said how its Away stands. Nil: its Companion has none.
    func heard(_ away: PCAway?, of fingerprint: String) {
        guard var r = records[fingerprint], r.state == .trusted, r.away != away, away?.isOldNews(after: r.away) != true else { return }
        r.away = away
        // The PC has taken the word or the key away. An answer from just before "Allow" doesn't count.
        if let key = r.awayKey, let away, !away.allowed || away.key == false, away.heard.timeIntervalSince(key.at) > 10 { r.awayKey = nil }
        keep(r)
    }

    /// Build 87: which folders the PC opens for this iPhone.
    func heard(_ places: [PCPlace], of fingerprint: String) {
        guard var r = records[fingerprint], r.state == .trusted, r.places != places else { return }
        r.places = places
        keep(r)
    }

    /// Build 86: a new key and its certificate. False when the PC isn't trusted any more, or somebody has pressed Disconnect here.
    func took(_ key: AwayKey, _ away: PCAway, of fingerprint: String) -> Bool {
        guard var r = records[fingerprint], r.state == .trusted, !r.disconnected else { return false }
        r.awayKey = key
        r.away = away
        r.awayIsOff = nil
        keep(r)
        return true
    }

    /// Build 86: the PC doesn't know this key, so it isn't kept here either.
    func dropAwayKey(_ number: String, of fingerprint: String) {
        guard var r = records[fingerprint], r.awayKey?.number == number else { return }
        r.awayKey = nil
        keep(r)
    }

    /// Build 86: "Turn off Away on this iPhone". At once, also outside; the PC is told when it is reached at home.
    func turnOffAway(_ fingerprint: String) {
        guard var r = records[fingerprint], r.awayKey != nil else { return }
        r.awayKey = nil
        r.awayIsOff = true
        keep(r)
    }
    func awayOffWasTold(to fingerprint: String) {
        guard var r = records[fingerprint], r.awayIsOff != nil else { return }
        r.awayIsOff = nil
        keep(r)
    }

    /// Build 86: a try from outside went wrong. What the PC says at its next answer counts more.
    func outside(_ no: AwayWay.No, of fingerprint: String, now: Date = Date()) {
        guard var r = records[fingerprint], let away = r.away, (no == .notLetIn ? away.turnedAway : away.unanswered) == nil else { return }
        r.away?.unanswered = no == .notLetIn ? nil : now
        r.away?.turnedAway = no == .notLetIn ? now : nil
        keep(r)
    }

    /// Build 86: it answers from outside again, whatever the last try said.
    func answersAgain(_ pc: String?) {
        guard let pc = CompanionPeer.normalized(pc), var r = records[pc], r.away?.unanswered != nil || r.away?.turnedAway != nil else { return }
        r.away?.unanswered = nil
        r.away?.turnedAway = nil
        keep(r)
    }

    private func keep(_ record: PCTrustRecord) {
        records[record.fingerprint] = record
        save()
        publishDoors()
    }

    private func publishDoors() {
        var open: [String: AwayDoors.Door] = [:]
        for r in records.values where r.state == .trusted && !r.disconnected && !r.pcPaused {
            guard let key = r.awayKey else { continue }
            open[r.fingerprint] = .init(certificate: key.certificate, address: r.away?.address, port: r.away?.port, pin: r.away?.door, nextPin: r.away?.doorNext,
                                       isSilent: r.away?.unanswered != nil || r.away?.turnedAway != nil)
        }
        doors.set(open)
    }

    /// "Revoke trust" on this iPhone: at once, nothing more is accepted from the PC. The key is kept only
    /// to tell the PC; a pairing from an earlier version has nothing to tell and ends here.
    func revoke(_ server: SavedWebDAVServer) {
        guard let fp = Self.fingerprint(of: server), var r = records[fp] else { return }
        let wasPending = r.state == .pending
        switch r.state {
        case .trusted, .pending:
            r.state = .revokedHere
            // B76-03: the share grant is never used again; only the key stays, to tell the PC.
            keys.remove(account: r.grantAccount)
        case .legacy:
            r.state = .revoked
        case .revokedHere, .revoked, .declined:
            return
        }
        // B76-17: "Cancel request" is told apart, so Trust this PC can ask again before the PC is reached.
        r.revokedBy = wasPending ? "request" : "phone"
        if !wasPending { Self.clearPreviews() }
        r.disconnected = false
        r.pcPaused = false
        records[fp] = r
        save()
        publishKeys()
    }

    /// "Disconnect" (true) or "Connect" (false) here, for a trusted PC. The pairing stays.
    func setDisconnected(_ on: Bool, for server: SavedWebDAVServer) {
        guard let fp = Self.fingerprint(of: server), var r = records[fp], r.state == .trusted, r.disconnected != on else { return }
        r.disconnected = on
        records[fp] = r
        save()
        publishKeys()
    }

    /// "Forget": the entry leaves the list. Only after revoking, a decline, or for an earlier version's entry.
    /// Forgotten before the PC was told of a revocation, the PC still learns of it: this iPhone turns its
    /// key down, and the PC ends the pairing when that happens.
    func forget(_ server: SavedWebDAVServer) {
        guard let fp = Self.fingerprint(of: server), let r = records[fp],
              ([.revoked, .revokedHere, .declined, .legacy] as [PCTrustState]).contains(r.state) else { return }
        if !r.pairingID.isEmpty {
            keys.remove(account: r.keyAccount)
            keys.remove(account: r.grantAccount)
        }
        records[fp] = nil
        save()
        publishKeys()
        NXRouteSpeeds.shared.forget(peerID: fp)
        Self.clearPreviews()
    }

    /// Build 76 review (B76-17): when trust in a PC ends, the pictures kept from PCs are dropped (thumbnails in
    /// memory) and so are the copies of this iPhone's videos kept for a PC's player.
    static func clearPreviews() {
        ThumbnailCache.shared.removeAll()
        PhotoAssetExportCache.shared.dropUnused()
    }

    /// The trusted PC among the saved ones: the one the Wi-Fi link last used, else the first.
    func preferredServer(in servers: [SavedWebDAVServer], lastUsedID: String) -> SavedWebDAVServer? {
        let trusted = servers.filter { isTrusted($0) && record(for: $0)?.disconnected != true }
        return trusted.first { $0.id == lastUsedID } ?? trusted.first
    }

    /// Pairings that need a word with their PC: pending, trusted (still approved there?) and revoked here.
    var needsSync: [PCTrustRecord] {
        let open: Set<PCTrustState> = [.pending, .trusted, .revokedHere]
        return records.values.filter { open.contains($0.state) }
            .sorted { $0.fingerprint < $1.fingerprint }
    }

    /// Build 87: changed on the page of the PC. What runs is asked again at its next piece.
    func setShare(_ share: PCShare, of fingerprint: String) {
        guard records[fingerprint]?.state == .trusted, shares[fingerprint] != share else { return }
        shares[fingerprint] = share
        PCShare.save(shares, defaults)
        TrustedPCShares.shared.set(shares)
    }

    private func publishShares() {
        let list = PCShare.list(sharesAreBroken ? nil : shares, trusted: Set(records.values.filter { $0.state == .trusted }.map(\.fingerprint)),
                                known: Set(records.keys), start: PCShare(USBSettings.currentPolicy(defaults: defaults)))
        sharesAreBroken = false
        if list != shares {
            shares = list
            PCShare.save(list, defaults)
        }
        TrustedPCShares.shared.set(list)
    }

    private func publishKeys() {
        // First what a PC may see, then that it may ask.
        publishShares()
        let open = records.values.filter { $0.state == .trusted && !$0.disconnected }
        TrustedPCKeys.shared.set(owned: open.compactMap { r in keys.get(account: r.keyAccount).map { ($0, r.fingerprint) } })
        // Build 85: a text of a PC that may not send any more goes.
        TextsFromPCs.shared.keep(Set(open.map(\.fingerprint)))
        // B76-03: grants of PCs trusted on both sides. Disconnect here doesn't stop this iPhone opening
        // the PC's folder when you choose it; Disconnect on the PC does (the PC refuses the grant).
        var grants: [String: String] = [:]
        for r in records.values where r.state == .trusted {
            if let g = TrustedPCGrants.valid(keys.get(account: r.grantAccount)) { grants[r.fingerprint] = g }
        }
        TrustedPCGrants.shared.set(grants)
        publishDoors()
    }

    /// Build 76 review (B76-03): this iPhone's grant to the share of the PC with `fingerprint`, or nil.
    func grant(forFingerprint fingerprint: String) -> String? {
        let fp = Self.normalized(fingerprint)
        guard let r = records[fp], r.state == .trusted else { return nil }
        return TrustedPCGrants.valid(keys.get(account: r.grantAccount))
    }

    /// Build 76 (NX076-09): the 6-digit code both sides show for a pairing. The PC computes the same from
    /// its own certificate, so a code that differs means another PC (or another pairing): don't approve.
    nonisolated static func pairingCode(pairingID: String, key: String, fingerprint: String) -> String {
        let fp = fingerprint.replacingOccurrences(of: ":", with: "").uppercased()
        let digest = Array(SHA256.hash(data: Data("NX76-pair|\(pairingID)|\(key)|\(fp)".utf8)))
        let n = (UInt32(digest[0]) << 24) | (UInt32(digest[1]) << 16) | (UInt32(digest[2]) << 8) | UInt32(digest[3])
        return String(format: "%06u", n % 1_000_000)
    }

    /// 16 random bytes as 32 hex digits: a pairing id the PC accepts.
    nonisolated static func newPairingID() -> String {
        randomBytes(16).map { String(format: "%02x", $0) }.joined()
    }

    /// 32 random bytes as base64url: 43 characters the PC accepts as a key.
    nonisolated static func newKey() -> String {
        Data(randomBytes(32)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private nonisolated static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<count).map { _ in UInt8.random(in: 0...255) }
        }
        return bytes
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
    /// Build 86: mobile data, a hotspot, or Low Data Mode.
    private var costly = false
    private var place: String?
    private var placeSince: TimeInterval = 0
    private var changed: (@Sendable () -> Void)?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let wifi = path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            let tell = self.lock.withLock { () -> (@Sendable () -> Void)? in
                let first = !self.known
                self.onWiFi = wifi
                self.known = true
                self.costly = path.isExpensive || path.isConstrained
                let place = Self.place(wifi: wifi, gateways: path.gateways.map { "\($0)" })
                if place != self.place { self.placeSince = ProcessInfo.processInfo.systemUptime }
                self.place = place
                return first || !wifi ? nil : self.changed
            }
            tell?()
        }
        monitor.start(queue: DispatchQueue(label: "WiFiStatus"))
    }

    /// Build 85: called when the iPhone comes into a Wi-Fi, or when something changes there (another network, a new address).
    func onChange(_ call: @escaping @Sendable () -> Void) { lock.withLock { changed = call } }

    /// False only when the iPhone is known to be off Wi-Fi.
    var isOnWiFi: Bool { lock.withLock { !known || onWiFi } }

    /// Build 86: known to be off Wi-Fi. Right after the start of the app iOS needs a moment before it says anything.
    func isOff() async -> Bool {
        for _ in 0..<20 where !lock.withLock({ known }) { try? await Task.sleep(nanoseconds: 50_000_000) }
        return !isOnWiFi
    }

    /// Build 86: false until iOS has said something.
    var isCostly: Bool { lock.withLock { costly } }

    /// Build 86: a mark for the network that the iPhone is in: the same for the same router. Only in memory, and never in the log.
    var network: String? { lock.withLock { place } }
    /// The iPhone came into this network in the last minute.
    var cameJustNow: Bool { lock.withLock { ProcessInfo.processInfo.systemUptime - placeSince < 60 } }
    static func place(wifi: Bool, gateways: [String]) -> String { (wifi ? "wifi " : "other ") + gateways.sorted().joined(separator: " ") }

    /// Build 86: the iPhone isn't in the network any more in which something began. Off Wi-Fi it is in none where the PC could be.
    static func hasLeft(_ began: String?, now: String?, onWiFi: Bool) -> Bool {
        guard onWiFi else { return true }
        guard let began, let now else { return false }
        return began != now
    }
    func hasLeft(_ began: String?) -> Bool { Self.hasLeft(began, now: network, onWiFi: isOnWiFi) }

    static let notOnWiFiMessage = "This iPhone isn’t on Wi-Fi (it’s using mobile data or no network). Join the same Wi-Fi as the PC and try again."

    /// The plain reason when a computer on this network can't be reached because the iPhone is off Wi-Fi.
    static func explain(_ error: Error) -> Error {
        shared.isOnWiFi ? error : ExplorerError(notOnWiFiMessage, why: .offline)
    }
}

// MARK: - Find the PC again (build 58)

/// What the two halves of `PCRefinder.first` say.
private enum FirstAnswer<S: Sendable>: Sendable { case old(S), failed(Error), found(S), nothing, late }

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
                  comps.scheme == "https", comps.user == nil, comps.password == nil,
                  !WebDAVSession.isLoopbackHost(host), let port = comps.port else { continue }
            var candidate = saved
            candidate.scheme = "https"
            candidate.host = host
            for number in [saved.port, port] {
                candidate.port = number
                if let url = candidate.string, !WebDAVSession.isSameAddress(url, server.urlString),
                   !out.contains(url) { out.append(url) }
            }
        }
        return out
    }

    /// Build 83, part 2: the live saved entry for `server` — either `server` itself, or the moved
    /// Companion entry with the same certificate and base path after another pane updated its address.
    static func currentEntry(for server: SavedWebDAVServer, in store: SavedWebDAVServers) -> SavedWebDAVServer? {
        if store.all.contains(server) { return server }
        guard let pin = TrustedPCs.fingerprint(of: server),
              let path = URL(string: server.urlString)?.path else { return nil }
        return store.all.first {
            $0.isCompanion
                && TrustedPCs.fingerprint(of: $0) == pin
                && URL(string: $0.urlString)?.path == path
        }
    }

    /// Build 85: opens a saved PC. Its saved address and the search on this Wi-Fi begin at the same time, and the first answer with
    /// the pinned certificate counts. Before, the search waited until the old address had been given up, up to 15 seconds.
    static func open(_ server: SavedWebDAVServer, auth: WebDAVAuth, place: String? = nil) async throws -> WebDAVSession {
        let entry = currentEntry(for: server, in: .shared) ?? server
        let old: @Sendable () async throws -> WebDAVSession = {
            try await WebDAVSession.connect(url: entry.urlString, link: .wifi, auth: auth, pinnedCertSHA256: entry.pinnedCertSHA256,
                                            displayName: entry.title, place: place)
        }
        guard WiFiStatus.shared.isOnWiFi, TrustedPCs.fingerprint(of: entry) != nil else { return try await old() }
        let no = PCsNo()
        do {
            return try await first(old, { await find(entry, auth: auth, seconds: oldAddressSeconds, place: place, no: no) }, drop: { $0.disconnect() })
        } catch { throw no.error ?? error }
    }

    /// Build 87: the PC was found and doesn't open this folder.
    @MainActor final class PCsNo { var error: Error? }

    /// As long as the old address is waited for (`WebDAVSession.firstRequest`).
    static let oldAddressSeconds: Double = 15
    /// How long is searched at least, also when the old address says no at once.
    static let searchSeconds: Double = 4
    /// The PC that still is where it was answers within this time. Until then no other address is asked.
    static let headStart: Double = 0.7

    /// The first of both that has something. When the old address fails, the search gets `searchSeconds` from the beginning. When both
    /// fail, the error of the old address is told.
    nonisolated static func first<S: Sendable>(_ old: @escaping @Sendable () async throws -> S, _ search: @escaping @Sendable () async -> S?,
                                               stay: Double = searchSeconds, drop: @escaping @Sendable (S) -> Void) async throws -> S {
        let began = ProcessInfo.processInfo.systemUptime
        let (winner, failure) = await withTaskGroup(of: FirstAnswer<S>.self) { group -> (S?, Error?) in
            group.addTask { do { return .old(try await old()) } catch { return .failed(error) } }
            group.addTask { if let one = await search() { return .found(one) } else { return .nothing } }
            var winner: S?, failure: Error?, searching = true
            look: while let answer = await group.next() {
                switch answer {
                case let .old(one), let .found(one):
                    winner = one
                    break look
                case let .failed(error):
                    failure = error
                    // Build 87: the PC itself has answered, so nobody has to look for it.
                    guard searching, !PCWords.isAboutAFolder(error) else { break look }
                    let left = max(0, stay - (ProcessInfo.processInfo.systemUptime - began))
                    group.addTask { try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)); return .late }
                case .nothing:
                    searching = false
                    if failure != nil { break look }
                case .late:
                    break look
                }
            }
            group.cancelAll()
            for await rest in group {
                switch rest {
                case let .old(one), let .found(one): drop(one)
                default: break
                }
            }
            return (winner, failure)
        }
        if let winner { return winner }
        throw failure ?? CancellationError()
    }

    /// Looks for the PC on this Wi-Fi and connects at its new address. The saved PC is moved to the new address (trust is kept by
    /// certificate, so it stays). Nil when it isn't found, or when it is still at its saved address.
    static func find(_ server: SavedWebDAVServer, auth: WebDAVAuth, seconds: Double = searchSeconds, place: String? = nil, no: PCsNo? = nil) async -> WebDAVSession? {
        guard WiFiStatus.shared.isOnWiFi, let fingerprint = TrustedPCs.fingerprint(of: server) else { return nil }
        return await reconnect(
            server,
            auth: auth,
            store: .shared,
            trust: .shared,
            refreshLink: { USBBridgeService.shared.refreshWiFiLink() },
            search: { addresses(of: fingerprint, seconds: seconds) },
            connect: { url, auth, pin, title in
                do {
                    let session = try await WebDAVSession.connect(url: url, link: .wifi, auth: auth, pinnedCertSHA256: pin, displayName: title, place: place)
                    return (session, session.baseURLString)
                } catch {
                    if PCWords.isAboutAFolder(error) { no?.error = error }
                    return nil
                }
            }
        )
    }

    /// The addresses at which a PC announces itself that may be the one with this certificate, each as soon as it is known.
    private static func addresses(of fingerprint: String, seconds: Double) -> AsyncStream<String> {
        AsyncStream { found in
            let work = Task { @MainActor in
                let discovery = WebDAVDiscovery()
                discovery.start()
                defer { discovery.stop(); found.finish() }
                let began = ProcessInfo.processInfo.systemUptime
                var asked = Set<String>()
                while !Task.isCancelled, ProcessInfo.processInfo.systemUptime - began < seconds {
                    // The one that says it is this PC comes first.
                    let news = discovery.found.filter { $0.mayBe(fingerprint) && !asked.contains($0.id) }.sorted { $0.hint != nil && $1.hint == nil }
                    for one in news {
                        asked.insert(one.id)
                        let url = await WebDAVDiscovery.resolveURL(for: one)
                        let early = headStart - (ProcessInfo.processInfo.systemUptime - began)
                        if early > 0 { try? await Task.sleep(nanoseconds: UInt64(early * 1_000_000_000)) }
                        guard !Task.isCancelled else { return }
                        if let url { found.yield(url) }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            found.onTermination = { _ in work.cancel() }
        }
    }

    static func reconnect(
        _ server: SavedWebDAVServer,
        auth: WebDAVAuth,
        store: SavedWebDAVServers,
        trust: TrustedPCs,
        refreshLink: () -> Void = {},
        search: () -> AsyncStream<String>,
        connect: (_ url: String, _ auth: WebDAVAuth, _ pin: String, _ title: String) async -> (session: WebDAVSession, baseURL: String)?
    ) async -> WebDAVSession? {
        guard let pin = server.pinnedCertSHA256, TrustedPCs.fingerprint(of: server) != nil else { return nil }
        let initialTrust = trust.record(for: server)
        func current() -> SavedWebDAVServer? {
            guard !Task.isCancelled,
                  let entry = currentEntry(for: server, in: store),
                  store.auth(for: entry) == auth else { return nil }
            guard let initialTrust else { return trust.record(for: entry) == nil ? entry : nil }
            guard trust.record(for: entry)?.pairingID == initialTrust.pairingID,
                  trust.allowsRoute(entry) else { return nil }
            return entry
        }
        guard let firstEntry = current() else { return nil }
        // If another pane already moved this PC to its new address, try that entry right away.
        if firstEntry.id != server.id,
           let hit = await connect(firstEntry.urlString, auth, pin, firstEntry.title) {
            if current() != nil, hit.session.capabilities.isCompanion { return hit.session }
            hit.session.disconnect()
        }
        func attempt(_ url: String, title: String) async -> WebDAVSession? {
            guard let hit = await connect(url, auth, pin, title) else { return nil }
            guard let entryAfter = current(), hit.session.capabilities.isCompanion else { hit.session.disconnect(); return nil }
            let moved = SavedWebDAVServer(
                urlString: hit.baseURL,
                authKind: entryAfter.authKind,
                username: entryAfter.username,
                displayName: entryAfter.displayName,
                pinnedCertSHA256: pin,
                isCompanion: true
            )
            // Never overwrite another saved PC or persist this phone's grant as the pairing token.
            if entryAfter.id != moved.id,
               let saved = store.savedAuth(for: entryAfter),
               !store.all.contains(where: { $0.id == moved.id && !CompanionPeer.same(pin, pinned: $0.pinnedCertSHA256) }) {
                store.rememberConnection(moved, auth: saved)
                refreshLink()
            }
            return hit.session
        }
        var tried = Set<String>()
        for await address in search() {
            guard let active = current() else { return nil }
            // Moved by another pane in the meantime: that address counts too.
            let urls = (active.id == firstEntry.id ? [] : [active.urlString]) + candidateURLs(for: active, resolved: [address])
            for url in urls where tried.insert(url).inserted {
                guard let entry = current() else { return nil }
                if let session = await attempt(url, title: entry.title) { return session }
            }
        }
        return nil
    }
}
