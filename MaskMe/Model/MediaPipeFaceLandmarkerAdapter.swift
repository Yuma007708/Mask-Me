//  MediaPipeFaceLandmarkerAdapter.swift
//
//  App-target glue between MediaPipe and the MediaPipe-free `MosaicCore`.
//  MediaPipe ships only as a CocoaPods pod / binary xcframework, so it is
//  linked here in the app target — never in `MosaicCore`, which stays pure so
//  CI can `swift build` it.
//
//  Everything that touches MediaPipe is gated on `canImport(MediaPipeTasksVision)`
//  so the package keeps compiling anywhere the pod is absent.

import UIKit
import MosaicCore

/// Returns the best available landmarker: the MediaPipe-backed one when the pod
/// and model are present, otherwise a ``NullFaceLandmarker``.
public func makeFaceLandmarker(
    forVideo: Bool = false,
    settings: DetectionSettings = DetectionSettings(),
    modelName: String = "face_landmarker"
) -> FaceLandmarking {
    #if canImport(MediaPipeTasksVision)
    if let path = Bundle.main.path(forResource: modelName, ofType: "task"),
       let adapter = try? MediaPipeFaceLandmarkerAdapter(
           modelPath: path,
           runningMode: forVideo ? .video : .image,
           settings: settings
       ) {
        return adapter
    }
    #endif
    return NullFaceLandmarker()
}

#if canImport(MediaPipeTasksVision)
import MediaPipeTasksVision

// フェーズ2でこのファイルに本格的に手を入れる際に解消する予定の構造的負債
// swiftlint:disable file_length
import CoreImage.CIFilterBuiltins

/// フレームの顔をどの検出経路が最初に拾ったか。精度計測（DValid）で
/// 「どのレバーが何フレーム救ったか」を1ランで帰属するための統計に使う。
public enum FaceDetectionSource: String {
    case mp          // MediaPipe FaceLandmarker 本検出（enhance なし）
    case enhance = "enh"  // enhance（moderate/aggressive/backlight）後に検出
    case bbox        // 補助検出器 bbox → ROI 再検出のみが拾った
    case roi         // テンポラル ROI 再検出（前フレーム bbox）
    case lowConf = "low"  // 低 confidence 最終フォールバック
    case tiled = "tile"   // タイル分割再検出（track なしの長期ロスト用）
    case flow        // オプティカルフロー・ブリッジ（検出ではなく追跡による補完）
    case none = ""   // 未検出
}

/// 検出ソース別の「そのソースが最初の顔を提供したフレーム数」。
public struct FaceDetectionSourceStats {
    public var mpFrames = 0
    public var enhanceFrames = 0
    public var bboxFrames = 0
    public var roiFrames = 0
    public var lowConfFrames = 0
    public var tiledFrames = 0
    public var flowFrames = 0
}

// フェーズ2でこのファイルに本格的に手を入れる際に解消する予定の構造的負債
// swiftlint:disable type_body_length
/// Thin wrapper around MediaPipe's `FaceLandmarker` that produces the
/// framework-agnostic `FaceLandmarkSet` consumed by `MosaicRenderer`.
public final class MediaPipeFaceLandmarkerAdapter: FaceLandmarking {
    private let landmarker: FaceLandmarker
    /// bbox を ROI として食わせる専用の IMG モード landmarker。用途は2つ:
    /// (1) 補助検出器が見つけた新規 bbox の再検出、(2) テンポラル ROI 再検出
    /// （前フレームで検出した顔の周辺の再走査）。VID モードは1ストリーム専用なので
    /// 別インスタンスが必須。IMG モードでも `liveLandmarks`（ライブプレビューの
    /// テンポラル追跡）が使うため、初回アクセス時に遅延生成する（写真編集など
    /// ROI 不要の用途ではコストゼロのまま）。
    private lazy var landmarkerForCrop: FaceLandmarker? = {
        let options = FaceLandmarkerOptions()
        options.baseOptions.modelAssetPath = modelPath
        options.runningMode = .image
        options.numFaces = 1  // ROI 内には基本 1 顔
        options.minFaceDetectionConfidence = cropConfidence
        options.minFacePresenceConfidence  = cropPresenceConfidence
        options.minTrackingConfidence      = cropTrackingConfidence
        return try? FaceLandmarker(options: options)
    }()
    private let cropConfidence: Float
    private let cropPresenceConfidence: Float
    private let cropTrackingConfidence: Float
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let plausibilityMinSpan: CGFloat
    private let plausibilityEyeRatioRange: ClosedRange<CGFloat>
    /// 補助 bbox 検出器（Vision / Core ML / 並走など）。nil なら MP 単独。
    private let bboxDetector: FaceBBoxDetecting?

    // MARK: - テンポラル追跡（video モード専用）
    //
    // 全画面パイプライン（MP → enhance → 補助検出器）が全滅したフレームで、
    // 「前フレームで顔があった場所の周辺」だけを切り出して IMG モードで再走査する。
    // 顔は 1/15 秒で大きく動かないので、全画面では小さすぎ/暗すぎて拾えない顔も
    // 拡大された ROI 内でなら検出できることが多い。
    //
    // invariant: video モードの adapter インスタンスは「単一動画ストリームを時刻順に
    // 直列処理する」用途専用（DValid テストはメソッドごとに独立インスタンス、
    // アプリはプリスキャン Task / export キューが直列に使う）。並行呼び出しは想定しない。
    private struct TrackedFace {
        var box: CGRect
        var missCount: Int
        /// 位置・寸法の等速度 Kalman。前フレーム観測から次フレーム位置を予測し、
        /// ROI を「速度連動」で先回りさせる。速い頭部運動・パン中でも ROI が顔から
        /// 外れず、tiled 全滅リカバリ（10-45f 遅延）を短縮する。
        var kalman: KalmanBoxTracker
    }
    private var trackedFaces: [TrackedFace] = []
    private var lastVideoTimestampMs: Int = .min

    /// 検出した bbox 列から TrackedFace を再構築する。実検出があった時点で
    /// Kalman を初期化して次フレーム以降の予測に備える。
    private func rebuildTracks(from boxes: [CGRect]) {
        trackedFaces = boxes.map { box in
            TrackedFace(box: box, missCount: 0, kalman: KalmanBoxTracker(initialBox: box))
        }
    }

    // MARK: - オプティカルフロー・ブリッジ（video モード専用）
    //
    // 検出パイプライン全段（MP → enhance → bbox → ROI → lowConf → タイル → 顔検証）が
    // 全滅したフレームを、OpenCV 疎 LK の「画素の動き」でブリッジする。検出器は
    // 「顔らしい見た目」が消えたフレーム（横顔・後ろ向き・強ブレ・極暗）で原理的に
    // 全滅するが、フローは顔かどうかを見ないため位置の供給を続けられる。
    //
    // 出力は src=flow でタグ付けし、rate（生検出率）には算入しない（DValid 側で区別）。
    // フローは顔の存在を証明しないため、trackedFaces の missCount には触らない。
    private struct FlowState {
        let tracker: OpticalFlowTracker
        var lastLandmarks: FaceLandmarkSet
    }
    private var flowStates: [FlowState] = []
    /// 連続フロー供給の上限フレーム数（15fps サンプリングで 30 ≒ 2 秒）。
    /// ドリフト（ズレの蓄積）で実顔から外れたまま供給し続けるのを防ぐ。
    private let maxFlowFrames = 30
    /// フローブリッジを許可するトラックbboxの正規化面積上限。
    /// 実測: 真顔の面積は s1/s2/s5 全てで ≤0.06、s5の体誤検出は 0.11〜0.17（DVALFRAME分析、2026-07-04）。
    /// これを超えるトラックはブリッジせずミス扱い（baseline挙動に戻るだけの安全な劣化）。
    private let maxFlowBridgeArea: CGFloat = 0.08
    /// フローブリッジを許可するトラックbbox中心の正規化Y座標上限（画面下半分はブリッジしない）。
    /// 実測: s5_Bでflowが延命したlowCy 33件は全てcy0.49〜0.69の弱ソース(enh/low/tile)検出、
    /// 一方s4/s1のflow利得239フレーム中cy>0.5は1件のみ（CI run 28710148201のDVALFRAME分析、2026-07-04）。
    /// これを超えるトラックはブリッジせずミス扱い（baseline挙動に戻るだけの安全な劣化）。
    private let maxFlowBridgeCenterY: CGFloat = 0.5
    private let maxFlowTracks = 3
    private var consecutiveFlowFrames = 0
    /// ROI は前フレーム bbox を中心固定で何倍に広げるか（基本値）。ミスが続くほど顔が
    /// 元位置から離れている可能性が上がるため、missCount に応じて漸増させ上限で頭打ち。
    private let roiExpansion: CGFloat = 2.0
    private let roiExpansionPerMiss: CGFloat = 0.1
    private let roiExpansionMax: CGFloat = 3.0
    /// 何フレーム連続で ROI 再検出に失敗したら track を破棄するか
    /// （15fps サンプリングで 20 フレーム ≒ 1.3 秒）。誤検出 track の自己増殖を防ぐ上限。
    /// 継続性ガード（IoU・面積比）と漸増 ROI がある前提で、実績のある ROI 強調リトライを
    /// なるべく長く生かす。
    private let maxTrackMisses = 20
    /// track が生きていても、全 track がこのフレーム数連続ミスしたらタイル分割再走査を
    /// 併走させる（track 死亡まで待つとギャップが伸びる。実測: 同位置の小顔の再取得に
    /// 10 フレーム以上かかるケースの短縮が狙い）。
    private let tileKickInMisses = 5

    #if DEBUG
    /// テスト専用シーム。true の間は検出パイプライン全段（MP/enhance/bbox/ROI/
    /// lowConf/タイル/顔検証）を丸ごとスキップし、そのフレームを「検出全滅」として
    /// 扱う。フロー・ブリッジ状態機械（src=flow・連続上限30・再seed等）をユニット
    /// テストで決定論的に駆動するためのフラグ。false（デフォルト）のときはプロダ
    /// クション経路に一切影響しない。DEBUG ビルド専用（Release には含まれない）。
    public var simulateDetectionFailureForTesting = false

    /// テスト専用: ライブ追跡状態の観測点。`liveLandmarks` の時刻不連続リセット
    /// （シーク検知）が trackedFaces を破棄したことを外形から検証するために使う。
    var liveTrackCountForTesting: Int { trackedFaces.count }
    #endif

    /// 通常パイプライン + テンポラル ROI が全滅したフレーム専用の最終フォールバック。
    /// confidence を極端に下げた IMG モード landmarker で全画面をもう一度だけ走査する。
    /// 拾いすぎた誤検出は isPlausibleFace が排除する前提。使うときだけ遅延生成。
    private lazy var landmarkerLowConf: FaceLandmarker? = {
        let options = FaceLandmarkerOptions()
        options.baseOptions.modelAssetPath = modelPath
        options.runningMode = .image
        options.numFaces = max(numFaces, 1)
        options.minFaceDetectionConfidence = 0.05
        options.minFacePresenceConfidence  = 0.05
        options.minTrackingConfidence      = 0.05
        return try? FaceLandmarker(options: options)
    }()
    private let modelPath: String
    private let numFaces: Int

    /// 直近フレームで最初の顔を提供した検出ソース（未検出なら `.none`）。
    /// インスタンスは単一ストリーム直列使用が前提（テスト・アプリとも直列）。
    public private(set) var lastSource: FaceDetectionSource = .none
    /// ソース別の累計フレーム数。精度計測でのレバー帰属用。
    public private(set) var sourceStats = FaceDetectionSourceStats()

    private func recordSource(_ source: FaceDetectionSource) {
        lastSource = source
        switch source {
        case .mp:       sourceStats.mpFrames += 1
        case .enhance:  sourceStats.enhanceFrames += 1
        case .bbox:     sourceStats.bboxFrames += 1
        case .roi:      sourceStats.roiFrames += 1
        case .lowConf:  sourceStats.lowConfFrames += 1
        case .tiled:    sourceStats.tiledFrames += 1
        case .flow:     sourceStats.flowFrames += 1
        case .none:     break
        }
    }

    /// - Parameter modelPath: path to the bundled `face_landmarker.task` model.
    public init(modelPath: String, runningMode: RunningMode = .video,
                settings: DetectionSettings = DetectionSettings()) throws {
        // confidence は (0, 1] が有効。0 や永続化された不正値を渡すと MediaPipe の
        // 初期化が失敗し、呼び出し側が NullFaceLandmarker（無検出）に落ちてしまうため、
        // 安全範囲にクランプして「設定値が原因で一切検出されない」回帰を防ぐ。
        func clampConfidence(_ value: Float) -> Float { min(max(value, 0.01), 1.0) }

        self.modelPath = modelPath
        self.numFaces = settings.numFaces

        let options = FaceLandmarkerOptions()
        options.baseOptions.modelAssetPath = modelPath
        options.runningMode = runningMode
        options.numFaces = max(settings.numFaces, 1)
        options.minFaceDetectionConfidence = clampConfidence(settings.minFaceDetectionConfidence)
        options.minFacePresenceConfidence  = clampConfidence(settings.minFacePresenceConfidence)
        options.minTrackingConfidence      = clampConfidence(settings.minTrackingConfidence)
        self.plausibilityMinSpan = CGFloat(settings.minSpan)
        // 目の間隔／顔幅の比。下限 0.40 は、補助検出器が体（胸・首・手）を bbox 化して
        // MP IMG モードで再検出させたときの誤フィットを弾くため。実測では乳首は 0.25〜0.31、
        // 正当な横顔は 0.41、正面顔は 0.55+。0.40 は 0.35→0.40 引き上げで「体の一部に顔メッシュ
        // をフィットしたが 0.35 を僅かに上回って通過」していたケースを排除する。
        self.plausibilityEyeRatioRange = 0.40...1.0
        self.landmarker = try FaceLandmarker(options: options)
        // useFaceDetector / useYunet の組み合わせから補助検出器を構築する。
        self.bboxDetector = Self.makeBBoxDetector(
            useFaceDetector: settings.useFaceDetector,
            useYunet: settings.useYunet
        )
        // ROI 再検出用 IMG モード landmarker の生成パラメータ（landmarkerForCrop が
        // 初回アクセス時に遅延生成する）。VID モードのエクスポート/プリスキャンに加え、
        // IMG モードのライブプレビュー追跡（liveLandmarks）でも使う。
        self.cropConfidence = clampConfidence(settings.minFaceDetectionConfidence)
        self.cropPresenceConfidence = clampConfidence(settings.minFacePresenceConfidence)
        self.cropTrackingConfidence = clampConfidence(settings.minTrackingConfidence)
    }

    private static func makeBBoxDetector(
        useFaceDetector: Bool,
        useYunet: Bool
    ) -> FaceBBoxDetecting? {
        // Apple Vision は削除済み: 実機で torso・首・肩を顔 bbox として拾い体モザイクの
        // 原因になった上、Simulator では 0 検出でシミュレータ検証が不可能だった。
        var detectors: [FaceBBoxDetecting] = []
        if useFaceDetector { detectors.append(MediaPipeFaceBBoxDetector()) }
        if useYunet { detectors.append(YuNetFaceDetector()) }
        switch detectors.count {
        case 0:  return nil
        case 1:  return detectors[0]
        default: return CompositeBBoxDetector(detectors)
        }
    }

    // MARK: - Single-face API（後方互換）

    public func landmarks(in image: UIImage) -> FaceLandmarkSet? {
        allLandmarks(in: image).first
    }

    public func landmarks(in image: UIImage, timestampMs: Int) -> FaceLandmarkSet? {
        allLandmarks(in: image, timestampMs: timestampMs).first
    }

    // MARK: - Multi-face API

    public func allLandmarks(in image: UIImage) -> [FaceLandmarkSet] {
        let (mp, mpSource) = mpDetectImageWithEnhance(image)
        var result = mp
        var source = mp.isEmpty ? FaceDetectionSource.none : mpSource
        if bboxDetector != nil {
            result = augmentWithBBoxDetector(image: image, mpResults: mp, useImageMode: true)
            // MP が生検出しても妥当性フィルタで全棄却されると空になるため、
            // 「最初の顔を提供した」ソースは空でないときだけ記録する。
            source = mp.isEmpty ? (result.isEmpty ? .none : .bbox) : mpSource
        }
        // 全段（MP + enhance 3 レベル + 補助 bbox）が全滅したフレームのみ、
        // conf=0.05 の全画面再走査で救済する（+1 推論はこの失敗フレーム限定）。
        // 逆光・低コントラストでデフォルト閾値を割る顔をライブプレビューでも拾う。
        // VIDEO モード経路が :315 で行う lowConf 救済の IMAGE 版。
        if result.isEmpty {
            result = lowConfDetect(image)
            if !result.isEmpty { source = .lowConf }
        }
        // 静止画経路にも採用直前の再検証を通す。写真ロード（顔が 1 つならタップなしで
        // 即モザイク）・動画のシードスキャン・再検出ボタン・タイムラインへの素材追加が
        // すべてここを通るのに、以前は video / live 経路だけが検証されていた。
        // 静止画は 1 枚あたりのコストが問題にならないので全候補を検証する。
        if !result.isEmpty {
            result = verifySuspiciousFaces(result, in: image, verifyAll: true)
            if result.isEmpty { source = .none }
        }
        recordSource(source)
        // 同一顔の重複を最終段で間引く。MP 本体（numFaces=5）が曖昧な被写体に対して
        // 同じ顔へ複数のメッシュを返すことがあり、augment の early return 経路では
        // 補助検出器側の除去も効かないため、全経路が通る return 直前で潰す。
        return droppingSkinlessFaces(deduplicated(result), in: image)
    }

    // フェーズ2でこのファイルに本格的に手を入れる際に解消する予定の構造的負債
    // swiftlint:disable:next cyclomatic_complexity
    public func allLandmarks(in image: UIImage, timestampMs: Int) -> [FaceLandmarkSet] {
        resetTracksIfNeeded(timestampMs: timestampMs)
        ageVerifiedMemory()
        ageRejectedMemory()
        var result: [FaceLandmarkSet]
        var source: FaceDetectionSource
        #if DEBUG
        let skipDetectionForTesting = simulateDetectionFailureForTesting
        #else
        let skipDetectionForTesting = false
        #endif
        if skipDetectionForTesting {
            // テスト専用シーム発火中: 検出パイプライン全段を丸ごとスキップし、
            // このフレームを「検出全滅」として扱う（flowブリッジ状態機械の検証用）。
            result = []
            source = .none
        } else {
            let (mp, mpSource) = mpDetectVideoWithEnhance(image, timestampMs: timestampMs)
            if bboxDetector != nil {
                result = augmentWithBBoxDetector(image: image, mpResults: mp, useImageMode: false)
                source = mp.isEmpty ? (result.isEmpty ? .none : .bbox) : mpSource
            } else {
                result = mp
                source = mp.isEmpty ? .none : mpSource
            }
            // track 再構築・体誤フィット検証より前に重複を潰す。重複を残したまま
            // rebuildTracks に渡すと同じ顔に track が二重に立ち、以降の ROI 再検出でも
            // 重複が再生産されるため。
            result = deduplicated(result)
            if result.isEmpty {
                // 全画面パイプライン全滅 → 前フレームの顔位置周辺だけを再走査する。
                result = redetectFromTrackedBoxes(image: image)
                source = result.isEmpty ? .none : .roi
            } else {
                rebuildTracks(from: result.map { $0.boundingBox })
            }
            if result.isEmpty {
                // それでもゼロなら、低 confidence の全画面走査を最後にもう一度だけ。
                // 妥当性フィルタ通過分のみ採用し、次フレームからの ROI 追跡の種にもする。
                result = lowConfDetect(image)
                source = result.isEmpty ? .none : .lowConf
                if !result.isEmpty {
                    rebuildTracks(from: result.map { $0.boundingBox })
                }
            }
            if result.isEmpty, trackedFaces.allSatisfy({ $0.missCount >= tileKickInMisses }) {
                // track 無し（allSatisfy は空配列で true）、または全 track が連続ミス中の
                // 長期ロスト時のみ、フレームをタイル分割して再走査する。
                // 全画面検出はモデル入力への縮小で小顔が潰れるため、タイル crop で
                // 顔の相対サイズを稼ぐ（実測: フレーム比 10% 台の顔は全画面 + enhance
                // 全滅でもタイル内なら検出できる）。成功したら track を再シードして
                // 以降のフレームは安価な ROI 追跡に引き継ぐ。
                result = tiledDetect(image)
                // タイル走査は「全画面も ROI も低 confidence 走査も全滅したフレーム」で
                // 拡大 crop に対して最後にもう一度だけ賭ける経路で、自己相似テクスチャ
                // （砂・波紋・岩肌）を顔と読む誤検出がここに集中する。しかもここで拾った顔は
                // track の種になり以降の ROI 追跡へ引き継がれるので、誤検出は 1 フレームでは
                // 済まない。位置・形状で疑わしいものだけでなく全件を crop 再検証に通す。
                if !result.isEmpty {
                    result = verifySuspiciousFaces(result, in: image, verifyAll: true)
                }
                source = result.isEmpty ? .none : .tiled
                if !result.isEmpty {
                    rebuildTracks(from: result.map { $0.boundingBox })
                }
            }
            if !result.isEmpty {
                result = verifyAndPruneTracks(result, in: image)
                if result.isEmpty { source = .none }
            }
        }
        if result.isEmpty, !flowStates.isEmpty, consecutiveFlowFrames < maxFlowFrames {
            let flowFaces = advanceFlowBridge(image: image)
            if !flowFaces.isEmpty {
                result = flowFaces
                source = .flow
                consecutiveFlowFrames += 1
            }
        } else if result.isEmpty {
            flowStates = []
        }
        if !result.isEmpty, source != .flow {
            reseedFlow(from: result, image: image)
        }
        recordSource(source)
        // ROI / lowConf / tiled / flow 経路の合流後にもう一度だけ重複を潰す。
        return droppingSkinlessFaces(deduplicated(result), in: image)
    }

    /// 最終採用直前の体誤フィット検証。棄却された候補に対応する track だけを外科的に
    /// 殺し（ROI 延命が体 track を引きずるのを防ぐ）、検証通過分を返す。
    /// 他 track の missCount 状態は保持する。
    ///
    /// **全候補を検証する（`verifyAll: true`）。** 以前は「疑わしい候補」＝画面下半分または
    /// 縦長形状だけを検証していたが、実測（顔が写っていない胴体クリップ）では
    /// MediaPipe 本体が胸に **conf 1.00 / 幾何スコア 1.00 / 478 点フルメッシュ**、しかも
    /// ピクセル換算縦横比 0.7〜1.1（実顔と同じ形）・画面上半分（midY 0.2〜0.34）で
    /// メッシュを貼る。位置も形も confidence も実顔と区別できないので、疑わしさの
    /// 事前判定では検証に回せない。全候補を crop 再検証に通すと 71% → 29% まで落ちた。
    /// 残り 29% はまぐれで検証を通った 1 フレームがフロー橋渡しで増幅した分だが、
    /// これを抑える「棄却の記憶」は横顔の退行と引き換えになるため採らない
    /// （不採用の経緯は `MARK: - 検討して不採用にした「棄却の記憶」` を参照）。
    /// 顔の検出率側は `VideoDetectionTests` / `DetectionAccuracyTests` /
    /// `RealFaceMosaicTests` / `LiveScenarioTests` で退行なしを確認済み。
    ///
    /// ただし平均検出率が落ちなくても、実顔は動きブレ・角度・まばたきで**単発の検証失敗**を
    /// 起こし、その 1〜2 フレームだけモザイクが外れて見える（実機で確認）。そのため
    /// 検証通過の記憶（`verifiedMemory`）で単発失敗に猶予を与える。
    private func verifyAndPruneTracks(_ result: [FaceLandmarkSet], in image: UIImage) -> [FaceLandmarkSet] {
        let verified = verifySuspiciousFaces(result, in: image, verifyAll: true, temporalGrace: true)
        guard verified.count != result.count else { return result }
        let droppedBoxes = result.map(\.boundingBox).filter { box in
            !verified.contains { $0.boundingBox == box }
        }
        trackedFaces.removeAll { tf in droppedBoxes.contains { iou(tf.box, $0) > 0.5 } }
        return verified
    }

    /// 検出全滅フレームをフローで橋渡しする本体。前回ランドマークを疎 LK の
    /// 相似変換で前進させ、生き残った FlowState だけを保持して顔リストを返す。
    /// 顔検証パス（タイト crop 再検出）は「検出器で見える顔」しか通せないため、
    /// フロー出力には適用しない（検出器が全滅したからこそフローに来ている）。
    /// 誤検出の延命は品質ゲート・上限（VIDEO はフレーム数 / ライブはメディア秒）・
    /// lowCy 番犬の3重で抑える。連続上限のカウンタ管理は呼び出し側の責務。
    private func advanceFlowBridge(image: UIImage) -> [FaceLandmarkSet] {
        let imageSize = pixelSize(of: image)
        var flowFaces: [FaceLandmarkSet] = []
        var survivors: [FlowState] = []
        // 同一フレーム内で他の FlowState が既に割り当てた trackedFaces の index は
        // 除外する（グローバル再探索のみだと、複数顔が近接している場合に最良 IoU の
        // index が重複してしまい、誤 track の bbox を上書きしうるため）。
        var claimedTrackedIndices: Set<Int> = []
        for var state in flowStates {
            // 面積ゲート: 真顔として妥当な大きさのトラックのみブリッジ対象にする
            // （s5の体誤検出のような大型bboxはここで seed/advance をスキップして
            // 従来の「全段失敗」＝ミス扱いに落とす）。
            guard isFlowBridgeEligible(state.lastLandmarks.boundingBox) else { continue }
            guard let match = state.tracker.advance(with: image),
                  let transform = SimilarityTransform.estimate(
                      from: match.previousPoints.map(\.cgPointValue),
                      to: match.currentPoints.map(\.cgPointValue)),
                  (0.7...1.4).contains(transform.scale) else { continue }
            let moved = transform.apply(to: state.lastLandmarks, imageSize: imageSize)
            state.lastLandmarks = moved
            flowFaces.append(moved)
            survivors.append(state)
            // 対応する track の bbox も前進させ、次フレームの ROI 再検出が
            // フロー予測位置を走査できるようにする（実顔再取得の早期化）。
            let movedBox = moved.boundingBox
            if let ti = trackedFaces.indices
                .filter({ !claimedTrackedIndices.contains($0) })
                .max(by: {
                    iou(trackedFaces[$0].box, movedBox) < iou(trackedFaces[$1].box, movedBox)
                }), iou(trackedFaces[ti].box, movedBox) > 0.1 {
                trackedFaces[ti].box = movedBox
                claimedTrackedIndices.insert(ti)
            }
        }
        flowStates = survivors
        return flowFaces
    }

    /// 実検出(どのソースでも)に成功したらフローを再シードする。
    /// seed は縮小 ROI の特徴点抽出のみで軽量（〜1ms）なので毎フレーム行う。
    private func reseedFlow(from result: [FaceLandmarkSet], image: UIImage) {
        consecutiveFlowFrames = 0
        flowStates = result.prefix(maxFlowTracks).compactMap { face in
            guard isTrustedFlowSeed(face) else { return nil }
            let tracker = OpticalFlowTracker()
            guard tracker.seed(with: image, faceBox: face.boundingBox) else { return nil }
            return FlowState(tracker: tracker, lastLandmarks: face)
        }
    }

    /// フロー橋渡し（`advanceFlowBridge`）の種にしてよい検出か。
    ///
    /// 体誤フィットは crop 再検証でほぼ毎フレーム落ちるが、数十フレームに 1 度まぐれで通る。
    /// その 1 フレームが種になると、フローは検出器が全滅したフレームを繋ぐ経路（＝原理的に
    /// 再検証できない）なので、十数フレームへ増幅される（実測: torso で通過 1 → 検出 13）。
    ///
    /// そこで**直前まで検証に落ち続けていた場所**の通過だけは、「連続で検証を通った」実績
    /// （`isRecentlyVerified`＝`minPassStreakForGrace` 回以上）を種の条件にする。
    /// まぐれ通過は単発、実顔はほぼ毎フレーム通る、という既に実測済みの非対称
    /// （`verifiedMemory` の doc 参照）をここでも使う。
    ///
    /// **落ちた履歴がない場所の検出は無条件に種にする。** 位置や形で絞ろうとすると外れる
    /// （体誤フィットは画面上半分・ほぼ正方形に出るので `isSuspectBodyRegion` では捕まらない。
    /// 実測で確認済み）。
    ///
    /// 全検出に連続通過を要求する版も試し、手元の実顔 8 本では検出フレーム数が同じだった
    /// （フロー橋渡しは検出全滅フレームしか使わないので、実顔素材では寄与が小さい）。
    /// それでも緩い側を採るのは、その版がフロー橋渡しを全面的に弱めるためで、手元の素材に
    /// 出なかった退行が他の素材で出るリスクを読めないから。**誤モザイクより顔の見逃しが重い。**
    ///
    /// **増光してようやく再検証を通った顔も種にしない。** 増光は暗部を持ち上げる操作なので、
    /// 胴体・肘の陰影も「顔らしく」均してしまう。実測（`probe_body_elbow_01`）では増光経路の
    /// 通過は 45 フレーム中 2 件しかないのに、そこを種にしたフローが 5 フレームへ増幅していた
    /// （誤検出率 0% → 11%。上限 10% を超える）。crop の明るさで実顔と分けることはできない
    /// （実顔 0.039..0.220 に対し肘 0.151 とレンジが重なる。`[ENHANCE]` 計測）ので、
    /// 「増光に頼ったかどうか」そのものを種の信頼度として使う。
    ///
    /// **検出そのものは落とさない。** フローは検出器が全滅したフレームを繋ぐ経路なので、
    /// 種を絞っても暗所の実顔の検出フレーム数は変わらない（実測 45/45 を維持）。
    private func isTrustedFlowSeed(_ face: FaceLandmarkSet) -> Bool {
        if enhancedPassBoxes.contains(where: { iou($0, face.boundingBox) > verifiedMemoryIoU }) {
            return false
        }
        guard priorFailStreak(at: face.boundingBox) > 0 else { return true }
        return isRecentlyVerified(face.boundingBox)
    }

    /// このフレームで**増光してようやく**再検証を通った場所。`isTrustedFlowSeed` が読む。
    /// 1 フレーム限りの記録で、`verifySuspiciousFaces` の入口で毎回捨てる。
    private var enhancedPassBoxes: [CGRect] = []

    /// その場所が「通過に転じる直前まで」連続で落ちていた回数。通過して記憶に載ったあとも
    /// 参照できるよう、`VerifiedBox` に持ち越した値を優先して読む。
    private func priorFailStreak(at box: CGRect) -> Int {
        if let verified = verifiedMemory.first(where: { iou($0.box, box) > verifiedMemoryIoU }) {
            return verified.priorFailStreak
        }
        return failStreak(at: box)
    }

    // MARK: - ライブプレビュー経路（IMAGE モード + テンポラル追跡）
    //
    // エクスポート（VIDEO モード）の ROI 再検出・フロー橋渡しをライブプレビューへ移植した
    // エントリポイント。ライブは AVPlayer のシークで時系列が巻き戻るため VIDEO モードの
    // 単調タイムスタンプ制約に乗れない。IMAGE モード検出のまま、追跡状態のリセットだけを
    // メディア時刻の不連続検知で自前管理する。
    // invariant: ライブ用インスタンスは MosaicEditorModel の liveDetectionQueue が
    // 直列に使う（in-flight 1 枚ガード）。並行呼び出しは想定しない。

    /// 前回 `liveLandmarks` を処理したメディア時刻。nil はリセット直後。
    private var lastLiveSeconds: Double?
    /// 前回「実検出」（フロー以外のソース）に成功したメディア時刻。フロー橋渡しの
    /// 連続上限判定に使う。nil は実検出がまだ無い状態（フロー不可）。
    private var lastRealLiveDetectionSeconds: Double?
    /// ライブのフロー橋渡し連続上限（メディア秒）。VIDEO 経路の maxFlowFrames=30
    /// （15fps で 2 秒）と同じ意味だが、ライブは検出 in-flight ガードでバケットが
    /// 飛ぶことがありフレーム数カウントだと実時間が伸びてドリフト許容が甘くなるため、
    /// メディア時刻ベースで数える。
    private let maxFlowBridgeSeconds = 2.0

    public func resetLiveTracking() {
        trackedFaces.removeAll()
        flowStates = []
        verifiedMemory.removeAll()
        consecutiveFlowFrames = 0
        lastLiveSeconds = nil
        lastRealLiveDetectionSeconds = nil
    }

    /// メディア時刻の不連続（巻き戻り or 1 秒超の前方ジャンプ）で追跡状態を破棄する。
    /// 巻き戻りの許容誤差は半バケット（15fps 検出間隔の半分）。
    /// `MosaicPreviewController.seek(to:)` からの明示リセットが漏れる経路
    /// （ループ再生の先頭復帰・AVPlayer 内部の時刻飛び）への保険。
    private func resetLiveTracksIfNeeded(mediaSeconds t: Double) {
        if let last = lastLiveSeconds,
           t < last - 0.5 / 15.0 || t - last > 1.0 {
            resetLiveTracking()
        }
        lastLiveSeconds = t
    }

    // フェーズ2でこのファイルに本格的に手を入れる際に解消する予定の構造的負債
    // swiftlint:disable:next cyclomatic_complexity
    public func liveLandmarks(in image: UIImage, atMediaSeconds t: Double) -> LiveDetectionResult {
        resetLiveTracksIfNeeded(mediaSeconds: t)
        ageVerifiedMemory()
        ageRejectedMemory()
        var result: [FaceLandmarkSet]
        var source: FaceDetectionSource
        #if DEBUG
        let skipDetectionForTesting = simulateDetectionFailureForTesting
        #else
        let skipDetectionForTesting = false
        #endif
        if skipDetectionForTesting {
            result = []
            source = .none
        } else {
            let (mp, mpSource) = mpDetectImageWithEnhance(image)
            if bboxDetector != nil {
                result = augmentWithBBoxDetector(image: image, mpResults: mp, useImageMode: true)
                source = mp.isEmpty ? (result.isEmpty ? .none : .bbox) : mpSource
            } else {
                result = mp
                source = mp.isEmpty ? .none : mpSource
            }
            // VIDEO 経路と同じく、track 再構築より前に同一顔の重複を潰す。
            result = deduplicated(result)
            if result.isEmpty {
                // 全画面パイプライン全滅 → 前フレームの顔位置周辺だけを再走査する。
                // 全画面 640px 縮小では潰れる横顔・小顔も、拡大 crop + upscaledIfSmall
                // なら拾えることが多い（エクスポート経路と同じテンポラル ROI 再検出）。
                result = redetectFromTrackedBoxes(image: image)
                source = result.isEmpty ? .none : .roi
            } else {
                rebuildTracks(from: result.map(\.boundingBox))
            }
            if result.isEmpty {
                result = lowConfDetect(image)
                source = result.isEmpty ? .none : .lowConf
                if !result.isEmpty { rebuildTracks(from: result.map(\.boundingBox)) }
            }
            // tiledDetect はライブでは呼ばない: 最大 15 推論/フレームが直列 1 枚ガードの
            // 検出キューを数百 ms 塞ぎ、バケット飛びが連鎖する。長期ロストは blinkHold
            // 切れでモザイク非表示に落ちるフェイルセーフと、次の実検出復帰に任せる。
            if !result.isEmpty {
                result = verifyAndPruneTracks(result, in: image)
                if result.isEmpty { source = .none }
            }
        }
        // 検出全滅 → フロー橋渡し（VIDEO 経路と同じ状態機械。上限だけメディア秒換算）。
        var bridgedByFlow = false
        if result.isEmpty, !flowStates.isEmpty,
           let lastReal = lastRealLiveDetectionSeconds,
           t - lastReal <= maxFlowBridgeSeconds {
            let flowFaces = advanceFlowBridge(image: image)
            if !flowFaces.isEmpty {
                result = flowFaces
                source = .flow
                bridgedByFlow = true
            }
        } else if result.isEmpty {
            flowStates = []
        }
        if !result.isEmpty, !bridgedByFlow {
            lastRealLiveDetectionSeconds = t
            reseedFlow(from: result, image: image)
        }
        recordSource(source)
        // ROI / lowConf / flow 経路の合流後にもう一度だけ重複を潰す。
        return LiveDetectionResult(faces: droppingSkinlessFaces(deduplicated(result), in: image),
                                   bridgedByFlow: bridgedByFlow)
    }

    /// トラックの正規化bboxが、フローブリッジしてよい「顔として妥当な」範囲か。
    /// 面積 ≤ `maxFlowBridgeArea`（体誤検出の延命防止）**かつ**
    /// 中心 midY ≤ `maxFlowBridgeCenterY`（弱ソース低位置検出の延命防止）の AND 条件。
    /// `@testable` からユニットテストで直接境界を検証できるよう internal にしている。
    func isFlowBridgeEligible(_ normalizedBox: CGRect) -> Bool {
        normalizedBox.width * normalizedBox.height <= maxFlowBridgeArea
            && normalizedBox.midY <= maxFlowBridgeCenterY
    }

    /// 低 confidence 最終フォールバックの全画面走査（video パス専用）。
    /// conf 0.05 まで下げると体（胸・股・手）への誤フィットが本経路経由で急増する
    /// （s5 実測: 本経路ヒットの 44% が画面下半分 = 体疑い）ため、eyeRatio 下限を
    /// 本体の 0.40 より厳しい 0.45 にする。正面顔は 0.55+ なので通り、横顔（0.41）は
    /// 弾かれるが、最終手段の一走査としては誤モザイク防止を優先する。
    private func lowConfDetect(_ image: UIImage) -> [FaceLandmarkSet] {
        guard let lm = landmarkerLowConf,
              let mpImage = try? MPImage(uiImage: image),
              let result = try? lm.detect(image: mpImage),
              !result.faceLandmarks.isEmpty else { return [] }
        return result.faceLandmarks.compactMap { face in
            let pts = face.map { FaceLandmark(x: $0.x, y: $0.y, z: $0.z) }
            guard let set = makeLandmarkSet(points: pts, eyeRatioRange: 0.45...1.0,
                                            imageSize: image.size),
                  !set.isBodyLikeShape(in: image.size) else { return nil }
            return set
        }
    }

    // MARK: - タイル分割再検出

    /// 4 隅 0.65×0.65 + 中央 0.5×0.5 の重なり付き 5 タイル。重なり 0.3 以上を確保し、
    /// フレーム比 3 割までの顔ならどこにいても必ずいずれかのタイルに丸ごと収まる。
    private static let detectionTiles: [CGRect] = [
        CGRect(x: 0, y: 0, width: 0.65, height: 0.65),
        CGRect(x: 0.35, y: 0, width: 0.65, height: 0.65),
        CGRect(x: 0, y: 0.35, width: 0.65, height: 0.65),
        CGRect(x: 0.35, y: 0.35, width: 0.65, height: 0.65),
        CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
    ]

    /// 長期ロスト専用の最終フォールバック。各タイル crop を IMG モードで
    /// 再走査し（素 → aggressive → backlight 強調フレームの同タイル）、タイル座標から
    /// 元画像座標へ逆変換して返す。lowConf と同じ理由で eyeRatio 下限は 0.45 に厳格化し、
    /// 重なりタイルが同じ顔を二重に拾った分は IoU で間引く。
    private func tiledDetect(_ image: UIImage) -> [FaceLandmarkSet] {
        guard let cropLandmarker = landmarkerForCrop else { return [] }
        let enhanced = enhance(image, level: .aggressive)
        let backlit = enhance(image, level: .backlight)
        var found: [FaceLandmarkSet] = []
        for tile in Self.detectionTiles {
            var candidate: FaceLandmarkSet?
            for variant in [image, enhanced, backlit].compactMap({ $0 }) {
                guard let cropped = cropImage(variant, normalizedRect: tile),
                      let mpImage = try? MPImage(uiImage: cropped),
                      let result = try? cropLandmarker.detect(image: mpImage),
                      let first = result.faceLandmarks.first else { continue }
                let points = first.map { FaceLandmark(x: $0.x, y: $0.y, z: $0.z) }
                // remapped 後の座標系で妥当性を評価する必要があるので、makeLandmarkSet は
                // 一時 tile 座標では geom を過小評価するため remap 後に判定する。
                let raw = FaceLandmarkSet(
                    points: points,
                    confidence: Float(min(1.0, Double(points.count) / Double(FaceLandmarkSet.fullMeshCount)))
                ).remapped(into: tile)
                if let vetted = makeLandmarkSet(points: raw.points, eyeRatioRange: 0.45...1.0,
                                                imageSize: image.size),
                   !vetted.isBodyLikeShape(in: image.size) {
                    candidate = vetted
                    break
                }
            }
            guard let remapped = candidate else { continue }
            guard !found.contains(where: { iou($0.boundingBox, remapped.boundingBox) > 0.3 })
            else { continue }
            found.append(remapped)
        }
        return found
    }

    // MARK: - テンポラル ROI 再検出

    /// タイムスタンプが巻き戻った（新ストリーム/リスタート）か 1 秒を超えて飛んだ
    /// （シーク）場合は、前フレームの顔位置がもう意味を持たないので track を捨てる。
    /// 採用候補に対する体誤フィット検証パス。s5 実測で誤モザイク（lowCy）の大半が
    /// 画面下半分（胸・股への顔メッシュフィット)に集中し、mp/enhance 経路にも baseline
    /// から存在するため、最終採用の直前に「疑わしい候補」だけを再確認する。「疑わしい」は
    /// 位置（画面下半分）**または**縦長の体誤フィット形状（`isSuspectBodyRegion`）で判定する。
    /// 位置だけで判定すると、体・首・肩への誤フィットが画面上部で起きたときに検証を
    /// すり抜けてしまうため（首・肩は画面上半分にも及ぶ）。
    /// 検証本体: bbox の 1.3 倍 crop を IMG モードで再検出し、eyeRatio ≥ 0.45（lowConf/タイルと
    /// 同じ厳格値）+ 位置一致（IoU>0.3）を満たさなければ棄却。体フィットは文脈（video モードの
    /// 追跡状態）が切れたタイト crop では再現しにくく、実顔は再検出できるという非対称を使う。
    /// 縦長でない正方形〜横長の候補は、上半分では従来どおり検証をスキップする
    /// （正位置・正形状の検出率への影響を最小にするため）。
    private let verifySuspectCy: CGFloat = 0.55
    private let verifyCropExpansion: CGFloat = 1.3

    /// 再検出結果に要求する confidence 下限。`makeLandmarkSet` の confidence は
    /// 面数比 ×(0.5 + 0.5×幾何スコア) なので、0.6 は「ほぼフルメッシュ かつ 幾何スコアが
    /// 下限すれすれではない」ことを意味する。補助 bbox 経路の採用条件と同値。
    private let verifyMinConfidence: Float = 0.6

    /// 増光してようやく再検出できた顔に要求する confidence 下限。
    /// 素の crop より高くしてあるのは、増光が胴体の陰影も「顔らしく」均してしまうため。
    ///
    /// **これだけでは肘の誤検出は止まらなかった**（実測: `probe_body_elbow_01` の通過は
    /// 0.85 を超えるフルメッシュで、この閾値では 11% のまま）。止めたのは
    /// `isTrustedFlowSeed` 側。ここを残しているのは、増光経路が原理的に信頼度の低い
    /// 経路であることに変わりはなく、手元の素材に出ていない低 confidence の
    /// まぐれ通過を素通しにする理由が無いため。
    private let verifyMinConfidenceEnhanced: Float = 0.85

    /// - Parameter verifyAll: `true` なら「疑わしい候補」に限らず全候補を再検証する。
    ///   静止画経路（写真ロード・シードスキャン・再検出ボタン・素材追加）で使う。
    ///   静止画は 1 枚あたりの顔が少なくコストが問題にならないうえ、顔が 1 つなら
    ///   タップなしで即モザイクが確定する＝誤検出が最も高くつく経路なので、位置・形状で
    ///   絞らず全部確認する。動画・ライブは毎フレーム全候補を crop 再検出すると
    ///   実時間性が壊れるので従来どおり疑わしい候補のみ。
    /// - Parameter temporalGrace: `true` なら「直近で検証を通った場所」の単発の検証失敗を
    ///   数フレームだけ見逃す（`verifiedMemoryFrames`）。動画・ライブ経路で使う。
    ///   静止画は 1 枚ずつ独立に扱うので `false`。
    private func verifySuspiciousFaces(_ faces: [FaceLandmarkSet],
                                       in image: UIImage,
                                       verifyAll: Bool = false,
                                       temporalGrace: Bool = false) -> [FaceLandmarkSet] {
        guard let cropLandmarker = landmarkerForCrop else { return faces }
        // 増光通過の記録はこのフレーム限り（`reseedFlow` が同じフレームの結果に対して読む）。
        enhancedPassBoxes.removeAll(keepingCapacity: true)
        return faces.filter { face in
            let box = face.boundingBox
            guard verifyAll
                    || face.isSuspectBodyRegion(in: image.size, suspectMidY: verifySuspectCy)
            else { return true }
            verifyStats.examined += 1
            // 増光してようやく再検出できた場合の crop 平均輝度（診断専用）。
            // 採否の両方から読むので、`reject` より前に置く。
            var enhancedLuminance: Double?
            // 検証に落ちたときの共通後処理。直近で検証を通った顔なら猶予で残す。
            func reject(_ reason: VerifyRejectionReason) -> Bool {
                verifyStats.count(reason)
                if let luminance = enhancedLuminance {
                    verifyStats.record(luminance: luminance, as: .reject)
                }
                // 棄却の記憶は時系列経路（動画・ライブ）でだけ持つ。静止画は 1 枚ずつ独立で、
                // 連続棄却という概念が無いうえ、毎フレームの `ageRejectedMemory` が回らないので
                // 記憶が捨てられず溜まり続ける。
                if temporalGrace {
                    let streak = rememberRejected(box)
                    verifyStats.rejectStreaks[streak, default: 0] += 1
                }
                let saved = temporalGrace && isRecentlyVerified(box)
                if saved { verifyStats.savedByGrace += 1 }
                return saved
            }
            guard face.isPlausibleFace(minSpan: plausibilityMinSpan,
                                       eyeRatioRange: 0.45...1.0,
                                       imageSize: image.size) else {
                return reject(.preGate)
            }
            let roi = expandedClamped(box, factor: verifyCropExpansion)
            guard roi.width > 0, roi.height > 0,
                  let cropped = cropImage(image, normalizedRect: roi),
                  let redetection = redetectLandmarks(in: cropped, using: cropLandmarker) else {
                return reject(.noRedetection)
            }
            enhancedLuminance = redetection.enhancedLuminance
            let points = redetection.points.map { FaceLandmark(x: $0.x, y: $0.y, z: $0.z) }
            let meshFraction = Float(min(1.0, Double(points.count) / Double(FaceLandmarkSet.fullMeshCount)))
            let redetected = FaceLandmarkSet(points: points, confidence: meshFraction)
                .remapped(into: roi)
            // 再検出結果そのものを妥当性チェックに通す。ここを省いて位置一致（IoU）だけで
            // 採否を決めていた頃は「同じ場所でもう一度何かが見つかったか」しか見ておらず、
            // 誤検出が既に示した事実を聞き直しているだけだった。crop 内で改めて
            // 幾何スコア（目間比・目と口の上下・ピクセル換算縦横比）と面数を満たし、
            // かつ体形状でないことを要求する。
            guard let vetted = makeLandmarkSet(points: redetected.points,
                                               eyeRatioRange: 0.45...1.0,
                                               imageSize: image.size) else {
                return reject(.geometry)
            }
            // 増光してようやく見つかった顔は、素の crop で見つかった顔より疑わしい
            // （増光は胴体の陰影も顔らしく均してしまう）。その経路だけ confidence を厳しくする。
            let minConfidence = enhancedLuminance == nil ? verifyMinConfidence : verifyMinConfidenceEnhanced
            guard vetted.confidence >= minConfidence else { return reject(.confidence) }
            guard !vetted.isBodyLikeShape(in: image.size) else { return reject(.bodyShape) }
            guard iou(vetted.boundingBox, box) > 0.3 else { return reject(.displaced) }
            verifyStats.passed += 1
            if let luminance = enhancedLuminance {
                verifyStats.record(luminance: luminance, as: .pass)
                enhancedPassBoxes.append(box)
            }
            let prior = failStreak(at: box)
            verifyStats.passAfterStreaks[prior, default: 0] += 1
            forgetRejected(box)
            if temporalGrace { rememberVerified(box, priorFailStreak: prior) }
            return true
        }
    }

    // MARK: - crop 再検証の棄却理由の内訳（診断用）

    /// crop 再検証（`verifySuspiciousFaces`）が何を理由に候補を落としたかの集計。
    ///
    /// **ゲートのしきい値を実測なしに触らないための計測点。** 誤検出を下げる修正が
    /// 横顔の検出率を巻き添えにする事故が実際に起きており（`棄却の記憶` の不採用記録を参照）、
    /// 「横顔がどのゲートで落ちているか」を数字で分けられないと、直す場所を間違える。
    ///
    /// 加算しているだけで採否には一切影響しない。診断テストから読む。
    enum VerifyRejectionReason {
        /// crop に回す前の幾何ゲート（目間比・縦横比・目と口の上下）。
        case preGate
        /// タイト crop から顔を再検出できなかった。
        case noRedetection
        /// 再検出はできたが幾何ゲートを通らなかった。
        case geometry
        /// 幾何は通ったが confidence が下限未満。
        case confidence
        /// 縦長すぎて体形状と判定された（横顔もここに落ちうる）。
        case bodyShape
        /// 再検出した顔が元の候補と別の場所にいた（IoU 不足）。
        case displaced
    }

    /// 診断用の輝度サンプルの種類（`VerifyStats.record(luminance:as:)`）。
    enum LuminanceKind { case pass, reject, gate }

    struct VerifyStats {
        var examined = 0
        var passed = 0
        var savedByGrace = 0
        var preGate = 0
        var noRedetection = 0
        var geometry = 0
        var confidence = 0
        var bodyShape = 0
        var displaced = 0
        /// 「同じ場所で連続何回落ちたか」の分布（連続回数 → その回数に到達した件数）。
        /// 実顔の散発的な失敗と、体誤フィットの継続的な失敗を分けられるかを見るための計測。
        var rejectStreaks: [Int: Int] = [:]
        /// 検証を通った時点で、その場所が直前まで何回連続で落ちていたか（連続回数 → 件数）。
        /// 体誤フィットの「まぐれ通過」はフロー橋渡しの種になって十数フレームへ増幅するので、
        /// 通過そのものを直前の失敗歴で疑えるかを見る。
        var passAfterStreaks: [Int: Int] = [:]
        /// 増光してようやく再検出できた crop の平均輝度（診断専用）。
        /// 暗さゲート `verifyEnhanceLuminance` を実測で決めるための材料で、
        /// 「実顔がどの暗さで救われ、顔なし素材がどの暗さで通ってしまうか」を分けて見る。
        var enhancedPassLuminance: [Double] = []
        var enhancedRejectLuminance: [Double] = []
        /// 素の crop で再検出できず、**暗さゲートを判定した**ときの中央輝度（診断専用）。
        /// 増光に入ったかどうかに関わらず記録するので、「ゲートで弾かれて増光を
        /// 試せなかった crop がどのくらいの明るさか」が分かる。
        var enhanceGateLuminance: [Double] = []

        /// 診断用の輝度サンプルを記録する。**上限つき**。
        ///
        /// `resetVerifyStats()` を呼ぶのは診断テストだけで、**アプリ本体では誰も呼ばない**。
        /// 上限が無いとライブ検出（毎フレーム走る）で配列が際限なく伸び、
        /// 長い動画を再生し続けるだけでメモリを食う。分布を見るのが目的なので
        /// 頭 `luminanceSampleLimit` 件で足りる。
        mutating func record(luminance: Double, as kind: LuminanceKind) {
            switch kind {
            case .pass: Self.append(luminance, to: &enhancedPassLuminance)
            case .reject: Self.append(luminance, to: &enhancedRejectLuminance)
            case .gate: Self.append(luminance, to: &enhanceGateLuminance)
            }
        }

        private static let luminanceSampleLimit = 200

        private static func append(_ value: Double, to array: inout [Double]) {
            guard array.count < luminanceSampleLimit else { return }
            array.append(value)
        }

        mutating func count(_ reason: VerifyRejectionReason) {
            switch reason {
            case .preGate: preGate += 1
            case .noRedetection: noRedetection += 1
            case .geometry: geometry += 1
            case .confidence: confidence += 1
            case .bodyShape: bodyShape += 1
            case .displaced: displaced += 1
            }
        }
    }

    /// 直近の検出セッションの棄却内訳。診断テストが読む前に `resetVerifyStats()` する。
    private(set) var verifyStats = VerifyStats()

    func resetVerifyStats() { verifyStats = VerifyStats() }

    // MARK: - 棄却の連続回数（実顔と体誤フィットを分ける非対称）

    /// 同じ場所で crop 再検証に**連続して**落ちた回数の記憶。
    ///
    /// 実顔も動きブレ・角度で単発の検証失敗を起こす（実測: profile.mov で 78 回中 11 回失敗、
    /// それでも検出は 91/91 フレーム成立）。一方で体誤フィットは同じ場所でほぼ毎フレーム
    /// 落ち続ける（実測: torso で 29 回中 28 回失敗）。**落ちたかどうかでは両者を区別できないが、
    /// 落ち続けたかどうかでは区別できる**というのがここの前提。
    ///
    /// 通過の記憶（`verifiedMemory`）が「顔を増やす方向」にしか働かないのに対し、こちらは
    /// 顔を減らす方向に働くので、検出率の退行に直結する。しきい値は必ず実測で決めること。
    private struct RejectedBox {
        let box: CGRect
        let framesLeft: Int
        let failStreak: Int
    }
    private var rejectedMemory: [RejectedBox] = []
    /// 棄却の記憶を保持するフレーム数。検出が途切れている間も場所を覚えておく必要があるため、
    /// 通過の記憶（2 フレーム）より長く取る。
    private let rejectedMemoryFrames = 4

    private func ageRejectedMemory() {
        rejectedMemory = rejectedMemory.compactMap {
            $0.framesLeft <= 1
                ? nil
                : RejectedBox(box: $0.box, framesLeft: $0.framesLeft - 1, failStreak: $0.failStreak)
        }
    }

    /// 棄却を記録し、その場所での連続棄却回数を返す。
    @discardableResult
    private func rememberRejected(_ box: CGRect) -> Int {
        let streak = (rejectedMemory.first { iou($0.box, box) > verifiedMemoryIoU }?.failStreak ?? 0) + 1
        rejectedMemory.removeAll { iou($0.box, box) > verifiedMemoryIoU }
        rejectedMemory.append(
            RejectedBox(box: box, framesLeft: rejectedMemoryFrames, failStreak: streak))
        return streak
    }

    /// その場所での現在の連続棄却回数（記憶がなければ 0）。
    private func failStreak(at box: CGRect) -> Int {
        rejectedMemory.first { iou($0.box, box) > verifiedMemoryIoU }?.failStreak ?? 0
    }

    /// 検証を通った場所の棄却記憶は捨てる（連続でなくなったため）。
    private func forgetRejected(_ box: CGRect) {
        rejectedMemory.removeAll { iou($0.box, box) > verifiedMemoryIoU }
    }

    // MARK: - 検証通過の記憶（実顔のモザイクちらつき止め）

    /// 直近フレームで crop 再検証を**通った** bbox の記憶。
    ///
    /// 全候補を毎フレーム再検証するようにした結果（`verifyAndPruneTracks` の doc）、
    /// 実顔でも動きブレ・角度・まばたきで単発の検証失敗が起き、その 1〜2 フレームだけ
    /// モザイクが外れて見える（実機で確認）。検証は「その瞬間に crop からもう一度顔を
    /// 起こせたか」を見ているだけで、外れたフレームに顔が無いわけではない。
    ///
    /// そこで直近で検証を通った場所は、単発の失敗を `verifiedMemoryFrames` だけ見逃す。
    /// **この記憶は顔を増やす方向にしか働かない**ので、検出率（顔の見逃し）を悪化させる
    /// ことは原理的にない。逆向きの「棄却の記憶」（下の不採用記録）とは非対称。
    ///
    /// **猶予は「連続 `minPassStreakForGrace` フレーム検証を通った」場所にだけ与える。**
    /// 体誤フィットも数十フレームに 1 度はまぐれで検証を通るので、通過 1 回で猶予を
    /// 与えると胴体クリップの誤検出が 29% → 42% に戻る（実測。猶予の長さを 1 フレームに
    /// 縮めても変わらない＝増分はまぐれ通過の直後に集中している）。まぐれ通過は単発で、
    /// 実顔はほぼ毎フレーム通るので、通過の連続数が両者を分ける唯一の実測可能な非対称。
    private struct VerifiedBox {
        let box: CGRect
        let framesLeft: Int
        let passStreak: Int
        /// この場所が通過に転じる直前まで連続で落ちていた回数（`isTrustedFlowSeed` が読む）。
        let priorFailStreak: Int
    }
    private var verifiedMemory: [VerifiedBox] = []
    /// 猶予の長さ。`ageVerifiedMemory` が毎フレーム 1 減らし 1 以下で捨てるので、
    /// 2 は「通過の次の 1 フレームだけ見逃す」= 実測されたちらつき（1 フレーム抜け）を
    /// 埋める最小値。
    private let verifiedMemoryFrames = 2
    /// 猶予を与えるのに要求する連続通過フレーム数。
    private let minPassStreakForGrace = 2
    private let verifiedMemoryIoU: CGFloat = 0.3

    private func ageVerifiedMemory() {
        verifiedMemory = verifiedMemory.compactMap {
            $0.framesLeft <= 1
                ? nil
                : VerifiedBox(box: $0.box, framesLeft: $0.framesLeft - 1,
                              passStreak: $0.passStreak, priorFailStreak: $0.priorFailStreak)
        }
    }

    /// - Parameter priorFailStreak: 通過に転じる直前までの連続棄却回数。連続通過の 2 回目以降は
    ///   1 回目に記録した値を引き継ぐ（「落ち続けていた場所か」は通過が続いても変わらないため）。
    private func rememberVerified(_ box: CGRect, priorFailStreak: Int) {
        let previous = verifiedMemory.first { iou($0.box, box) > verifiedMemoryIoU }
        let streak = (previous?.passStreak ?? 0) + 1
        let prior = previous?.priorFailStreak ?? priorFailStreak
        verifiedMemory.removeAll { iou($0.box, box) > verifiedMemoryIoU }
        verifiedMemory.append(
            VerifiedBox(box: box, framesLeft: verifiedMemoryFrames,
                        passStreak: streak, priorFailStreak: prior))
    }

    private func isRecentlyVerified(_ box: CGRect) -> Bool {
        verifiedMemory.contains {
            iou($0.box, box) > verifiedMemoryIoU && $0.passStreak >= minPassStreakForGrace
        }
    }

    // MARK: - 検討して不採用にした「棄却の記憶」

    /// **不採用の記録（同じ実装を再度作らないため）。**
    /// 体誤フィットは同じ場所で毎フレーム候補に挙がり、そのほとんどは crop 再検証で落ちるが、
    /// 数十フレームに 1 度まぐれで通り抜け、その 1 フレームがオプティカルフロー橋渡し
    /// （`advanceFlowBridge`。検出器が全滅したフレームを繋ぐ経路なので原理的に検証できない）の
    /// 種になって十数フレームへ増幅される（実測: 通過 1 フレーム → フロー 13 フレーム）。
    /// そこで「同じ場所で最近棄却された bbox」を数フレーム覚えてフロー出力から落とす実装を
    /// 試した。誤検出は胴体クリップで 29% → 2% まで落ちたが、**横顔がモザイクから外れる退行**が
    /// 出た（`RealFaceMosaicTests` の横顔区間。全経路に適用した版でもフロー出力だけに絞った版でも
    /// 同じ）。横顔は crop 再検証（eyeRatio 0.45 以上を要求）に落ちる頻度が高く、
    /// 体誤フィットと**同じゲートで同じように落ちる**ため、棄却理由では両者を区別できない。
    /// **顔を見逃す退行は誤モザイクより重い**ので、この方向は捨てた。
    ///
    /// **決着（2026-07-29）**: 増幅は「棄却を使って顔を消す」のではなく
    /// **「まぐれ通過をフローの種にしない」**（`isTrustedFlowSeed`）で止めた。誤検出は
    /// torso 29% → 2%、実顔 8 本の検出フレーム数は**完全に不変**。棄却の記憶が横顔を殺したのは、
    /// 実顔も検証に落ちること自体はあるのに（実測: profile.mov で 78 回中 11 回失敗、
    /// それでも検出は 91/91 成立）、その棄却を根拠に顔を消していたため。
    /// 落ちた事実ではなく「落ち続けた直後の単発通過」だけを疑えば両者は分かれる。
    ///
    /// なお当初立てた「crop 再検証の横顔リコールを上げる」（yaw 推定で eyeRatio ゲートを
    /// 角度依存にする）という仮説は**計測で否定された**。crop 再検証は横顔を落としていない
    /// （profile.mov の棄却 11 件はすべて preGate 2 / 再検出失敗 9 で、eyeRatio 由来でも
    /// 体形状ゲート由来でもない）。棄却理由の内訳は `VerifyStats` から取れる。

    private func resetTracksIfNeeded(timestampMs: Int) {
        if lastVideoTimestampMs != .min,
           timestampMs <= lastVideoTimestampMs || timestampMs - lastVideoTimestampMs > 1000 {
            trackedFaces.removeAll()
            flowStates = []
            consecutiveFlowFrames = 0
            verifiedMemory.removeAll()
            rejectedMemory.removeAll()
        }
        lastVideoTimestampMs = timestampMs
    }

    /// 前フレームで検出した顔の bbox を広げた ROI を IMG モードで再走査する。
    /// 採用条件は「妥当な顔であること」に加えて「前フレームと同じ顔とみなせる連続性」
    /// （IoU > 0.1 かつ面積比 0.3〜3.0）。誤検出が track を乗っ取って居座るのを防ぐ。
    /// canonical 正面顔メッシュ（468点、frontalUV）を bbox にアフィンで貼り付ける。
    /// 補助検出器が bbox は拾えたが MP がメッシュ取得に失敗したフレームで、
    /// 「近似メッシュ + 低 confidence」で残す最終フォールバック。
    /// TrackingEvaluator の lockThreshold=0.5 は越えないので tracking 状態は
    /// 生成しないが、`LandmarkSmoother` は保持できるので次フレームまでの
    /// ちらつき軽減に効く。
    private func canonicalMeshFitted(to normalizedBox: CGRect,
                                     confidence: Float = 0.4) -> FaceLandmarkSet {
        let uv = FaceMeshTopology.frontalUV
        let count = FaceMeshTopology.vertexCount
        var pts: [FaceLandmark] = []
        pts.reserveCapacity(count)
        let bx = Float(normalizedBox.minX), by = Float(normalizedBox.minY)
        let bw = Float(normalizedBox.width), bh = Float(normalizedBox.height)
        for i in 0..<count {
            let u = uv[i * 2]
            let v = uv[i * 2 + 1]
            pts.append(FaceLandmark(x: bx + u * bw, y: by + v * bh, z: 0))
        }
        return FaceLandmarkSet(points: pts, confidence: confidence)
    }

    private func redetectFromTrackedBoxes(image: UIImage) -> [FaceLandmarkSet] {
        guard let cropLandmarker = landmarkerForCrop, !trackedFaces.isEmpty else { return [] }
        var results: [FaceLandmarkSet] = []
        for index in trackedFaces.indices {
            let oldBox = trackedFaces[index].box
            // A-1: Kalman を1ステップ進めた予測位置を ROI 中心にする。速い頭部運動でも
            // ROI が顔から外れないので、tiled 全滅リカバリの 10-45f 遅延が短縮される。
            trackedFaces[index].kalman.predict(dt: 1.0)
            let predictedBox = trackedFaces[index].kalman.predictedBox
            let speed = trackedFaces[index].kalman.speedMagnitude
            // 速度連動の ROI 拡大: speed=0 で基本値、速度が上がるほど拡大して先取り。
            // 検出ミスが続いた場合の従来の漸増も併用（速度がない状態で顔だけ動く場合の保険）。
            let missBoost = roiExpansionPerMiss * CGFloat(trackedFaces[index].missCount)
            let speedBoost = min(1.5, speed * 15.0)  // speed 0.1（画面10%/f）で +1.5
            let factor = min(roiExpansion + missBoost + speedBoost, roiExpansionMax)
            let roi = expandedClamped(predictedBox, factor: factor)
            guard roi.width > 0, roi.height > 0,
                  let cropped = cropImage(image, normalizedRect: roi) else {
                trackedFaces[index].missCount += 1
                continue
            }
            // 素の crop で失敗したら強調（暗所 → 逆光の順）をかけて再試行する。
            // 全画面の enhance ではモデル入力への縮小で潰れる小顔も、crop + 強調なら
            // 拾えることがある。crop は小さいので追加コストは僅少。
            let upscaled = upscaledIfSmall(cropped)
            var detectedFace: [FaceLandmark]?
            for variant in [upscaled,
                            enhance(upscaled, level: .aggressive),
                            enhance(upscaled, level: .backlight)].compactMap({ $0 }) {
                guard let mpImage = try? MPImage(uiImage: variant),
                      let result = try? cropLandmarker.detect(image: mpImage),
                      let first = result.faceLandmarks.first else { continue }
                detectedFace = first.map { FaceLandmark(x: $0.x, y: $0.y, z: $0.z) }
                break
            }
            guard let points = detectedFace else {
                trackedFaces[index].missCount += 1
                continue
            }
            let meshFraction = Float(min(1.0, Double(points.count) / Double(FaceLandmarkSet.fullMeshCount)))
            let raw = FaceLandmarkSet(points: points, confidence: meshFraction).remapped(into: roi)
            guard let remapped = makeLandmarkSet(points: raw.points,
                                                 eyeRatioRange: plausibilityEyeRatioRange,
                                                 imageSize: image.size) else {
                trackedFaces[index].missCount += 1
                continue
            }
            let newBox = remapped.boundingBox
            let areaRatio = oldBox.width * oldBox.height > 0
                ? (newBox.width * newBox.height) / (oldBox.width * oldBox.height)
                : 0
            guard iou(newBox, oldBox) > 0.1,
                  (0.3...3.0).contains(areaRatio) else {
                trackedFaces[index].missCount += 1
                continue
            }
            trackedFaces[index].box = newBox
            trackedFaces[index].missCount = 0
            trackedFaces[index].kalman.update(observation: newBox)
            results.append(remapped)
        }
        trackedFaces.removeAll { $0.missCount >= maxTrackMisses }
        return results
    }

    /// `rect` を中心固定で `factor` 倍に広げ、[0, 1] にクランプした矩形を返す。
    /// クランプ後の矩形を crop と remap の両方に使うことで座標系のズレを避ける。
    private func expandedClamped(_ rect: CGRect, factor: CGFloat) -> CGRect {
        let cx = rect.midX, cy = rect.midY
        let w = rect.width * factor, h = rect.height * factor
        let x0 = max(0, cx - w / 2), y0 = max(0, cy - h / 2)
        let x1 = min(1, cx + w / 2), y1 = min(1, cy + h / 2)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// 再検証の crop をこの平均輝度未満なら「暗所」とみなし、増光して追試する。
    ///
    /// **この値では実顔と誤検出を分けられない。** 実測（`[ENHANCE] gate=` 計測、中央輝度）:
    ///
    /// | 素材 | 中央輝度 |
    /// |---|---|
    /// | 暗所(実顔) | 0.024..0.094 |
    /// | 肘(顔なし) | 0.028..0.060 |
    /// | 胴体(顔なし) | 0.153..0.251 |
    /// | 遮蔽(実顔) | 0.367..0.585 |
    /// | 逆光(実顔) | 0.414..0.831 |
    /// | 横顔・群衆(実顔) | 0.600..0.628 |
    ///
    /// **顔なし素材の方が暗い**という逆転が起きているので、明るさで足切りしても
    /// 誤検出は減らない。分離を担うのは `isTrustedFlowSeed`（増光通過をフローの種に
    /// しない）と `verifyMinConfidenceEnhanced` の 2 つで、この閾値の役目は
    /// **明るい素材で無駄な増光推論を走らせないコスト上の足切り**だけ。
    ///
    /// 0.60 は遮蔽（0.367..0.585）を全部拾い、逆光の暗い側も拾える位置。
    /// 胴体は 0.32 の頃から 28 回増光を試して一度も顔と誤認していない（`pass=0`）。
    ///
    /// **動かしたら `DiagFaceCoverageTests`（実顔の下限）・
    /// `SampleFalsePositiveTests`（顔なし素材の 10% 上限）・
    /// `DValidLiveModelTests`（被覆率の下限）を測り直すこと。**
    private let verifyEnhanceLuminance: CGFloat = 0.60

    /// 再検証用の crop 検出。素のまま 1 回試し、**暗い crop のときだけ**
    /// 本検出と同じ増光を重ねて追試する。
    ///
    /// なぜ要るか: 本検出（`mpDetectImageWithEnhance`）は暗所で `enhance` を段階的に掛けて
    /// 顔を見つけているのに、この再検証だけ素の crop を 1 回試して諦めていた。
    /// 「本検出は見つけたのに再検証で消える」（棄却理由 `noRedetection`）が暗所素材に
    /// 集中するのはこの非対称のため。実測（実機・`probe_hard_dark`）で 45 フレーム中
    /// 20 フレームがこれで落ちていた。
    ///
    /// **明るい crop には掛けない。** 増光は胴体のような誤検出候補も再検証に通りやすくする。
    /// 顔なし素材は暗所ではないので、暗さで発動条件を絞れば誤検出への影響を避けられる
    /// （`SampleFalsePositiveTests` の 10% 上限を守るための条件）。
    /// - Returns: 再検出できたランドマークと、**増光経路で見つけた場合のみ**その crop の
    ///   平均輝度（素の crop で見つかったときは `nil`）。呼び出し側はこれで
    ///   「増光に頼ったか」を判定し、confidence の要求を切り替える。
    private func redetectLandmarks(
        in cropped: UIImage, using landmarker: FaceLandmarker
    ) -> (points: [NormalizedLandmark], enhancedLuminance: Double?)? {
        func detect(_ image: UIImage) -> [NormalizedLandmark]? {
            guard let mpImage = try? MPImage(uiImage: upscaledIfSmall(image)),
                  let result = try? landmarker.detect(image: mpImage) else { return nil }
            return result.faceLandmarks.first
        }
        if let first = detect(cropped) { return (first, nil) }
        let luminance = meanLuminance(of: cropped)
        verifyStats.record(luminance: Double(luminance), as: .gate)
        guard luminance < verifyEnhanceLuminance else { return nil }
        // 本検出と同じ順（軽い増光 → 強い増光）。moderate は暗所にはほぼ効かないので省く。
        for level in [EnhanceLevel.aggressive, .backlight] {
            if let boosted = enhance(cropped, level: level), let first = detect(boosted) {
                return (first, Double(luminance))
            }
        }
        return nil
    }

    /// 画像**中央 50% 領域**の平均輝度（0...1）。`CIAreaAverage` で 1x1 に畳んで
    /// 1 画素だけ読む（画素ループを回すと再検証のたびに実時間性が壊れる）。
    ///
    /// **全体平均ではなく中央を見る。** 逆光は「背景が明るく、顔だけ暗い」ので、
    /// 全体平均だと「暗くない」と判定されて増光の追試が発動しない
    /// （実測: `probe_hard_backlight` は増光経路に一度も入らず、被覆率 0% だった）。
    /// 再検証の crop は顔の bbox を 1.3 倍しただけなので、中央は必ず顔にあたる。
    private func meanLuminance(of image: UIImage) -> CGFloat {
        guard let cg = image.cgImage else { return 1 }
        let ci = CIImage(cgImage: cg)
        let full = ci.extent
        let center = full.insetBy(dx: full.width * 0.25, dy: full.height * 0.25)
        guard center.width > 0, center.height > 0 else { return 1 }
        guard let output = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: ci,
            kCIInputExtentKey: CIVector(cgRect: center)
        ])?.outputImage else { return 1 }
        var pixel = [UInt8](repeating: 0, count: 4)
        ciContext.render(output, toBitmap: &pixel, rowBytes: 4,
                         bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                         format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        return (0.299 * CGFloat(pixel[0]) + 0.587 * CGFloat(pixel[1])
                + 0.114 * CGFloat(pixel[2])) / 255
    }

    /// 小さい ROI crop は MediaPipe の検出下限を割りやすいので、短辺が `minSide` px
    /// 未満なら拡大してから検出させる（小顔対策）。
    private func upscaledIfSmall(_ image: UIImage, minSide: CGFloat = 256) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let side = min(w, h)
        guard side > 0, side < minSide else { return image }
        let scale = minSide / side
        let newSize = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    // MARK: - MediaPipe (既存ロジックを切り出し)

    private func mpDetectImageWithEnhance(_ image: UIImage) -> ([FaceLandmarkSet], FaceDetectionSource) {
        if let result = detectAllImage(image) { return (result, .mp) }
        if let e1 = enhance(image, level: .moderate), let result = detectAllImage(e1) { return (result, .enhance) }
        if let e2 = enhance(image, level: .aggressive), let result = detectAllImage(e2) { return (result, .enhance) }
        if let e3 = enhance(image, level: .backlight), let result = detectAllImage(e3) { return (result, .enhance) }
        return ([], .none)
    }

    private func mpDetectVideoWithEnhance(_ image: UIImage, timestampMs: Int) -> ([FaceLandmarkSet], FaceDetectionSource) {
        if let result = detectAllVideoFrame(image, timestampMs: timestampMs) { return (result, .mp) }
        // enhance の各パスは +1ms ずつ進める（video モードは単調増加が必須）
        if let e1 = enhance(image, level: .moderate),
           let result = detectAllVideoFrame(e1, timestampMs: timestampMs + 1) { return (result, .enhance) }
        if let e2 = enhance(image, level: .aggressive),
           let result = detectAllVideoFrame(e2, timestampMs: timestampMs + 2) { return (result, .enhance) }
        if let e3 = enhance(image, level: .backlight),
           let result = detectAllVideoFrame(e3, timestampMs: timestampMs + 3) { return (result, .enhance) }
        return ([], .none)
    }

    // MARK: - 補助 bbox 検出器による補完

    /// MP の検出結果に対し、補助検出器（BlazeFace / YuNet / 並走）で見つかった bbox のうち
    /// MP と重ならないものを ROI として MP IMG モードに再検出させ、得られた 478 ランドマークを
    /// 元画像座標に逆変換して追加する。取れなかった bbox は捨てる（合成メッシュは作らない＝品質第一）。
    private func augmentWithBBoxDetector(
        image: UIImage,
        mpResults: [FaceLandmarkSet],
        useImageMode: Bool
    ) -> [FaceLandmarkSet] {
        guard let bboxDetector else { return mpResults }
        let rawBoxes = bboxDetector.detectFaceBoundingBoxes(in: image)
        if rawBoxes.isEmpty { return mpResults }
        // 補助検出器の生 bbox を「明らかに顔ではない形状」で前段ガードする。
        // 大きさ・縦横比とも**ピクセル換算**で判定する（正規化のまま持つと素材の向きだけで
        // 実顔が落ちる）。判定の実体と実測の根拠は `RawFaceBoxGate` を参照。
        let candidateBoxes = rawBoxes.filter { RawFaceBoxGate.accepts($0, imageSize: image.size) }
        if candidateBoxes.isEmpty { return mpResults }
        let mpBoxes = mpResults.map { $0.boundingBox }
        let novelBoxes = candidateBoxes.filter { vb in
            !mpBoxes.contains { iou($0, vb) > 0.3 }
        }
        if novelBoxes.isEmpty { return mpResults }

        // IMG モード自身は本体 landmarker を流用、VID は IMG 専用の追加 landmarker を使う。
        let cropLandmarker = useImageMode ? landmarker : landmarkerForCrop
        guard let cropLandmarker else { return mpResults }

        var extras: [FaceLandmarkSet] = []
        for box in novelBoxes {
            if looksLikeFace(box, in: image),
               let cropped = cropImage(image, normalizedRect: box),
               let mpImage = try? MPImage(uiImage: upscaledIfSmall(cropped)),
               let result = try? cropLandmarker.detect(image: mpImage),
               let face = result.faceLandmarks.first {
                let points = face.map { FaceLandmark(x: $0.x, y: $0.y, z: $0.z) }
                let meshFraction = Float(min(1.0, Double(points.count) / Double(FaceLandmarkSet.fullMeshCount)))
                let raw = FaceLandmarkSet(points: points, confidence: meshFraction).remapped(into: box)
                // 補助検出器発の候補にはソフトマージンを使わない厳格な妥当性チェックを行う。
                // アップスケールした体・首・肩の crop に MP が顔メッシュをハルシネートすると、
                // ソフトマージン（境界横顔用）を通り抜けて体モザイクになる。
                // 面数完全 × 目間比 0.45 以上を要求 (isPlausibleFace の元来の閾値相当)。
                guard raw.isPlausibleFace(minSpan: plausibilityMinSpan,
                                          eyeRatioRange: 0.45...1.0,
                                          imageSize: image.size),
                      let vetted = makeLandmarkSet(points: raw.points,
                                                   eyeRatioRange: 0.45...1.0,
                                                   imageSize: image.size),
                      vetted.confidence >= 0.6 else {
                    continue
                }
                // 加えて、remap 後のメッシュが縦横比で顔から外れていたら棄却
                // （torso 上に MP がメッシュを描いたケースを二重防御）。ここも
                // **ピクセル換算**で見る。旧実装は正規化 w/h 0.6...1.4 で、実測では
                // 正真正銘の顔メッシュ（ピクセル h/w 1.00〜1.22）が縦動画で正規化
                // 1.42〜1.63 になり全部落ちていた。
                // 低 confidence 救済経路と同じ体ゲート（h/w ≤ 1.4）＋横に潰れすぎた
                // 形状（h/w < 0.6）の除外に置き換える。
                guard let vPixelAspect = vetted.pixelAspectRatio(in: image.size),
                      vPixelAspect >= 0.6,
                      !vetted.isBodyLikeShape(in: image.size) else { continue }
                extras.append(vetted)
            }
            // A-2 の canonical mesh フォールバックは削除。補助検出器（YuNet / Vision /
            // MP FaceDetector）は体・服・手のような顔ではない領域を bbox で拾うことがあり、
            // MediaPipe がメッシュ抽出を拒否した bbox に無理に canonical mesh を貼ると
            // 体にモザイクが乗る誤検知になる。横顔・逆光の穴埋めは Kalman ROI 予測 (A-1)
            // + lookupFaces の直近ホールドフォールバックで拾う。
        }
        return deduplicated(mpResults + extras)
    }

    // MARK: - 重複検出の間引き（NMS）

    /// 同一顔の重複を間引く IoU 閾値。別人の顔同士がここまで重なることは実質ないため、
    /// 「ほぼ同じ位置・同じ大きさ」だけを重複とみなす保守的な値。
    private let duplicateIoUThreshold: CGFloat = 0.5
    /// 同一顔の重複を間引く包含率閾値（交差 ÷ 小さい方の面積）。
    private let duplicateContainmentThreshold: CGFloat = 0.85

    /// MP 本体の結果と補助 bbox 由来の crop 再検出結果を重複排除して返す。
    ///
    /// `:843` の前段フィルタは「補助検出器の生 bbox」対「478 点メッシュの外接矩形」を
    /// 比べており矩形の定義が違うため、同じ顔でも IoU が閾値を割って素通りする。
    /// また extras 同士（BlazeFace と YuNet が同じ顔を返した場合）の重複も見ていない。
    /// そこで最終的に **メッシュ外接矩形同士** で判定し直す。
    ///
    /// 判定は 2 条件の OR:
    /// - IoU > 0.5: 大きさが揃った重複（ずれただけの同一顔）を拾う。
    /// - 包含率 > 0.85: 実測の重複ペアは IoU 0.49〜0.76 とばらついた一方、包含率は
    ///   すべて 0.90 以上だった（大小の違う同一顔で、小さい方が大きい方にほぼ収まる）。
    ///   IoU だけで拾おうとすると閾値を 0.45 以下まで下げる必要があり、そちらの方が
    ///   隣り合う別人の顔を潰すリスクが高い。
    ///
    /// 隣接する別人の顔は互いにほぼ収まることも 5 割超重なることもないため、
    /// 複数人シーンの検出数は落とさない。
    /// 残す優先度は confidence 降順（同値なら元の並び順＝MP 本体が先）。
    /// 返り値の並びは元の順序を保つ（下流の追跡・選択が index の安定を前提にするため）。
    private func deduplicated(_ faces: [FaceLandmarkSet]) -> [FaceLandmarkSet] {
        guard faces.count > 1 else { return faces }
        let ranked = faces.enumerated().sorted { lhs, rhs in
            lhs.element.confidence == rhs.element.confidence
                ? lhs.offset < rhs.offset
                : lhs.element.confidence > rhs.element.confidence
        }
        var keptIndices: [Int] = []
        var keptBoxes: [CGRect] = []
        for (index, face) in ranked {
            let box = face.boundingBox
            let duplicated = keptBoxes.contains { kept in
                iou(kept, box) > duplicateIoUThreshold
                    || containmentRatio(kept, box) > duplicateContainmentThreshold
            }
            guard !duplicated else { continue }
            keptIndices.append(index)
            keptBoxes.append(box)
        }
        return keptIndices.sorted().map { faces[$0] }
    }

    /// 交差面積 ÷ 小さい方の面積。片方がもう片方に収まっているほど 1.0 に近づく。
    private func containmentRatio(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let minArea = min(a.width * a.height, b.width * b.height)
        return minArea > 0 ? (inter.width * inter.height) / minArea : 0
    }

    /// UIImage のピクセル寸法（UIImage.size はポイント単位で scale 依存のため CGImage を使う）。
    private func pixelSize(of image: UIImage) -> CGSize {
        guard let cg = image.cgImage else { return image.size }
        return CGSize(width: cg.width, height: cg.height)
    }

    private func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let interArea = inter.width * inter.height
        let unionArea = a.width * a.height + b.width * b.height - interArea
        return unionArea > 0 ? interArea / unionArea : 0
    }

    /// 画像を正規化 rect (左上原点・[0, 1]) で切り抜く。`cropping(to:)` のために
    /// ピクセル座標へ変換し、画像範囲内にクランプする。
    private func cropImage(_ image: UIImage, normalizedRect: CGRect) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let x = max(0, normalizedRect.minX * w)
        let y = max(0, normalizedRect.minY * h)
        let pxRect = CGRect(
            x: x, y: y,
            width: min(w - x, normalizedRect.width * w),
            height: min(h - y, normalizedRect.height * h)
        ).integral
        guard pxRect.width > 0, pxRect.height > 0,
              let cropped = cg.cropping(to: pxRect) else { return nil }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }

    // MARK: - Detection helpers

    private func detectAllImage(_ image: UIImage) -> [FaceLandmarkSet]? {
        guard let mpImage = try? MPImage(uiImage: image),
              let result = try? landmarker.detect(image: mpImage),
              !result.faceLandmarks.isEmpty else { return nil }
        return convertAll(result, imageSize: image.size)
    }

    private func detectAllVideoFrame(_ image: UIImage, timestampMs: Int) -> [FaceLandmarkSet]? {
        guard let mpImage = try? MPImage(uiImage: image),
              let result = try? landmarker.detect(
                  videoFrame: mpImage,
                  timestampInMilliseconds: timestampMs
              ),
              !result.faceLandmarks.isEmpty else { return nil }
        return convertAll(result, imageSize: image.size)
    }

    private enum EnhanceLevel { case moderate, aggressive, backlight }

    /// 暗所・ぼやけ・逆光補正。
    /// moderate: 軽微な暗さ・白飛びを改善。
    /// aggressive: 暗い動画・夜間シーンで顔を検出できるよう全体を大幅増光。
    /// backlight: 逆光・人物のシルエットだけ暗いシーン向け。明部を強く抑え暗部を最大に持ち上げる。
    private func enhance(_ image: UIImage, level: EnhanceLevel) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        var ci = CIImage(cgImage: cgImage)
        switch level {
        case .moderate:
            ci = ci
                .applyingFilter("CIHighlightShadowAdjust", parameters: [
                    "inputHighlightAmount": 0.6,
                    "inputShadowAmount": 0.5
                ])
                .applyingFilter("CISharpenLuminance", parameters: [
                    "inputSharpness": 0.5,
                    "inputRadius": 1.5
                ])
        case .aggressive:
            ci = ci
                .applyingFilter("CIExposureAdjust", parameters: [
                    "inputEV": 1.5           // +1.5段分（約2.8倍）明るく
                ])
                .applyingFilter("CIHighlightShadowAdjust", parameters: [
                    "inputHighlightAmount": 0.8,
                    "inputShadowAmount": 0.9
                ])
                .applyingFilter("CIColorControls", parameters: [
                    "inputContrast": 1.1,
                    "inputBrightness": 0.05,
                    "inputSaturation": 1.0
                ])
                .applyingFilter("CISharpenLuminance", parameters: [
                    "inputSharpness": 0.7,
                    "inputRadius": 1.5
                ])
        case .backlight:
            // 逆光対策: 明部を抑え、暗部を最大に持ち上げ、ガンマでさらに暗部ディテールを引き出す。
            ci = ci
                .applyingFilter("CIHighlightShadowAdjust", parameters: [
                    "inputHighlightAmount": 0.3,
                    "inputShadowAmount": 1.0
                ])
                .applyingFilter("CIGammaAdjust", parameters: [
                    "inputPower": 0.65    // < 1.0 で暗部側を強く持ち上げる
                ])
                .applyingFilter("CISharpenLuminance", parameters: [
                    "inputSharpness": 0.6,
                    "inputRadius": 1.2
                ])
        }
        guard let out = ciContext.createCGImage(ci, from: ci.extent) else { return nil }
        return UIImage(cgImage: out, scale: image.scale, orientation: image.imageOrientation)
    }

    /// MediaPipe 結果の全顔を `[FaceLandmarkSet]` に変換する。
    /// 低いしきい値（暗所・ブレでも検出するため）で拾った誤検出を、幾何学的妥当性
    /// チェックで棄却する（例: 薄暗い場面で体や乳首を顔として検出するケース）。
    /// 全件棄却したらそのまま 0 件を返す（生検出を信頼するフォールバックは入れない。
    /// 唯一の検出が誤検出だった場合に乳首などを復活させてしまうため）。
    private func convertAll(_ result: FaceLandmarkerResult, imageSize: CGSize) -> [FaceLandmarkSet] {
        result.faceLandmarks.compactMap { face in
            let points = face.map { FaceLandmark(x: $0.x, y: $0.y, z: $0.z) }
            return makeLandmarkSet(points: points,
                                   eyeRatioRange: plausibilityEyeRatioRange,
                                   imageSize: imageSize)
        }
    }

    /// 検出後処理を1箇所に集約: メッシュ完全性 × 妥当性スコア × 面数比 で
    /// `confidence` を 0..1 の連続値化する。ROI/tiled/verifySuspicious/bbox augment の
    /// 各パスから共通で呼ぶ。スコア 0 は棄却で `nil`。
    fileprivate func makeLandmarkSet(
        points: [FaceLandmark],
        eyeRatioRange: ClosedRange<CGFloat>,
        imageSize: CGSize?
    ) -> FaceLandmarkSet? {
        // 面数比（0.5〜1.0）で「部分メッシュはやや低い confidence」を表現する。
        let meshCompleteness = Float(min(1.0, Double(points.count) / Double(FaceLandmarkSet.fullMeshCount)))
        let base = FaceLandmarkSet(points: points, confidence: meshCompleteness)
        let geom = base.plausibilityScore(
            minSpan: plausibilityMinSpan,
            eyeRatioRange: eyeRatioRange,
            imageSize: imageSize
        )
        guard geom > 0 else { return nil }
        // 部分メッシュは 0.5、フルメッシュは 1.0 を上限にする。境界横顔は geom≈0.3〜1.0 で
        // TrackingEvaluator の lockThreshold=0.5 は 0.5*0.5=0.25 で下回るため、
        // 面数完全 × geom≥0.71 か、部分メッシュ × geom=1.0 が実質の tracking ロック条件になる。
        let confidence = max(0.1, min(1.0, meshCompleteness * (0.5 + 0.5 * geom)))
        return FaceLandmarkSet(points: points, confidence: confidence)
    }
}
// swiftlint:enable type_body_length

// MARK: - 横顔用 3D メッシュの補助（候補枠・肌セグメンテーション）

/// 肌セグメンテーション（MediaPipe selfie multiclass、6 クラスのうち 3 = 顔の肌）の共有インスタンス。
/// モデルはライセンス確認が済むまでアプリに同梱しない（`ProfileMeshResources`）。無ければ `nil`。
private enum ProfileSkinSegmenter {
    static let faceSkinClass: UInt8 = 3
    static let lock = NSLock()
    static let shared: ImageSegmenter? = {
        guard let url = ProfileMeshResources.skinModelURL,
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        var options = ImageSegmenterOptions()
        options.baseOptions.modelAssetPath = url.path
        options.runningMode = .image
        options.shouldOutputCategoryMask = true
        options.shouldOutputConfidenceMasks = false
        return try? ImageSegmenter(options: options)
    }()
}

extension MediaPipeFaceLandmarkerAdapter {
    public func profileCandidateBoxes(in image: UIImage, excluding faces: [FaceLandmarkSet]) -> [CGRect] {
        guard let bboxDetector else { return [] }
        let known = faces.map { $0.boundingBox }
        return bboxDetector.detectFaceBoundingBoxes(in: image)
            .filter { RawFaceBoxGate.accepts($0, imageSize: image.size) }
            .filter { box in !known.contains { profileIoU($0, box) > 0.3 } }
    }

    public func profileSkinMask(in image: UIImage, around box: CGRect) -> ProfileSkinMask? {
        guard let segmenter = ProfileSkinSegmenter.shared, let cg = image.cgImage else { return nil }
        let (w, h) = (CGFloat(cg.width), CGFloat(cg.height))
        // 顔の枠の 2.4 倍の正方形（画像の内側に収める）を切り出して分割する。
        let side = min(max(box.width * w, box.height * h) * 2.4, min(w, h))
        let cx = box.midX * w, cy = box.midY * h
        let x0 = min(max(cx - side / 2, 0), w - side), y0 = min(max(cy - side / 2, 0), h - side)
        let rect = CGRect(x: x0.rounded(), y: y0.rounded(), width: side.rounded(), height: side.rounded())
        guard let cropped = cg.cropping(to: rect) else { return nil }
        ProfileSkinSegmenter.lock.lock()
        defer { ProfileSkinSegmenter.lock.unlock() }
        guard let mpImage = try? MPImage(uiImage: UIImage(cgImage: cropped)),
              let result = try? segmenter.segment(image: mpImage),
              let mask = result.categoryMask else { return nil }
        let data = mask.uint8Data
        let count = mask.width * mask.height
        let bytes = (0..<count).map { data[$0] == ProfileSkinSegmenter.faceSkinClass ? UInt8(1) : UInt8(0) }
        return ProfileSkinMask(
            bytes: bytes, width: mask.width, height: mask.height,
            originX: Int(rect.minX), originY: Int(rect.minY), scale: Float(rect.width) / Float(mask.width))
    }

    private func profileIoU(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let area = inter.width * inter.height
        let union = a.width * a.height + b.width * b.height - area
        return union > 0 ? area / union : 0
    }
}

#endif
// swiftlint:enable file_length
