import MosaicCore
import Vision

/// Apple の顔検出で、478 点の検出が拾えない小さい顔・暗い顔の枠を探す。
///
/// 全画面の 1 枚だけだと胸などを拾わない代わりに小さい顔も拾えないので、分割もかける。
/// 覆いを足すだけに使い、検出キャッシュや人物の見分けには入れない。
enum VisionFaceSupplement {
    /// `cg` の中の顔の枠（左上原点の正規化座標）。
    static func boxes(in cg: CGImage) -> [CGRect] {
        let size = CGSize(width: cg.width, height: cg.height)
        let hits = SupplementFaces.windows.enumerated().flatMap { index, window -> [SupplementFaces.Hit] in
            let pixels = CGRect(x: window.minX * size.width, y: window.minY * size.height,
                                width: window.width * size.width, height: window.height * size.height).integral
            guard let crop = cg.cropping(to: pixels) else { return [] }
            return autoreleasepool {
                let request = VNDetectFaceRectanglesRequest()
                request.revision = VNDetectFaceRectanglesRequestRevision3
                #if targetEnvironment(simulator)
                request.usesCPUOnly = true
                #endif
                try? VNImageRequestHandler(cgImage: crop).perform([request])
                return (request.results ?? []).map { face in
                    let box = face.boundingBox
                    return SupplementFaces.Hit(
                        box: CGRect(x: (pixels.minX + box.minX * pixels.width) / size.width,
                                    y: (pixels.minY + (1 - box.maxY) * pixels.height) / size.height,
                                    width: box.width * pixels.width / size.width,
                                    height: box.height * pixels.height / size.height),
                        confidence: face.confidence, window: index)
                }
            }
        }
        return SupplementFaces.select(hits)
    }
}
