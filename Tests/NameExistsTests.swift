import Combine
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

    // MARK: Build 81, after the review: only the question itself counts as the question

    /// What the bar does, without a window: it asks when it is free, asks again when the question didn't come, and does
    /// nothing while the app isn't active.
    func testWhatTheBarDoesWithItsQuestion() {
        var turn = QuestionTurn()
        func next(_ open: Bool, _ over: QuestionPlace.Over, isItsTurn: Bool = true, active: Bool = true) -> QuestionTurn.Step {
            turn.next(open: open, over: over, isItsTurn: isItsTurn, active: active)
        }
        XCTAssertEqual(next(false, .nothing), .ask)
        XCTAssertEqual(next(false, .nothing, isItsTurn: false), .wait, "a viewer is open, and this is the bar under it")
        XCTAssertEqual(next(false, .question), .wait, "the question before is just closing")
        XCTAssertEqual(next(false, .other), .wait)
        for isItsTurn in [true, false] {
            XCTAssertEqual(next(true, .question, isItsTurn: isItsTurn), .seen)
            XCTAssertEqual(next(true, .other, isItsTurn: isItsTurn), .askAgain)
        }

        // Nothing over the bar for a second: asked again, not earlier.
        for look in 1..<10 { XCTAssertEqual(next(true, .nothing), .wait, "look \(look)") }
        XCTAssertEqual(next(true, .nothing), .askAgain)
        XCTAssertEqual(next(false, .nothing), .ask)
        // The question in between starts the second anew.
        for _ in 1..<10 { XCTAssertEqual(next(true, .nothing), .wait) }
        XCTAssertEqual(next(true, .question), .seen)
        for _ in 1..<10 { XCTAssertEqual(next(true, .nothing), .wait) }

        // The app isn't active: nothing happens, however long, and the second doesn't count.
        for over in [QuestionPlace.Over.nothing, .question, .other] {
            for open in [true, false] {
                for _ in 0..<30 { XCTAssertEqual(next(open, over, active: false), .wait) }
            }
        }
        for _ in 1..<10 { XCTAssertEqual(next(true, .nothing), .wait) }
        XCTAssertEqual(next(true, .nothing), .askAgain)

        // Closed without a choice.
        XCTAssertTrue(QuestionTurn.stops(seen: true, active: true))
        XCTAssertFalse(QuestionTurn.stops(seen: false, active: true))
        XCTAssertFalse(QuestionTurn.stops(seen: true, active: false))
        XCTAssertFalse(QuestionTurn.stops(seen: false, active: false))
    }

    /// Only a question with this title or this choice is the bar's own.
    @MainActor func testOtherQuestionsArentTheQuestion() {
        func question(_ title: String?, _ choices: [String], _ style: UIAlertController.Style = .actionSheet) -> UIAlertController {
            let question = UIAlertController(title: title, message: nil, preferredStyle: style)
            for choice in choices { question.addAction(UIAlertAction(title: choice, style: .default)) }
            return question
        }
        XCTAssertTrue(QuestionPlace.isTheQuestion(question("Name already exists", ["Replace", "Keep both", "Skip", "Stop"])))
        XCTAssertTrue(QuestionPlace.isTheQuestion(question("Name already exists", [])))
        XCTAssertTrue(QuestionPlace.isTheQuestion(question(nil, ["Keep both", "Stop"])))
        XCTAssertFalse(QuestionPlace.isTheQuestion(question("New folder", ["Cancel", "Create"], .alert)))
        XCTAssertFalse(QuestionPlace.isTheQuestion(question("Delete “note.txt”?", ["Delete"])))
        XCTAssertFalse(QuestionPlace.isTheQuestion(question(nil, [])))
        let page = UIViewController()
        page.title = "Name already exists"
        XCTAssertFalse(QuestionPlace.isTheQuestion(page))
    }

    /// Another question opens in the same moment, 0 to 200 ms after the transfer began to ask, and closes half a second later.
    /// Every time the app's question is there afterwards, the copy still runs, and the file that was there is unchanged.
    @MainActor func testTheQuestionComesAfterAnotherOneOfTheSameMoment() async throws {
        let copy = try CopyInAWindow()
        defer { copy.close() }
        for delay in stride(from: 0, through: 200, by: 10) {
            try await copy.check("New folder after \(delay) ms", delay: delay,
                                 open: { copy.other.isOpen = true },
                                 close: { copy.other.isOpen = false })
        }
    }

    /// The same with a page that leaves the main screen under it, as the viewer does.
    @MainActor func testTheQuestionComesAfterAPageOfTheSameMoment() async throws {
        let copy = try CopyInAWindow()
        defer { copy.close() }
        for delay in stride(from: 0, through: 200, by: 10) {
            let page = UIViewController()
            page.view.backgroundColor = .systemBackground
            page.modalPresentationStyle = .overFullScreen
            try await copy.check("a page after \(delay) ms", delay: delay,
                                 open: { copy.pages.last?.present(page, animated: true) },
                                 close: { page.presentingViewController?.dismiss(animated: true) })
        }
    }

    /// Once it is open, it stays open and isn't asked again.
    @MainActor func testTheOpenQuestionStaysOpen() async throws {
        let copy = try CopyInAWindow()
        defer { copy.close() }
        try await copy.start("the copy")
        let question = try await copy.waitForTheQuestion("the copy")
        for look in 0..<60 {
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertTrue(copy.pages.last === question, "look \(look)")
            XCTAssertFalse(question.isBeingDismissed, "look \(look)")
        }
        XCTAssertTrue(copy.center.asking)
        try await copy.skip("the copy")
    }

    /// The question waits in the viewer while its bars are hidden: the bar at the bottom stays, and the question comes.
    @MainActor func testTheQuestionStaysInTheViewerWithoutItsBars() async throws {
        let copy = try CopyInAWindow(inViewer: true)
        defer { copy.close() }
        let root = try XCTUnwrap(copy.pages.first)
        let other = UIAlertController(title: "New folder", message: nil, preferredStyle: .alert)
        other.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        root.present(other, animated: false)
        try await copy.wait("the other question is open") { root.presentedViewController === other && !other.isBeingPresented }
        try await copy.start("the copy")
        try await Task.sleep(nanoseconds: 500_000_000)

        // What a tap on a photo does.
        let pager = try XCTUnwrap(Self.controllers(in: root).compactMap { $0 as? UIPageViewController }.first)
        let bars = try XCTUnwrap(Self.controllers(in: root).compactMap { $0 as? UINavigationController }.first)
        func areHidden() -> Bool { bars.isNavigationBarHidden || bars.navigationBar.isHidden || bars.navigationBar.alpha == 0 }
        XCTAssertFalse(areHidden())
        try XCTUnwrap(pager.dataSource as? PagerView.Coordinator).parent.toggleChrome()
        try await copy.wait("the bars are hidden") { areHidden() }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(areHidden(), "the bars are still hidden")
        XCTAssertTrue(copy.center.asking, "the copy waits for an answer")
        XCTAssertNil(other.presentedViewController)

        other.dismiss(animated: false)
        _ = try await copy.waitForTheQuestion("in the viewer")
        try await copy.skip("in the viewer")
    }

    @MainActor private static func controllers(in top: UIViewController) -> [UIViewController] {
        [top] + top.children.flatMap { controllers(in: $0) }
    }

    @MainActor private final class OtherQuestion: ObservableObject { @Published var isOpen = false }

    /// The main screen in small: another question belongs to the list, "Name already exists" to the bar under it.
    private struct Screen: View {
        @ObservedObject var center: TransferCenter
        @ObservedObject var other: OtherQuestion
        var body: some View {
            VStack {
                Text("Files")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .alert("New folder", isPresented: $other.isOpen) {
                        Button("Cancel", role: .cancel) {}
                        Button("Save") {}
                    }
                if center.running { TransferBar(center: center) }
            }
        }
    }

    /// A copy of a file whose name already exists, with its bar in a window of its own.
    @MainActor private final class CopyInAWindow {
        let center = TransferCenter(), other = OtherQuestion()
        private let base: URL, target: URL, old = Data("the file that was there".utf8)
        private let row = Entry(id: "note.txt", name: "note.txt", isFolder: false, bytes: 4, date: nil)
        private let window: UIWindow, before: UIWindow?
        private var result: TransferCenter.Report?
        private var otherIsClosed = false

        init(inViewer: Bool = false) throws {
            XCTAssertEqual(UIApplication.shared.applicationState, .active, "nothing of iOS lies over the app")
            base = try Files.workspace()
            target = base.appendingPathComponent("Target")
            try Files.fm.createDirectory(at: target, withIntermediateDirectories: false)
            try Data("note".utf8).write(to: base.appendingPathComponent("note.txt"))
            try old.write(to: target.appendingPathComponent("note.txt"))
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            before = scene.keyWindow
            window = UIWindow(windowScene: scene)
            if inViewer {
                let request = ViewerRequest(items: [row], start: 0, source: .local(base), outcome: ViewerOutcome())
                window.rootViewController = UIHostingController(rootView: ViewerView(request: request, other: Pane(label: "NameExists"), transfers: center))
            } else {
                window.rootViewController = UIHostingController(rootView: Screen(center: center, other: other))
            }
            window.makeKeyAndVisible()
        }
        func close() {
            window.isHidden = true
            window.rootViewController = nil
            before?.makeKey()
            try? Files.fm.removeItem(at: base)
        }

        /// The window's own page and what lies over it, the last one on top.
        var pages: [UIViewController] {
            var pages = window.rootViewController.map { [$0] } ?? []
            while let next = pages.last?.presentedViewController { pages.append(next) }
            return pages
        }
        func wait(_ what: String, _ done: () -> Bool) async throws {
            for _ in 0..<500 where !done() { try await Task.sleep(nanoseconds: 20_000_000) }
            _ = try XCTUnwrap(done() ? true : nil, what)
        }
        /// Starts the copy and waits until it asks.
        func start(_ name: String) async throws {
            result = nil
            center.start([row], from: .local(base), to: .local(target), move: false) { [weak self] in self?.result = $0 }
            try await wait(name + ": the copy asks") { self.center.prompt != nil }
        }
        func waitForTheQuestion(_ name: String) async throws -> UIViewController {
            try await wait(name + ": the question came") {
                self.pages.last.map { QuestionPlace.isTheQuestion($0) && !$0.isBeingPresented && !$0.isBeingDismissed } ?? false
            }
            return try XCTUnwrap(pages.last)
        }
        /// Answers the question. The copy ends, nothing is changed, and nothing lies over the window any more.
        func skip(_ name: String) async throws {
            center.choose(.skip, forAll: false)
            try await wait(name + ": the copy has ended") { self.result != nil }
            XCTAssertEqual(result?.stopped, false, name)
            XCTAssertEqual(result?.skipped, 1, name)
            try checkTheFile(name)
            try await wait(name + ": the question is closed") { self.pages.count == 1 }
        }
        private func checkTheFile(_ name: String) throws {
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("note.txt")), old, name)
            XCTAssertEqual(try Files.fm.contentsOfDirectory(atPath: target.path), ["note.txt"], name)
        }

        /// One copy, with something else that opens `delay` ms after the copy began to ask and closes half a second later.
        func check(_ name: String, delay: Int, open: @escaping @MainActor () -> Void, close: @escaping @MainActor () -> Void) async throws {
            otherIsClosed = false
            let watcher = center.$prompt.first { $0 != nil }.sink { _ in
                Task { @MainActor [weak self] in
                    if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
                    open()
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    close()
                    self?.otherIsClosed = true
                }
            }
            defer { watcher.cancel() }
            try await start(name)
            let id = center.prompt?.id
            try await wait(name + ": the other one is closed") { self.otherIsClosed }
            _ = try await waitForTheQuestion(name)
            // It stays, also after the other one has gone.
            try await Task.sleep(nanoseconds: 500_000_000)
            _ = try await waitForTheQuestion(name)
            XCTAssertNil(result, name + ": the copy still runs")
            XCTAssertTrue(center.running, name)
            XCTAssertEqual(center.prompt?.id, id, name)
            try checkTheFile(name)
            try await skip(name)
        }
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
