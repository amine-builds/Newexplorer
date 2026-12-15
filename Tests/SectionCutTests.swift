import XCTest
import SceneKit
@testable import Newexplorer

// Build 68: the section cut fills its cut faces (holes and inner spaces stay open) and can go through only the
// selected part.
final class SectionCutTests: XCTestCase {
    /// The 12 triangles of a box, 9 floats each; `skip` leaves out the two triangles of one side (0 to 5).
    private func box(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>, skip: Int? = nil) -> [Float] {
        func c(_ i: Int) -> SIMD3<Float> { SIMD3(i & 1 == 0 ? lo.x : hi.x, i & 2 == 0 ? lo.y : hi.y, i & 4 == 0 ? lo.z : hi.z) }
        let sides: [[Int]] = [[0, 2, 6, 4], [1, 3, 7, 5], [0, 1, 5, 4], [2, 3, 7, 6], [0, 1, 3, 2], [4, 5, 7, 6]]
        var out: [Float] = []
        for (k, q) in sides.enumerated() where k != skip {
            for t in [[q[0], q[1], q[2]], [q[0], q[2], q[3]]] {
                for i in t { let p = c(i); out += [p.x, p.y, p.z] }
            }
        }
        return out
    }

    func testCutLoopsGoAroundTheSolidAndItsInnerSpace() {
        // A 10 mm block with a closed 2 mm space inside it, cut through the middle along Z.
        let block = box(SIMD3(0, 0, 0), SIMD3(10, 10, 10)) + box(SIMD3(4, 4, 4), SIMD3(6, 6, 6))
        let loops = Model3DViewController.sectionLoops([block], axis: 2, at: 5, eps: 1e-5)
        XCTAssertEqual(loops.count, 2, "the outside and the inner space each make one loop")
        let sizes = loops.map { loop -> Float in
            let xs = loop.map(\.x), ys = loop.map(\.y)
            return (xs.max()! - xs.min()!) * (ys.max()! - ys.min()!)
        }.sorted()
        XCTAssertEqual(sizes[0], 4, accuracy: 0.01)
        XCTAssertEqual(sizes[1], 100, accuracy: 0.01)
        // A cut that misses the inner space crosses the outside only.
        XCTAssertEqual(Model3DViewController.sectionLoops([block], axis: 2, at: 2, eps: 1e-5).count, 1)
    }

    func testCutLoopsLeaveOutSurfacesWithGaps() {
        // The block with one side missing: its outline on the cut doesn't close, so nothing is filled there.
        let open = box(SIMD3(0, 0, 0), SIMD3(10, 10, 10), skip: 1) + box(SIMD3(4, 4, 4), SIMD3(6, 6, 6))
        XCTAssertEqual(Model3DViewController.sectionLoops([open], axis: 2, at: 5, eps: 1e-5).count, 1)
    }

    @MainActor func testCutFacesAreFilledAndGoAwayWithTheCut() throws {
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }
        var text = "solid cube\n"
        let floats = box(SIMD3(0, 0, 0), SIMD3(20, 20, 20))
        var i = 0
        while i + 8 < floats.count {
            text += "facet normal 0 0 0\nouter loop\n"
            for k in 0..<3 { text += "vertex \(floats[i + k * 3]) \(floats[i + k * 3 + 1]) \(floats[i + k * 3 + 2])\n" }
            text += "endloop\nendfacet\n"
            i += 9
        }
        text += "endsolid cube\n"
        let url = dir.appendingPathComponent("cube.stl")
        try Data(text.utf8).write(to: url)
        let viewer = Model3DViewController(content: try Model3DFile.load(url), folder: dir)
        viewer.loadViewIfNeeded()
        let scn = try XCTUnwrap(viewer.view.subviews.compactMap { $0 as? SCNView }.first)
        let root = try XCTUnwrap(scn.scene?.rootNode)
        func caps() -> [SCNNode] { root.childNodes(passingTest: { node, _ in node.name == "nx-cap" }) }

        viewer.setSectionCut(.y, fraction: 0.5)
        let deadline = Date().addingTimeInterval(10)
        while caps().isEmpty && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(caps().count, 1, "the cut face of the cube is filled")
        XCTAssertNotNil(caps().first?.geometry as? SCNShape)

        viewer.setSectionCut(.off)
        XCTAssertTrue(caps().isEmpty)
    }
}
