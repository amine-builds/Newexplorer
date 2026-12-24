import XCTest
@testable import Newexplorer

/// Build 81: "Name already exists". Stop, and a tap beside the question, end the copy and leave the file that was there as
/// it is. UITests/QuestionTouchTests.swift does both with a finger.
final class NameExistsTests: XCTestCase {
    @MainActor func testStopAndATapBesideKeepTheFileThatWasThere() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let target = base.appendingPathComponent("Target")
        try Files.fm.createDirectory(at: target, withIntermediateDirectories: false)
        let old = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }), new = Data("the file to copy".utf8)
        let source = base.appendingPathComponent("note.txt"), there = target.appendingPathComponent("note.txt")
        try new.write(to: source)
        try old.write(to: there)
        let date = try XCTUnwrap(Files.fm.attributesOfItem(atPath: there.path)[.modificationDate] as? Date)
        let row = Entry(id: "note.txt", name: "note.txt", isFolder: false, bytes: Int64(new.count), date: nil)

        for (name, answer) in [("Stop", { (center: TransferCenter) in center.choose(.stop, forAll: false) }),
                               // What iOS does when the question is closed without a choice.
                               ("a tap beside", { (center: TransferCenter) in center.asking = false })] {
            let center = TransferCenter()
            let ended = expectation(description: name)
            var result: TransferCenter.Report?
            center.start([row], from: .local(base), to: .local(target), move: false) { result = $0; ended.fulfill() }
            for _ in 0..<500 where !center.asking { try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertEqual(center.prompt?.name, "note.txt", name)
            XCTAssertTrue(center.asking, name)
            answer(center)
            await fulfillment(of: [ended], timeout: 20)
            XCTAssertFalse(center.running, name)
            XCTAssertNil(center.prompt, name)
            XCTAssertEqual(result?.done, 0, name)
            XCTAssertEqual(result?.stopped, true, name)
            XCTAssertEqual(try Data(contentsOf: there), old, name)
            XCTAssertEqual(try Files.fm.attributesOfItem(atPath: there.path)[.modificationDate] as? Date, date, name)
            XCTAssertEqual(try Files.fm.contentsOfDirectory(atPath: target.path), ["note.txt"], name)
            XCTAssertEqual(try Data(contentsOf: source), new, name)
        }
    }
}
