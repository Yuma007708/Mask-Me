import simd

/// 478 点メッシュの外側に足す縁。メッシュは額の生え際の手前と耳の手前で終わるので、
/// そのぶんを輪郭から外へ広げて覆う（覆いすぎる側に倒す）。
public enum FaceMeshRim {
    /// 額の上へ広げる量（あご〜額の長さに対する比）。
    public static let foreheadRatio: Float = 0.08
    /// あごの下へ広げる量（同上）。口を開けた・笑ったときにあごの先が出る。
    public static let chinRatio: Float = 0.04
    /// 左右へ広げる量（顔の幅に対する比）。耳の付け根が入る量。
    public static let sideRatio: Float = 0.09

    /// 輪郭の各点を外へ出す。`up` はあご→額、`right` は左の端→右の端のベクトル。
    /// 上ほど額の量が、下ほどあごの量が、横ほど左右の量が効く。
    public static func expanded(_ oval: [SIMD2<Float>], up: SIMD2<Float>,
                                right: SIMD2<Float>) -> [SIMD2<Float>] {
        let upSquared = simd_length_squared(up)
        let rightSquared = simd_length_squared(right)
        guard !oval.isEmpty, upSquared > 0, rightSquared > 0 else { return oval }
        let center = oval.reduce(.zero, +) / Float(oval.count)
        return oval.map { point in
            let offset = point - center
            // -1…1 の顔の中での位置。
            let u = max(-1, min(1, simd_dot(offset, right) / rightSquared * 2))
            let v = max(-1, min(1, simd_dot(offset, up) / upSquared * 2))
            let lift = up * (foreheadRatio * max(0, v) + chinRatio * min(0, v))
            let widen = right * (sideRatio * u * (1 - max(0, -v)))
            return point + lift + widen
        }
    }

    /// 輪郭の辺と、縁の対応する辺をつなぐ三角形。縁の頂点は `firstRimVertex` から輪郭と同じ順。
    public static func triangles(oval: [Int], firstRimVertex: Int) -> [UInt16] {
        oval.indices.flatMap { index -> [UInt16] in
            let next = (index + 1) % oval.count
            let (a, b) = (UInt16(oval[index]), UInt16(oval[next]))
            let (c, d) = (UInt16(firstRimVertex + index), UInt16(firstRimVertex + next))
            return [a, b, c, b, d, c]
        }
    }
}
