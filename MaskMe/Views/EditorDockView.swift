import MosaicCore
import SwiftUI

/// 動画モードの**唯一の**下部ツールバー。1 段のまま、中身が丸ごと入れ替わる。
///
/// 旧 UI は段が 2 つに割れていた:
/// - タイムライン直下の編集ツールバー（分割・速度・音量・並べ替え）
/// - 画面最下部の効果ドック（モザイクの階層。戻る `‹` はこちらにしか無い）
///
/// 道具は上の段、階層は下の段、という分かれ方だったので、**いま何の中にいるのか**
/// が読めず、戻るのに `‹` を何回押すか数えることになっていた。1 段に統合し、
/// 現在地を `model.dockRoute`（`EditorDockRoute`）1 本で表す。
///
/// 段の並びはどの階層でも同じ:
/// ```
/// [‹] │ …中身… │ [完了]
/// ```
/// `‹` と「完了」は最上段（`root`）では出ない。中身だけが階層で変わる。
///
/// **高さは階層で変えない**（`Self.height`）。変えると階層を移るたびに
/// プレビューの高さが動く（旧 UI が 46% → 30% まで潰れた原因そのもの）。
///
/// **段は勝手に閉じない。** シーク・再生・スクロール・クリップの選択では
/// `dockRoute` を触らない（`EditorDockRoute` の doc に契約がある）。粗さを
/// 調整しながら再生位置を確かめる、という当たり前の操作を成立させるため。
struct EditorDockView: View {
    @ObservedObject var model: MosaicEditorModel
    /// `root` に並べる編集の道具。タイムライン側の文脈（選択・プレイヘッド・ズーム）に
    /// 依存するので、組み立ては `VideoTimelineView+Toolbar` が持ち、ここは並べるだけ。
    let rootItems: [TimelineToolItem]
    /// いま選んでいる道具（顔 / 背景 / フィルター / 切り抜き / テキスト）。
    /// 写真モードと同じ並び・同じ型（`PhotoTool`）。選択は `VideoTimelineView` が持つ。
    @Binding var tool: PhotoTool
    /// フィルターの対象クリップ（選択中、無ければプレイヘッド直下）。
    let targetClipID: UUID?
    /// テキストを足せるか／足す操作（シートは `VideoTimelineView` が持つ）。
    let canAddText: Bool
    let onAddText: () -> Void
    /// 道具の段で先頭へ寄せる項目（クリップ・レイヤー選択時の操作群の先頭）。
    var focusItemID: String?
    /// 「クリップ」ツールを選んでいるか／そのオプション（分割・複製…）／選択を外す操作。
    /// 動画編集だけが使う（写真モードは既定のまま＝使わない）。
    var isClipToolActive = false
    var clipPanelItems: [TimelineToolItem] = []
    /// 道具を選んでいるか（false = ツールバーだけ）。「モザイク」中は `mosaicBarItems` に入れ替わる。
    var toolOpen = false
    var mosaicBarItems: [TimelineToolItem] = []
    var onDeselect: (() -> Void)?
    /// 色調補正の詳細（4 スライダー）シートの提示条件（この View に閉じたローカル状態。
    /// 既知: シート表示中もサムネイル生成が止まらないが、安全性には無関係）。
    @State var showColorGradeDetail = false

    /// 道具の段の高さ。**階層で変えないこと。**
    static let height: CGFloat = 52
    /// 道具のオプションを出すパネルの高さ。道具を切り替えても変えない
    /// （変えるとプレビューが伸び縮みする）。
    static let panelHeight: CGFloat = 92

    var body: some View {
        Group {
            if model.dockRoute == .root && isClipToolActive {
                // 選択中はツールバー自体が操作（分割・複製…）に入れ替わる（CapCut / iMovie 型）。
                // ‹ で戻る。パネルは出さない（プレビュー・タイムラインを広く取る）。
                clipBar
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.height)
            } else if model.dockRoute == .root {
                // 最上段: 何も選んでいなければツールバー 1 本だけ。道具を選ぶとその真上にパネル 1 枚。
                VStack(spacing: 0) {
                    if toolOpen {
                        toolPanel
                            .frame(maxWidth: .infinity)
                            .frame(height: Self.panelHeight)
                    }
                    TimelineToolbarView(items: isMosaicLevel ? mosaicBarItems : rootItems,
                                        focusItemID: focusItemID)
                        .frame(height: Self.height)
                }
            } else {
                // 降りた先（矩形・切り抜き・変形）は従来の 1 段。**全体の高さは最上段と同じ**
                // にして、階層を出入りしてもプレビューが動かないようにする。
                VStack(spacing: 0) {
                    // 「範囲を指定」のガイド（矩形はプレビューのドラッグで作る）。
                    if model.dockRoute == .rectangle {
                        Text("プレビューをドラッグして範囲を作る")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: Self.panelHeight)
                            .accessibilityIdentifier("editor.rectangleGuide")
                    } else {
                        Spacer(minLength: 0)
                    }
                HStack(spacing: 6) {
                    if model.dockRoute.showsBackButton {
                        backButton
                        divider
                    }
                    content
                    if model.dockRoute.showsDoneButton {
                        divider
                        doneButton
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: Self.height)
                .frame(maxWidth: .infinity)
                }
                .frame(height: Self.panelHeight + Self.height)
            }
        }
        .animation(.easeOut(duration: 0.18), value: model.dockRoute)
        .sheet(isPresented: $showColorGradeDetail) { colorGradeDetailSheet }
        .onAppear { syncActiveTab() }
        .onChange(of: tool) { _ in syncActiveTab() }
        .onChange(of: model.dockRoute) { _ in syncActiveTab() }
        // 顔探しと解析の開始。動画を開いただけでは走らせない。素材の読み込みが済むまで待つ。
        .task(id: needsFaces) {
            guard needsFaces else { return }
            for _ in 0..<40 {
                await model.seedFacesIfNeeded()
                if model.didSeedFaces { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    /// 顔探しが要るか（写真・顔モザイクが点いている・「顔」を開いている）。
    private var needsFaces: Bool { model.mode == .photo || model.faceMosaicOn || (isMosaicLevel && tool == .face) }

    /// 「モザイク」の階層（顔 / 背景）にいるか。
    private var isMosaicLevel: Bool { toolOpen && (tool == .face || tool == .background) }

    /// 選んだ道具に、モザイクの対象（強度バー・写真上の顔ピック）を合わせる。
    /// 最上段のときだけ。降りた先の段は自分で `activeTab` を決める。
    private func syncActiveTab() {
        guard model.dockRoute == .root else { return }
        let next = tool.effectTab
        if model.activeTab != next { model.activeTab = next }
    }

    // **この HStack に `accessibilityIdentifier` を付けないこと。**
    // SwiftUI はコンテナに付けた識別子を子孫へ伝播させ、子が自分で持っている
    // 識別子を上書きする。実際に `editor.dock.back` / `editor.dock.done` /
    // `editor.rectangleTool` が全部 `editor.dock` に化け、UI テスト 6 件が
    // 「ボタンが無い」で落ちた（要素一覧に identifier: 'editor.dock' が 3 つ並ぶ）。
    // 段そのものを指したくなったら、子を畳まない `accessibilityElement(children: .contain)`
    // と併せて付けること（`VideoTimelineView.trackStack` が同じ理由でそうしている）。

    // MARK: - 階層ごとの中身

    @ViewBuilder
    private var content: some View {
        switch model.dockRoute {
        case .root:
            EmptyView()   // 最上段は `body` が `toolPanel` ＋ 道具の段を直接組む
        case .mosaic:
            mosaicMenu
        case .face:
            // 粗さバーは顔サムネ列の**真下**（横並びだと幅が足りず操作しづらい）。
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    effectToggle(.face)
                    // 矩形の入口はここに出さない（`.rectangle` の段が持つ）。
                    FaceSelectorView(model: model, compact: true, showsRectangleTool: false)
                }
                blockSizeSlider
            }
        case .background:
            effectToggle(.background)
            blockSizeSlider
        case .rectangle:
            // 矩形そのものの ON/OFF。顔・背景と同じ位置（段の先頭）に置く。
            objectMosaicToggle
            rectangleToolToggle
            // 置いた矩形のチップ（✕ で削除）。**これが無いと置いた矩形を取り消せない。**
            // 顔チップはこの段の関心ではないので落とす。
            VStack(spacing: 6) {
                FaceSelectorView(model: model, compact: true,
                                 showsRectangleTool: false, showsFaces: false)
                blockSizeSlider
            }
        case .colorGrade:
            colorGradeChips
        case .transform:
            transformButtons
        case .crop:
            CropControlBar(model: model)
        }
    }

    /// 色調補正（P4）。**上段はプリセットのチップ列だけ**（52pt の固定段に収まる範囲）。
    /// 4 本のスライダーは `showColorGradeDetail` シート側（`TimelineColorGradeSheet`）に
    /// ある（`EditorDockView.height` を階層で変えない契約のため。段そのものの doc 参照）。
    /// 対象は選択中のクリップ（`model.timelineSelection.clipID`）。選択が無ければ
    /// 全チップを非活性にする（押しても何も起きないボタンは出さない）。
    var colorGradeChips: some View {
        let clipID = targetClipID
        let currentGrade = clipID.flatMap { id in
            model.timeline.clips.first(where: { $0.id == id })?.colorGrade
        } ?? .identity
        let matching = ColorGradePreset.matching(currentGrade)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(ColorGradePreset.allCases, id: \.self) { preset in
                    dockButton(title: preset.displayName, systemImage: preset.symbolName,
                              isActive: matching == preset) {
                        guard let clipID else { return }
                        model.setColorGrade(clipID: clipID, preset.grade)
                    }
                }
                Divider().frame(height: 26)
                dockButton(title: "詳細", systemImage: "slider.horizontal.3", isActive: false) {
                    showColorGradeDetail = true
                }
                Spacer(minLength: 0)
            }
        }
        .disabled(clipID == nil)
    }

    /// 詳細シート（明るさ・コントラスト・彩度・暖かみの 4 スライダー）。
    @ViewBuilder
    private var colorGradeDetailSheet: some View {
        if let clipID = targetClipID,
           let clip = model.timeline.clips.first(where: { $0.id == clipID }) {
            TimelineColorGradeSheet(
                initialGrade: clip.colorGrade,
                onApply: { grade in model.setColorGrade(clipID: clipID, grade) },
                onApplyToAll: { grade in model.applyColorGradeToAllClips(grade) })
        }
    }

    /// クリップの向き（回転・反転）。以前の「回転」「反転」2 ボタンをここへ畳んである
    /// （`EditorDockRoute.transform` の doc・`VideoTimelineView+Toolbar` の doc 参照）。
    /// 押すたびに即実行（スライダーではないので確定の概念が無い）。
    private var transformButtons: some View {
        let clipID = model.timelineSelection.clipID
        return HStack(spacing: 6) {
            dockButton(title: "回転", systemImage: "rotate.right", isActive: false) {
                guard let clipID else { return }
                model.rotateClipRight(id: clipID)
            }
            dockButton(title: "反転",
                      systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                      isActive: false) {
                guard let clipID else { return }
                model.flipClipHorizontally(id: clipID)
            }
            Spacer(minLength: 0)
        }
        .disabled(clipID == nil)
    }

    /// モザイクの種類選び。ON になっている効果は点灯させて、
    /// 段を降りなくても「いま何が効いているか」が読めるようにする。
    private var mosaicMenu: some View {
        HStack(spacing: 6) {
            dockButton(title: "顔", systemImage: EffectTabSymbol.name(for: .face),
                       isActive: model.isDockEffectOn(.face)) {
                model.enterDock(.face)
            }
            dockButton(title: "背景", systemImage: EffectTabSymbol.name(for: .background),
                       isActive: model.isDockEffectOn(.background)) {
                model.enterDock(.background)
            }
            // 点灯は「矩形が置いてあり、かつ効いている」とき
            // （置いてあっても切ってあれば効いていない）。
            dockButton(title: "矩形", systemImage: "rectangle.dashed",
                       isActive: model.objectMosaicOn && !model.draftObjectMasks.isEmpty) {
                model.enterDock(.rectangle)
            }
            Spacer(minLength: 0)
        }
    }

    /// 効果の ON/OFF。**段を降りる操作では効果が切れない**契約なので、
    /// 切る導線はここにしか無い（`toggleDockEffect` の doc 参照）。
    private func effectToggle(_ tab: MosaicEditorModel.EffectTab) -> some View {
        let isOn = model.isDockEffectOn(tab)
        return dockButton(title: tab.title, systemImage: EffectTabSymbol.name(for: tab),
                          isActive: isOn,
                          accessibilityLabel: "\(tab.title)モザイクを\(isOn ? "オフ" : "オン")") {
            model.toggleDockEffect(tab)
        }
    }

    /// 矩形モザイクそのものの ON/OFF。**顔とは独立**（`objectMosaicOn`）。
    /// 顔を切ると矩形まで消えていたのを分けたので、切る導線もここに要る。
    private var objectMosaicToggle: some View {
        let isOn = model.objectMosaicOn
        return dockButton(title: "矩形", systemImage: "rectangle.dashed",
                          isActive: isOn,
                          accessibilityLabel: "矩形モザイクを\(isOn ? "オフ" : "オン")") {
            model.toggleObjectMosaic()
        }
        .accessibilityIdentifier("editor.objectMosaicToggle")
    }

    /// 矩形を置くモードの ON/OFF。ON の間だけプレビューのドラッグが矩形作成になる
    /// （`RectangleDrawingOverlay`）。常時 ON にしていた頃は、少しなぞっただけで
    /// 矩形ができて「間違えて指定して使いづらい」状態だった。
    private var rectangleToolToggle: some View {
        dockButton(title: "追加", systemImage: "plus.rectangle",
                   isActive: model.isRectangleToolActive,
                   accessibilityLabel: model.isRectangleToolActive ? "矩形の追加をやめる" : "矩形を追加") {
            model.isRectangleToolActive.toggle()
        }
        .accessibilityIdentifier("editor.rectangleTool")
    }

    /// 強度バー。**説明文（「粗さ」）は付けず、%で見せる**（写真ドックの `StrengthBar` と
    /// 同じ数字の読み方。内部の値は従来どおりブロック一辺 4〜80）。
    private var blockSizeSlider: some View {
        HStack(spacing: 6) {
            Slider(value: Binding(get: { model.activeBlockSize },
                                  set: { model.activeBlockSize = $0 }),
                   in: MosaicEditorModel.blockSizeRange)
                .tint(.accentColor)
                .frame(minWidth: 70)
            Text("\(MosaicEditorModel.strengthPercent(forBlockSize: model.activeBlockSize))%")
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 40, alignment: .trailing)
        }
    }

    // MARK: - 共通の部品

    var divider: some View {
        Divider().frame(height: 26)
    }

    private var backButton: some View {
        Button {
            // 矩形の段は顔パネルから入るので、戻りは 1 回で最上段（旧「モザイク」メニューへ戻さない）。
            if model.dockRoute == .rectangle { model.dockDone() } else { model.dockBack() }
        } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 32, height: 40)
                .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("戻る")
        .accessibilityIdentifier("editor.dock.back")
    }

    /// 完了はどの深さからでも 1 回で最上段へ戻す（`‹` の連打を要求しない）。
    private var doneButton: some View {
        Button { model.dockDone() } label: {
            Text("完了")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(Color.accentColor.opacity(0.16),
                            in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("editor.dock.done")
    }

    func dockButton(title: String, systemImage: String, isActive: Bool,
                    accessibilityLabel: String? = nil,
                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .regular))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
            }
            .frame(width: 56, height: 42)
            // **`secondaryLabel` を使わないこと。** 旧ドックは明るい `systemBackground` の
            // 上にあったのでそれで読めたが、統合先はタイムラインの暗い帯の中なので、
            // ライトモードで濃いグレー文字が中間グレーの地に沈む。
            // 非活性は白の不透明度で落とす（`TimelineToolbarView` と同じ考え方）。
            .foregroundStyle(isActive ? Color.white : Color.white.opacity(0.55))
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isActive ? Color.accentColor.opacity(0.22) : .clear)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel ?? title)
    }
}

// MARK: - 道具のパネル（最上段）
//
// 選んだ道具のオプションは、道具の段の**真上のパネル 1 枚**にだけ出す（写真モードと同じ）。
// 説明文は置かない。モザイクの強度は %（0% = かけない）。

extension EditorDockView {
    @ViewBuilder
    var toolPanel: some View {
        toolPanelForTool
    }

    /// クリップ・レイヤー選択中の操作バー。先頭の ‹ で選択を解除して通常のツールバーへ戻る。
    /// 「削除」は右端に固定（横スクロールの外。操作が多くても常に見える）。
    private var clipBar: some View {
        let removal = clipPanelItems.first { $0.title == "削除" }
        return HStack(spacing: 0) {
            Button { onDeselect?() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(AppTheme.ink)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .padding(.leading, 8)
            .accessibilityIdentifier("editor.clipDeselect")
            .accessibilityLabel("選択解除")
            TimelineToolbarView(items: clipPanelItems.filter { $0.title != "削除" }, focusItemID: nil)
            if let removal {
                Button(action: removal.action) {
                    Image(systemName: "trash")
                        .font(.system(size: 18))
                        .foregroundStyle(removal.role.color)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(!removal.isEnabled)
                .opacity(removal.isEnabled ? 1 : 0.3)
                .padding(.trailing, 8)
                .accessibilityLabel("削除")
            }
        }
    }

    @ViewBuilder
    private var toolPanelForTool: some View {
        switch tool {
        case .face, .background: mosaicPanel
        case .colorGrade: filterPanel
        case .crop: cropPanel
        case .text: textPanel
        }
    }

    /// モザイク（対象の切替はツールバー側）: 顔なら顔サムネ＋その下に粗さバー、背景なら粗さバーのみ。
    /// 背景に「なし／モザイク」の切替は置かない（粗さバーが 0% ならモザイクなし）。
    private var mosaicPanel: some View {
        VStack(spacing: 4) {
            if tool == .background {
                Spacer(minLength: 0)
            } else {
                FaceSelectorView(model: model, compact: true, showsRectangleTool: false)
                    .padding(.horizontal, 10)
                    .frame(maxHeight: 48)
            }
            StrengthBar(
                percent: tool == .background ? model.backgroundStrengthPercent : model.faceStrengthPercent,
                onChange: { model.setStrengthPercent($0, for: tool == .background ? .background : .face) },
                onCommit: { model.commitStrength() })
        }
        .overlay(alignment: .topTrailing) { AddMosaicRangeButton(model: model, tool: tool) }
    }

    /// フィルター: プリセットのチップ列（＋詳細）。対象は選択中のクリップ、無ければプレイヘッド直下。
    private var filterPanel: some View {
        colorGradeChips.padding(.horizontal, 10)
    }

    /// 切り抜き: 押すと切り抜きの段（確定・取消つき）へ降りる。
    private var cropPanel: some View {
        panelButton(title: "切り抜く", systemImage: "crop",
                    isEnabled: !model.timeline.clips.isEmpty, id: "editor.videoCrop.begin") {
            model.enterDock(.crop)
        }
    }

    /// テキスト: 押すとプレイヘッドの位置にテキストを足す。
    private var textPanel: some View {
        panelButton(title: "テキストを追加", systemImage: "textformat",
                    isEnabled: canAddText, id: "editor.videoText.add", action: onAddText)
    }

    private func panelButton(
        title: String, systemImage: String, isEnabled: Bool, id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 22)
                .frame(height: 40)
                .background(Capsule().fill(AppTheme.accent))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityIdentifier(id)
    }
}
