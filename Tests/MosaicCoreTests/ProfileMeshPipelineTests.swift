import XCTest
import Metal
import simd
@testable import MosaicCore

final class ProfileMeshPipelineTests: XCTestCase {
    // MARK: - 追従

    func test_tracker_smoothsAndHoldsThenGivesUp() throws {
        var tracker = ProfileFaceTracker()
        let a = [SIMD3<Float>(0, 0, 0)], b = [SIMD3<Float>(10, 10, 0)]
        XCTAssertEqual(try XCTUnwrap(tracker.update(fit: a)), a, "1 枚目はそのまま")
        let second = try XCTUnwrap(tracker.update(fit: b))
        XCTAssertEqual(second[0].x, 6, accuracy: 1e-4, "0.6×新 + 0.4×旧")
        // 検出が途切れても保持期間は直前の点を出し続ける（穴を空けない）。
        for _ in 0..<ProfileFaceTracker.holdFrames {
            XCTAssertEqual(try XCTUnwrap(tracker.update(fit: nil)), second)
            XCTAssertNotNil(tracker.hint)
        }
        XCTAssertNil(tracker.update(fit: nil), "保持期間を過ぎたら出さない")
        XCTAssertNil(tracker.hint, "ROI は検出枠から取り直す")
        // 復帰したフレームは平滑化せず、そのまま採用する（古い点へ引きずられない）。
        XCTAssertEqual(try XCTUnwrap(tracker.update(fit: b)), b)
    }

    // MARK: - 切り替え

    private func landmarks(nose: Float, count: Int = FaceLandmarkSet.fullMeshCount) -> FaceLandmarkSet {
        var points = [FaceLandmark](repeating: FaceLandmark(x: 0.5, y: 0.5), count: count)
        if count > 454 {
            points[234] = FaceLandmark(x: 0.3, y: 0.5)
            points[454] = FaceLandmark(x: 0.7, y: 0.5)
            points[1] = FaceLandmark(x: nose, y: 0.5)
        }
        return FaceLandmarkSet(points: points, confidence: 1)
    }

    func test_selector_switchesOnYawOrMissingMesh() {
        XCTAssertFalse(ProfileMeshSelector.shouldUseProfileMesh(landmarks: landmarks(nose: 0.5)), "正面は従来経路")
        XCTAssertFalse(ProfileMeshSelector.shouldUseProfileMesh(landmarks: landmarks(nose: 0.58)), "約 23° は従来経路")
        XCTAssertTrue(ProfileMeshSelector.shouldUseProfileMesh(landmarks: landmarks(nose: 0.67)), "約 57° は 3D")
        XCTAssertTrue(ProfileMeshSelector.shouldUseProfileMesh(landmarks: nil), "478 点が外れたら 3D")
        XCTAssertTrue(ProfileMeshSelector.shouldUseProfileMesh(landmarks: landmarks(nose: 0.5, count: 68)), "部分メッシュは 3D")
        XCTAssertEqual(try XCTUnwrap(ProfileMeshSelector.yawDegrees(landmarks(nose: 0.5))), 0, accuracy: 1e-3)
    }

    /// 478 点が取れていても横を向いた顔は、3D の当て直し対象に残す（MediaPipe の覆いは鼻先・口・あごが欠けるため）。
    func test_turnedFaces_areNotExcludedFromProfileCandidates() {
        let front = landmarks(nose: 0.5), slight = landmarks(nose: 0.52), turned = landmarks(nose: 0.58)
        let excluded = ProfileMeshSelector.facesToExclude(from: [front, slight, turned])
        XCTAssertEqual(excluded.count, 2, "正面と軽い向きは従来経路のまま、大きく向いた顔は 3D も掛ける")
        XCTAssertFalse(excluded.contains(where: { $0.points[1].x == turned.points[1].x }))
    }

    /// 顔の肌がほとんど無い候補（胸・腹を顔と誤検出した枠）には 3D メッシュを出さない。
    func test_candidateWithoutFaceSkin_isRejected() {
        // 左半分だけが顔の肌の 100×100 マスク。
        let bytes = (0..<10_000).map { UInt8($0 % 100 < 50 ? 1 : 0) }
        let mask = ProfileSkinMask(bytes: bytes, width: 100, height: 100, originX: 0, originY: 0)
        XCTAssertTrue(ProfileMeshSelector.isFaceCandidate(mask: mask, pixelBox: [0, 0, 100, 100]))
        XCTAssertFalse(ProfileMeshSelector.isFaceCandidate(mask: mask, pixelBox: [60, 0, 100, 100]))
        XCTAssertTrue(ProfileMeshSelector.isFaceCandidate(mask: nil, pixelBox: [60, 0, 100, 100]),
                      "肌判定が使えないときは覆う側に倒す")
    }

    /// 顔の選択から外した顔は、横を向いていても 3D で覆い直さない。
    func test_unselectedTurnedFace_staysExcluded() {
        let turned = landmarks(nose: 0.67)
        XCTAssertEqual(ProfileMeshSelector.facesToExclude(from: [turned], selected: []).count, 1)
        XCTAssertEqual(ProfileMeshSelector.facesToExclude(from: [turned], selected: [turned]).count, 0)
    }

    /// 眉より大きく上（髪）の頂点は額の高さまで下ろす。眉の下と少し上の額は動かさない。
    func test_pointsAboveForehead_areClamped() {
        // y は下向き。眉 y=100、あご y=200 → 上限は y=90。
        let points: [SIMD2<Float>] = [SIMD2(0, 150), SIMD2(3, 95), SIMD2(7, 20)]
        let clamped = ProfileMeshGeometry.clampedBelowForehead(
            points, brow: SIMD2(5, 100), chin: SIMD2(5, 200))
        XCTAssertEqual(clamped[0], points[0])
        XCTAssertEqual(clamped[1], points[1])
        XCTAssertEqual(clamped[2].x, 7, accuracy: 0.001)
        XCTAssertEqual(clamped[2].y, 90, accuracy: 0.001)
    }

    func test_feature_isOffByDefault() {
        let saved = UserDefaults.standard.object(forKey: ProfileMeshFeature.defaultsKey)
        defer { UserDefaults.standard.set(saved, forKey: ProfileMeshFeature.defaultsKey) }
        UserDefaults.standard.removeObject(forKey: ProfileMeshFeature.defaultsKey)
        XCTAssertFalse(ProfileMeshFeature.isEnabled, "ライセンス確認までは既定でオフ")
        XCTAssertFalse(ProfileMeshFeature.isActive)
        ProfileMeshFeature.isEnabled = true
        XCTAssertEqual(ProfileMeshFeature.isActive, ProfileMeshFeature.isSupportedOS)
    }

    // MARK: - テンプレート

    /// 顔らしい配置の合成 68 点（基底は形状・表情をゼロにして平均顔だけ使う）。
    private func syntheticBasis() throws -> TDDFABasis {
        var u = [Float]()
        for i in 0..<68 {
            let angle = Float(i) / 68 * 2 * .pi
            // あご(8)を最下、眉(17…26)を上方の帯に置く。
            var (x, y) = (cos(angle) * 40, sin(angle) * 50)
            if (17...26).contains(i) { x = Float(i - 21) * 8; y = 30 }
            if i == 8 { x = 0; y = -50 }
            u += [x, y, Float(i % 5)]
        }
        return try TDDFABasis(
            mean: [Float](repeating: 0, count: 62), std: [Float](repeating: 1, count: 62), uBase: u,
            shape: [Float](repeating: 0, count: 204 * 40), expression: [Float](repeating: 0, count: 204 * 10))
    }

    func test_template_buildsFrameWithConsistentCounts() throws {
        let basis = try syntheticBasis()
        let template = ProfileMeshTemplate(basis: basis)
        // 平均顔を画像の中央へ置いた 78 点。
        let pts = basis.canonicalUV().map { SIMD3<Float>($0.x * 200 + 100, $0.y * 260 + 60, 0) }
        let frame = try XCTUnwrap(template.frame(points: pts, imageSize: SIMD2(400, 400)))
        XCTAssertEqual(frame.frontalUV.count, frame.posedUV.count)
        XCTAssertEqual(frame.triangles.count % 3, 0)
        XCTAssertLessThan(Int(frame.triangles.max() ?? 0), frame.posedUV.count)
        XCTAssertTrue(frame.posedUV.allSatisfy { $0.x >= -0.2 && $0.x <= 1.2 }, "0…1 の正規化座標")
        XCTAssertNil(template.frame(points: Array(pts.dropLast()), imageSize: SIMD2(400, 400)), "点数違いは作らない")
    }

    // MARK: - 描画（GPU）

    func test_renderProfileMeshes_mosaicsInsideMeshOnly() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal が無い") }
        let renderer: MosaicRenderer
        do {
            renderer = try MosaicRenderer(device: device, params: MosaicParams(block: 40),
                                          evaluator: TrackingEvaluator(smoothing: 1.0))
        } catch MosaicRendererError.libraryUnavailable { throw XCTSkip("シェーダー未搭載") }
        let (w, h) = (256, 256)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let v = UInt8(truncatingIfNeeded: (x &* 37 &+ y &* 91) ^ (x &* y))
            for c in 0..<3 { bytes[(y * w + x) * 4 + c] = v &+ UInt8(c * 20) }
        } }
        texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: w * 4)

        // 画像の中央 128×128 を覆う四角形メッシュ（正面 UV は全面）。
        let mesh = ProfileMeshFrame(
            frontalUV: [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)],
            posedUV: [SIMD2(0.25, 0.25), SIMD2(0.75, 0.25), SIMD2(0.75, 0.75), SIMD2(0.25, 0.75)],
            triangles: [0, 1, 2, 0, 2, 3])
        XCTAssertTrue(renderer.renderProfileMeshes(on: texture, meshes: [mesh], waitForCompletion: true))
        var out = [UInt8](repeating: 0, count: w * h * 4)
        texture.getBytes(&out, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        func px(_ x: Int, _ y: Int) -> [UInt8] { Array(out[(y * w + x) * 4..<(y * w + x) * 4 + 3]) }
        func orig(_ x: Int, _ y: Int) -> [UInt8] { Array(bytes[(y * w + x) * 4..<(y * w + x) * 4 + 3]) }
        XCTAssertEqual(px(10, 10), orig(10, 10), "メッシュの外は変えない")
        XCTAssertEqual(px(245, 245), orig(245, 245))
        // 中のとなり合う画素は同じブロックに入って同じ色になる（元は別の色）。
        XCTAssertEqual(px(128, 128), px(129, 128))
        XCTAssertNotEqual(orig(128, 128), orig(129, 128))
        XCTAssertFalse(renderer.renderProfileMeshes(on: texture, meshes: []), "メッシュ無しは何もしない")
    }
}

final class ProfileFitGateTests: XCTestCase {
    /// 高さ 100・幅 80 の 68 点（残りは同じ点）を、枠の中心から `shift` ずらして作る。
    private func points(height: Float, shift: SIMD2<Float> = .zero) -> [SIMD3<Float>] {
        (0..<78).map { i in
            let t = Float(i % 68) / 67
            return SIMD3(200 + shift.x + (t - 0.5) * 80, 300 + shift.y + (t - 0.5) * height, 0)
        }
    }
    private let box: [Float] = [150, 240, 250, 360]   // 100×120、中心 (200, 300)

    func test_gate_acceptsMeasuredRange() {
        XCTAssertTrue(ProfileFitGate.accepts(points: points(height: 86), box: box), "実測 0.70〜0.78 付近")
    }

    func test_gate_rejectsRunawayFits() {
        XCTAssertFalse(ProfileFitGate.accepts(points: points(height: 20), box: box), "小さすぎる")
        XCTAssertFalse(ProfileFitGate.accepts(points: points(height: 300), box: box), "大きすぎる")
        XCTAssertFalse(ProfileFitGate.accepts(points: points(height: 86, shift: SIMD2(80, 0)), box: box), "枠から外れる")
        XCTAssertFalse(ProfileFitGate.accepts(points: [], box: box))
        XCTAssertFalse(ProfileFitGate.accepts(points: points(height: 86), box: [0, 0, 0, 0]))
    }
}
