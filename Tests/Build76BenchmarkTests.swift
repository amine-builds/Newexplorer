import XCTest
@testable import Newexplorer

/// Build 76 (NX076-01): the timing record says which engine moved the bytes, every route it used, what
/// was sent twice and whether every file was checked, so runs that differ are never compared as one.
final class Build76BenchmarkTests: XCTestCase {
    func testOnePieceHasACopyPhaseFromTheFirstByteSent() {
        let parent = TransferMeter()
        let child = parent.cancellationOnly()
        child.sending(now: 10)
        child.sending(now: 11)
        parent.add(4 << 20, now: 10.5)
        XCTAssertEqual(parent.byteTimes.first, 10, "the first piece left at 10, before it was confirmed")
        XCTAssertEqual(parent.byteTimes.last, 10.5)
        let parts = NXTransferTiming.split(start: 9.9, first: parent.byteTimes.first, last: parent.byteTimes.last, end: 10.6)
        XCTAssertEqual(parts.prep, 100)
        XCTAssertEqual(parts.xfer, 500)
        XCTAssertEqual(parts.final, 100)
    }

    func testRouteHistoryRetriesAndChecksAreCollectedPerTransfer() {
        let facts = NXRunFacts()
        let op = NXDiagnostics.newID()
        let other = NXDiagnostics.newID()
        facts.begin(op, route: "usb", peerBuild: 76)
        facts.engine(.uploadChunked, chunk: 4 << 20, workers: 4, id: op)
        facts.route("wifi", id: op)
        facts.route("wifi", id: op)
        facts.route("usb", id: op)
        facts.retried(bytes: 4 << 20, id: op)
        facts.fileDone(checked: true, id: op)
        facts.route("wifi", id: other) // never begun: not tracked
        let done = facts.finish(op)
        XCTAssertEqual(done.routeSeq, "usb_wifi_usb")
        XCTAssertEqual(done.routeChanges, 2)
        XCTAssertEqual(done.retries, 1)
        XCTAssertEqual(done.retryBytes, 4 << 20)
        XCTAssertEqual(done.engine, "phone_upload_chunked")
        XCTAssertEqual(done.peerBuild, 76)
        XCTAssertTrue(done.verified)
        XCTAssertEqual(facts.finish(other), NXRunFacts.Facts())
    }

    func testAJobWithAnUncheckedFileIsNotVerifiedAndMixedEnginesSaySo() {
        var f = NXRunFacts.Facts()
        f.engines = ["phone_upload_chunked", "phone_upload_single"]
        f.files = 2
        f.checked = 1
        f.unchecked = 1
        XCTAssertEqual(f.engine, "mixed")
        XCTAssertFalse(f.verified)
        XCTAssertFalse(NXRunFacts.Facts().verified, "no file, nothing verified")
        f.route = ["usb", "wifi", "usb", "wifi", "usb", "wifi", "usb"]
        XCTAssertEqual(f.routeSeq, "usb_wifi_usb_wifi_usb_more")
    }

    func testSwitchesAreRouteChangesNotWaits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let diag = NXDiagnostics(directory: root, limit: 64 * 1024)
        let op = NXDiagnostics.newID()
        var facts = NXRunFacts.Facts(route: ["usb"])
        facts.engines = ["phone_download_ranges"]
        facts.files = 1
        facts.unchecked = 1
        diag.timing(NXTransferTiming(kind: .toIPhone, outcome: .done, transport: .usb, prepMs: 1, xferMs: 2,
                                     finalMs: 3, totalMs: 6, bytes: 17, waits: 2, thermalStart: 0, thermalEnd: 0,
                                     facts: facts), id: op)
        let data = try await diag.records()
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(data.split(separator: 10).first))) as? [String: Any])
        XCTAssertEqual((row["timing_v"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((row["switches"] as? NSNumber)?.intValue, 0, "a reconnect on the same route is a wait, not a switch")
        XCTAssertEqual((row["waits"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual(row["route_seq"] as? String, "usb")
        XCTAssertEqual(row["engine"] as? String, "phone_download_ranges")
        XCTAssertEqual(row["initiator"] as? String, "iphone")
        XCTAssertEqual(row["run"] as? String, op)
        XCTAssertEqual((row["verified"] as? NSNumber)?.boolValue, false, "a download is not checked by hash")
    }

    func testTransfersOverSMBOrSFTPAreNamedAfterTheirRoute() {
        XCTAssertEqual(TransferCenter.facts(NXRunFacts.Facts(), transport: .smb).engine, "smb")
        XCTAssertEqual(TransferCenter.facts(NXRunFacts.Facts(), transport: .usb).engine, "unknown")
    }
}
