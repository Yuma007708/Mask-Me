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

    /// - Parameters:
    ///   - posed: 78 点などの姿勢側座標（px）。
    ///   - visibleTriangles: 向き判定済みの三角形。
    ///   - canonical: `posed` と同じ頂点順の正面 UV。
    ///   - faceHeight: 顔の高さ（px）。補う幅の上限（0.18 倍）に使う。
    ///   - imageSize: 画像の幅・高さ（px）。
    ///   - isSkin: 画素 (x, y) が顔の肌か。
    ///   - cellSize: セルの一辺（px）。頂点数が上限を超えるなら自動で粗くする。
    public static func cells(
        posed: [SIMD2<Float>],
        visibleTriangles: [UInt16],
        canonical: [SIMD2<Float>],
        faceHeight: Float,
        imageSize: SIMD2<Int>,
        isSkin: (Int, Int) -> Bool,
        cellSize: Float = 4
    ) -> Cells {
        guard posed.count == canonical.count, !visibleTriangles.isEmpty, faceHeight > 1 else { return Cells() }
        let reach = faceHeight * 0.18
        let margin = reach + cellSize
        var lo = posed[0], hi = posed[0]
        for p in posed { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        lo -= SIMD2(repeating: margin); hi += SIMD2(repeating: margin)
        lo = simd_max(lo, .zero)
        hi = simd_min(hi, SIMD2(Float(imageSize.x), Float(imageSize.y)))
        guard hi.x > lo.x, hi.y > lo.y else { return Cells() }

        var size = max(cellSize, 1)
        // 頂点数の上限に収まるまで粗くする（1 セル 4 頂点）。
        while Int((hi.x - lo.x) / size + 1) * Int((hi.y - lo.y) / size + 1) * 4 + posed.count > maxVertices {
            size *= 1.25
        }
        let gw = Int((hi.x - lo.x) / size) + 1, gh = Int((hi.y - lo.y) / size) + 1

        // 1) 各セル中心がメッシュ上なら、その位置の UV を記録する。
        var coveredUV = [SIMD2<Float>?](repeating: nil, count: gw * gh)
        for t in stride(from: 0, to: visibleTriangles.count - 2, by: 3) {
            let ia = Int(visibleTriangles[t]), ib = Int(visibleTriangles[t + 1]), ic = Int(visibleTriangles[t + 2])
            let (a, b, c) = (posed[ia], posed[ib], posed[ic])
            let area = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)
            guard abs(area) > 1e-6 else { continue }
            let tmin = simd_min(a, simd_min(b, c)), tmax = simd_max(a, simd_max(b, c))
            let gx0 = max(Int((tmin.x - lo.x) / size) - 1, 0), gx1 = min(Int((tmax.x - lo.x) / size) + 1, gw - 1)
            let gy0 = max(Int((tmin.y - lo.y) / size) - 1, 0), gy1 = min(Int((tmax.y - lo.y) / size) + 1, gh - 1)
            guard gx0 <= gx1, gy0 <= gy1 else { continue }
            for gy in gy0...gy1 {
                for gx in gx0...gx1 {
                    let p = SIMD2(lo.x + (Float(gx) + 0.5) * size, lo.y + (Float(gy) + 0.5) * size)
                    let w0 = ((b.x - p.x) * (c.y - p.y) - (c.x - p.x) * (b.y - p.y)) / area
                    let w1 = ((c.x - p.x) * (a.y - p.y) - (a.x - p.x) * (c.y - p.y)) / area
                    let w2 = 1 - w0 - w1
                    guard w0 >= 0, w1 >= 0, w2 >= 0 else { continue }
                    coveredUV[gy * gw + gx] = canonical[ia] * w0 + canonical[ib] * w1 + canonical[ic] * w2
                }
            }
        }

        // 2) メッシュの外の肌セルへ、最寄りのメッシュセルの UV を借りる。
        var out = Cells()
        let radius = Int((reach / size).rounded(.up))
        for gy in 0..<gh {
            for gx in 0..<gw where coveredUV[gy * gw + gx] == nil {
                let cx = lo.x + (Float(gx) + 0.5) * size, cy = lo.y + (Float(gy) + 0.5) * size
                guard isSkin(Int(cx), Int(cy)) else { continue }
                var best: SIMD2<Float>?
                var bestDistance = reach
                for ny in max(gy - radius, 0)...min(gy + radius, gh - 1) {
                    for nx in max(gx - radius, 0)...min(gx + radius, gw - 1) {
                        guard let uv = coveredUV[ny * gw + nx] else { continue }
                        let d = hypot(Float(nx - gx), Float(ny - gy)) * size
                        if d < bestDistance { bestDistance = d; best = uv }
                    }
                }
                // 顔の正面側（キャノニカルの中央付近）の UV だけ借りる。耳・髪の生え際は含めない。
                guard let uv = best, uv.x > 0.12, uv.x < 0.88 else { continue }
                let x0 = lo.x + Float(gx) * size, y0 = lo.y + Float(gy) * size
                let base = UInt16(posed.count + out.posed.count)
                out.posed += [SIMD2(x0, y0), SIMD2(x0 + size, y0), SIMD2(x0 + size, y0 + size), SIMD2(x0, y0 + size)]
                out.frontal += [uv, uv, uv, uv]
                out.triangles += [base, base + 1, base + 2, base, base + 2, base + 3]
            }
        }
        return out
    }
}
