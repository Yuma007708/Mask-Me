import CoreGraphics
import Foundation

/// Builds the alpha mask that tells the Metal kernel *where* to mosaic. Each
/// enabled region is filled as the **convex hull** of its landmarks, so the
/// masked area follows the face as it rotates / tilts (the hull turns with the
/// landmarks) while the mosaic blocks themselves stay axis-aligned — the
/// TikTok-style "吸い付く" look from the reference, hard-edged and solid.
public struct FaceMaskBuilder: Sendable {
    /// How much each region's hull is inflated, as a fraction of that region's
    /// own size (its larger bounding-box side). Region-relative so coverage
    /// scales with how large the face appears in frame. A modest margin keeps
    /// the mosaic hugging the face (TikTok-style) without spilling onto the
    /// background when the head is turned.
    public let dilation: CGFloat

    /// Which regions to include in the mask. Toggling a region off leaves it
    /// un-mosaicked. Defaults to every region.
    public var enabledRegions: Set<FaceRegion>

    public init(
        dilation: CGFloat = 0.04,
        enabledRegions: Set<FaceRegion> = Set(FaceRegion.allCases)
    ) {
        self.dilation = dilation
        self.enabledRegions = enabledRegions
    }

    /// A region's fill path together with the mask intensity it should write.
    public struct RegionPath: Sendable {
        public let path: CGPath
        public let value: Float
        public init(path: CGPath, value: Float) {
            self.path = path
            self.value = value
        }
    }

    /// Builds one fill path per region present in `landmarks`, in painter order
    /// (broad face first, then the finer eye / mouth regions on top).
    /// `dilationOverride` は速度適応マージン用（nil でビルダー既定を使う）。
    public func regionPaths(for landmarks: FaceLandmarkSet,
                            in size: CGSize,
                            dilationOverride: CGFloat? = nil) -> [RegionPath] {
        let effectiveDilation = dilationOverride ?? dilation
        let profileBoost = Self.profileDilationBoost(for: landmarks)
        // Face first so eyes/lips overwrite it with their higher mask values.
        let order: [FaceRegion] = [.faceOval, .leftEye, .rightEye, .lips]
        return order.filter(enabledRegions.contains).compactMap { region in
            let points = landmarks.polygon(for: region, in: size)
            guard points.count >= 3 else { return nil }
            // Dilate relative to the region's own size so the margin scales with
            // how large the face appears, hugging it without spilling background.
            // 横向きの顔は輪郭の点が内側へ寄って、鼻先・あご・額が外れる（実機で指摘）。
            // 向きが大きいほど顔の輪郭だけを多めに膨らませる（過剰に覆う側へ倒す）。
            let boost = region == .faceOval ? profileBoost : 1
            let inset = effectiveDilation * boost * Self.span(of: points)
            guard let path = Self.convexHullPath(through: points, expandedBy: inset) else {
                return nil
            }
            return RegionPath(path: path, value: region.maskValue)
        }
    }

    /// 横向きの顔の輪郭を膨らませる倍率（正面は 1、約 45° 以上で最大）。
    /// 向きは 478 点から概算する（`ProfileMeshSelector.yawDegrees`）。点が足りなければ 1。
    static func profileDilationBoost(for landmarks: FaceLandmarkSet) -> CGFloat {
        guard let yaw = ProfileMeshSelector.yawDegrees(landmarks) else { return 1 }
        let ratio = min(max((CGFloat(yaw) - 15) / 30, 0), 1)
        return 1 + 3 * ratio
    }

    /// The larger side of `points`' axis-aligned bounding box.
    private static func span(of points: [CGPoint]) -> CGFloat {
        guard let first = points.first else { return 0 }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        return max(maxX - minX, maxY - minY)
    }

    /// The union bounding box of every region path. Useful for tests and for
    /// scoping the GPU work to the affected area.
    public func boundingBox(for landmarks: FaceLandmarkSet, in size: CGSize) -> CGRect {
        regionPaths(for: landmarks, in: size)
            .reduce(CGRect.null) { $0.union($1.path.boundingBoxOfPath) }
    }

    /// Renders the region paths into an 8-bit single-channel mask. Pixel values
    /// encode the region (see ``FaceRegion/maskValue``); `0` means "leave the
    /// original pixel untouched". Returns the raw row-major bytes plus the
    /// bytes-per-row used, or `nil` if a context could not be created.
    public func renderMask(
        for landmarks: FaceLandmarkSet,
        width: Int,
        height: Int
    ) -> (bytes: [UInt8], bytesPerRow: Int)? {
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        let success: Bool = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            Self.flipToTopDown(context, height: height)
            let size = CGSize(width: width, height: height)
            for region in regionPaths(for: landmarks, in: size) {
                context.addPath(region.path)
                context.setFillColor(gray: CGFloat(region.value), alpha: 1)
                context.fillPath()
            }
            return true
        }
        return success ? (bytes, bytesPerRow) : nil
    }

    /// 複数の顔ランドマークセットを1枚のマスクに合成する。
    /// 追加パス（矩形など）を組み合わせることもできる。
    public func renderMask(
        for landmarkSets: [FaceLandmarkSet],
        additionalPaths: [RegionPath] = [],
        width: Int,
        height: Int
    ) -> (bytes: [UInt8], bytesPerRow: Int)? {
        renderMask(for: landmarkSets.map { ($0, nil) },
                   additionalPaths: additionalPaths, width: width, height: height)
    }

    /// 顔ごとに膨らみを変えられる版（速度適応マージン用）。dilation が nil の
    /// 顔はビルダー既定（`self.dilation`）で描く。
    public func renderMask(
        for facesWithDilation: [(landmarks: FaceLandmarkSet, dilation: CGFloat?)],
        additionalPaths: [RegionPath] = [],
        width: Int,
        height: Int
    ) -> (bytes: [UInt8], bytesPerRow: Int)? {
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        let size = CGSize(width: width, height: height)
        let success: Bool = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            Self.flipToTopDown(context, height: height)
            for face in facesWithDilation {
                let paths = regionPaths(for: face.landmarks, in: size,
                                        dilationOverride: face.dilation)
                for region in paths {
                    context.addPath(region.path)
                    context.setFillColor(gray: CGFloat(region.value), alpha: 1)
                    context.fillPath()
                }
            }
            for region in additionalPaths {
                context.addPath(region.path)
                context.setFillColor(gray: CGFloat(region.value), alpha: 1)
                context.fillPath()
            }
            return true
        }
        return success ? (bytes, bytesPerRow) : nil
    }

    /// マスク用 `CGContext` の座標系を **y-down（左上原点）** へ揃える。
    ///
    /// **これが無いとマスクが上下反転する。** `CGContext` の原点は左下だが、
    /// このマスクに描くパスはすべて y-down の正規化座標にピクセル寸法を掛けただけ
    /// （`rectPath` / `FaceLandmarks.point(in:)` のどちらも y を反転しない）。
    /// 一方で消費側は完全に y-down——`MosaicRenderer` はバイト行 0 をテクスチャ行 0 へ
    /// `replace` し、シェーダーは `uv = (gid + 0.5) / size` で同じ行を引く。
    ///
    /// 反転すると「ユーザーが囲った場所と隠れる場所が上下で入れ替わる」。
    /// 実際に次の 3 つが露出していた（手動矩形／部分メッシュの顔／カメラのフロー
    /// 外挿中の顔——`CameraMosaicPipeline` が `forceConvexHull` でこの経路へ降格させる）。
    /// フルメッシュの顔だけが無事だったのは、`FaceMeshMosaicRenderer` が正規化座標を
    /// そのまま UV としてシェーダーへ渡し、`CGContext` を通らないため。
    private static func flipToTopDown(_ context: CGContext, height: Int) {
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
    }

    /// 正規化矩形（0-1）をピクセル座標の CGPath に変換する。
    ///
    /// - Parameter angle: 傾き（ラジアン、時計回り）。矩形の**中心まわり**に回す。
    ///
    /// **回すのはピクセル座標へ移した後**（`size` を掛けた後）。正規化のまま回すと、
    /// 画像の縦横比のぶんだけ潰れて平行四辺形になる（16:9 の素材で 45° 傾けると
    /// 目に見えて歪む）。角の位置を自前で計算せず `CGAffineTransform` を通すのは、
    /// 4 点の三角関数を手で書くと符号の取り違えが起きやすいため。
    public static func rectPath(from normalizedRect: CGRect, angle: Double = 0,
                                in size: CGSize) -> CGPath {
        let rect = CGRect(
            x: normalizedRect.origin.x * size.width,
            y: normalizedRect.origin.y * size.height,
            width: normalizedRect.width * size.width,
            height: normalizedRect.height * size.height
        )
        let path = CGMutablePath()
        guard angle != 0, angle.isFinite else {
            path.addRect(rect)
            return path
        }
        // 中心を原点へ寄せ、回し、戻す。
        let transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .rotated(by: CGFloat(angle))
            .translatedBy(x: -rect.midX, y: -rect.midY)
        path.addRect(rect, transform: transform)
        return path
    }

    // MARK: - Path construction

    /// Builds a closed convex-hull path around `points`, dilated outward from the
    /// centroid by `inset`. The hull is a solid polygon that rotates with the
    /// landmarks, so a tilted / turned face stays covered with hard edges (vs. an
    /// axis-aligned box, which would spill onto the background for an angled face).
    static func convexHullPath(through points: [CGPoint], expandedBy inset: CGFloat) -> CGPath? {
        guard points.count >= 3 else { return nil }
        let hull = convexHull(of: points)
        guard hull.count >= 3 else { return nil }
        let expanded = inset > 0 ? expand(hull, by: inset) : hull
        let path = CGMutablePath()
        path.addLines(between: expanded)
        path.closeSubpath()
        return path
    }

    /// Andrew's monotone-chain convex hull. Returns the hull vertices in order.
    static func convexHull(of points: [CGPoint]) -> [CGPoint] {
        let sorted = points.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        guard sorted.count >= 3 else { return sorted }

        func cross(_ origin: CGPoint, _ lhs: CGPoint, _ rhs: CGPoint) -> CGFloat {
            (lhs.x - origin.x) * (rhs.y - origin.y) - (lhs.y - origin.y) * (rhs.x - origin.x)
        }

        var lower: [CGPoint] = []
        for point in sorted {
            while lower.count >= 2, cross(lower[lower.count - 2], lower[lower.count - 1], point) <= 0 {
                lower.removeLast()
            }
            lower.append(point)
        }
        var upper: [CGPoint] = []
        for point in sorted.reversed() {
            while upper.count >= 2, cross(upper[upper.count - 2], upper[upper.count - 1], point) <= 0 {
                upper.removeLast()
            }
            upper.append(point)
        }
        lower.removeLast()
        upper.removeLast()
        return lower + upper
    }

    /// Builds a closed, smoothed path through `points`, optionally dilated
    /// outward from the centroid by `inset` points. Smoothing uses a
    /// Catmull-Rom-style quad approximation through edge midpoints, which keeps
    /// the outline rounded without overshooting concave eye/lip contours.
    static func smoothClosedPath(through points: [CGPoint], expandedBy inset: CGFloat) -> CGPath? {
        guard points.count >= 3 else { return nil }
        let pts = inset > 0 ? expand(points, by: inset) : points
        let path = CGMutablePath()
        let count = pts.count

        let first = midpoint(pts[count - 1], pts[0])
        path.move(to: first)
        for index in 0..<count {
            let current = pts[index]
            let next = pts[(index + 1) % count]
            path.addQuadCurve(to: midpoint(current, next), control: current)
        }
        path.closeSubpath()
        return path
    }

    private static func expand(_ points: [CGPoint], by inset: CGFloat) -> [CGPoint] {
        let centroid = points.reduce(CGPoint.zero) {
            CGPoint(x: $0.x + $1.x, y: $0.y + $1.y)
        }
        let n = CGFloat(points.count)
        let center = CGPoint(x: centroid.x / n, y: centroid.y / n)
        return points.map { point in
            let dx = point.x - center.x
            let dy = point.y - center.y
            let length = max(hypot(dx, dy), 0.0001)
            return CGPoint(
                x: point.x + dx / length * inset,
                y: point.y + dy / length * inset
            )
        }
    }

    private static func midpoint(_ lhs: CGPoint, _ rhs: CGPoint) -> CGPoint {
        CGPoint(x: (lhs.x + rhs.x) / 2, y: (lhs.y + rhs.y) / 2)
    }
}
