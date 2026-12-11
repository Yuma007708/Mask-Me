import Foundation

#if canImport(CoreML) && canImport(CoreGraphics)
import CoreML
import CoreGraphics
import CoreVideo
import simd

/// 顔検出枠から 3DDFA_V2（Core ML 版）で 78 点を当てはめる。
///
/// 手順は参照実装と同じ: 枠 → ROI → 120×120 に切り出し → ネット → 62 パラメータ → 78 点。
/// 1 回目の点から ROI を取り直してもう一度当てはめる（2 段）。前フレームの点があればそこから ROI を作る。
///
/// 注意（実測で確認済み）: この Core ML 版は、画像入力の第 1 チャンネルに **B** を期待する
/// （元の TFLite 版へ OpenCV の BGR 配列をそのまま渡していたため）。R と B を入れ替えて渡す。
public final class TDDFAFitter {
    private let model: MLModel
    private let basis: TDDFABasis
    private let inputName: String
    private let outputName: String
    private static let side = 120

    /// - Parameters:
    ///   - modelURL: `.mlpackage` または コンパイル済み `.mlmodelc`。
    ///   - basis: 基底と統計。
    public init(modelURL: URL, basis: TDDFABasis) throws {
        let compiled = modelURL.pathExtension == "mlmodelc"
            ? modelURL : try MLModel.compileModel(at: modelURL)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        self.model = try MLModel(contentsOf: compiled, configuration: configuration)
        self.basis = basis
        guard let input = model.modelDescription.inputDescriptionsByName.keys.first,
              let output = model.modelDescription.outputDescriptionsByName.keys.first else {
            throw TDDFAError.modelUnavailable
        }
        self.inputName = input
        self.outputName = output
    }

    /// 画像（左上原点、px）上の顔枠 `[left, top, right, bottom]` から 78 点（画像 px）を返す。
    /// `previous` があればそこから ROI を作る（追従）。
    public func fit(image: CGImage, box: [Float], previous: [SIMD3<Float>]? = nil) throws -> [SIMD3<Float>] {
        let first = previous.map(TDDFABasis.roi(fromPoints:)) ?? TDDFABasis.roi(fromBox: box)
        let pass1 = try fitOnce(image: image, roi: first)
        return try fitOnce(image: image, roi: TDDFABasis.roi(fromPoints: pass1))
    }

    private func fitOnce(image: CGImage, roi: [Float]) throws -> [SIMD3<Float>] {
        let buffer = try Self.crop(image: image, roi: roi)
        let provider = try MLDictionaryFeatureProvider(
            dictionary: [inputName: MLFeatureValue(pixelBuffer: buffer)])
        let out = try model.prediction(from: provider)
        guard let array = out.featureValue(for: outputName)?.multiArrayValue,
              array.count == TDDFABasis.parameterCount else { throw TDDFAError.invalidOutput }
        let raw = (0..<array.count).map { array[$0].floatValue }
        return try basis.imagePoints(rawOutput: raw, roi: roi)
    }

    /// ROI を 120×120 に切り出す。画像の外へはみ出した部分は黒（参照実装と同じ）。
    private static func crop(image: CGImage, roi: [Float]) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        guard let buffer = pixelBuffer else { throw TDDFAError.imageUnavailable }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(
                data: base, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue) else { throw TDDFAError.imageUnavailable }
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.interpolationQuality = .high
        // ROI（左上原点）を 120×120 の全面へ。CGContext は左下原点なので y を反転して置く。
        let w = CGFloat(roi[2] - roi[0]), h = CGFloat(roi[3] - roi[1])
        guard w > 1, h > 1 else { throw TDDFAError.imageUnavailable }
        let sx = CGFloat(side) / w, sy = CGFloat(side) / h
        let originX = -CGFloat(roi[0]) * sx
        let originY = -(CGFloat(image.height) - CGFloat(roi[3])) * sy
        context.draw(image, in: CGRect(x: originX, y: originY,
                                       width: CGFloat(image.width) * sx, height: CGFloat(image.height) * sy))
        // R と B を入れ替える（モデルの第 1 チャンネルは B）。
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<side {
            for x in 0..<side {
                let i = y * stride + x * 4
                let blue = bytes[i]; bytes[i] = bytes[i + 2]; bytes[i + 2] = blue
            }
        }
        return buffer
    }
}
#endif
