import Foundation
import simd

/// 横顔でメッシュが覆わない顔の縁（真横の鼻先・唇）を補う。
///
/// 3DDFA の 68 点メッシュは顔の輪郭の少し内側までしか届かず、真横では鼻先・唇が
/// メッシュの外へ出る（プライバシー上、素通しは許されない）。そこで、**肌領域**
/// （顔の肌のセグメンテーション。耳・髪は含まない）のうち、メッシュのすぐ外にある
/// 画素へ、**最も近いメッシュ上の点の正面 UV を借りて**同じブロックに塗る。
///
/// 描画は既存のレンダラーに任せるため、補う画素は**小さな四角（セル）**に分け、
/// セルごとに借りた UV を 4 頂点とも同じ値にした三角形として返す。
/// 正面化の段では面積 0 の三角形になり何も書かず（＝ブロック平均には混ざらない）、
/// 貼り戻しの段ではキャンバスのその UV の画素（ブロック化済み）を拾う。
public enum ProfileRimExtension {
    /// メッシュ頂点に続けて足す頂点と三角形（インデックスは `baseVertexCount` 始まり）。
    public struct Cells: Equatable {
        public var posed: [SIMD2<Float>] = []     // 画像上の座標（px）
        public var frontal: [SIMD2<Float>] = []   // 借りた正面 UV（0…1、セルの 4 頂点で同じ）
        public var triangles: [UInt16] = []
        public var cellCount: Int { posed.count / 4 }
    }

    /// 頂点数の上限（三角形のインデックスが UInt16 のため）。
    static let maxVertices = Int(UInt16.max)

    /// 補いの入力（メッシュと画像の寸法）。
    public struct Input {
        /// 78 点などの姿勢側座標（px）。
        public var posed: [SIMD2<Float>]
        /// 向き判定済みの三角形。
        public var visibleTriangles: [UInt16]
        /// `posed` と同じ頂点順の正面 UV。
        public var canonical: [SIMD2<Float>]
        /// 顔の高さ（px）。補う幅の上限（0.18 倍）に使う。
        public var faceHeight: Float
        /// 画像の幅・高さ（px）。
        public var imageSize: SIMD2<Int>
        /// セルの一辺（px）。頂点数が上限を超えるなら自動で粗くする。
        public var cellSize: Float = 4

        public init(
            posed: [SIMD2<Float>], visibleTriangles: [UInt16], canonical: [SIMD2<Float>],
            faceHeight: Float, imageSize: SIMD2<Int>, cellSize: Float = 4
        ) {
            self.posed = posed; self.visibleTriangles = visibleTriangles; self.canonical = canonical
            self.faceHeight = faceHeight; self.imageSize = imageSize; self.cellSize = cellSize
        }
    }

    /// セルの格子（左上 `origin`、一辺 `size`、`width`×`height` 個）。
    private struct Grid {
        let origin: SIMD2<Float>
        let size: Float
        let width: Int
        let height: Int

        func center(_ gx: Int, _ gy: Int) -> SIMD2<Float> {
            SIMD2(origin.x + (Float(gx) + 0.5) * size, origin.y + (Float(gy) + 0.5) * size)
        }
    }

    /// - Parameters:
    ///   - input: メッシュと画像の寸法。
    ///   - isSkin: 画素 (x, y) が顔の肌か。
    public static func cells(_ input: Input, isSkin: (Int, Int) -> Bool) -> Cells {
        guard input.posed.count == input.canonical.count, !input.visibleTriangles.isEmpty,
              input.faceHeight > 1, let grid = makeGrid(input) else { return Cells() }
        let covered = coverage(input, grid)
        return borrow(input, grid, covered, isSkin)
    }

    private static func makeGrid(_ input: Input) -> Grid? {
        let margin = input.faceHeight * 0.18 + input.cellSize
        var lo = input.posed[0], hi = input.posed[0]
        for p in input.posed { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        lo = simd_max(lo - SIMD2(repeating: margin), .zero)
        hi = simd_min(hi + SIMD2(repeating: margin), SIMD2(Float(input.imageSize.x), Float(input.imageSize.y)))
        guard hi.x > lo.x, hi.y > lo.y else { return nil }
        var size = max(input.cellSize, 1)
        // 頂点数の上限に収まるまで粗くする（1 セル 4 頂点）。
        while Int((hi.x - lo.x) / size + 1) * Int((hi.y - lo.y) / size + 1) * 4 + input.posed.count > maxVertices {
            size *= 1.25
        }
        return Grid(origin: lo, size: size, width: Int((hi.x - lo.x) / size) + 1, height: Int((hi.y - lo.y) / size) + 1)
    }

    /// 各セル中心がメッシュ上なら、その位置の UV を記録する。
    private static func coverage(_ input: Input, _ grid: Grid) -> [SIMD2<Float>?] {
        var covered = [SIMD2<Float>?](repeating: nil, count: grid.width * grid.height)
        let tris = input.visibleTriangles
        for t in stride(from: 0, to: tris.count - 2, by: 3) {
            let ia = Int(tris[t]), ib = Int(tris[t + 1]), ic = Int(tris[t + 2])
            let (a, b, c) = (input.posed[ia], input.posed[ib], input.posed[ic])
            let area = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)
            guard abs(area) > 1e-6 else { continue }
            let tmin = simd_min(a, simd_min(b, c)), tmax = simd_max(a, simd_max(b, c))
            let gx0 = max(Int((tmin.x - grid.origin.x) / grid.size) - 1, 0)
            let gx1 = min(Int((tmax.x - grid.origin.x) / grid.size) + 1, grid.width - 1)
            let gy0 = max(Int((tmin.y - grid.origin.y) / grid.size) - 1, 0)
            let gy1 = min(Int((tmax.y - grid.origin.y) / grid.size) + 1, grid.height - 1)
            guard gx0 <= gx1, gy0 <= gy1 else { continue }
            for gy in gy0...gy1 {
                for gx in gx0...gx1 {
                    let p = grid.center(gx, gy)
                    let w0 = ((b.x - p.x) * (c.y - p.y) - (c.x - p.x) * (b.y - p.y)) / area
                    let w1 = ((c.x - p.x) * (a.y - p.y) - (a.x - p.x) * (c.y - p.y)) / area
                    guard w0 >= 0, w1 >= 0, w0 + w1 <= 1 else { continue }
                    covered[gy * grid.width + gx] =
                        input.canonical[ia] * w0 + input.canonical[ib] * w1 + input.canonical[ic] * (1 - w0 - w1)
                }
            }
        }
        return covered
    }

    /// 最寄りのメッシュセルの UV と距離（`reach` 以内）。
    private static func nearestUV(
        _ grid: Grid, _ covered: [SIMD2<Float>?], gx: Int, gy: Int, reach: Float
    ) -> SIMD2<Float>? {
        let radius = Int((reach / grid.size).rounded(.up))
        var best: SIMD2<Float>?
        var bestDistance = reach
        for ny in max(gy - radius, 0)...min(gy + radius, grid.height - 1) {
            for nx in max(gx - radius, 0)...min(gx + radius, grid.width - 1) {
                guard let uv = covered[ny * grid.width + nx] else { continue }
                let d = hypot(Float(nx - gx), Float(ny - gy)) * grid.size
                if d < bestDistance { bestDistance = d; best = uv }
            }
        }
        return best
    }

    /// メッシュの外の肌セルへ、最寄りのメッシュセルの UV を借りる。
    private static func borrow(
        _ input: Input, _ grid: Grid, _ covered: [SIMD2<Float>?], _ isSkin: (Int, Int) -> Bool
    ) -> Cells {
        var out = Cells()
        let reach = input.faceHeight * 0.18
        for gy in 0..<grid.height {
            for gx in 0..<grid.width where covered[gy * grid.width + gx] == nil {
                let center = grid.center(gx, gy)
                guard isSkin(Int(center.x), Int(center.y)),
                      let uv = nearestUV(grid, covered, gx: gx, gy: gy, reach: reach),
                      // 顔の正面側（キャノニカルの中央付近）の UV だけ借りる。耳・髪の生え際は含めない。
                      uv.x > 0.12, uv.x < 0.88 else { continue }
                let x0 = grid.origin.x + Float(gx) * grid.size, y0 = grid.origin.y + Float(gy) * grid.size
                let x1 = x0 + grid.size, y1 = y0 + grid.size
                let base = UInt16(input.posed.count + out.posed.count)
                out.posed += [SIMD2(x0, y0), SIMD2(x1, y0), SIMD2(x1, y1), SIMD2(x0, y1)]
                out.frontal += [uv, uv, uv, uv]
                out.triangles += [base, base + 1, base + 2, base, base + 2, base + 3]
            }
        }
        return out
    }
}
