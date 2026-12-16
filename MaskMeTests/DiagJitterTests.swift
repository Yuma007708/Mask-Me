import AVFoundation
import MosaicCore
import UIKit
import XCTest
@testable import MaskMe

/// **診断**: 再生中のプレビューで、実際に描いたモザイクの外枠を 1 フレームごとに記録する（ガタつきの数値化）。
/// 3D なし（従来の追従）と 3D ありを、それぞれ 2 回再生して `jitter.csv` に出す。
/// `TEST_RUNNER_MASKME_DIAG_PREVIEW=1` のときだけ走る。
final class DiagJitterTests: XCTestCase {
    @MainActor
    func test_Diag_previewJitter() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MASKME_DIAG_PREVIEW"] == "1" else { throw XCTSkip("MASKME_DIAG_PREVIEW が未設定") }
        let docs = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let draft = (try? FileManager.default.contentsOfDirectory(
            at: docs.appendingPathComponent("Drafts"), includingPropertiesForKeys: nil))?
            .first { $0.pathExtension == "mov" }
        let video = try XCTUnwrap(env["MASKME_3DDFA_VIDEO"].map { URL(fileURLWithPath: $0) } ?? draft)
        let out = env["MASKME_3DDFA_OUT"].map { URL(fileURLWithPath: $0) } ?? docs.appendingPathComponent("DiagOut")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        defer { ProfileMeshFeature.isEnabled = false }

        var rows = ["config,pass,t,x0,y0,x1,y1,faces,meshes"]
        for flag in [false, true] {
            ProfileMeshFeature.isEnabled = flag
            let model = MosaicEditorModel(mode: .video, recents: RecentItemsStore())
            model.load(videoURL: video)
            for _ in 0..<300 where model.isLoading { try await Task.sleep(nanoseconds: 100_000_000) }
            model.addMosaicRange(for: .face)
            await model.seedFacesIfNeeded()
            let duration = CMTimeGetSeconds(try await AVURLAsset(url: video).load(.duration))
            for pass in 1...2 {
                model.seekToLatest(position: 0)
                try await Task.sleep(nanoseconds: 1_500_000_000)
                var last = -1.0
                model.previewController?.geometryProbe = { time, faces, meshes in
                    guard time > last else { return }
                    last = time
                    rows.append("\(flag ? "on" : "off"),\(pass),\(String(format: "%.3f", time)),"
                        + Self.bounds(faces, meshes) + ",\(faces.count),\(meshes.count)")
                }
                model.togglePlayback()
                try await Task.sleep(nanoseconds: UInt64((duration + 1.5) * 1_000_000_000))
                model.previewController?.geometryProbe = nil
                if model.isPlaying { model.togglePlayback() }
            }
        }
        try rows.joined(separator: "\n").write(to: out.appendingPathComponent("jitter.csv"),
                                               atomically: true, encoding: .utf8)
    }

    /// 描いた図形全体の外枠（正規化座標）。何も描かなければ空欄。
    private static func bounds(_ faces: [FaceLandmarkSet], _ meshes: [ProfileMeshFrame]) -> String {
        var rect = faces.reduce(CGRect.null) { $0.union($1.boundingBox) }
        for mesh in meshes {
            for point in mesh.posedUV {
                rect = rect.union(CGRect(x: CGFloat(point.x), y: CGFloat(point.y), width: 0, height: 0))
            }
        }
        guard !rect.isNull else { return ",,," }
        return String(format: "%.4f,%.4f,%.4f,%.4f", rect.minX, rect.minY, rect.maxX, rect.maxY)
    }
}
