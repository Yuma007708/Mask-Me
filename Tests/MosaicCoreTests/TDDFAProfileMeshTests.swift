import XCTest
import Metal
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import MosaicCore

/// 3DDFA 当てはめ（62 パラメータ → 78 点）と、その 78 点メッシュを既存レンダラーへ通す結線の検証。
///
/// 基底・モデルは公開リポジトリに置かないため、環境変数 `MASKME_3DDFA_DIR`
/// （`tddfa_*.bin` と `3DDFA_V2.mlpackage` を置いたフォルダ）があるときだけ動く。無ければスキップ。
final class TDDFAProfileMeshTests: XCTestCase {
    private func basisDirectory() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["MASKME_3DDFA_DIR"] else {
            throw XCTSkip("MASKME_3DDFA_DIR が未設定（3DDFA の基底・モデルは公開リポジトリに無い）")
        }
        return URL(fileURLWithPath: path)
    }

    /// 参照実装（Python）で同じ生出力から計算した値。`face_a_01.jpg`（枠 630,100,905,440）の 1 段目。
    private let goldenRaw: [Float] = [
        0.34427187, 2.1537602, 0.024322692, -0.05355524, -1.1100423, -3.8137131, 1.1250521, -0.9552784,
        0.00085311272, -0.88303220, 0.54290915, 2.8859551e-05, 0.42543736, -0.11237298, -0.28053746,
        -0.040647026, 0.35951769, 0.23423184, -0.41637647, 0.10933376, -0.40305865, -0.014809124,
        0.025831839, 0.36845216, 0.097392529, -0.37290794, -0.11649264, 0.26226726, 0.10597950,
        0.14019853, 0.16112189, 0.32825831, 0.16943905, 0.019219603, -0.085493021, -0.32490104,
        0.19034861, -0.26827788, -0.091409020, 0.087386683, -0.039931864, 0.075089827, 0.00076907402,
        -0.11438943, 0.089038424, -0.17436710, -0.12757395, 0.085827254, -0.070493616, 0.14739069,
        -0.18002951, 0.14813022, -1.0643286, -0.30121464, -0.26132882, 1.0308332, 0.42920721,
        0.10223467, -0.21318263, -0.92999703, -0.088310614, -0.034682065
    ]

    func test_imagePoints_matchPythonReference() throws {
        let basis = try TDDFABasis(directory: try basisDirectory())
        let roi: [Float] = [525.0, 70.55, 1010.0, 555.55]
        let pts = try basis.imagePoints(rawOutput: goldenRaw, roi: roi)
        XCTAssertEqual(pts.count, TDDFABasis.meshPointCount)
        let indices = [0, 16, 30, 36, 45, 67, 68, 77]
        let x: [Float] = [648.1379, 889.2378, 758.8575, 704.3334, 848.8026, 715.4514, 713.784, 903.0375]
        let y: [Float] = [209.715, 290.1986, 274.2691, 202.3812, 250.8591, 345.9147, 108.5748, 171.3993]
        let z: [Float] = [-59.3372, -59.3096, -8.2152, -29.4982, -29.4832, -17.7944, -54.0298, -54.0436]
        for (k, i) in indices.enumerated() {
            XCTAssertEqual(pts[i].x, x[k], accuracy: 0.02, "x[\(i)]")
            XCTAssertEqual(pts[i].y, y[k], accuracy: 0.02, "y[\(i)]")
            XCTAssertEqual(pts[i].z, z[k], accuracy: 0.02, "z[\(i)]")
        }
    }

    func test_canonicalUV_matchesPythonReference() throws {
        let basis = try TDDFABasis(directory: try basisDirectory())
        let uv = basis.canonicalUV()
        let indices = [0, 16, 30, 36, 45, 67, 68, 77]
        let u: [Float] = [0.0, 1.0, 0.50273, 0.20565, 0.79589, 0.4522, 0.10998, 0.89169]
        let v: [Float] = [0.40125, 0.40157, 0.5527, 0.35901, 0.35966, 0.73783, 0.05045, 0.04956]
        for (k, i) in indices.enumerated() {
            XCTAssertEqual(uv[i].x, u[k], accuracy: 1e-4)
            XCTAssertEqual(uv[i].y, v[k], accuracy: 1e-4)
        }
        // 点を全部使う三角形分割（Python の scipy は 131 枚）。
        let tris = basis.canonicalTriangles()
        XCTAssertEqual(tris.count % 3, 0)
        XCTAssertLessThanOrEqual(abs(tris.count / 3 - 131), 2)
    }

    func test_roiFromBox_matchesPythonReference() {
        let roi = TDDFABasis.roi(fromBox: [630, 100, 905, 440])
        let expected: [Float] = [525.0, 70.55, 1010.0, 555.55]
        for (a, b) in zip(roi, expected) { XCTAssertEqual(a, b, accuracy: 0.01) }
    }

    // MARK: - 端から端まで（Core ML → 78 点メッシュ → 既存レンダラー）

    private func loadCGImage(_ url: URL) throws -> CGImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw XCTSkip("画像を読めない: \(url.path)") }
        return image
    }

    private func texture(from image: CGImage, device: MTLDevice) throws -> MTLTexture {
        let (w, h) = (image.width, image.height)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let context = CGContext(
            data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        let tex = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: w * 4)
        return tex
    }

    private func writePNG(_ tex: MTLTexture, to url: URL) throws {
        let (w, h) = (tex.width, tex.height)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        tex.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let context = bytes.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        }
        let image = try XCTUnwrap(context?.makeImage())
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func rimCells(
        frames: URL, name: String, posed: [SIMD2<Float>], visible: [UInt16],
        canonical: [SIMD2<Float>], image: CGImage
    ) throws -> ProfileRimExtension.Cells? {
        let url = frames.appendingPathComponent("skin_\(name).png")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let mask = try loadCGImage(url)
        let (w, h) = (mask.width, mask.height)
        var gray = [UInt8](repeating: 0, count: w * h)
        let ctx = CGContext(data: &gray, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.draw(mask, in: CGRect(x: 0, y: 0, width: w, height: h))
        let ys = posed[0..<68].map { $0.y }
        return ProfileRimExtension.cells(
            posed: posed, visibleTriangles: visible, canonical: canonical,
            faceHeight: (ys.max() ?? 0) - (ys.min() ?? 0),
            imageSize: SIMD2(image.width, image.height),
            isSkin: { x, y in x >= 0 && y >= 0 && x < w && y < h && gray[y * w + x] > 127 })
    }

    /// 横顔を含む静止画へ、3DDFA 78 点メッシュのモザイクを実際に掛けて PNG に出す（目視用）。
    /// `MASKME_3DDFA_MODEL`（.mlpackage）と `MASKME_3DDFA_FRAMES`（`gold.json` と `f_*.png` のあるフォルダ）が要る。
    func test_endToEnd_rendersProfileMosaic() throws {
        let env = ProcessInfo.processInfo.environment
        guard let modelPath = env["MASKME_3DDFA_MODEL"], let framesPath = env["MASKME_3DDFA_FRAMES"] else {
            throw XCTSkip("MASKME_3DDFA_MODEL / MASKME_3DDFA_FRAMES が未設定")
        }
        let basis = try TDDFABasis(directory: try basisDirectory())
        let fitter = try TDDFAFitter(modelURL: URL(fileURLWithPath: modelPath), basis: basis)
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = loadMosaicShaderLibrary(device: device) else { throw XCTSkip("Metal が使えない") }
        let renderer = try FaceMeshMosaicRenderer(device: device, library: library, commandQueue: queue)

        let frames = URL(fileURLWithPath: framesPath)
        let gold = try JSONSerialization.jsonObject(with: Data(contentsOf: frames.appendingPathComponent("gold.json")))
        let entries = try XCTUnwrap((gold as? [String: Any])?["gold"] as? [String: [String: Any]])
        let canonical = basis.canonicalUV()
        let canonicalTriangles = basis.canonicalTriangles()

        for (name, entry) in entries.sorted(by: { $0.key < $1.key }) {
            let box = (entry["box"] as? [Double] ?? []).map { Float($0) }
            let pyPts = (entry["pts"] as? [[Double]] ?? [])   // [3][78]
            let image = try loadCGImage(frames.appendingPathComponent("f_\(name).png"))
            let pts = try fitter.fit(image: image, box: box)
            XCTAssertEqual(pts.count, 78)

            // Python の当てはめとの差（px）。リサンプリングの差程度に収まること。
            if pyPts.count == 3 {
                var worst: Float = 0
                for i in 0..<78 {
                    worst = max(worst, hypot(pts[i].x - Float(pyPts[0][i]), pts[i].y - Float(pyPts[1][i])))
                }
                print("[3DDFA] \(name) Pythonとの最大差 \(worst) px")
                // 後ろ向きに近い誤検出枠（2.3 秒）はネットの出力が不安定で差が大きい。
                XCTAssertLessThan(worst, 25, "\(name)")
            }

            let size = SIMD2<Float>(Float(image.width), Float(image.height))
            let xy = pts.map { SIMD2($0.x, $0.y) }
            let posed = ProfileMeshGeometry.scaled(xy, by: 1.07, centerPointCount: TDDFABasis.landmarkCount)
            let visible = ProfileMeshGeometry.visibleTriangles(
                triangles: canonicalTriangles, canonical: canonical, posed: posed)
            print("[3DDFA] \(name) 三角形 \(visible.count / 3)/\(canonicalTriangles.count / 3)")

            let input = try texture(from: image, device: device)
            let output = try texture(from: image, device: device)
            var geometry = ProfileMeshFrame(
                frontalUV: canonical, posedUV: posed.map { $0 / size }, triangles: visible)
            // 肌領域があれば、真横ではみ出す鼻先・唇の補いを足す。
            let rim = try rimCells(
                frames: frames, name: name, posed: posed, visible: visible,
                canonical: canonical, image: image)
            if let rim {
                geometry = ProfileMeshFrame(
                    frontalUV: canonical + rim.frontal, posedUV: (posed + rim.posed).map { $0 / size },
                    triangles: visible + rim.triangles)
                print("[3DDFA] \(name) 補いセル \(rim.cellCount)")
            }
            XCTAssertTrue(renderer.render(
                input: input, output: output, geometry: geometry, block: 40, waitForCompletion: true))
            if let dir = env["MASKME_3DDFA_OUT"] {
                try writePNG(output, to: URL(fileURLWithPath: dir).appendingPathComponent("sw_\(name).png"))
            }
        }
    }
}
