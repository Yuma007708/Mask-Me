import Foundation
import simd

/// 3DDFA_V2（軽量版）の出力 62 パラメータ → 画像上の 78 点（68 点＋額の補助 10 点）への変換。
///
/// ニューラルネット本体（Core ML）には依存しない**純計算**。基底（平均顔・形状・表情）と
/// パラメータの平均／標準偏差は、モデルと一緒に配布される小さなバイナリを読み込む。
/// 参照実装（Python）と同じ式で、数値を突き合わせて検証する。
public struct TDDFABasis: Sendable {
    public static let parameterCount = 62
    public static let landmarkCount = 68
    /// 額の補助点を足した後の点数。
    public static let meshPointCount = 78
    /// 眉の 10 点（68 点の添字）。額の補助点はこの上方へ作る。
    static let browIndices = Array(17...26)
    static let chinIndex = 8

    let mean: [Float]      // 62
    let std: [Float]       // 62
    let uBase: [Float]     // 204 = 68 点 × xyz
    let shape: [Float]     // 204 × 40（行優先）
    let expression: [Float]  // 204 × 10（行優先）

    public init(mean: [Float], std: [Float], uBase: [Float], shape: [Float], expression: [Float]) throws {
        guard mean.count == Self.parameterCount, std.count == Self.parameterCount,
              uBase.count == Self.landmarkCount * 3,
              shape.count == Self.landmarkCount * 3 * 40,
              expression.count == Self.landmarkCount * 3 * 10 else {
            throw TDDFAError.invalidBasis
        }
        self.mean = mean; self.std = std; self.uBase = uBase
        self.shape = shape; self.expression = expression
    }

    /// `tddfa_param_mean.bin` などが入ったディレクトリから読む（float32 リトルエンディアン）。
    public init(directory: URL) throws {
        func load(_ name: String) throws -> [Float] {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            guard data.count % 4 == 0 else { throw TDDFAError.invalidBasis }
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        try self.init(
            mean: load("tddfa_param_mean.bin"), std: load("tddfa_param_std.bin"),
            uBase: load("tddfa_u_base.bin"), shape: load("tddfa_w_shp_base.bin"),
            expression: load("tddfa_w_exp_base.bin"))
    }

    /// 眉の上へ額の補助点を足す（メッシュが額の生え際まで届くように）。モデル空間は y が上。
    static func extend(_ v: [SIMD3<Float>]) -> [SIMD3<Float>] {
        let browY = browIndices.map { v[$0].y }.reduce(0, +) / Float(browIndices.count)
        let up = browY - v[chinIndex].y   // あご→眉の高さ
        let extra = browIndices.map { i -> SIMD3<Float> in
            var p = v[i]; p.y += 0.30 * up; p.z -= 0.30 * up; return p
        }
        return v + extra
    }

    /// 平均顔（正面・無表情）の 78 点。メッシュの正面形状（キャノニカル）の元になる。
    func meanFace() -> [SIMD3<Float>] {
        Self.extend((0..<Self.landmarkCount).map { SIMD3(uBase[$0 * 3], uBase[$0 * 3 + 1], uBase[$0 * 3 + 2]) })
    }

    /// 正面キャノニカルの UV（0…1、y は画像向きで下が大）。
    public func canonicalUV() -> [SIMD2<Float>] {
        let v = meanFace()
        let xs = v.map { $0.x }, ys = v.map { -$0.y }
        let (x0, x1) = (xs.min()!, xs.max()!), (y0, y1) = (ys.min()!, ys.max()!)
        return zip(xs, ys).map { SIMD2(($0 - x0) / (x1 - x0), ($1 - y0) / (y1 - y0)) }
    }

    /// 正面キャノニカル UV を Delaunay 三角形分割した三角形（一度だけ作ればよい）。
    public func canonicalTriangles() -> [UInt16] {
        ProfileMeshGeometry.delaunay(canonicalUV())
    }

    /// 生のネット出力（62 要素）を、ROI（`[left, top, right, bottom]`、画像 px）基準の
    /// 画像座標 78 点へ変換する。z はモデル空間のまま（向きの判定には使わない）。
    public func imagePoints(rawOutput raw: [Float], roi: [Float]) throws -> [SIMD3<Float>] {
        guard raw.count == Self.parameterCount, roi.count == 4 else { throw TDDFAError.invalidOutput }
        let p = (0..<Self.parameterCount).map { raw[$0] * std[$0] + mean[$0] }
        // p[0..<12] = 3×4 の [R | offset]（行優先）
        let rot = (0..<3).map { r in SIMD3<Float>(p[r * 4], p[r * 4 + 1], p[r * 4 + 2]) }
        let off = SIMD3<Float>(p[3], p[7], p[11])
        var base = [SIMD3<Float>](repeating: .zero, count: Self.landmarkCount)
        for i in 0..<Self.landmarkCount {
            for c in 0..<3 {
                let row = i * 3 + c
                var value = uBase[row]
                for k in 0..<40 { value += shape[row * 40 + k] * p[12 + k] }
                for k in 0..<10 { value += expression[row * 10 + k] * p[52 + k] }
                base[i][c] = value
            }
        }
        let (sx, sy, ex, ey) = (roi[0], roi[1], roi[2], roi[3])
        return Self.extend(base).map { v in
            let x = simd_dot(rot[0], v) + off.x
            let y = 121 - (simd_dot(rot[1], v) + off.y)
            let z = simd_dot(rot[2], v) + off.z
            return SIMD3((x - 1) * (ex - sx) / 120 + sx, (y - 1) * (ey - sy) / 120 + sy, z)
        }
    }

    /// 顔検出枠 `[left, top, right, bottom]` から最初の ROI を作る。
    public static func roi(fromBox b: [Float]) -> [Float] {
        let (l, t, r, bm) = (b[0], b[1], b[2], b[3])
        let old = (r - l + bm - t) / 2
        let cx = r - (r - l) / 2
        let cy = bm - (bm - t) / 2 + old * 0.14
        let s = Float(Int(old * 1.58))
        return [cx - s / 2, cy - s / 2, cx + s / 2, cy + s / 2]
    }

    /// 前回の 78 点から次の ROI を作る（当てはめ結果で ROI を取り直す 2 段目と、追従に使う）。
    public static func roi(fromPoints pts: [SIMD3<Float>]) -> [Float] {
        let xs = pts.map { $0.x }, ys = pts.map { $0.y }
        let (x0, x1, y0, y1) = (xs.min()!, xs.max()!, ys.min()!, ys.max()!)
        let c = SIMD2((x0 + x1) / 2, (y0 + y1) / 2)
        let rad = max(x1 - x0, y1 - y0) / 2
        let ll: Float = 2 * rad * Float(2).squareRoot()
        return [c.x - ll / 2, c.y - ll / 2, c.x + ll / 2, c.y + ll / 2]
    }
}

public enum TDDFAError: Error, Equatable {
    case invalidBasis
    case invalidOutput
    case modelUnavailable
    case imageUnavailable
}
