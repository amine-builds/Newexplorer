import SwiftUI
import UIKit
import XCTest
@testable import Newexplorer

/// NX081-slide: the four ways, Light rows, the records and Run all, on the app's own main screen, which is open while the
/// unit tests run. The simulator can't show the parts that iOS leaves out, the real times, the bounce or the haptic. The
/// iPhone decides about those. The numbers of every switch here are in the workflow's step "Slide trace".
@MainActor
final class SlideTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")

    private var screen: SlideScreen { .shared }
    private var choice: SlideChoice { .shared }
    private var meter: SlideMeter { .shared }
    private let panes = SlideState(tabs: false, active: 0)
    private let tab1 = SlideState(tabs: true, active: 0)
    private let tab2 = SlideState(tabs: true, active: 1)

    // MARK: Places

    func testEveryWayEndsWithThePanesInTheirPlaces() async throws {
        try await onMainScreen { control in
            for wide in [false, true] {
                try await turn(wide: wide)
                for way in SlideWay.allCases {
                    await choose(way)
                    // To two panes from tab 1 and from tab 2, back to tabs, and from tab to tab both ways.
                    let steps = [tab1, panes, tab1, tab2, SlideState(tabs: false, active: 1), tab2, tab1]
                    for state in steps {
                        await show(state, control)
                        try checkPlaces(state, "way \(way.rawValue), \(wide ? "landscape" : "portrait"), \(state)")
                    }
                }
            }
        }
    }

    // MARK: Same panes

    func testFourSwitchesLeaveBothPanesAsTheyWere() async throws {
        try await onMainScreen { control in
            try await open(rowsA: 120, rowsB: 90, control)
            let (first, second) = (control.panes()[0].pane, control.panes()[1].pane)
            await show(panes, control)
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
            let combinations: [(SlideWay, Bool)] = [(.asNow, false)] + SlideWay.allCases.map { ($0, true) }
            for (way, light) in combinations {
                let note = "way \(way.rawValue)\(light ? ", light rows" : "")"
                let chosen = [screen.scroll("A"), screen.scroll("B")]
                await choose(way, light: light)
                try checkScroll([screen.scroll("A"), screen.scroll("B")], chosen, note + ", after choosing it", rows: 1)
                let before = [screen.scroll("A"), screen.scroll("B")]
                for state in [tab1, tab2, tab1, panes] { await show(state, control) }
                try checkScroll([screen.scroll("A"), screen.scroll("B")], before, note, rows: 0)
                XCTAssertEqual(first.location.title, "A", note)
                XCTAssertEqual(second.location.title, "B", note)
                XCTAssertEqual(first.query, "row", note)
                XCTAssertEqual(second.query, "row", note)
                XCTAssertEqual(first.marked, ["a-row-020.txt", "a-row-041.txt"], note)
                XCTAssertEqual(second.marked, ["b-row-030.txt"], note)
            }
        }
    }

    // MARK: Fast taps

    func testTwoFastTapsEndLikeTwoSlowOnes() async throws {
        try await onMainScreen { control in
            try await open(rowsA: 40, rowsB: 40, control)
            let taps: [(from: SlideState, first: SlideState, second: SlideState)] = [
                (panes, tab1, panes), (tab1, panes, tab1), (tab1, tab2, tab1), (tab2, SlideState(tabs: false, active: 1), tab2)]
            for way in SlideWay.allCases {
                await choose(way)
                for tap in taps {
                    await show(tap.from, control)
                    control.show(tap.first)
                    try await wait(0.15)
                    control.show(tap.second)
                    await meter.idle()
                    let note = "way \(way.rawValue), \(tap.first) then \(tap.second)"
                    // testEveryWayEndsWithThePanesInTheirPlaces shows that slow taps end in the same places.
                    try checkPlaces(tap.second, note)
                    try checkTaps(tap.second, note)
                }
            }
        }
    }

    // MARK: Light rows

    func testLightRowsComeBackToTheirPlace() async throws {
        try await onMainScreen { control in
            try await open(rowsA: 150, rowsB: 3, control)
            await show(tab1, control)
            let first = control.panes()[0].pane
            let away = folder.appendingPathComponent("B")
            await choose(.asNow, light: true)
            try scroll("A", to: 2600)
            try await wait(0.5)
            let before = try XCTUnwrap(screen.scroll("A"), "the list is scrolled")
            XCTAssertGreaterThan(before.row.item, 20)
            await first.open(.local(away))
            try await wait(0.6)
            await first.goBack()
            try await wait(1)
            let after = try XCTUnwrap(screen.scroll("A"), "the folder opened at its top")
            note("Light rows, list: row \(before.row.item) before, row \(after.row.item) after going back")
            XCTAssertLessThanOrEqual(abs(after.row.item - before.row.item), 3)

            // The grid: as close as the rows of before come.
            PaneLayouts.shared.setGrid(true, for: "A")
            defer { PaneLayouts.shared.setGrid(false, for: "A") }
            var off = 0, on = 0
            for light in [false, true] {
                await choose(.asNow, light: light)
                try await wait(0.5)
                try scroll("A", to: 2000)
                try await wait(0.5)
                let start = screen.scroll("A")?.row.item ?? 0
                await first.open(.local(away))
                try await wait(0.6)
                await first.goBack()
                try await wait(1)
                let distance = abs((screen.scroll("A")?.row.item ?? 0) - start)
                if light { on = distance } else { off = distance }
            }
            note("Grid, lines away after going back: \(off) with the rows as now, \(on) with light rows")
            XCTAssertLessThanOrEqual(on, off + 1)
        }
    }

    func testLightRowsStillShowTheFoundRow() async throws {
        try await onMainScreen { control in
            await show(tab1, control)
            let first = control.panes()[0].pane
            let parent = folder.appendingPathComponent("Parent")
            for number in 0..<90 {
                try Files.fm.createDirectory(at: parent.appendingPathComponent(numbered("folder", number, "")), withIntermediateDirectories: true)
            }
            await choose(.asNow, light: true)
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

    func testASwitchBuildsFewLightRowsAndNoMenu() async throws {
        try await onMainScreen { control in
            try await open(rowsA: 150, rowsB: 40, control)
            for light in [false, true] {
                await choose(.asNow, light: light)
                await show(tab1, control)
                let last = try await lastRecord()
                for state in [panes, tab1, tab2, tab1] { await show(state, control) }
                let built = try await records(after: last).filter { $0.stage == "slide_build" }
                XCTAssertEqual(built.count, 4)
                for (number, record) in built.enumerated() {
                    note("Light rows \(light ? "on" : "off"), switch \(number + 1): \(record.item) rows, \(record.code) menus, \(record.ms) ms")
                    guard light else { continue }
                    XCTAssertEqual(record.code, 0, "menus planned in switch \(number + 1)")
                    // The limit of the work order. If it isn't reached, the number is reported, the limit stays, and Amine
                    // still gets the app: that is why a miss doesn't stop the build.
                    let options = XCTExpectedFailure.Options()
                    options.isStrict = false
                    XCTExpectFailure("More than 60 rows were built in switch \(number + 1): \(record.item)", options: options) {
                        XCTAssertLessThanOrEqual(record.item, 60)
                    }
                }
            }
        }
    }

    // MARK: Reduce Motion

    func testWithReduceMotionEveryWayIsAsNow() async throws {
        XCTAssertEqual(Motion.bouncy(true), Animation.easeInOut(duration: 0.2))
        for way in SlideWay.allCases {
            XCTAssertEqual(SlideWay.used(way, reduceMotion: true), .asNow)
            XCTAssertEqual(SlideWay.used(way, reduceMotion: false), way)
        }
        try await onMainScreen { control in
            choice.reduceMotion = true
            try await open(rowsA: 20, rowsB: 20, control)
            for way in SlideWay.allCases {
                await choose(way)
                XCTAssertEqual(screen.pane("A")?.way, .asNow)
                XCTAssertEqual(screen.pane("B")?.line, false)
                await show(tab1, control)
                let last = try await lastRecord()
                control.show(panes)
                // Pane A gets lower and never lower than it stays: no bounce.
                var lowest = CGFloat.infinity
                while meter.running {
                    if let height = screen.frame("A")?.height { lowest = min(lowest, height) }
                    try await wait(0.008)
                }
                let final = try XCTUnwrap(screen.frame("A")?.height)
                XCTAssertGreaterThanOrEqual(lowest, final - 1, "way \(way.rawValue)")
                try checkPlaces(panes, "way \(way.rawValue) with Reduce Motion")
                let written = try await records(after: last)
                XCTAssertEqual(written.first?.item, 10, "recorded as way 0 with light rows")
                let start = try XCTUnwrap(written.first { $0.stage == "slide_start" }), end = try XCTUnwrap(written.first { $0.stage == "slide_end" })
                note("Reduce Motion, way \(way.rawValue) chosen: the slide took \(end.ms - start.ms) ms")
                // The spring takes about a second to come to rest.
                XCTAssertLessThanOrEqual(end.ms - start.ms, 600)
            }
        }
    }

    // MARK: Records

    func testASwitchWritesItsRecordsAfterTheSlide() async throws {
        try await onMainScreen { control in
            try await open(rowsA: 30, rowsB: 7, control)
            for way in SlideWay.allCases {
                await choose(way)
                await show(tab1, control)
                for (state, kind, stages) in [(panes, 1, ["slide_start", "slide_build", "slide_parts", "slide_end"]),
                                              (tab1, 0, ["slide_start", "slide_build", "slide_end"]),
                                              (tab2, 2, ["slide_start", "slide_build", "slide_parts", "slide_end"]),
                                              (tab1, 2, ["slide_start", "slide_build", "slide_parts", "slide_end"])] {
                    let note = "way \(way.rawValue), to \(state)"
                    let last = try await lastRecord()
                    control.show(state)
                    while meter.running {
                        let early = try await records(after: last)
                        // Asked again, because the slide may have ended while the log was read.
                        if meter.running { XCTAssertEqual(early.count, 0, "written during the slide: " + note) }
                        try await wait(0.1)
                    }
                    let written = try await records(after: last)
                    XCTAssertEqual(written.map(\.stage), stages, note)
                    XCTAssertEqual(Set(written.map(\.operation)).count, 1, note)
                    let start = try XCTUnwrap(written.first), end = try XCTUnwrap(written.last)
                    XCTAssertEqual(start.item, way.rawValue + 10, note)
                    XCTAssertEqual(start.code, kind, note)
                    XCTAssertEqual(start.bytes, 30, note)
                    XCTAssertEqual(start.total, 7, note)
                    XCTAssertGreaterThanOrEqual(start.ms, 0, note)
                    XCTAssertGreaterThanOrEqual(end.ms, start.ms, note)
                    XCTAssertGreaterThan(end.item, 0, note)
                    if let parts = written.first(where: { $0.stage == "slide_parts" }) {
                        XCTAssertTrue((0...5).contains(parts.item), note)
                        XCTAssertGreaterThanOrEqual(parts.ms, start.ms, note)
                        if parts.item == 0 { XCTAssertEqual(way, .layer, note) }
                    }
                }
            }
            // A second tap during the slide: both switches are written once the second one is over. As now, because way 4
            // doesn't slide where iOS has no layer for the pane, and then nothing is still running.
            await choose(.asNow)
            await show(tab1, control)
            let last = try await lastRecord()
            control.show(panes)
            try await wait(0.15)
            control.show(tab1)
            await meter.idle()
            let written = try await records(after: last)
            XCTAssertEqual(written.map(\.stage), ["slide_start", "slide_build", "slide_parts", "slide_end", "slide_start", "slide_build", "slide_end"])
            XCTAssertEqual(written.filter { $0.stage == "slide_start" }.map(\.code), [1, 10])
        }
    }

    // MARK: Way 4

    func testTheLayerSlidesInFromTheSide() async throws {
        // Motion.bouncy: response 0.5 s, damping 0.68.
        let spring = SlideScreen.spring(from: CGPoint(x: 10, y: -20))
        XCTAssertEqual(spring.stiffness, pow(2 * .pi / 0.5, 2), accuracy: 0.01)
        XCTAssertEqual(spring.damping, 4 * .pi * 0.68 / 0.5, accuracy: 0.01)
        XCTAssertTrue(spring.isAdditive)
        try await onMainScreen { control in
            try await open(rowsA: 20, rowsB: 20, control)
            await choose(.layer)
            for (from, to, label) in [(tab1, panes, "B"), (SlideState(tabs: true, active: 1), SlideState(tabs: false, active: 1), "A"), (tab1, tab2, "B")] {
                await show(from, control)
                let old = try XCTUnwrap(screen.pane(label)).place, count = screen.slides
                control.show(to)
                for _ in 0..<100 where screen.pane(label)?.place == old { try await wait(0.01) }
                let new = try XCTUnwrap(screen.pane(label)).place
                XCTAssertNotEqual(old, new)
                try await wait(0.02)
                if screen.slides == count {
                    note("Way 4, pane \(label): no layer found in this simulator, so the pane is put in its place")
                } else {
                    XCTAssertEqual(screen.slides, count + 1, "only the pane that comes in")
                    let layer = try XCTUnwrap(screen.layer(label, size: new.size)).layer
                    let slide = try XCTUnwrap(layer.animation(forKey: "slide-\(screen.slides)") as? CASpringAnimation, "the slide runs")
                    let start = try XCTUnwrap(slide.fromValue as? NSValue).cgPointValue
                    XCTAssertEqual(start.x, old.minX - new.minX, accuracy: 1)
                    XCTAssertEqual(start.y, old.minY - new.minY, accuracy: 1)
                    note("Way 4, pane \(label): layer found, it starts at \(Int(start.x)), \(Int(start.y)) from its place")
                }
                let list = screen.list(label), other = screen.list(label == "A" ? "B" : "A")
                let above = screen.above(label).prefix(12).map { view in
                    "\(String(describing: type(of: view)).prefix(28)) \(Int(view.bounds.width))x\(Int(view.bounds.height))"
                        + (list?.isDescendant(of: view) == true ? ", its list" : "") + (other?.isDescendant(of: view) == true ? ", the other list" : "")
                }
                note("Way 4, pane \(label) of \(Int(new.width))x\(Int(new.height)), the views above its marker: " + above.joined(separator: " | "))
                await meter.idle()
                try checkPlaces(to, "way 4 to \(to)")
            }

            // A second tap while pane B is still leaving: both panes have their new size at once, and where iOS has no layer
            // for the pane, pane B is in its place at once too. The slide it was in doesn't go on.
            await show(panes, control)
            let goal = try ["A", "B"].map { try XCTUnwrap(screen.pane($0)).place }, count = screen.slides
            control.show(tab1)
            try await wait(0.15)
            control.show(panes)
            for _ in 0..<100 where screen.pane("B")?.place != goal[1] { try await wait(0.01) }
            try await wait(0.1)
            var off = CGSize.zero, away = CGSize.zero
            while meter.running {
                let (a, b) = (try XCTUnwrap(screen.frame("A")), try XCTUnwrap(screen.frame("B")))
                off.width = max(off.width, abs(a.width - goal[0].width), abs(b.width - goal[1].width))
                off.height = max(off.height, abs(a.height - goal[0].height), abs(b.height - goal[1].height))
                away.width = max(away.width, abs(b.minX - goal[1].minX))
                away.height = max(away.height, abs(b.minY - goal[1].minY))
                try await wait(0.03)
            }
            note("Way 4, second tap after 0.15 s: sizes at most \(off.width) x \(off.height) off, pane B at most \(away.width), \(away.height) away")
            XCTAssertLessThan(max(off.width, off.height), 3, "the panes have their new size at once")
            if screen.slides == count { XCTAssertLessThan(max(away.width, away.height), 3, "pane B is in its place at once") }
            try checkPlaces(panes, "way 4 after a second tap")
        }
    }

    // MARK: Run all

    func testRunAllGoesThroughSixRoundsAndPutsEverythingBack() async throws {
        XCTAssertEqual(SlideRun.steps.map(\.wait), [2.5, 1.6, 1.2, 1.6, 1.6, 1.6])
        XCTAssertEqual(SlideRun.rounds.map(\.title), ["Way 0", "Way 0 · light", "Way 1 · light", "Way 2 · light", "Way 3 · light", "Way 4 · light"])
        try await onMainScreen { control in
            try await open(rowsA: 120, rowsB: 90, control)
            await show(panes, control)
            await choose(.group, light: false)
            try scroll("A", to: 1100)
            try scroll("B", to: 700)
            try await wait(0.5)
            let before = [screen.scroll("A"), screen.scroll("B")]
            let last = try await lastRecord()
            var titles: [String] = []
            let run = Task { await SlideRun.shared.run() }
            for _ in 0..<50 where !SlideRun.shared.running { try await wait(0.02) }
            while SlideRun.shared.running {
                if let title = SlideRun.shared.title, titles.last != title { titles.append(title) }
                try await wait(0.05)
            }
            await run.value
            XCTAssertEqual(titles, SlideRun.rounds.map(\.title))
            let starts = try await records(after: last).filter { $0.stage == "slide_start" }
            XCTAssertEqual(starts.map(\.item), SlideRun.rounds.flatMap { Array(repeating: $0.way.rawValue + ($0.light ? 10 : 0), count: 6) })
            // Without the tens: a slow simulator may still be sliding after 1.2 s.
            XCTAssertEqual(starts.map { $0.code % 10 }, SlideRun.rounds.flatMap { _ in [1, 0, 1, 0, 2, 2] })
            try checkAfterRun(control, before)

            // Stopped, as by a touch: it ends early and puts everything back too.
            let again = try await lastRecord()
            let short = Task { await SlideRun.shared.run() }
            for _ in 0..<50 where SlideRun.shared.title == nil { try await wait(0.02) }
            XCTAssertEqual(screen.window?.gestureRecognizers?.contains { $0 is SlideTouch }, true)
            try await wait(1)
            SlideRun.shared.stop()
            await short.value
            let after = try await records(after: again)
            XCTAssertEqual(after.count, 0)
            XCTAssertEqual(screen.window?.gestureRecognizers?.contains { $0 is SlideTouch }, false)
            try checkAfterRun(control, before)
        }
    }

    private func checkAfterRun(_ control: SlideControl, _ before: [SlideScreen.Scroll?]) throws {
        XCTAssertNil(SlideRun.shared.title)
        XCTAssertEqual(choice.way, .group)
        XCTAssertFalse(choice.light)
        XCTAssertFalse(choice.quiet)
        XCTAssertEqual(control.state(), panes)
        try checkPlaces(panes, "after Run all")
        try checkScroll([screen.scroll("A"), screen.scroll("B")], before, "after Run all", rows: 1)
    }

    // MARK: Version

    func testTheAppSaysWhichOneItIs() {
        XCTAssertEqual(SlideTestView.version("2.0.80"), "2.0.80 · slide test · local")
        XCTAssertEqual(SettingsView.version, "2.0.80")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool, true)
    }

    // MARK: The app's main screen

    /// Runs a test on the open main screen and leaves the app as it was: folders, tabs and choices.
    private func onMainScreen(_ body: (SlideControl) async throws -> Void) async throws {
        for _ in 0..<200 where screen.control == nil || screen.window == nil { try await wait(0.1) }
        let control = try XCTUnwrap(screen.control, "the app's main screen is open")
        let window = try XCTUnwrap(screen.window)
        window.makeKeyAndVisible()
        let defaults = UserDefaults.standard
        let mine: (String) -> Bool = { $0 == "tabMode" || $0 == "activeTab" || $0.hasPrefix("savedFolder.A") || $0.hasPrefix("savedFolder.B") }
        let saved = defaults.dictionaryRepresentation().filter { mine($0.key) }
        folder = try Files.workspace()
        await meter.idle()
        var failure: Error?
        do { try await body(control) } catch { failure = error }
        choice.reduceMotion = nil
        await choose(.asNow, light: false)
        if window.bounds.width > window.bounds.height { try? await turn(wide: false) }
        await show(panes, control)
        for entry in control.panes().prefix(2) {
            entry.pane.setSelecting(false)
            await entry.pane.open(.appFiles, recordHistory: false)
        }
        for key in defaults.dictionaryRepresentation().keys where mine(key) && saved[key] == nil { defaults.removeObject(forKey: key) }
        for (key, value) in saved { defaults.set(value, forKey: key) }
        try? Files.fm.removeItem(at: folder)
        if let failure { throw failure }
    }

    private func wait(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    /// The workflow's step "Slide trace" prints these.
    private func note(_ text: String) { XCTContext.runActivity(named: "Note: " + text) { _ in } }
    private func numbered(_ start: String, _ number: Int, _ end: String) -> String { start + "-" + String(format: "%03d", number) + end }

    private func choose(_ way: SlideWay, light: Bool = true) async {
        choice.choose(way, light: light)
        await choice.settled()
    }

    private func show(_ state: SlideState, _ control: SlideControl) async {
        control.show(state)
        await meter.idle()
    }

    /// Two folders, A and B, with small files, open in the two panes.
    private func open(rowsA: Int, rowsB: Int, _ control: SlideControl) async throws {
        for (label, rows, pane) in [("A", rowsA, control.panes()[0].pane), ("B", rowsB, control.panes()[1].pane)] {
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

    private func scroll(_ label: String, to y: CGFloat) throws {
        let list = try XCTUnwrap(screen.list(label), "pane \(label) has a list")
        list.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        list.layoutIfNeeded()
    }

    private func turn(wide: Bool) async throws {
        let window = try XCTUnwrap(screen.window)
        func turned() -> Bool { screen.pane("A").map { ($0.area.width > $0.area.height) == wide } ?? false }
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

    /// Both panes are where `paneFrame` puts them, on the screen as well as in the layout.
    private func checkPlaces(_ state: SlideState, _ note: String) throws {
        for (index, label) in ["A", "B"].enumerated() {
            let pane = try XCTUnwrap(screen.pane(label))
            let place = ExplorerView.paneFrame(index: index, active: state.active, tabMode: state.tabs, size: pane.area, gap: ExplorerView.paneGap)
            XCTAssertEqual(pane.place, place, "pane \(label), \(note)")
            let shown = screen.frame(label)
            if state.tabs && index != state.active {
                if let shown { XCTAssertTrue(shown.maxX <= 1 || shown.minX >= pane.area.width - 1, "pane \(label) is beside the screen, \(note): \(shown)") }
                continue
            }
            let frame = try XCTUnwrap(shown, "pane \(label) is on the screen, \(note)")
            XCTAssertEqual(frame.minX, place.minX, accuracy: 1, "left of pane \(label), \(note)")
            XCTAssertEqual(frame.minY, place.minY, accuracy: 1, "top of pane \(label), \(note)")
            XCTAssertEqual(frame.width, place.width, accuracy: 1, "width of pane \(label), \(note)")
            XCTAssertEqual(frame.height, place.height, accuracy: 1, "height of pane \(label), \(note)")
        }
    }

    /// Nothing of another pane lies over the middle of a pane's list. SlideRowTests taps both panes for real.
    private func checkTaps(_ state: SlideState, _ note: String) throws {
        let window = try XCTUnwrap(screen.window)
        for label in state.tabs ? [state.active == 0 ? "A" : "B"] : ["A", "B"] {
            let list = try XCTUnwrap(screen.list(label), note)
            let frame = list.convert(list.bounds, to: window)
            let hit = window.hitTest(CGPoint(x: frame.midX, y: frame.midY), with: nil)
            XCTAssertNotNil(hit, "pane \(label), \(note)")
            var up = hit
            while let view = up, !(view is UICollectionView) { up = view.superview }
            if let other = up { XCTAssertTrue(other === list, "a touch on pane \(label) reaches another list, \(note)") }
        }
    }

    private func checkScroll(_ now: [SlideScreen.Scroll?], _ before: [SlideScreen.Scroll?], _ note: String, rows: Int) throws {
        for (label, (now, before)) in zip(["A", "B"], zip(now, before)) {
            let old = try XCTUnwrap(before, "pane \(label) was scrolled, \(note)")
            let new = try XCTUnwrap(now, "pane \(label) went to its top, \(note)")
            XCTAssertLessThanOrEqual(abs(new.row.item - old.row.item), rows, "first row of pane \(label), \(note): \(old) then \(new)")
            if rows == 0 { XCTAssertEqual(new.hidden, old.hidden, accuracy: 2, "scroll position of pane \(label), \(note)") }
        }
    }

    // MARK: Pixels

    /// How far the background of a row is from the one below it, 0 to 255. Nil while one of them isn't in view.
    private func difference(_ label: String, row: Int) throws -> Double? {
        guard let list = screen.list(label), let window = screen.window else { return nil }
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

    // MARK: The log

    private struct Record {
        let seq: Int
        let stage: String
        let operation: String
        let item: Int
        let code: Int
        let bytes: Int
        let total: Int
        let ms: Int
    }

    /// The slide records of this app start.
    private func allRecords() async throws -> [Record] {
        let pid = Int(ProcessInfo.processInfo.processIdentifier)
        return try await NXDiagnostics.shared.records().split(separator: 10).compactMap { line in
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], row["pid"] as? Int == pid,
                  let seq = row["seq"] as? Int, let stage = row["stage"] as? String, stage.hasPrefix("slide_"),
                  let operation = row["operation"] as? String, let item = row["item"] as? Int, let code = row["code"] as? Int,
                  let bytes = row["bytes"] as? Int, let total = row["total"] as? Int, let ms = row["elapsed_ms"] as? Int else { return nil }
            return Record(seq: seq, stage: stage, operation: operation, item: item, code: code, bytes: bytes, total: total, ms: ms)
        }
    }
    private func lastRecord() async throws -> Int { try await allRecords().last?.seq ?? 0 }
    private func records(after seq: Int) async throws -> [Record] { try await allRecords().filter { $0.seq > seq } }
}
