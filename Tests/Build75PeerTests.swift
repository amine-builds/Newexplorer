import Foundation
import XCTest
@testable import Newexplorer

// Build 75 (NX075-03): a PC is known by its certificate (peer id) and its shared folder (root id),
// never by its name or its address.
final class Build75PeerTests: XCTestCase {

    private let pinA = (0..<32).map { String(format: "%02X", $0) }.joined(separator: ":")
    private let pinB = (0..<32).map { String(format: "%02X", 255 - $0) }.joined(separator: ":")
    private let rootA = String(repeating: "A1", count: 32)
    private let rootB = String(repeating: "B2", count: 32)

    private func saved(_ title: String, pin: String?, url: String = "https://192.168.1.20:8443") -> SavedWebDAVServer {
        SavedWebDAVServer(urlString: url, authKind: .token, username: "", displayName: title,
                          pinnedCertSHA256: pin, isCompanion: true)
    }

    private func companion(peer: String?, root: String?, stamp: String? = "stamp-1") -> WebDAVCapabilities {
        var caps = WebDAVCapabilities()
        caps.isCompanion = true
        caps.peerID = CompanionPeer.normalized(peer)
        caps.rootID = CompanionPeer.normalized(root)
        caps.rootStamp = stamp
        return caps
    }

    func testPeerIDIsThePinWithoutColons() {
        let id = pinA.replacingOccurrences(of: ":", with: "")
        XCTAssertEqual(CompanionPeer.normalized(pinA), id)
        XCTAssertEqual(CompanionPeer.normalized(id.lowercased()), id)
        XCTAssertTrue(CompanionPeer.same(id, pinned: pinA))
        XCTAssertFalse(CompanionPeer.same(id, pinned: pinB))
        XCTAssertNil(CompanionPeer.normalized("ABCD"))
        XCTAssertNil(CompanionPeer.normalized(String(repeating: "G", count: 64)))
        XCTAssertFalse(CompanionPeer.same(nil, pinned: nil), "two unknowns are never the same PC")
    }

    func testTwoPCsWithTheSameNameAreTwoPeers() {
        let desk = saved("OFFICE-PC", pin: pinA)
        let other = saved("OFFICE-PC", pin: pinB, url: "https://192.168.1.21:8443")
        let idB = pinB.replacingOccurrences(of: ":", with: "")
        // The Companion on the cable is the second one: only its own pin matches, whatever the names say.
        XCTAssertEqual(CompanionPeer.trustedMatch(peerID: idB, pcName: "OFFICE-PC", trusted: [desk, other])?.id, other.id)
        // A third PC with the same name: no match, and no fall back to the name.
        let third = String(repeating: "C3", count: 32)
        XCTAssertNil(CompanionPeer.trustedMatch(peerID: third, pcName: "OFFICE-PC", trusted: [desk, other]))
        XCTAssertNil(CompanionPeer.trustedMatch(peerID: third, pcName: "OFFICE-PC", trusted: [desk]),
                     "the only trusted PC is not taken when the ids differ")
        XCTAssertNil(CompanionPeer.trustedMatch(peerID: "broken", pcName: "OFFICE-PC", trusted: [desk]))
        // An older Companion (no peer id) keeps the Build 58 match.
        XCTAssertEqual(CompanionPeer.trustedMatch(peerID: nil, pcName: "office-pc", trusted: [desk, other])?.id, desk.id)
        XCTAssertEqual(CompanionPeer.trustedMatch(peerID: nil, pcName: "LAPTOP", trusted: [desk])?.id, desk.id)
    }

    func testRecoveryScopeFollowsThePeerAndFolderNotTheAddress() {
        let caps = companion(peer: pinA, root: rootA)
        let usb = OperationScope.webDAV(baseURLString: "http://127.0.0.1:52001", capabilities: caps, path: "/Docs/")
        var restarted = caps
        restarted.rootStamp = "stamp-2" // a new Companion process
        let wifi = OperationScope.webDAV(baseURLString: "https://192.168.1.20:8443", capabilities: restarted, path: "/Docs")
        XCTAssertEqual(usb, wifi, "same PC, same folder: the cable, Wi-Fi, a new port or a restart change nothing")

        let otherPC = OperationScope.webDAV(baseURLString: "http://127.0.0.1:52001",
                                            capabilities: companion(peer: pinB, root: rootA), path: "/Docs")
        XCTAssertNotEqual(usb, otherPC, "another PC on the same address")
        let otherFolder = OperationScope.webDAV(baseURLString: "http://127.0.0.1:52001",
                                                capabilities: companion(peer: pinA, root: rootB), path: "/Docs")
        XCTAssertNotEqual(usb, otherFolder, "the same PC sharing another folder")

        // An older Companion keeps Build 74's key: address and root stamp.
        let old = OperationScope.webDAV(baseURLString: "http://127.0.0.1:52001",
                                        capabilities: companion(peer: nil, root: nil), path: "/Docs")
        XCTAssertEqual(old.host, "http://127.0.0.1:52001")
        XCTAssertEqual(old.user, "stamp-1")
        // Plain WebDAV: its address and no stamp.
        let plain = OperationScope.webDAV(baseURLString: "https://NAS.local/dav", capabilities: WebDAVCapabilities(), path: "/x")
        XCTAssertEqual(plain.host, "https://nas.local/dav")
        XCTAssertEqual(plain.user, "")
    }

    func testPingStaysFlatForBuild74Companions() throws {
        let words = ["upload-v2", "resumable-switch"]
        let ping = USBPhoneIdentity.payload(version: "2.0.75", phoneID: "PHONE-1", epoch: "E-1", features: words, asList: false)
        let data = try JSONSerialization.data(withJSONObject: ping)
        let back = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for (key, value) in back {
            XCTAssertFalse(value is [Any] || value is [String: Any], "\(key) must stay flat in the ping")
        }
        XCTAssertEqual(back["features"] as? String, "upload-v2,resumable-switch")
        XCTAssertEqual(back["phone_id"] as? String, "PHONE-1")
        XCTAssertEqual(back["server_epoch"] as? String, "E-1")
        let caps = USBPhoneIdentity.payload(version: "2.0.75", phoneID: "PHONE-1", epoch: "E-1", features: words, asList: true)
        XCTAssertEqual(caps["features"] as? [String], words)
        let anonymous = USBPhoneIdentity.payload(version: "2.0.75", phoneID: "", epoch: "E-1", features: [], asList: false)
        XCTAssertNil(anonymous["phone_id"])
    }
}
