#if canImport(MediaPipeTasksVision)
import MosaicCore
import UIKit

extension MediaPipeFaceLandmarkerAdapter {
    /// 補助 bbox 検出器の枠に顔の肌があるか。胸・腹を拾った枠は MediaPipe が 478 点を描いてしまい、
    /// 形の検査も通ることがある（実機で首〜腹のモザイクになった）。
    /// 肌判定の資材が無ければ `true`（従来どおり通す）。
    func looksLikeFace(_ box: CGRect, in image: UIImage) -> Bool {
        guard let cg = image.cgImage, let mask = profileSkinMask(in: image, around: box) else { return true }
        let (width, height) = (CGFloat(cg.width), CGFloat(cg.height))
        return ProfileMeshSelector.isFaceCandidate(
            mask: mask,
            pixelBox: [Float(box.minX * width), Float(box.minY * height),
                       Float(box.maxX * width), Float(box.maxY * height)],
            minimumFraction: ProfileMeshSelector.supplementFaceSkinFraction)
    }

    /// 2 つ以上見つかったときに、顔の肌が無いもの（胸・腹の誤検出）を出口で落とす。
    /// 追跡やタイル走査など、補助検出器以外の経路から混ざる分も止める。
    /// **1 つしか無いとき、全部が落ちるときは触らない**（実顔を消さない側）。
    func droppingSkinlessFaces(_ faces: [FaceLandmarkSet], in image: UIImage) -> [FaceLandmarkSet] {
        guard faces.count > 1 else { return faces }
        let kept = faces.filter { looksLikeFace($0.boundingBox, in: image) }
        return kept.isEmpty ? faces : kept
    }
}
#endif
