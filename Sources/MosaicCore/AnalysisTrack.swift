import CoreGraphics

/// 素材の 1 コマを先に解析した結果（素材フレーム基準の正規化座標）。
public struct AnalysisFrame: Sendable {
    public var faces: [FaceLandmarkSet]
    public var meshes: [ProfileMeshFrame]

    public init(faces: [FaceLandmarkSet], meshes: [ProfileMeshFrame] = []) {
        self.faces = faces
        self.meshes = meshes
    }
}

/// 素材 1 本ぶんの全コマ解析。表示が検出の完了を待たずに、そのコマの結果を引けるようにする。
public struct AnalysisTrack: Sendable {
    /// これより離れたコマの結果は使わない（30fps の 1 コマ弱）。
    public static let tolerance = 0.025
    /// 前後のコマから補ってよい間隔の上限（7.5fps の 1 コマぶん強）。
    public static let maximumGap = 0.2
    private static let exact = 0.004

    private var times: [Double] = []
    private var frames: [AnalysisFrame] = []
    /// 別の顔検出で足す覆い（解析より粗い間隔）。
    public var supplements = SupplementTrack()

    public init() {}

    public var count: Int { times.count }

    /// 最初のコマ。
    public var first: (time: Double, frame: AnalysisFrame)? { times.first.map { ($0, frames[0]) } }

    /// 時刻順の全コマ（保存用）。
    var entries: [(Double, AnalysisFrame)] { Array(zip(times, frames)) }

    public mutating func insert(_ frame: AnalysisFrame, at time: Double) {
        let index = lowerBound(time)
        if index < times.count, times[index] == time {
            frames[index] = frame
        } else {
            times.insert(time, at: index)
            frames.insert(frame, at: index)
        }
    }

    /// `time` のコマの結果。解析したコマの間（`maximumGap` 以内）は前後から補う。
    public func frame(at time: Double) -> AnalysisFrame? {
        let index = lowerBound(time)
        if times.indices.contains(index - 1), times.indices.contains(index),
           times[index] - times[index - 1] <= Self.maximumGap,
           time - times[index - 1] > Self.exact, times[index] - time > Self.exact {
            let ratio = Float((time - times[index - 1]) / (times[index] - times[index - 1]))
            return Self.blend(frames[index - 1], frames[index], ratio)
        }
        let nearest = [index - 1, index]
            .filter { times.indices.contains($0) }
            .min { abs(times[$0] - time) < abs(times[$1] - time) }
        guard let nearest, abs(times[nearest] - time) <= Self.tolerance else { return nil }
        return frames[nearest]
    }

    /// 同じ顔（枠が重なり点数が同じ）は中間の位置にする。片側にしか無い顔はそのまま残す
    /// （覆いが減らない向きに倒す）。
    private static func blend(_ before: AnalysisFrame, _ after: AnalysisFrame, _ ratio: Float) -> AnalysisFrame {
        var rest = after.faces
        let faces = before.faces.map { face -> FaceLandmarkSet in
            guard let index = rest.firstIndex(where: {
                $0.points.count == face.points.count && $0.boundingBox.intersects(face.boundingBox)
            }) else { return face }
            let other = rest.remove(at: index)
            let points = zip(face.points, other.points).map { a, b in
                FaceLandmark(x: a.x + (b.x - a.x) * ratio, y: a.y + (b.y - a.y) * ratio,
                             z: a.z + (b.z - a.z) * ratio)
            }
            return FaceLandmarkSet(points: points, confidence: min(face.confidence, other.confidence))
        }
        // 3D は近い側をそのまま使う（三角形の並びがコマごとに違う）。無ければもう片側。
        let near = ratio < 0.5 ? before.meshes : after.meshes
        return AnalysisFrame(faces: faces + rest, meshes: near.isEmpty ? before.meshes + after.meshes : near)
    }

    /// 解析結果とキャッシュ（ライブ検出・手動の範囲指定）を合わせる。
    ///
    /// 解析が見つけた顔はキャッシュの同じ顔（遅れた位置）を置き換え、解析に無い顔は残す。
    /// 覆いが減らない向きにだけ合わせる（検出の退行は誤モザイクより重い）。
    public static func faces(analyzed: [FaceLandmarkSet], cached: [FaceLandmarkSet]) -> [FaceLandmarkSet] {
        analyzed + cached.filter { old in
            !analyzed.contains { $0.boundingBox.intersects(old.boundingBox) }
        }
    }

    private func lowerBound(_ time: Double) -> Int {
        var low = 0, high = times.count
        while low < high {
            let middle = (low + high) / 2
            if times[middle] < time { low = middle + 1 } else { high = middle }
        }
        return low
    }
}
