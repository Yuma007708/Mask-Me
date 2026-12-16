import AVFoundation
import MosaicCore
import UIKit
import XCTest
@testable import MaskMe

/// **診断**: 素材一式（`MASKME_DIAG_VIDEOS` のフォルダ）の指定コマで、先行解析がどこを覆うかを書き出す。
///
/// `MASKME_DIAG_FRAMES` にある `<動画名の先頭8字>_<秒>.jpg` の時刻を見て、覆った画素を白にした
/// PNG を出す。顔の正解は人が別に付け、集計も外で行う。
final class DiagVideoSetTests: XCTestCase {
    @MainActor
    func test_Diag_videoSetCoverage() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["MASKME_DIAG_VIDEOS"], let frames = env["MASKME_DIAG_FRAMES"],
              let output = env["MASKME_3DDFA_OUT"] else {
            throw XCTSkip("MASKME_DIAG_VIDEOS / MASKME_DIAG_FRAMES が未設定")
        }
        let out = Self.url(output)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        ProfileMeshFeature.isEnabled = true
        defer { ProfileMeshFeature.isEnabled = false }
        let renderer = try MosaicRenderer(evaluator: TrackingEvaluator(smoothing: 1.0))
        // 覆いの書き出しが要らない計測（実機の時間測定）ではフォルダが無くてもよい。
        let labeled = ((try? FileManager.default.contentsOfDirectory(atPath: Self.url(frames).path)) ?? [])
            .filter { $0.hasSuffix(".jpg") }
        let videos = try FileManager.default.contentsOfDirectory(atPath: Self.url(folder).path)
            .filter { $0.hasSuffix(".mp4") || $0.hasSuffix(".mov") }.sorted()
        // 1 回目は保存済みの解析結果を使わずに測る。
        AnalysisCache.isEnabled = true
        defer { AnalysisCache.isEnabled = false }
        try? FileManager.default.removeItem(at: AnalysisCache.directory)
        for file in videos {
            let video = Self.url(folder).appendingPathComponent(file)
            let name = String(video.deletingPathExtension().lastPathComponent.prefix(8))
            let model = MosaicEditorModel(mode: .video, recents: RecentItemsStore())
            let opened = Date()
            model.load(videoURL: video)
            for _ in 0..<6000 where model.isLoading { try await Task.sleep(nanoseconds: 10_000_000) }
            let load = Date().timeIntervalSince(opened)
            model.addMosaicRange(for: .face)
            let started = Date()
            await model.seedFacesIfNeeded()
            print(String(format: "[DIAG] %@ 読込 %.2f 秒 / 顔探し %.2f 秒", name, load, Date().timeIntervalSince(started)))
            for _ in 0..<6000 where model.analysisTask != nil { try await Task.sleep(nanoseconds: 100_000_000) }
            let asset = AVURLAsset(url: video)
            let duration = CMTimeGetSeconds(try await asset.load(.duration))
            print(String(format: "[DIAG] %@ 尺 %.1f 解析 %.1f 秒", name, duration, Date().timeIntervalSince(started)))
            print("[DIAG] \(name) 解析コマ \(model.analysisTracks.values.first?.count ?? 0) "
                  + "低電力=\(ProcessInfo.processInfo.isLowPowerModeEnabled) 温度=\(ProcessInfo.processInfo.thermalState.rawValue)")
            try await timing(asset: asset, duration: duration, name: name, model: model)
            let track = model.analysisTracks.values.first ?? AnalysisTrack()
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for label in labeled where label.hasPrefix(name + "_") {
                let time = try XCTUnwrap(Double(label.dropFirst(name.count + 1).dropLast(4)))
                let cg = try generator.copyCGImage(at: CMTime(seconds: time, preferredTimescale: 600),
                                                   actualTime: nil)
                let analyzed = track.frame(at: time)
                let size = CGSize(width: cg.width, height: cg.height)
                let extra = SupplementFaces.uncovered(
                    (track.supplements.boxes(at: time) ?? []).map(SupplementFaces.face), by: analyzed?.faces ?? [])
                    .map { SupplementFaces.path($0, in: size) }
                let covered = try coverage(renderer: renderer, frame: analyzed, extra: extra,
                                           width: cg.width, height: cg.height)
                try Self.png(covered, width: cg.width, height: cg.height)
                    .write(to: out.appendingPathComponent(String(label.dropLast(4)) + ".png"))
            }
            model.cancelAnalysis()
            try await timeReopen(video: video, name: name)
        }
    }

    /// 2 回目（保存した解析結果を使う）の時間。
    @MainActor
    private func timeReopen(video: URL, name: String) async throws {
        let model = MosaicEditorModel(mode: .video, recents: RecentItemsStore())
        model.load(videoURL: video)
        for _ in 0..<6000 where model.isLoading { try await Task.sleep(nanoseconds: 10_000_000) }
        model.addMosaicRange(for: .face)
        let started = Date()
        await model.seedFacesIfNeeded()
        for _ in 0..<6000 where model.analysisTask != nil { try await Task.sleep(nanoseconds: 100_000_000) }
        print(String(format: "[DIAG] %@ 2回目 解析コマ %d を %.1f 秒", name,
                     model.analysisTracks.values.first?.count ?? 0, Date().timeIntervalSince(started)))
        model.cancelAnalysis()
    }

    /// 相対パスはアプリのコンテナ基準（実機には `devicectl` で動画を入れる）。
    private static func url(_ path: String) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path)
            : URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(path)
    }

    /// 1 コマあたりの内訳（復号・478 点・追加の顔検出）。
    @MainActor
    private func timing(asset: AVAsset, duration: Double, name: String, model: MosaicEditorModel) async throws {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: 800, height: 800 * 4)
        let count = 20
        let requests = (0..<count).map { CMTime(seconds: Double($0) / 15, preferredTimescale: 600) }
        var images: [CGImage] = []
        var mark = Date()
        for await decoded in generator.images(for: requests) {
            if let image = try? decoded.image { images.append(image) }
        }
        let decode = Date().timeIntervalSince(mark)
        let scanner = makeFaceLandmarker(forVideo: true, settings: model.detectionSettings)
        _ = scanner.allLandmarks(in: UIImage(cgImage: images[0]), timestampMs: 0)
        mark = Date()
        for (index, image) in images.enumerated() {
            _ = scanner.allLandmarks(in: UIImage(cgImage: image), timestampMs: 100 + index * 66)
        }
        let mesh = Date().timeIntervalSince(mark)
        _ = VisionFaceSupplement.boxes(in: images[0])
        mark = Date()
        for image in images { _ = VisionFaceSupplement.boxes(in: image) }
        let vision = Date().timeIntervalSince(mark)
        let faces = scanner.allLandmarks(in: UIImage(cgImage: images[0]), timestampMs: 5000)
        mark = Date()
        for image in images {
            _ = MosaicEditorModel.profileMeshes(scanner: scanner, image: UIImage(cgImage: image),
                                                faces: faces, unselected: [])
        }
        print(String(format: "[DIAG] %@ 1コマ: 横顔3D %.0fms", name, Date().timeIntervalSince(mark) * 50))
        let per = 1000 / Double(images.count)
        print(String(format: "[DIAG] %@ 1コマ: 復号 %.0fms / 478点 %.0fms / 追加検出 %.0fms (%dx%d)",
                     name, decode * per, mesh * per, vision * per, images[0].width, images[0].height))
    }

    /// 灰色の乱れた絵に描いて、変わった画素を覆いとする。
    private func coverage(renderer: MosaicRenderer, frame: AnalysisFrame?, extra: [FaceMaskBuilder.RegionPath],
                          width: Int, height: Int) throws -> [Bool] {
        var covered = [Bool](repeating: false, count: width * height)
        guard let frame, !(frame.faces.isEmpty && frame.meshes.isEmpty && extra.isEmpty) else { return covered }
        var noise = [UInt8](repeating: 255, count: width * height * 4)
        var seed: UInt32 = 1
        for index in noise.indices where index % 4 != 3 {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            noise[index] = UInt8(truncatingIfNeeded: seed >> 24)
        }
        let image = try XCTUnwrap(CGDataProvider(data: Data(noise) as CFData).flatMap {
            CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: $0, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        })
        let input = try MetalTextureUtilities.texture(from: image, device: renderer.device)
        let result = try XCTUnwrap(renderer.renderToNewTexture(
            input: input, landmarkSets: frame.faces, additionalPaths: extra))
        renderer.renderProfileMeshes(on: result.texture, meshes: frame.meshes, waitForCompletion: true)
        let drawn = Self.rgba(try XCTUnwrap(MetalTextureUtilities.cgImage(from: result.texture)))
        let original = Self.rgba(image)
        for index in covered.indices {
            let base = index * 4
            covered[index] = (0..<3).reduce(0) { $0 + abs(Int(drawn[base + $1]) - Int(original[base + $1])) } > 12
        }
        return covered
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

    private static func png(_ covered: [Bool], width: Int, height: Int) throws -> Data {
        let gray = Data(covered.map { $0 ? 255 : 0 })
        let cg = try XCTUnwrap(CGDataProvider(data: gray as CFData).flatMap {
            CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                    provider: $0, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        })
        return try XCTUnwrap(UIImage(cgImage: cg).pngData())
    }
}
