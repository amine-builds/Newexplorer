#if DEBUG
import SwiftUI
import UIKit

/// What Tests/SlideTests.swift needs from the app's open main screen: its two panes and their places, and how many rows
/// and menus a switch between tabs and two panes builds. Only in Debug builds, so nothing of it is in the IPA.
@MainActor
final class SlideCheck {
    static let shared = SlideCheck()

    /// Tabs or two panes, and which tab is open.
    struct State: Equatable {
        var tabs: Bool
        var active: Int
    }

    struct Screen {
        let panes: @MainActor () -> [(label: String, pane: Pane)]
        /// Switches as the button and the tabs do.
        let show: @MainActor (State) -> Void
    }

    /// Stands in for the iPhone's Reduce Motion setting, which a test can't change.
    nonisolated(unsafe) static var reduceMotion = false

    var screen: Screen?
    /// Rows and menus put together since the app started.
    private(set) var rows = 0
    private(set) var menus = 0
    private var markers: [Held] = []

    private struct Held { weak var view: SlideMarkerView? }

    func builtRow() { rows += 1 }
    func plannedMenu() { menus += 1 }
    fileprivate func add(_ view: SlideMarkerView) {
        markers.removeAll { $0.view == nil }
        markers.append(Held(view: view))
    }
    func marker(_ label: String) -> SlideMarkerView? {
        markers.compactMap { $0.view }.last { $0.window != nil && $0.marker?.label == label }
    }
}

/// An empty view behind a pane, as large as the pane, and one behind the area of both.
struct SlideMarker: UIViewRepresentable {
    static let area = "area"
    let label: String
    /// Where the pane belongs in the area of both panes, and the size of that area.
    let place: CGRect
    let area: CGSize

    func makeUIView(context: Context) -> SlideMarkerView {
        let view = SlideMarkerView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        SlideCheck.shared.add(view)
        return view
    }
    func updateUIView(_ view: SlideMarkerView, context: Context) { view.marker = self }
}

final class SlideMarkerView: UIView {
    var marker: SlideMarker?
}
#endif
