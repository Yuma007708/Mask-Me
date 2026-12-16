import Foundation

#if canImport(CoreML) && canImport(CoreGraphics)
import CoreGraphics
import simd

/// 当てはめ結果が、検出枠に対して常識的な大きさ・位置かを見る**最低限の健全性ゲート**。
///
/// 3DDFA は何を渡しても「顔の形」を返す（実測: 後ろ向きに近い枠でも寸法比は正常）。
/// そのため、これは**顔かどうかの判定ではない**。顔でない枠を弾くのは検出側
/// （`RawFaceBoxGate`・YuNet の信頼度）の役目で、ここは当てはめの暴走（巨大・極小・枠外）だけを落とす。
public enum ProfileFitGate {
    /// 実測（正面〜真横 7 枚）で、68 点の高さ／枠の高さは 0.70〜0.78、中心のずれは枠の長辺の 0.05〜0.19 倍。
    public static func accepts(points: [SIMD3<Float>], box: [Float]) -> Bool {
        guard points.count >= TDDFABasis.landmarkCount, box.count == 4 else { return false }
        let ys = points[0..<TDDFABasis.landmarkCount].map { $0.y }
        let xs = points[0..<TDDFABasis.landmarkCount].map { $0.x }
        let boxH = box[3] - box[1], boxW = box[2] - box[0]
        guard boxH > 1, boxW > 1, let y0 = ys.min(), let y1 = ys.max(),
              let x0 = xs.min(), let x1 = xs.max() else { return false }
        let ratio = (y1 - y0) / boxH
        let center = SIMD2((x0 + x1) / 2, (y0 + y1) / 2)
        let boxCenter = SIMD2((box[0] + box[2]) / 2, (box[1] + box[3]) / 2)
        let offset = simd_length(center - boxCenter) / max(boxW, boxH)
        return ratio >= 0.5 && ratio <= 1.2 && offset <= 0.35
    }
}

/// 横顔用 3D メッシュの入口（静止画・1 フレーム）。モデルと基底を読み込み、
/// 顔検出枠（画像 px）ごとに描画用の `ProfileMeshFrame` を返す。
/// 動画では呼び出し側が `ProfileFaceTracker` を併用して前フレームの点を渡す。
public final class ProfileFaceService {
    public let template: ProfileMeshTemplate
    private let fitter: TDDFAFitter

    /// - Parameters:
    ///   - modelURL: 3DDFA_V2 の `.mlpackage` / `.mlmodelc`。
    ///   - basisDirectory: `tddfa_*.bin` を置いたフォルダ。
    public init(modelURL: URL, basisDirectory: URL) throws {
        let basis = try TDDFABasis(directory: basisDirectory)
        self.template = ProfileMeshTemplate(basis: basis)
        self.fitter = try TDDFAFitter(modelURL: modelURL, basis: basis)
    }

    /// 1 つの枠を当てはめる。ゲートを通らなければ `nil`。
    public func fit(image: CGImage, box: [Float], previous: [SIMD3<Float>]? = nil) -> [SIMD3<Float>]? {
        guard let points = try? fitter.fit(image: image, box: box, previous: previous),
              ProfileFitGate.accepts(points: points, box: box) else { return nil }
        return points
    }

    /// 静止画: 枠ごとに当てはめて描画用メッシュにする。
    public func meshes(
        image: CGImage, boxes: [[Float]], isSkin: ((Int, Int) -> Bool)? = nil
    ) -> [ProfileMeshFrame] {
        boxes.compactMap { box in
            fit(image: image, box: box).flatMap {
                template.frame(points: $0, imageSize: SIMD2(image.width, image.height), isSkin: isSkin)
            }
        }
    }
}
#endif

#if canImport(CoreML) && canImport(CoreGraphics)
/// 3DDFA のモデル・基底・肌セグメンテーションの置き場所を探す。
///
/// **これらはライセンス確認が済むまで Git にもアプリにも入れない。** そのため、見つからなければ
/// 機能は無効（従来経路のまま）。置き場所は、(1) 環境変数 `MASKME_3DDFA_DIR`、
/// (2) アプリの `Resources/ProfileMesh/`。どちらも「`3DDFA_V2.mlpackage`（または `.mlmodelc`）、
/// `tddfa_*.bin`、`selfie_multiclass_256x256.tflite`」を同じフォルダに置く。
public enum ProfileMeshResources {
    public static let directoryEnvironmentKey = "MASKME_3DDFA_DIR"

    /// 資源を置いたフォルダ（無ければ `nil`）。
    public static var directory: URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let path = ProcessInfo.processInfo.environment[directoryEnvironmentKey] {
            candidates.append(URL(fileURLWithPath: path))
        }
        // 個人テスト用: アプリの Documents/ProfileMesh（`devicectl` / `simctl` でコピーする。Git・配布物には入らない）。
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            candidates.append(docs.appendingPathComponent("ProfileMesh"))
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("ProfileMesh") {
            candidates.append(bundled)
        }
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("tddfa_param_mean.bin").path) }
    }

    /// 肌セグメンテーションのモデル（MediaPipe selfie multiclass）。
    public static var skinModelURL: URL? {
        directory?.appendingPathComponent("selfie_multiclass_256x256.tflite")
    }

    /// 3D が使える状態か。**モデルは読み込まない**（初回の `service` は Core ML の読み込みで長く塞ぐので、
    /// メインスレッドからはこちらで判定する）。
    public static var isAvailable: Bool { ProfileMeshFeature.isActive && directory != nil }

    /// 読み込み済みの入口。フラグが立っていない・OS 非対応・資源なしなら `nil`（従来経路）。
    public static var service: ProfileFaceService? {
        // フラグは呼ぶたびに見る（読み込み結果だけを使い回す。フラグ OFF の最初の呼び出しで nil を覚えない）。
        ProfileMeshFeature.isActive ? loaded : nil
    }

    private static let loaded: ProfileFaceService? = {
        guard let dir = directory else { return nil }
        let fm = FileManager.default
        guard let model = ["3DDFA_V2.mlmodelc", "3DDFA_V2.mlpackage"]
            .map({ dir.appendingPathComponent($0) }).first(where: { fm.fileExists(atPath: $0.path) }) else { return nil }
        return try? ProfileFaceService(modelURL: model, basisDirectory: dir)
    }()
}
#endif
