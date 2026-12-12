import Foundation
import simd

/// 横顔〜真横でも途切れないモザイクのための、**少数頂点の顔メッシュ**（3DDFA 由来の
/// 68 点＋額の補助点）を扱う純幾何。MediaPipe の 478 点メッシュは真横で外れるため、
/// 向きが大きいときだけこちらへ切り替える（併用。切り替え条件は呼び出し側）。
///
/// ここは **座標の計算だけ**を持つ（Metal・CoreML・MediaPipe のどれにも依存しない）。
/// 描画は既存の `FaceMeshMosaicRenderer`（正面化 → ブロック平均 → 貼り戻し）と同じで、
/// 頂点バッファの中身（正面 UV と姿勢 UV）と三角形の並びだけを差し替える。
public enum ProfileMeshGeometry {
    /// 三角形の向き付き面積（正 = 反時計回り）。
    public static func signedArea(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> Float {
        0.5 * ((b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y))
    }

    /// 点群の Delaunay 三角形分割（Bowyer–Watson）。返り値は 3 つ 1 組の頂点インデックス。
    /// 正面（キャノニカル）UV に対して**一度だけ**作り、フレームごとには作り直さない。
    public static func delaunay(_ points: [SIMD2<Float>]) -> [UInt16] {
        guard points.count >= 3, points.count < Int(UInt16.max) - 3 else { return [] }
        // 全点を覆う十分大きな超三角形を足す。
        var minP = points[0], maxP = points[0]
        for p in points { minP = simd_min(minP, p); maxP = simd_max(maxP, p) }
        let span = max(maxP.x - minP.x, maxP.y - minP.y, 1e-6)
        let mid = (minP + maxP) / 2
        let n = points.count
        var verts = points
        verts.append(SIMD2(mid.x - 20 * span, mid.y - span))
        verts.append(SIMD2(mid.x, mid.y + 20 * span))
        verts.append(SIMD2(mid.x + 20 * span, mid.y - span))

        struct Tri { var a: Int, b: Int, c: Int }
        var tris = [Tri(a: n, b: n + 1, c: n + 2)]

        func circumcircleContains(_ t: Tri, _ p: SIMD2<Float>) -> Bool {
            var a = verts[t.a], b = verts[t.b], c = verts[t.c]
            if signedArea(a, b, c) < 0 { swap(&b, &c) }   // 反時計回りに揃える
            a -= p; b -= p; c -= p
            let det =
                (a.x * a.x + a.y * a.y) * (b.x * c.y - c.x * b.y)
                - (b.x * b.x + b.y * b.y) * (a.x * c.y - c.x * a.y)
                + (c.x * c.x + c.y * c.y) * (a.x * b.y - b.x * a.y)
            return det > 0
        }

        for (i, p) in points.enumerated() {
            var bad: [Tri] = []
            var keep: [Tri] = []
            for t in tris { if circumcircleContains(t, p) { bad.append(t) } else { keep.append(t) } }
            // 悪い三角形群の外周（他と共有されない辺）を作る。
            var edges: [(Int, Int)] = []
            for t in bad {
                for e in [(t.a, t.b), (t.b, t.c), (t.c, t.a)] {
                    if let k = edges.firstIndex(where: { ($0.0 == e.1 && $0.1 == e.0) || ($0.0 == e.0 && $0.1 == e.1) }) {
                        edges.remove(at: k)
                    } else {
                        edges.append(e)
                    }
                }
            }
            tris = keep + edges.map { Tri(a: $0.0, b: $0.1, c: i) }
        }

        var out: [UInt16] = []
        for t in tris where t.a < n && t.b < n && t.c < n {
            // 反時計回りに揃えて出す（向きの判定が一貫するように）。
            if signedArea(points[t.a], points[t.b], points[t.c]) >= 0 {
                out += [UInt16(t.a), UInt16(t.b), UInt16(t.c)]
            } else {
                out += [UInt16(t.a), UInt16(t.c), UInt16(t.b)]
            }
        }
        return out
    }

    /// 姿勢側の三角形のうち、**正面側と向きが同じもの**だけを残す。
    /// 真横に近い顔では奥側の三角形が裏返る。裏返ったものを描くと、顔でない場所へ
    /// 肌が貼り付くので描かない。面積が 0 に近い（一直線に潰れた）ものも落とす。
    public static func visibleTriangles(
        triangles: [UInt16],
        canonical: [SIMD2<Float>],
        posed: [SIMD2<Float>],
        minimumArea: Float = 1e-9
    ) -> [UInt16] {
        var out: [UInt16] = []
        for i in stride(from: 0, to: triangles.count - 2, by: 3) {
            let a = Int(triangles[i]), b = Int(triangles[i + 1]), c = Int(triangles[i + 2])
            guard a < canonical.count, b < canonical.count, c < canonical.count,
                  a < posed.count, b < posed.count, c < posed.count else { continue }
            let front = signedArea(canonical[a], canonical[b], canonical[c])
            let now = signedArea(posed[a], posed[b], posed[c])
            guard abs(now) > minimumArea, (front > 0) == (now > 0) else { continue }
            out += [triangles[i], triangles[i + 1], triangles[i + 2]]
        }
        return out
    }

    /// メッシュを中心（点の平均）から `factor` 倍に広げる。3DDFA の 68 点は顔の輪郭の
    /// 少し内側なので、そのままだと縁の肌が覆われない。
    /// `centerPointCount` を渡すと、先頭からその数の点の平均を中心にする（3DDFA は 68 点の平均。
    /// 額の補助点を含めると中心が上へずれる）。
    public static func scaled(
        _ points: [SIMD2<Float>], by factor: Float, centerPointCount: Int? = nil
    ) -> [SIMD2<Float>] {
        guard !points.isEmpty else { return [] }
        let n = min(max(centerPointCount ?? points.count, 1), points.count)
        let c = points[0..<n].reduce(SIMD2<Float>.zero, +) / Float(n)
        return points.map { c + ($0 - c) * factor }
    }

    /// 眉の上に残す額の高さ（眉〜あごの長さに対する比）。額の補助点は 0.3 の高さにある。
    /// 眉が隠れれば足り、478 点が取れる顔の額は 478 点側が覆う。
    static let foreheadRatio: Float = 0.1

    /// 眉から上へ `foreheadRatio` × 眉〜あご を超える頂点を、その高さまで下ろす。
    /// 三角形を捨てる方式は、額の大きな三角形が残るので効かない。
    /// 上の向きはあご→眉で決めるので、顔が傾いていても効く。向きが取れないときは何もしない。
    static func clampedBelowForehead(
        _ points: [SIMD2<Float>], brow: SIMD2<Float>, chin: SIMD2<Float>
    ) -> [SIMD2<Float>] {
        let axis = brow - chin
        let lengthSquared = simd_length_squared(axis)
        guard lengthSquared > 1 else { return points }
        return points.map { point in
            let above = simd_dot(point - brow, axis) / lengthSquared
            return above > foreheadRatio ? point - axis * (above - foreheadRatio) : point
        }
    }
}
