import XCTest
@testable import Newexplorer

/// Build 76 Pass 2: one test (or more) for each of Neon's findings fixed on the iPhone side.
final class Build76ReviewTests: XCTestCase {
    private let mib = 1_048_576

    // MARK: B76-12 bench byte checks never overflow

    func testB7612HugeAndNegativeSizesAreRefusedWithoutOverflow() {
        XCTAssertFalse(NXBench.fits(Int64.max, free: Int64.max), "bytes + keepFree would overflow")
        XCTAssertFalse(NXBench.fits(Int64.max - NXBench.keepFree + 1, free: Int64.max))
        XCTAssertTrue(NXBench.fits(Int64.max - NXBench.keepFree, free: Int64.max))
        XCTAssertFalse(NXBench.fits(-1, free: Int64.max))
        XCTAssertTrue(NXBench.fits(0, free: NXBench.keepFree))
        XCTAssertFalse(NXBench.fits(1, free: NXBench.keepFree))

        let limit = NXBench.maxSessionBytes
        XCTAssertTrue(NXUSBBench.withinLimit(limit, used: 0, limit: limit))
        XCTAssertFalse(NXUSBBench.withinLimit(1, used: limit, limit: limit))
        XCTAssertFalse(NXUSBBench.withinLimit(Int64.max, used: 1, limit: limit), "used + bytes would overflow")
        XCTAssertFalse(NXUSBBench.withinLimit(-5, used: 0, limit: limit))
        XCTAssertFalse(NXUSBBench.withinLimit(Int64.max, used: 0, limit: Int64.max), "never above the session cap")
    }
}
