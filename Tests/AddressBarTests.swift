import SwiftUI
import UIKit
import XCTest
@testable import Newexplorer

/// Build 81: the address bar shows the end of the path, the open folder, after every change of the path and of its own width.
@MainActor
final class AddressBarTests: XCTestCase {
    private final class Shown: ObservableObject {
        @Published var names: [String]
        @Published var width: CGFloat
        @Published var updates = 0
        @Published var target = Location.photos(nil)
        init(_ names: [String], width: CGFloat) { (self.names, self.width) = (names, width) }
    }

    /// The bar between two buttons, as in the pane.
    private struct Page: View {
        @ObservedObject var shown: Shown

        var body: some View {
            HStack {
                Color.clear.frame(width: 1 + CGFloat(shown.updates % 2), height: 20)
                AddressBar(crumbs: shown.names.enumerated().map { Crumb(id: $0.offset, title: $0.element, target: shown.target) }) { _ in }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: shown.width)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private let short = ["On My iPhone", "NX"]
    private let folder = ["On My iPhone", "NewExplorer", "Long names of the workshop"]
    private let deeper = ["On My iPhone", "NewExplorer", "Long names of the workshop", "Here"]

    func testTheEndOfThePathIsInTheBar() async throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Before iOS 27 the bar is the one of Build 80") }
        let shown = Shown(folder, width: 250)
        try await onAWindow(shown) { bar in
            let longFolder = bar.contentSize.width
            XCTAssertGreaterThan(longFolder, bar.bounds.width, "the path is longer than the bar")
            try await self.checkEnd(bar, shown, "after the start")

            shown.names = self.deeper
            try await self.checkEnd(bar, shown, "a folder in it")
            XCTAssertGreaterThan(bar.contentSize.width, longFolder + 10, "the longer path is really there")

            shown.width = 330
            try await self.checkEnd(bar, shown, "a wider bar")
            shown.width = 220
            try await self.checkEnd(bar, shown, "a narrower bar")

            shown.names = self.short
            try await self.checkEnd(bar, shown, "a path that fits")
            XCTAssertEqual(bar.contentOffset.x, 0, "it stays at the left")
            shown.names = self.deeper + ["Locked drawings of the workshop.7z"]
            try await self.checkEnd(bar, shown, "an archive, straight from a path that fits")

            // Two changes at once: other panes, another folder.
            shown.names = self.folder
            shown.width = 390
            try await self.checkEnd(bar, shown, "another folder and another width together")
        }
    }

    /// Build 85: during a copy the pane is made anew three times a second, and the bar isn't drawn each time.
    func testB85TheBarIsOnlyDrawnWhenSomethingInItIsDifferent() async throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Before iOS 27 the bar is the one of Build 80") }
        let shown = Shown(folder, width: 250)
        try await onAWindow(shown) { bar in
            try await self.checkEnd(bar, shown, "after the start")
            let before = bar.drawn
            for _ in 0..<5 {
                shown.updates += 1
                try await Task.sleep(nanoseconds: 60_000_000)
            }
            XCTAssertEqual(bar.drawn, before, "nothing in it is different")
            // The same words that open something else, such as the same folder on a new connection.
            shown.target = .place(.onMyIPhone)
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertGreaterThan(bar.drawn, before)
        }
    }

    func testB85TheSamePathIsAnotherOneOnAnotherConnection() {
        let url = URL(fileURLWithPath: "/tmp/Photos"), grant = FolderGrant(url)
        let crumb = Crumb(id: 0, title: "Photos", target: .folder(grant, url))
        XCTAssertEqual(crumb.key, Crumb(id: 0, title: "Photos", target: .folder(grant, url)).key)
        XCTAssertNotEqual(crumb.key, Crumb(id: 0, title: "Photos", target: .folder(FolderGrant(url), url)).key)
        XCTAssertNotEqual(crumb.key, Crumb(id: 0, title: "Photos", target: .folder(grant, url.appendingPathComponent("a"))).key)
        XCTAssertNotEqual(crumb.key, Crumb(id: 0, title: "Pictures", target: .folder(grant, url)).key)
        XCTAssertNotEqual(crumb.key, Crumb(id: 0, title: "Photos", target: nil).key)
    }

    func testAPathMovedWithAFingerStaysUntilAnotherFolderOpens() async throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Before iOS 27 the bar is the one of Build 80") }
        let shown = Shown(deeper, width: 250)
        try await onAWindow(shown) { bar in
            bar.contentOffset.x = 0
            let width = bar.bounds.width
            shown.updates += 2
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(bar.bounds.width, width, accuracy: 0.1)
            XCTAssertEqual(bar.contentOffset.x, 0, "the same folder: the path stays where the finger left it")
            shown.names = self.folder + ["Hree"]
            try await self.checkEnd(bar, shown, "another folder")
            XCTAssertGreaterThan(bar.contentOffset.x, 0)
        }
    }

    // MARK: Steps

    /// The end of the path is at the end of the bar, or the whole path is in it, and it stays like that.
    @available(iOS 27, *)
    private func checkEnd(_ bar: PathScrollView, _ shown: Shown, _ when: String) async throws {
        let wide = Self.width(of: shown.names)
        for pause in [100, 700] {
            try await Task.sleep(nanoseconds: UInt64(pause) * 1_000_000)
            bar.window?.layoutIfNeeded()
            XCTAssertGreaterThan(bar.bounds.width, 100, when)
            XCTAssertEqual(bar.contentOffset.x, max(bar.contentSize.width - bar.bounds.width, 0), accuracy: 0.5, "\(when), after \(pause) ms")
            XCTAssertEqual(bar.contentSize.width, wide, accuracy: 10, "\(when): as wide as this path, not as the one before")
            XCTAssertLessThan(bar.bounds.height, 60, "\(when): one line high")
        }
    }

    /// About as wide as the path is by its words: the parts, a "/" between two of them, 3 points between all of these.
    private static func width(of names: [String]) -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .subheadline), bold = UIFont.systemFont(ofSize: font.pointSize, weight: .semibold)
        func wide(_ word: String, _ font: UIFont) -> CGFloat { (word as NSString).size(withAttributes: [.font: font]).width }
        let words = names.dropLast().map { wide($0, font) + wide("/", font) + 6 }.reduce(0, +)
        return words + wide(names.last ?? "", bold) + 4
    }

    @available(iOS 27, *)
    private func onAWindow(_ shown: Shown, _ steps: (PathScrollView) async throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 300)
        window.rootViewController = UIHostingController(rootView: Page(shown: shown))
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 300_000_000)
        try await steps(XCTUnwrap(Self.bar(in: window), "the bar is on its window"))
    }

    @available(iOS 27, *)
    private static func bar(in view: UIView) -> PathScrollView? {
        if let bar = view as? PathScrollView { return bar }
        for part in view.subviews { if let bar = bar(in: part) { return bar } }
        return nil
    }
}
