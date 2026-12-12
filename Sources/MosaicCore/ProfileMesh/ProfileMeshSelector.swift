import Foundation

/// 横顔用の 3D メッシュ経路を使うかどうかの判断。既定は**オフ**（機能フラグ）。
///
/// BFM 由来の基底の商用ライセンスが確認できるまで、フラグはオフのまま出荷する。
public enum ProfileMeshFeature {
    public static let defaultsKey = "profileMesh3D.enabled"

    /// 利用者・開発者が立てるフラグ（`UserDefaults`。起動引数 `-profileMesh3D.enabled YES` でも立つ）。
    public static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    /// この OS で 3D 経路を使えるか。Core ML 版 3DDFA は iOS 17.0 以上のため、それ未満は従来経路のまま。
    public static var isSupportedOS: Bool {
        if #available(iOS 17.0, macOS 14.0, *) { return true }
        return false
    }

    /// フラグと OS の両方が揃ったときだけ使う。
    public static var isActive: Bool { isEnabled && isSupportedOS }
}

public enum ProfileMeshSelector {
    /// これを超えたら 3D 経路へ切り替える顔の向き（度）。MediaPipe の 478 点は斜め約 60° まで有効だが、
    /// 余裕を見て早めに切り替える。
    public static let yawThresholdDegrees: Float = 50

    /// 3D の当て直しで MediaPipe の覆いも併せて掛ける向き（度）。これを超えた顔は、478 点が取れていても
    /// 鼻先・唇・あごの輪郭が欠けることがあるので、3D メッシュを**重ねる**（覆い過ぎは許容）。
    /// 実測では正面の顔が 9〜17°、横を向いた区間が 20〜44°。低くすると正面に 3D が一瞬だけ出てガタつく。
    public static let unionThresholdDegrees: Float = 19

    /// 3D の当て直し対象から外してよい顔（＝478 点の覆いだけで足りる、正面寄りの顔）。
    public static func facesToExclude(from faces: [FaceLandmarkSet]) -> [FaceLandmarkSet] {
        faces.filter { !shouldUseProfileMesh(landmarks: $0, thresholdDegrees: unionThresholdDegrees) }
    }

    /// 上に加えて、顔の選択から外した顔（`selected` に無いもの）も当て直さない。
    public static func facesToExclude(
        from faces: [FaceLandmarkSet], selected: [FaceLandmarkSet]
    ) -> [FaceLandmarkSet] {
        let turnedAway = facesToExclude(from: faces).map(\.boundingBox)
        return faces.filter { face in
            turnedAway.contains(face.boundingBox)
                || !selected.contains { $0.boundingBox == face.boundingBox }
        }
    }

    /// 候補の枠に必要な顔の肌の割合。実測では顔が 0.42 以上、胸を顔と誤検出した枠が 0.01 以下。
    public static let minimumFaceSkinFraction: Float = 0.1

    /// 2D の補助検出（`augmentWithBBoxDetector`）を捨てる基準。2D の取りこぼしは露出になるので、
    /// 3D の候補より低くし、顔の肌がほぼ無い枠だけを落とす。
    public static let supplementFaceSkinFraction: Float = 0.03

    /// 候補の枠が顔らしいか。3D の当てはめは何を渡しても顔の形を返すので、肌判定で胸・腹を落とす。
    /// 肌判定が使えない（`mask == nil`）ときは覆う側に倒して `true`。
    public static func isFaceCandidate(
        mask: ProfileSkinMask?, pixelBox: [Float], minimumFraction: Float = minimumFaceSkinFraction
    ) -> Bool {
        guard let mask, pixelBox.count == 4 else { return true }
        let steps = 20
        var hit = 0
        for gx in 0..<steps {
            for gy in 0..<steps {
                let x = pixelBox[0] + (pixelBox[2] - pixelBox[0]) * (Float(gx) + 0.5) / Float(steps)
                let y = pixelBox[1] + (pixelBox[3] - pixelBox[1]) * (Float(gy) + 0.5) / Float(steps)
                if mask.contains(Int(x), Int(y)) { hit += 1 }
            }
        }
        return Float(hit) / Float(steps * steps) >= minimumFraction
    }

    /// 478 点が無い（外れた）か、向きが大きいときに 3D 経路を使う。
    public static func shouldUseProfileMesh(
        landmarks: FaceLandmarkSet?, thresholdDegrees: Float = yawThresholdDegrees
    ) -> Bool {
        guard let landmarks, landmarks.isFullMesh else { return true }
        guard let yaw = yawDegrees(landmarks) else { return true }
        return yaw > thresholdDegrees
    }

    /// 478 点から顔の向き（ヨー角の大きさ、度）を概算する。鼻先から左右の顔の縁までの距離の偏りから、
    /// `asin(偏り)` とする近似（鼻が突き出る分やや大きめに出る）。向きの符号は返さない。
    public static func yawDegrees(_ landmarks: FaceLandmarkSet) -> Float? {
        guard landmarks.isFullMesh else { return nil }
        let nose = landmarks.points[1], left = landmarks.points[234], right = landmarks.points[454]
        let dl = hypot(nose.x - left.x, nose.y - left.y)
        let dr = hypot(nose.x - right.x, nose.y - right.y)
        guard dl + dr > 1e-6 else { return nil }
        let bias = min(max(abs(dl - dr) / (dl + dr), 0), 1)
        return asin(bias) * 180 / .pi
    }

    /// 3DDFA で当てはめた 68 点（x, y は画像 px、z は奥行き）から顔の向き（ヨー角の大きさ、度）を出す。
    /// 輪郭の両端（0 番と 16 番）の奥行き差と横幅の比から `atan2` で求める。正面で 0°、真横で 90° に近づく。
    /// 478 点由来の概算（`yawDegrees(_:)`）の**基準（正解側）**として、閾値の検証に使う。
    public static func yawDegrees(fitted points: [SIMD3<Float>]) -> Float? {
        guard points.count >= 17 else { return nil }
        let dx = abs(points[16].x - points[0].x), dz = abs(points[16].z - points[0].z)
        guard dx + dz > 1e-6 else { return nil }
        return atan2(dz, dx) * 180 / .pi
    }
}
