import AVFoundation
import MosaicCore
import UIKit
import XCTest
@testable import MaskMe

/// **診断**: 編集画面の**プレビュー**（書き出しではない）を時刻を指定して PNG に保存する。
/// 実機では下書きの動画と `Documents/ProfileMesh` を使い、結果は `Documents/DiagOut` へ出す。
/// `TEST_RUNNER_MASKME_DIAG_PREVIEW=1` のときだけ走る。
final class DiagPreviewFramesTests: XCTestCase {
    @MainActor
    func test_Diag_previewFrames() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MASKME_DIAG_PREVIEW"] == "1" else { throw XCTSkip("MASKME_DIAG_PREVIEW が未設定") }
        let docs = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let drafts = docs.appendingPathComponent("Drafts")
        let draft = (try? FileManager.default.contentsOfDirectory(at: drafts, includingPropertiesForKeys: nil))?
            .first { $0.pathExtension == "mov" }
        let video = try XCTUnwrap(env["MASKME_3DDFA_VIDEO"].map { URL(fileURLWithPath: $0) } ?? draft)
        let out = env["MASKME_3DDFA_OUT"].map { URL(fileURLWithPath: $0) } ?? docs.appendingPathComponent("DiagOut")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        ProfileMeshFeature.isEnabled = true
        XCTAssertNotNil(ProfileMeshResources.service, "3D の資材が無い")
        let duration = CMTimeGetSeconds(try await AVURLAsset(url: video).load(.duration))
        let model = MosaicEditorModel(mode: .video, recents: RecentItemsStore())
        model.load(videoURL: video)
        for _ in 0..<300 where model.isLoading { try await Task.sleep(nanoseconds: 100_000_000) }
        model.addMosaicRange(for: .face)
        await model.seedFacesIfNeeded()
        // 2 周する。2 周目は検出キャッシュに当たる（実機で鼻・口が出ていた状態）。
        for pass in 1...2 {
            for time in [2.4, 2.6, 4.3, 4.5] {
                model.seekToLatest(position: time / duration)
                try await Task.sleep(nanoseconds: 3_000_000_000)
                let png = try XCTUnwrap(model.previewImage?.pngData())
                try png.write(to: out.appendingPathComponent("p\(pass)_\(time).png"))
            }
        }
    }
}
