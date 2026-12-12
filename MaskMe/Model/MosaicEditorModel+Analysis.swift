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
        // 素材を区間に分けて並列に解析する。検出器は区間ごと（video モードは時刻順の 1 本の流れが前提）。
        let scanners = (0..<Self.analysisWorkers).map { _ in
            makeFaceLandmarker(forVideo: true, settings: detectionSettings)
        }
        analysisTask = Task { [weak self] in
            await Self.analyze(asset, sourceID: sourceID, scanners: scanners, owner: { [weak self] in self })
            guard !Task.isCancelled else { return }
            self?.analysisTask = nil
            self?.analysisProgress = nil
            self?.startAnalysisIfNeeded()
        }
    }

    func cancelAnalysis() {
        analysisTask?.cancel()
        analysisTask = nil
        analyzedSourceIDs = []
        analysisTracks = [:]
        analysisProgress = nil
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

    private static let analysisWorkers = 2
    private static let analysisFPS = 15.0
    private static let supplementStride = 2

    nonisolated private static func supplementBoxes(_ cg: CGImage) async -> [CGRect]? {
        VisionFaceSupplement.boxes(in: cg)
    }

    /// 解析のループ。画面を閉じた後まで model を生かさないよう、1 コマごとに `owner` を引き直す。
    private static func analyze(_ asset: AVAsset, sourceID: UUID, scanners: [FaceLandmarking],
                                owner: @escaping @MainActor () -> MosaicEditorModel?) async {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await asset.load(.duration).seconds, duration > 0 else { return }
        let nominal = (try? await track.load(.nominalFrameRate)) ?? 30
        let step = 1.0 / min(max(Double(nominal), 1), analysisFPS)
        let times = (0..<Int((duration / step).rounded(.up))).map { Double($0) * step }
        let chunk = (times.count + scanners.count - 1) / scanners.count
        owner()?.analysisProgress = 0
        var done = 0
        var drawnAt = Date.distantPast
        let report: @MainActor (AnalysisFrame, [CGRect]?, Double) -> Void = { result, supplements, time in
            guard let model = owner() else { return }
            done += 1
            model.analysisTracks[sourceID, default: AnalysisTrack()].insert(result, at: time)
            if let supplements {
                model.analysisTracks[sourceID, default: AnalysisTrack()].supplements.insert(supplements, at: time)
            }
            model.analysisProgress = Double(done) / Double(times.count)
            // 停止中に解析が届いたら、見えているコマを描き直す。
            if Date().timeIntervalSince(drawnAt) > 0.5, !model.isPlaying {
                drawnAt = Date()
                model.previewController?.invalidate()
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for (index, scanner) in scanners.enumerated() {
                let slice = Array(times.dropFirst(index * chunk).prefix(chunk))
                group.addTask { @MainActor in
                    await analyze(asset, times: slice, scanner: scanner, owner: owner, report: report)
                }
            }
        }
        if let model = owner(), !model.isPlaying { model.previewController?.invalidate() }
    }

    private static func analyze(_ asset: AVAsset, times: [Double], scanner: FaceLandmarking,
                                owner: @MainActor () -> MosaicEditorModel?,
                                report: @MainActor (AnalysisFrame, [CGRect]?, Double) -> Void) async {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: 800, height: 800 * 4)
        var next = 0
        // まとめて要求すると順に復号するので、1 枚ずつ取り出すよりずっと速い。
        // 再生などで中断したら、続きから要求し直す。
        while next < times.count {
            while owner()?.isBusyForAnalysis == true {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !Task.isCancelled, owner() != nil else { return }
            let batch = times[next..<min(next + 15, times.count)]
            // 丸めがコマの境目の手前に落ちると取り出しに失敗するので、少し内側を指す。
            let requests = batch.map { CMTime(seconds: $0 + 0.002, preferredTimescale: 60_000) }
            for await decoded in generator.images(for: requests) {
                guard !Task.isCancelled, owner()?.isBusyForAnalysis == false else { break }
                let time = times[next]
                next += 1
                guard let image = try? decoded.image else { continue }
                // 追加の覆いは 1 コマおき（間は `SupplementTrack` が前後から補う）。
                async let supplements = (next - 1) % supplementStride == 0 ? supplementBoxes(image) : nil
                let result = await analyzeFrame(image, at: time, scanner: scanner)
                let boxes = await supplements
                guard !Task.isCancelled else { return }
                report(result, boxes, time)
            }
        }
    }

    private var isBusyForAnalysis: Bool { isPlaying || activeExporter != nil }

    nonisolated private static func analyzeFrame(_ cg: CGImage, at time: Double,
                                                 scanner: FaceLandmarking) async -> AnalysisFrame {
        autoreleasepool {
            let image = UIImage(cgImage: cg)
            let faces = scanner.allLandmarks(in: image, timestampMs: Int(time * 1000))
            let meshes = ProfileMeshFeature.isEnabled
                ? profileMeshes(scanner: scanner, image: image, faces: faces, unselected: []) : []
            return AnalysisFrame(faces: faces, meshes: meshes)
        }
    }
}
