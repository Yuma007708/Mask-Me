import Foundation
import MosaicCore

// 下部ツールバー（動画モード）の階層移動。
//
// 段の遷移そのものは `EditorDockNavigation`（MosaicCore の純関数）が決め、
// ここは**段に紐づく副作用**だけを持つ:
// - 効果を ON にする（段に入る = その効果を使い始める）
// - 粗さスライダーの対象を合わせる（`activeTab`）
// - 矩形ツールの上げ下げ
// - 段を離れるときに編集を確定する（undo の 1 単位を段の出入りで区切る）
//
// **段を変えない操作をここに足さないこと。** シーク・再生・クリップ選択で段が
// 動くと、粗さを調整しながら再生位置を確かめる操作で段が消える（旧 UI の欠陥）。

extension MosaicEditorModel {
    /// 道具を押して 1 段降りる。降りられない組み合わせは無視する
    /// （遷移表は `EditorDockNavigation.enter` が閉じている）。
    public func enterDock(_ destination: EditorDockRoute) {
        let next = EditorDockNavigation.enter(destination, from: dockRoute)
        guard next != dockRoute else { return }
        dockRoute = next
        applyRouteSideEffects(next)
    }

    /// 「モザイク」の画面の「区間を追加」。区間をすべて消したあと、ここから掛け直す。
    public func addMosaicRange(for tab: EffectTab) {
        setEffectOn(tab)
    }

    /// 戻る `‹`。1 段上がる。**効果は保つ**（段を閉じることと効果を切ることは別）。
    ///
    /// **`crop` 段だけは例外。** クロップは「取消」と「確定」で戻し先が違うため、
    /// 汎用の `‹` は「取消」として振る舞う（`CropControlBar` の取消ボタンと同じ
    /// `cancelCropEditing()` を呼んでから段を戻す）。
    public func dockBack() {
        if dockRoute == .crop { cancelCropEditing() }
        moveDock(to: EditorDockNavigation.back(from: dockRoute))
    }

    /// 完了。どの深さからでも一気に `root` へ戻す。
    ///
    /// **`crop` 段だけは例外。** 汎用の「完了」は `crop` では「確定」として振る舞う
    /// （`CropControlBar` の確定ボタンと同じ `commitCropEditing()` を呼んでから
    /// `root` へ戻す）。
    public func dockDone() {
        if dockRoute == .crop { commitCropEditing() }
        moveDock(to: EditorDockNavigation.done(from: dockRoute))
    }

    /// 段そのものの ON/OFF（`root` へ落ちる経路で共通の後始末を通す）。
    private func moveDock(to next: EditorDockRoute) {
        guard next != dockRoute else { return }
        let leftEffectRoute = dockRoute.showsBlockSizeSlider && !next.showsBlockSizeSlider
        dockRoute = next
        if leftEffectRoute {
            // 効果の段を離れた ＝ 調整が済んだ。`confirmAdjustment` は
            // commitEdit + activeTab=nil（＝矩形ツールも下りる）の既存契約。
            confirmAdjustment()
        } else {
            applyRouteSideEffects(next)
        }
    }

    /// 段に入ったときの副作用。
    ///
    /// **効果を ON にするのは段に入った瞬間だけ。** 戻る／完了では触らない
    /// （`root` に戻っても顔モザイクは効いたまま、が設計）。
    private func applyRouteSideEffects(_ route: EditorDockRoute) {
        switch route {
        case .root, .mosaic:
            // モザイクの種類選びは、まだどの効果でもない。粗さの対象を持たせない。
            activeTab = nil
        case .colorGrade, .transform:
            // 色調補正・向きは ON/OFF フラグを持たない（`EditorDockRoute` の doc）。
            // 粗さスライダーとも無関係なので `activeTab` は触らない対象のまま。
            activeTab = nil
        case .crop:
            // **クロップ以外の操作面を全部止める。** `activeTab = nil` で顔ピック・
            // 矩形ツールを下ろし（`activeTab` の didSet が `isRectangleToolActive` も
            // 下ろす）、`beginCropEditing()` で合成を crop = .full へ組み直す
            // （`MosaicEditorModel+Crop.swift` の型 doc 参照）。
            activeTab = nil
            beginCropEditing()
        case .face:
            activeTab = .face
            setEffectOn(.face)
        case .background:
            activeTab = .background
            setEffectOn(.background)
        case .rectangle:
            // **顔モザイクは点けない。** 矩形は矩形として独立に ON/OFF する
            // （`objectMosaicOn`）。ここで `setEffectOn(.face)` を呼んでいた頃は、
            // 矩形を 1 個置くだけのつもりで顔モザイクまで点いていた。
            //
            // 粗さは顔側のスライダーを共用する（矩形も `faceBlockSize` で描く）。
            // `activeTab` は粗さの対象を指すだけで効果の ON/OFF ではないので、
            // 顔が OFF のまま `.face` を指していてよい（didSet が矩形ツールを
            // 下ろさない条件でもある）。
            activeTab = .face
            setObjectEffectOn()
            isRectangleToolActive = true
        }
    }

    /// 矩形モザイクを ON にする（既に ON なら区間の確保だけ）。
    ///
    /// `setEffectOn` と同じ理由で**フラグより先に区間を確保する**
    /// （区間 0 本は「全区間 OFF」なので、フラグだけ立てても何も描かれない）。
    private func setObjectEffectOn() {
        ensureApplyRangesExist()
        guard !objectMosaicOn else { return }
        objectMosaicOn = true
        commitEdit()
    }

    /// 効果を ON にする（既に ON なら何もしない）。
    ///
    /// `tapTab` を使わないのは、あれが**トグル**だから。段に入るたびにトグルすると
    /// 「顔の段へ入り直したら顔モザイクが消えた」になる。
    private func setEffectOn(_ tab: EffectTab) {
        // **フラグより先に区間を確保する。** 区間 0 本は「全区間 OFF」なので、
        // フラグだけ立てても何も描かれない。既に ON でも通すこと: 「効果は ON のまま
        // 加工レイヤーだけ消した」状態から段に入り直したとき、`guard` で早期 return
        // すると区間が復活せず、完了を押しても何も起きない（ユーザー報告）。
        ensureApplyRangesExist()
        switch tab {
        case .face:
            // **顔探しはここが起点。** 動画を開いた時点では走らせていないので
            // （素材を見たいだけの人に待ち時間を負わせない）、掛けると決めた
            // このタイミングで一度だけ走らせる。2 度目以降は即座に返る。
            Task { await seedFacesIfNeeded() }
            guard !faceMosaicOn else { return }
            faceMosaicOn = true
        case .background:
            guard !backgroundMosaicOn else { return }
            backgroundMosaicOn = true
            recomputeBackgroundMask()
        }
        commitEdit()
    }

    /// 効果の ON/OFF を切り替える（段は動かさない）。
    ///
    /// **切る導線を残すために要る。** 段を降りる操作は効果を保つ契約なので、
    /// これが無いと動画モードから顔／背景モザイクを切る手段が消える。
    /// 加工をレイヤーとして直接消せるようになったら（レイヤー段の実装後）、
    /// この導線は「レイヤーを選んで削除」に一本化して外せる。
    public func toggleDockEffect(_ tab: EffectTab) {
        switch tab {
        case .face:
            faceMosaicOn.toggle()
            if faceMosaicOn { ensureApplyRangesExist() }
        case .background:
            backgroundMosaicOn.toggle()
            if backgroundMosaicOn {
                ensureApplyRangesExist()
                recomputeBackgroundMask()
            }
        }
        commitEdit()
    }

    /// 矩形モザイクの ON/OFF を切り替える（段は動かさない）。
    ///
    /// `EffectTab` に `.rectangle` を足していないのは、あの列挙が写真モードの
    /// `EffectTabBar` の項目そのもの（`allCases` を並べている）だから。足すと
    /// 写真の画面に矩形タブが生える。
    public func toggleObjectMosaic() {
        objectMosaicOn.toggle()
        if objectMosaicOn { ensureApplyRangesExist() }
        commitEdit()
    }

    /// この段で効果が ON か（チップの点灯に使う）。
    public func isDockEffectOn(_ tab: EffectTab) -> Bool {
        switch tab {
        case .face: return faceMosaicOn
        case .background: return backgroundMosaicOn
        }
    }
}

// MARK: - 強度（%）バー
//
// 写真ドックの「顔」「背景」が出す 0〜100% の強度。粗さ（ブロック一辺。4〜80）を
// 画面では % で見せる。**0% はモザイクなし**（効果そのものを切る）。
extension MosaicEditorModel {
    /// ブロック一辺の下限・上限（`EditorDockView.blockSizeSlider` と同じ範囲）。
    static let blockSizeRange: ClosedRange<Float> = 4...80

    static func strengthPercent(forBlockSize size: Float) -> Int {
        let span = blockSizeRange.upperBound - blockSizeRange.lowerBound
        let ratio = (size - blockSizeRange.lowerBound) / span
        return Int((min(max(ratio, 0), 1) * 100).rounded())
    }

    static func blockSize(forStrengthPercent percent: Int) -> Float {
        let span = blockSizeRange.upperBound - blockSizeRange.lowerBound
        return blockSizeRange.lowerBound + Float(min(max(percent, 0), 100)) / 100 * span
    }

    /// 顔モザイクの強度（%）。切ってあれば 0。
    public var faceStrengthPercent: Int {
        faceMosaicOn ? Self.strengthPercent(forBlockSize: faceBlockSize) : 0
    }

    /// 背景モザイクの強度（%）。切ってあれば 0。
    public var backgroundStrengthPercent: Int {
        backgroundMosaicOn ? Self.strengthPercent(forBlockSize: backgroundBlockSize) : 0
    }

    /// バーのドラッグ中の反映（履歴へは積まない。離したときに `commitStrength()`）。
    public func setStrengthPercent(_ percent: Int, for tab: EffectTab) {
        switch tab {
        case .face:
            // 動画は「効果が点く前に区間を確保」（区間 0 本は全区間 OFF ＝ 何も描かれない）。
            if percent > 0, mode == .video, !faceMosaicOn { ensureApplyRangesExist() }
            faceMosaicOn = percent > 0
            if percent > 0 { faceBlockSize = Self.blockSize(forStrengthPercent: percent) }
        case .background:
            if percent > 0 {
                if !backgroundMosaicOn {
                    if mode == .video { ensureApplyRangesExist() }
                    backgroundMosaicOn = true
                    // 背景を ON にした時点で（保持中フレームから）マスクを用意する。
                    recomputeBackgroundMask()
                }
                backgroundBlockSize = Self.blockSize(forStrengthPercent: percent)
            } else {
                backgroundMosaicOn = false
            }
        }
    }

    /// バーを離したとき。現在の状態を編集履歴に確定する。
    public func commitStrength() {
        commitEdit()
    }

    /// 顔のサムネイル／写真上の顔をタップしたとき。**切ってあった顔モザイクを入れ直してから**
    /// 選択を切り替える（0% のまま選んでも「隠れない」を作らない）。
    public func tapPerson(_ ids: [UUID]) {
        guard !faceMosaicOn else { togglePerson(ids); return }
        // 切れていた顔モザイクを点ける。このとき**タップした顔は必ず「選択」にする**
        // （トグルすると、開いた直後に自動選択済みの 1 人を外してしまい隠れない）。
        if mode == .video { ensureApplyRangesExist() }
        faceMosaicOn = true
        let idSet = Set(ids)
        for (i, face) in detectedFaces.enumerated() where idSet.contains(face.id) {
            detectedFaces[i].isSelected = true
        }
        renderPreview()
        previewController?.invalidate()
        commitEdit()
    }

    /// 背景モザイクの入／切（「なし」「モザイク」の選択肢）。
    public func setBackgroundMosaic(on: Bool) {
        guard backgroundMosaicOn != on else { return }
        if on, mode == .video { ensureApplyRangesExist() }
        backgroundMosaicOn = on
        recomputeBackgroundMask()
        commitEdit()
    }
}
