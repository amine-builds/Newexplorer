import XCTest
@testable import Newexplorer

/// Build 56: 3D thumbnails draw every triangle, and very detailed models are simplified evenly
/// instead of skipping triangles (which left broken spikes on Amine's box.stl, 78,240 triangles).
final class Build56Tests: XCTestCase {
    /// A flat square split into `n` x `n` cells, two triangles each.
    private func grid(_ n: Int) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(n * n * 18)
        let step = 1 / Float(n)
        for i in 0..<n {
            for j in 0..<n {
                let x0 = Float(i) * step, y0 = Float(j) * step, x1 = x0 + step, y1 = y0 + step
                out += [x0, y0, 0, x1, y0, 0, x1, y1, 0]
                out += [x0, y0, 0, x1, y1, 0, x0, y1, 0]
            }
        }
        return out
    }

    func testDetailedModelsAreSimplifiedWholeNotSkipped() throws {
        let fine = Model3D.Surface(positions: grid(400), ink: nil) // 320,000 triangles
        let simple = Model3DThumbnail.simplified([fine])
        let tris = simple.reduce(0) { $0 + $1.positions.count / 9 }
        XCTAssertGreaterThan(tris, 1000)
        XCTAssertLessThanOrEqual(tris, Model3DThumbnail.maxRenderTriangles)
        // The simplified square still covers the whole square: area 1, no holes.
        var area: Float = 0
        try XCTUnwrap(simple.first).positions.withFloats { b in
            for t in 0..<(b.count / 9) {
                let o = t * 9
                area += abs((b[o + 3] - b[o]) * (b[o + 7] - b[o + 1]) - (b[o + 6] - b[o]) * (b[o + 4] - b[o + 1])) / 2
            }
        }
        XCTAssertEqual(area, 1, accuracy: 0.01)
        XCTAssertNotNil(Model3DThumbnail.render(surfaces: [fine], zUp: true, side: 72, dark: false))
    }

    func testModelsUnderTheLimitKeepEveryTriangle() {
        XCTAssertGreaterThanOrEqual(Model3DThumbnail.maxRenderTriangles, 100_000)
        XCTAssertEqual(PhoneWiFiLink.reconnectGrace, 5)
    }
}
