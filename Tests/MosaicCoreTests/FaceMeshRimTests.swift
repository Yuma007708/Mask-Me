import simd
import XCTest
@testable import MosaicCore

final class FaceMeshRimTests: XCTestCase {
    /// 中心 (0.5,0.5)、幅 0.2・高さ 0.4 の楕円の輪郭。0 番が額の上。
    private let oval: [SIMD2<Float>] = (0..<36).map {
        let angle = Float($0) / 36 * 2 * .pi
        return SIMD2(0.5 + 0.1 * sin(angle), 0.5 - 0.2 * cos(angle))
    }

    private func expanded() -> [SIMD2<Float>] {
        FaceMeshRim.expanded(oval, up: SIMD2(0, -0.4), right: SIMD2(0.2, 0))
    }

    func test_forehead_isRaised() {
        XCTAssertEqual(expanded()[0].y, 0.3 - 0.4 * FaceMeshRim.foreheadRatio, accuracy: 0.001)
    }

    func test_chin_isLowered() {
        XCTAssertEqual(expanded()[18].y, 0.7 + 0.4 * FaceMeshRim.chinRatio, accuracy: 0.001)
    }

    func test_sides_areWidened() {
        XCTAssertEqual(expanded()[9].x, 0.6 + 0.2 * FaceMeshRim.sideRatio, accuracy: 0.001)
        XCTAssertEqual(expanded()[27].x, 0.4 - 0.2 * FaceMeshRim.sideRatio, accuracy: 0.001)
    }

    func test_rim_neverShrinks() {
        let center = SIMD2<Float>(0.5, 0.5)
        for (before, after) in zip(oval, expanded()) {
            XCTAssertGreaterThanOrEqual(simd_distance(after, center), simd_distance(before, center) - 0.0001)
        }
    }

    func test_triangles_joinOvalToRim() {
        let triangles = FaceMeshRim.triangles(oval: [0, 1, 2], firstRimVertex: 468)
        XCTAssertEqual(triangles.count, 3 * 2 * 3)
        XCTAssertEqual(Array(triangles.prefix(6)), [0, 1, 468, 1, 469, 468])
    }
}
