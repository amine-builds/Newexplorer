import XCTest
@testable import Newexplorer

/// Build 85: what was done stands in the log in its order, with what was slow and when the screen didn't answer.
final class StepsTests: XCTestCase {
    var folder: URL!
    var log: NXDiagnostics!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("steps-\(UUID().uuidString)", isDirectory: true)
        log = NXDiagnostics(directory: folder)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func rows(_ stage: String) async throws -> [[String: Any]] {
        try await log.records().split(separator: 10).compactMap { (try JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
            .filter { $0["stage"] as? String == stage }
    }

    func testStepsStandInTheirOrder() async throws {
        NXStep.ended(.openFolder, at: .pc(.usb), count: 48, began: 100, now: 100.31, log: log)
        NXStep.did(.cut, at: .pc(.usb), count: 2, log: log)
        NXStep.did(.tab, kind: "tab_3", log: log)
        let found = try await rows("step")
        XCTAssertEqual(found.map { $0["doing"] as? String }, ["open_folder", "cut", "tab"])
        XCTAssertEqual(found[0]["place"] as? String, "pc")
        XCTAssertEqual(found[0]["transport"] as? String, "usb")
        XCTAssertEqual(found[0]["count"] as? Int, 48)
        XCTAssertEqual(found[0]["elapsed_ms"] as? Int, 310)
        XCTAssertEqual(found[2]["kind"] as? String, "tab_3")
        XCTAssertTrue(found.allSatisfy { $0["slow"] == nil && $0["src_line"] == nil })
    }

    func testAFolderIsSlowAfterOneSecondAndAFileAfterTwo() async throws {
        NXStep.ended(.openFolder, began: 0, now: 1.0, log: log)
        NXStep.ended(.openFolder, began: 0, now: 1.1, log: log); let line = #line
        NXStep.ended(.openFile, began: 0, now: 1.9, log: log)
        NXStep.ended(.openFile, began: 0, now: 2.1, log: log)
        NXStep.ended(.copy, began: 0, now: 90, log: log)
        let found = try await rows("step")
        XCTAssertEqual(found.map { $0["slow"] as? Bool ?? false }, [false, true, false, true, false])
        XCTAssertEqual(found[1]["src_file"] as? String, "StepsTests")
        XCTAssertEqual(found[1]["src_line"] as? Int, line)
    }

    /// Error on purpose 18: the folder of December 24, where iOS was asked for the iCloud state of each file.
    func testASlowFolderSaysWhereTheTimeWent() async throws {
        let parts = NXParts()
        let slow = folder.appendingPathComponent("many", isDirectory: true)
        try FileManager.default.createDirectory(at: slow, withIntermediateDirectories: true)
        for n in 0..<20 { try Data([1]).write(to: slow.appendingPathComponent("\(n).txt")) }
        let entries = try await NXParts.$current.withValue(parts) { try await Directory.list(.local(slow)) }
        XCTAssertEqual(entries.count, 20)
        for part in ["list_ms", "facts_ms", "sort_ms"] { XCTAssertNotNil(parts.milliseconds[part], part) }
        parts.add(.icloud, 2.61)
        NXStep.ended(.openFolder, at: .icloud, count: 20, began: 0, now: 3.02, parts: parts, log: log)
        NXStep.ended(.openFolder, at: .icloud, count: 20, began: 0, now: 0.2, parts: parts, log: log)
        let found = try await rows("step")
        XCTAssertEqual(found[0]["icloud_ms"] as? Int, 2610)
        XCTAssertNil(found[1]["icloud_ms"], "a quick folder needs no explanation")
    }

    func testARunThatEndedInFrontIsSaidAtTheNextStart() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "steps-\(UUID().uuidString)"))
        NXStep.launched(defaults: defaults, log: log)
        NXStep.front(defaults: defaults, log: log)
        NXStep.front(defaults: defaults, log: log)
        NXStep.launched(defaults: defaults, log: log)
        NXStep.front(defaults: defaults, log: log)
        NXStep.behind(defaults: defaults, log: log)
        NXStep.launched(defaults: defaults, log: log)
        let starts = try await rows("launch"), steps = try await rows("step")
        XCTAssertEqual(starts.map { $0["state"] as? String }, [nil, "front", "behind"])
        XCTAssertEqual(steps.map { $0["doing"] as? String }, ["front", "front", "behind"], "the same twice is one step")
        let kept = try String(contentsOf: folder.appendingPathComponent("problems.jsonl"), encoding: .utf8)
        XCTAssertEqual(kept.split(separator: "\n").count, 1, "only the run that ended in front stands with the problems")
    }

    /// Error on purpose 17: the thread of the screen is busy for two seconds (here a thread that stands for it, for 0.9 s).
    func testAScreenThatDoesNotAnswerLeavesOneLine() async throws {
        let screen = DispatchQueue(label: "screen")
        let watch = NXStuckWatch(screen: screen, log: log)
        NXStep.did(.openFolder, log: log)
        watch.start()
        try await Task.sleep(nanoseconds: 700_000_000)
        screen.async { Thread.sleep(forTimeInterval: 0.9) }
        try await Task.sleep(nanoseconds: 1_300_000_000)
        watch.stop()
        let found = try await rows("stuck")
        XCTAssertEqual(found.count, 1, "one line, also when it was asked nothing more meanwhile")
        let time = try XCTUnwrap(found.first?["elapsed_ms"] as? Int)
        XCTAssertTrue((500...1_200).contains(time), "\(time)")
        XCTAssertEqual(found.first?["doing"] as? String, "open_folder")
    }

    func testBehindAnotherAppNothingIsStuck() async throws {
        let screen = DispatchQueue(label: "screen")
        let watch = NXStuckWatch(screen: screen, log: log)
        watch.start()
        try await Task.sleep(nanoseconds: 400_000_000)
        screen.async { Thread.sleep(forTimeInterval: 0.8) }
        try await Task.sleep(nanoseconds: 300_000_000)
        watch.stop()
        try await Task.sleep(nanoseconds: 800_000_000)
        let found = try await rows("stuck")
        XCTAssertTrue(found.isEmpty)
    }

    #if os(iOS)
    func testTheTestsHaveAFolderOfTheirOwn() async throws {
        let id = NXDiagnostics.newID()
        NXDiagnostics.shared.event("range_resume", id: id)
        _ = try await NXDiagnostics.shared.records()
        let own = FileManager.default.temporaryDirectory.appendingPathComponent("Diagnostics-of-tests/recent.jsonl")
        XCTAssertTrue(try String(contentsOf: own, encoding: .utf8).contains(id))
    }
    #endif
}
