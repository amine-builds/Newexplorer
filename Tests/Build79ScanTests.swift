import Foundation
import XCTest
@testable import Newexplorer

/// Build 79 (NX079-01): the duplicate search can be stopped, never looks finished when it was stopped, and nothing is
/// deleted that isn't still what the search found.
final class Build79ScanTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NX79-scan-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sub"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(name))
    }
    private func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) }

    /// Two files of the same size that take a while to read, without taking space.
    private func bigPair(_ megabytes: Int = 1024) throws {
        for name in ["one.bin", "Sub/two.bin"] {
            let url = root.appendingPathComponent(name)
            try Data([1]).write(to: url)
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: UInt64(megabytes) << 20)
            try file.close()
        }
    }

    /// Runs a search on a thread of its own and gives back how it ended.
    private func start(_ control: ScanControl) -> (done: XCTestExpectation, result: Box) {
        let done = expectation(description: "the worker ended"), box = Box(), roots = [ScanRoot(url: root)]
        Thread.detachNewThread {
            box.value = Result { try ScanReport.scan(roots, control: control) }
            done.fulfill()
        }
        return (done, box)
    }
    private final class Box: @unchecked Sendable { var value: Result<ScanReport, Error>? }

    private func wait(_ seconds: TimeInterval, _ what: String, until ready: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !ready() && Date() < end { Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertTrue(ready(), what)
    }

    func testItCountsWhatItDoesAndFindsWhatItFoundBefore() throws {
        try write("a.txt", "same words"); try write("Sub/b.txt", "same words"); try write("c.txt", "other word")
        try write("alone.txt", "longer than all the others")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Empty"), withIntermediateDirectories: false)
        let control = ScanControl()
        let report = try ScanReport.scan([ScanRoot(url: root)], control: control)
        XCTAssertEqual(report.groups, [["Sub/b.txt", "a.txt"]])
        XCTAssertEqual(report.reclaimable, 10)
        XCTAssertEqual(report.emptyFolders, ["Empty"])
        XCTAssertEqual(report.largestFiles.first?.path, "alone.txt")
        XCTAssertEqual(report.skipped, 0)
        let counts = control.counts
        XCTAssertEqual(counts.files, 4)
        XCTAssertEqual(counts.folders, 3, "the top, Sub and Empty")
        XCTAssertEqual(counts.toCompare, 3, "only files of the same size are read")
        XCTAssertEqual(counts.compared, 3)
        XCTAssertEqual(counts.bytesCompared, 30)
        XCTAssertEqual(counts.phase, .sorting)
        // Every file it found has the date a deletion compares with.
        XCTAssertEqual(Set(report.fileDates.keys), Set(report.fileSizes.keys))
    }

    func testCancelReachesTheWorkerInTheMiddleOfAFile() throws {
        try bigPair()
        let control = ScanControl()
        let run = start(control)
        wait(20, "it is reading") { control.counts.bytesCompared > 0 }
        control.stop(.cancelled)
        wait(for: [run.done], timeout: 5)
        XCTAssertThrowsError(try XCTUnwrap(run.result.value).get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertLessThan(control.counts.bytesCompared, control.counts.bytesToCompare)
    }

    func testLeavingTheAppInterruptsAndIsNeverAFinishedSearch() throws {
        try bigPair()
        let control = ScanControl()
        let run = start(control)
        wait(20, "it is reading") { control.counts.bytesCompared > 0 }
        control.stop(.interrupted)
        // A Cancel after that doesn't change why it stopped.
        control.stop(.cancelled)
        wait(for: [run.done], timeout: 5)
        XCTAssertThrowsError(try XCTUnwrap(run.result.value).get()) { error in
            XCTAssertTrue(error is ScanControl.Interrupted)
            XCTAssertTrue(error.localizedDescription.contains("interrupted"), error.localizedDescription)
        }
        XCTAssertEqual(control.stopReason, .interrupted)
    }

    func testCancelEndsAWaitForAFileThatSomethingElseHolds() throws {
        try write("a.txt", "same words"); try write("Sub/b.txt", "same words")
        let held = root.appendingPathComponent("a.txt")
        let holding = expectation(description: "the file is held"), letGo = expectation(description: "the file is let go")
        let release = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var error: NSError?
            NSFileCoordinator().coordinate(writingItemAt: held, options: [], error: &error) { _ in
                holding.fulfill()
                release.wait()
            }
            letGo.fulfill()
        }
        wait(for: [holding], timeout: 10)
        let control = ScanControl()
        let run = start(control)
        // Both files are the same size, so it has to read the held one and can't get past it.
        Thread.sleep(forTimeInterval: 1)
        XCTAssertNil(run.result.value, "it waits for the file")
        let pressed = Date()
        control.stop(.cancelled)
        wait(for: [run.done], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(pressed), 1.5)
        XCTAssertThrowsError(try XCTUnwrap(run.result.value).get()) { XCTAssertTrue($0 is CancellationError, "not a skipped file") }
        release.signal()
        wait(for: [letGo], timeout: 10)
    }

    func testAStopBeforeItStartsMeansNoResult() throws {
        try write("a.txt", "x")
        let control = ScanControl()
        control.stop(.cancelled)
        XCTAssertThrowsError(try ScanReport.scan([ScanRoot(url: root)], control: control)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(try control.waiting {}) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(control.counts.files, 0)
    }

    func testAFileThatChangedSinceTheSearchIsNotDeleted() throws {
        for name in ["a.txt", "b.txt", "c.txt"] { try write(name, "same words") }
        let roots = [ScanRoot(url: root)]
        let report = try ScanReport.scan(roots)
        XCTAssertEqual(report.groups, [["a.txt", "b.txt", "c.txt"]])
        // The same length, written later.
        Thread.sleep(forTimeInterval: 0.05)
        try write("b.txt", "NEWS words")
        let outcome = report.deleteSelection(files: ["b.txt", "c.txt"], emptyFolders: [], in: roots)
        XCTAssertEqual(outcome.deleted, ["c.txt"])
        XCTAssertEqual(outcome.deletedFiles, 1)
        XCTAssertEqual(outcome.failures.count, 1)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("b.txt"), encoding: .utf8), "NEWS words")
        XCTAssertTrue(exists("a.txt") && !exists("c.txt"))
    }

    func testTheLastCopyStaysWhenTheOneToKeepIsGoneOrChanged() throws {
        for (name, change) in [("gone", true), ("changed", false)] {
            try write("keep.txt", "same words"); try write("Sub/extra.txt", "same words")
            let roots = [ScanRoot(url: root)]
            let report = try ScanReport.scan(roots)
            Thread.sleep(forTimeInterval: 0.05)
            if change { try FileManager.default.removeItem(at: root.appendingPathComponent("keep.txt")) } else { try write("keep.txt", "new  words") }
            let outcome = report.deleteSelection(files: ["Sub/extra.txt"], emptyFolders: [], in: roots)
            XCTAssertTrue(outcome.deleted.isEmpty, name)
            XCTAssertEqual(outcome.failures.count, 1, name)
            XCTAssertTrue(exists("Sub/extra.txt"), name)
        }
    }

    func testEveryCopyPickedOnPurposeIsStillDeleted() throws {
        try write("a.txt", "same words"); try write("Sub/b.txt", "same words")
        let roots = [ScanRoot(url: root)]
        let report = try ScanReport.scan(roots)
        XCTAssertEqual(report.fullySelectedGroupCount(for: ["a.txt", "Sub/b.txt"]), 1)
        let outcome = report.deleteSelection(files: ["a.txt", "Sub/b.txt"], emptyFolders: [], in: roots)
        XCTAssertEqual(outcome.deletedFiles, 2)
        XCTAssertEqual(outcome.deletedBytes, 20)
        XCTAssertTrue(outcome.failures.isEmpty)
    }

    func testTheListIsRightAfterADeletionWithoutANewSearch() throws {
        for name in ["a.txt", "b.txt", "c.txt"] { try write(name, "same words") }
        try write("d.txt", "twins"); try write("e.txt", "twins")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Empty"), withIntermediateDirectories: false)
        let report = try ScanReport.scan([ScanRoot(url: root)])
        XCTAssertEqual(report.reclaimable, 25)
        let after = report.without(["c.txt", "e.txt", "Empty"])
        XCTAssertEqual(after.groups, [["a.txt", "b.txt"]])
        XCTAssertEqual(after.groupSizes, [10])
        XCTAssertEqual(after.reclaimable, 10)
        XCTAssertFalse(after.emptyFolders.contains("Empty"))
        XCTAssertFalse(after.largestFiles.contains { $0.path == "c.txt" })
        XCTAssertNil(after.fileSizes["c.txt"])
    }

    func testTheResultOfADeletionInWords() {
        var outcome = ScanReport.BatchDeleteOutcome()
        XCTAssertEqual(outcome.summary, "Nothing was deleted.")
        outcome.deletedFolders = 1
        XCTAssertEqual(outcome.summary, "Deleted 1 empty folder.")
        outcome.deletedFiles = 2
        outcome.failures = ["x"]
        XCTAssertTrue(outcome.summary.hasPrefix("Deleted 2 files ("), outcome.summary)
        XCTAssertTrue(outcome.summary.hasSuffix(" and 1 empty folder. 1 item stayed."), outcome.summary)
    }

    func testItSaysWhatItIsDoing() throws {
        final class Clock: @unchecked Sendable { var now: TimeInterval = 100 }
        let clock = Clock()
        let control = ScanControl(clock: { clock.now })
        control.foundFile()
        clock.now += 42
        XCTAssertEqual(control.status().line, "Looking through folders · 1 file · 0:42")
        XCTAssertNil(control.status().fraction)
        // A wait shows only once it is worth mentioning, and is counted.
        let wait = try control.waiting {}
        XCTAssertTrue(control.status().line.hasPrefix("Looking"))
        clock.now += 3
        XCTAssertEqual(control.status().line, "Waiting for a file provider or another app · 0:45")
        control.waited(wait)
        control.waited(wait)
        XCTAssertEqual(control.counts.waits, 1)
        XCTAssertEqual(control.counts.waited, 3, accuracy: 0.01)
        control.willCompare(files: 4, bytes: 200)
        control.enter(.contents)
        control.compared()
        control.read(50)
        XCTAssertEqual(control.status().line, "Comparing contents · 2 of 4 files · 0:45")
        XCTAssertEqual(control.status().fraction, 0.25)
        control.stop(.cancelled)
        XCTAssertTrue(control.status().line.hasPrefix("Stopping after the file being read"))
        XCTAssertEqual(ScanControl.time(3725), "1:02:05")
    }
}
