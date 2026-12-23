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

    // Build 75 review (MED-04): stopping the server closes every upload, so no staged copy is left behind.
    func testStoppingTheServerClosesEveryUpload() {
        let now = Date(timeIntervalSince1970: 1_000)
        let uploads = USBResumableUploads(clock: { now })
        XCTAssertTrue(uploads.open(session("idle", size: 10, now: now)).opened)
        XCTAssertTrue(uploads.open(session("writing", size: 10, now: now)).opened)
        guard case .success(let w) = uploads.beginWrite(id: "writing", offset: 0, length: 10) else { return XCTFail("write") }

        let closed = uploads.drainAll()
        XCTAssertEqual(closed.map(\.id), ["idle"], "the upload being written closes when its piece ends")
        XCTAssertEqual(uploads.status(id: "idle")?.state, "aborted")
        XCTAssertTrue(uploads.shouldStop(w))
        uploads.endWrite(w, offset: 0, written: 10)
        XCTAssertTrue(uploads.closeIfStopped(w))
        guard case .stopped = uploads.beginCommit(id: "writing", sha256: "AB") else { return XCTFail("stopped") }
        XCTAssertTrue(uploads.drainAll().isEmpty)
    }

    // Build 75 review (MED-05): the Companion's stat gives the same millisecond date as its fast list, so a
    // recorded original is proven and recovery leaves no Recovered- copy.
    func testCompanionStatKeepsTheListsMillisecondDate() throws {
        let json = Data(#"{"name":"a.bin","path":"/a.bin","is_dir":false,"size":10,"mtime":1765000000.123,"sha256":null}"#.utf8)
        let entry = try WebDAVSession.entry(fromStat: json, name: "a.bin")
        XCTAssertEqual(entry.name, "a.bin")
        XCTAssertFalse(entry.isFolder)
        let listed = ItemIdentity(isFolder: false, size: 10, modified: 1765000000.123)
        XCTAssertTrue(ItemIdentity(entry: entry).proves(listed))
        let wholeSecond = ItemIdentity(isFolder: false, size: 10, modified: 1765000000)
        XCTAssertFalse(wholeSecond.proves(listed), "the PROPFIND date this replaces could not prove it")

        let folder = try WebDAVSession.entry(fromStat: Data(#"{"name":"d","path":"/d","is_dir":true,"size":0,"mtime":null,"sha256":null}"#.utf8), name: "d")
        XCTAssertTrue(folder.isFolder)
        XCTAssertNil(folder.bytes)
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

    // MARK: Build 75 review (FIX-06): a lost commit answer is settled from the status

    private func commitStatus(_ state: String, ranges: [[Int64]] = [[0, 10]], sha: String? = nil) -> CompanionUploadStatusJSON {
        CompanionUploadStatusJSON(state: state, expected_size: 10, received_ranges: ranges, commit_sha256: sha)
    }

    func testLostCommitStepReadsTheStatus() {
        XCTAssertEqual(WebDAVSession.lostCommitStep(commitStatus("committing"), digest: "ab", size: 10), .wait)
        XCTAssertEqual(WebDAVSession.lostCommitStep(commitStatus("committed", sha: "AB"), digest: "ab", size: 10), .kept)
        XCTAssertEqual(WebDAVSession.lostCommitStep(commitStatus("committed", sha: "cd"), digest: "ab", size: 10), .unknown)
        XCTAssertEqual(WebDAVSession.lostCommitStep(commitStatus("aborted"), digest: "ab", size: 10), .stopped)
        XCTAssertEqual(WebDAVSession.lostCommitStep(commitStatus("open"), digest: "ab", size: 10), .recommit)
        XCTAssertEqual(WebDAVSession.lostCommitStep(commitStatus("open", ranges: [[0, 9]]), digest: "ab", size: 10), .unknown)
    }

    /// (a) More than five "committing" looks, then "committed": kept, with no second commit.
    func testLongCommittingIsWaitedOnThenKept() async throws {
        var looks = 0
        var resent = 0
        let kept = try await WebDAVSession.settleLostCommit(
            digest: "ab", size: 10, poll: 1_000_000, check: {},
            status: {
                looks += 1
                return looks <= 6 ? self.commitStatus("committing") : self.commitStatus("committed", sha: "ab")
            },
            recommit: { resent += 1; return true })
        XCTAssertTrue(kept)
        XCTAssertEqual(looks, 7)
        XCTAssertEqual(resent, 0)
    }

    /// (b) The commit never arrived: "open" with every byte there sends the commit again (once more when
    /// that answer is lost too), and no byte of the file is sent again.
    func testCommitThatNeverArrivedIsSentAgain() async throws {
        var resent = 0
        let kept = try await WebDAVSession.settleLostCommit(
            digest: "ab", size: 10, poll: 1_000_000, check: {},
            status: { self.commitStatus("open") },
            recommit: {
                resent += 1
                return resent == 1 ? nil : true
            })
        XCTAssertTrue(kept)
        XCTAssertEqual(resent, 2)
    }

    /// Cancel while the PC is still committing stops the wait.
    func testCancelWhileCommittingStopsTheWait() async {
        var looks = 0
        do {
            _ = try await WebDAVSession.settleLostCommit(
                digest: "ab", size: 10, poll: 1_000_000,
                check: { if looks >= 3 { throw CancellationError() } },
                status: { looks += 1; return self.commitStatus("committing") },
                recommit: { XCTFail("not sent again while committing"); return nil })
            XCTFail("expected a cancel")
        } catch {
            XCTAssertTrue(error is CancellationError)
            XCTAssertEqual(looks, 3)
        }
    }

    // MARK: Build 75 review (FIX-07): steps that are safe to send again move to Wi-Fi when the cable comes out

    private final class RouteBox: @unchecked Sendable {
        var link = "usb"
        var tries: [String] = []
        var settles = 0
    }

    func testAStepBrokenByTheCableIsSentAgainOnWiFi() async throws {
        // The same helper covers a file under 4 MiB (GET), the first HEAD of a big download, the staged PUT of
        // a file under 2 MiB and upload/init.
        for step in ["small download", "first HEAD", "small upload PUT", "upload/init"] {
            let box = RouteBox()
            let answer: String = try await WebDAVSession.againOnNewRoute(
                hasRouter: true, meter: TransferMeter(),
                settle: { box.settles += 1; box.link = "wifi"; return true },
                {
                    box.tries.append(box.link)
                    if box.link == "usb" { throw URLError(.networkConnectionLost) }
                    return "done on \(box.link)"
                })
            XCTAssertEqual(answer, "done on wifi", step)
            XCTAssertEqual(box.tries, ["usb", "wifi"], step)
            XCTAssertEqual(box.settles, 1, step)
        }
    }

    func testCancelARefusalOrAPlainServerIsNotSentAgain() async {
        let cancelled = TransferMeter()
        cancelled.cancel()
        let cases: [(String, Bool, TransferMeter, Error)] = [
            ("cancel pressed", true, cancelled, URLError(.networkConnectionLost)),
            ("refused", true, TransferMeter(), ExplorerError("refused")),
            ("no Companion router", false, TransferMeter(), URLError(.networkConnectionLost)),
        ]
        for (name, hasRouter, meter, failure) in cases {
            let box = RouteBox()
            do {
                _ = try await WebDAVSession.againOnNewRoute(
                    hasRouter: hasRouter, meter: meter,
                    settle: { box.settles += 1; return true },
                    { () async throws -> Int in box.tries.append(box.link); throw failure })
                XCTFail("\(name): should fail")
            } catch {}
            XCTAssertEqual(box.tries.count, 1, name)
            XCTAssertEqual(box.settles, 0, name)
        }
    }

    func testNoRouteBackOrTooManyBreaksEndsWithTheError() async {
        // The route doesn't come back: the original error.
        let box = RouteBox()
        do {
            _ = try await WebDAVSession.againOnNewRoute(
                hasRouter: true, meter: nil, settle: { box.settles += 1; return false },
                { () async throws -> Int in box.tries.append("x"); throw URLError(.networkConnectionLost) })
            XCTFail("should fail")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        } catch { XCTFail("wrong error \(error)") }
        XCTAssertEqual(box.tries.count, 1)
        // Every try breaks: two more at most.
        let again = RouteBox()
        do {
            _ = try await WebDAVSession.againOnNewRoute(
                hasRouter: true, meter: nil, settle: { again.settles += 1; return true },
                { () async throws -> Int in again.tries.append("x"); throw URLError(.timedOut) })
            XCTFail("should fail")
        } catch {}
        XCTAssertEqual(again.tries.count, 3)
        XCTAssertEqual(again.settles, 2)
    }

    func testResumedPiecesLookForTheCableBeforeEachPiece() async throws {
        let box = RouteBox()
        let spans = [USBByteRanges.Span(start: 0, end: 10), USBByteRanges.Span(start: 20, end: 25)]
        try await WebDAVSession.walkPieces(spans, chunkSize: 4, check: {},
                                           beforePiece: { box.tries.append("prefer cable") },
                                           send: { offset, count in box.tries.append("piece \(offset)+\(count)") })
        XCTAssertEqual(box.tries, [
            "prefer cable", "piece 0+4", "prefer cable", "piece 4+4", "prefer cable", "piece 8+2",
            "prefer cable", "piece 20+4", "prefer cable", "piece 24+1",
        ])
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let f) = self { return f }
        return nil
    }
}
