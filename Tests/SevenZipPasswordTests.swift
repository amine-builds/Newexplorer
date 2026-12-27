import Combine
import SwiftUI
import XCTest
@testable import Newexplorer

/// Build 81: a 7z with a password. The question comes over the list, and nothing happens before the right password.
/// UITests/UnpackTouchTests.swift does it with a finger. The password of every archive here is "fox".
final class SevenZipPasswordTests: XCTestCase {
    /// The names are locked too. In it: sample.txt.
    private static let lockedNames = "N3q8ryccAARTzkldoAAAAAAAAAAvAAAAAAAAAMzm9TsEqWh5jO+EpvjJvdSqLusuJVytChwyispabVfvHVznVWEWWH8beUyq3hCUKZeQYiwJTSyKBqW4BtF0L/9za9UsIRNE7mncfWDiAU0DIU6C9Ky9XzMbq1iz3oBOInvzpWxlf9b/LiYSao5kNy6PsEnG4z8DKUzE9J/taRC4F2BEAzLVj11OMwqu7/MmCkndXaiK4jyRPQUYNfg2+t37wg7UFwYgAQmAgAAHCwEAASQG8QcBElMPooBbtfv3GvAGik/oDmdS2AxyCgFvkI9XAAA="
    /// Made with 7-Zip as it is: the names are readable and the files are locked. In it: letter.txt, picture.png, Folder/note.txt
    /// and Folder/nothing.txt, which is empty.
    private static let lockedFiles = "N3q8ryccAAQFcT9gWAEAAAAAAAAjAAAAAAAAAG9rovPdxWAty35/rFI486dJ1tTb3Zx2mDpaF9MtUyQZ3lvCMp8AYubC8KAsiEViZBSe+c3hlehuTsjKObpB3AyxdWwqMAL8zBeuEGrwmAX1uPtK9tDJreFI2ULbYjEEsTgNiyzT2TnDdaWfFN4VIaZgaoVpH3EWmx5nEvNb+I2C9cw0cEXmb0yCM7UL51V6o0mqIZNVUF+C9xUE8ZiNhu8xKcBoAACBMweuD9UwXPkXJNHP5AQoBS8Xg5No7JcD5DORhzK/gLipcMlOL44mYkMlWTjzp/yc3caGeDTg5AA81CZtH9o4+n8b8pls67uYVNmtURw76PdaOyuWqDOw9USwIlG6nowJOU7gGPhY/VyFpuRFINqhFYbC9DHrpH4lReHGYdmXlGEXEERy7jOiRUfvX4QnLs+xgot+yL9i8iqf1P+CtpBLo6xl70KzqYmci6ehj8xBnbWceAAAABcGgKABCYC4AAcLAQABIwMBAQVdABAAAAyBKgoB51KcIwAA"
    /// The same, and other.txt with the password "bear".
    private static let twoPasswords = "N3q8ryccAAQJDf6OsAEAAAAAAAAjAAAAAAAAAHWN31XdxWAty35/rFI486dJ1tTb3Zx2mDpaF9MtUyQZ3lvCMp8AYubC8KAsiEViZBSe+c3hlehuTsjKObpB3AyxdWwqMAL8zBeuEGrwmAX1uPtK9tDJreFI2ULbYjEEsTgNiyzT2TnDdaWfFN4VIaZgaoVpH3EWmx5nEvNb+I2C9cw0cEXmb0yCM7UL51V6o0mqIZNVUF+C9xUE8ZiNhu8xKcBoeKvPWe9lM1v90vmg7cNWVSlexkKgFQZ9FAn/5WMg3mhuma3bZHnmEDCL1ApDURr7AACBMweuMZ7cDFjmCt8bnlq+cOFXWwgnwODUuVa7ViwkrjnaQ47mpjG33Yse3GD6sE8W2vAHyKAomZvbhYKYXU+KmUcMu3Bdyr9+wSW9eD0W15PfGpdK6XEh8d3Xz5IqQD8hTn723saPmL0/fFSA9vk7mjm5Bt3oJgCXXUVHCNRoQ+1GGinjoDAPEWBj4brvx/lFTQVdyWU3lfg6ET3+9ehS254b8tQ8O893vXMkVaANQ2MtnSrNFPCniDTm07oLgVKhPvFiBQHpfYDa6Yij1DLZi/8h3t12fBGCv+EAAAAXBoDQAQmA4AAHCwEAASMDAQEFXQAQAAAMgW4KAZreo3wAAA=="
    private static let letter = "The password opened this letter.\n", note = "A file in a folder.\n"

    /// A folder with the three archives and a file, and a pane that shows it.
    @MainActor private final class Bench {
        let base: URL, folder: URL, other: URL
        let pane = Pane(label: "SevenZip-" + UUID().uuidString)
        private var watch: AnyCancellable?
        /// Every message that stood in the place of the list.
        private(set) var messages: [String] = []

        init() async throws {
            base = try Files.workspace()
            folder = base.appendingPathComponent("Folder with archives")
            other = base.appendingPathComponent("Another folder")
            for url in [folder, other] { try Files.fm.createDirectory(at: url, withIntermediateDirectories: false) }
            for (name, words) in [("names.7z", lockedNames), ("files.7z", lockedFiles), ("two.7z", twoPasswords)] {
                try XCTUnwrap(Data(base64Encoded: words)).write(to: folder.appendingPathComponent(name))
            }
            try Data("open".utf8).write(to: folder.appendingPathComponent("open.txt"))
            await pane.open(.local(base))
            await pane.open(.local(folder))
            watch = pane.$message.sink { [weak self] in if let words = $0 { self?.messages.append(words) } }
        }
        func close() { try? Files.fm.removeItem(at: base) }

        func row(_ name: String) throws -> Entry { try XCTUnwrap(pane.rows.first { $0.name == name }, name) }
        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func tap(_ archive: String) throws { pane.openArchive(try row(archive), at: url(archive)) }
        /// Waits for the question.
        func question(_ name: String, after old: ArchiveQuestion? = nil) async throws -> ArchiveQuestion {
            try await until(name + ": the question came") { self.pane.archiveQuestion != nil && self.pane.archiveQuestion?.id != old?.id }
            XCTAssertNil(pane.waitingRow, name + ": the spinner stops")
            return try XCTUnwrap(pane.archiveQuestion)
        }
        /// "Cancel" in the question.
        func cancel() { pane.archiveQuestion = nil }
        /// Opens an archive with readable names.
        func open(_ archive: String) async throws -> ArchiveRef {
            try tap(archive)
            try await until(archive + " is open") { self.pane.location.isArchive && !self.pane.busy }
            return try ref()
        }
        func ref() throws -> ArchiveRef {
            guard case let .archive(ref, _) = pane.location else { throw ExplorerError("The pane shows \(pane.location.title)") }
            return ref
        }
        func checkTheFolder(_ name: String, ticks: Set<String> = []) {
            XCTAssertTrue(pane.location.sameContainer(as: .local(folder)), name + ": the same folder")
            XCTAssertEqual(pane.rows.map(\.name), ["files.7z", "names.7z", "open.txt", "two.7z"], name + ": the same rows")
            XCTAssertEqual(pane.marked, ticks, name + ": the same ticks")
            XCTAssertNil(pane.waitingRow, name)
            XCTAssertNil(pane.pendingScrollTarget, name + ": the list doesn’t move")
            XCTAssertFalse(pane.canGoForward, name)
            XCTAssertEqual(messages, [], name + ": no message in the place of the list")
        }
    }

    @MainActor fileprivate static func until(_ what: @autoclosure () -> String, _ done: () -> Bool) async throws {
        for _ in 0..<750 where !done() { try await Task.sleep(nanoseconds: 20_000_000) }
        _ = try XCTUnwrap(done() ? true : nil, what())
    }
    /// The app's own temporary folders.
    private static func workspaces() -> Set<String> {
        Set(((try? Files.fm.contentsOfDirectory(atPath: Files.fm.temporaryDirectory.path)) ?? []).filter { $0.hasPrefix("NX-") })
    }

    // MARK: The names are locked

    /// The question comes over the folder, without a message at any time. Cancel and a wrong password change nothing.
    @MainActor func testALockedListAsksOverItsFolder() async throws {
        let bench = try await Bench(), pane = bench.pane
        defer { bench.close() }
        pane.selecting = true
        pane.marked = ["open.txt"]

        try bench.tap("names.7z")
        XCTAssertEqual(pane.waitingRow, "names.7z", "the row shows its spinner")
        let ticket = pane.opening
        try bench.tap("names.7z")
        XCTAssertEqual(pane.opening, ticket, "a second tap does nothing")
        let first = try await bench.question("the first tap")
        bench.checkTheFolder("with the question", ticks: ["open.txt"])

        bench.cancel()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(pane.archiveQuestion)
        bench.checkTheFolder("after Cancel", ticks: ["open.txt"])

        try bench.tap("names.7z")
        let second = try await bench.question("the next tap", after: first)
        pane.answer(second, with: "wrong")
        XCTAssertEqual(pane.waitingRow, "names.7z", "the spinner while the password is tried")
        let third = try await bench.question("a wrong password", after: second)
        XCTAssertTrue(third.message.contains("Check the password"), third.message)
        XCTAssertTrue(third.ref === second.ref, "the question keeps its archive")
        bench.checkTheFolder("after a wrong password", ticks: ["open.txt"])
        pane.answer(third, with: "")
        let fourth = try await bench.question("no password", after: third)
        XCTAssertTrue(fourth.message.contains("Check the password"), fourth.message)

        pane.answer(fourth, with: "fox")
        try await Self.until("the archive is open") { pane.location.isArchive && !pane.busy }
        XCTAssertTrue(try bench.ref() === second.ref, "nothing makes a second archive for the password")
        XCTAssertEqual(pane.rows.map(\.name), ["sample.txt"])
        XCTAssertNil(pane.archiveQuestion)
        // The password of the names counts for the files too.
        let row = try XCTUnwrap(pane.rows.first)
        var asked = true
        pane.withPassword(for: [row]) { asked = false }
        XCTAssertFalse(asked)
        try await Transfer.copy(row, from: pane.location, to: .local(bench.other))
        XCTAssertEqual(try String(contentsOf: bench.other.appendingPathComponent("sample.txt"), encoding: .utf8), "NewExplorer archive fixture\n")

        await pane.goBack()
        XCTAssertTrue(pane.location.sameContainer(as: .local(bench.folder)), "Back leads to the folder")
        XCTAssertEqual(pane.rows.count, 4)
        await pane.goBack()
        XCTAssertTrue(pane.location.sameContainer(as: .local(bench.base)), "and the question was no step")
        XCTAssertEqual(bench.messages, [])
    }

    @MainActor func testInterruptedSendExplainsWhatHappened() async throws {
        let bench = try await Bench(), pane = bench.pane, target = Pane(label: UUID().uuidString)
        defer { bench.close() }
        await target.open(.local(bench.other))
        _ = try await bench.open("files.7z")
        let row = try bench.row("letter.txt")
        var sent = 0, notices: [String] = []
        XCTAssertTrue(pane.send([row], to: target, notice: { notices.append($0) }) { _ in sent += 1 })
        let first = try await bench.question("Send")
        pane.answer(first, with: "wrong")
        let retry = try await bench.question("Retry", after: first)
        XCTAssertTrue(notices.isEmpty)
        pane.answer(retry, with: "fox")
        // Interrupt before the verification task can resume on the main actor.
        pane.dropOpening()
        await pane.open(.local(bench.other))
        try await Self.until("the confirmed Send explains the interruption") { !notices.isEmpty }
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices.first?.contains("Nothing was sent") == true)
        XCTAssertNil(pane.archiveQuestion)
    }

    /// "Send" waits for the password, and it goes to the folder that the other pane showed at the tap.
    @MainActor func testSendGoesToTheFolderOfTheTap() async throws {
        let bench = try await Bench(), pane = bench.pane, target = Pane(label: "SevenZip-target-" + UUID().uuidString)
        defer { bench.close() }
        await target.open(.local(bench.other))
        _ = try await bench.open("files.7z")
        let letter = try bench.row("letter.txt")
        var plans: [SendPlan] = []

        XCTAssertTrue(pane.send([letter], to: target) { plans.append($0) })
        let first = try await bench.question("Send")
        bench.cancel()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(plans.isEmpty, "nothing starts after Cancel")

        XCTAssertTrue(pane.send([letter], to: target) { plans.append($0) })
        let second = try await bench.question("Send again", after: first)
        await target.open(.local(bench.folder))
        pane.answer(second, with: "fox")
        try await Self.until("Send goes on") { !plans.isEmpty }
        let plan = try XCTUnwrap(plans.first)
        XCTAssertTrue(plan.destination.sameContainer(as: .local(bench.other)), "the folder of the tap, not " + plan.destination.title)
        XCTAssertEqual(plan.items.map(\.name), ["letter.txt"])
        try await Transfer.copy(letter, from: plan.origin, to: plan.destination)
        XCTAssertEqual(try String(contentsOf: bench.other.appendingPathComponent("letter.txt"), encoding: .utf8), Self.letter)

        // With the password it starts at once.
        XCTAssertTrue(pane.send([letter], to: target) { plans.append($0) })
        XCTAssertEqual(plans.count, 2)
        XCTAssertTrue(plans[1].destination.sameContainer(as: .local(bench.folder)))
        XCTAssertNil(pane.archiveQuestion)
    }

    /// Something else was opened in the meantime: no question comes, and nothing opens.
    @MainActor func testSomethingElseThatOpensTakesThePlaceOfTheArchive() async throws {
        let bench = try await Bench(), pane = bench.pane
        defer { bench.close() }
        func checkTheOtherFolder(_ name: String) async throws {
            await pane.open(.local(bench.other))
            try await Task.sleep(nanoseconds: 1_500_000_000)
            XCTAssertTrue(pane.location.sameContainer(as: .local(bench.other)), name)
            XCTAssertNil(pane.archiveQuestion, name)
            XCTAssertNil(pane.waitingRow, name)
            await pane.open(.local(bench.folder))
        }
        try bench.tap("names.7z")
        try await checkTheOtherFolder("while a locked list is read")
        try bench.tap("files.7z")
        try await checkTheOtherFolder("while a readable list is read")
        try bench.tap("names.7z")
        pane.answer(try await bench.question("a tap"), with: "fox")
        try await checkTheOtherFolder("while the right password is tried")
        try bench.tap("names.7z")
        pane.answer(try await bench.question("a tap"), with: "wrong")
        try await checkTheOtherFolder("while a wrong password is tried")
        try bench.tap("names.7z")
        _ = try await bench.question("a tap")
        try await checkTheOtherFolder("while the question is open")

        // Another archive counts too.
        try bench.tap("names.7z")
        try bench.tap("files.7z")
        try await Self.until("the second archive is open") { pane.location.isArchive && !pane.busy }
        XCTAssertEqual(pane.location.title, "files.7z")
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(pane.archiveQuestion)
        XCTAssertEqual(bench.messages, [])
    }

    /// "Browse archive": the archive comes from another app, and only its temporary copy is there. It stays until the archive
    /// is closed, and it goes with Cancel.
    @MainActor func testAnArchiveFromAnotherAppKeepsItsCopyForThePassword() async throws {
        let bench = try await Bench(), pane = bench.pane
        defer { bench.close() }
        func receive() async throws -> URL {
            let temporary = try Files.workspace(), moved = temporary.appendingPathComponent("names.7z")
            try Files.fm.copyItem(at: bench.url("names.7z"), to: moved)
            await pane.openArchive(ArchiveRef(url: moved, parent: pane.location, temporaryWorkspace: temporary))
            return temporary
        }
        func isThere(_ url: URL) -> Bool { Files.fm.fileExists(atPath: url.path) }

        let cancelled = try await receive()
        _ = try await bench.question("the first archive")
        XCTAssertTrue(isThere(cancelled))
        bench.checkTheFolder("with the question")
        bench.cancel()
        try await Self.until("Cancel deletes the copy") { !isThere(cancelled) }
        bench.checkTheFolder("after Cancel")

        let copy = try await receive()
        // A function of its own, so nothing here keeps the archive afterwards.
        func enterThePassword() async throws {
            let first = try await bench.question("the next archive")
            pane.answer(first, with: "wrong")
            pane.answer(try await bench.question("a wrong password", after: first), with: "fox")
        }
        try await enterThePassword()
        try await Self.until("the archive is open") { pane.location.isArchive && !pane.busy }
        XCTAssertEqual(pane.rows.map(\.name), ["sample.txt"])
        XCTAssertTrue(isThere(copy))
        // As a tap on the file does it.
        func readTheFile() async throws {
            let model = ViewerModel(ViewerRequest(items: pane.rows, start: 0, source: pane.location, outcome: ViewerOutcome()))
            let file = try await model.file(for: pane.rows[0])
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "NewExplorer archive fixture\n")
            model.cleanup()
        }
        try await readTheFile()
        await pane.goBack()
        // Forward could still open it. After the next folder it is closed.
        await pane.open(.local(bench.other))
        try await Self.until("the copy goes with the archive") { !isThere(copy) }
        XCTAssertEqual(bench.messages, [])
    }

    // MARK: Only the files are locked

    /// The list opens without a question. The first locked file asks, a wrong password asks again, and then no file asks any more.
    @MainActor func testLockedFilesAskOnce() async throws {
        let bench = try await Bench(), pane = bench.pane
        defer { bench.close() }
        // What "Copy", "Send", "Share" and a tap do is one and the same here; a folder asks when a locked file is in it.
        for name in ["letter.txt", "picture.png", "Folder"] {
            let ref = try await bench.open("files.7z")
            XCTAssertNil(pane.archiveQuestion, name)
            XCTAssertEqual(pane.rows.map(\.name), ["Folder", "letter.txt", "picture.png"], name)
            let rows = [try bench.row(name)], before = Self.workspaces()
            var began = 0
            pane.withPassword(for: rows) { began += 1 }
            let first = try await bench.question(name)
            XCTAssertTrue(first.message.contains("files.7z"), first.message)
            bench.cancel()
            pane.withPassword(for: rows) { began += 1 }
            let second = try await bench.question(name, after: first)
            pane.answer(second, with: "wrong")
            let third = try await bench.question(name + ", a wrong password", after: second)
            XCTAssertTrue(third.message.contains("Check the password"), third.message)
            XCTAssertEqual(began, 0, name + ": nothing has begun")
            XCTAssertEqual(ref.password, "", name)
            XCTAssertEqual(Self.workspaces().subtracting(before), [], name + ": nothing is left in the temporary folder")
            pane.answer(third, with: "fox")
            try await Self.until(name + ": the right password") { began > 0 }
            XCTAssertEqual(began, 1, name)
            XCTAssertEqual(Self.workspaces().subtracting(before), [], name + ": the file that proved it is gone")
            for row in pane.rows {
                pane.withPassword(for: [row]) { began += 1 }
                XCTAssertNil(pane.archiveQuestion, row.name + " doesn’t ask again")
            }
            XCTAssertEqual(began, 4, name)
            await pane.goBack()
        }
        XCTAssertEqual(bench.messages, [])
    }

    /// A tap on a file, "Copy" and "Share" are about what the list showed at the tap. While the password is tried, a search and the
    /// ticks can change it: then another file would open or be shared, and an empty list would end the app.
    @MainActor func testTheListOfTheTapCounts() async throws {
        let bench = try await Bench(), pane = bench.pane
        defer { bench.close() }
        /// Opens the archive, taps, and enters the password. Something changes before it goes on.
        func tap(_ name: String, _ tap: () throws -> Void, meanwhile change: @escaping @MainActor () -> Void) async throws {
            pane.deepSearch = false
            pane.query = ""
            if pane.location.isArchive { await pane.goBack() }
            _ = try await bench.open("files.7z")
            try tap()
            let question = try await bench.question(name)
            var changed = false
            pane.answer(question, with: "fox") {
                if !changed { changed = true; change() }
                return false
            }
            try await Self.until(name + ": it goes on") { changed && pane.waitingRow == nil }
        }
        func names(_ rows: [Entry]?) -> [String]? { rows?.map(\.name) }

        var opened: ViewerFiles?
        try await tap("a file", { pane.view(try bench.row("picture.png")) { opened = $0 } }, meanwhile: { pane.query = "no name has this" })
        XCTAssertEqual(names(pane.listed), [], "the search has no result")
        XCTAssertEqual(names(opened?.items), ["letter.txt", "picture.png"])
        XCTAssertEqual(opened?.start, 1)
        // A row that isn't in the list opens alone, never another file.
        let picture = try bench.row("picture.png")
        XCTAssertEqual(names(pane.viewerFiles(for: picture).items), ["picture.png"])
        pane.query = "letter"
        XCTAssertEqual(names(pane.viewerFiles(for: picture).items), ["picture.png"])

        var taken: Shelf?
        try await tap("Copy", {
            pane.selecting = true
            pane.marked = [try bench.row("letter.txt").id]
            pane.take(pane.selectedListedRows) { taken = $0 }
        }, meanwhile: { pane.marked = [picture.id] })
        XCTAssertEqual(names(taken?.items), ["letter.txt"])
        pane.selecting = false

        // A result of a search in the subfolders, and the search ends.
        func search() async throws -> Entry {
            pane.deepSearch = true
            pane.query = "not"
            try await Self.until("the search has ended") { !pane.searching && pane.found != nil }
            XCTAssertEqual(names(pane.listed), ["note.txt", "nothing.txt"])
            return try XCTUnwrap(pane.listed.first)
        }
        for name in ["a result", "Share of a result"] {
            pane.query = ""
            if pane.location.isArchive { await pane.goBack() }
            _ = try await bench.open("files.7z")
            let note = try await search()
            opened = nil
            taken = nil
            if name == "a result" { pane.view(note) { opened = $0 } } else { pane.take([note]) { taken = $0 } }
            let question = try await bench.question(name)
            pane.answer(question, with: "fox") { pane.query = ""; return false }
            try await Self.until(name + ": it goes on") { opened != nil || taken != nil }
            XCTAssertNil(pane.found, "the search has ended")
            let source = try XCTUnwrap(opened?.source ?? taken.map { $0.homes[note.id] ?? $0.from })
            XCTAssertEqual(names(opened?.items ?? taken?.items), opened == nil ? ["note.txt"] : ["note.txt", "nothing.txt"], name)
            let file = try await Transfer.localFile(note, from: source)
            defer { if let temporary = file.temporary { CopyCleanup.shared.discard(temporary) } }
            XCTAssertEqual(try String(contentsOf: file.url, encoding: .utf8), Self.note, name)
        }
        XCTAssertEqual(bench.messages, [])
    }

    /// The right password, but another page was opened in the meantime. When it closes, it goes on. When it stays, a file doesn't open
    /// any more, but "Send" starts, once. The next tap doesn't ask for the password again.
    @MainActor func testNothingOpensWhileAnotherPageStays() async throws {
        let bench = try await Bench(), pane = bench.pane, target = Pane(label: "SevenZip-page-" + UUID().uuidString)
        defer { bench.close() }
        await target.open(.local(bench.other))
        var began = 0
        for (name, stays, starts) in [("a file", false, 1), ("a file", true, 0), ("Send", true, 1)] {
            _ = try await bench.open("files.7z")
            let letter = try bench.row("letter.txt"), before = began
            func tap() {
                if name == "Send" { XCTAssertTrue(pane.send([letter], to: target) { _ in began += 1 }) } else { pane.view(letter) { _ in began += 1 } }
            }
            tap()
            let question = try await bench.question(name)
            var looks = 0
            pane.answer(question, with: "fox") {
                looks += 1
                return stays || looks < 10
            }
            XCTAssertEqual(pane.waitingRow, letter.id)
            try await Self.until("it ends") { pane.waitingRow == nil }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(began - before, starts, "\(name), and the page stays: \(stays)")
            XCTAssertGreaterThanOrEqual(looks, 10, "it waited")
            XCTAssertNil(pane.archiveQuestion)
            tap()
            XCTAssertEqual(began - before, starts + 1, "the password is known")
            await pane.goBack()
        }
        XCTAssertEqual(bench.messages, [])
    }

    /// What is copied and shared has the right bytes. With Cancel or a wrong password no copy starts, and nothing is left behind.
    @MainActor func testCopyAndShareOfLockedFiles() async throws {
        let bench = try await Bench(), pane = bench.pane
        defer { bench.close() }
        let ref = try await bench.open("files.7z")
        let center = TransferCenter(), rows = pane.rows
        var report: TransferCenter.Report?
        // As "Copy" and "Paste here", or "Send", do it.
        func copy() {
            pane.withPassword(for: rows) {
                center.start(rows, from: .archive(ref, ""), to: .local(bench.other), move: false) { report = $0 }
            }
        }
        func checkNothingHappened(_ name: String) throws {
            XCTAssertFalse(center.running, name)
            XCTAssertNil(report, name)
            XCTAssertEqual(try Files.fm.contentsOfDirectory(atPath: bench.other.path), [], name)
        }
        copy()
        let first = try await bench.question("Copy")
        XCTAssertTrue(first.message.hasPrefix("Some of these files"), first.message)
        bench.cancel()
        try await Task.sleep(nanoseconds: 300_000_000)
        try checkNothingHappened("Cancel")
        copy()
        let second = try await bench.question("Copy again", after: first)
        pane.answer(second, with: "wrong")
        let third = try await bench.question("a wrong password", after: second)
        try checkNothingHappened("a wrong password")
        pane.answer(third, with: "fox")
        try await Self.until("the copy has ended") { report != nil }
        XCTAssertEqual(report?.done, 3)
        XCTAssertNil(report?.failure)
        func text(_ path: String) throws -> String { try String(contentsOf: bench.other.appendingPathComponent(path), encoding: .utf8) }
        XCTAssertEqual(try text("letter.txt"), Self.letter)
        XCTAssertEqual(try text("Folder/note.txt"), Self.note)
        XCTAssertEqual(try text("Folder/nothing.txt"), "")
        XCTAssertNotNil(UIImage(contentsOfFile: bench.other.appendingPathComponent("picture.png").path))

        let shared = try await Transfer.localFile(try bench.row("letter.txt"), from: pane.location)
        defer { if let temporary = shared.temporary { CopyCleanup.shared.discard(temporary) } }
        XCTAssertEqual(try String(contentsOf: shared.url, encoding: .utf8), Self.letter)
    }

    /// A swipe in the viewer and the checksum in Info don't ask. They say where to enter the password.
    @MainActor func testTheViewerAndInfoSayWhereToEnterThePassword() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let ref = try await bench.open("files.7z"), row = try bench.row("letter.txt")
        let words = "“letter.txt” is password-protected. Tap it in the list to enter the password."
        let model = ViewerModel(ViewerRequest(items: [row], start: 0, source: bench.pane.location, outcome: ViewerOutcome()))
        defer { model.cleanup() }
        let info = MediaInfo.request(for: row, in: bench.pane.location)
        defer { info.cleanup?() }
        for (name, load) in [("viewer", { try await model.file(for: row) }), ("Info", { try await XCTUnwrap(info.checksums).resolve() })] as [(String, @MainActor () async throws -> URL)] {
            do {
                _ = try await load()
                XCTFail(name + ": a locked file came without its password")
            } catch { XCTAssertEqual(error.localizedDescription, words, name) }
        }
        try ref.unlock(with: "fox", for: [row])
        let file = try await model.file(for: row)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), Self.letter)
    }

    /// Files with different passwords: the first one counts for the open archive, and the others keep their message.
    @MainActor func testAFileWithAnotherPasswordKeepsItsMessage() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let ref = try await bench.open("two.7z"), before = Self.workspaces()
        // The smallest of all is in the folder and has the other password, so only the wanted file may count.
        XCTAssertThrowsError(try ref.unlock(with: "fox", for: [try bench.row("other.txt")])) { XCTAssertTrue($0 is ArchivePasswordError, "\($0)") }
        XCTAssertEqual(ref.password, "")
        try ref.unlock(with: "bear", for: [try bench.row("other.txt")])
        do {
            _ = try await Transfer.localFile(try bench.row("letter.txt"), from: bench.pane.location)
            XCTFail("letter.txt has another password")
        } catch { XCTAssertEqual(error.localizedDescription, "Couldn’t decrypt or unpack this 7z archive. Check the password.") }
        XCTAssertEqual(Self.workspaces().subtracting(before), [])
    }

    // MARK: Previews of locked pictures

    @MainActor func testClosingAnExtraTabStopsItsConfirmedSend() async throws {
        let bench = try await Bench(), suite = UUID().uuidString
        defer { bench.close() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let index = Int.random(in: 100000...999999)
        defaults.set([index], forKey: "extraTabs")
        let tabs = ExtraTabs(defaults: defaults)
        let pane = try XCTUnwrap(tabs.entries.first?.pane)
        let target = Pane(label: UUID().uuidString)
        await target.open(.local(bench.other))
        let ref = try await bench.open("files.7z"), row = try bench.row("letter.txt")
        await pane.open(.archive(ref, ""))
        var notices: [String] = [], sent = 0
        XCTAssertTrue(pane.send([row], to: target, notice: { notices.append($0) }) { _ in sent += 1 })
        let question = try XCTUnwrap(pane.archiveQuestion)
        pane.answer(question, with: "fox")
        XCTAssertEqual(pane.waitingRow, row.id)
        tabs.remove(index)
        XCTAssertTrue(tabs.entries.isEmpty)
        XCTAssertNil(pane.waitingRow)
        try await Self.until("unlock completed or stopped") { sent != 0 || !notices.isEmpty }
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(notices.count, 1)
        XCTAssertNil(pane.archiveQuestion)
    }

    @MainActor func testSwipedArchiveFilesHaveIndependentReceipts() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let ref = try await bench.open("files.7z")
        let rows = [try bench.row("letter.txt"), try bench.row("picture.png")]
        try ref.unlock(with: "fox", for: rows)
        let model = ViewerModel(ViewerRequest(items: rows, start: 0, source: bench.pane.location, outcome: ViewerOutcome()))
        defer { model.cleanup() }
        var folders: [URL] = [], records: [URL] = []
        for row in rows {
            let file = try await model.file(for: row)
            let root = file.deletingLastPathComponent().deletingLastPathComponent()
            XCTAssertTrue(root.lastPathComponent.hasPrefix("NX-Archive-"))
            folders.append(root)
            let record = CopyCleanup.shared.directory.appendingPathComponent(root.lastPathComponent + ".json")
            records.append(record)
            XCTAssertTrue(Files.fm.fileExists(atPath: record.path))
        }
        XCTAssertEqual(Set(folders).count, 2)
        model.cleanup()
        try await Self.until("both viewer copies are gone") { folders.allSatisfy { !Files.fm.fileExists(atPath: $0.path) } }
        try await Self.until("both receipts are gone") { records.allSatisfy { !Files.fm.fileExists(atPath: $0.path) } }
    }

    @MainActor func testArchiveWorksWhenReceiptsCannotBeWritten() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        // An ordinary file cannot also be the journal directory.
        let cleanup = CopyCleanup(directory: bench.url("open.txt"))
        let archive = bench.url("files.7z")
        let result = try ArchiveTools.extract(archive, password: "fox", cleanup: cleanup)
        XCTAssertEqual(try String(contentsOf: result.appendingPathComponent("letter.txt"), encoding: .utf8), Self.letter)
        let scratch = try cleanup.scratch(for: archive)
        defer { try? Files.fm.removeItem(at: scratch) }
        let ref = try await bench.open("files.7z"), row = try bench.row("letter.txt")
        try ref.unlock(with: "fox", for: [row])
        let file = try ArchiveTools.unpack(row, from: ref, into: scratch)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), Self.letter)
        XCTAssertEqual(try String(contentsOf: bench.url("open.txt"), encoding: .utf8), "open")
    }

    @MainActor func testInterruptedCopiesRequireMatchingOriginals() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let records = bench.base.appendingPathComponent("journal")
        let first = CopyCleanup(directory: records)
        let source = bench.folder
        var stages: [URL] = []
        defer { for stage in stages { try? Files.fm.removeItem(at: stage) } }
        func stage(_ text: String, in location: URL = Files.fm.temporaryDirectory) throws -> URL {
            let folder = try Files.staging(in: location)
            stages.append(folder)
            try first.begin(folder, source: source, copyName: "copy")
            let copy = folder.appendingPathComponent("copy")
            try Files.fm.createDirectory(at: copy, withIntermediateDirectories: false)
            try Data(text.utf8).write(to: copy.appendingPathComponent("open.txt"))
            return folder
        }
        let partial = try stage("op"), edited = try stage("no"), extra = try stage("open!")
        let publicStage = try stage("op", in: bench.other)
        let displaced = try stage("op")
        let hidden = displaced.appendingPathComponent("copy/files.7z")
        try Data("unrelated".utf8).write(to: hidden)
        let archive = try first.archiveStage(in: bench.other)
        stages.append(archive)
        try first.begin(archive, source: bench.url("files.7z"))
        try Data("partial".utf8).write(to: archive.appendingPathComponent("letter.txt"))
        // An unavailable parent and a changed copy are different recovery decisions.
        // Test a directory entry rename separately from FileManager's higher-level move.
        let original = bench.url("files.7z")
        let originalRevision = try LocalRevision.read(original, deleting: true)
        func sealedStage(in parent: URL) throws -> URL {
            let stage = try Files.staging(in: parent)
            try first.begin(stage, source: original)
            let file = stage.appendingPathComponent("letter.txt")
            try Data(Self.letter.utf8).write(to: file)
            try first.finished(stage, only: file)
            return stage
        }
        func recorded(_ stage: URL) -> Bool {
            Files.fm.fileExists(atPath: records.appendingPathComponent(stage.lastPathComponent + ".json").path)
        }
        let retry = try sealedStage(in: bench.other)
        let beforeMove = try LocalRevision.read(retry, deleting: true)
        let mount = bench.base.appendingPathComponent("Mounted folder")
        try Files.fm.createDirectory(at: mount, withIntermediateDirectories: false)
        let renamed = try sealedStage(in: mount), changed = try sealedStage(in: mount)
        let beforeRename = try LocalRevision.read(renamed, deleting: true)
        let away = bench.base.appendingPathComponent("away")
        let offline = bench.base.appendingPathComponent("offline")
        try Files.fm.moveItem(at: bench.other, to: away)
        XCTAssertEqual(Foundation.rename(mount.path, offline.path), 0)
        let next = CopyCleanup(directory: records)
        next.sweep()
        XCTAssertFalse(Files.fm.fileExists(atPath: partial.path))
        XCTAssertFalse(Files.fm.fileExists(atPath: archive.path))
        XCTAssertTrue(recorded(retry), "retain the receipt while the moved parent is missing")
        XCTAssertTrue(recorded(renamed) && recorded(changed), "retain both receipts while offline")
        try Files.fm.moveItem(at: away, to: bench.other)
        XCTAssertEqual(Foundation.rename(offline.path, mount.path), 0)
        let draft = changed.appendingPathComponent("letter.txt")
        let unique = Data("edited while offline".utf8)
        try unique.write(to: draft)
        let afterMove = try LocalRevision.read(retry, deleting: true)
        let afterRename = try LocalRevision.read(renamed, deleting: true)
        let sameSource = try LocalRevision.read(original, deleting: true) == originalRevision
        XCTContext.runActivity(named: "Source unchanged \(sameSource), rename unchanged \(afterRename == beforeRename), move unchanged \(afterMove == beforeMove)") { _ in }
        XCTAssertTrue(sameSource, "the archive must still match")
        // On iOS either kind of parent move can leave a different revision. A stage
        // with a different revision must survive even when the text still matches.
        func checkReturned(_ stage: URL, matches: Bool) throws {
            if matches {
                XCTAssertFalse(Files.fm.fileExists(atPath: stage.path), "remove the matching copy on retry")
                XCTAssertFalse(recorded(stage), "retire the receipt with the copy")
            } else {
                XCTAssertTrue(recorded(stage), "keep the changed stage and its receipt")
                XCTAssertEqual(try Data(contentsOf: stage.appendingPathComponent("letter.txt")), Data(Self.letter.utf8))
            }
        }
        XCTAssertTrue(Files.fm.fileExists(atPath: retry.path))
        next.sweep(under: bench.other)
        try checkReturned(retry, matches: beforeMove == afterMove)
        XCTAssertTrue(recorded(renamed) && Files.fm.fileExists(atPath: renamed.path), "an unrelated grant cannot remove it")
        next.sweep(under: mount)
        try checkReturned(renamed, matches: beforeRename == afterRename)
        XCTAssertTrue(recorded(changed))
        XCTAssertEqual(try Data(contentsOf: draft), unique, "preserve the edited copy")

        // Exercise a matching grant unconditionally. Keep its parent stationary and
        // change only the scope supplied to the two passes over this separate journal.
        let stableRoot = bench.base.appendingPathComponent("Stationary folder")
        try Files.fm.createDirectory(at: stableRoot, withIntermediateDirectories: false)
        let journal = bench.base.appendingPathComponent("stationary journal")
        let writer = CopyCleanup(directory: journal)
        let ref = try await bench.open("files.7z"), row = try bench.row("letter.txt")
        try ref.unlock(with: "fox", for: [row])
        let unchanged = try Files.staging(in: stableRoot)
        try writer.begin(unchanged, source: original)
        let output = try ArchiveTools.unpack(row, from: ref, into: unchanged)
        try writer.finished(unchanged, only: output)
        let receipt = journal.appendingPathComponent(unchanged.lastPathComponent + ".json")
        let beforeGrant = try LocalRevision.read(unchanged, deleting: true)
        let reader = CopyCleanup(directory: journal)
        reader.sweep(under: bench.other)
        XCTAssertTrue(Files.fm.fileExists(atPath: receipt.path), "wait for the relevant grant")
        XCTAssertEqual(try Data(contentsOf: output), Data(Self.letter.utf8), "a different grant must leave the copy alone")
        let afterGrant = try LocalRevision.read(unchanged, deleting: true)
        XCTAssertTrue(beforeGrant == afterGrant, "the stationary control must retain its revision")
        reader.sweep(under: stableRoot)
        XCTAssertFalse(Files.fm.fileExists(atPath: unchanged.path), "the matching grant must remove the unchanged copy")
        XCTAssertFalse(Files.fm.fileExists(atPath: receipt.path), "successful retry retires the receipt")
        for keep in [edited, extra, publicStage, hidden] { XCTAssertTrue(Files.fm.fileExists(atPath: keep.path)) }
        XCTAssertEqual(try Data(contentsOf: hidden), Data("unrelated".utf8))
    }

    @MainActor func testRelaunchCleansOnlyKnownCopies() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let directory = bench.base.appendingPathComponent("receipts")
        let first = CopyCleanup(directory: directory)
        let source = bench.url("files.7z")
        let ref = try await bench.open("files.7z"), row = try bench.row("letter.txt")
        try ref.unlock(with: "fox", for: [row])
        let preview = try first.scratch(for: source)
        defer { try? Files.fm.removeItem(at: preview) }
        _ = try ArchiveTools.unpack(row, from: ref, into: preview)
        try first.finished(preview)
        func stage(_ original: URL) throws -> URL {
            let folder = try Files.staging(in: bench.other)
            try first.begin(folder, source: original)
            let copy = try ArchiveTools.unpack(row, from: ref, into: folder)
            try first.finished(folder, only: copy)
            return folder
        }
        let unpublished = try stage(source), edited = try stage(source), replaced = try stage(source)
        let changed = edited.appendingPathComponent(row.name)
        let unique = Data("unsaved changes".utf8)
        try unique.write(to: changed)
        try Files.fm.removeItem(at: replaced)
        try Files.fm.createDirectory(at: replaced, withIntermediateDirectories: false)
        try unique.write(to: replaced.appendingPathComponent(row.name))
        let unknown = try Files.staging(in: bench.other)
        let other = bench.url("other.7z")
        try Files.fm.copyItem(at: source, to: other)
        let only = try stage(other)
        try Files.fm.removeItem(at: other)
        let editor = try Files.workspace()
        defer { try? Files.fm.removeItem(at: editor) }
        let draft = editor.appendingPathComponent("text.txt")
        try unique.write(to: draft)
        first.sweep()
        XCTAssertTrue(Files.fm.fileExists(atPath: unpublished.path), "a live transfer")
        let second = CopyCleanup(directory: directory)
        second.sweep()
        second.sweep()
        for gone in [unpublished, preview] { XCTAssertFalse(Files.fm.fileExists(atPath: gone.path)) }
        for kept in [unknown, replaced, edited, only] { XCTAssertTrue(Files.fm.fileExists(atPath: kept.path)) }
        XCTAssertEqual(try Data(contentsOf: changed), unique)
        XCTAssertEqual(try Data(contentsOf: draft), unique)
        XCTAssertEqual(try Data(contentsOf: replaced.appendingPathComponent(row.name)), unique)
        XCTAssertEqual(try String(contentsOf: only.appendingPathComponent(row.name), encoding: .utf8), Self.letter)
    }

    @MainActor func testReplacedArchiveReloadsWhileOpen() async throws {
        let bench = try await Bench()
        defer { bench.close() }
        let ref = try await bench.open("files.7z"), row = try bench.row("picture.png")
        try ref.unlock(with: "fox", for: [row])
        let source = try XCTUnwrap(FetchedThumbnailSource.of(row, in: bench.pane.location))
        ref.pictures.setObject(UIImage(), forKey: "old")
        let file = bench.url("files.7z")
        try Data(contentsOf: bench.url("two.7z")).write(to: file)
        let target = Pane(label: UUID().uuidString)
        await target.open(.local(bench.other))
        let rows = [row, try bench.row("letter.txt")]
        var starts = 0
        XCTAssertTrue(bench.pane.send(rows, to: target) { _ in starts += 1 })
        XCTAssertTrue(ref.asksPassword(for: rows), "before any list reload")
        XCTAssertTrue(bench.pane.info?.contains("Refresh") == true)
        bench.pane.view(row) { _ in starts += 1 }
        bench.pane.take(rows) { _ in starts += 1 }
        XCTAssertEqual(starts, 0)
        XCTAssertNil(bench.pane.archiveQuestion)
        let changed = try ref.items()
        XCTAssertTrue(changed.contains { $0.rawPath == "other.txt" })
        XCTAssertTrue(ref.password.isEmpty)
        XCTAssertTrue(ref.asksPassword(for: [row]))
        XCTAssertNil(ref.pictures.object(forKey: "old"))
        let stale = await source.picture(of: row, key: "old", pixels: 44)
        XCTAssertNil(stale)
        try ref.unlock(with: "fox", for: [row])
        try Files.fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 123456789)], ofItemAtPath: file.path)
        _ = try ref.items()
        XCTAssertTrue(ref.password.isEmpty, "even when only the date changed")
        try Files.fm.removeItem(at: file)
        XCTAssertThrowsError(try ref.items())
    }

    @MainActor func testPreviewsOfLockedPicturesStayWithTheOpenArchive() async throws {
        let bench = try await Bench(), pane = bench.pane
        defer { bench.close() }
        let ref = try await bench.open("files.7z"), row = try bench.row("picture.png")
        XCTAssertNil(FetchedThumbnailSource.of(row, in: pane.location), "without the password the app doesn’t try")
        func saved() -> Set<String> {
            Set((ThumbnailDiskCache.folder.flatMap { try? Files.fm.contentsOfDirectory(atPath: $0.path) }) ?? [])
        }
        let before = saved()
        try ref.unlock(with: "fox", for: [row])
        let source = try XCTUnwrap(FetchedThumbnailSource.of(row, in: pane.location))
        let key = Thumbnail.cacheKey(Thumbnail.fetchedVersion(place: source.place, row: row), side: 44)
        let made = await source.picture(of: row, key: key, pixels: 44)
        XCTAssertNotNil(made)
        XCTAssertNotNil(ref.pictures.object(forKey: key as NSString))
        XCTAssertFalse(ThumbnailCache.shared.contains(key), "only the archive keeps it")
        XCTAssertEqual(saved(), before, "nothing is saved")

        await pane.goBack()
        let again = try await bench.open("files.7z")
        XCTAssertFalse(again === ref)
        XCTAssertNil(FetchedThumbnailSource.of(try bench.row("picture.png"), in: pane.location), "the archive opened again shows none")
        XCTAssertNil(again.pictures.object(forKey: key as NSString))
    }

    /// The folder with the previews of before goes at the first start, and only then.
    @MainActor func testTheOldPreviewsGoOnce() async throws {
        let suite = "B81-previews-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)), folder = try XCTUnwrap(ThumbnailDiskCache.folder)
        defer { defaults.removePersistentDomain(forName: suite) }
        ThumbnailDiskCache.store(Data("old".utf8), "an old preview")
        let old = try XCTUnwrap(ThumbnailDiskCache.file("an old preview"))
        XCTAssertTrue(Files.fm.fileExists(atPath: old.path))
        ThumbnailDiskCache.forgetOldPictures(defaults: defaults)
        XCTAssertFalse(Files.fm.fileExists(atPath: old.path), "gone at once")
        try await Self.until("the folder is deleted") { defaults.bool(forKey: ThumbnailDiskCache.forgottenKey) }
        XCTAssertFalse(Files.fm.fileExists(atPath: folder.path + "-old"))

        ThumbnailDiskCache.store(Data("new".utf8), "a new preview")
        let new = try XCTUnwrap(ThumbnailDiskCache.file("a new preview"))
        defer { try? Files.fm.removeItem(at: new) }
        ThumbnailDiskCache.forgetOldPictures(defaults: defaults)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(Files.fm.fileExists(atPath: new.path), "the next start keeps the new ones")
    }

    // MARK: The question on the screen

    private struct Screen: View {
        let pane: Pane
        var body: some View { Text("The list").archivePasswordQuestion(pane) }
    }

    /// iOS loses a question that comes while a page closes. This one waits: for the page with "Browse archive", and for the
    /// question before it.
    @MainActor func testTheQuestionComesWhenThePageBeforeItHasClosed() async throws {
        let bench = try await Bench(), pane = bench.pane
        defer { bench.close() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let before = scene.keyWindow, window = UIWindow(windowScene: scene)
        let root = UIHostingController(rootView: Screen(pane: pane))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; before?.makeKey() }
        func question() -> UIAlertController? {
            guard let alert = root.presentedViewController as? UIAlertController, alert.title == "Archive password",
                  !alert.isBeingPresented, !alert.isBeingDismissed else { return nil }
            return alert
        }
        func openPage() async throws -> UIViewController {
            let page = UIViewController()
            page.view.backgroundColor = .systemBackground
            root.present(page, animated: true)
            try await Self.until("the page is open") { root.presentedViewController === page && !page.isBeingPresented }
            return page
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        // The page begins to close a moment after the archive was tapped, as in the app.
        _ = try await openPage()
        try bench.tap("names.7z")
        let first = try await bench.question("while the page closes")
        try await Task.sleep(nanoseconds: 100_000_000)
        root.dismiss(animated: true)
        try await Self.until("the question is on the screen. Over the list: \(String(describing: root.presentedViewController))") { question() != nil }
        XCTAssertEqual(Set((question()?.actions ?? []).compactMap(\.title)), ["Open", "Cancel"])
        // On an iPhone with saved passwords iOS's bubble with one of them lay over "Open" and got the first tap. A simulator has none.
        XCTAssertEqual(question()?.textFields?.first?.textContentType, .oneTimeCode, "iOS offers no saved password here")
        XCTAssertEqual(pane.archiveQuestion?.id, first.id)

        // A new question takes the place of the one before it.
        let alert = question()
        pane.answer(first, with: "wrong")
        let second = try await bench.question("a wrong password", after: first)
        try await Self.until("the new question is on the screen") { question().map { $0 !== alert } ?? false }
        XCTAssertEqual(pane.archiveQuestion?.id, second.id)

        // When the question goes, nothing stays over the list.
        bench.cancel()
        try await Self.until("the question is gone") { root.presentedViewController == nil }

        // A page that stays is something else that was opened.
        _ = try await openPage()
        try bench.tap("names.7z")
        _ = try await bench.question("under a page")
        try await Self.until("the question is dropped") { pane.archiveQuestion == nil }
        XCTAssertFalse(root.presentedViewController is UIAlertController)
        root.dismiss(animated: false)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(root.presentedViewController)
        bench.checkTheFolder("at the end")
    }
}
