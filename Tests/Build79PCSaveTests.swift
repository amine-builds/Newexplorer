import Foundation
import XCTest
@testable import Newexplorer

/// Build 79 (NX079-04, 06): what the iPhone shows of a Save to PC and what it answers, without a network.
final class Build79PCSaveTests: XCTestCase {
    private let job = String(repeating: "a", count: 32)

    private func report(_ number: Int, _ state: String, id: String? = nil, bytes: Int = 50, index: Int = 1, count: Int = 1,
                        saved: Int = 0, reason: String = "", cancel: String = "", control: Bool = true) throws -> USBPCTransferSnapshot {
        var query = ["id": id ?? job, "started": "700", "name": "film.mov", "index": String(index), "count": String(count),
                     "bytes": String(bytes), "total": "100", "speed": "9", "state": state, "report": String(number), "attempt": "0"]
        if control { query.merge(["control": "1", "saved": String(saved), "reason": reason, "cancel": cancel]) { $1 } }
        return try XCTUnwrap(USBPCTransferSnapshot(query: query))
    }

    func testTheNewStatesAreKnownAndAPausedSaveLetsTheScreenLock() throws {
        for state in ["preparing", "copying", "reconnecting", "switching", "pausing", "finishing", "verifying", "publishing"] {
            let snapshot = try report(1, state)
            XCTAssertTrue(snapshot.open && snapshot.active, state)
        }
        let paused = try report(1, "paused", reason: "asked")
        XCTAssertTrue(paused.open)
        XCTAssertFalse(paused.active, "nothing moves")
        XCTAssertEqual(paused.phaseText, "Paused on the PC")
        XCTAssertTrue(try XCTUnwrap(report(1, "paused", reason: "check").phaseText).contains("not checked yet"))
        XCTAssertEqual(try report(1, "paused", reason: "something/else").reason, "", "only the known words")
        for state in ["done", "failed", "cancelled"] { XCTAssertFalse(try report(1, state).open, state) }
        XCTAssertNil(USBPCTransferSnapshot(query: ["id": "x", "started": "1", "index": "1", "count": "1", "bytes": "0",
                                                   "speed": "0", "state": "some_later_word"]))
        // An older PC sends none of the new fields.
        let old = try report(1, "copying", control: false)
        XCTAssertFalse(old.control)
        XCTAssertEqual(old.cancelID + old.reason, "")
    }

    func testAPausedCopyIsFollowedByTheSameCopy() throws {
        let copying = try report(1, "copying"), paused = try report(2, "paused", reason: "asked"), again = try report(3, "copying", bytes: 60)
        XCTAssertTrue(paused.follows(copying))
        XCTAssertTrue(again.follows(paused))
        XCTAssertTrue(try report(4, "cancelled").follows(paused))
        XCTAssertFalse(try report(5, "copying").follows(try report(4, "cancelled")))
    }

    func testCancelIsSentWithEveryAnswerUntilTheEndAndConfirmedOnlyByIt() throws {
        let saves = USBPCSaves()
        XCTAssertEqual(saves.receive(try report(1, "copying"), at: 10), .init(job: job, cancel: "", last: false))
        XCTAssertTrue(try XCTUnwrap(saves.rows(at: 10).first).canCancel)
        XCTAssertTrue(saves.cancel(job))
        XCTAssertFalse(saves.cancel(job), "pressed twice is one Cancel")
        let first = saves.receive(try report(2, "copying"), at: 11)
        XCTAssertTrue(NXDiagnostics.validID(first.cancel))
        var row = try XCTUnwrap(saves.rows(at: 11).first)
        XCTAssertEqual(row.line, "Cancelling…")
        XCTAssertFalse(row.canCancel)
        // The PC has it, but the file isn't gone yet: still Cancelling, still the same id.
        XCTAssertEqual(saves.receive(try report(3, "copying", cancel: first.cancel), at: 12).cancel, first.cancel)
        XCTAssertEqual(saves.rows(at: 12).first?.line, "Cancelling…")
        let end = saves.receive(try report(4, "cancelled", count: 5, saved: 2, cancel: first.cancel), at: 13)
        XCTAssertEqual(end, .init(job: job, cancel: "", last: true, settled: 1))
        row = try XCTUnwrap(saves.rows(at: 13).first)
        XCTAssertEqual(row.line, "Cancelled · 2 of 5 saved")
        XCTAssertFalse(row.awake || row.canCancel || row.canHide)
        // The PC repeats its last report until it is answered; how it ended is told once.
        XCTAssertEqual(saves.receive(try report(5, "cancelled", count: 5, saved: 2), at: 14), .init(job: job, cancel: "", last: true))
        XCTAssertTrue(saves.rows(at: 30).isEmpty)
    }

    func testTooLateIsSaidAsItIs() throws {
        let saves = USBPCSaves()
        _ = saves.receive(try report(1, "publishing", bytes: 100), at: 1)
        XCTAssertTrue(saves.cancel(job))
        let end = saves.receive(try report(2, "done", bytes: 100, saved: 1), at: 2)
        XCTAssertEqual(end.settled, 2)
        XCTAssertEqual(saves.rows(at: 2).first?.line, "Already saved, too late to cancel")
        XCTAssertFalse(saves.cancel(job), "it is over")
    }

    func testWithoutAnAnswerACancelIsNotConfirmedAndStays() throws {
        let saves = USBPCSaves()
        _ = saves.receive(try report(1, "copying"), at: 0)
        XCTAssertTrue(saves.cancel(job))
        var row = try XCTUnwrap(saves.rows(at: 9).first)
        XCTAssertTrue(try XCTUnwrap(row.line).hasPrefix("Cancel not confirmed"))
        XCTAssertTrue(row.canHide)
        XCTAssertFalse(row.awake, "the screen may lock while nothing is heard")
        // Much later it is still there: a bar that goes away would look like a cancelled save.
        XCTAssertEqual(saves.rows(at: 5000).count, 1)
        saves.hide(job)
        XCTAssertTrue(saves.rows(at: 5001).isEmpty)
        // The PC is heard again: the Cancel is still sent, and how it ended is shown.
        let id = saves.receive(try report(2, "copying"), at: 5002).cancel
        XCTAssertTrue(NXDiagnostics.validID(id))
        row = try XCTUnwrap(saves.rows(at: 5002).first)
        XCTAssertEqual(row.line, "Cancelling…")
        _ = saves.receive(try report(3, "cancelled", cancel: id), at: 5003)
        XCTAssertEqual(saves.rows(at: 5003).first?.line, "Cancelled")
    }

    func testASilentPCIsNotTakenForAFinishedSave() throws {
        let saves = USBPCSaves()
        _ = saves.receive(try report(1, "copying"), at: 0)
        XCTAssertNil(try XCTUnwrap(saves.rows(at: 1).first).line, "the speed stands there")
        let row = try XCTUnwrap(saves.rows(at: 20).first)
        XCTAssertEqual(row.line, "Waiting for the PC…")
        XCTAssertTrue(row.canCancel, "pressed now, it is sent when the PC is heard")
        XCTAssertTrue(saves.rows(at: 61).isEmpty)
        _ = saves.receive(try report(2, "paused", reason: "away"), at: 62)
        XCTAssertEqual(saves.rows(at: 62).count, 1)
        XCTAssertFalse(try XCTUnwrap(saves.rows(at: 62).first).awake)
    }

    func testAnOlderReportNeverUndoesANewerOne() throws {
        let saves = USBPCSaves()
        _ = saves.receive(try report(7, "paused", bytes: 80, reason: "asked"), at: 1)
        _ = saves.receive(try report(3, "copying", bytes: 20), at: 2)
        XCTAssertEqual(saves.rows(at: 2).first?.snapshot.state, "paused")
        _ = saves.receive(try report(8, "done", bytes: 100), at: 3)
        XCTAssertTrue(saves.receive(try report(6, "copying"), at: 4).last, "the end stays the end")
        XCTAssertEqual(saves.rows(at: 4).first?.line, "Done")
        // An item that starts again from its first byte is newer, though it has fewer bytes.
        let other = String(repeating: "b", count: 32)
        _ = saves.receive(try report(1, "copying", id: other, bytes: 90), at: 5)
        _ = saves.receive(try report(2, "reconnecting", id: other, bytes: 0), at: 6)
        XCTAssertEqual(saves.rows(at: 6).first { $0.id == other }?.snapshot.bytes, 0)
    }

    func testTheEndOfASaveThatThisAppDoesNotKnowIsStillAnswered() throws {
        // NewExplorer was closed meanwhile. Without an answer the PC would go on for ten minutes.
        let saves = USBPCSaves()
        let reply = saves.receive(try report(90, "done", bytes: 100), at: 1)
        XCTAssertEqual(reply, .init(job: job, cancel: "", last: true))
        XCTAssertEqual(reply.json["job"] as? String, job)
        XCTAssertEqual(reply.json["last"] as? Bool, true)
        XCTAssertNil(reply.json["cancel"])
        // And a Cancel from before is known again from the PC's reports.
        let other = String(repeating: "c", count: 32), id = String(repeating: "d", count: 32)
        XCTAssertEqual(saves.receive(try report(5, "copying", id: other, cancel: id), at: 2).cancel, id)
        XCTAssertEqual(saves.rows(at: 2).first { $0.id == other }?.line, "Cancelling…")
    }

    func testOneJobsCancelNeverReachesAnother() throws {
        let saves = USBPCSaves(), other = String(repeating: "b", count: 32)
        _ = saves.receive(try report(1, "copying"), at: 1)
        XCTAssertTrue(saves.cancel(job))
        XCTAssertEqual(saves.receive(try report(1, "copying", id: other), at: 2), .init(job: other, cancel: "", last: false))
        XCTAssertFalse(saves.cancel(String(repeating: "e", count: 32)), "a job that isn't there")
        XCTAssertEqual(saves.rows(at: 2).count, 2)
        // Old jobs are forgotten, so the list can't grow for ever.
        for n in 0..<100 { _ = saves.receive(try report(1, "done", id: String(format: "%032x", n + 1), bytes: 100), at: 3) }
        XCTAssertTrue(saves.rows(at: 3 + USBPCSaves.remembered).filter { !$0.cancelling }.isEmpty)
        saves.removeAll()
        XCTAssertTrue(saves.rows(at: 3).isEmpty)
    }
}
