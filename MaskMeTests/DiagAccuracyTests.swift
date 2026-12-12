import AVFoundation
import MosaicCore
import UIKit
import XCTest
@testable import MaskMe

/// **診断（精度の物差し）**: 顔がモザイクの外に出ている割合を、再生・停止・書き出しの 3 経路で測る。
///
/// - 正解: 素のコマを肌判定（selfie multiclass の「顔の肌」）にかけた画素。**手付けではない**ので、
///   肌判定が取りこぼした分は数えられない。
/// - 覆い: 実際に描いた図形をノイズ画像へ描き直し、変わった画素（絵柄に左右されない）。
///
/// 結果は `accuracy.csv`（経路, 秒, 顔の画素数, はみ出し率, 余分率）と、重ね画像。
/// `TEST_RUNNER_MASKME_DIAG_PREVIEW=1` のときだけ走る。
final class DiagAccuracyTests: XCTestCase {
    private typealias Geometry = (faces: [FaceLandmarkSet], meshes: [ProfileMeshFrame])

    private static let size = (width: 360, height: 640)

    @MainActor
    func test_Diag_faceCoverageAccuracy() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MASKME_DIAG_PREVIEW"] == "1" else { throw XCTSkip("MASKME_DIAG_PREVIEW が未設定") }
        let docs = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let draft = (try? FileManager.default.contentsOfDirectory(
            at: docs.appendingPathComponent("Drafts"), includingPropertiesForKeys: nil))?
            .first { $0.pathExtension == "mov" }
        let video = try XCTUnwrap(env["MASKME_3DDFA_VIDEO"].map { URL(fileURLWithPath: $0) } ?? draft)
        let out = env["MASKME_3DDFA_OUT"].map { URL(fileURLWithPath: $0) } ?? docs.appendingPathComponent("DiagOut")
        let frames = out.appendingPathComponent("accuracy")
        try? FileManager.default.removeItem(at: frames)
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        ProfileMeshFeature.isEnabled = true
        defer { ProfileMeshFeature.isEnabled = false }

        let asset = AVURLAsset(url: video)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        let times = stride(from: 0.0, to: duration - 0.05, by: 0.1).map { ($0 * 10).rounded() / 10 }
        var measured: [(String, [Double: Geometry])] = []
        measured.append(("play", try await previewGeometry(video: video, duration: duration, times: times,
                                                           playing: true)))
        measured.append(("pause", try await previewGeometry(video: video, duration: duration, times: times,
                                                            playing: false)))
        measured.append(("export", try await exportGeometry(video: video, duration: duration, times: times)))

        let scanner = try MediaPipeFaceLandmarkerAdapter(
            modelPath: try XCTUnwrap(FixtureLoader.modelPath()), runningMode: .image)
        let renderer = try MosaicRenderer(evaluator: TrackingEvaluator(smoothing: 1.0))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: Self.size.width, height: Self.size.height)
        var rows = ["path,t,face,exposed,excess"]
        for time in times {
            let cg = try generator.copyCGImage(at: CMTime(seconds: time, preferredTimescale: 600), actualTime: nil)
            // この検証動画は顔が常に上寄り。顔まわりを正方形で切って肌判定にかける。
            let mask = try XCTUnwrap(scanner.profileSkinMask(
                in: UIImage(cgImage: cg), around: CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.3)),
                "肌判定の資材が無い")
            var face = [Bool](repeating: false, count: cg.width * cg.height)
            for y in 0..<cg.height {
                for x in 0..<cg.width { face[y * cg.width + x] = mask.contains(x, y) }
            }
            for (name, geometry) in measured {
                let covered = try coverage(renderer: renderer, geometry: geometry[time],
                                           width: cg.width, height: cg.height)
                let total = face.filter { $0 }.count
                var exposed = 0, excess = 0
                for index in face.indices {
                    if face[index] && !covered[index] { exposed += 1 }
                    if !face[index] && covered[index] { excess += 1 }
                }
                let base = Double(max(total, 1))
                rows.append(String(format: "%@,%.1f,%d,%.3f,%.3f", name, time, total,
                                   Double(exposed) / base, Double(excess) / base))
                try overlay(cg, face: face, covered: covered)
                    .write(to: frames.appendingPathComponent(String(format: "%@_%.1f.png", name, time)))
            }
        }
        try rows.joined(separator: "\n").write(to: out.appendingPathComponent("accuracy.csv"),
                                               atomically: true, encoding: .utf8)
    }

    @MainActor
    private func previewGeometry(video: URL, duration: Double, times: [Double],
                                 playing: Bool) async throws -> [Double: Geometry] {
        let model = MosaicEditorModel(mode: .video, recents: RecentItemsStore())
        model.load(videoURL: video)
        for _ in 0..<300 where model.isLoading { try await Task.sleep(nanoseconds: 100_000_000) }
        model.addMosaicRange(for: .face)
        await model.seedFacesIfNeeded()
        let started = Date()
        for _ in 0..<1200 where model.analysisTask != nil { try await Task.sleep(nanoseconds: 100_000_000) }
        print(String(format: "[DIAG] 解析の待ち %.1f 秒, コマ数 %d", Date().timeIntervalSince(started),
                     model.analysisTracks.values.reduce(0) { $0 + $1.count }))
        var samples: [(Double, Geometry)] = []
        model.previewController?.geometryProbe = { time, faces, meshes in
            samples.append((time, (faces, meshes)))
        }
        var result: [Double: Geometry] = [:]
        if playing {
            model.seekToLatest(position: 0)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            samples = []
            model.togglePlayback()
            try await Task.sleep(nanoseconds: UInt64((duration + 1.0) * 1_000_000_000))
            if model.isPlaying { model.togglePlayback() }
            print("[DIAG] 再生中の描画 \(samples.count) 回, 時刻 \(samples.first?.0 ?? -1)〜\(samples.map(\.0).max() ?? -1)")
            // その時刻に画面へ出ていた図形＝その時刻以前で最後に描いたもの。
            // 再生の後に先頭へ戻る描画が混ざるので、並び順ではなく時刻が最も近いものを取る。
            for time in times {
                result[time] = samples.filter { $0.0 <= time + 0.02 && $0.0 > time - 0.5 }
                    .max { $0.0 < $1.0 }?.1
            }
        } else {
            for time in times {
                model.seekToLatest(position: time / duration)
                try await Task.sleep(nanoseconds: 900_000_000)
                result[time] = samples.last?.1
            }
        }
        model.previewController?.geometryProbe = nil
        return result
    }

    private func exportGeometry(video: URL, duration: Double,
                                times: [Double]) async throws -> [Double: Geometry] {
        let asset = AVURLAsset(url: video)
        let sourceID = UUID()
        let clips = [TimelineClip(sourceID: sourceID, sourceStart: 0, sourceEnd: duration)]
        let composition = try await TimelineCompositionBuilder()
            .build(clips: clips, sources: [sourceID: asset], isPro: true).composition
        let exporter = VideoMosaicExporter(
            renderer: try MosaicRenderer(evaluator: TrackingEvaluator(smoothing: 1.0)),
            landmarker: try MediaPipeFaceLandmarkerAdapter(
                modelPath: try XCTUnwrap(FixtureLoader.modelPath()), runningMode: .video))
        var samples: [(Double, Geometry)] = []
        VideoMosaicExporter.geometryProbe = { time, faces, meshes in samples.append((time, (faces, meshes))) }
        defer { VideoMosaicExporter.geometryProbe = nil }
        let url = try await exporter.export(
            asset: composition, mapping: TimelineMapping(clips: clips),
            applyRanges: [MosaicApplyRange(clipID: clips[0].id, sourceID: sourceID,
                                           sourceStart: 0, sourceEnd: duration)]) { _ in }
        try? FileManager.default.removeItem(at: url)
        var result: [Double: Geometry] = [:]
        for time in times {
            result[time] = samples.min { abs($0.0 - time) < abs($1.0 - time) }?.1
        }
        return result
    }

    /// 図形をノイズ画像へ描いて、変わった画素を覆いとする。
    private func coverage(renderer: MosaicRenderer, geometry: Geometry?,
                          width: Int, height: Int) throws -> [Bool] {
        var covered = [Bool](repeating: false, count: width * height)
        guard let geometry, !(geometry.faces.isEmpty && geometry.meshes.isEmpty) else { return covered }
        var generator = SystemRandomNumberGenerator()
        var noise = [UInt8](repeating: 255, count: width * height * 4)
        for index in noise.indices where index % 4 != 3 { noise[index] = UInt8.random(in: 0...255, using: &generator) }
        let image = try XCTUnwrap(Self.image(noise, width: width, height: height))
        let input = try MetalTextureUtilities.texture(from: image, device: renderer.device)
        let result = try XCTUnwrap(renderer.renderToNewTexture(
            input: input, landmarkSets: geometry.faces, additionalPaths: []))
        renderer.renderProfileMeshes(on: result.texture, meshes: geometry.meshes, waitForCompletion: true)
        let drawn = Self.rgba(try XCTUnwrap(MetalTextureUtilities.cgImage(from: result.texture)))
        let original = Self.rgba(image)
        for index in covered.indices {
            let base = index * 4
            let delta = (0..<3).reduce(0) { $0 + abs(Int(drawn[base + $1]) - Int(original[base + $1])) }
            covered[index] = delta > 12
        }
        return covered
    }

    /// 赤＝出ている顔、緑＝覆えた顔、青＝顔でないのに覆った所。
    private func overlay(_ cg: CGImage, face: [Bool], covered: [Bool]) throws -> Data {
        var pixels = Self.rgba(cg)
        for index in face.indices where face[index] || covered[index] {
            let tint: [Int] = face[index] ? (covered[index] ? [0, 255, 0] : [255, 0, 0]) : [0, 80, 255]
            for channel in 0..<3 {
                pixels[index * 4 + channel] = UInt8((Int(pixels[index * 4 + channel]) + tint[channel]) / 2)
            }
        }
        let image = try XCTUnwrap(Self.image(pixels, width: cg.width, height: cg.height))
        return try XCTUnwrap(UIImage(cgImage: image).pngData())
    }

    private static func rgba(_ cg: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height,
                                    bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        }
        return pixels
    }

    private static func image(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        CGDataProvider(data: Data(pixels) as CFData).flatMap {
            CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: $0, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
    }
}
