import CoreGraphics

/// 478 点の検出が拾えない小さい顔・暗い顔を、別の顔検出の枠で覆うための計算。
///
/// 枠だけの顔は人物の見分けに使えないので、検出結果（`FaceLandmarkSet`）には混ぜず、
/// 追加の覆いとして別に持つ。座標は左上原点の正規化。
public enum SupplementFaces {
    /// 検出 1 件。`window` は `windows` の何番目で見つけたか。
    public struct Hit: Sendable {
        public var box: CGRect
        public var confidence: Float
        public var window: Int

        public init(box: CGRect, confidence: Float, window: Int) {
            self.box = box
            self.confidence = confidence
            self.window = window
        }
    }

    /// 全体 1 枚と、重なりを持たせた 3×3 の分割（小さい顔は全体だけでは見つからない）。
    public static let windows: [CGRect] = [CGRect(x: 0, y: 0, width: 1, height: 1)]
        + (0..<3).flatMap { column in
            (0..<3).map { row in
                CGRect(x: 0.3 * CGFloat(column), y: 0.3 * CGFloat(row), width: 0.4, height: 0.4)
            }
        }

    static let minimumConfidence: Float = 0.5
    /// 分割で見つけた枠はこの幅（画面比）まで。大きい顔は全体の 1 枚が拾う。
    static let maximumTileWidth: CGFloat = 0.12

    /// 確かなものだけを残し、同じ顔は 1 つにする（全体の結果を優先）。
    public static func select(_ hits: [Hit]) -> [CGRect] {
        let sorted = hits
            .filter { $0.confidence >= minimumConfidence }
            .filter { $0.window == 0 || $0.box.width <= maximumTileWidth }
            .sorted { ($0.window == 0 ? 0 : 1, -$0.confidence) < ($1.window == 0 ? 0 : 1, -$1.confidence) }
        var boxes: [CGRect] = []
        for hit in sorted where !boxes.contains(where: { overlap(hit.box, $0) > 0.3 }) {
            boxes.append(hit.box)
        }
        return boxes
    }

    /// 枠を少し広げた楕円の点列（検出枠は額の上とあごの先が欠けやすい）。
    public static func face(_ box: CGRect) -> FaceLandmarkSet {
        let width = box.width * 1.05
        let top = box.minY - box.height * 0.15
        let height = box.height * 1.2
        let points = (0..<24).map { index -> FaceLandmark in
            let angle = Double(index) / 24 * 2 * .pi
            return FaceLandmark(x: Float(box.midX + width / 2 * CGFloat(cos(angle))),
                                y: Float(top + height / 2 + height / 2 * CGFloat(sin(angle))), z: 0)
        }
        return FaceLandmarkSet(points: points, confidence: 1)
    }

    /// `face(_:)` の点列を画素座標の塗りにする。
    public static func path(_ face: FaceLandmarkSet, in size: CGSize) -> FaceMaskBuilder.RegionPath {
        let path = CGMutablePath()
        path.addLines(between: face.points.map {
            CGPoint(x: CGFloat($0.x) * size.width, y: CGFloat($0.y) * size.height)
        })
        path.closeSubpath()
        return FaceMaskBuilder.RegionPath(path: path, value: 0.4)
    }

    /// 検出済みの顔がすでに覆っているものを除く（覆いすぎを増やさない）。
    public static func uncovered(_ supplements: [FaceLandmarkSet],
                                 by faces: [FaceLandmarkSet]) -> [FaceLandmarkSet] {
        supplements.filter { supplement in
            !faces.contains { overlap(supplement.boundingBox, $0.boundingBox) >= 0.5 }
        }
    }

    /// `box` のうち `other` に重なる割合。
    static func overlap(_ box: CGRect, _ other: CGRect) -> CGFloat {
        let inter = box.intersection(other)
        guard !inter.isNull, box.width > 0, box.height > 0 else { return 0 }
        return inter.width * inter.height / (box.width * box.height)
    }
}

/// 追加の覆いの時系列。解析より粗い間隔で入れ、間は前後から補う。
public struct SupplementTrack: Sendable {
    /// 前後から補ってよい間隔の上限（7.5fps の 1 コマぶん強）。
    static let maximumGap = 0.2
    /// これより離れた結果は使わない。
    static let tolerance = 0.1

    private var times: [Double] = []
    private var frames: [[CGRect]] = []

    public init() {}

    /// 時刻順の全コマ（保存用）。
    var entries: [(Double, [CGRect])] { Array(zip(times, frames)) }

    public mutating func insert(_ boxes: [CGRect], at time: Double) {
        let index = times.firstIndex { $0 >= time } ?? times.count
        if index < times.count, times[index] == time {
            frames[index] = boxes
        } else {
            times.insert(time, at: index)
            frames.insert(boxes, at: index)
        }
    }

    /// `time` の枠。解析していない時刻は nil（顔が無かった時刻は空配列）。
    public func boxes(at time: Double) -> [CGRect]? {
        let index = times.firstIndex { $0 >= time } ?? times.count
        if index > 0, index < times.count, times[index] - times[index - 1] <= Self.maximumGap {
            let ratio = CGFloat((time - times[index - 1]) / (times[index] - times[index - 1]))
            return Self.blend(frames[index - 1], frames[index], ratio)
        }
        let nearest = [index - 1, index]
            .filter { times.indices.contains($0) }
            .min { abs(times[$0] - time) < abs(times[$1] - time) }
        guard let nearest, abs(times[nearest] - time) <= Self.tolerance else { return nil }
        return frames[nearest]
    }

    /// 近い枠（速く動く顔は重ならない）は中間の位置にし、片側にしか無い枠はそのまま残す。
    private static func blend(_ before: [CGRect], _ after: [CGRect], _ ratio: CGFloat) -> [CGRect] {
        var rest = after
        let matched = before.map { box -> CGRect in
            let near = rest.indices.min { distance(box, rest[$0]) < distance(box, rest[$1]) }
            guard let index = near, distance(box, rest[index]) <= 2 * max(box.width, rest[index].width) else {
                return box
            }
            let other = rest.remove(at: index)
            return CGRect(x: box.minX + (other.minX - box.minX) * ratio,
                          y: box.minY + (other.minY - box.minY) * ratio,
                          width: box.width + (other.width - box.width) * ratio,
                          height: box.height + (other.height - box.height) * ratio)
        }
        return matched + rest
    }

    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        hypot(a.midX - b.midX, a.midY - b.midY)
    }
}
