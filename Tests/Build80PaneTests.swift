import XCTest
@testable import Newexplorer

/// Build 80 (NX080-02): a pane that comes from beside the screen is in place at once, because on iOS 27 its files stayed
/// blank while it slid in. How long they stay blank is measured on iOS 27.2 by .github/workflows/pane-switch.yml.
@MainActor
final class Build80PaneTests: XCTestCase {
    func testOnlyAPaneFromBesideTheScreenArrives() {
        XCTAssertTrue(PaneArrival.arrives(from: false, to: true))
        XCTAssertFalse(PaneArrival.arrives(from: true, to: true), "already on the screen: it moves and resizes with the spring")
        XCTAssertFalse(PaneArrival.arrives(from: true, to: false), "leaving: it slides away")
        XCTAssertFalse(PaneArrival.arrives(from: false, to: false))
    }

    /// showsPane and paneFrame have to agree, upright and sideways, or a pane would slide in blank again.
    func testShownPanesAreTheOnesOnTheScreen() {
        for size in [CGSize(width: 440, height: 800), CGSize(width: 900, height: 380)] {
            let screen = CGRect(origin: .zero, size: size)
            for tabMode in [true, false] {
                for active in 0...3 {
                    for index in 0...3 {
                        let place = ExplorerView.paneFrame(index: index, active: active, tabMode: tabMode, size: size, gap: ExplorerView.paneGap)
                        XCTAssertEqual(ExplorerView.showsPane(index: index, active: active, tabMode: tabMode), screen.intersects(place),
                                       "pane \(index), tab \(active) in front, tabs \(tabMode), \(size)")
                    }
                }
            }
        }
    }
}
