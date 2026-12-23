import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

// NX081-slide: a test app that is never merged or released. It shows on the iPhone which way of sliding from tabs to
// two panes works. The test is in this file. Browser.swift and SettingsSheet.swift only call it, at the places that name
// something with "Slide" or "slide".

// MARK: What can be chosen

/// The ways of the same slide.
enum SlideWay: Int, CaseIterable, Identifiable {
    case asNow, nudge, group, noClip, layer

    var id: Int { rawValue }
    var name: String {
        switch self {
        case .asNow: return "As now"
        case .nudge: return "Nudge"
        case .group: return "Group"
        case .noClip: return "No clip"
        case .layer: return "Layer"
        }
    }

    /// The way the panes really take: with Reduce Motion on, every way is way 0.
    static func used(_ chosen: SlideWay, reduceMotion: Bool) -> SlideWay { reduceMotion ? .asNow : chosen }
}

/// Tabs or two panes, and which tab is open.
struct SlideState: Equatable {
    var tabs: Bool
    var active: Int
}

/// Way and rows, as chosen on the page "Slide test". Not saved: each start of the app begins as now.
@MainActor
final class SlideChoice: ObservableObject {
    static let shared = SlideChoice()

    @Published private(set) var way = SlideWay.asNow
    @Published private(set) var light = false
    /// Run all puts the screen in its place without a slide, before the first round and after the last one.
    @Published private(set) var quiet = false
    /// Stands in for the iPhone's Reduce Motion setting in the tests. The app leaves it nil.
    @Published var reduceMotion: Bool?

    /// Scroll positions that a change of the lists still has to put back.
    private var owed: SlideScreen.Kept?
    private var keeping: Task<Void, Never>?

    /// Ways 2, 3 and 4 and Light rows make the lists anew, so the scroll positions are put back by hand.
    func choose(_ way: SlideWay, light: Bool) {
        guard way != self.way || light != self.light else { return }
        let kept = owed ?? SlideScreen.shared.keep()
        self.way = way
        self.light = light
        putBack(kept)
    }

    /// Choice and screen in one step and without a slide.
    func place(_ way: SlideWay, light: Bool, state: SlideState, control: SlideControl, kept: SlideScreen.Kept) async {
        quiet = true
        self.way = way
        self.light = light
        control.place(state)
        try? await Task.sleep(nanoseconds: 100_000_000)
        quiet = false
        putBack(kept)
        await settled()
    }

    /// Waits until the lists are where they were before the last change.
    func settled() async { await keeping?.value }

    private func putBack(_ kept: SlideScreen.Kept) {
        owed = kept
        keeping?.cancel()
        keeping = Task {
            await SlideScreen.shared.putBack(kept)
            if !Task.isCancelled { owed = nil }
        }
    }
}

// MARK: The four ways

/// What the test has to know about a pane and its place.
struct SlidePane: Equatable {
    let label: String
    let place: CGRect
    let area: CGSize
    let way: SlideWay
    let quiet: Bool
    let light: Bool
    /// Way 4: the line where pane B starts is part of its layer, so that it comes in with the pane.
    let line: Bool
    /// The newest switch goes to tabs: way 4 is way 0 then.
    let toTabs: Bool
    /// An older slide was still running at the newest switch.
    let again: Bool

    /// The other places are beside the pane area.
    var onScreen: Bool { place.minX >= 0 && place.minX < area.width }
    /// Way 4: a pane that comes in or stays has its new place and size at once.
    var atOnce: Bool { way == .layer && onScreen && !toTabs }
    var wide: Bool { area.width > area.height }
}

/// Gives a pane its size, as `.frame` alone did. Way 4 has its own.
struct SlideSize: ViewModifier {
    let pane: SlidePane
    let state: SlideState

    @ViewBuilder func body(content: Content) -> some View {
        if pane.way == .layer {
            content
                .modifier(SlideExactSize(width: pane.place.width, height: pane.place.height, pane: pane, state: state))
                .modifier(SlideAtOnce(pane: pane, state: state))
        } else {
            content.frame(width: pane.place.width, height: pane.place.height)
        }
    }
}

/// Moves a pane, as `PaneSlide` alone did. Way 2 makes one piece of the pane first. Way 4 has its own.
struct SlideMove: ViewModifier {
    let pane: SlidePane
    let state: SlideState

    @ViewBuilder func body(content: Content) -> some View {
        switch pane.way {
        case .group:
            content.geometryGroup().modifier(PaneSlide(x: pane.place.minX, y: pane.place.minY))
        case .layer:
            content
                .modifier(SlideExactPlace(x: pane.place.minX, y: pane.place.minY, pane: pane, state: state))
                .modifier(SlideAtOnce(pane: pane, state: state))
        default:
            content.modifier(PaneSlide(x: pane.place.minX, y: pane.place.minY))
        }
    }
}

/// Way 4: a pane that comes in or stays takes its new place without animation. SwiftUI would let an older slide of the
/// pane run on in that case and add it to the new place, so a very short spring takes that one over.
struct SlideAtOnce: ViewModifier {
    let pane: SlidePane
    let state: SlideState

    func body(content: Content) -> some View {
        content.transaction(value: state) { change in
            if pane.atOnce { change.animation = pane.again ? .spring(response: 0.05, dampingFraction: 1) : nil }
        }
    }
}

/// Way 4: the size follows the animation while the pane leaves. When it comes in or stays, only the new size counts.
struct SlideExactSize: ViewModifier, Animatable {
    var width: CGFloat
    var height: CGFloat
    let pane: SlidePane
    let state: SlideState

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(width, height) }
        set { width = newValue.first; height = newValue.second }
    }

    func body(content: Content) -> some View {
        content
            .frame(width: pane.atOnce ? pane.place.width : width, height: pane.atOnce ? pane.place.height : height)
            .transaction(value: state) { change in
                if pane.atOnce { change.animation = nil }
            }
    }
}

/// Way 4: the same for the place.
struct SlideExactPlace: ViewModifier, Animatable {
    var x: CGFloat
    var y: CGFloat
    let pane: SlidePane
    let state: SlideState

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(x, y) }
        set { x = newValue.first; y = newValue.second }
    }

    func body(content: Content) -> some View {
        // `.offset` is animatable itself, so it gets no animation here. The pane inside has its own rule in SlideSize.
        content
            .offset(x: pane.atOnce ? pane.place.minX : x, y: pane.atOnce ? pane.place.minY : y)
            .transaction(value: state) { change in
                if pane.atOnce { change.animation = nil }
            }
    }
}

/// The pane area: clipped, except in way 3, and with the nudge of way 1 over it.
struct SlideArea: ViewModifier {
    let way: SlideWay

    func body(content: Content) -> some View {
        clipped(content)
            .background(alignment: .topLeading) { SlideMarker(role: .area).frame(width: 1, height: 1) }
            .overlay(alignment: .topLeading) {
                if way == .nudge { SlideNudge() }
            }
    }

    @ViewBuilder private func clipped(_ content: Content) -> some View {
        if way == .noClip { content } else { content.clipped() }
    }
}

/// Way 1: something tiny and invisible that changes its own state in every frame while a slide runs.
struct SlideNudge: View {
    @State private var beat = false
    @StateObject private var clock = SlideClock()

    var body: some View {
        Color.black.opacity(beat ? 0.002 : 0.001)
            .frame(width: 2, height: 2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear { clock.attach { beat.toggle() } }
            .onDisappear { clock.detach() }
    }
}

/// The nudge's own display link. It runs only while a slide runs.
@MainActor
final class SlideClock: NSObject, ObservableObject {
    private var link: CADisplayLink?
    private var each: (() -> Void)?

    func attach(_ each: @escaping () -> Void) {
        self.each = each
        SlideMeter.shared.clock = self
    }

    func detach() {
        stop()
        each = nil
        if SlideMeter.shared.clock === self { SlideMeter.shared.clock = nil }
    }

    func start() {
        guard link == nil, each != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = SlideScreen.rate
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick() { each?() }
}

/// Inside a pane, before it is clipped: two small views that say where the pane is, and in way 4 the line of pane B.
struct SlideInside: ViewModifier {
    let pane: SlidePane

    func body(content: Content) -> some View {
        content
            .background(alignment: .topLeading) { SlideMarker(role: .top(pane)).frame(width: 1, height: 1) }
            .background(alignment: .bottomTrailing) { SlideMarker(role: .bottom(pane.label)).frame(width: 1, height: 1) }
            .overlay(alignment: pane.wide ? .leading : .top) {
                if pane.line {
                    Rectangle().fill(Seaglass.hairline)
                        .frame(width: pane.wide ? 0.5 : nil, height: pane.wide ? nil : 0.5)
                        .allowsHitTesting(false)
                }
            }
    }
}

struct SlideMarker: UIViewRepresentable {
    enum Role: Equatable {
        case area
        case top(SlidePane)
        case bottom(String)

        var name: String {
            switch self {
            case .area: return "area"
            case let .top(pane): return "top " + pane.label
            case let .bottom(label): return "bottom " + label
            }
        }
    }

    let role: Role

    func makeUIView(context: Context) -> SlideMarkerView {
        let view = SlideMarkerView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        SlideScreen.shared.add(view)
        return view
    }

    func updateUIView(_ view: SlideMarkerView, context: Context) { SlideScreen.shared.update(view, role) }
}

final class SlideMarkerView: UIView {
    var role: SlideMarker.Role?
    var pane: SlidePane? {
        if case let .top(pane)? = role { return pane }
        return nil
    }
    /// Runs once in the next layout pass. SwiftUI has placed its views by then, and nothing has been shown yet.
    var afterLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        let run = afterLayout
        afterLayout = nil
        run?()
    }
}

/// Puts its content together when iOS asks for it: a menu or a preview when it opens, not when its row is built.
struct SlideLazy<Content: View>: View {
    private let content: () -> Content

    init(@ViewBuilder _ content: @escaping () -> Content) { self.content = content }

    var body: some View { content() }
}

// MARK: What is on the screen

/// The main screen, as the test uses it.
struct SlideControl {
    /// Every pane with its label, A and B first.
    let panes: @MainActor () -> [(label: String, pane: Pane)]
    let state: @MainActor () -> SlideState
    /// Switches as the button and the tabs do.
    let show: @MainActor (SlideState) -> Void
    /// Changes the state only. `SlideChoice.quiet` keeps it from sliding.
    let place: @MainActor (SlideState) -> Void
}

/// Finds the panes, their lists and, for way 4, their layers. It reads UIKit's public properties. It changes two things:
/// it adds way 4's animation, and it puts a list back to its scroll position after the choice has changed.
@MainActor
final class SlideScreen {
    static let shared = SlideScreen()
    nonisolated static let rate = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    private struct Held<V: UIView> { weak var view: V? }

    /// Where a pane and its list are on the screen.
    struct Spot {
        var pane: CGRect?
        var list: CGRect?

        func differs(from other: Spot?, by step: CGFloat) -> Bool {
            Self.differs(pane, other?.pane, step) || Self.differs(list, other?.list, step)
        }

        private static func differs(_ a: CGRect?, _ b: CGRect?, _ step: CGFloat) -> Bool {
            guard let a, let b else { return (a == nil) != (b == nil) }
            return abs(a.minX - b.minX) > step || abs(a.minY - b.minY) > step
                || abs(a.width - b.width) > step || abs(a.height - b.height) > step
        }
    }

    /// The first row in view of a list, and how much of it is scrolled away.
    struct Scroll: Equatable {
        let row: IndexPath
        let hidden: CGFloat
    }

    struct Kept {
        var scrolls: [String: Scroll] = [:]
        var rows: [String: Set<String>] = [:]
    }

    var control: SlideControl?
    private var markers: [Held<SlideMarkerView>] = []
    private var lists: [String: Held<UICollectionView>] = [:]
    private var layers: [String: Held<UIView>] = [:]
    /// Way 4's animations so far. The name of the newest one is "slide-" with this number.
    private(set) var slides = 0

    // MARK: Markers

    func add(_ view: SlideMarkerView) {
        markers.removeAll { $0.view == nil }
        markers.append(Held(view: view))
    }

    /// The markers on the screen, the newest last. A way that makes the views anew has old and new ones for a moment.
    private var present: [SlideMarkerView] { markers.compactMap { $0.view }.filter { $0.window != nil } }
    private func marker(_ name: String) -> SlideMarkerView? { present.last { $0.role?.name == name } }
    private var area: SlideMarkerView? { marker("area") }
    private func top(_ label: String) -> SlideMarkerView? { marker("top " + label) }

    // MARK: Way 4

    /// Called by SwiftUI in the update that gives a pane its new place.
    func update(_ view: SlideMarkerView, _ role: SlideMarker.Role) {
        let before = view.pane
        view.role = role
        guard case let .top(pane) = role, let before, pane.atOnce, !pane.quiet, !before.onScreen else { return }
        // SwiftUI hasn't moved anything yet. A pane that is still leaving starts from where it is now.
        let from = layer(pane.label, size: before.place.size).flatMap { origin($0) } ?? before.place.origin
        view.afterLayout = { [weak self] in self?.slideIn(pane, from: from, oldSize: before.place.size) }
        view.setNeedsLayout()
    }

    /// The pane has its new place. Core Animation moves its finished layer there from the side, in the same commit. A slide
    /// that is still running stays on the layer and adds to this one, so the pane goes on from where it is on the screen.
    private func slideIn(_ pane: SlidePane, from: CGPoint, oldSize: CGSize) {
        guard let view = layer(pane.label, size: pane.place.size) ?? layer(pane.label, size: oldSize) else {
            SlideMeter.shared.foundLayer(false, label: pane.label)
            return
        }
        SlideMeter.shared.foundLayer(true, label: pane.label)
        slides += 1
        view.layer.add(Self.spring(from: CGPoint(x: from.x - pane.place.minX, y: from.y - pane.place.minY)), forKey: "slide-\(slides)")
    }

    /// `Motion.bouncy` for Core Animation.
    nonisolated static func spring(from start: CGPoint) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: "position")
        spring.isAdditive = true
        spring.mass = 1
        spring.stiffness = 157.91
        spring.damping = 17.09
        spring.fromValue = NSValue(cgPoint: start)
        spring.toValue = NSValue(cgPoint: .zero)
        spring.duration = spring.settlingDuration
        spring.preferredFrameRateRange = rate
        return spring
    }

    /// The first view above a pane's marker that has the pane's size and holds its list. None if that view holds another
    /// pane too: then it is the pane area, and iOS has no layer for the pane alone.
    func layer(_ label: String, size: CGSize) -> UIView? {
        guard let list = list(label), let view = above(label).first(where: {
            abs($0.bounds.width - size.width) < 1 && abs($0.bounds.height - size.height) < 1 && list.isDescendant(of: $0)
        }) else { return nil }
        let others = present.filter { $0.pane != nil && $0.pane?.label != label } as [UIView]
            + lists.filter { $0.key != label }.compactMap { $0.value.view as UIView? }
        return others.contains { $0.isDescendant(of: view) } ? nil : view
    }

    /// The views above a pane's marker, up to the window.
    func above(_ label: String) -> [UIView] {
        var views: [UIView] = []
        var up = top(label)?.superview
        while let view = up, !(view is UIWindow) {
            views.append(view)
            up = view.superview
        }
        return views
    }

    /// Where a view is in the pane area, without what Core Animation adds.
    private func origin(_ view: UIView) -> CGPoint? {
        guard let area, let window = area.window, view.window === window else { return nil }
        return view.convert(view.bounds.origin, to: area)
    }

    // MARK: Lists

    /// The list of a pane. SwiftUI gives no way to it, so it is the one that starts at the pane's left edge, below its top.
    func list(_ label: String) -> UICollectionView? {
        let known = lists[label]?.view
        if let known, known.window != nil { return known }
        guard let top = top(label) else { return known }
        // Below the pane there may be another one.
        let height = top.pane?.place.height ?? .infinity
        for view in above(label) {
            var found: [(list: UICollectionView, y: CGFloat)] = []
            Self.collect(in: view) { list in
                let frame = list.convert(list.bounds, to: top)
                if abs(frame.minX) < 2, frame.minY > -2, frame.minY < height { found.append((list, frame.minY)) }
            }
            if let nearest = found.min(by: { $0.y < $1.y }) {
                lists[label] = Held(view: nearest.list)
                return nearest.list
            }
        }
        return known
    }

    private static func collect(in view: UIView, _ each: (UICollectionView) -> Void) {
        if let list = view as? UICollectionView { each(list); return }
        for child in view.subviews { collect(in: child, each) }
    }

    // MARK: Measuring

    /// Where a view is on the screen in this frame, with what Core Animation adds.
    func shown(_ view: UIView?) -> CGRect? {
        guard let view, let window = view.window else { return nil }
        let own = (view.layer.presentation() ?? view.layer).frame
        var place = own
        var up = view.layer.superlayer
        while let layer = up, layer !== window.layer {
            let now = layer.presentation() ?? layer
            let frame = now.frame, bounds = now.bounds
            place.origin.x += frame.minX - bounds.minX
            place.origin.y += frame.minY - bounds.minY
            up = layer.superlayer
        }
        return place
    }

    /// Where every pane and its list are now. `anew` looks for the panes' own layers again, at the start of a slide.
    func spots(anew: Bool = false) -> [String: Spot] {
        var out: [String: Spot] = [:]
        for top in present {
            guard let pane = top.pane else { continue }
            let label = pane.label
            if anew { layers[label] = Held(view: layer(label, size: pane.place.size)) }
            let own = layers[label]?.view
            out[label] = Spot(pane: shown(own?.window == nil ? top : own), list: shown(list(label)))
        }
        return out
    }

    /// 1 no window, 2 hidden or transparent, 3 beside the screen, 4 without rows, 5 there.
    func state(_ label: String) -> Int {
        guard let list = list(label), let window = list.window else { return 1 }
        var up: UIView? = list
        while let view = up {
            if view.isHidden || (view.layer.presentation() ?? view.layer).opacity < 0.01 { return 2 }
            up = view.superview
        }
        guard let place = shown(list) else { return 1 }
        let seen = place.intersection(window.bounds)
        if seen.isNull || seen.width < 1 || seen.height < 1 { return 3 }
        return list.visibleCells.isEmpty ? 4 : 5
    }

    /// The place of a pane in the pane area, from its two corners. For the tests.
    func frame(_ label: String) -> CGRect? {
        guard let area = shown(area), let top = shown(top(label)), let bottom = shown(marker("bottom " + label)) else { return nil }
        return CGRect(x: top.minX - area.minX, y: top.minY - area.minY,
                      width: bottom.maxX - top.minX, height: bottom.maxY - top.minY)
    }

    /// What SwiftUI last told a pane's marker. For the tests.
    func pane(_ label: String) -> SlidePane? { top(label)?.pane }

    var window: UIWindow? { area?.window }

    // MARK: Scroll positions

    func keep() -> Kept {
        var kept = Kept()
        for (label, pane) in control?.panes() ?? [] {
            kept.rows[label] = pane.visibleRowIDs
            kept.scrolls[label] = scroll(label)
        }
        return kept
    }

    func scroll(_ label: String) -> Scroll? {
        guard let list = list(label), list.contentOffset.y + list.adjustedContentInset.top > 1,
              let (row, frame) = list.indexPathsForVisibleItems.sorted().lazy
                  .compactMap({ row in list.layoutAttributesForItem(at: row).map { (row, $0.frame) } })
                  .first(where: { $0.1.maxY > list.contentOffset.y + list.adjustedContentInset.top + 0.5 }) else { return nil }
        return Scroll(row: row, hidden: list.contentOffset.y - frame.minY)
    }

    /// The lists are made in the next update and measure their rows as they show them, so it takes a few looks.
    func putBack(_ kept: Kept) async {
        var good = 0
        for _ in 0..<8 where good < 2 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if Task.isCancelled { return }
            let there = kept.scrolls.map { put($0.key, at: $0.value) }
            good = there.contains(false) ? 0 : good + 1
        }
        // The old lists took their rows off the note of what is in view when they went.
        for (label, pane) in control?.panes() ?? [] { pane.visibleRowIDs.formUnion(kept.rows[label] ?? []) }
    }

    /// True when the list was there already.
    private func put(_ label: String, at scroll: Scroll) -> Bool {
        guard let list = list(label), scroll.row.section < list.numberOfSections,
              scroll.row.item < list.numberOfItems(inSection: scroll.row.section) else { return false }
        if let now = self.scroll(label), now.row == scroll.row, abs(now.hidden - scroll.hidden) < 1 { return true }
        list.scrollToItem(at: scroll.row, at: .top, animated: false)
        list.layoutIfNeeded()
        guard let frame = list.layoutAttributesForItem(at: scroll.row)?.frame else { return false }
        let top = -list.adjustedContentInset.top
        let bottom = max(top, list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height)
        let y = min(max(frame.minY + scroll.hidden, top), bottom)
        list.setContentOffset(CGPoint(x: list.contentOffset.x, y: y), animated: false)
        return false
    }
}

// MARK: The numbers in the log

/// Measures one switch with a display link, from the tap until the pane rests, and writes its records after that.
@MainActor
final class SlideMeter: NSObject {
    static let shared = SlideMeter()

    private struct Slide {
        let id = NXDiagnostics.newID()
        let tap: Double
        let way: SlideWay
        let light: Bool
        let code: Int
        let rowsA: Int
        let rowsB: Int
        /// The pane that comes in; nil when the panes become tabs.
        let incoming: String?
        let start: [String: SlideScreen.Spot]
        var last: [String: SlideScreen.Spot]
        /// Way 4 says so when it adds its animation.
        var foundLayer: Bool
        var moved: Double?
        var first: Int?
        var parts: Double?
        var rest: Double?
        var changed: Double
        var frames: [Double] = []
        var build = Build()

        /// Nothing has moved for `still` seconds and the pane that came in has its list.
        func over(_ now: Double, still: Double) -> Bool {
            moved != nil && (incoming == nil || parts != nil) && now - changed >= still
        }
    }

    private struct Build {
        var time = 0.0
        var rows = 0
        var plans = 0
    }

    weak var clock: SlideClock?
    private var slide: Slide?
    /// Over, but not written yet: a new slide began right after them.
    private var waiting: [Slide] = []
    private var link: CADisplayLink?
    private var counting = false
    private var build = Build()

    /// The newest switch goes to tabs.
    private(set) var toTabs = false
    /// An older slide was still running at the newest switch.
    private(set) var again = false

    /// A slide runs, or its records aren't written yet.
    var running: Bool { slide != nil }

    /// Waits until the slide is over and its records are written. iOS stops display links while the app isn't in front,
    /// so it doesn't wait for ever.
    func idle() async {
        let end = CACurrentMediaTime() + 6
        while running {
            if CACurrentMediaTime() > end { finish() }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Called at the tap, before anything changes.
    func begin(from: SlideState, to: SlideState, way: SlideWay, light: Bool, rowsA: Int, rowsB: Int) {
        let now = CACurrentMediaTime()
        var running = false
        if var old = slide {
            running = !old.over(now, still: 0.06)
            if counting { old.build = build }
            waiting.append(old)
        }
        let kind = to.tabs ? (from.tabs ? 2 : 0) : 1
        toTabs = kind == 0
        again = running
        let incoming: String?
        switch kind {
        case 0: incoming = nil
        // Pane B comes in beside tab 1. Beside every other tab, pane A does.
        case 1: incoming = from.active == 0 ? "B" : "A"
        default: incoming = to.active == 0 ? "A" : to.active == 1 ? "B" : String(to.active + 1)
        }
        let spots = SlideScreen.shared.spots(anew: true)
        slide = Slide(tap: now, way: way, light: light, code: kind + (running ? 10 : 0), rowsA: rowsA, rowsB: rowsB,
                      incoming: incoming, start: spots, last: spots, foundLayer: way != .layer, changed: now)
        build = Build()
        counting = true
        clock?.start()
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = SlideScreen.rate
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Times one row while a switch is being built.
    func row<Row>(_ make: () -> Row) -> Row {
        guard counting else { return make() }
        let start = CACurrentMediaTime()
        defer {
            build.time += CACurrentMediaTime() - start
            build.rows += 1
        }
        return make()
    }

    func plan() { if counting { build.plans += 1 } }

    func foundLayer(_ found: Bool, label: String) {
        if slide?.incoming == label { slide?.foundLayer = found }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard var slide else { finish(); return }
        let now = link.timestamp
        slide.frames.append(now)
        let spots = SlideScreen.shared.spots()
        if slide.moved == nil, spots.contains(where: { $0.value.differs(from: slide.start[$0.key], by: 0.5) }) {
            slide.moved = now
            slide.build = build
            counting = false
            if let label = slide.incoming { slide.first = slide.foundLayer ? SlideScreen.shared.state(label) : 0 }
        }
        if slide.moved != nil {
            for (label, spot) in spots where spot.differs(from: slide.last[label], by: 0.1) {
                slide.last[label] = spot
                slide.changed = now
                if label == slide.incoming { slide.rest = now }
            }
            if let label = slide.incoming, slide.parts == nil, SlideScreen.shared.state(label) == 5 { slide.parts = now }
        }
        self.slide = slide
        // iOS calls the spring over after 0.92 s, so nothing is written before a full second.
        let over = slide.over(now, still: 0.15) && now - (slide.moved ?? now) >= 1
        if over || now - slide.tap >= 4 { finish() }
    }

    private func finish() {
        link?.invalidate()
        link = nil
        clock?.stop()
        if counting { slide?.build = build }
        counting = false
        let done = waiting + [slide].compactMap { $0 }
        waiting = []
        slide = nil
        for slide in done { write(slide) }
    }

    /// -1 ms stands for something that didn't happen before the next tap, or within 4 s.
    private func write(_ slide: Slide) {
        let log = NXDiagnostics.shared
        func since(_ time: Double?) -> Double { time.map { max(0, $0 - slide.tap) } ?? -0.001 }
        log.event("slide_start", id: slide.id, bytes: Int64(slide.rowsA), total: Int64(slide.rowsB),
                  item: slide.way.rawValue + (slide.light ? 10 : 0), code: slide.code, elapsed: since(slide.moved))
        log.event("slide_build", id: slide.id, item: slide.build.rows, code: slide.build.plans, elapsed: slide.build.time)
        if slide.incoming != nil {
            log.event("slide_parts", id: slide.id, item: slide.first ?? -1, elapsed: since(slide.parts))
        }
        let end: Double? = slide.moved == nil ? nil : slide.rest ?? slide.changed
        let shown = slide.frames.filter { $0 >= (slide.moved ?? .infinity) && $0 <= (end ?? 0) }
        let gaps = zip(shown, shown.dropFirst()).map { ($1 - $0) * 1000 }
        log.event("slide_end", id: slide.id, bytes: Int64((gaps.max() ?? 0).rounded()), item: shown.count,
                  code: gaps.filter { $0 > 25 }.count, elapsed: since(end))
    }
}

// MARK: Run all

/// Switches by itself, round after round, through the same code as the button.
@MainActor
final class SlideRun: NSObject, ObservableObject {
    static let shared = SlideRun()

    struct Round: Equatable {
        let way: SlideWay
        let light: Bool
        var title: String { "Way \(way.rawValue)" + (light ? " · light" : "") }
    }

    struct Step: Equatable {
        /// Seconds since the switch before it.
        let wait: Double
        let state: SlideState
    }

    static let rounds = [Round(way: .asNow, light: false), Round(way: .asNow, light: true), Round(way: .nudge, light: true),
                         Round(way: .group, light: true), Round(way: .noClip, light: true), Round(way: .layer, light: true)]
    static let steps = [Step(wait: 2.5, state: SlideState(tabs: false, active: 0)),
                        Step(wait: 1.6, state: SlideState(tabs: true, active: 0)),
                        // The recordings show another kind of start soon after a switch.
                        Step(wait: 1.2, state: SlideState(tabs: false, active: 0)),
                        Step(wait: 1.6, state: SlideState(tabs: true, active: 0)),
                        Step(wait: 1.6, state: SlideState(tabs: true, active: 1)),
                        Step(wait: 1.6, state: SlideState(tabs: true, active: 0))]

    /// The round, for the title in the top bar.
    @Published private(set) var title: String?
    private(set) var running = false
    private var armed = false
    private var stopped = false
    private var touch: SlideTouch?

    /// Run all was pressed. It starts once Settings has closed.
    func arm() { armed = true }

    func settingsClosed() {
        guard armed else { return }
        armed = false
        Task { await run() }
    }

    @objc func stop() { stopped = true }

    func run() async {
        guard !running, let control = SlideScreen.shared.control else { return }
        running = true
        stopped = false
        await SlideMeter.shared.idle()
        let choice = SlideChoice.shared
        let before = (way: choice.way, light: choice.light, state: control.state(), kept: SlideScreen.shared.keep())
        watch(true)
        // Tab 1, without a slide. The first round's wait starts here.
        var last = CACurrentMediaTime()
        title = Self.rounds[0].title
        await choice.place(Self.rounds[0].way, light: Self.rounds[0].light, state: SlideState(tabs: true, active: 0),
                           control: control, kept: before.kept)
        for (number, round) in Self.rounds.enumerated() where !stopped {
            if number > 0 {
                // The last slide is over by now, and more than a second is left before the next one.
                await pause(until: last + 1.2)
                while SlideMeter.shared.running, CACurrentMediaTime() < last + 1.45, !stopped {
                    await pause(until: CACurrentMediaTime() + 0.02)
                }
                if stopped { break }
                title = round.title
                choice.choose(round.way, light: round.light)
                await choice.settled()
            }
            for step in Self.steps {
                await pause(until: last + step.wait)
                if stopped { break }
                last = CACurrentMediaTime()
                control.show(step.state)
            }
        }
        await SlideMeter.shared.idle()
        watch(false)
        await choice.place(before.way, light: before.light, state: before.state, control: control, kept: before.kept)
        title = nil
        running = false
    }

    private func pause(until time: Double) async {
        while !stopped {
            let left = time - CACurrentMediaTime()
            guard left > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(min(left, 0.05) * 1_000_000_000))
        }
    }

    /// While it runs, a touch anywhere stops it, the screen stays on, and leaving the app stops it too.
    private func watch(_ on: Bool) {
        if on {
            let touch = SlideTouch(target: self, action: #selector(stop))
            SlideScreen.shared.window?.addGestureRecognizer(touch)
            self.touch = touch
            UIApplication.shared.isIdleTimerDisabled = true
            NotificationCenter.default.addObserver(self, selector: #selector(stop), name: UIApplication.willResignActiveNotification, object: nil)
        } else {
            if let touch { touch.view?.removeGestureRecognizer(touch) }
            touch = nil
            UIApplication.shared.isIdleTimerDisabled = ScreenWakeLock.shared.isKeepingAwake
            NotificationCenter.default.removeObserver(self, name: UIApplication.willResignActiveNotification, object: nil)
        }
    }
}

/// Recognizes a touch as soon as it begins, so that it reaches nothing else.
final class SlideTouch: UIGestureRecognizer {
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { state = .recognized }
}

/// The title in the top bar. While Run all runs it names the round.
struct SlideTitle: View {
    @ObservedObject private var run = SlideRun.shared
    var body: some View { Text(run.title ?? "NewExplorer") }
}

// MARK: Settings

/// The row in Settings, above Testing.
struct SlideTestLink: View {
    /// A speed test runs, so Settings can't close.
    let busy: Bool
    let close: () -> Void

    var body: some View {
        NavigationLink { SlideTestView(busy: busy, close: close) } label: {
            Label("Slide test", systemImage: "rectangle.split.1x2")
        }
        .accessibilityIdentifier("slide-test-screen")
    }
}

struct SlideTestView: View {
    let busy: Bool
    let close: () -> Void
    @ObservedObject private var choice = SlideChoice.shared

    var body: some View {
        Form {
            Section {
                Picker("Way", selection: Binding(get: { choice.way }, set: { choice.choose($0, light: choice.light) })) {
                    ForEach(SlideWay.allCases) { way in
                        Text("\(way.rawValue) · \(way.name)").tag(way)
                    }
                }
                .accessibilityIdentifier("slide-way")
                Toggle("Light rows", isOn: Binding(get: { choice.light }, set: { choice.choose(choice.way, light: $0) }))
                    .accessibilityIdentifier("slide-light")
            }
            Section {
                Button("Run all (about 1 minute)", systemImage: "play") {
                    SlideRun.shared.arm()
                    close()
                }
                .disabled(busy)
                .accessibilityIdentifier("slide-run-all")
            } footer: {
                Text("Closes Settings and switches by itself. A touch stops it.")
            }
        }
        .navigationTitle("Slide test")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("slide-test-page")
    }

    /// The first 7 characters of the commit this app was built from. GitHub writes them into Info.plist.
    static var commit: String {
        let commit = Bundle.main.object(forInfoDictionaryKey: "NXCommit") as? String ?? ""
        return commit.isEmpty ? "local" : commit
    }

    static func version(_ version: String) -> String { "\(version) · slide test · \(commit)" }
}
