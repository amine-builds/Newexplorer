import Foundation
import XCTest
@testable import Newexplorer

final class Build72Tests: XCTestCase {
    func testPartialBatchRollback() async throws {
        let root = Files.fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Files.fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? Files.fm.removeItem(at: root) }
        let names = ["a", "b", "occupied"]
        for name in names { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        func entry(_ n: String) -> Entry { Entry(id: n, name: n, isFolder: false, bytes: 1, date: nil) }
        do {
            _ = try await BatchRenameExecutor.execute([(entry("a"), "first"), (entry("b"), "occupied")], at: .local(root))
            XCTFail("Replaced an occupied destination")
        } catch {
            XCTAssertEqual(try Files.fm.contentsOfDirectory(atPath: root.path).sorted(), names)
            for name in names {
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), Data(name.utf8))
            }
        }
    }

    func testMoveRejectsSkippedAndLateChildren() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Files.fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? Files.fm.removeItem(at: root) }
        let meter = TransferMeter()
        let snapshot = try Files.moveSnapshot(root, meter: meter)
        let child = root.appendingPathComponent("added")
        try Data("keep".utf8).write(to: child)
        XCTAssertThrowsError(try Files.remove(root, ifUnchanged: snapshot, meter: meter))
        XCTAssertEqual(try Data(contentsOf: child), Data("keep".utf8))
        try Data().write(to: root.appendingPathComponent(".NX-keep"))
        XCTAssertThrowsError(try Files.moveSnapshot(root, meter: meter))
    }

    func testDiagnosticSnapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let diag = NXDiagnostics(directory: root, limit: 1000)
        for i in 0..<16 { diag.event("sample", id: "private/path.jpg", item: i) }
        let op = NXDiagnostics.newID()
        diag.event("commit_unknown", id: op, bytes: 512)
        let url = try await diag.export()
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertLessThanOrEqual(text.utf8.count, 2000)
        XCTAssertTrue(text.contains(op))
        XCTAssertTrue(text.contains("commit_unknown"))
        XCTAssertFalse(text.contains("private"))
    }
}
