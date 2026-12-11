import AVFoundation
import CoreImage
import CoreVideo
import UIKit
import MosaicCore

#if canImport(Metal)
import Metal

/// リアルタイム撮影のフレーム処理層。カメラの生フレームを受け取り、
/// ライブ顔検出（`liveLandmarks`: ROI 再検出 + フロー橋渡し）→ オプトアウト選択
/// フィルタ → Metal モザイク描画、をフレームごとに行い、プレビュー画像と
/// 録画用の焼き込み済みバッファを生成する。
///
/// 「プレビューに映った = 保存される」の一致保証: 録画中はレコーダー用に描画した
/// 焼き込み済みバッファ **そのもの** からプレビュー画像を作る。プレビューと保存で
/// 別々にレンダリングしないため、見えたものと違う映像が保存されることがない。
///
/// スレッド規約: `process(sampleBuffer:)` は映像キャプチャキューから直列に呼ばれる。
/// 検出は専用キューで非同期に回し（フレーム処理を塞がない）、共有状態は
/// `stateLock` で守る。設定系プロパティはメインスレッドから `stateLock` 経由で更新。
final class CameraMosaicPipeline {
    /// プレビュー画像（呼び出しスレッドはフレーム処理キュー。UI 側で main へ hop する）。
    var onPreviewImage: ((UIImage) -> Void)?
    /// 検出顔数と OFF 数の変化通知（UI バッジ用）。フレーム処理キューから呼ばれる。
    var onFaceCountChange: ((_ detected: Int, _ unmasked: Int) -> Void)?

    let renderer: MosaicRenderer
    private let scanner: FaceLandmarking
    let ciContext: CIContext
    private var textureCache: CVMetalTextureCache?
    private let detectionQueue = DispatchQueue(label: "com.maskme.camera.detection")

    /// 毎フレーム前進層（stateLock 内でのみ触る）。検出(10Hz)間のフレームを
    /// フロー変換で前進させ、モザイクを顔に貼り付かせ続ける。
    private let propagator = LiveFacePropagator()
    /// フロートラッカー束（videoQueue 専有。ロック不要）。
    private let advancer = CameraFlowAdvancer()

    private let stateLock = NSLock()
    /// 478 点が外れた横顔の 3D メッシュ（検出キュー上で作り、検出時刻つきで持つ。`stateLock` で守る）。
    /// 機能フラグ・資源が無ければ常に空。検出（10Hz）に相乗りするので、鮮度は `profileFreshnessSeconds` で切る。
    private var liveProfileMeshes: (time: Double, meshes: [ProfileMeshFrame])?
    private static let profileFreshnessSeconds = 0.35
    /// 今のフレームに重ねる横顔メッシュ。**`videoQueue` 上でだけ**読み書きする（描画関数が参照する）。
    var frameProfileMeshes: [ProfileMeshFrame] = []
    private var selection = CameraFaceSelection()
    /// 描画対象の顔添字（`propagator.faces` 基準）。検出合流・タップ時に更新。
    private var maskedIdx: [Int] = []
    /// 検出合流後、次フレームでフロートラッカーを蒔き直すフラグ。
    private var pendingReseed = false
    private var detectionInFlight = false
    private var lastDetectionSeconds = -Double.greatestFiniteMagnitude
    /// 人物署名を測った最後の時刻（`signatureInterval` の間引き用）。
    private var lastSignatureSeconds = -Double.greatestFiniteMagnitude
    private var lastNonEmptySeconds = -Double.greatestFiniteMagnitude
    private var recorder: CameraRecorder?
    private var pendingRecordingIncludesAudio: Bool?
    private var photoCompletion: ((UIImage?) -> Void)?
    private var blockSize: Float = 28
    /// 検出間隔（秒）。発熱時にビューモデルが引き上げる。
    private var detectionInterval = 0.1

    private var startSeconds: Double?
    private var configuredFPS = 30
    /// 横長バッファを縦長へ回転する自前フォールバック用のバッファプール。
    /// コネクションの `videoRotationAngle` はカメラ/フォーマットによって非対応が
    /// ありうる（実機報告: フロントだけ 90 度ずれる）ため、デバイス差に依存しない
    /// 最終防衛としてパイプライン側でも向きを保証する。
    var portraitPool: CVPixelBufferPool?
    var portraitPoolSize = CGSize.zero
    #if DEBUG
    /// 実機診断用: フレーム寸法が変わったときだけログを出す（縦長=回転適用済みの確認）。
    private var lastLoggedFrameSize = CGSize.zero
    #endif

    /// プレビュー描画の最大幅。粗さスライダーの基準幅
    /// （`MosaicRenderer.referenceFrameWidth`）に合わせる。`MosaicPreviewController`
    /// の縮小幅と同じ由来で、素の定数を書くと片方だけ変えたときに
    /// プレビューとカメラで粗さが食い違う。
    static let previewMaxWidth = Double(MosaicRenderer.referenceFrameWidth)
    /// 非録画時、検出全滅がこの秒数続いたらモザイクを消す。録画中は消さない
    /// （焼き込みは不可逆のため、最後の位置に置きつづける安全側挙動）。
    private static let lostGraceSeconds = 0.5
    /// 人物署名を測る間隔（秒）。SFace の推論は検出より重く、毎回の検出（10Hz）で
    /// 回すと発熱と検出遅延に効いてくる。署名の役目は OFF トラックの乗り移り拒否で、
    /// 数フレーム遅れても取り返しがつく（拒否できなかったフレームは従来どおり
    /// 位置だけの判定＝現行の挙動）ため間引く。
    private static let signatureInterval = 0.5

    init?(settings: DetectionSettings) {
        guard let renderer = try? MosaicRenderer() else { return nil }
        self.renderer = renderer
        self.scanner = makeFaceLandmarker(forVideo: false, settings: settings)
        self.ciContext = CIContext(
            mtlDevice: renderer.device, options: [.useSoftwareRenderer: false])
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, renderer.device, nil, &textureCache)
    }

    // MARK: - メインスレッドから呼ぶ制御

    func setBlockSize(_ value: Float) {
        withLock { blockSize = value }
    }

    func setDetectionInterval(_ value: Double) {
        withLock { detectionInterval = value }
    }

    func setFrameRate(_ fps: Int) {
        withLock { configuredFPS = fps }
    }

    /// タップ位置（正規化・非ミラー座標）の顔の ON/OFF を切り替える。
    /// 判定対象は前進済みの現フレーム推定なので、動いている顔にも正しく当たる。
    /// - Returns: 切替後の状態（true=ON に戻した / false=OFF にした）、顔なしは nil。
    func toggleFace(atNormalized point: CGPoint) -> Bool? {
        withLock {
            let faces = propagator.faces
            let result = selection.toggle(at: point, in: faces)
            maskedIdx = selection.maskedIndices(from: faces)
            return result
        }
    }

    /// 次の映像フレームから録画を開始する（レコーダーはフレーム実寸で遅延生成）。
    func startRecording(includeAudio: Bool) {
        withLock { pendingRecordingIncludesAudio = includeAudio }
    }

    /// 録画を止め、確定処理用のレコーダーを返す（呼び出し側が finish/cancel する）。
    func stopRecording() -> CameraRecorder? {
        withLock {
            let r = recorder
            recorder = nil
            pendingRecordingIncludesAudio = nil
            return r
        }
    }

    /// 次のフレームを写真として焼き込み撮影する。
    func capturePhoto(completion: @escaping (UIImage?) -> Void) {
        withLock { photoCompletion = completion }
    }

    /// カメラ切替・画面終了時に追跡と選択を初期化する（時系列が変わるため）。
    /// フロートラッカー（videoQueue 専有）はここでは触らず、pendingReseed で
    /// 次フレームに空の蒔き直しをさせて破棄する。
    func resetTracking() {
        detectionQueue.async { [scanner] in scanner.resetLiveTracking() }
        withLock {
            selection.reset()
            propagator.reset()
            maskedIdx = []
            pendingReseed = true
            lastNonEmptySeconds = -Double.greatestFiniteMagnitude
            // 次の検出で必ず署名を測り直す（カメラ切替で写る人が変わりうる）
            lastSignatureSeconds = -Double.greatestFiniteMagnitude
        }
    }

    // MARK: - フレーム処理（映像キャプチャキュー）

    // フェーズ2でこのファイルに本格的に手を入れる際に解消する予定の構造的負債
    // swiftlint:disable:next cyclomatic_complexity
    func process(sampleBuffer: CMSampleBuffer) {
        guard let rawBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let cache = textureCache else { return }
        // コネクションの回転が効かなかったフレームはここで縦長に正規化する
        let pixelBuffer = normalizedPortraitBuffer(rawBuffer)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        #if DEBUG
        let frameSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer),
                               height: CVPixelBufferGetHeight(pixelBuffer))
        if frameSize != lastLoggedFrameSize {
            lastLoggedFrameSize = frameSize
            let rotated = rawBuffer !== pixelBuffer
            print("[MMCAM] frame=\(Int(frameSize.width))x\(Int(frameSize.height)) "
                  + "rotationFallback=\(rotated)")
        }
        #endif
        if startSeconds == nil { startSeconds = pts.seconds }
        let t = pts.seconds - (startSeconds ?? 0)

        // 検出スロットル判定を先に行い、縮小画像（検出とフローで共有）は
        // どちらかが必要なフレームだけ生成する。
        let shouldDetect = claimDetectionSlot(at: t)
        let needsFlow = withLock { !propagator.isEmpty || pendingReseed }
        var scaledCG: CGImage?
        if shouldDetect || needsFlow {
            scaledCG = downscaledCGImage(
                from: pixelBuffer, maxWidth: MosaicEditorModel.liveDetectionTargetWidth)
        }

        // 毎フレームのフロー前進（検出発行より先: begin 時点 = このフレーム）
        if needsFlow, let cg = scaledCG {
            advanceFlow(cg: cg)
        }
        if shouldDetect {
            if let cg = scaledCG {
                // 原寸バッファも渡す（署名を測るフレームだけ検出キュー上で変換される）。
                dispatchDetection(cg: cg, fullResolution: pixelBuffer, at: t)
            } else {
                withLock { detectionInFlight = false }
            }
        }

        struct FrameJob {
            let faces: [FaceLandmarkSet]
            let options: [MosaicRenderer.FaceRenderOption]
            let block: Float
            let recorder: CameraRecorder?
            let photoCompletion: ((UIImage?) -> Void)?
            let profileMeshes: [ProfileMeshFrame]
        }
        let job = withLock { () -> FrameJob in
            // 録画開始要求はフレーム実寸が要るのでここで具現化する
            if let includeAudio = pendingRecordingIncludesAudio, recorder == nil {
                let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer),
                                  height: CVPixelBufferGetHeight(pixelBuffer))
                recorder = try? CameraRecorder(
                    size: size, fps: configuredFPS, includeAudio: includeAudio)
                pendingRecordingIncludesAudio = nil
            }
            let cb = photoCompletion
            photoCompletion = nil
            // 前進済みの現フレーム推定から描画対象（オプトアウト除外後）を抜き出し、
            // 速度・外挿状態に応じたマスクマージンを顔ごとに算出する
            let all = propagator.faces
            var faces: [FaceLandmarkSet] = []
            var options: [MosaicRenderer.FaceRenderOption] = []
            for index in maskedIdx where all.indices.contains(index) {
                faces.append(all[index])
                options.append(renderOption(forTrackAt: index))
            }
            let fresh = liveProfileMeshes.flatMap { t - $0.time <= Self.profileFreshnessSeconds ? $0.meshes : nil }
            return FrameJob(faces: faces, options: options, block: blockSize,
                            recorder: recorder, photoCompletion: cb, profileMeshes: fresh ?? [])
        }
        renderer.params = MosaicParams(block: job.block)
        frameProfileMeshes = job.profileMeshes

        if let activeRecorder = job.recorder {
            renderRecordingFrame(
                pixelBuffer: pixelBuffer, pts: pts, faces: job.faces, options: job.options,
                recorder: activeRecorder, photoCompletion: job.photoCompletion, cache: cache)
        } else if let photoCb = job.photoCompletion {
            renderPhotoFrame(pixelBuffer: pixelBuffer, faces: job.faces, options: job.options,
                             completion: photoCb, cache: cache)
        } else {
            renderPreviewOnlyFrame(pixelBuffer: pixelBuffer, faces: job.faces,
                                   options: job.options)
        }
    }

    /// トラックの速度・外挿状態から顔ごとの描画オプションを作る（stateLock 内で呼ぶ）。
    /// - 速い顔ほど凸包マージンを広げる（1 フレーム分の残差ラグを吸収）。
    /// - フロー外挿中は不確かさに応じてさらに漸増し、余白ゼロのメッシュ経路は
    ///   余白のある凸包マスクへ降格する（原本レス設計の露出防止を最優先）。
    private func renderOption(forTrackAt index: Int) -> MosaicRenderer.FaceRenderOption {
        let extrapolating = propagator.extrapolationFrames(at: index)
        let dilation = Self.baseDilation
            + min(0.06, propagator.speed(at: index) * 1.5)
            + min(0.06, CGFloat(extrapolating) * 0.015)
        return MosaicRenderer.FaceRenderOption(
            dilation: dilation, forceConvexHull: extrapolating > 0)
    }

    /// 静止時の凸包マージン（FaceMaskBuilder の既定と同じ顔幅 4%）。
    private static let baseDilation: CGFloat = 0.04

    /// マイク音声（音声キャプチャキュー）。録画中のみレコーダーへ流す。
    func processAudio(sampleBuffer: CMSampleBuffer) {
        let activeRecorder = withLock { recorder }
        activeRecorder?.appendAudio(sampleBuffer)
    }

    // MARK: - フロー前進（毎フレーム・videoQueue）

    /// 全トラックを現フレームへ前進させ、検出合流直後なら補正済み bbox で
    /// フロートラッカーを蒔き直す。`cg` は検出と同じ縮小画像
    /// （observations の座標系はこの縮小 px。propagator へ同じサイズを渡す）。
    private func advanceFlow(cg: CGImage) {
        #if DEBUG
        let started = CFAbsoluteTimeGetCurrent()
        #endif
        // cg は既に縮小済みなので MMGrayFrame では再縮小しない（長辺そのまま）
        guard let frame = MMGrayFrame(
            image: UIImage(cgImage: cg),
            maxLongSide: Double(max(cg.width, cg.height))) else { return }
        let observations = advancer.advance(frame: frame)
        let size = CGSize(width: cg.width, height: cg.height)
        let reseedBoxes = withLock { () -> [CGRect]? in
            propagator.advance(observations: observations, imageSize: size)
            guard pendingReseed else { return nil }
            pendingReseed = false
            return propagator.boundingBoxes
        }
        if let reseedBoxes {
            advancer.reseed(frame: frame, faceBoxes: reseedBoxes)
        }
        #if DEBUG
        logFlowCost(CFAbsoluteTimeGetCurrent() - started)
        #endif
    }

    #if DEBUG
    private var flowCostSum = 0.0
    private var flowCostCount = 0
    /// 実機診断用: フロー前進の平均所要時間を約 5 秒ごとに出す。
    private func logFlowCost(_ elapsed: Double) {
        flowCostSum += elapsed
        flowCostCount += 1
        if flowCostCount >= 150 {
            let avgMs = flowCostSum / Double(flowCostCount) * 1000
            print(String(format: "[MMCAM] flowAdvance avg=%.2fms faces=%d",
                         avgMs, withLock { propagator.count }))
            flowCostSum = 0
            flowCostCount = 0
        }
    }
    #endif

    // MARK: - 検出（10Hz・detectionQueue）

    /// 検出スロットルの判定と in-flight ガードの獲得。
    private func claimDetectionSlot(at t: Double) -> Bool {
        withLock {
            guard !detectionInFlight, t - lastDetectionSeconds >= detectionInterval else {
                return false
            }
            detectionInFlight = true
            lastDetectionSeconds = t
            return true
        }
    }

    /// このフレームで人物署名を測るか（間引き判定）。測ると決めた時点で時刻を進める。
    private func claimSignatureSlot(at t: Double) -> Bool {
        guard FaceSignatureProvider.shared.isAvailable else { return false }
        return withLock {
            guard t - lastSignatureSeconds >= Self.signatureInterval else { return false }
            lastSignatureSeconds = t
            return true
        }
    }

    /// - Parameter fullResolution: 署名の切り出し元。**署名は原寸から測る**（理由は
    ///   `FaceSignatureProvider.signatures(for:detection:native:)` の doc）。
    ///
    ///   **変換は映像キューではなく検出キューで、署名を測るフレームだけ行う**
    ///   （`signatureInterval` ＝ 0.5 秒に 1 回）。映像キューでやると、描画・録画の
    ///   フレーム処理が 0.5 秒ごとに原寸変換ぶん待たされてコマ落ちになる。
    ///
    ///   ここでは署名を検出と同じキューで直列に測る（プレビュー側は
    ///   `liveSignatureQueue` へ外している）。カメラは
    ///   `selection.maskedIndices(from:signatures:)` が**この検出サイクルの中で**
    ///   署名を必要とするため——遅らせると、その 1 サイクルは位置追跡だけで
    ///   「誰を隠すか」を決めることになり、乗り移り防止の保証が変わる。
    ///
    ///   バッファは検出ブロックの**先頭で**写し取り、すぐ手放す
    ///   （キャプチャセッションのフレームを長く握るとプールが枯渇する）。
    private func dispatchDetection(cg: CGImage, fullResolution: CVPixelBuffer, at t: Double) {
        // 以降のフレーム間変換が累積され、完了時に「古い検出結果」を現フレームへ補正する
        let token = withLock { propagator.beginDetection() }
        let wantsSignatures = claimSignatureSlot(at: t)
        detectionQueue.async { [weak self] in
            guard let self else { return }
            let nativeCG = wantsSignatures
                ? self.downscaledCGImage(from: fullResolution, maxWidth: .infinity) : nil
            let image = UIImage(cgImage: cg)
            let result = self.scanner.liveLandmarks(in: image, atMediaSeconds: t)
            let detectionSize = CGSize(width: cg.width, height: cg.height)
            // 478 点が外れた横顔の 3D メッシュ（フラグ・資源が無ければ空で即戻る）。録画中の焼き込みにも掛かる。
            let profile = ProfileMeshResources.service == nil
                ? [] : MosaicEditorModel.profileMeshes(scanner: self.scanner, image: image, faces: result.faces)
            // 署名は**実検出のフレームでだけ**測る。フロー橋渡し由来の顔は位置が
            // 近似なので、切り出しがずれた顔から作った署名で人物を判断してしまう。
            // ロック外で測る（推論が重く、フレーム処理を待たせられない）。
            let signatures: [FaceSignature?] =
                (wantsSignatures && !result.bridgedByFlow && !result.faces.isEmpty)
                ? FaceSignatureProvider.shared.signatures(
                    for: result.faces, detection: image, native: { nativeCG })
                : []
            var counts: (detected: Int, unmasked: Int) = (0, 0)
            self.withLock {
                self.liveProfileMeshes = (t, profile)
                if !result.faces.isEmpty {
                    self.propagator.completeDetection(
                        token: token, faces: result.faces, imageSize: detectionSize)
                    self.lastNonEmptySeconds = t
                    // `completeDetection` は検出顔と同じ順・同じ件数でトラックを組み直す
                    // ので、`signatures` の添字がそのまま `propagator.faces` に対応する。
                    self.maskedIdx = self.selection.maskedIndices(
                        from: self.propagator.faces, signatures: signatures)
                    self.pendingReseed = true
                } else {
                    // 検出全滅（フロー橋渡しの上限切れ含む）。録画中は最後の位置を
                    // 保持しつづける（不可逆な焼き込みでの露出を最優先で防ぐ）。
                    // 非録画時だけ、猶予を超えたらプレビューのモザイクを消す。
                    let hold = self.recorder != nil
                        || (t - self.lastNonEmptySeconds) < Self.lostGraceSeconds
                    if !hold {
                        self.propagator.reset()
                        self.maskedIdx = []
                        self.pendingReseed = true   // 次フレームで空の蒔き直し
                    }
                }
                self.detectionInFlight = false
                counts = (self.propagator.count, self.selection.unmaskedCount)
            }
            self.onFaceCountChange?(counts.detected, counts.unmasked)
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }
}
#endif
