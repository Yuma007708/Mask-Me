import SwiftUI

/// 写真モードの道具の段（画面の最下段）。**1 段・横スクロール。**
///
/// 並びは 顔 → 背景 → フィルター → 切り抜き → テキスト。選んだ道具は地を敷いて
/// ハイライトし、その道具のオプションは**この段の直上の 1 枚のパネル**
/// （`EditorView.photoToolPanel`）に出る。開いた直後は「顔」が選択済み。
/// 5 つは iPhone の幅に収まる（右端の道具が見切れない）。
///
/// 型名を `EffectTabBar` のままにしてあるのは、写真ドックの組み立て
/// （`EditorView.photoDock`）から見た役割が変わっていないため。
struct EffectTabBar: View {
    @ObservedObject var model: MosaicEditorModel
    @Binding var selection: PhotoTool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(PhotoTool.allCases) { tool in
                    Button { selection = tool } label: {
                        PhotoDockChip(symbolName: tool.symbolName, title: tool.title,
                                      accent: tool.accent, isActive: isOn(tool),
                                      isSelected: selection == tool)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("editor.photoTool.\(tool.rawValue)")
                    .accessibilityAddTraits(selection == tool ? .isSelected : [])
                }
            }
            .padding(.horizontal, 12)
        }
        // 段そのものに識別子を付ける（UI テストが段を掴んで払うため）。
        .accessibilityIdentifier("editor.photoDock")
        .padding(.top, 6)
        .padding(.bottom, 14)
    }

    /// チップの点灯 = 効いている／無編集ではない。
    private func isOn(_ tool: PhotoTool) -> Bool {
        switch tool {
        case .face: return model.faceStrengthPercent > 0
        case .background: return model.backgroundMosaicOn
        case .colorGrade: return !model.photoEdit.colorGrade.isIdentity
        case .crop: return !model.timeline.crop.isFull || !model.photoEdit.orientation.isIdentity
        case .text: return !model.photoEdit.texts.isEmpty
        }
    }
}

/// 効果タブのアイコン名（写真モードの `EffectTabBar` と動画モードの
/// `EditorDockView` で同じ絵を使うための共有）。
enum EffectTabSymbol {
    static func name(for tab: MosaicEditorModel.EffectTab) -> String {
        switch tab {
        case .face: return "face.smiling"
        case .background: return "photo"
        }
    }
}
