import MosaicCore
import UIKit

/// 検出済みのフレームに対する横顔 3D メッシュ（プレビュー用）。
///
/// ライブ検出はキャッシュにあるフレームを飛ばすので、そこで 3D を作るだけだと
/// **停止・シークしたフレームや 2 周目の再生に 3D が載らず**、鼻・唇・あごが出る
/// （書き出しは毎回作るので食い違う）。ここで 3D だけを作り直す。検出キャッシュには触れない。
extension MosaicEditorModel {
    /// 顔の選択から外した顔（合成フレーム基準）。3D で覆い直さないための除外に使う。
    func unselectedFaces(at time: Double) -> [FaceLandmarkSet] {
        let selected = selectedLandmarks(at: time).map(\.boundingBox)
        return displayFaces(at: time).filter { !selected.contains($0.boundingBox) }
    }

    func shouldBuildProfileMeshes(at time: Double) -> Bool {
        guard mode == .video, faceMosaicOn, !isPlaying, !profileMeshInFlight, !liveDetectionInFlight,
              ProfileMeshResources.isAvailable,
              mapping.sourceLocations(at: time).count < 2 else { return false }
        guard analyzedProfileMeshes(at: time) == nil else { return false }
        // 停止中のそのフレームで 1 回だけ。
        guard let last = liveProfileMeshes?.time else { return true }
        return abs(last - time) > 0.001
    }

    func submitPreviewFrameForProfile(_ cgImage: CGImage, at time: Double) {
        profileMeshInFlight = true
        let generation = timelineGeneration
        let faces = displayFaces(at: time)
        let unselected = unselectedFaces(at: time)
        liveDetectionQueue.async { [weak self, liveScanner] in
            let meshes = Self.profileMeshes(scanner: liveScanner, image: UIImage(cgImage: cgImage),
                                            faces: faces, unselected: unselected)
            Task { @MainActor in
                guard let self else { return }
                self.profileMeshInFlight = false
                guard generation == self.timelineGeneration else { return }
                self.liveProfileMeshes = (time, meshes)
                self.previewController?.invalidate()
            }
        }
    }
}
