import AVFoundation
import MosaicCore
import UIKit

/// 動画の全コマを裏で先に解析する（書き出しと同じ全画面検出 + 横顔 3D）。
///
/// ライブ検出は描画より遅れるので、再生中のモザイクは速い動きや横顔で顔に追いつかない。
/// 解析が済んだコマは、再生・停止とも解析結果をそのまま表示する。検出キャッシュには書かない。
extension MosaicEditorModel {
    /// まだ解析していない動画素材を 1 本ずつ解析する。何度呼んでもよい。
    func startAnalysisIfNeeded() {
        guard mode == .video, analysisTask == nil, didSeedFaces else { return }
        guard let clip = clips.first(where: { !analyzedSourceIDs.contains($0.sourceID) }),
              timeline.sources[clip.sourceID]?.kind != .photo,
              let asset = sources[clip.sourceID] else { return }
        let sourceID = clip.sourceID
        analyzedSourceIDs.insert(sourceID)
        let scanner = makeFaceLandmarker(forVideo: true, settings: detectionSettings)
        analysisTask = Task { [weak self] in
            await Self.analyze(asset, sourceID: sourceID, scanner: scanner, owner: { [weak self] in self })
            guard !Task.isCancelled else { return }
            self?.analysisTask = nil
            self?.startAnalysisIfNeeded()
        }
    }

    func cancelAnalysis() {
        analysisTask?.cancel()
        analysisTask = nil
        analyzedSourceIDs = []
        analysisTracks = [:]
    }

    /// 解析が済んでいるコマの 3D メッシュ（合成フレーム基準）。未解析・重なり区間は nil。
    func analyzedProfileMeshes(at time: Double) -> [ProfileMeshFrame]? {
        guard mapping.sourceLocations(at: time).count < 2 else { return nil }
        let resolved = resolveSourceLocation(atComposition: time)
        guard let frame = analysisTracks[resolved.sourceID]?.frame(at: resolved.time) else { return nil }
        guard ProfileMeshFeature.isEnabled,
              isMosaicActive(clipID: resolved.clipID, sourceID: resolved.sourceID,
                             sourceTime: resolved.time) else { return [] }
        let unselected = unselectedFaces(at: time).map(\.boundingBox)
        return frame.meshes.compactMap { mesh in
            let placed = renderLayout.remap(
                [FaceLandmarkSet(points: mesh.posedUV.map { FaceLandmark(x: $0.x, y: $0.y, z: 0) },
                                 confidence: 1)], clipID: resolved.clipID)[0]
            // 選択から外した顔は 3D でも覆わない。
            let box = placed.boundingBox
            guard !unselected.contains(where: { $0.contains(CGPoint(x: box.midX, y: box.midY)) }) else { return nil }
            return ProfileMeshFrame(frontalUV: mesh.frontalUV,
                                    posedUV: placed.points.map { SIMD2($0.x, $0.y) },
                                    triangles: mesh.triangles)
        }
    }

    /// 解析のループ。画面を閉じた後まで model を生かさないよう、1 コマごとに `owner` を引き直す。
    private static func analyze(_ asset: AVAsset, sourceID: UUID, scanner: FaceLandmarking,
                                owner: @MainActor () -> MosaicEditorModel?) async {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await asset.load(.duration).seconds, duration > 0 else { return }
        let nominal = (try? await track.load(.nominalFrameRate)) ?? 30
        // 60fps 以上の素材も 30fps で解析する（`AnalysisTrack.tolerance` が埋める）。
        let step = 1.0 / Double(min(max(nominal, 1), 30))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: 800, height: 800 * 4)
        var drawnAt = Date.distantPast
        // 時刻順に回す（video モードの検出は時刻が単調に増える前提で、飛ばし飛ばしだと精度が落ちる）。
        for index in 0..<Int((duration / step).rounded(.up)) {
            // 再生と書き出しにはデコーダを譲る（奪い合うと実機で取り出しが失敗し続ける）。
            while owner()?.isBusyForAnalysis == true {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !Task.isCancelled, owner() != nil else { return }
            let time = Double(index) * step
            guard let result = await analyzeFrame(generator: generator, at: time, scanner: scanner),
                  !Task.isCancelled, let model = owner() else { continue }
            model.analysisTracks[sourceID, default: AnalysisTrack()].insert(result, at: time)
            // 停止中に解析が届いたら、見えているコマを描き直す。
            if Date().timeIntervalSince(drawnAt) > 0.5, !model.isPlaying {
                drawnAt = Date()
                model.previewController?.invalidate()
            }
        }
        if let model = owner(), !model.isPlaying { model.previewController?.invalidate() }
    }

    private var isBusyForAnalysis: Bool { isPlaying || activeExporter != nil }

    nonisolated private static func analyzeFrame(generator: AVAssetImageGenerator, at time: Double,
                                                 scanner: FaceLandmarking) async -> AnalysisFrame? {
        guard let cg = try? await generator.image(
            at: CMTime(seconds: time, preferredTimescale: 600)).image else { return nil }
        return autoreleasepool {
            let image = UIImage(cgImage: cg)
            let faces = scanner.allLandmarks(in: image, timestampMs: Int(time * 1000))
            let meshes = ProfileMeshFeature.isEnabled
                ? profileMeshes(scanner: scanner, image: image, faces: faces, unselected: []) : []
            return AnalysisFrame(faces: faces, meshes: meshes)
        }
    }
}
