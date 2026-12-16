import AVFoundation
import CryptoKit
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
        let settings = detectionSettings
        let url = (asset as? AVURLAsset)?.url
        analysisTask = Task { [weak self] in
            let key = await AnalysisCache.key(for: url, settings: settings)
            if let cached = await AnalysisCache.load(key) {
                guard !Task.isCancelled else { return }
                self?.analysisTracks[sourceID] = cached
                self?.previewController?.invalidate()
            } else {
                guard !Task.isCancelled else { return }
                self?.analysisProgress = 0
                let scanners = await Self.makeScanners(settings)
                await Self.analyze(asset, sourceID: sourceID, scanners: scanners.list, owner: { [weak self] in self })
                await Self.discard(scanners)
                guard !Task.isCancelled else { return }
                if let track = self?.analysisTracks[sourceID] { await AnalysisCache.save(track, key: key) }
                guard !Task.isCancelled else { return }
            }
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

    /// 並列数は 2 のまま（実機で 3・4 にしても速くならなかった: 40 秒の動画で 2→27.9 秒、3→26.0 秒、4→30.7 秒）。
    nonisolated private static let analysisWorkers = 2

    /// 1 秒に解析するコマ数（間は前後から補う）。15 から半分にしても覆えた割合はほぼ変わらず（63.7→62.2%）、
    /// 解析時間がおよそ半分になる。
    ///
    /// **これ以上は減らさない。** 5 にしても実機の解析は 1〜2 割しか速くならず（40 秒の動画で 27.9→24.0 秒）、
    /// 動画の復号などコマ数に比例しない分が残る。一方、コマの間で顔を 7 割以上覆えない割合は
    /// 2.8→6.2% に増える。低電力モードで切り替える案も同じ理由でやめた。
    private static let analysisFPS = 7.5

    /// 解析用の検出器。生成と破棄に時間がかかるので、どちらも主スレッドの外で行う。
    private final class Scanners: @unchecked Sendable {
        var list: [FaceLandmarking]
        init(_ list: [FaceLandmarking]) { self.list = list }
    }

    /// 素材を区間に分けて並列に解析するので、区間ごとに 1 つ（video モードは時刻順の 1 本の流れが前提）。
    nonisolated private static func makeScanners(_ settings: DetectionSettings) async -> Scanners {
        Scanners((0..<analysisWorkers).map { _ in makeFaceLandmarker(forVideo: true, settings: settings) })
    }

    nonisolated private static func discard(_ scanners: Scanners) async {
        scanners.list = []
    }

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
                async let supplements = supplementBoxes(image)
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

/// 解析結果の保存先（端末の Caches）。下書きは素材を別の場所へコピーするので、場所ではなく中身で引く。
enum AnalysisCache {
    /// 解析の中身（間隔・検出の重ね方）を変えたら上げる。
    private static let version = "1"

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FaceAnalysis", isDirectory: true)
    }

    /// ファイルの大きさと先頭・末尾 1MB、検出設定から作る。読めない素材は nil（保存しない）。
    static func key(for url: URL?, settings: DetectionSettings) async -> String? {
        guard let url, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        // キーの並びを固定しないと、同じ設定でも呼ぶたびに別の鍵になる。
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        defer { try? handle.close() }
        let chunk = 1 << 20
        guard let size = try? handle.seekToEnd(), (try? handle.seek(toOffset: 0)) != nil,
              let head = try? handle.read(upToCount: chunk),
              (try? handle.seek(toOffset: size > UInt64(chunk) ? size - UInt64(chunk) : 0)) != nil,
              let tail = try? handle.read(upToCount: chunk),
              let encodedSettings = try? encoder.encode(settings) else { return nil }
        var hash = SHA256()
        hash.update(data: Data("\(version) \(size) \(ProfileMeshFeature.isEnabled)".utf8))
        hash.update(data: encodedSettings)
        hash.update(data: head)
        hash.update(data: tail)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 単体テストでは読まない（前の実行の結果が、検出の退行を隠すため）。
    static var isEnabled = NSClassFromString("XCTestCase") == nil

    static func load(_ key: String?) async -> AnalysisTrack? {
        guard isEnabled, let key, let data = try? Data(contentsOf: directory.appendingPathComponent(key)) else { return nil }
        return AnalysisTrack(archive: data)
    }

    static func save(_ track: AnalysisTrack, key: String?) async {
        guard let key, let data = track.archived() else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent(key), options: .atomic)
    }
}
