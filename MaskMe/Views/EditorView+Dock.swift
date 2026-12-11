import MosaicCore
import SwiftUI

/// `EditorView` の下段（ドック）。**`EditorView.swift` の行数制限（500 行）を
/// 超えたので切り出した**——クロップ段と写真モードの道具列が同じ `dock` に
/// 積み上がったため。中身は移設しただけで 1 行も変えていない。
///
/// ここから見えるように、`EditorView` 側の `showPhotoColorGradeSheet` /
/// `showPhotoTextInputSheet` は `private` を外してある
/// （`model` / `zoomSession` と同じ理由。`EditorView.swift` の doc 参照）。
extension EditorView {
    // MARK: - Dock（下段：顔サムネ / 調整バー / タブバー）

    /// 下段。**動画モードはここに何も置かない。**
    ///
    /// 動画モードのツールバーは `VideoControlsView` の中（タイムライン直下の
    /// `EditorDockView`）に 1 本だけあり、それが画面の最下段になる。ここに別の段を
    /// 置くと、道具と階層がまた 2 つの段に割れる（旧 UI の欠陥そのもの）。
    ///
    /// 写真モードは従来のまま（顔サムネ列・調整バー・タブバーを積む）。写真モードの
    /// UI 契約が `adjustmentBar` の構成に依存しているため、そちらは 1 行も変えない。
    @ViewBuilder
    var dock: some View {
        if model.mode == .photo {
            // クロップ段（`EditorDockRoute.crop`）に居る間は、通常の写真ドックの
            // 代わりに `CropControlBar` を出す。動画側（`EditorDockView`）が
            // `dockRoute` で中身を丸ごと入れ替えるのと同じ形——段の高さ・中身の
            // 入れ替え方を、モードをまたいで 1 つの流儀に揃える。
            if model.dockRoute == .crop {
                CropControlBar(model: model)
                    .frame(height: 52)
                    .frame(maxWidth: .infinity)
                    .background(AppTheme.surfaceDim)
            } else {
                photoDock
            }
        }
    }

    /// 写真の下段: **道具のパネル（1 枚）＋道具の段（1 本）**。
    /// 選んだ道具のオプションはパネルにだけ出る。パネルの高さは道具で変えない
    /// （変えると道具を切り替えるたびにプレビューが伸び縮みする）。
    var photoDock: some View {
        VStack(spacing: 0) {
            photoToolPanel
                .frame(maxWidth: .infinity)
                .frame(height: Self.photoPanelHeight)
            EffectTabBar(model: model, selection: $photoTool)
        }
        .frame(maxWidth: .infinity)
        .background(AppTheme.surfaceDim)
        .clipped()
    }

    static var photoPanelHeight: CGFloat { 104 }

    @ViewBuilder
    private var photoToolPanel: some View {
        switch photoTool {
        case .face:
            VStack(spacing: 10) {
                // サムネイルだけ（ラベル無し）。タップで既定の強度のモザイクが即かかる。
                FaceSelectorView(model: model, compact: true)
                    .padding(.horizontal, 14)
                StrengthBar(percent: model.faceStrengthPercent,
                            onChange: { model.setStrengthPercent($0, for: .face) },
                            onCommit: { model.commitStrength() })
            }
        case .background:
            VStack(spacing: 10) {
                backgroundChoices
                StrengthBar(percent: model.backgroundStrengthPercent,
                            onChange: { model.setStrengthPercent($0, for: .background) },
                            onCommit: { model.commitStrength() })
                    .disabled(!model.backgroundMosaicOn)
                    .opacity(model.backgroundMosaicOn ? 1 : 0.35)
            }
        case .colorGrade:
            colorGradeChips
        case .crop:
            HStack(spacing: 20) {
                PhotoRotateBar(model: model)
                    .fixedSize()
                    .background(Color.clear)
                Button { model.enterDock(.crop) } label: {
                    Label("切り抜く", systemImage: "crop")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .background(Capsule().fill(AppTheme.surface))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("editor.photoCrop.begin")
            }
        case .text:
            Button { showPhotoTextInputSheet = true } label: {
                Label("テキスト・ステッカーを追加", systemImage: "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 18)
                    .frame(height: 44)
                    .background(Capsule().fill(AppTheme.surface))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("editor.photoText.add")
        }
    }

    /// 背景の選択肢: 「なし」か「モザイク」。説明文は出さない。
    private var backgroundChoices: some View {
        HStack(spacing: 10) {
            choiceChip("なし", isOn: !model.backgroundMosaicOn, id: "off") {
                model.setBackgroundMosaic(on: false)
            }
            choiceChip("モザイク", isOn: model.backgroundMosaicOn, id: "mosaic") {
                model.setBackgroundMosaic(on: true)
            }
        }
    }

    private func choiceChip(_ title: String, isOn: Bool, id: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isOn ? AppTheme.onAccent : AppTheme.ink)
                .padding(.horizontal, 18)
                .frame(height: 36)
                .background(Capsule().fill(isOn ? AppTheme.accent : AppTheme.surface))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("editor.photoBackground.\(id)")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// フィルターのプリセット。「詳細」は 4 スライダーのシート（動画側と共通）。
    private var colorGradeChips: some View {
        let matching = ColorGradePreset.matching(model.photoEdit.colorGrade)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ColorGradePreset.allCases, id: \.self) { preset in
                    choiceChip(preset.displayName, isOn: matching == preset, id: preset.rawValue) {
                        model.setPhotoColorGrade(preset.grade)
                    }
                }
                Button { showPhotoColorGradeSheet = true } label: {
                    Label("詳細", systemImage: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AppTheme.ink)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .background(Capsule().strokeBorder(AppTheme.line))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("editor.photoColorGrade.detail")
            }
            .padding(.horizontal, 14)
        }
    }
}

/// 0〜100% の強度バー（0% はモザイクなし）。顔・背景で共有する。
/// 説明文は付けない（数字だけ）。ドラッグ中は `onChange`、離したときに `onCommit`。
struct StrengthBar: View {
    let percent: Int
    let onChange: (Int) -> Void
    let onCommit: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Slider(
                value: Binding(get: { Double(percent) }, set: { onChange(Int($0.rounded())) }),
                in: 0...100,
                onEditingChanged: { editing in if !editing { onCommit() } }
            )
            .tint(AppTheme.accent)
            .accessibilityIdentifier("editor.strengthBar")
            Text("\(percent)%")
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(AppTheme.ink)
                .frame(width: 46, alignment: .trailing)
                .accessibilityIdentifier("editor.strengthPercent")
        }
        .padding(.horizontal, 16)
    }
}

// MARK: - 写真の共有シート

/// 共有する 1 枚（`sheet(item:)` 用）。
struct ShareableImage: Identifiable {
    let id = UUID()
    let image: UIImage
}

/// システムの共有シート。`ShareLink` はボタンを押した結果として開く用途に向かないため、
/// 「書き出す → 共有」の選択後に出すここでは UIKit のものを使う。
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
