#!/usr/bin/env python3
"""Adds the pane switch probe to a checkout's App/Browser.swift, for .github/workflows/pane-switch.yml.

    python3 Scripts/pane_switch_probe.py [App/Browser.swift]

Only the measuring workflow runs this, on a copy that is thrown away. Never commit the result.

With the launch argument "-NXPaneProbe <way>" the app then switches by itself between two panes and tabs, and between
tab 1 and tab 2, while the simulator's screen is recorded. Without the argument it behaves as usual. The ways:

    shipped   this checkout as it is
    old       the pane slides in as it did up to Build 79
    main      as old, but each step of the slide runs on the main thread
    layer     as old, but the pane moves as one layer (transformEffect)
    group     as old, with geometryGroup() on the pane
    noclip    as old, without .clipped() on the pane area
    beat      as old, with something invisible that updates every frame (to understand it, not to ship it)

The last line printed names the ways this checkout can try: all of them, or only "shipped" when its code differs.
"""
import pathlib
import sys

DRIVER = '''
// ---- Added by Scripts/pane_switch_probe.py for measuring only. Never commit this. ----
enum PaneProbe {
    nonisolated static let way: String? = UserDefaults.standard.string(forKey: "NXPaneProbe")
    nonisolated static var shipped: Bool { way == nil || way == "shipped" }
}

extension ExplorerView {
    /// Two panes and tabs in turn, then tab 1 and tab 2 in turn. ORDER in Scripts/pane_switch_measure.py lists the same steps.
    @MainActor func paneProbe() async {
        guard PaneProbe.way != nil else { return }
        while !panesStarted { try? await Task.sleep(nanoseconds: 100_000_000) }
        tabMode = false
        activeTab = 0
        await first.open(.appFiles, recordHistory: false)
        await second.open(.local(Location.documents.appendingPathComponent("Second", isDirectory: true)), recordHistory: false)
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        for step in ["tabs", "panes", "tabs", "panes", "tabs", "panes", "tabs", "tab2", "tab1", "tab2", "tab1"] {
            switch step {
            case "tabs": tabMode = true
            case "panes": tabMode = false
            case "tab2": activeTab = 1
            default: activeTab = 0
            }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
        }
        // Scripts/pane_switch_record.sh waits for this file.
        FileManager.default.createFile(atPath: NSTemporaryDirectory() + "pane-probe-done", contents: Data())
    }
}
'''

WAYS = '''
struct PaneProbeOffset: ViewModifier {
    let x: CGFloat
    let y: CGFloat
    @ViewBuilder func body(content: Content) -> some View {
        switch PaneProbe.way {
        case nil, "shipped": content.@SHIPPED@
        case "main": content.modifier(PaneProbeSlide(x: x, y: y))
        case "layer": content.transformEffect(CGAffineTransform(translationX: x, y: y))
        case "group": content.geometryGroup().offset(x: x, y: y)
        default: content.offset(x: x, y: y)
        }
    }
}

struct PaneProbeSlide: ViewModifier, Animatable {
    var x: CGFloat
    var y: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(x, y) }
        set { x = newValue.first; y = newValue.second }
    }
    func body(content: Content) -> some View { content.offset(x: x, y: y) }
}

struct PaneProbeArea: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        switch PaneProbe.way {
        case "noclip": content
        case "beat":
            content.clipped().overlay(alignment: .topLeading) {
                TimelineView(.animation) { context in
                    let even = Int(context.date.timeIntervalSinceReferenceDate * 60) % 2 == 0
                    Color.black.opacity(even ? 0.001 : 0.002)
                }
                .frame(width: 2, height: 2)
                .allowsHitTesting(false)
            }
        default: content.clipped()
        }
    }
}
'''

SPRINGS = ("        .animation(Motion.bouncy(reduceMotion), value: tabMode)\n"
           "        .animation(Motion.bouncy(reduceMotion), value: activeTab)\n")
PLACE = "(x: place.minX, y: place.minY)"
OFFSET = f"            .offset{PLACE}\n"
SLIDE = f"            .modifier(PaneSlide{PLACE})\n"
AREA = "        .clipped()\n" + SPRINGS
ARRIVES = "-> Bool { now && !before }\n"


def add_probe(source):
    """The changed source, and the ways it can try."""
    if "PaneProbe" in source:
        raise SystemExit("This file already has the probe.")
    if source.count(SPRINGS) != 1:
        raise SystemExit("The place for the probe was not found in this Browser.swift.")
    # How this checkout moves a pane: .offset, or PaneSlide where this checkout has it.
    move = next((line for line in (OFFSET, SLIDE) if source.count(line) == 1), None)
    known = move is not None and source.count(AREA) == 1
    if known:
        source = source.replace(move, f"            .modifier(PaneProbeOffset{PLACE})\n")
        source = source.replace(AREA, "        .modifier(PaneProbeArea())\n" + SPRINGS)
    # On the pane area, a small function, so the compiler has no more work with the screen's long body.
    source = source.replace(SPRINGS, SPRINGS + "        .task { await paneProbe() }\n") + DRIVER
    if not known:
        return source, ["shipped"]
    source += WAYS.replace("@SHIPPED@", "offset(x: x, y: y)" if move == OFFSET else "modifier(PaneSlide(x: x, y: y))")
    if "PaneArrival" in source:
        if source.count(ARRIVES) != 1:
            raise SystemExit("PaneArrival.arrives has changed; the probe can't switch it off.")
        source = source.replace(ARRIVES, "-> Bool { PaneProbe.shipped && now && !before }\n")
    return source, ["shipped", "old", "main", "layer", "group", "noclip", "beat"]


if __name__ == "__main__":
    path = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "App/Browser.swift")
    changed, ways = add_probe(path.read_text(encoding="utf-8"))
    path.write_text(changed, encoding="utf-8")
    print(" ".join(ways))
