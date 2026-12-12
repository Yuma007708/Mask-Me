import AVFoundation
import MosaicCore
import UIKit
import Vision
import XCTest
@testable import MaskMe

/// **診断**: 素材一式（`MASKME_DIAG_VIDEOS` のフォルダ）で、先行解析の覆いが顔をどれだけ隠すかを測る。
///
/// 正解はアプリとは別の顔検出（Apple Vision）の枠に内接する楕円。手付けではないので、
/// Vision が見つけない顔（真横・後ろ向き・小さい顔）は数に入らない。重ね画像で目視もする。
final class DiagVideoSetTests: XCTestCase {
    @MainActor
    func test_Diag_videoSetCoverage() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["MASKME_DIAG_VIDEOS"].map({ URL(fileURLWithPath: $0) }) else {
            throw XCTSkip("MASKME_DIAG_VIDEOS が未設定")
        }
        let out = URL(fileURLWithPath: try XCTUnwrap(env["MASKME_3DDFA_OUT"]))
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        ProfileMeshFeature.isEnabled = true
        defer { ProfileMeshFeature.isEnabled = false }
        let renderer = try MosaicRenderer(evaluator: TrackingEvaluator(smoothing: 1.0))
        let videos = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "mp4" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var rows = ["video,t,faces,coverage"]
        for video in videos {
            let name = video.deletingPathExtension().lastPathComponent
            let model = MosaicEditorModel(mode: .video, recents: RecentItemsStore())
            model.load(videoURL: video)
            for _ in 0..<600 where model.isLoading { try await Task.sleep(nanoseconds: 100_000_000) }
            model.addMosaicRange(for: .face)
            let started = Date()
            await model.seedFacesIfNeeded()
            for _ in 0..<6000 where model.analysisTask != nil { try await Task.sleep(nanoseconds: 100_000_000) }
            let asset = AVURLAsset(url: video)
            let duration = CMTimeGetSeconds(try await asset.load(.duration))
            print(String(format: "[DIAG] %@ 尺 %.1f 解析 %.1f 秒", name, duration, Date().timeIntervalSince(started)))
            let track = model.analysisTracks.values.first ?? AnalysisTrack()
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            // 既定は近くのキーフレームを返す。解析と同じ時刻の絵で比べる。
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            var sheet: [UIImage] = []
            var time = 0.0
            while time < duration - 0.1 {
                let cg = try generator.copyCGImage(at: CMTime(seconds: time, preferredTimescale: 600),
                                                   actualTime: nil)
                let truth = try Self.visionFaces(cg)
                let frame = track.frame(at: time)
                let covered = try coverage(renderer: renderer, frame: frame, width: cg.width, height: cg.height)
                var worst = 1.0
                for box in truth {
                    var total = 0, hit = 0
                    for y in max(0, Int(box.minY))..<min(cg.height, Int(box.maxY)) {
                        for x in max(0, Int(box.minX))..<min(cg.width, Int(box.maxX)) {
                            let dx = (Double(x) - box.midX) / (box.width / 2)
                            let dy = (Double(y) - box.midY) / (box.height / 2)
                            guard dx * dx + dy * dy <= 1 else { continue }
                            total += 1
                            if covered[y * cg.width + x] { hit += 1 }
                        }
                    }
                    worst = min(worst, Double(hit) / Double(max(total, 1)))
                }
                rows.append(String(format: "%@,%.1f,%d,%.3f", name, time, truth.count, truth.isEmpty ? -1 : worst))
                if Int((time * 5).rounded()) % 10 == 0 || (!truth.isEmpty && worst < 0.7 && sheet.count < 12) {
                    sheet.append(Self.overlay(cg, truth: truth, covered: covered, label: "\(name) \(time)"))
                }
                time = ((time + 0.2) * 10).rounded() / 10
            }
            try Self.grid(Array(sheet.prefix(12))).write(to: out.appendingPathComponent("\(name).png"))
            try rows.joined(separator: "\n").write(to: out.appendingPathComponent("videoset.csv"),
                                                   atomically: true, encoding: .utf8)
            model.cancelAnalysis()
        }
    }

    private static func visionFaces(_ cg: CGImage) throws -> [CGRect] {
        let request = VNDetectFaceRectanglesRequest()
        #if targetEnvironment(simulator)
        request.usesCPUOnly = true
        #endif
        try VNImageRequestHandler(cgImage: cg).perform([request])
        return (request.results ?? []).filter { $0.confidence > 0.5 }.map {
            let box = $0.boundingBox
            return CGRect(x: box.minX * CGFloat(cg.width), y: (1 - box.maxY) * CGFloat(cg.height),
                          width: box.width * CGFloat(cg.width), height: box.height * CGFloat(cg.height))
        }
    }

    /// 灰色の市松模様に描いて、変わった画素を覆いとする。
    private func coverage(renderer: MosaicRenderer, frame: AnalysisFrame?,
                          width: Int, height: Int) throws -> [Bool] {
        var covered = [Bool](repeating: false, count: width * height)
        guard let frame, !(frame.faces.isEmpty && frame.meshes.isEmpty) else { return covered }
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
            input: input, landmarkSets: frame.faces, additionalPaths: []))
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

    /// 緑＝覆った所、赤枠＝別の顔検出が見つけた顔。
    private static func overlay(_ cg: CGImage, truth: [CGRect], covered: [Bool], label: String) -> UIImage {
        let size = CGSize(width: cg.width, height: cg.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIImage(cgImage: cg).draw(at: .zero)
            UIColor.green.withAlphaComponent(0.45).setFill()
            for y in stride(from: 0, to: cg.height, by: 3) {
                for x in stride(from: 0, to: cg.width, by: 3) where covered[y * cg.width + x] {
                    context.fill(CGRect(x: x, y: y, width: 3, height: 3))
                }
            }
            UIColor.red.setStroke()
            for box in truth { context.cgContext.stroke(box, width: 3) }
            (label as NSString).draw(at: CGPoint(x: 6, y: 6), withAttributes: [
                .font: UIFont.boldSystemFont(ofSize: 26), .foregroundColor: UIColor.yellow])
        }
    }

    private static func grid(_ images: [UIImage]) -> Data {
        let cell = images.first?.size ?? CGSize(width: 1, height: 1)
        let size = CGSize(width: cell.width * 4, height: cell.height * CGFloat((images.count + 3) / 4))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: size.width, height: max(size.height, 1)), format: format)
            .pngData { _ in
                for (index, image) in images.enumerated() {
                    image.draw(at: CGPoint(x: CGFloat(index % 4) * cell.width, y: CGFloat(index / 4) * cell.height))
                }
            }
    }
}
