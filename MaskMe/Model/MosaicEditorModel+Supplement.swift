import MosaicCore
import UIKit

/// 解析で足した覆い（`SupplementFaces`）をプレビューの描画へ渡す。
extension MosaicEditorModel {
    /// この合成時刻に足す覆いの塗り。素材別に適用区間と顔の選択を反映する。
    func supplementPaths(for size: CGSize, atComposition time: Double) -> [FaceMaskBuilder.RegionPath] {
        // 顔を 1 つも選んでいないときは何も足さない。
        guard faceMosaicOn, detectedFaces.isEmpty || detectedFaces.contains(where: \.isSelected) else { return [] }
        let detected = displayFaces(at: time)
        let unselected = unselectedFaces(at: time).map(\.boundingBox)
        let overlap = mapping.overlap(at: time)
        let locations = mapping.sourceLocations(at: time)
        let entries: [ExportSupplement.Entry]
        if locations.count >= 2 {
            entries = locations.map {
                ExportSupplement.Entry(
                    clipID: $0.location.clipID, sourceID: $0.location.sourceID,
                    sourceTime: timeline.clampedSourceTime($0.location.time, sourceID: $0.location.sourceID),
                    side: $0.side, progress: $0.progress)
            }
        } else {
            let resolved = resolveSourceLocation(atComposition: time)
            entries = [ExportSupplement.Entry(clipID: resolved.clipID, sourceID: resolved.sourceID,
                                              sourceTime: resolved.time)]
        }
        let faces = entries.flatMap { entry -> [FaceLandmarkSet] in
            guard isMosaicActive(clipID: entry.clipID, sourceID: entry.sourceID, sourceTime: entry.sourceTime),
                  let boxes = analysisTracks[entry.sourceID]?.supplements.boxes(at: entry.sourceTime) else { return [] }
            let placed = renderLayout.remap(boxes.map(SupplementFaces.face), clipID: entry.clipID)
            guard let overlap, let side = entry.side, let progress = entry.progress else { return placed }
            return overlap.kind.visibleLandmarks(placed, progress: progress, side: side)
        }
        return SupplementFaces.uncovered(faces, by: detected)
            .filter { face in
                let box = face.boundingBox
                return !unselected.contains { $0.contains(CGPoint(x: box.midX, y: box.midY)) }
            }
            .map { SupplementFaces.path($0, in: size) }
    }
}
