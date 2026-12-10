import XCTest
@testable import MosaicCore

/// 横顔用の 3D 顔メッシュ（3DDFA 由来の少数頂点）を描くための純幾何。
/// MediaPipe 非依存・Metal 非依存で、頂点の並びと三角形分割だけを検証する。
final class ProfileMeshGeometryTests: XCTestCase {
    // MARK: - Delaunay

    func test_delaunay_square_givesTwoTriangles() {
        let pts: [SIMD2<Float>] = [[0, 0], [1, 0], [1, 1], [0, 1]]
        let tris = ProfileMeshGeometry.delaunay(pts)
        XCTAssertEqual(tris.count, 6, "正方形は 2 三角形（6 インデックス）")
        XCTAssertEqual(Set(tris), [0, 1, 2, 3])
    }

    func test_delaunay_coversConvexHullArea() {
        // 格子 + 内部点。三角形の面積合計 = 凸包の面積（隙間・重なりが無い）。
        var pts: [SIMD2<Float>] = []
        for y in 0..<4 { for x in 0..<4 { pts.append([Float(x), Float(y)]) } }
        pts.append([1.5, 1.5])
        let tris = ProfileMeshGeometry.delaunay(pts)
        var area: Float = 0
        for i in stride(from: 0, to: tris.count, by: 3) {
            area += abs(ProfileMeshGeometry.signedArea(pts[Int(tris[i])], pts[Int(tris[i + 1])], pts[Int(tris[i + 2])]))
        }
        XCTAssertEqual(area, 9, accuracy: 1e-4)
    }

    func test_delaunay_fewerThanThreePoints_isEmpty() {
        XCTAssertTrue(ProfileMeshGeometry.delaunay([[0, 0], [1, 1]]).isEmpty)
    }

    // MARK: - 向きが反転した三角形

    func test_visibleTriangles_dropsFlippedOnes() {
        let canonical: [SIMD2<Float>] = [[0, 0], [1, 0], [0, 1], [1, 1]]
        let tris: [UInt16] = [0, 1, 2, 1, 3, 2]
        // 頂点 3 を左へ折り返す → 2 つ目の三角形だけ向きが反転する。
        let posed: [SIMD2<Float>] = [[0, 0], [1, 0], [0, 1], [-0.5, 1]]
        let visible = ProfileMeshGeometry.visibleTriangles(triangles: tris, canonical: canonical, posed: posed)
        XCTAssertEqual(visible, [0, 1, 2])
    }

    func test_visibleTriangles_keepsAllWhenUnchanged() {
        let canonical: [SIMD2<Float>] = [[0, 0], [1, 0], [0, 1], [1, 1]]
        let tris: [UInt16] = [0, 1, 2, 1, 3, 2]
        XCTAssertEqual(ProfileMeshGeometry.visibleTriangles(triangles: tris, canonical: canonical, posed: canonical), tris)
    }

    func test_visibleTriangles_dropsDegenerate() {
        let canonical: [SIMD2<Float>] = [[0, 0], [1, 0], [0, 1]]
        let posed: [SIMD2<Float>] = [[0, 0], [1, 0], [2, 0]]   // 一直線
        XCTAssertTrue(ProfileMeshGeometry.visibleTriangles(triangles: [0, 1, 2], canonical: canonical, posed: posed).isEmpty)
    }

    // MARK: - 拡大

    func test_scaled_aboutCenter() {
        let pts: [SIMD2<Float>] = [[0.4, 0.4], [0.6, 0.4], [0.5, 0.6], [0.5, 0.5]]
        let out = ProfileMeshGeometry.scaled(pts, by: 1.07)
        // 中心（点の平均）は動かず、各点が中心から 1.07 倍離れる。
        let c = pts.reduce(SIMD2<Float>.zero, +) / Float(pts.count)
        for (a, b) in zip(pts, out) {
            let expected = c + (a - c) * 1.07
            XCTAssertEqual(b.x, expected.x, accuracy: 1e-6)
            XCTAssertEqual(b.y, expected.y, accuracy: 1e-6)
        }
    }

    func test_scaled_empty() {
        XCTAssertTrue(ProfileMeshGeometry.scaled([], by: 1.07).isEmpty)
    }
}
