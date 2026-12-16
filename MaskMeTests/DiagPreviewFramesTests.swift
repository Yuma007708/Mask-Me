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

        XCTAssertNotNil(ProfileMeshResources.directory, "3D の資材が無い")
        defer { ProfileMeshFeature.isEnabled = false }
        let times = env["MASKME_DIAG_TIMES"].map { $0.split(separator: ",").compactMap { Double($0) } }
            ?? [2.4, 2.65, 3.0, 4.3]
        let duration = CMTimeGetSeconds(try await AVURLAsset(url: video).load(.duration))
        var rows: [String] = []
        for flag in [false, true] {
            ProfileMeshFeature.isEnabled = flag
            let model = MosaicEditorModel(mode: .video, recents: RecentItemsStore())
            model.load(videoURL: video)
            for _ in 0..<300 where model.isLoading { try await Task.sleep(nanoseconds: 100_000_000) }
            model.addMosaicRange(for: .face)
            await model.seedFacesIfNeeded()
            var latest = ""
            model.previewController?.geometryProbe = { time, faces, meshes in
                let boxes = faces.map { Self.describe($0.boundingBox) }
                let meshBoxes = meshes.map { Self.describe(Self.bounds($0)) }
                latest = "t=\(String(format: "%.3f", time)) faces=\(boxes) meshes=\(meshBoxes)"
            }
            // 1 周目は初めて止めた状態、2 周目は検出済みのフレームに戻った状態。
            for pass in 1...2 {
                for time in times {
                    model.seekToLatest(position: time / duration)
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                    let name = "\(flag ? "on" : "off")\(pass)_\(time)"
                    try XCTUnwrap(model.previewImage?.pngData()).write(to: out.appendingPathComponent("\(name).png"))
                    rows.append("\(name) \(latest)")
                }
            }
        }
        try rows.joined(separator: "\n").write(to: out.appendingPathComponent("geometry.txt"),
                                                atomically: true, encoding: .utf8)
    }

    private static func describe(_ box: CGRect) -> String {
        String(format: "x%.3f-%.3f y%.3f-%.3f", box.minX, box.maxX, box.minY, box.maxY)
    }

    private static func bounds(_ mesh: ProfileMeshFrame) -> CGRect {
        mesh.posedUV.reduce(CGRect.null) {
            $0.union(CGRect(x: CGFloat($1.x), y: CGFloat($1.y), width: 0, height: 0))
        }
    }
}
