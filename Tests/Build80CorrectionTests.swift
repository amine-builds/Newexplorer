import Foundation
import XCTest
@testable import Newexplorer

/// Build 80, corrections round 1 (R1-01 to R1-09): the iPhone's parts.
final class Build80CorrectionTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NX80-r1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sub"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    private func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: url(name)) }
    private func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
    private func date(_ name: String) throws -> Date {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url(name).path)[.modificationDate] as? Date)
    }
    private func setDate(_ name: String, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url(name).path)
    }

    /// Rewritten in place with the same length, with its old date set back.
    private func rewriteInPlace(_ name: String) throws {
        let old = try date(name)
        Thread.sleep(forTimeInterval: 0.05)
        let handle = try FileHandle(forWritingTo: url(name))
        try handle.write(contentsOf: Data("NEWS words".utf8))
        try handle.close()
        try setDate(name, old)
    }

    /// Replaced by another file with the same length and date.
    private func replace(_ name: String) throws {
        let old = try date(name)
        let other = url("Sub/.other-" + UUID().uuidString)
        try Data("NEWS words".utf8).write(to: other)
        try setDate("Sub/" + other.lastPathComponent, old)
        XCTAssertEqual(Foundation.rename(other.path, url(name).path), 0)
    }

    // MARK: R1-07

    func testR107NoSearchAfterADeletionOnceThePageIsClosedOrTheAppLeft() {
        XCTAssertTrue(ReportView.searchesAfterDeletion(pageClosed: false, appLeft: false))
        XCTAssertFalse(ReportView.searchesAfterDeletion(pageClosed: true, appLeft: false))
        XCTAssertFalse(ReportView.searchesAfterDeletion(pageClosed: false, appLeft: true))
        XCTAssertFalse(ReportView.searchesAfterDeletion(pageClosed: true, appLeft: true))
    }

    // MARK: R1-06

    @MainActor
    func testR106TwoCallsInARowSendOnce() async {
        let defaults = UserDefaults(suiteName: "B80-r1-06-" + UUID().uuidString)!
        let sender = NXReportSender(defaults: defaults)
        var sends = 0
        sender.makeBody = { Data("{}".utf8) }
        sender.configure { _ in NXReportTarget(supportsReport: true, fromPane: false, send: { _ in sends += 1; return .sent }) }
        sender.send(from: .settings)
        sender.send(from: .settings)
        XCTAssertTrue(sender.sending)
        for _ in 0..<50 where sender.sending { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(sender.sending)
        XCTAssertEqual(sends, 1)
    }

    @MainActor
    func testR106AnOpenPaneWithoutAnAnswerLeadsToOneMoreTry() async {
        let defaults = UserDefaults(suiteName: "B80-r1-06b-" + UUID().uuidString)!
        let sender = NXReportSender(defaults: defaults)
        sender.makeBody = { Data("{}".utf8) }
        var asked: [Bool] = []
        var paneSends = 0, freshSends = 0
        sender.configure { fresh in
            asked.append(fresh)
            if fresh { return NXReportTarget(supportsReport: true, fromPane: false, send: { _ in freshSends += 1; return .sent }) }
            return NXReportTarget(supportsReport: true, fromPane: true, send: { _ in paneSends += 1; throw URLError(.networkConnectionLost) })
        }
        await sender.run(marked: false)
        XCTAssertEqual(asked, [false, true])
        XCTAssertEqual(paneSends, 1)
        XCTAssertEqual(freshSends, 1)
        XCTAssertEqual(sender.notice, NXSendReport.Outcome.sent.text)
        // An HTTP answer such as 409 leads to no other try.
        asked = []
        sender.configure { fresh in
            asked.append(fresh)
            return NXReportTarget(supportsReport: true, fromPane: true, send: { _ in .noFolder })
        }
        await sender.run(marked: false)
        XCTAssertEqual(asked, [false])
        XCTAssertEqual(sender.notice, NXSendReport.Outcome.noFolder.text)
    }

    // MARK: R1-03

    func testR103SomeoneElsesLatestReportIsNamedInWords() {
        let body = Data(#"{"error":"name_taken"}"#.utf8)
        XCTAssertEqual(NXSendReport.outcome(status: 409, body: body), .nameTaken)
        XCTAssertEqual(NXSendReport.Outcome.nameTaken.text,
                       "There is already a file named LATEST-REPORT.md in that folder that NewExplorer didn't make. Rename it or choose another folder.")
    }

    // MARK: R1-01

    func testR101AFileRewrittenOrReplacedWithTheSameSizeAndDateStays() throws {
        let changes: [(String, (String) throws -> Void)] = [("rewritten", { try self.rewriteInPlace($0) }), ("replaced", { try self.replace($0) })]
        for (label, change) in changes {
            try write("a.txt", "same words"); try write("b.txt", "same words")
            let roots = [ScanRoot(url: root)]
            let report = try ScanReport.scan(roots)
            XCTAssertEqual(report.groups, [["a.txt", "b.txt"]], label)
            let before = try date("b.txt")
            try change("b.txt")
            XCTAssertEqual(try date("b.txt"), before, label)
            let outcome = report.deleteSelection(files: ["b.txt"], emptyFolders: [], in: roots)
            XCTAssertTrue(outcome.deleted.isEmpty, label)
            XCTAssertEqual(outcome.failures.count, 1, label)
            XCTAssertEqual(try String(contentsOf: url("b.txt"), encoding: .utf8), "NEWS words", label)
        }
    }

    func testR101TheSameChangesToTheCopyToKeepKeepTheChosenOne() throws {
        let changes: [(String, (String) throws -> Void)] = [("rewritten", { try self.rewriteInPlace($0) }), ("replaced", { try self.replace($0) })]
        for (label, change) in changes {
            try write("a.txt", "same words"); try write("b.txt", "same words")
            let roots = [ScanRoot(url: root)]
            let report = try ScanReport.scan(roots)
            try change("a.txt")
            let outcome = report.deleteSelection(files: ["b.txt"], emptyFolders: [], in: roots)
            XCTAssertTrue(outcome.deleted.isEmpty, label)
            XCTAssertTrue(exists("b.txt"), label)
        }
    }

    func testR101UnchangedFilesAreDeletedAsBefore() throws {
        try write("a.txt", "same words"); try write("b.txt", "same words"); try write("big.bin", "only one of these")
        let roots = [ScanRoot(url: root)]
        let report = try ScanReport.scan(roots)
        XCTAssertTrue(report.largestFiles.contains { $0.path == "big.bin" })
        XCTAssertEqual(Set(report.fileRevisions.keys), ["a.txt", "b.txt", "big.bin"])
        let outcome = report.deleteSelection(files: ["b.txt", "big.bin"], emptyFolders: [], in: roots)
        XCTAssertEqual(outcome.deleted, ["b.txt", "big.bin"])
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertNil(report.without(["b.txt"]).fileRevisions["b.txt"])
    }
}
