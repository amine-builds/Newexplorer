import Foundation
import XCTest
@testable import Newexplorer

// Build 75 (NX075-04): uploads from the PC arrive in pieces; missing bytes keep the upload open,
// a repeated commit is answered from its receipt, and a stopped upload never publishes.
final class Build75TransferTests: XCTestCase {

    private func session(_ id: String, size: Int64, now: Date) -> USBResumableUploads.Session {
        USBResumableUploads.Session(id: id, stage: URL(fileURLWithPath: "/tmp/.NX-usb-up-\(id)"),
                                    destination: URL(fileURLWithPath: "/tmp/\(id).bin"), path: "/\(id).bin",
                                    size: size, overwrite: false, approved: nil, query: [:], now: now)
    }

    func testByteRangesMergeAndMissing() {
        var r = USBByteRanges()
        r.add(10, 20)
        r.add(30, 40)
        r.add(15, 32)
        XCTAssertEqual(r.json, [[10, 40]])
        XCTAssertEqual(r.missing(size: 50).map { [$0.start, $0.end] }, [[0, 10], [40, 50]])
        XCTAssertEqual(r.covered, 30)
        XCTAssertFalse(r.isComplete(size: 40))
        XCTAssertTrue(USBByteRanges().isComplete(size: 0))
        XCTAssertEqual(USBByteRanges(json: [[0, 5], [5, 9]])?.json, [[0, 9]])
        XCTAssertNil(USBByteRanges(json: [[5, 1]]))
        XCTAssertNil(USBByteRanges(json: [[1]]))
    }

    func testMissingBytesKeepTheUploadOpenAndAReceiptAnswersAgain() {
        var now = Date(timeIntervalSince1970: 1_000)
        let uploads = USBResumableUploads(clock: { now })
        XCTAssertTrue(uploads.open(session("a", size: 100, now: now)).opened)
        guard case .success(let s) = uploads.beginWrite(id: "a", offset: 60, length: 40) else { return XCTFail("write") }
        uploads.endWrite(s, offset: 60, written: 40)
        XCTAssertEqual(uploads.status(id: "a")?.state, "open")
        XCTAssertEqual(uploads.status(id: "a")?.received.json, [[60, 100]])
        guard case .missing(60) = uploads.beginCommit(id: "a", sha256: "AB") else { return XCTFail("missing") }

        // A write cut short counts only the bytes that reached the file.
        guard case .success(let s2) = uploads.beginWrite(id: "a", offset: 0, length: 60) else { return XCTFail("write 2") }
        uploads.endWrite(s2, offset: 0, written: 25)
        guard case .missing(35) = uploads.beginCommit(id: "a", sha256: "AB") else { return XCTFail("missing 2") }
        guard case .success(let s3) = uploads.beginWrite(id: "a", offset: 25, length: 35) else { return XCTFail("write 3") }
        uploads.endWrite(s3, offset: 25, written: 35)

        guard case .proceed(let c) = uploads.beginCommit(id: "a", sha256: "AB") else { return XCTFail("proceed") }
        XCTAssertEqual(uploads.status(id: "a")?.state, "committing")
        if case .success = uploads.beginWrite(id: "a", offset: 0, length: 1) { XCTFail("no writes while committing") }
        uploads.finishCommit(c, sha256: "AB")

        guard case .receipt(100, "AB") = uploads.beginCommit(id: "a", sha256: "ab") else { return XCTFail("receipt") }
        guard case .mismatch = uploads.beginCommit(id: "a", sha256: "CD") else { return XCTFail("mismatch") }
        XCTAssertEqual(uploads.status(id: "a")?.state, "committed")
        XCTAssertEqual(uploads.status(id: "a")?.commitSHA256, "AB")

        // Receipts last 10 minutes.
        now = now.addingTimeInterval(USBResumableUploads.receiptLife + 1)
        XCTAssertNil(uploads.status(id: "a"))
        guard case .unknown = uploads.beginCommit(id: "a", sha256: "AB") else { return XCTFail("forgotten") }
    }

    func testAStoppedUploadNeverPublishesAndRefusesOutOfRangePieces() {
        let now = Date(timeIntervalSince1970: 1_000)
        let uploads = USBResumableUploads(clock: { now })
        XCTAssertTrue(uploads.open(session("b", size: 10, now: now)).opened)
        XCTAssertEqual(uploads.beginWrite(id: "b", offset: 8, length: 5).failureValue, .outOfRange)
        XCTAssertEqual(uploads.beginWrite(id: "b", offset: -1, length: 1).failureValue, .outOfRange)
        XCTAssertEqual(uploads.beginWrite(id: "zz", offset: 0, length: 1).failureValue, .unknown)

        // Stopped while a piece is written: the writer finishes, then the upload closes.
        guard case .success(let s) = uploads.beginWrite(id: "b", offset: 0, length: 10) else { return XCTFail("write") }
        XCTAssertEqual(uploads.abort(id: "b")?.closed, false)
        XCTAssertTrue(uploads.shouldStop(s))
        uploads.endWrite(s, offset: 0, written: 10)
        XCTAssertTrue(uploads.closeIfStopped(s))
        XCTAssertEqual(uploads.status(id: "b")?.state, "aborted")
        guard case .stopped = uploads.beginCommit(id: "b", sha256: "AB") else { return XCTFail("stopped") }
        XCTAssertFalse(uploads.open(session("b", size: 10, now: now)).opened, "an ended id is never reused")
    }

    func testIdleUploadsAreDroppedAndTheOpenCountIsCapped() {
        var now = Date(timeIntervalSince1970: 1_000)
        let uploads = USBResumableUploads(clock: { now })
        for i in 0..<USBResumableUploads.maxOpen {
            XCTAssertTrue(uploads.open(session("s\(i)", size: 1, now: now)).opened)
        }
        XCTAssertFalse(uploads.open(session("extra", size: 1, now: now)).opened)
        now = now.addingTimeInterval(USBResumableUploads.idleLife + 1)
        let next = uploads.open(session("late", size: 1, now: now))
        XCTAssertTrue(next.opened)
        XCTAssertEqual(next.dropped.count, USBResumableUploads.maxOpen)
        XCTAssertEqual(uploads.status(id: "s0")?.state, "aborted")
        XCTAssertTrue(USBResumableUploads.validID("A1-b_2"))
        XCTAssertFalse(USBResumableUploads.validID("../x"))
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let f) = self { return f }
        return nil
    }
}
