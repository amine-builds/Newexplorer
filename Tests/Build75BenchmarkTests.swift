import XCTest
@testable import Newexplorer

/// Build 75 (NX075-09): the `transfer_timing` record the benchmark reads from an exported report.
final class Build75BenchmarkTests: XCTestCase {
    func testTheSplitAddsUpAndLeavesPausesOut() {
        let parts = NXTransferTiming.split(start: 100, first: 100.25, last: 101.25, end: 101.6)
        XCTAssertEqual(parts.prep, 250)
        XCTAssertEqual(parts.xfer, 1000)
        XCTAssertEqual(parts.final, 350)
        XCTAssertEqual(parts.total, 1600)

        let paused = NXTransferTiming.split(start: 0, first: 1, last: 11, end: 12, pauses: [3...7])
        XCTAssertEqual(paused.total, 8_000)
        XCTAssertEqual(paused.xfer, 6_000)
        XCTAssertEqual(paused.prep + paused.xfer + paused.final, paused.total)

        let none = NXTransferTiming.split(start: 5, first: nil, last: nil, end: 5.9)
        XCTAssertEqual(none.prep, 900)
        XCTAssertEqual(none.xfer, 0)
        XCTAssertEqual(none.final, 0)
    }

    /// Build 83: "Replace?" is asked before the first byte. The answer took 3.8 seconds, and the report said "preparing
    /// 3.9 s" and a copying time that was 3.8 seconds too short. With a small file the remembered speed was far too high.
    func testTheTimeForAnAnswerIsNoCopyingTime() {
        let asked = NXTransferTiming.split(start: 0, first: 4.1, last: 164.1, end: 167, pauses: [0.1...3.9])
        XCTAssertEqual(asked.prep, 300)
        XCTAssertEqual(asked.xfer, 160_000)
        XCTAssertEqual(asked.final, 2_900)
        XCTAssertEqual(asked.total, 163_200)

        // A second question between two files, and one after the last byte.
        let batch = NXTransferTiming.split(start: 0, first: 2, last: 12, end: 20, pauses: [0.5...1.5, 5...8, 13...19])
        XCTAssertEqual(batch.prep, 1_000)
        XCTAssertEqual(batch.xfer, 7_000)
        XCTAssertEqual(batch.final, 2_000)
        XCTAssertEqual(batch.total, 10_000)
    }

    func testTheMeterNotesTheFirstAndLastByteAndRouteWaits() {
        let parent = TransferMeter()
        parent.add(0, now: 1)
        parent.add(10, transferred: false, now: 2)
        XCTAssertNil(parent.byteTimes.first, "skipped or empty steps are not payload bytes")
        parent.add(10, now: 3)
        parent.add(10, now: 7)
        XCTAssertEqual(parent.byteTimes.first, 3)
        XCTAssertEqual(parent.byteTimes.last, 7)

        let child = parent.cancellationOnly()
        child.setReconnecting(true)
        child.setReconnecting(true)
        child.setReconnecting(false)
        child.setReconnecting(true)
        XCTAssertEqual(parent.byteTimes.waits, 2, "a wait counts once until the route is back")
    }

    func testALocalCopyIsLocal() {
        let route = TransferCenter.timingRoute(origin: .appFiles, destination: .appFiles, link: nil)
        XCTAssertEqual(route.kind, .local)
        XCTAssertEqual(route.transport, .local)
    }

    func testTheRecordHoldsOnlyNumbersAndFixedWords() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let diag = NXDiagnostics(directory: root, limit: 64 * 1024)
        let op = NXDiagnostics.newID()
        diag.timing(NXTransferTiming(kind: .toPC, outcome: .done, transport: .usb, prepMs: 12, xferMs: 3400,
                                     finalMs: 800, totalMs: 4212, bytes: 4_294_967_296, waits: 1,
                                     thermalStart: 0, thermalEnd: 2), id: op)
        let data = try await diag.records()
        let line = try XCTUnwrap(data.split(separator: 10).first)
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        XCTAssertEqual(row["stage"] as? String, "transfer_timing")
        XCTAssertEqual(row["operation"] as? String, op)
        XCTAssertEqual(row["kind"] as? String, "to_pc")
        XCTAssertEqual(row["transport"] as? String, "usb")
        XCTAssertEqual(row["outcome"] as? String, "done")
        XCTAssertEqual((row["bytes"] as? NSNumber)?.int64Value, 4_294_967_296)
        for key in ["prep_ms", "xfer_ms", "final_ms", "total_ms", "switches", "thermal_start", "thermal_end"] {
            XCTAssertNotNil(row[key] as? NSNumber, key)
        }
        // Build 76 (NX076-01): the context words of version 2 and the run id (the operation ID again).
        let words = Set(["schema", "component", "build", "operation", "stage", "kind", "transport", "outcome",
                         "engine", "initiator", "route_seq", "profile", "run", "workload", "trial"])
        for (key, value) in row where value is String { XCTAssertTrue(words.contains(key), key) }
    }
}
