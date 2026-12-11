import XCTest
import Metal
import CoreGraphics
@testable import MosaicCore

/// 動画（連番画像）に、追従つきの 3D 横顔メッシュモザイクを掛けて PNG に出す（目視用）。
/// `MASKME_3DDFA_DIR` / `MASKME_3DDFA_MODEL` / `MASKME_3DDFA_SEQ`（`f00.png`…、`skin00.png`…、`boxes.json`）
/// と出力先 `MASKME_3DDFA_OUT` があるときだけ動く。
final class TDDFASequenceTests: XCTestCase {
    func test_sequence_tracksAcrossTurnToProfile() throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["MASKME_3DDFA_DIR"], let modelPath = env["MASKME_3DDFA_MODEL"],
              let seqPath = env["MASKME_3DDFA_SEQ"], let outPath = env["MASKME_3DDFA_OUT"] else {
            throw XCTSkip("MASKME_3DDFA_* が未設定")
        }
        let basis = try TDDFABasis(directory: URL(fileURLWithPath: dir))
        let fitter = try TDDFAFitter(modelURL: URL(fileURLWithPath: modelPath), basis: basis)
        let template = ProfileMeshTemplate(basis: basis)
        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = try? MosaicRenderer(device: device, params: MosaicParams(block: 40),
                                                 evaluator: TrackingEvaluator(smoothing: 1.0)) else {
            throw XCTSkip("Metal が使えない")
        }
        let seq = URL(fileURLWithPath: seqPath)
        let boxes = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: seq.appendingPathComponent("boxes.json"))) as? [String: Any])
        var tracker = ProfileFaceTracker()
        var drawn = 0
        for n in 0..<51 {
            let name = String(format: "%02d", n)
            let image = try TDDFATestSupport.loadCGImage(seq.appendingPathComponent("f\(name).png"))
            var fit: [SIMD3<Float>]?
            if let box = (boxes[name] as? [Double])?.map({ Float($0) }) {
                fit = try fitter.fit(image: image, box: box, previous: tracker.hint)
            }
            let points = tracker.update(fit: fit)
            let texture = try TDDFATestSupport.texture(from: image, device: device)
            if let points {
                let maskURL = seq.appendingPathComponent("skin\(name).png")
                let mask = FileManager.default.fileExists(atPath: maskURL.path)
                    ? try TDDFATestSupport.grayMask(maskURL) : nil
                let frame = template.frame(points: points, imageSize: SIMD2(image.width, image.height)) { x, y in
                    mask?.contains(x, y) ?? false
                }
                if let frame, renderer.renderProfileMeshes(on: texture, meshes: [frame], waitForCompletion: true) {
                    drawn += 1
                }
            }
            try TDDFATestSupport.writePNG(texture, to: URL(fileURLWithPath: outPath).appendingPathComponent("s\(name).png"))
        }
        print("[3DDFA] 連番 51 枚中、モザイクを描いた枚数 \(drawn)")
        XCTAssertGreaterThanOrEqual(drawn, 28, "検出できた 28 枚（2.3〜5.0 秒）は全部描く")
    }
}
