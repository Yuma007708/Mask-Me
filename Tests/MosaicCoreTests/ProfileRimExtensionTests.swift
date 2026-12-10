import XCTest
import simd
@testable import MosaicCore

/// 真横ではみ出す顔の縁（鼻先・唇）を、肌領域から補う処理の純粋な振る舞い。
final class ProfileRimExtensionTests: XCTestCase {
    /// 画像 200×200 の中央に 80×80 の正方形メッシュ（左上 60,60）。正面 UV は 0…1 の全面。
    private let posed: [SIMD2<Float>] = [SIMD2(60, 60), SIMD2(140, 60), SIMD2(140, 140), SIMD2(60, 140)]
    private let canonical: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)]
    private let triangles: [UInt16] = [0, 1, 2, 0, 2, 3]

    private func cells(skin: @escaping (Int, Int) -> Bool, faceHeight: Float = 80) -> ProfileRimExtension.Cells {
        ProfileRimExtension.cells(
            .init(posed: posed, visibleTriangles: triangles, canonical: canonical,
                  faceHeight: faceHeight, imageSize: SIMD2(200, 200), cellSize: 4),
            isSkin: skin)
    }

    func test_noSkin_addsNothing() {
        XCTAssertEqual(cells(skin: { _, _ in false }).cellCount, 0)
    }

    func test_skinJustOutsideMesh_borrowsNearestUV() throws {
        // メッシュの右外側 10px の帯だけが肌。最寄りは右辺（UV.x ≈ 1）だが 0.88 を超えるので借りない。
        let right = cells(skin: { x, _ in x >= 140 && x < 150 })
        XCTAssertEqual(right.cellCount, 0, "耳側（キャノニカルの端）の UV は借りない")
        // メッシュの下外側 10px の帯は、UV.x が中央付近なので借りる。UV.y は下端（≈1）。
        let below = cells(skin: { x, y in y >= 140 && y < 150 && x > 80 && x < 120 })
        XCTAssertGreaterThan(below.cellCount, 0)
        for i in stride(from: 0, to: below.frontal.count, by: 4) {
            let uv = below.frontal[i]
            XCTAssertGreaterThan(uv.x, 0.12); XCTAssertLessThan(uv.x, 0.88)
            XCTAssertGreaterThan(uv.y, 0.9)
            // 4 頂点とも同じ UV（正面化では面積 0 になる）。
            XCTAssertEqual(below.frontal[i], below.frontal[i + 3])
        }
    }

    func test_skinFarFromMesh_isNotBorrowed() {
        // 顔の高さ 80 の 0.18 倍 = 14.4px より遠い（メッシュの下 30px）帯は補わない。
        XCTAssertEqual(cells(skin: { x, y in y >= 170 && x > 80 && x < 120 }).cellCount, 0)
    }

    func test_indicesPointAtAppendedVertices() {
        let result = cells(skin: { x, y in y >= 140 && y < 150 && x > 80 && x < 120 })
        XCTAssertEqual(result.posed.count, result.frontal.count)
        XCTAssertEqual(result.triangles.count, result.cellCount * 6)
        let lowest = Int(result.triangles.min() ?? 0)
        XCTAssertEqual(lowest, posed.count, "補いの頂点は、メッシュ頂点の後ろに続く")
        XCTAssertLessThan(Int(result.triangles.max() ?? 0), posed.count + result.posed.count)
    }

    func test_vertexBudget_neverOverflowsUInt16() {
        // 巨大な画像・全面が肌でも、頂点数が UInt16 に収まる（セルを自動で粗くする）。
        let big = ProfileRimExtension.cells(
            .init(posed: [SIMD2(0, 0), SIMD2(4000, 0), SIMD2(4000, 4000), SIMD2(0, 4000)],
                  visibleTriangles: [0, 1, 2], canonical: canonical, faceHeight: 4000,
                  imageSize: SIMD2(5000, 5000), cellSize: 1),
            isSkin: { _, _ in true })
        XCTAssertLessThanOrEqual(4 + big.posed.count, Int(UInt16.max))
    }
}

final class ProfileSkinMaskTests: XCTestCase {
    func test_contains_mapsImagePixelsThroughOriginAndScale() {
        // 2×2 のマスク（左上と右下が肌）。元画像では (100,200) を左上に、1 画素 = 10px。
        let mask = ProfileSkinMask(bytes: [1, 0, 0, 1], width: 2, height: 2, originX: 100, originY: 200, scale: 10)
        XCTAssertTrue(mask.contains(105, 205))
        XCTAssertFalse(mask.contains(115, 205))
        XCTAssertTrue(mask.contains(115, 215))
        XCTAssertFalse(mask.contains(99, 205), "切り出しの外")
        XCTAssertFalse(mask.contains(125, 205), "切り出しの外")
    }
}
