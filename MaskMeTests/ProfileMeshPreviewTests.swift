import MosaicCore
import XCTest
@testable import MaskMe

/// プレビューに重ねる横顔メッシュの「鮮度」規則。作った時刻から 0.35 秒を超えたもの・顔モザイク OFF の
/// ときは返さない（シークや再生位置の移動で古い 3D の絵が顔の無い所に残らないように）。
@MainActor
final class ProfileMeshPreviewTests: XCTestCase {
    private let mesh = ProfileMeshFrame(
        frontalUV: [SIMD2(0, 0), SIMD2(1, 0), SIMD2(0, 1)],
        posedUV: [SIMD2(0.4, 0.4), SIMD2(0.5, 0.4), SIMD2(0.4, 0.5)],
        triangles: [0, 1, 2])

    private func makeModel() -> MosaicEditorModel {
        let model = MosaicEditorModel(mode: .video, recents: RecentItemsStore())
        model.faceMosaicOn = true
        return model
    }

    func test_returnsNothingWhenNoLiveResult() {
        XCTAssertTrue(makeModel().profileMeshesForRendering(at: 1.0).isEmpty)
    }

    func test_returnsFreshResultOnly() {
        let model = makeModel()
        model.liveProfileMeshes = (time: 2.0, meshes: [mesh])
        XCTAssertEqual(model.profileMeshesForRendering(at: 2.2).count, 1)
        XCTAssertEqual(model.profileMeshesForRendering(at: 1.8).count, 1)
        XCTAssertTrue(model.profileMeshesForRendering(at: 2.5).isEmpty, "0.35 秒を超えたら古い")
        XCTAssertTrue(model.profileMeshesForRendering(at: 0.5).isEmpty, "シークで戻ったら古い")
    }

    func test_returnsNothingWhenFaceMosaicIsOff() {
        let model = makeModel()
        model.liveProfileMeshes = (time: 2.0, meshes: [mesh])
        model.faceMosaicOn = false
        XCTAssertTrue(model.profileMeshesForRendering(at: 2.0).isEmpty)
    }
}
