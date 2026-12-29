import XCTest
@testable import Newexplorer

/// Build 76 review: retained timing-record and resume-ledger tests after Testing/tuning removal in Build 83 part 3.
final class Build76ReviewTests: XCTestCase {
    private let mib = 1 << 20

    // MARK: B76-05 / B76-13 timing record

    func testB7605And13TheTimingRecordHasTheWorkloadAndTheSettingAskedFor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let diag = NXDiagnostics(directory: root, limit: 64 * 1024)
        let facts = NXRunFacts()
        let op = NXDiagnostics.newID()
        facts.begin(op, route: "usb", peerBuild: 76)
        facts.engine(.uploadChunked, chunk: 2 * mib, workers: 2, id: op)
        facts.profile("optimized", id: op)
        facts.requested(chunk: 0, workers: 2, adaptive: true, trial: false, id: op)
        facts.workload("batch", id: op)
        facts.workload("../bad", id: op) // refused: not a workload word
        facts.memory(peak: 12 * mib, id: op)
        facts.memory(peak: 3 * mib, id: op)
        facts.fileDone(checked: true, id: op)
        let done = facts.finish(op)
        XCTAssertEqual(done.profile, "optimized", "adaptive pieces no longer overwrite the source")
        XCTAssertTrue(done.adaptive)
        diag.timing(NXTransferTiming(kind: .toPC, outcome: .done, transport: .usb, prepMs: 1, xferMs: 2, finalMs: 3,
                                     totalMs: 6, bytes: 17, waits: 0, thermalStart: 0, thermalEnd: 0, facts: done), id: op)
        let data = try await diag.records()
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(data.split(separator: 10).first))) as? [String: Any])
        XCTAssertEqual(row["workload"] as? String, "batch")
        XCTAssertEqual(row["profile"] as? String, "optimized")
        XCTAssertEqual((row["adaptive"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((row["chunk_req"] as? NSNumber)?.intValue, 2 * mib, "adaptive: no fixed size asked, the one used is shown (as on the PC)")
        XCTAssertEqual((row["chunk_eff"] as? NSNumber)?.intValue, 2 * mib)
        XCTAssertEqual((row["workers_req"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((row["mem_peak"] as? NSNumber)?.intValue, 12 * mib)
    }

    func testB7613ResumeCountsTheRealBytesOfAShortLastPiece() {
        let ledger = RangeLedger()
        ledger.insert(0, length: Int64(4 * mib))
        ledger.insert(Int64(4 * mib), length: 10)
        ledger.insert(Int64(4 * mib), length: 10) // the same piece again counts once
        XCTAssertEqual(ledger.count, 2)
        XCTAssertEqual(ledger.bytes, Int64(4 * mib) + 10, "never 2 whole pieces, never above the file size")
    }
}
