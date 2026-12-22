import SwiftUI
import XCTest
@testable import Newexplorer

/// Build 80 (NX080-02): a pane moves in steps the app sees, because on iOS 27 its files stayed blank while .offset slid it
/// in. How long they stay blank is measured on iOS 27.2 by .github/workflows/pane-switch.yml.
@MainActor
final class Build80PaneTests: XCTestCase {
    func testEveryStepOfTheSlideReachesThePane() {
        var slide = PaneSlide(x: 480, y: 0)
        XCTAssertEqual(slide.animatableData, AnimatablePair(480, 0))
        slide.animatableData = AnimatablePair(120, 8)
        XCTAssertEqual(slide.x, 120)
        XCTAssertEqual(slide.y, 8)
    }
}
