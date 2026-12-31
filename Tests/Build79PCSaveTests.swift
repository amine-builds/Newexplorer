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

    /// The PC went away, and Cancel got no answer. Nothing runs any more, so the report counts nothing, before Hide and after it. The bar goes on warning.
    func testB85ASaveThatIsNotHeardAnyMoreIsNotCounted() throws {
        let saves = USBPCSaves()
        func count(_ now: TimeInterval) -> Int { NXReportScreen.copies(own: false, pc: [], saves: saves.rows(at: now)) }
        _ = saves.receive(try report(1, "copying"), at: 10)
        XCTAssertEqual(count(17), 1)
        XCTAssertEqual(count(19), 0, "nothing was heard for 8 seconds")
        XCTAssertTrue(saves.cancel(job))
        for later in [19.0, 80, 3600] {
            XCTAssertEqual(count(later), 0)
            XCTAssertEqual(saves.rows(at: later).first?.line, "Cancel not confirmed · the PC isn't answering")
        }
        saves.hide(job)
        XCTAssertTrue(saves.rows(at: 3601).isEmpty)
        XCTAssertEqual(count(3601), 0, "the same after Hide")
        _ = saves.receive(try report(2, "copying"), at: 3602)
        XCTAssertEqual(count(3602), 1, "it is heard again")
    }

    /// What the report counts and whose copies keep the Wi-Fi link, with a clock of its own. In front a copy that isn't heard any more gives the link
    /// to a second PC after 8 seconds. In the background it keeps it for six minutes, because the PC may go on by itself.
    func testB85APausedAndASilentSaveCountNothingAndKeepTheLink() throws {
        var saves = USBPCSaves()
        func count(_ now: TimeInterval) -> Int { NXReportScreen.copies(own: false, pc: [], saves: saves.rows(at: now)) }
        func inFront(_ now: TimeInterval) -> Bool { !saves.open(for: USBPCCopies.silence, at: now).isEmpty }
        func inBackground(_ now: TimeInterval) -> Bool { !saves.open(for: USBPCCopies.patience, at: now).isEmpty }
        func check(_ now: TimeInterval, _ number: Int, front: Bool, background: Bool, line: UInt = #line) {
            XCTAssertEqual(count(now), number, "the count at \(now)", line: line)
            XCTAssertEqual(inFront(now), front, "in front at \(now)", line: line)
            XCTAssertEqual(inBackground(now), background, "in the background at \(now)", line: line)
        }

        // Paused on the PC, then resumed until the end.
        _ = saves.receive(try report(1, "copying"), at: 10)
        check(10, 1, front: true, background: true)
        _ = saves.receive(try report(2, "paused"), at: 12)
        check(12, 0, front: true, background: true)
        check(71, 0, front: true, background: true)
        _ = saves.receive(try report(3, "copying"), at: 72)
        check(72, 1, front: true, background: true)
        _ = saves.receive(try report(4, "done", bytes: 100), at: 75)
        check(77.9, 0, front: true, background: true)
        check(78, 0, front: false, background: false)

        // Paused, then cancelled.
        saves = USBPCSaves()
        _ = saves.receive(try report(1, "paused"), at: 10)
        _ = saves.receive(try report(2, "cancelled"), at: 20)
        check(22.9, 0, front: true, background: true)
        check(23, 0, front: false, background: false)

        // Nothing is heard any more, and nobody presses Cancel. The bar is gone after a minute.
        saves = USBPCSaves()
        _ = saves.receive(try report(1, "copying"), at: 10)
        check(17.9, 1, front: true, background: true)
        check(18, 0, front: false, background: true)
        XCTAssertEqual(saves.rows(at: 69).first?.line, "Waiting for the PC…")
        check(69, 0, front: false, background: true)
        XCTAssertTrue(saves.rows(at: 70).isEmpty)
        check(70, 0, front: false, background: true)
        check(369, 0, front: false, background: true)
        check(370, 0, front: false, background: false)

        // With a Cancel that got no answer: the same, before Hide and after it. The PC may still have to hear it.
        saves = USBPCSaves()
        _ = saves.receive(try report(1, "copying"), at: 10)
        XCTAssertTrue(saves.cancel(job))
        check(18, 0, front: false, background: true)
        saves.hide(job)
        check(20, 0, front: false, background: true)
        check(370, 0, front: false, background: false)
    }

    func testB85ASendKeepsTheLinkUntilItIsOver() throws {
        func send(_ id: String, _ started: Int, _ state: String, index: Int = 1, count: Int = 1) throws -> USBPCTransferSnapshot {
            try XCTUnwrap(USBPCTransferSnapshot(query: ["id": id, "started": String(started), "index": String(index), "count": String(count), "bytes": "5",
                                                        "total": "10", "speed": "1", "state": state, "direction": "PC to iPhone"]))
        }
        for end in ["done", "failed", "cancelled"] {
            var copies = USBPCCopies()
            copies.receive(try send("film", 1, "copying"), at: 10)
            copies.receive(try send("photo", 2, "copying"), at: 10)
            copies.receive(try send("film", 1, end), at: 11)
            XCTAssertEqual(copies.open(for: USBPCCopies.patience, at: 14).count, 1, "the photo, after \(end)")
            copies.receive(try send("photo", 2, end), at: 15)
            XCTAssertEqual(copies.open(for: USBPCCopies.patience, at: 17.9).count, 1, "the last answer goes first, after \(end)")
            XCTAssertTrue(copies.open(for: USBPCCopies.patience, at: 18).isEmpty, end)
        }
        // Not heard any more, between two files too.
        for (state, count) in [("copying", 1), ("done", 2)] {
            var copies = USBPCCopies()
            copies.receive(try send("film", 1, state, count: count), at: 10)
            XCTAssertTrue(copies.here(at: 18).isEmpty)
            XCTAssertTrue(copies.open(for: USBPCCopies.silence, at: 18).isEmpty)
            XCTAssertEqual(copies.open(for: USBPCCopies.patience, at: 369).count, 1)
            XCTAssertTrue(copies.open(for: USBPCCopies.patience, at: 370).isEmpty)
            copies.receive(try send("film", 3, "copying", index: count, count: count), at: 60)
            XCTAssertEqual(copies.here(at: 61).filter(\.runs).count, 1, "it goes on")
        }
    }

    // MARK: Build 85: every copy that runs, beside the one bar

    /// What a PC sends here. Each file has a start of its own on this iPhone's clock.
    private func send(_ id: String, _ started: Int, _ state: String, bytes: Int = 50, index: Int = 1, count: Int = 1, pc: String? = "A") throws -> USBPCTransferSnapshot {
        var snapshot = try XCTUnwrap(USBPCTransferSnapshot(query: ["id": id, "started": String(started), "name": id, "index": String(index), "count": String(count),
                                                                   "bytes": String(bytes), "total": "100", "speed": "9", "state": state, "direction": "PC to iPhone"]))
        snapshot.pc = pc
        return snapshot
    }
    private func running(_ copies: USBPCCopies, at now: TimeInterval) -> Set<String> { Set(copies.here(at: now).filter(\.runs).map(\.job)) }

    /// A film is sent, then a photo by itself. The bar belongs to the photo from then on. Whichever ends first, the other one goes on counting.
    func testB85AnOlderSendGoesOnWhenANewerOneEnds() throws {
        var copies = USBPCCopies(), bar = USBPCReportOrder()
        for one in [try send("film", 1, "copying"), try send("photo", 2, "copying")] { copies.receive(one, at: 10); XCTAssertTrue(bar.accept(one)) }
        XCTAssertEqual(running(copies, at: 10), ["film", "photo"])
        copies.receive(try send("photo", 2, "done", bytes: 100), at: 11)
        XCTAssertEqual(running(copies, at: 11), ["film"])
        XCTAssertEqual(copies.here(at: 11).count, 2, "the photo stays a moment, so the PC gets its last answer")
        var time = 11.0
        for step in 1...40 {
            time += 0.35
            let film = try send("film", 1, "copying", bytes: 50 + step)
            XCTAssertFalse(bar.accept(film), "the bar isn't given back")
            copies.receive(film, at: time)
            XCTAssertEqual(running(copies, at: time), ["film"])
        }
        XCTAssertEqual(copies.here(at: time).map(\.job), ["film"])
        copies.receive(try send("film", 1, "done", bytes: 100), at: time)
        XCTAssertTrue(running(copies, at: time).isEmpty)
        XCTAssertEqual(copies.nextEnd(after: time), time + USBPCCopies.shown)
        XCTAssertTrue(copies.here(at: time + USBPCCopies.shown).isEmpty)
        XCTAssertNil(copies.nextEnd(after: time + USBPCCopies.shown))

        // The film ends first.
        copies = USBPCCopies()
        for one in [try send("film", 1, "copying"), try send("photo", 2, "copying")] { copies.receive(one, at: 10) }
        copies.receive(try send("film", 1, "done", bytes: 100), at: 11)
        XCTAssertEqual(running(copies, at: 12), ["photo"])
        copies.receive(try send("photo", 2, "failed"), at: 13)
        XCTAssertTrue(running(copies, at: 13).isEmpty)
    }

    /// Each one lives from its own updates, and nothing that comes late starts one again.
    func testB85EachCopyRunsOutByItsOwnUpdates() throws {
        var copies = USBPCCopies()
        copies.receive(try send("film", 1, "copying"), at: 10)
        copies.receive(try send("photo", 2, "copying"), at: 15)
        XCTAssertEqual(copies.nextEnd(after: 15), 18)
        XCTAssertEqual(running(copies, at: 18), ["photo"], "nothing was heard of the film for 8 seconds")
        copies.receive(try send("film", 1, "copying", bytes: 60), at: 20)
        XCTAssertEqual(running(copies, at: 20), ["film", "photo"], "it is heard again")
        copies.receive(try send("film", 1, "cancelled"), at: 21)
        copies.receive(try send("film", 1, "copying", bytes: 70), at: 21.1)
        XCTAssertEqual(running(copies, at: 21.1), ["photo"], "too late")
        // The same job of another PC, or of one that came with the PIN, is another copy.
        copies.receive(try send("photo", 3, "copying", pc: "B"), at: 22)
        copies.receive(try send("photo", 4, "copying", pc: nil), at: 22)
        XCTAssertEqual(copies.here(at: 22).filter(\.runs).count, 3)
        copies.receive(try send("photo", 3, "done", bytes: 100, pc: "B"), at: 22.5)
        XCTAssertEqual(Set(copies.here(at: 22.5).filter(\.runs).map(\.pc)), ["A", nil])
    }

    /// Several files in one go: it runs from the first one to the last one, also between two, and also when one is tried again.
    func testB85SeveralFilesInOneGoAreOneCopyUntilTheLastOne() throws {
        var copies = USBPCCopies()
        copies.receive(try send("batch", 1, "copying", count: 3), at: 10)
        copies.receive(try send("batch", 1, "done", bytes: 100, count: 3), at: 11)
        XCTAssertEqual(running(copies, at: 15), ["batch"], "the next one follows")
        copies.receive(try send("batch", 2, "copying", bytes: 90, index: 2, count: 3), at: 16)
        copies.receive(try send("batch", 3, "copying", bytes: 4, index: 2, count: 3), at: 17)
        copies.receive(try send("batch", 2, "failed", index: 2, count: 3), at: 17.1)
        XCTAssertEqual(running(copies, at: 24), ["batch"], "the end of the first try is not the end of the second one")
        copies.receive(try send("batch", 4, "done", bytes: 100, index: 3, count: 3), at: 25)
        XCTAssertTrue(running(copies, at: 25).isEmpty)

        // The save of a Companion before Build 79: one start for all files, and the report's number says what is newer.
        copies = USBPCCopies()
        copies.receive(try report(1, "copying", count: 2, control: false), at: 10)
        copies.receive(try report(2, "copying", index: 2, count: 2, control: false), at: 11)
        copies.receive(try report(4, "done", bytes: 100, index: 2, count: 2, control: false), at: 12)
        copies.receive(try report(3, "copying", bytes: 99, index: 2, count: 2, control: false), at: 12.1)
        XCTAssertEqual(copies.here(at: 12.1).map(\.runs), [false])
        XCTAssertEqual(copies.here(at: 12.1).map(\.sends), [false])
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
