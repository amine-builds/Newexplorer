import Foundation
import XCTest
import UIKit
@testable import Newexplorer

/// Build 76 (NX076-09): two-sided trust on the iPhone. A PC is trusted only after this iPhone asks and the
/// PC approves next to the same code; revocation on either side holds at once; nothing earlier trusts it again.
@MainActor
final class Build76TrustTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        suites.removeAll()
        TrustedPCKeys.shared.set([])
        TrustedPCGrants.shared.set([:])
        super.tearDown()
    }

    private func freshDefaults() throws -> UserDefaults {
        let suite = "Build76Trust.\(UUID().uuidString)"
        suites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func pc(_ fp: String, _ address: String = "192.168.1.20", name: String = "MSI") -> SavedWebDAVServer {
        SavedWebDAVServer(urlString: "https://\(address):8443", authKind: .token, username: "",
                          displayName: name, pinnedCertSHA256: fp, isCompanion: true)
    }

    private func randomFingerprint() -> String {
        (0..<32).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }.joined(separator: ":")
    }

    /// A trusted pairing, approved by the PC.
    private func trustedPairing(_ trust: TrustedPCs, _ server: SavedWebDAVServer) throws -> PCTrustRecord {
        let record = try XCTUnwrap(trust.beginPairing(for: server))
        XCTAssertTrue(trust.apply(PairingAnswer(state: .approved), fingerprint: record.fingerprint, pairingID: record.pairingID))
        return try XCTUnwrap(trust.record(for: server))
    }

    // MARK: The code both sides show

    func testThePairingCodeMatchesTheCompanion() {
        // The same vector as trust.rs (b76 code test): both apps must show the same digits.
        let zero = String(repeating: "0", count: 64)
        let code = TrustedPCs.pairingCode(pairingID: "0123456789abcdef0123",
                                          key: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFG", fingerprint: zero)
        XCTAssertEqual(code, "595457")
        let withColons = stride(from: 0, to: 64, by: 2).map { _ in "00" }.joined(separator: ":")
        XCTAssertEqual(TrustedPCs.pairingCode(pairingID: "0123456789abcdef0123",
                                              key: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFG", fingerprint: withColons), code)
        // Another certificate (another PC) gives another code.
        XCTAssertNotEqual(TrustedPCs.pairingCode(pairingID: "0123456789abcdef0123",
                                                 key: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFG",
                                                 fingerprint: String(repeating: "1", count: 64)), code)
    }

    func testPairingIDsAndKeysAreWhatThePCAccepts() {
        let id = TrustedPCs.newPairingID()
        XCTAssertEqual(id.count, 32)
        XCTAssertTrue(id.allSatisfy { $0.isHexDigit })
        XCTAssertNotEqual(id, TrustedPCs.newPairingID())
        XCTAssertEqual(TrustedPCs.newKey().count, 43)
    }

    // MARK: No automatic trust

    func testBuild58To75TrustBecomesAwaitingConfirmationAndItsKeyGoes() throws {
        let defaults = try freshDefaults()
        let keys = MemoryKeyStore()
        let fp = randomFingerprint()
        defaults.set([fp], forKey: TrustedPCs.legacyListKey)
        defaults.set(true, forKey: TrustedPCs.legacyMigratedKey)
        keys.set("old-key-0123456789abcdefghijklmnopqrstuvwxyzAB", account: fp)

        let trust = TrustedPCs(defaults: defaults, keys: keys)
        let server = pc(fp)
        XCTAssertEqual(trust.record(for: server)?.state, .legacy)
        XCTAssertFalse(trust.isTrusted(server))
        XCTAssertNil(trust.key(for: server))
        XCTAssertNil(keys.get(account: fp), "the old key is deleted, never sent or accepted again")
        XCTAssertFalse(TrustedPCKeys.shared.matches("old-key-0123456789abcdefghijklmnopqrstuvwxyzAB"))
        XCTAssertNil(trust.preferredServer(in: [server], lastUsedID: server.id), "the link doesn't start by itself")
        XCTAssertFalse(trust.allowsRoute(server), "B76-10: a legacy pair waits for confirmation before transfers move to Wi-Fi")
        XCTAssertNil(defaults.stringArray(forKey: TrustedPCs.legacyListKey))

        // An app restart doesn't trust it again.
        let again = TrustedPCs(defaults: defaults, keys: keys)
        XCTAssertEqual(again.record(for: server)?.state, .legacy)
        XCTAssertFalse(again.isTrusted(server))
    }

    func testASavedPCIsNotTrustedAndAKeychainFailureTrustsNothing() throws {
        let keys = MemoryKeyStore()
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: keys)
        let server = pc(randomFingerprint())
        XCTAssertNil(trust.record(for: server))
        XCTAssertFalse(trust.isTrusted(server))
        XCTAssertFalse(trust.allowsRoute(server))
        keys.failSets = true
        XCTAssertNil(trust.beginPairing(for: server))
        XCTAssertNil(trust.record(for: server))
    }

    // MARK: Answers from the PC

    func testDeclinedOnThePCNeedsANewRequest() throws {
        let keys = MemoryKeyStore()
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: keys)
        let server = pc(randomFingerprint())
        let record = try XCTUnwrap(trust.beginPairing(for: server))
        XCTAssertFalse(trust.apply(PairingAnswer(state: .pending, code: "123456"), fingerprint: record.fingerprint, pairingID: record.pairingID))
        XCTAssertTrue(trust.apply(PairingAnswer(state: .revoked), fingerprint: record.fingerprint, pairingID: record.pairingID))
        XCTAssertEqual(trust.record(for: server)?.state, .declined)
        XCTAssertNil(trust.credentials(for: record.fingerprint))
        // A later "approved" for the declined pairing changes nothing: only a new request can be approved.
        XCTAssertFalse(trust.apply(PairingAnswer(state: .approved), fingerprint: record.fingerprint, pairingID: record.pairingID))
        XCTAssertFalse(trust.isTrusted(server))
        let next = try XCTUnwrap(trust.beginPairing(for: server))
        XCTAssertNotEqual(next.pairingID, record.pairingID)
    }

    func testAnAnswerForAnOlderPairingChangesNothing() throws {
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: MemoryKeyStore())
        let server = pc(randomFingerprint())
        let first = try XCTUnwrap(trust.beginPairing(for: server))
        let second = try XCTUnwrap(trust.beginPairing(for: server))
        XCTAssertFalse(trust.apply(PairingAnswer(state: .approved), fingerprint: first.fingerprint, pairingID: first.pairingID))
        XCTAssertFalse(trust.isTrusted(server))
        XCTAssertTrue(trust.apply(PairingAnswer(state: .approved), fingerprint: second.fingerprint, pairingID: second.pairingID))
        XCTAssertTrue(trust.isTrusted(server))
    }

    func testRevokedOrForgottenOnThePCEndsTrustHere() throws {
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: MemoryKeyStore())
        for answer in [PairingAnswer(state: .revoked), PairingAnswer(state: .unknown)] {
            let server = pc(randomFingerprint())
            let record = try trustedPairing(trust, server)
            let key = try XCTUnwrap(trust.key(for: server))
            XCTAssertTrue(trust.apply(answer, fingerprint: record.fingerprint, pairingID: record.pairingID))
            XCTAssertEqual(trust.record(for: server)?.state, .revoked)
            XCTAssertEqual(trust.record(for: server)?.revokedBy, "pc")
            XCTAssertFalse(TrustedPCKeys.shared.matches(key))
            XCTAssertFalse(trust.allowsRoute(server), "switching to Wi-Fi can't bring a revoked PC back")
        }
    }

    // MARK: Revoke, Disconnect, Forget

    func testRevokeHereHoldsAtOnceAndIsSettledWhenThePCIsTold() throws {
        let keys = MemoryKeyStore()
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: keys)
        let server = pc(randomFingerprint(), name: "Office PC")
        let record = try trustedPairing(trust, server)
        let key = try XCTUnwrap(trust.key(for: server))

        trust.revoke(server)
        XCTAssertEqual(trust.record(for: server)?.state, .revokedHere)
        XCTAssertFalse(TrustedPCKeys.shared.matches(key), "no acknowledgment is needed to protect this iPhone")
        XCTAssertNotNil(trust.credentials(for: record.fingerprint), "the key is kept only to tell the PC")
        XCTAssertTrue(trust.needsSync.contains { $0.fingerprint == record.fingerprint })
        let caption = PCTrustCaption.text(record: trust.record(for: server), pcName: "Office PC", onWiFi: true,
                                          linkPC: false, linkState: .off)
        XCTAssertTrue(caption.hasPrefix("Revoked here · confirmation pending"), caption)

        // A late "approved" from before the PC was told doesn't bring it back.
        XCTAssertFalse(trust.apply(PairingAnswer(state: .approved), fingerprint: record.fingerprint, pairingID: record.pairingID))
        XCTAssertTrue(trust.apply(PairingAnswer(state: .revoked), fingerprint: record.fingerprint, pairingID: record.pairingID))
        XCTAssertEqual(trust.record(for: server)?.state, .revoked)
        XCTAssertEqual(trust.record(for: server)?.revokedBy, "phone")
        XCTAssertNil(trust.credentials(for: record.fingerprint))
        XCTAssertFalse(trust.needsSync.contains { $0.fingerprint == record.fingerprint })
        XCTAssertNil(keys.get(account: record.keyAccount))
    }

    func testDisconnectWithdrawsTheKeyUntilConnect() throws {
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: MemoryKeyStore())
        let server = pc(randomFingerprint())
        _ = try trustedPairing(trust, server)
        let key = try XCTUnwrap(trust.key(for: server))
        trust.setDisconnected(true, for: server)
        XCTAssertTrue(trust.isTrusted(server), "the pairing stays")
        XCTAssertNil(trust.key(for: server))
        XCTAssertFalse(TrustedPCKeys.shared.matches(key))
        XCTAssertNil(trust.preferredServer(in: [server], lastUsedID: server.id), "no automatic reconnect")
        trust.setDisconnected(false, for: server)
        XCTAssertTrue(TrustedPCKeys.shared.matches(key))
    }

    func testForgetOnlyAfterTrustEnds() throws {
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: MemoryKeyStore())
        let server = pc(randomFingerprint())
        _ = try trustedPairing(trust, server)
        trust.forget(server)
        XCTAssertTrue(trust.isTrusted(server), "Forget needs Revoke first")
        trust.revoke(server)
        trust.forget(server)
        XCTAssertNil(trust.record(for: server))
    }

    func testTwoPCsAreKeptApart() throws {
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: MemoryKeyStore())
        let a = pc(randomFingerprint(), "192.168.1.20", name: "PC")
        let b = pc(randomFingerprint(), "192.168.1.21", name: "PC")
        _ = try trustedPairing(trust, a)
        _ = try trustedPairing(trust, b)
        let keyB = try XCTUnwrap(trust.key(for: b))
        trust.revoke(a)
        XCTAssertFalse(trust.isTrusted(a))
        XCTAssertTrue(trust.isTrusted(b), "same name, another certificate: B stays trusted")
        XCTAssertTrue(TrustedPCKeys.shared.matches(keyB))
    }

    func testTrustIsKeptAcrossARestart() throws {
        let defaults = try freshDefaults()
        let keys = MemoryKeyStore()
        let server = pc(randomFingerprint())
        let first = TrustedPCs(defaults: defaults, keys: keys)
        _ = try trustedPairing(first, server)
        first.revoke(server)
        let again = TrustedPCs(defaults: defaults, keys: keys)
        XCTAssertEqual(again.record(for: server)?.state, .revokedHere, "a revocation survives a restart")
        XCTAssertNil(again.key(for: server))
    }

    // MARK: The PC's answers on the wire

    func testThePCsPairingAnswersAreRead() throws {
        func answer(_ status: Int, _ body: String) throws -> PairingAnswer {
            let http = try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://pc.local/_nx/v1/pairing")!, statusCode: status,
                                                     httpVersion: "HTTP/1.1", headerFields: nil))
            return try WebDAVSession.pairingAnswer(http, data: Data(body.utf8))
        }
        XCTAssertEqual(try answer(200, #"{"state":"pending","code":"012345"}"#), PairingAnswer(state: .pending, code: "012345"))
        XCTAssertEqual(try answer(200, #"{"state":"approved","paused":true}"#), PairingAnswer(state: .approved, paused: true))
        XCTAssertEqual(try answer(403, #"{"state":"revoked"}"#).state, .revoked)
        XCTAssertEqual(try answer(404, #"{"state":"unknown"}"#).state, .unknown)
        XCTAssertEqual(try answer(409, "Update NewExplorer on the iPhone to pair with this PC.").state, .outdated)
        XCTAssertThrowsError(try answer(500, "The PC couldn't save this pairing."))
        XCTAssertThrowsError(try answer(200, "{}"))
    }

    func testTheWiFiLinkReadsWhyThePCTurnedItAway() {
        let paused = Data("HTTP/1.1 403 Forbidden\r\nX-NX-Pairing: paused\r\nContent-Length: 0\r\n\r\n".utf8)
        let check = Data("HTTP/1.1 403 Forbidden\r\nx-nx-pairing: Check\r\n\r\n".utf8)
        let none = Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".utf8)
        let other = Data("HTTP/1.1 403 Forbidden\r\nX-NX-Pairing: whatever\r\n\r\n".utf8)
        XCTAssertEqual(PhoneWiFiLink.pairingHold(ofHead: paused), "paused")
        XCTAssertEqual(PhoneWiFiLink.pairingHold(ofHead: check), "check")
        XCTAssertNil(PhoneWiFiLink.pairingHold(ofHead: none))
        XCTAssertNil(PhoneWiFiLink.pairingHold(ofHead: other))
    }

    func testCaptionsExplainEachState() {
        func caption(_ state: PCTrustState, revokedBy: String? = nil) -> String {
            PCTrustCaption.text(record: PCTrustRecord(fingerprint: String(repeating: "A", count: 64), name: "MSI",
                                                      pairingID: "p", state: state, revokedBy: revokedBy),
                                pcName: "MSI", onWiFi: true, linkPC: false, linkState: .off)
        }
        XCTAssertTrue(caption(.legacy).contains("awaiting confirmation"))
        XCTAssertTrue(caption(.pending).contains("approve it there"))
        XCTAssertTrue(caption(.revoked, revokedBy: "pc").hasPrefix("Revoked on the PC"))
        XCTAssertTrue(caption(.declined).contains("declined"))
        XCTAssertTrue(PCTrustCaption.text(record: nil, pcName: "MSI", onWiFi: true, linkPC: false, linkState: .off)
            .hasPrefix("Not trusted"))
    }

    // MARK: Build 76 review (B76-03): this iPhone's own grant to the PC's folder

    private let grantA = String(repeating: "a1", count: 32)
    private let grantB = String(repeating: "b2", count: 32)

    func testTheApprovedAnswerCarriesThisIPhonesGrant() throws {
        let http = try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://pc.local/_nx/v1/pairing")!, statusCode: 200,
                                                 httpVersion: "HTTP/1.1", headerFields: nil))
        let answer = try WebDAVSession.pairingAnswer(http, data: Data(#"{"state":"approved","share_grant":"\#(grantA)"}"#.utf8))
        XCTAssertEqual(answer.grant, grantA)
        // Anything that isn't 64 lower-case hex digits is ignored.
        let odd = try WebDAVSession.pairingAnswer(http, data: Data(#"{"state":"approved","share_grant":"NOT-A-GRANT"}"#.utf8))
        XCTAssertNil(odd.grant)
        XCTAssertNil(TrustedPCGrants.valid(grantA.uppercased()))
    }

    func testTheGrantIsKeptWhileTrustedAndGoesWithRevokeEitherSide() throws {
        let keys = MemoryKeyStore()
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: keys)
        let server = pc(randomFingerprint())
        let record = try XCTUnwrap(trust.beginPairing(for: server))
        XCTAssertTrue(trust.apply(PairingAnswer(state: .approved, grant: grantA), fingerprint: record.fingerprint, pairingID: record.pairingID))
        XCTAssertEqual(trust.grant(forFingerprint: record.fingerprint), grantA)
        XCTAssertEqual(TrustedPCGrants.shared.grant(for: record.fingerprint), grantA)
        // A PC paired before grants existed gives one at the next check: kept, nothing else changes.
        XCTAssertTrue(trust.apply(PairingAnswer(state: .approved, grant: grantB), fingerprint: record.fingerprint, pairingID: record.pairingID))
        XCTAssertEqual(trust.grant(forFingerprint: record.fingerprint), grantB)
        XCTAssertFalse(trust.apply(PairingAnswer(state: .approved, grant: grantB), fingerprint: record.fingerprint, pairingID: record.pairingID))
        // Revoked on the PC: the grant goes.
        XCTAssertTrue(trust.apply(PairingAnswer(state: .revoked), fingerprint: record.fingerprint, pairingID: record.pairingID))
        XCTAssertNil(trust.grant(forFingerprint: record.fingerprint))
        XCTAssertNil(TrustedPCGrants.shared.grant(for: record.fingerprint))
        XCTAssertNil(keys.get(account: record.grantAccount))

        // Revoked here: the grant goes at once, before the PC is told.
        let other = pc(randomFingerprint(), "192.168.1.30", name: "Desk")
        let second = try XCTUnwrap(trust.beginPairing(for: other))
        XCTAssertTrue(trust.apply(PairingAnswer(state: .approved, grant: grantA), fingerprint: second.fingerprint, pairingID: second.pairingID))
        trust.revoke(other)
        XCTAssertNil(TrustedPCGrants.shared.grant(for: second.fingerprint))
        XCTAssertNil(keys.get(account: second.grantAccount))
    }

    func testTheUSBGreetingGivesTheFingerprintAndCableSession() throws {
        let name = Data("MSI".utf8).base64EncodedString()
        let fp = String(repeating: "AB", count: 32)
        let v1 = try XCTUnwrap(USBPeerInfo.parseGreeting("NX-REV 1 \(name) PASS"))
        XCTAssertEqual(v1.pcName, "MSI")
        XCTAssertNil(v1.fingerprint)
        XCTAssertEqual(v1.shareToken, "PASS")
        let v2 = try XCTUnwrap(USBPeerInfo.parseGreeting("NX-REV 2 \(name) PASS \(fp) \(grantB)"))
        XCTAssertEqual(v2.fingerprint, fp)
        XCTAssertEqual(v2.session, grantB)
        XCTAssertEqual(v2.shareToken, grantB, "cable session when this iPhone has no grant for the PC")
        TrustedPCGrants.shared.set([fp: grantA])
        XCTAssertEqual(v2.shareToken, grantA, "this iPhone's own grant first")
        let bare = try XCTUnwrap(USBPeerInfo.parseGreeting("NX-REV 2 \(name) PASS - -"))
        XCTAssertNil(bare.fingerprint)
        XCTAssertNil(bare.session)
        XCTAssertEqual(bare.shareToken, "PASS")
        XCTAssertNil(USBPeerInfo.parseGreeting("NX-REV 3 \(name) PASS - -"))
        XCTAssertNil(USBPeerInfo.parseGreeting("NX-REV 2 \(name) PASS"))
    }

    func testThePCsShareRefusalsAreExplained() throws {
        func error(_ status: Int, _ share: String) throws -> String {
            let http = try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://pc.local/doc.txt")!, statusCode: status,
                                                     httpVersion: "HTTP/1.1", headerFields: [WebDAVSession.shareHeader: share]))
            return WebDAVSession.httpError(for: http, data: nil).localizedDescription
        }
        XCTAssertEqual(try error(403, "pair"), WebDAVSession.sharePairMessage)
        XCTAssertEqual(try error(401, "check"), WebDAVSession.shareCheckMessage)
        XCTAssertTrue(try error(401, "").contains("401"))
    }

    // MARK: Build 76 review (B76-10): routes, sync before the link, the PC's Disconnect

    func testOnlyAPCTrustedAndConnectedOnBothSidesGetsTransfersMovedToWiFi() throws {
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: MemoryKeyStore())
        let server = pc(randomFingerprint())
        let record = try trustedPairing(trust, server)
        XCTAssertTrue(trust.allowsRoute(server))

        trust.setDisconnected(true, for: server)
        XCTAssertFalse(trust.allowsRoute(server), "Disconnect on this iPhone")
        trust.setDisconnected(false, for: server)
        XCTAssertTrue(trust.allowsRoute(server))

        XCTAssertTrue(trust.apply(PairingAnswer(state: .approved, paused: true), fingerprint: record.fingerprint, pairingID: record.pairingID))
        XCTAssertFalse(trust.allowsRoute(server), "Disconnect on the PC")
        XCTAssertTrue(trust.apply(PairingAnswer(state: .approved, paused: false), fingerprint: record.fingerprint, pairingID: record.pairingID),
                      "Connect on the PC is a change, so the link is started again")
        XCTAssertTrue(trust.allowsRoute(server))

        trust.revoke(server)
        XCTAssertEqual(trust.record(for: server)?.state, .revokedHere)
        XCTAssertFalse(trust.allowsRoute(server), "revoked here")

        let pending = pc(randomFingerprint(), "192.168.1.21")
        XCTAssertNotNil(trust.beginPairing(for: pending))
        XCTAssertFalse(trust.allowsRoute(pending), "waiting for Approve on the PC")
    }

    func testAutomaticUSBRequiresAnEnabledAndApprovedPC() throws {
        let defaults = try freshDefaults()
        let settings = USBSettings(defaults: defaults)
        let trust = TrustedPCs(defaults: defaults, keys: MemoryKeyStore())
        let server = pc(randomFingerprint())
        func eligible() -> Bool {
            USBBridgeService.shouldStartUSB(settings: settings, servers: [server], trust: trust)
        }
        XCTAssertFalse(eligible())
        let pairing = try trustedPairing(trust, server)
        XCTAssertTrue(eligible())
        settings.automaticUSB = false
        XCTAssertFalse(eligible())
        XCTAssertFalse(USBSettings(defaults: defaults).automaticUSB)
        settings.automaticUSB = true
        trust.setDisconnected(true, for: server)
        XCTAssertFalse(eligible())
        trust.setDisconnected(false, for: server)
        XCTAssertTrue(eligible())
        _ = trust.apply(PairingAnswer(state: .approved, paused: true), fingerprint: pairing.fingerprint, pairingID: pairing.pairingID)
        XCTAssertFalse(eligible())
        trust.revoke(server)
        XCTAssertFalse(eligible())
    }

    func testAutomaticUSBStopsOnlyWhenIdleInFrontAndNoPCAllowed() throws {
        let defaults = try freshDefaults()
        let settings = USBSettings(defaults: defaults)
        let keys = MemoryKeyStore()
        let trust = TrustedPCs(defaults: defaults, keys: keys)
        let server = pc(randomFingerprint())
        let pairing = try trustedPairing(trust, server)

        func stops(startedAuto: Bool = true, peer: Bool = false, copying: Bool = false, background: Bool = false) -> Bool {
            USBBridgeService.shouldStopAutomaticUSB(
                startedAutomatically: startedAuto,
                settings: settings,
                connectedPeer: peer,
                pcCopying: copying,
                inBackground: background,
                servers: [server],
                trust: trust
            )
        }

        // 1. Locked iPhone: key cannot be read, so USB doesn't start, but a running automatic USB doesn't stop.
        keys.locked = true
        XCTAssertFalse(USBBridgeService.shouldStartUSB(settings: settings, servers: [server], trust: trust))
        XCTAssertFalse(stops(), "locked Keychain must not stop automatic USB")
        keys.locked = false

        // 2. Disconnect on the PC during a copy: trust pauses, copy stays protected.
        _ = trust.apply(PairingAnswer(state: .approved, paused: true), fingerprint: pairing.fingerprint, pairingID: pairing.pairingID)
        XCTAssertFalse(USBBridgeService.shouldStartUSB(settings: settings, servers: [server], trust: trust))
        XCTAssertFalse(stops(copying: true), "PC disconnect during a copy must not stop USB")

        // 3. Trust ended while another PC is connected over the cable: stays running.
        trust.revoke(server)
        XCTAssertFalse(stops(peer: true), "connected cable peer must not be cut off")

        // 4. App in the background: waits until foreground.
        XCTAssertFalse(stops(background: true), "do not stop in the background")

        // Manual start or automatic switch off: never stops automatically.
        XCTAssertFalse(stops(startedAuto: false))
        settings.automaticUSB = false
        XCTAssertFalse(stops())
        settings.automaticUSB = true

        // 5. Nothing running, app in front, no allowed PC: stops.
        XCTAssertTrue(stops())
    }

    func testTheTrustedLinkStartsOnlyAfterThePairingsAreSettled() async {
        var steps: [String] = []
        await USBBridgeService.afterTrustSync(sync: {
            try? await Task.sleep(nanoseconds: 20_000_000)
            steps.append("sync")
        }, start: {
            steps.append("start")
        })
        XCTAssertEqual(steps, ["sync", "start"])
    }

    func testAPairingCheckGivesUpOnAPCThatDoesNotAnswer() async {
        let started = Date()
        let session = await USBBridgeService.connectWithin(1) {
            try await Task.sleep(nanoseconds: 30_000_000_000)
            throw ExplorerError("not reached")
        }
        XCTAssertNil(session)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "a PC that is away doesn't hold the link back")
    }

    func testALinkHeldByThePCsDisconnectStartsAgainAfterConnect() {
        // Disconnect on the PC: the held link stays as it is while the pairing is paused.
        XCTAssertTrue(USBBridgeService.keepsWiFiLink(sameTarget: true, serverRunning: true, heldByPC: true, pcPaused: true))
        // Connect on the PC, seen by the sync: the held link is replaced by a new one.
        XCTAssertFalse(USBBridgeService.keepsWiFiLink(sameTarget: true, serverRunning: true, heldByPC: true, pcPaused: false))
        // A link that isn't held stays; another PC or no local server always restarts it.
        XCTAssertTrue(USBBridgeService.keepsWiFiLink(sameTarget: true, serverRunning: true, heldByPC: false, pcPaused: false))
        XCTAssertFalse(USBBridgeService.keepsWiFiLink(sameTarget: false, serverRunning: true, heldByPC: false, pcPaused: false))
        XCTAssertFalse(USBBridgeService.keepsWiFiLink(sameTarget: true, serverRunning: false, heldByPC: false, pcPaused: false))
    }

    // MARK: Build 76 review (B76-11): downloads stop when the PC's access ends

    func testADownloadStopsOnceThePCsKeyIsWithdrawn() {
        var allowed = true
        var watch = NXAccessWatch { allowed }
        XCTAssertFalse(watch.ended(after: NXAccessWatch.every))
        allowed = false
        // Checked once per MiB: the next MiB stops it.
        XCTAssertFalse(watch.ended(after: 1))
        XCTAssertTrue(watch.ended(after: NXAccessWatch.every))
    }

    func testADownloadWhoseCredentialHoldsIsNeverStopped() {
        // A PIN's check (and a key still trusted) always holds.
        var watch = NXAccessWatch { true }
        for _ in 0..<8 { XCTAssertFalse(watch.ended(after: NXAccessWatch.every)) }
    }

    // MARK: Build 76 review (B76-17)

    func testTwoDevicesWithTheSameNameEachShowTheirShortID() {
        XCTAssertEqual(NXShortID.of("3f2a9c01-0000-4000-8000-000000000000"), "3F2A", "the same as the Companion")
        XCTAssertEqual(NXShortID.of("AB:12:CD:34"), "AB12")
        XCTAssertEqual(NXShortID.tag(name: "MSI", id: "AB:12", names: ["MSI", "msi", "Office"]), "ID AB12")
        XCTAssertNil(NXShortID.tag(name: "Office", id: "CD:34", names: ["MSI", "msi", "Office"]), "a unique name needs no ID")
    }

    func testEndingTrustDropsThePicturesKeptFromPCs() throws {
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: MemoryKeyStore())
        let server = pc(randomFingerprint())
        _ = try trustedPairing(trust, server)
        let key = "remote|https://192.168.1.20:8443|/a.jpg|1|2|80"
        ThumbnailCache.shared.store(UIImage(), key)
        XCTAssertTrue(ThumbnailCache.shared.contains(key))
        trust.revoke(server)
        XCTAssertFalse(ThumbnailCache.shared.contains(key), "revoking here")

        let other = pc(randomFingerprint())
        let record = try trustedPairing(trust, other)
        ThumbnailCache.shared.store(UIImage(), key)
        XCTAssertTrue(trust.apply(PairingAnswer(state: .revoked), fingerprint: record.fingerprint, pairingID: record.pairingID))
        XCTAssertFalse(ThumbnailCache.shared.contains(key), "revoked on the PC")
    }

    func testACancelledRequestDoesNotStopAskingAgainBeforeThePCIsReached() throws {
        let keys = MemoryKeyStore()
        let trust = TrustedPCs(defaults: try freshDefaults(), keys: keys)
        let server = pc(randomFingerprint())
        let first = try XCTUnwrap(trust.beginPairing(for: server))
        trust.revoke(server)
        let cancelled = try XCTUnwrap(trust.record(for: server))
        XCTAssertEqual(cancelled.state, .revokedHere)
        XCTAssertTrue(cancelled.cancelledRequest)
        XCTAssertTrue(PCTrustCaption.text(record: cancelled, pcName: "MSI", onWiFi: true, linkPC: false, linkState: .off)
            .hasPrefix("Request cancelled here"))
        // Asked again while the PC can't be told: a new pairing replaces the cancelled one and its key.
        let second = try XCTUnwrap(trust.beginPairing(for: server))
        XCTAssertNotEqual(second.pairingID, first.pairingID)
        XCTAssertEqual(trust.record(for: server)?.state, .pending)
        XCTAssertNil(keys.get(account: first.keyAccount))
        // A revoked trust still waits for the PC to be told.
        XCTAssertTrue(trust.apply(PairingAnswer(state: .approved), fingerprint: second.fingerprint, pairingID: second.pairingID))
        trust.revoke(server)
        XCTAssertFalse(trust.record(for: server)?.cancelledRequest ?? true)
        XCTAssertNil(trust.beginPairing(for: server))
    }
}
