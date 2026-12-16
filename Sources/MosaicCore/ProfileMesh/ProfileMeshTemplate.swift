import Foundation
import simd

/// 少数頂点メッシュ（横顔用）1 フレーム分の頂点と三角形。座標は 0…1 の正規化座標。
public struct ProfileMeshFrame {
    /// 正面キャノニカル側の UV（頂点ごと）。
    public let frontalUV: [SIMD2<Float>]
    /// 画像上の姿勢側の UV（同じ頂点順）。
    public let posedUV: [SIMD2<Float>]
    /// 向き判定済みの三角形（`ProfileMeshGeometry.visibleTriangles`）。
    public let triangles: [UInt16]

    public init(frontalUV: [SIMD2<Float>], posedUV: [SIMD2<Float>], triangles: [UInt16]) {
        self.frontalUV = frontalUV
        self.posedUV = posedUV
        self.triangles = triangles
    }
}

/// 78 点の正面形状（キャノニカル UV と三角形）。基底から**一度だけ**作って使い回す。
/// 当てはめた点（画像 px）から、描画できる `ProfileMeshFrame` を組み立てる。
public struct ProfileMeshTemplate {
    /// メッシュを顔の中心から広げる倍率（68 点は輪郭の少し内側なので、縁の肌を取りこぼさない）。
    /// 横顔は鼻先・あご・額が外れて見えるという実機の指摘を受け、過剰に覆う側へ広げた（1.07 → 1.2）。
    public static let growFactor: Float = 1.2
    /// 真横に近いと 68 点の横幅がほぼ 0 になる。**顔の高さに対するこの比まで横へ広げる**
    /// （鼻先〜耳の厚みの目安）。広げすぎは過剰モザイクで済むが、足りないと素通しになる。
    public static let minWidthToHeight: Float = 0.6

    public let canonicalUV: [SIMD2<Float>]
    public let canonicalTriangles: [UInt16]

    public init(basis: TDDFABasis) {
        canonicalUV = basis.canonicalUV()
        canonicalTriangles = ProfileMeshGeometry.delaunay(canonicalUV)
    }

    /// 顔の横幅が高さに比べて細すぎるとき、中心から横方向だけ広げる（真横で 68 点が潰れる対策）。
    static func widenedIfThin(_ points: [SIMD2<Float>]) -> [SIMD2<Float>] {
        let face = points.prefix(TDDFABasis.landmarkCount)
        guard let minX = face.map(\.x).min(), let maxX = face.map(\.x).max(),
              let minY = face.map(\.y).min(), let maxY = face.map(\.y).max() else { return points }
        let width = maxX - minX, height = maxY - minY
        guard height > 0, width > 0, width < height * minWidthToHeight else { return points }
        let factor = height * minWidthToHeight / width
        let centerX = (minX + maxX) / 2
        return points.map { SIMD2(centerX + ($0.x - centerX) * factor, $0.y) }
    }

    /// - Parameters:
    ///   - points: 当てはめた 78 点（画像 px。z は使わない）。
    ///   - imageSize: 画像の幅・高さ（px）。
    ///   - isSkin: 顔の肌か（真横の鼻先・唇の補い）。`nil` なら補わない。
    public func frame(
        points: [SIMD3<Float>], imageSize: SIMD2<Int>, isSkin: ((Int, Int) -> Bool)? = nil
    ) -> ProfileMeshFrame? {
        guard points.count == canonicalUV.count, imageSize.x > 0, imageSize.y > 0 else { return nil }
        let xy = points.map { SIMD2($0.x, $0.y) }
        let grown = ProfileMeshGeometry.scaled(xy, by: Self.growFactor, centerPointCount: TDDFABasis.landmarkCount)
        let posed = Self.widenedIfThin(grown)
        let visible = ProfileMeshGeometry.visibleTriangles(
            triangles: canonicalTriangles, canonical: canonicalUV, posed: posed)
        guard !visible.isEmpty else { return nil }
        let size = SIMD2(Float(imageSize.x), Float(imageSize.y))
        var frontal = canonicalUV
        var normalized = posed.map { $0 / size }
        var triangles = visible
        if let isSkin {
            let ys = posed[0..<TDDFABasis.landmarkCount].map { $0.y }
            let rim = ProfileRimExtension.cells(
                .init(posed: posed, visibleTriangles: visible, canonical: canonicalUV,
                      faceHeight: (ys.max() ?? 0) - (ys.min() ?? 0), imageSize: imageSize),
                isSkin: isSkin)
            frontal += rim.frontal
            normalized += rim.posed.map { $0 / size }
            triangles += rim.triangles
        }
        // 眉より大きく上は覆わない。広げた 3D が髪まで乗り、モザイクが顔からずれて見える。
        let brows = posed[17..<27].reduce(SIMD2<Float>.zero, +) / 10
        let clamped = ProfileMeshGeometry.clampedBelowForehead(
            normalized.map { $0 * size }, brow: brows, chin: posed[8])
        return ProfileMeshFrame(frontalUV: frontal, posedUV: clamped.map { $0 / size }, triangles: triangles)
    }
}

/// 動画で 1 人ぶんの 78 点を追従する。前フレームの点から次の当てはめの ROI を作り、
/// 位置は指数移動平均でなめらかにする。
///
/// 検出が一瞬途切れても、**直前の点を `holdFrames` 枚だけ出し続ける**（参照実装は穴を空けるが、
/// 空けると素通しになる。検出の退行は誤モザイクより重い）。
public struct ProfileFaceTracker {
    public static let smoothing: Float = 0.6
    public static let holdFrames = 3

    private var previous: [SIMD3<Float>]?
    private var misses = 0

    public init() {}

    /// 次の当てはめの ROI の元にする直前の点（保持期間を過ぎたら `nil` ＝ 検出枠から取り直す）。
    public var hint: [SIMD3<Float>]? { misses <= Self.holdFrames ? previous : nil }

    /// 今フレームの当てはめ結果（検出できなければ `nil`）を渡し、描画に使う点を返す。
    public mutating func update(fit: [SIMD3<Float>]?) -> [SIMD3<Float>]? {
        guard let fit else {
            misses += 1
            return misses <= Self.holdFrames ? previous : nil
        }
        var points = fit
        if let previous, misses <= Self.holdFrames, previous.count == fit.count {
            points = zip(fit, previous).map { Self.smoothing * $0 + (1 - Self.smoothing) * $1 }
        }
        previous = points
        misses = 0
        return points
    }
}
