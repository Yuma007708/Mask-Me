import AVFoundation
import MosaicCore
import VideoToolbox

/// 書き出しで足す覆い。解析済みの時刻はプレビューと同じ結果を使い、
/// 解析していない時刻は書き出し中のフレームからその場で探す。
struct ExportSupplement {
    /// 解析済みの覆い（素材ID引き）。
    var tracks: [UUID: SupplementTrack] = [:]
    var renderLayout: TimelineRenderLayout = .identity
    /// その場で探す間隔（コマ）。間は直前の結果を保つ。
    private static let interval = 4
    private var held: [CGRect] = []
    private var age = interval

    // 明示する。`private` の変数があると、Xcode 16.4 では自動の初期化子が外から呼べない。
    init(tracks: [UUID: SupplementTrack] = [:], renderLayout: TimelineRenderLayout = .identity) {
        self.tracks = tracks
        self.renderLayout = renderLayout
    }

    /// このフレームに映る素材 1 つぶん。
    struct Entry {
        var clipID: UUID?
        var sourceID: UUID
        var sourceTime: Double
        var side: TransitionSide?
        var progress: Double?
    }

    /// - Parameters:
    ///   - entries: 適用区間内の素材だけ。
    ///   - drawn: このフレームで覆う顔（重なる覆いは足さない）。
    ///   - unselected: 選択から外した顔の枠（ここには足さない）。
    mutating func paths(_ buffer: CVPixelBuffer, entries: [Entry], overlap: TransitionKind?,
                        drawn: [FaceLandmarkSet], unselected: [CGRect]) -> [FaceMaskBuilder.RegionPath] {
        guard !entries.isEmpty else { return [] }
        var faces: [FaceLandmarkSet] = []
        var missing = false
        for entry in entries {
            guard let boxes = tracks[entry.sourceID]?.boxes(at: entry.sourceTime) else {
                missing = true
                continue
            }
            let placed = renderLayout.remap(boxes.map(SupplementFaces.face), clipID: entry.clipID)
            if let overlap, let side = entry.side, let progress = entry.progress {
                faces += overlap.visibleLandmarks(placed, progress: progress, side: side)
            } else {
                faces += placed
            }
        }
        if missing {
            // 出力フレーム（合成済み）から探すので写像は要らない。
            if age >= Self.interval {
                held = Self.detect(buffer)
                age = 0
            }
            age += 1
            faces += held.map(SupplementFaces.face)
        } else {
            age = Self.interval
        }
        let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        return SupplementFaces.uncovered(faces, by: drawn)
            .filter { face in
                let box = face.boundingBox
                return !unselected.contains { $0.contains(CGPoint(x: box.midX, y: box.midY)) }
            }
            .map { SupplementFaces.path($0, in: size) }
    }

    /// 解析と同じ幅 800 に縮めて探す。
    private static func detect(_ buffer: CVPixelBuffer) -> [CGRect] {
        var full: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &full)
        guard let full else { return [] }
        guard full.width > 800 else { return VisionFaceSupplement.boxes(in: full) }
        let height = full.height * 800 / full.width
        let context = CGContext(data: nil, width: 800, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.draw(full, in: CGRect(x: 0, y: 0, width: 800, height: height))
        return context?.makeImage().map(VisionFaceSupplement.boxes) ?? []
    }
}
