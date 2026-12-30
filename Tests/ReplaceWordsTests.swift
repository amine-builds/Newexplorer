import XCTest
@testable import Newexplorer

/// Build 84: what the app says before, at the end of and after a Replace on a server.
final class ReplaceWordsTests: XCTestCase {
    private func done(_ old: String, _ why: ReplaceEnd.Why) -> ReplaceEnd { ReplaceEnd(how: .done, old: old, oldStays: why) }

    func testTheQuestionForAFolder() {
        XCTAssertEqual(ReplaceWords.folderQuestion("Photos"),
                       "Replace puts the new folder in its place. The old one stays beside it as “Photos (replaced …)” until you delete it.")
        XCTAssertTrue(ReplaceWords.folderQuestion(".config").contains("“config (replaced …)”"), "its visible name has no dot at the start")
    }

    func testTheLineAtTheEnd() {
        let photos = done("Photos (replaced 2026-12-29 23.41)", .folder), letter = done("Letter (replaced 2026-12-29 23.41).pdf", .changed)
        XCTAssertNil(ReplaceWords.oldFolders([letter]))
        XCTAssertEqual(ReplaceWords.oldFolders([letter, photos]), "old folder kept as “Photos (replaced 2026-12-29 23.41)”")
        XCTAssertEqual(ReplaceWords.oldFolders([photos, photos, letter]), "2 old folders kept")
        XCTAssertNil(ReplaceWords.atTheEnd("Photos", photos), "the question has said it")
    }

    func testASingleOldFileThatHasToStay() {
        let old = "Letter (replaced 2026-12-29 23.41).pdf"
        XCTAssertEqual(ReplaceWords.atTheEnd("Letter.pdf", done(old, .changed)),
                       "“Letter.pdf” was changed on the server meanwhile. The old one is kept as “\(old)”.")
        XCTAssertEqual(ReplaceWords.atTheEnd("Letter.pdf", done(old, .untold)),
                       "The server can’t show whether the old “Letter.pdf” is unchanged, so it is kept as “\(old)”.")
        XCTAssertEqual(ReplaceWords.atTheEnd("Letter.pdf", done(old, .refused)),
                       "The server didn’t let the old “Letter.pdf” be deleted, so it is kept as “\(old)”.")
        XCTAssertEqual(ReplaceWords.stopped("Letter.pdf", ReplaceEnd(how: .changedMeanwhile, new: "Letter 2.pdf"), wasAsked: true, server: nil),
                       "“Letter.pdf” was changed on the server meanwhile, so it wasn’t replaced. The new one is “Letter 2.pdf”.")
    }

    func testAnUploadThatHasBrokenOff() {
        XCTAssertEqual(ReplaceWords.atTheEnd("Photos", ReplaceEnd(how: .notSure, new: "Photos (incomplete 2026-12-29 23.41)")),
                       "“Photos” may not be complete. What has arrived is “Photos (incomplete 2026-12-29 23.41)”.")
        XCTAssertNil(ReplaceWords.atTheEnd("Photos", ReplaceEnd(how: .notArrived)), "nothing is left")
    }

    func testTheReportOfACopy() {
        var report = TransferCenter.Report()
        XCTAssertNil(report.message)
        report.replaced = [("Photos", done("Photos (replaced 1)", .folder))]
        XCTAssertNil(report.message)
        XCTAssertEqual(report.oldFolders, "old folder kept as “Photos (replaced 1)”")
        report.failure = "The network connection was lost."
        report.replaced.append(("b", ReplaceEnd(how: .notSure, new: "b (incomplete 1)")))
        XCTAssertEqual(report.message, "The network connection was lost.\n“b” may not be complete. What has arrived is “b (incomplete 1)”.")
        report.failure = nil
        report.replaced = (1...7).map { ("\($0)", done("\($0) (replaced 1)", .untold)) }
        let lines = report.message?.components(separatedBy: "\n") ?? []
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines.last, "That happened to 4 more. Their names in the folder say it.")
    }

    func testTheNoticeAfterACleanUp() {
        var notice = ReplaceNotice(name: "Photos", old: "Photos", new: ["Photos 2"])
        XCTAssertEqual(ReplaceWords.cleanedUp(notice, in: "Backup"), "A Replace in “Backup” was interrupted. The old one is “Photos”, the new one is “Photos 2”.")
        XCTAssertEqual(ReplaceWords.cleanedUp(notice, in: nil), "A Replace was interrupted. The old one is “Photos”, the new one is “Photos 2”.")
        notice.new = []
        XCTAssertEqual(ReplaceWords.cleanedUp(notice, in: nil), "A Replace was interrupted. The old one is “Photos”.", "it says nothing about the new one")
        notice.old = "Photos (replaced 1)"
        notice.isDone = true
        notice.oldStays = .folder
        XCTAssertEqual(ReplaceWords.cleanedUp(notice, in: nil), "The old “Photos” is kept as “Photos (replaced 1)”.")
        notice = ReplaceNotice(name: "a.txt", old: nil, new: ["a (incomplete 1).txt"])
        XCTAssertEqual(ReplaceWords.cleanedUp(notice, in: "Backup"), "A copy into “Backup” was interrupted. The new one is “a (incomplete 1).txt”.")
        notice.new.append("a (incomplete 2).txt")
        XCTAssertEqual(ReplaceWords.cleanedUp(notice, in: nil), "A copy was interrupted. The new ones are “a (incomplete 1).txt” and “a (incomplete 2).txt”.")
        notice.parts = ["Photos", "Photos (replaced 1)"]
        XCTAssertTrue(ReplaceWords.cleanedUp(notice, in: nil).hasSuffix("“Photos” and in “Photos (replaced 1)”. Check both before you delete either."), "known issue 6")
    }

    /// Stop came when the first change was already on its way, and the end came later than two seconds after it.
    func testB84TheNoticeAfterALateEnd() {
        var notice = ReplaceNotice(name: "a.txt", old: nil, isDone: true, isLate: true)
        let first = "“a.txt” was already on its way when the transfer was stopped. "
        XCTAssertEqual(ReplaceWords.cleanedUp(notice, in: "Backup"), first + "It has arrived in “Backup”.")
        XCTAssertEqual(ReplaceWords.cleanedUp(notice, in: nil), first + "It has arrived.")
        notice.old = "a (replaced 1).txt"
        notice.oldStays = .refused
        XCTAssertEqual(ReplaceWords.cleanedUp(notice, in: nil), first + "It has arrived. The server didn’t let the old “a.txt” be deleted, so it is kept as “a (replaced 1).txt”.")
        notice = ReplaceNotice(name: "a.txt", old: nil, new: ["a 2.txt"], isDone: false, isLate: true)
        XCTAssertEqual(ReplaceWords.cleanedUp(notice, in: nil), first + "The server didn’t take it, and nothing was replaced. The new one is “a 2.txt”.")
        notice.isDone = nil
        XCTAssertEqual(ReplaceWords.cleanedUp(notice, in: nil), first + "The server didn’t confirm how it ended. Check both locations before you try again. The new one is “a 2.txt”.")
        XCTAssertEqual(ReplaceWords.atTheEnd("a.txt", ReplaceEnd(how: .stopped, new: "a 2.txt")), "The transfer was stopped, so “a.txt” wasn’t replaced. The new one is “a 2.txt”.")
    }

    /// Records of this build that were written before the two new fields.
    func testAnOlderNoticeCanStillBeRead() throws {
        let old = Data(#"{"name":"Photos","old":"Photos","new":["Photos 2"],"parts":[]}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ReplaceNotice.self, from: old), ReplaceNotice(name: "Photos", old: "Photos", new: ["Photos 2"]))
    }

    func testTheNameOfTheFolder() {
        func name(_ kind: String, _ path: String) -> String? { OperationScope(kind: kind, host: "h", port: 0, user: "", path: path).folderName }
        XCTAssertEqual(name("sftp", "/home/me/Backup"), "Backup")
        XCTAssertNil(name("webdav", "/"))
        XCTAssertEqual(name("smb", "stick:2026/december"), "december")
        XCTAssertEqual(name("smb", "stick:december"), "december")
        XCTAssertEqual(name("smb", "stick:"), "stick")
        XCTAssertNil(name("webdav", "/Backup/.NX-dir-1"), "a hidden name is never said")
    }

    // MARK: A whole copy

    @MainActor private func play(_ make: (URL) throws -> Entry, on server: (PlainWebDAVServer) -> Void,
                                 choose: ConflictChoice) async throws -> (TransferCenter.Prompt, TransferCenter.Report, PlainWebDAVServer) {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let item = try make(base), made = try PlainWebDAVServer()
        defer { made.stop() }
        let session = try await made.start()
        server(made)
        let center = TransferCenter()
        var report: TransferCenter.Report?
        center.start([item], from: .local(base), to: .webdav(session, "/"), move: false) { report = $0 }
        for _ in 0..<1000 where center.prompt == nil && center.running { try await Task.sleep(nanoseconds: 10_000_000) }
        let prompt = try XCTUnwrap(center.prompt)
        center.choose(choose, forAll: false)
        for _ in 0..<1000 where report == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        return (prompt, try XCTUnwrap(report), made)
    }

    @MainActor func testAFolderFromTheQuestionToTheEnd() async throws {
        let (prompt, report, server) = try await play({ base in
            let folder = base.appendingPathComponent("Photos")
            try Files.fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("new".utf8).write(to: folder.appendingPathComponent("a.jpg"))
            return Entry(id: "Photos", name: "Photos", isFolder: true, bytes: nil, date: nil)
        }, on: { $0.write("/Photos", nil) }, choose: .replace)
        XCTAssertTrue(prompt.canReplace)
        XCTAssertEqual(prompt.note, ReplaceWords.folderQuestion("Photos"))
        XCTAssertNil(report.failure)
        XCTAssertNil(report.message)
        let old = try XCTUnwrap(report.replaced.first?.end.old)
        XCTAssertEqual(report.oldFolders, "old folder kept as “\(old)”")
        XCTAssertNotNil(server.files["/" + old])
    }

    @MainActor func testAFileThatTheServerCantTellAnythingAbout() async throws {
        let (prompt, report, server) = try await play({ base in
            try Data("new".utf8).write(to: base.appendingPathComponent("a.txt"))
            return Entry(id: "a.txt", name: "a.txt", isFolder: false, bytes: 3, date: nil)
        }, on: { $0.write("/a.txt", "old", date: -1) }, choose: .replace)
        XCTAssertNil(prompt.note, "the question for a single file stays as it was")
        XCTAssertNil(report.oldFolders)
        let old = try XCTUnwrap(report.replaced.first?.end.old)
        XCTAssertEqual(report.message, "The server can’t show whether the old “a.txt” is unchanged, so it is kept as “\(old)”.")
        XCTAssertEqual(server.files["/a.txt"], "new")
        XCTAssertEqual(server.files["/" + old], "old")
    }
}
