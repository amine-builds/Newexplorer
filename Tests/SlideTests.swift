// These tests need App/SlideCheck.swift, which is only in Debug builds. GitHub builds its tests in Debug, so they all run there.
#if DEBUG
import SwiftUI
import UIKit
import XCTest
@testable import Newexplorer

/// Build 81: the slide between tabs and two panes, on the app's own main screen, which is open while the unit tests run.
/// The simulator can't show the parts that iOS leaves out during a slide, the real times, the bounce or the haptic. The
/// iPhone decides about those.
@MainActor
final class SlideTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")

    private typealias State = SlideCheck.State
    private let panes = State(tabs: false, active: 0)
    private let tab1 = State(tabs: true, active: 0)
    private let tab2 = State(tabs: true, active: 1)
    private var check: SlideCheck { .shared }

    /// The first row in view of a list, and how much of it is scrolled away.
    private struct Scroll: Equatable {
        let row: Int
        let hidden: CGFloat
    }

    // MARK: Places

    func testBothPanesEndInTheirPlaces() async throws {
        try await onMainScreen { screen in
            for wide in [false, true] {
                try await turn(wide: wide)
                // To two panes from tab 1 and from tab 2, back to tabs, and from tab to tab both ways.
                for state in [tab1, panes, tab1, tab2, State(tabs: false, active: 1), tab2, tab1] {
                    try await show(state, screen)
                    try checkPlaces(state, "\(wide ? "landscape" : "portrait"), \(state)")
                }
            }
        }
    }

    // MARK: Same panes

    func testFourSwitchesLeaveBothPanesAsTheyWere() async throws {
        try await onMainScreen { screen in
            try await open(rowsA: 120, rowsB: 90, screen)
            let (first, second) = (screen.panes()[0].pane, screen.panes()[1].pane)
            try await show(panes, screen)
            first.query = "row"
            second.query = "row"
            first.setSelecting(true)
            second.setSelecting(true)
            first.marked = ["a-row-020.txt", "a-row-041.txt"]
            second.marked = ["b-row-030.txt"]
            try await wait(0.5)
            try scroll("A", to: 1400)
            try scroll("B", to: 900)
            try await wait(0.5)
            let before = try [XCTUnwrap(scrolled("A")), XCTUnwrap(scrolled("B"))]
            for state in [tab1, tab2, tab1, panes] { try await show(state, screen) }
            for (label, old) in zip(["A", "B"], before) {
                let new = try XCTUnwrap(scrolled(label), "pane \(label) went to its top")
                XCTAssertEqual(new.row, old.row, "first row of pane \(label)")
                XCTAssertEqual(new.hidden, old.hidden, accuracy: 2, "scroll position of pane \(label)")
            }
            XCTAssertEqual(first.location.title, "A")
            XCTAssertEqual(second.location.title, "B")
            XCTAssertEqual(first.query, "row")
            XCTAssertEqual(second.query, "row")
            XCTAssertEqual(first.marked, ["a-row-020.txt", "a-row-041.txt"])
            XCTAssertEqual(second.marked, ["b-row-030.txt"])
        }
    }

    // MARK: Fast taps

    /// `testBothPanesEndInTheirPlaces` shows that slow taps end in the same places.
    func testTwoFastTapsEndLikeTwoSlowOnes() async throws {
        try await onMainScreen { screen in
            try await open(rowsA: 40, rowsB: 40, screen)
            let taps: [(from: State, first: State, second: State)] = [
                (panes, tab1, panes), (tab1, panes, tab1), (tab1, tab2, tab1), (tab2, State(tabs: false, active: 1), tab2)]
            for tap in taps {
                try await show(tap.from, screen)
                screen.show(tap.first)
                try await wait(0.15)
                screen.show(tap.second)
                try await settle()
                let note = "\(tap.first) then \(tap.second)"
                try checkPlaces(tap.second, note)
                try checkTaps(tap.second, note)
            }
        }
    }

    // MARK: Rows

    func testASwitchBuildsFewRowsAndNoMenu() async throws {
        try await onMainScreen { screen in
            try await open(rowsA: 150, rowsB: 40, screen)
            try await show(tab1, screen)
            for (number, state) in [panes, tab1, tab2, tab1].enumerated() {
                let rows = check.rows, menus = check.menus, start = [frame("A"), frame("B")]
                screen.show(state)
                for _ in 0..<500 where [frame("A"), frame("B")] == start { try await wait(0.004) }
                let first = check.rows - rows
                try await settle()
                note("Switch \(number + 1): \(first) rows built before the panes moved, \(check.rows - rows) in all, \(check.menus - menus) menus")
                XCTAssertLessThanOrEqual(check.rows - rows, 60, "rows built in switch \(number + 1)")
                XCTAssertEqual(check.menus - menus, 0, "menus planned in switch \(number + 1)")
            }
            XCTAssertGreaterThan(check.rows, 0, "the rows are counted")
        }
    }

    func testAFolderComesBackAtItsOldPlace() async throws {
        try await onMainScreen { screen in
            try await open(rowsA: 150, rowsB: 3, screen)
            try await show(tab1, screen)
            let first = screen.panes()[0].pane
            let away = folder.appendingPathComponent("B")
            defer { PaneLayouts.shared.setGrid(false, for: "A") }
            for grid in [false, true] {
                PaneLayouts.shared.setGrid(grid, for: "A")
                try await wait(0.5)
                try scroll("A", to: grid ? 2000 : 2600)
                try await wait(0.5)
                let before = try XCTUnwrap(scrolled("A"), "the list is scrolled")
                XCTAssertGreaterThan(before.row, grid ? 5 : 20)
                await first.open(.local(away))
                try await wait(0.6)
                await first.goBack()
                try await wait(1)
                let after = try XCTUnwrap(scrolled("A"), "the folder opened at its top")
                note("\(grid ? "Grid" : "List"): line \(before.row) before, line \(after.row) after going back")
                XCTAssertLessThanOrEqual(abs(after.row - before.row), grid ? 1 : 3)
            }
        }
    }

    func testTheFoundRowIsStillHighlighted() async throws {
        try await onMainScreen { screen in
            try await show(tab1, screen)
            let first = screen.panes()[0].pane
            let parent = folder.appendingPathComponent("Parent")
            for number in 0..<90 {
                try Files.fm.createDirectory(at: parent.appendingPathComponent(numbered("folder", number, "")), withIntermediateDirectories: true)
            }
            await first.open(.local(parent))
            await first.open(first.location.subdirectory(numbered("folder", 60, "")))
            try await wait(0.5)
            await first.goToParent()
            let row = try XCTUnwrap(first.listed.firstIndex { $0.name == numbered("folder", 60, "") })
            // The row's background against the one below it: while it is highlighted, and once that has faded.
            var gaps: [Double] = []
            for _ in 0..<15 {
                try await wait(0.1)
                if let gap = try difference("A", row: row) { gaps.append(gap) }
            }
            XCTAssertFalse(gaps.isEmpty, "the list went to the folder it came from")
            try await wait(1.5)
            let rest = try XCTUnwrap(try difference("A", row: row), "the row is still in view")
            note("Highlight: \(gaps.max() ?? 0) of 255 against the next row, \(rest) after it has faded")
            XCTAssertGreaterThanOrEqual(gaps.filter { $0 - rest > 4 }.count, 3, "highlighted for about a second: \(gaps)")
        }
    }

    /// In the grid too, going back shows the folder you come from, in whichever column it is.
    func testGoingBackInTheGridShowsTheFolderYouComeFrom() async throws {
        try await onMainScreen { screen in
            try await show(tab1, screen)
            let first = screen.panes()[0].pane, parent = folder.appendingPathComponent("Parent")
            for number in 0..<90 {
                try Files.fm.createDirectory(at: parent.appendingPathComponent(numbered("folder", number, "")), withIntermediateDirectories: true)
            }
            PaneLayouts.shared.setGrid(true, for: "A")
            defer { PaneLayouts.shared.setGrid(false, for: "A") }
            let columns = PaneLayouts.shared.columns("A")
            for number in 60..<60 + columns {
                await first.open(.local(parent), recordHistory: false)
                await first.open(first.location.subdirectory(numbered("folder", number, "")))
                try await wait(0.6)
                await first.goToParent()
                try await wait(1)
                let place = try XCTUnwrap(first.listed.firstIndex { $0.name == numbered("folder", number, "") })
                let lines = try XCTUnwrap(list("A")).indexPathsForVisibleItems.map(\.item).sorted()
                XCTAssertTrue(lines.contains(place / columns), "folder \(number), column \(place % columns + 1): lines \(lines) are in view")
            }
        }
    }

    // MARK: Reduce Motion

    func testLightAnimationsDoNotBounceAndDisabledSkipsCameraAndViewMovement() {
        XCTAssertEqual(Motion.light.bouncy(false), Animation.easeInOut(duration: 0.2))
        XCTAssertEqual(Motion.light.quick(false), Motion.light.spring(false))
        XCTAssertEqual(Motion.light.duration(0.55, reduceMotion: false), 0.2)
        for reduce in [true, false] {
            XCTAssertNil(Motion.disabled.spring(reduce))
            XCTAssertNil(Motion.disabled.bouncy(reduce))
            XCTAssertNil(Motion.disabled.quick(reduce))
            XCTAssertEqual(Motion.disabled.duration(0.55, reduceMotion: reduce), 0)
        }
        for style in Motion.allCases {
            XCTAssertEqual(style.duration(0.55, reduceMotion: true), 0)
        }
    }

    func testWithReduceMotionThePanesMoveWithoutABounce() async throws {
        XCTAssertEqual(Motion.standard.bouncy(true), Animation.easeInOut(duration: 0.2))
        XCTAssertNotEqual(Motion.standard.bouncy(false), Animation.easeInOut(duration: 0.2))
        try await onMainScreen { screen in
            SlideCheck.reduceMotion = true
            try await open(rowsA: 20, rowsB: 20, screen)
            try await show(tab1, screen)
            let old = try XCTUnwrap(frame("A"))
            screen.show(panes)
            // Pane A gets lower and never lower than it stays: no bounce.
            var lowest = CGFloat.infinity, moved: Double?, rest = 0.0, last = old
            let end = CACurrentMediaTime() + 3
            while CACurrentMediaTime() < end {
                let now = try XCTUnwrap(frame("A"))
                lowest = min(lowest, now.height)
                if now != last {
                    rest = CACurrentMediaTime()
                    if moved == nil { moved = rest }
                    last = now
                }
                try await wait(0.008)
            }
            XCTAssertGreaterThanOrEqual(lowest, last.height - 1)
            try checkPlaces(panes, "with Reduce Motion")
            let time = rest - (try XCTUnwrap(moved, "pane A gets lower"))
            note("Reduce Motion: the panes moved for \(Int(time * 1000)) ms")
            // The spring takes about a second to come to rest.
            XCTAssertLessThanOrEqual(time, 0.6)
        }
    }

    // MARK: 120 pictures a second

    func testTheAppAsksForAllPicturesASecond() {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool, true)
    }

    // MARK: The app's main screen

    /// Runs a test on the open main screen and leaves the app as it was: folders and tabs.
    private func onMainScreen(_ body: (SlideCheck.Screen) async throws -> Void) async throws {
        for _ in 0..<200 where check.screen == nil || window == nil { try await wait(0.1) }
        let screen = try XCTUnwrap(check.screen, "the app's main screen is open")
        let window = try XCTUnwrap(window)
        window.makeKeyAndVisible()
        // Build 84: it would be measured instead of the main screen, such as a message that an earlier test has left.
        let over = window.rootViewController?.presentedViewController
        XCTAssertNil(over, "over the main screen: \((over as? UIAlertController)?.message ?? "a page")")
        let defaults = UserDefaults.standard
        let mine: (String) -> Bool = { $0 == "tabMode" || $0 == "activeTab" || $0.hasPrefix("savedFolder.A") || $0.hasPrefix("savedFolder.B") }
        let saved = defaults.dictionaryRepresentation().filter { mine($0.key) }
        folder = try Files.workspace()
        try await settle()
        var failure: Error?
        do { try await body(screen) } catch { failure = error }
        SlideCheck.reduceMotion = false
        if window.bounds.width > window.bounds.height { try? await turn(wide: false) }
        try? await show(panes, screen)
        for entry in screen.panes() {
            entry.pane.setSelecting(false)
            await entry.pane.open(.appFiles, recordHistory: false)
        }
        for key in defaults.dictionaryRepresentation().keys where mine(key) && saved[key] == nil { defaults.removeObject(forKey: key) }
        for (key, value) in saved { defaults.set(value, forKey: key) }
        try? Files.fm.removeItem(at: folder)
        if let failure { throw failure }
    }

    private var window: UIWindow? { check.marker(SlideMarker.area)?.window }
    private func wait(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    private func note(_ text: String) { XCTContext.runActivity(named: "Note: " + text) { _ in } }
    private func numbered(_ start: String, _ number: Int, _ end: String) -> String { start + "-" + String(format: "%03d", number) + end }

    private func show(_ state: State, _ screen: SlideCheck.Screen) async throws {
        screen.show(state)
        try await settle()
    }

    /// Waits until both panes rest. iOS calls the spring over after 0.92 s, so it takes a full second at least.
    private func settle() async throws {
        let start = CACurrentMediaTime()
        var last = [frame("A"), frame("B")], changed = start
        while CACurrentMediaTime() - start < 6 {
            try await wait(0.02)
            let now = [frame("A"), frame("B")], time = CACurrentMediaTime()
            if now != last { last = now; changed = time }
            if time - start > 1, time - changed > 0.15 { return }
        }
    }

    /// Two folders, A and B, with small files, open in the two panes.
    private func open(rowsA: Int, rowsB: Int, _ screen: SlideCheck.Screen) async throws {
        for (label, rows, pane) in [("A", rowsA, screen.panes()[0].pane), ("B", rowsB, screen.panes()[1].pane)] {
            let place = folder.appendingPathComponent(label)
            try Files.fm.createDirectory(at: place, withIntermediateDirectories: true)
            for number in 0..<rows {
                try Data("x".utf8).write(to: place.appendingPathComponent(numbered(label.lowercased() + "-row", number, ".txt")))
            }
            await pane.open(.local(place), recordHistory: false)
            XCTAssertEqual(pane.listed.count, rows)
        }
        try await wait(0.5)
    }

    private func turn(wide: Bool) async throws {
        let window = try XCTUnwrap(window)
        func turned() -> Bool { check.marker(SlideMarker.area)?.marker.map { ($0.area.width > $0.area.height) == wide } ?? false }
        if !turned() {
            window.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: wide ? .landscapeRight : .portrait)) { _ in }
            for _ in 0..<50 where !turned() { try await wait(0.1) }
            if !turned() {
                // This simulator doesn't turn: the window takes the other shape instead.
                note("The simulator didn't turn, so the window was given the shape of \(wide ? "landscape" : "portrait")")
                let size = window.bounds.size
                window.frame = CGRect(x: 0, y: 0, width: size.height, height: size.width)
                for _ in 0..<20 where !turned() { try await wait(0.1) }
            }
            try await wait(0.8)
        }
        XCTAssertTrue(turned(), wide ? "landscape" : "portrait")
    }

    /// Where a view is on the screen in this frame, with what Core Animation adds.
    private func shown(_ view: UIView?) -> CGRect? {
        guard let view, let window = view.window else { return nil }
        var place = (view.layer.presentation() ?? view.layer).frame
        var up = view.layer.superlayer
        while let layer = up, layer !== window.layer {
            let now = layer.presentation() ?? layer
            place.origin.x += now.frame.minX - now.bounds.minX
            place.origin.y += now.frame.minY - now.bounds.minY
            up = layer.superlayer
        }
        return place
    }

    /// The place of a pane in the area of both panes.
    private func frame(_ label: String) -> CGRect? {
        guard let area = shown(check.marker(SlideMarker.area)), let pane = shown(check.marker(label)) else { return nil }
        return pane.offsetBy(dx: -area.minX, dy: -area.minY)
    }

    /// Both panes are where `paneFrame` puts them, on the screen as well as in the layout.
    private func checkPlaces(_ state: State, _ note: String) throws {
        for (index, label) in ["A", "B"].enumerated() {
            let pane = try XCTUnwrap(check.marker(label)?.marker)
            let place = ExplorerView.paneFrame(index: index, active: state.active, tabMode: state.tabs, size: pane.area, gap: ExplorerView.paneGap)
            XCTAssertEqual(pane.place, place, "pane \(label), \(note)")
            let now = frame(label)
            if state.tabs && index != state.active {
                if let now { XCTAssertTrue(now.maxX <= 1 || now.minX >= pane.area.width - 1, "pane \(label) is beside the screen, \(note): \(now)") }
                continue
            }
            let shown = try XCTUnwrap(now, "pane \(label) is on the screen, \(note)")
            XCTAssertEqual(shown.minX, place.minX, accuracy: 1, "left of pane \(label), \(note)")
            XCTAssertEqual(shown.minY, place.minY, accuracy: 1, "top of pane \(label), \(note)")
            XCTAssertEqual(shown.width, place.width, accuracy: 1, "width of pane \(label), \(note)")
            XCTAssertEqual(shown.height, place.height, accuracy: 1, "height of pane \(label), \(note)")
        }
    }

    // MARK: Lists

    /// The list of a pane. SwiftUI gives no way to it, so it is the one that starts at the pane's left edge, below its top.
    private func list(_ label: String) -> UICollectionView? {
        guard let marker = check.marker(label), let window = marker.window else { return nil }
        var found: [(list: UICollectionView, y: CGFloat)] = [], open: [UIView] = [window]
        while let view = open.popLast() {
            guard let list = view as? UICollectionView else { open += view.subviews; continue }
            let place = list.convert(list.bounds.origin, to: marker)
            if abs(place.x) < 2, place.y > -2, place.y < marker.bounds.height { found.append((list, place.y)) }
        }
        return found.min { $0.y < $1.y }?.list
    }

    private func scroll(_ label: String, to y: CGFloat) throws {
        let list = try XCTUnwrap(list(label), "pane \(label) has a list")
        list.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        list.layoutIfNeeded()
    }

    private func scrolled(_ label: String) -> Scroll? {
        guard let list = list(label) else { return nil }
        let top = list.contentOffset.y + list.adjustedContentInset.top
        guard top > 1 else { return nil }
        for path in list.indexPathsForVisibleItems.sorted() {
            guard let row = list.layoutAttributesForItem(at: path)?.frame, row.maxY > top + 0.5 else { continue }
            return Scroll(row: path.item, hidden: list.contentOffset.y - row.minY)
        }
        return nil
    }

    /// Nothing of another pane lies over the middle of a pane's list. SlideRowTests taps both panes for real.
    private func checkTaps(_ state: State, _ note: String) throws {
        let window = try XCTUnwrap(window)
        for label in state.tabs ? [state.active == 0 ? "A" : "B"] : ["A", "B"] {
            let list = try XCTUnwrap(list(label), note)
            let frame = list.convert(list.bounds, to: window)
            let hit = window.hitTest(CGPoint(x: frame.midX, y: frame.midY), with: nil)
            XCTAssertNotNil(hit, "pane \(label), \(note)")
            var up = hit
            while let view = up, !(view is UICollectionView) { up = view.superview }
            if let other = up { XCTAssertTrue(other === list, "a touch on pane \(label) reaches another list, \(note)") }
        }
    }

    // MARK: Pixels

    /// How far the background of a row is from the one below it, 0 to 255. Nil while one of them isn't in view.
    private func difference(_ label: String, row: Int) throws -> Double? {
        guard let list = list(label), let window else { return nil }
        var colors: [[Double]] = []
        for item in [row, row + 1] {
            let path = IndexPath(item: item, section: 0)
            guard list.indexPathsForVisibleItems.contains(path), let frame = list.layoutAttributesForItem(at: path)?.frame else { return nil }
            let place = list.convert(frame, to: window)
            // Between the name and the arrow, where nothing is drawn.
            colors.append(try color(CGRect(x: place.minX + place.width * 0.65, y: place.midY - 6, width: place.width * 0.2, height: 12).integral, in: window))
        }
        return zip(colors[0], colors[1]).map { abs($0 - $1) }.max()
    }

    private func color(_ rect: CGRect, in window: UIWindow) throws -> [Double] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(bounds: rect, format: format).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        let image = try XCTUnwrap(picture.cgImage)
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = Double(image.width * image.height)
        return (0..<3).map { channel in
            stride(from: channel, to: bytes.count, by: 4).reduce(0.0) { $0 + Double(bytes[$1]) } / pixels
        }
    }
}
#endif
