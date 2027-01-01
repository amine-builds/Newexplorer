import SwiftUI
import XCTest
@testable import Newexplorer

/// Build 87: the question "Name already exists" with size and date of both and one switch for all. What stands behind it is as before:
/// ReplaceAllTests, Build73Tests (T9) and NameExistsTests.
final class Build87NameTests: XCTestCase {
    private let old = Date(timeIntervalSince1970: 1_700_000_000), new = Date(timeIntervalSince1970: 1_750_000_000)

    /// Two folders with the same names in them.
    private func folders(_ names: [String]) throws -> (base: URL, from: URL, to: URL, items: [Entry]) {
        let base = try Files.workspace(), from = base.appendingPathComponent("From"), to = base.appendingPathComponent("To")
        for folder in [from, to] { try Files.fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        var items: [Entry] = []
        for name in names {
            try Data("the new \(name)".utf8).write(to: from.appendingPathComponent(name))
            try Data("old".utf8).write(to: to.appendingPathComponent(name))
            try Files.fm.setAttributes([.modificationDate: old], ofItemAtPath: to.appendingPathComponent(name).path)
            items.append(Entry(id: name, name: name, isFolder: false, bytes: Int64("the new \(name)".utf8.count), date: new))
        }
        return (base, from, to, items)
    }
    @MainActor private func question(_ center: TransferCenter, after last: UUID? = nil) async throws -> TransferCenter.Prompt? {
        for _ in 0..<1000 {
            if let prompt = center.prompt, prompt.id != last { return prompt }
            if !center.running { return nil }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw ExplorerError("no question and no end")
    }

    @MainActor func testB87TheQuestionSaysSizeAndDateOfBoth() async throws {
        let (base, from, to, items) = try folders(["a.txt"])
        defer { try? Files.fm.removeItem(at: base) }
        let center = TransferCenter()
        center.start(items, from: .local(from), to: .local(to), move: false) { _ in }
        let asked = try await question(center)
        let prompt = try XCTUnwrap(asked)
        XCTAssertEqual(prompt.sides?.new, NameSides.Side(bytes: 13, date: new))
        XCTAssertEqual(prompt.sides?.there, NameSides.Side(bytes: 3, date: old))
        XCTAssertFalse(prompt.more, "one file alone has no switch for all")
        XCTAssertTrue(NameQuestion.words(prompt).contains("“a.txt” already exists in"))
        center.choose(.stop, forAll: false)
        for _ in 0..<500 where center.running { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    func testB87SizeAndDateInWords() {
        let day = old.formatted(date: .abbreviated, time: .shortened)
        XCTAssertEqual(NameSides.Side(bytes: 1_200_000, date: old).text, ByteCountFormatter.string(fromByteCount: 1_200_000, countStyle: .file) + " · " + day)
        XCTAssertEqual(NameSides.Side(kind: .folder, bytes: 4096, date: old).text, "Folder · " + day, "a folder has no size of its own")
        XCTAssertEqual(NameSides.Side(kind: .link).text, "Link")
        XCTAssertEqual(NameSides.Side(date: old).text, day)
        XCTAssertEqual(NameSides.Side().text, "Size and date aren’t known")
        // What a server has told.
        let row = ListedName(name: "a.txt", isFolder: false, look: ServerLook(kind: .file, size: 5, date: 1_700_000_000))
        XCTAssertEqual(NameSides.Side(row), NameSides.Side(bytes: 5, date: old))
        XCTAssertEqual(NameSides.Side(ListedName(name: "a", isFolder: true)), NameSides.Side(kind: .folder))
    }

    /// Where each Replace is chosen one at a time, or where there is none, the switch doesn't change that.
    func testB87WhatTheSwitchAllows() {
        func prompt(_ replaces: Bool, _ all: Bool, note: String? = nil) -> TransferCenter.Prompt {
            TransferCenter.Prompt(name: "a", place: "B", more: true, canReplace: replaces, note: note, canReplaceAll: all)
        }
        XCTAssertTrue(prompt(true, true).replaces(forAll: false))
        XCTAssertTrue(prompt(true, true).replaces(forAll: true))
        XCTAssertTrue(prompt(true, false).replaces(forAll: false))
        XCTAssertFalse(prompt(true, false).replaces(forAll: true), "a folder on a PC")
        XCTAssertFalse(prompt(false, true).replaces(forAll: false))
        XCTAssertFalse(prompt(false, true).replaces(forAll: true))
        XCTAssertEqual(NameQuestion.words(prompt(true, true)), "“a” already exists in B. Replace overwrites it. Keep both adds a number to the new copy.")
        XCTAssertEqual(NameQuestion.words(prompt(false, true, note: "It can’t be replaced.")), "“a” already exists in B. It can’t be replaced. Keep both adds a number to the new copy.")
    }

    /// "Do this for all" with Replace on this iPhone. Another app changes the second file while the question is open: it stays as the other
    /// app left it, and the copy says so and stops.
    @MainActor func testB87AFileThatChangesInBetweenStaysAlsoWithDoThisForAll() async throws {
        for changes in [false, true] {
            let (base, from, to, items) = try folders(["a.txt", "b.txt"])
            defer { try? Files.fm.removeItem(at: base) }
            let center = TransferCenter()
            var report: TransferCenter.Report?
            center.start(items, from: .local(from), to: .local(to), move: false) { report = $0 }
            let asked = try await question(center)
            let first = try XCTUnwrap(asked)
            XCTAssertTrue(first.more && first.replaces(forAll: true))
            if changes { try Data("their words".utf8).write(to: to.appendingPathComponent("b.txt")) }
            center.choose(.replace, forAll: true)
            let second = try await question(center, after: first.id)
            XCTAssertNil(second, "no second question")
            for _ in 0..<500 where report == nil { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertEqual(try String(contentsOf: to.appendingPathComponent("a.txt"), encoding: .utf8), "the new a.txt")
            XCTAssertEqual(try String(contentsOf: to.appendingPathComponent("b.txt"), encoding: .utf8), changes ? "their words" : "the new b.txt")
            XCTAssertEqual(report?.done, changes ? 1 : 2)
            XCTAssertEqual(report?.failure != nil, changes)
            XCTAssertEqual(try Files.fm.contentsOfDirectory(atPath: to.path).sorted(), ["a.txt", "b.txt"])
        }
    }

    /// The switch is off each time it asks, and the page is as high as its words.
    @MainActor func testB87ThePageShowsTheSwitchOnlyWhenMoreComeAndItIsOff() async throws {
        func switches(_ view: UIView) -> [UISwitch] { (view as? UISwitch).map { [$0] } ?? view.subviews.flatMap { switches($0) } }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for more in [false, true] {
            let window = UIWindow(windowScene: scene), prompt = TransferCenter.Prompt(name: "a", place: "B", more: more)
            let host = UIHostingController(rootView: NameQuestion(prompt: prompt) { _, _ in })
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true }
            for _ in 0..<100 where switches(host.view).count != (more ? 1 : 0) || host.view.subviews.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertEqual(switches(host.view).map(\.isOn), more ? [false] : [])
            XCTAssertTrue(QuestionPlace.isTheQuestion(host), "the page is known by its own sign")
        }
    }
}
