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

    /// What the bar does, without a window: it asks when it is free, asks again when the question didn't come, but not without
    /// end, and does nothing while the app isn't active.
    func testWhatTheBarDoesWithItsQuestion() {
        var turn = QuestionTurn()
        func next(_ open: Bool, _ over: QuestionPlace.Over, isItsTurn: Bool = true, active: Bool = true) -> QuestionTurn.Step {
            turn.next(open: open, over: over, isItsTurn: isItsTurn, active: active)
        }
        XCTAssertEqual(next(false, .nothing), .ask)
        XCTAssertEqual(next(false, .nothing, isItsTurn: false), .wait, "a viewer is open, and this is the bar under it")
        XCTAssertEqual(next(false, .question), .wait, "the question before is just closing")
        XCTAssertEqual(next(false, .other), .wait)
        XCTAssertEqual(next(true, .question), .seen)
        XCTAssertEqual(next(true, .other), .askAgain)
        // Build 87: a page that is just opening says in a moment what it is. Until then nothing is asked and nothing is closed.
        for open in [false, true] { for _ in 0..<30 { XCTAssertEqual(next(open, .opening), .wait) } }
        for over in [QuestionPlace.Over.nothing, .question, .other, .opening] {
            XCTAssertEqual(next(true, over, isItsTurn: false), .askAgain, "the other bar asks, and what lies there is its question")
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
        for over in [QuestionPlace.Over.nothing, .question, .other, .opening] {
            for open in [true, false] {
                for _ in 0..<30 { XCTAssertEqual(next(open, over, active: false), .wait) }
            }
        }
        for _ in 1..<10 { XCTAssertEqual(next(true, .nothing), .wait) }
        XCTAssertEqual(next(true, .nothing), .askAgain)

        // An iOS that shows the question in a form that the app doesn't know: asked again three times, then it stays open and
        // counts as seen. Build 87: not when nothing lies over the bar. Then nobody has seen it, and it is asked again without end, later every
        // 5 seconds.
        func isAskedAgain(_ over: QuestionPlace.Over, _ name: String, after looks: Int = 10) {
            XCTAssertEqual(next(false, .nothing), .ask, name)
            if over == .nothing { for _ in 1..<looks { XCTAssertEqual(next(true, over), .wait, name) } }
            XCTAssertEqual(next(true, over), .askAgain, name)
        }
        func staysOpen(_ over: QuestionPlace.Over, _ name: String) {
            if over == .nothing { return (1...20).forEach { isAskedAgain(over, name + ", time \($0) later", after: 50) } }
            XCTAssertEqual(next(false, .nothing), .ask, name)
            for _ in 0..<50 { XCTAssertEqual(next(true, over), .seen, name) }
        }
        for over in [QuestionPlace.Over.other, .nothing] {
            turn = QuestionTurn()
            for time in 1...3 { isAskedAgain(over, "\(over), time \(time)") }
            staysOpen(over, "\(over)")
            // What lay there unrecognised has gone: that wasn't the question, or it is over. It is asked again.
            if over == .other {
                for _ in 1..<50 { XCTAssertEqual(next(true, .nothing), .wait) }
                XCTAssertEqual(next(true, .nothing), .askAgain)
            }
            // Recognised in between: the count starts anew.
            XCTAssertEqual(next(true, .question), .seen)
            for time in 1...3 { isAskedAgain(over, "\(over) after it was recognised, time \(time)") }
            staysOpen(over, "\(over) after it was recognised")
            // While the other bar asks, nothing counts.
            turn = QuestionTurn()
            for _ in 0..<20 { XCTAssertEqual(next(true, over, isItsTurn: false), .askAgain) }
            for time in 1...3 { isAskedAgain(over, "\(over) after the other bar, time \(time)") }
            staysOpen(over, "\(over) after the other bar")
        }

        // Closed without a choice.
        XCTAssertTrue(QuestionTurn.stops(seen: true, active: true))
        XCTAssertFalse(QuestionTurn.stops(seen: false, active: true))
        XCTAssertFalse(QuestionTurn.stops(seen: true, active: false))
        XCTAssertFalse(QuestionTurn.stops(seen: false, active: false))
    }

    /// Only the page with its own sign, and the question about outside, are the bar's own.
    @MainActor func testOtherQuestionsArentTheQuestion() {
        func question(_ title: String?, _ choices: [String], _ style: UIAlertController.Style = .actionSheet) -> UIAlertController {
            let question = UIAlertController(title: title, message: nil, preferredStyle: style)
            for choice in choices { question.addAction(UIAlertAction(title: choice, style: .default)) }
            return question
        }
        XCTAssertTrue(QuestionPlace.isTheQuestion(question(AwayWords.title, [AwayWords.goOn, AwayWords.wait])))
        XCTAssertTrue(QuestionPlace.isTheQuestion(question(AwayWords.title, [])))
        XCTAssertTrue(QuestionPlace.isTheQuestion(question(nil, [AwayWords.wait])))
        XCTAssertFalse(QuestionPlace.isTheQuestion(question("New folder", ["Cancel", "Create"], .alert)))
        XCTAssertFalse(QuestionPlace.isTheQuestion(question("Delete “note.txt”?", ["Delete"])))
        XCTAssertFalse(QuestionPlace.isTheQuestion(question(nil, [])))
        let page = UIViewController()
        page.title = "Name already exists"
        XCTAssertFalse(QuestionPlace.isTheQuestion(page), "the words alone don't count")
        // Build 87: a page without its view yet, and one with the sign of another page.
        XCTAssertFalse(QuestionPlace.isTheQuestion(UIViewController()))
        let other = UIHostingController(rootView: Text("Name already exists"))
        other.loadViewIfNeeded()
        XCTAssertFalse(QuestionPlace.isTheQuestion(other))
    }

    /// Build 87: while something else is there the page doesn't open, and that doesn't stand in the way of the next try. When the app closes it,
    /// nobody has pressed Stop.
    @MainActor func testB87ThePageOpensAfterATryThatWasRefused() async throws {
        let copy = try CopyInAWindow()
        defer { copy.close() }
        let root = try XCTUnwrap(copy.pages.first), names = NamePage(), center = TransferCenter()
        for animated in [false, true] {
            let other = UIViewController()
            other.modalPresentationStyle = .overFullScreen
            root.present(other, animated: animated)
            let prompt = TransferCenter.Prompt(name: "a", place: "B", more: true), next = TransferCenter.Prompt(name: "b", place: "B", more: true)
            for _ in 0..<5 { names.open(prompt, of: center, over: root) }
            XCTAssertFalse(names.isOpen(prompt.id))
            XCTAssertTrue(root.presentedViewController === other)
            try await copy.wait("the other one is open") { !other.isBeingPresented }
            root.dismiss(animated: animated)
            try await copy.wait("the other one is closed") { copy.pages.count == 1 }
            names.open(prompt, of: center, over: root)
            let page = try await copy.waitForTheQuestion("after the other one")
            XCTAssertTrue(names.isOpen(prompt.id) && !names.isOpen(next.id))
            // Neither opened twice nor closed by another question.
            names.open(next, of: center, over: root)
            names.close(next.id)
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertTrue(copy.pages.last === page && !page.isBeingDismissed && names.isOpen(prompt.id))
            names.close(prompt.id)
            XCTAssertFalse(names.isOpen(prompt.id))
            try await copy.wait("it is closed") { copy.pages.count == 1 }
        }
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
                                 close: { Self.close(page) })
        }
    }
    /// Closes the page as soon as it is open. On a slow Mac it can still be opening after half a second, and then UIKit closes nothing.
    @MainActor private static func close(_ page: UIViewController) {
        Task { @MainActor in
            for _ in 0..<100 {
                if let below = page.presentingViewController, !page.isBeingPresented, !page.isBeingDismissed { below.dismiss(animated: true) }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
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
            XCTAssertTrue(copy.pages.last === question, "look \(look). Over the bar: \(copy.above)")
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

    /// The question is open in the viewer, and the viewer closes with it: that isn't Stop. The question comes on the main screen,
    /// the copy still runs, and the file that was there is unchanged.
    @MainActor func testAnOpenQuestionThatGoesWithItsViewerComesOnTheMainScreen() async throws {
        let copy = try CopyInAWindow(underAViewer: true)
        defer { copy.close() }
        for zoom in [false, true] {
            for pulled in [false, true] {
                let name = (zoom ? "with the zoom" : "without the zoom") + (pulled ? ", a finger pulls the viewer" : "")
                try await copy.openTheViewer(name, zoom: zoom)
                if pulled { try copy.pager().drag(CGSize(width: 90, height: 0)) }
                try await copy.start(name)
                _ = try await copy.waitForTheQuestion(name)
                XCTAssertEqual(copy.pages.count, 3, name + ": the question is over the viewer. " + copy.above)
                try await Task.sleep(nanoseconds: 500_000_000)
                let id = copy.center.prompt?.id
                try copy.pager().close()
                try await copy.checkTheMainScreenAsks(name, id)
            }
        }
    }

    /// The same for a question that comes while the viewer closes: the copy asks up to 0.2 seconds before the viewer begins to
    /// close, and up to 0.2 seconds after that.
    @MainActor func testAQuestionThatComesWhileTheViewerClosesComesOnTheMainScreen() async throws {
        let copy = try CopyInAWindow(underAViewer: true)
        defer { copy.close() }
        for zoom in [false, true] {
            for delay in stride(from: 0, through: 200, by: 50) {
                let name = (zoom ? "with the zoom" : "without the zoom") + ", closed \(delay) ms after the copy asks"
                try await copy.openTheViewer(name, zoom: zoom)
                try await copy.start(name)
                let id = copy.center.prompt?.id
                try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                try copy.pager().close()
                try await copy.checkTheMainScreenAsks(name, id)
            }
            for delay in stride(from: 0, through: 200, by: 50) {
                let name = (zoom ? "with the zoom" : "without the zoom") + ", the copy starts \(delay) ms after the viewer begins to close"
                try await copy.openTheViewer(name, zoom: zoom)
                try copy.pager().close()
                try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                try await copy.start(name)
                try await copy.checkTheMainScreenAsks(name, copy.center.prompt?.id)
            }
        }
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

    @MainActor private final class OpenViewer: ObservableObject {
        @Published var request: ViewerRequest?
        var zooms = false
        let pane = Pane(label: "NameExists")
    }

    /// The main screen in small with a viewer over it, as a tap on a file opens it.
    private struct ScreenWithViewer: View {
        @ObservedObject var center: TransferCenter
        @ObservedObject var viewer: OpenViewer
        @Namespace private var zoom
        var body: some View {
            VStack {
                Text("Files")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .matchedTransitionSource(id: "note.txt", in: zoom)
                if center.running { TransferBar(center: center) }
            }
            .fullScreenCover(item: $viewer.request) { request in
                ViewerView(request: request, other: viewer.pane, transfers: center, zoom: viewer.zooms ? zoom : nil)
            }
        }
    }

    /// A copy of a file whose name already exists, with its bar in a window of its own.
    @MainActor private final class CopyInAWindow {
        let center = TransferCenter(), other = OtherQuestion(), viewer = OpenViewer()
        private let base: URL, target: URL, old = Data("the file that was there".utf8)
        private let row = Entry(id: "note.txt", name: "note.txt", isFolder: false, bytes: 4, date: nil)
        private let window: UIWindow, before: UIWindow?
        private var result: TransferCenter.Report?
        private var otherIsClosed = false

        init(inViewer: Bool = false, underAViewer: Bool = false) throws {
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
            } else if underAViewer {
                window.rootViewController = UIHostingController(rootView: ScreenWithViewer(center: center, viewer: viewer))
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
        /// What lies over the window's own page, for the message of a test: class, title and choices.
        var above: String {
            let above = pages.dropFirst().map { page in
                let choices = (page as? UIAlertController)?.actions.map { $0.title ?? "without a name" } ?? Self.words(in: page.viewIfLoaded)
                return "\(type(of: page)), title \(page.title ?? "none"), choices \(choices.prefix(20))"
            }
            let active = UIApplication.shared.applicationState == .active ? "" : ". The app isn't active: something of iOS lies over it"
            return (above.isEmpty ? "nothing" : above.joined(separator: "; ")) + active
        }
        private static func words(in view: UIView?) -> [String] {
            guard let view else { return [] }
            let own = (view as? UILabel)?.text ?? view.accessibilityLabel
            return (own.map { [$0] } ?? []) + view.subviews.flatMap { words(in: $0) }
        }
        func wait(_ what: @autoclosure () -> String, _ done: () -> Bool) async throws {
            for _ in 0..<500 where !done() { try await Task.sleep(nanoseconds: 20_000_000) }
            _ = try XCTUnwrap(done() ? true : nil, what())
        }

        func openTheViewer(_ name: String, zoom: Bool) async throws {
            viewer.zooms = zoom
            viewer.request = ViewerRequest(items: [row], start: 0, source: .local(base), outcome: ViewerOutcome())
            try await wait(name + ": the viewer is open. " + self.above) {
                self.pages.count == 2 && !self.pages[1].isBeingPresented && self.center.viewers == 1
            }
        }
        /// The viewer's pager, which takes the back swipe and the pull-down.
        func pager() throws -> PagerView {
            let page = try XCTUnwrap(pages.dropFirst().first, "the viewer is open")
            let pager = try XCTUnwrap(NameExistsTests.controllers(in: page).compactMap { $0 as? UIPageViewController }.first)
            return try XCTUnwrap(pager.dataSource as? PagerView.Coordinator).parent
        }
        /// The viewer is gone, the same question is on the main screen, and nothing has been answered. Then Skip.
        func checkTheMainScreenAsks(_ name: String, _ id: UUID?) async throws {
            try await wait(name + ": the viewer is gone. " + self.above) {
                self.center.viewers == 0 && self.viewer.request == nil && !self.pages.contains { !NameExistsTests.controllers(in: $0).filter { $0 is UIPageViewController }.isEmpty }
            }
            _ = try await waitForTheQuestion(name)
            // It stays.
            try await Task.sleep(nanoseconds: 500_000_000)
            _ = try await waitForTheQuestion(name)
            XCTAssertEqual(pages.count, 2, name + ": the question is over the main screen. " + above)
            XCTAssertNotNil(id, name)
            XCTAssertEqual(center.prompt?.id, id, name)
            XCTAssertTrue(center.asking, name)
            XCTAssertTrue(center.running, name)
            XCTAssertNil(result, name + ": the copy still runs")
            try checkTheFile(name)
            try await skip(name)
        }
        /// Starts the copy and waits until it asks.
        func start(_ name: String) async throws {
            result = nil
            center.start([row], from: .local(base), to: .local(target), move: false) { [weak self] in self?.result = $0 }
            try await wait(name + ": the copy asks") { self.center.prompt != nil }
        }
        func waitForTheQuestion(_ name: String) async throws -> UIViewController {
            try await wait(name + ": the question came. Over the bar: " + self.above) {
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
