import XCTest
import Metal
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 3DDFA の検証テストが共有する、画像・テクスチャ・PNG の入出力。
/// 8 ビットのグレー画像（肌マスクなど）。
struct GrayMask {
    let bytes: [UInt8]
    let width: Int
    let height: Int

    func contains(_ x: Int, _ y: Int) -> Bool {
        x >= 0 && y >= 0 && x < width && y < height && bytes[y * width + x] > 127
    }
}

enum TDDFATestSupport {
    static func loadCGImage(_ url: URL) throws -> CGImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw XCTSkip("画像を読めない: \(url.path)") }
        return image
    }

    static func texture(from image: CGImage, device: MTLDevice) throws -> MTLTexture {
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

    static func writePNG(_ tex: MTLTexture, to url: URL) throws {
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

    /// 8 ビットのグレー画像（肌マスクなど）を読む。
    static func grayMask(_ url: URL) throws -> GrayMask {
        let mask = try loadCGImage(url)
        let (w, h) = (mask.width, mask.height)
        var gray = [UInt8](repeating: 0, count: w * h)
        let ctx = CGContext(data: &gray, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.draw(mask, in: CGRect(x: 0, y: 0, width: w, height: h))
        return GrayMask(bytes: gray, width: w, height: h)
    }
}
