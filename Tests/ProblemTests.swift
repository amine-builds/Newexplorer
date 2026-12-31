import XCTest
@testable import Newexplorer

/// Build 85: every error leaves one line that says what was being done, the kind of error and the place in the code, and never a name.
final class ProblemTests: XCTestCase {
    /// Names, addresses and sentences that stand in the errors below. None of them may reach a file.
    static let secrets = ["Holiday", "holiday", "192.168.1.20", "DESKTOP-HOME", "Somebody", "my photos", "a@b.example", "%2FHoliday"]

    var folder: URL!
    var log: NXDiagnostics!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("problem-\(UUID().uuidString)", isDirectory: true)
        log = NXDiagnostics(directory: folder)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func rows(_ stage: String? = nil) async throws -> [[String: Any]] {
        try await log.records().split(separator: 10).compactMap { (try JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
            .filter { stage == nil || $0["stage"] as? String == stage }
    }

    func testAnErrorKnowsItsLineAndKeepsItsWords() async throws {
        let error = ExplorerError("“Holiday.jpg” is already there.", status: 409, why: .nameTaken); let made = #line
        let words = NXProblem.text(error, doing: .rename, at: .pc(.usb), log: log); let shown = #line
        XCTAssertEqual(words, "“Holiday.jpg” is already there.", "the words on the screen stay as they are")
        let found = try await rows("problem")
        let row = try XCTUnwrap(found.first)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(row["doing"] as? String, "rename")
        XCTAssertEqual(row["place"] as? String, "pc")
        XCTAssertEqual(row["transport"] as? String, "usb")
        XCTAssertEqual(row["error"] as? String, "explorer")
        XCTAssertEqual(row["reason"] as? String, "name_taken")
        XCTAssertEqual(row["status"] as? Int, 409)
        XCTAssertEqual(row["src_file"] as? String, "ProblemTests")
        XCTAssertEqual(row["src_line"] as? Int, made)
        XCTAssertEqual(row["msg_file"] as? String, "ProblemTests")
        XCTAssertEqual(row["msg_line"] as? Int, shown)
    }

    func testAnErrorOfTheSystemKeepsItsKindAndNumber() async throws {
        let below = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let full = CocoaError(.fileWriteOutOfSpace, userInfo: [NSUnderlyingErrorKey: below, NSFilePathErrorKey: "/Holiday/a.jpg"])
        for error in [URLError(.timedOut), POSIXError(.ECONNRESET), full] as [Error] {
            _ = NXProblem.text(error, doing: .copy, at: .iphone, log: log)
        }
        let found = try await rows("problem")
        XCTAssertEqual(found.map { $0["error"] as? String }, ["url", "posix", "cocoa"])
        XCTAssertEqual(found.map { $0["code"] as? Int }, [-1001, Int(ECONNRESET), 640])
        XCTAssertEqual(found[2]["os"] as? Int, Int(ENOSPC))
        XCTAssertNil(found[0]["src_file"], "a library's error has no line in this app")
    }

    func testWhatAPersonStopsIsNoErrorAndAQuestionIsAHint() async throws {
        for error in [CancellationError(), URLError(.cancelled), CocoaError(.userCancelled), TransferStopped()] as [Error] {
            _ = NXProblem.text(error, doing: .copy, log: log)
        }
        XCTAssertEqual(NXProblem.hint("Some selected items can only be copied.", doing: .cut, log: log), "Some selected items can only be copied.")
        let problems = try await rows("problem"), hints = try await rows("hint")
        XCTAssertTrue(problems.isEmpty)
        XCTAssertEqual(hints.count, 1)
        XCTAssertEqual(hints[0]["doing"] as? String, "cut")
    }

    /// One made-up name in every kind of error that this app makes, and in those of iOS. None of it reaches the log.
    func testWordsThatExplainAnErrorKeepTheFirstErrorsNumber() async throws {
        let shown = ExplorerError("This iPhone isn’t on Wi-Fi.", why: .offline)
        XCTAssertEqual(NXProblem.text(URLError(.cannotConnectToHost), as: shown, doing: .connect, at: NXPlace(.smb), log: log), "This iPhone isn’t on Wi-Fi.")
        XCTAssertEqual(NXProblem.text(ExplorerError("Taken", why: .nameTaken), as: shown, doing: .connect, log: log), "This iPhone isn’t on Wi-Fi.")
        let found = try await rows("problem")
        XCTAssertEqual(found.first?["code"] as? Int, -1004)
        XCTAssertEqual(found.map { $0["reason"] as? String }, ["offline", "name_taken"], "an error's own reason comes first")
    }

    func testAnAnswerToThePCAboutAFileThatIsGoneIsNoProblem() async throws {
        let gone = [CocoaError(.fileReadNoSuchFile), CocoaError(.fileNoSuchFile), POSIXError(.ENOENT)] as [Error]
        for error in gone { XCTAssertEqual(NXProblem.served(error, log: log), error.localizedDescription) }
        XCTAssertEqual(NXProblem.served(ExplorerError("The item changed. Refresh the folder.", why: .changed), log: log), "The item changed. Refresh the folder.")
        let found = try await rows("problem")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?["doing"] as? String, "serve")
        XCTAssertEqual(found.first?["reason"] as? String, "changed")
    }

    /// The PC writes the id of the iPhone's request beside its own lines. So one tap has one id, also in the work that the tap starts.
    @MainActor
    func testOneTapHasOneIdAndTheNextOneAnother() async throws {
        XCTAssertEqual(NXDiagnostics.operation, "")
        var ids: [String] = []
        for _ in 0..<2 {
            await NXDiagnostics.asOne { Task {
                let first = NXDiagnostics.operation
                try? await Task.sleep(nanoseconds: 1_000_000)
                _ = NXProblem.text(ExplorerError("No"), doing: .delete, log: log)
                XCTAssertEqual(first, NXDiagnostics.operation)
                ids.append(first)
            } }.value
        }
        XCTAssertTrue(ids.allSatisfy(NXDiagnostics.validID))
        XCTAssertEqual(Set(ids).count, 2)
        let written = try await rows("problem").compactMap { $0["operation"] as? String }
        XCTAssertEqual(written, ids)
    }

    func testAnActionOnFilesSaysWhatItIs() {
        let row = Entry(id: "a", name: "a", isFolder: false, bytes: 1, date: nil)
        XCTAssertEqual([FileAction.createFolder("b"), .createFile("b"), .rename(row, "b"), .delete([row])].map(\.doing),
                       [.newFolder, .newFile, .rename, .delete])
    }

    func testNoNameReachesTheLog() async throws {
        let name = "Holiday at 192.168.1.20 of Somebody a@b.example my photos DESKTOP-HOME"
        var errors: [Error] = [
            ExplorerError(name), RemoteFileChanged(name: name, reason: .changed, names: [name]), RemoteMediaError.busy,
            SFTPHostKeyChallenge(host: name, port: 22, openSSHPublicKey: name, algorithm: name, fingerprint: name, isMismatch: true),
            SMBUploadRefused(errorDescription: name), ScanControl.Interrupted(), NoClearAnswer(inPart: true, words: name),
            TransferUncertain(text: name, names: [name]), USBResumableUploads.Refusal.busy,
            WebDAVCertificateChallenge(host: name, port: 1, fingerprint: name, previousFingerprint: "other"),
            ReplaceRefused(name: name), NameTakenOnServer(message: name), ServerCopyUnavailable(), DownloadChecksumMismatch(name: name),
            URLError(.badURL, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://192.168.1.20/%2FHoliday"]),
            CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/Somebody/Holiday.jpg", NSLocalizedDescriptionKey: name]),
            NSError(domain: name, code: 7, userInfo: [NSLocalizedDescriptionKey: name]),
            POSIXError(.ENOENT, userInfo: [NSLocalizedDescriptionKey: name]),
        ]
        errors.append(NSError(domain: "DESKTOP-HOME/Holiday", code: 1))
        for error in errors { _ = NXProblem.text(error, doing: .openFile, at: NXPlace(.server), log: log) }
        // A field that a later hand adds with a sentence or an address in it doesn't come through either.
        log.problem("problem", fields: ["doing": "open_file", "path": "/Holiday/a.jpg", "host": "192.168.1.20", "words": name])
        log.step(fields: ["doing": "open_file", "name": "Holiday photo.jpg"])
        let text = String(decoding: try await log.records(), as: UTF8.self)
        XCTAssertEqual(text.split(separator: "\n").count, errors.count + 2)
        for secret in Self.secrets {
            XCTAssertFalse(text.contains(secret), "\(secret) in \(text.prefix(3000))")
        }
    }

    func testEveryWordOfTheAppIsAWordForTheLog() {
        for word in NXDoing.allCases.map(\.rawValue) + NXWhy.allCases.map(\.rawValue) + NXPlace.Kind.allCases.map(\.rawValue)
            + NXPlace.Way.allCases.map(\.rawValue) {
            XCTAssertTrue(NXDiagnostics.isWord(word) && word == NXProblem.word(word), word)
        }
        XCTAssertEqual(NXCodePlace.name("Newexplorer/Browser.swift"), "Browser")
        XCTAssertEqual(NXCodePlace.name("/Users/somebody/App/My File.swift"), "My_File")
        XCTAssertEqual(NXProblem.word("a.b/c d"), "a_b_c_d")
        XCTAssertEqual(NXProblem.facts(NSError(domain: "com.apple.photos.error", code: 3))["error"] as? String, "com_apple_photos_error")
        XCTAssertEqual(NXProblem.facts(NSError(domain: "Holiday photo", code: 3))["error"] as? String, "other")
        XCTAssertFalse(NXDiagnostics.isWord("") || NXDiagnostics.isWord("two words") || NXDiagnostics.isWord("1.2.3.4"))
    }

    /// A long copy writes thousands of lines. The problems before it are still in the report, once each.
    func testALongCopyDoesNotPushTheProblemsOut() async throws {
        log = NXDiagnostics(directory: folder, limit: 4096)
        _ = NXProblem.text(ExplorerError("first"), doing: .rename, log: log)
        for n in 0..<60 { _ = NXProblem.text(ExplorerError("same"), doing: .delete, log: log); _ = n }
        _ = try await log.records()
        for n in 0..<200 {
            log.event("progress", bytes: Int64(n))
            if n % 50 == 0 { _ = try await log.records() }
        }
        _ = NXProblem.text(ExplorerError("last"), doing: .save, log: log)
        let found = try await rows("problem")
        XCTAssertEqual(found.first?["doing"] as? String, "rename")
        XCTAssertEqual(found.last?["doing"] as? String, "save")
        XCTAssertEqual(found.filter { $0["doing"] as? String == "delete" }.count, 40, "one kind takes at most 40 places")
        XCTAssertEqual(Set(found.map { $0["seq"] as? Int }).count, found.count, "each once")
        await log.clearHistory()
        let left = try await rows("problem")
        XCTAssertTrue(left.isEmpty, "Delete diagnostic records deletes them too")
    }

    /// The same for the report that goes to the PC. It has less room than the log can hold.
    func testB85ALongCopyDoesNotPushTheProblemsOutOfTheReport() async throws {
        log = NXDiagnostics(directory: folder, limit: 60_000)
        _ = NXProblem.text(ExplorerError("first"), doing: .rename, log: log)
        log.problem("crash", fields: ["code": 11], id: "")
        for n in 0..<60 {
            _ = NXProblem.text(ExplorerError("same"), doing: .delete, log: log)
            if n % 30 == 0 { _ = try await log.records() }
        }
        for n in 0..<600 {
            log.event("progress", bytes: Int64(n))
            if n % 50 == 0 { _ = try await log.records() }
        }
        _ = NXProblem.text(ExplorerError("last"), doing: .save, log: log)
        let records = try await log.records()
        for limit in [30_000, 60_000, 900_000] {
            let lines = NXDiagnosticsReport.body(summary: [:], records: records, limit: limit).split(separator: 10)
                .compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
            XCTAssertLessThanOrEqual(NXDiagnosticsReport.body(summary: [:], records: records, limit: limit).count, limit)
            let found = lines.filter { $0["stage"] as? String == "problem" }
            XCTAssertEqual(found.first?["doing"] as? String, "rename", "\(limit)")
            XCTAssertEqual(found.last?["doing"] as? String, "save", "\(limit)")
            XCTAssertEqual(lines.filter { $0["stage"] as? String == "crash" }.count, 1, "\(limit)")
            XCTAssertEqual(Set(found.map { $0["seq"] as? Int }).count, found.count, "each once")
            // The rest of the room is for the newest of the others, in their order.
            let bytes = lines.filter { $0["stage"] as? String == "progress" }.compactMap { $0["bytes"] as? Int }
            XCTAssertEqual(bytes.last, 599, "\(limit)")
            XCTAssertEqual(bytes, bytes.sorted())
            XCTAssertGreaterThan(bytes.count, 20)
            XCTAssertEqual(lines.first?["records"] as? Int, lines.count - 1)
            XCTAssertEqual(lines.first?["records_left_out"] as? Int, records.split(separator: 10).count - (lines.count - 1))
        }
    }

    func testAnErrorOfTheLogNeverReachesTheScreen() async {
        // A folder that can't be written to.
        let log = NXDiagnostics(directory: URL(fileURLWithPath: "/dev/null/nowhere", isDirectory: true))
        XCTAssertEqual(NXProblem.text(ExplorerError("The words"), doing: .save, log: log), "The words")
    }
}
