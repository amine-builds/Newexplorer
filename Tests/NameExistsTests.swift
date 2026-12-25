import SwiftUI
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

    /// A page that lies over the bar of the copy stays open, the copy waits, and the question comes when the page is closed.
    @MainActor func testTheQuestionWaitsUntilThePageOverItIsClosed() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let target = base.appendingPathComponent("Target")
        try Files.fm.createDirectory(at: target, withIntermediateDirectories: false)
        for folder in [base, target] { try Data("note".utf8).write(to: folder.appendingPathComponent("note.txt")) }
        let row = Entry(id: "note.txt", name: "note.txt", isFolder: false, bytes: 4, date: nil)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let before = scene.keyWindow
        let center = TransferCenter()
        let window = UIWindow(windowScene: scene)
        let root = UIHostingController(rootView: TransferBar(center: center))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; before?.makeKey() }
        let page = UIViewController()
        page.view.backgroundColor = .systemBackground
        root.present(page, animated: false)
        for _ in 0..<100 where root.presentedViewController == nil || page.isBeingPresented { try await Task.sleep(nanoseconds: 20_000_000) }

        let ended = expectation(description: "the copy has ended")
        var result: TransferCenter.Report?
        center.start([row], from: .local(base), to: .local(target), move: false) { result = $0; ended.fulfill() }
        for _ in 0..<500 where center.prompt == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(root.presentedViewController === page, "the page is still open")
        XCTAssertNil(page.presentedViewController, "nothing lies over the page")
        XCTAssertEqual(center.prompt?.name, "note.txt", "the copy waits for an answer")
        XCTAssertTrue(center.running)

        page.dismiss(animated: false)
        for _ in 0..<250 where root.presentedViewController == nil || root.presentedViewController === page { try await Task.sleep(nanoseconds: 20_000_000) }
        let question = try XCTUnwrap(root.presentedViewController, "the question came")
        XCTAssertFalse(question === page)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(root.presentedViewController === question, "it stays until it is answered")
        XCTAssertEqual(center.prompt?.name, "note.txt")
        center.choose(.skip, forAll: false)
        await fulfillment(of: [ended], timeout: 20)
        XCTAssertEqual(result?.stopped, false)
        XCTAssertEqual(result?.skipped, 1)
    }

    @MainActor private final class CountingCenter: TransferNotificationCenter {
        var asked = 0
        func requestAuthorization() async -> Bool { asked += 1; return true }
        func isAuthorized() async -> Bool { true }
        func post(identifier: String, content: TransferNotificationContent) async {}
    }

    /// iOS's question about notifications waits until the person has chosen, and the time spent choosing doesn't count.
    @MainActor func testIOSDoesntAskAboutNotificationsOverTheQuestion() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let target = base.appendingPathComponent("Target")
        try Files.fm.createDirectory(at: target, withIntermediateDirectories: false)
        for folder in [base, target] { try Data("note".utf8).write(to: folder.appendingPathComponent("note.txt")) }
        let row = Entry(id: "note.txt", name: "note.txt", isFolder: false, bytes: 4, date: nil)
        let fake = CountingCenter(), suite = "B81-ask-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = TransferCenter(notifications: TransferNotifications(center: fake, defaults: defaults, inForeground: { true }))
        let ended = expectation(description: "the copy has ended")
        center.start([row], from: .local(base), to: .local(target), move: false) { _ in ended.fulfill() }
        for _ in 0..<500 where !center.asking { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(center.asking)
        try await Task.sleep(nanoseconds: UInt64((TransferNotifications.askAfter + 1.5) * 1_000_000_000))
        XCTAssertTrue(center.asking, "the app's question is still open")
        XCTAssertEqual(fake.asked, 0, "iOS doesn't ask over the app's question")
        center.choose(.skip, forAll: false)
        await fulfillment(of: [ended], timeout: 20)
        XCTAssertEqual(fake.asked, 0, "the time spent choosing doesn't count")
        XCTAssertFalse(defaults.bool(forKey: TransferNotifications.askedKey))
    }
}
