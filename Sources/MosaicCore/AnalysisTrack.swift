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

    private var times: [Double] = []
    private var frames: [AnalysisFrame] = []

    public init() {}

    public var count: Int { times.count }

    public mutating func insert(_ frame: AnalysisFrame, at time: Double) {
        let index = lowerBound(time)
        if index < times.count, times[index] == time {
            frames[index] = frame
        } else {
            times.insert(time, at: index)
            frames.insert(frame, at: index)
        }
    }

    public func frame(at time: Double) -> AnalysisFrame? {
        let index = lowerBound(time)
        let nearest = [index - 1, index]
            .filter { times.indices.contains($0) }
            .min { abs(times[$0] - time) < abs(times[$1] - time) }
        guard let nearest, abs(times[nearest] - time) <= Self.tolerance else { return nil }
        return frames[nearest]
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
