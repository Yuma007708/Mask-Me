import MosaicCore
import SwiftUI

/// 写真ドックの道具。下の横スクロールの 1 本（`EffectTabBar`）に、この順で並ぶ。
///
/// 顔・背景は「モザイクの対象」、残りは加工の道具。**選んだ道具のオプションは
/// ツールバー直上の 1 枚のパネルに出る**（`EditorView.photoToolPanel`）。
/// 回転は独立した道具にせず「切り抜き」のパネルへ入れてある（5 つが画面幅に収まり、
/// 右端が見切れないようにするため。機能は減らしていない）。ステッカーも「テキスト」の
/// 入力シート（文字／ステッカーの切り替え付き）から追加する。
enum PhotoTool: String, CaseIterable, Identifiable {
    case face
    case background
    case colorGrade
    case crop
    case text

    var id: String { rawValue }

    var title: String {
        switch self {
        case .face: return "顔"
        case .background: return "背景"
        case .colorGrade: return "フィルター"
        case .crop: return "切り抜き"
        case .text: return "テキスト"
        }
    }

    /// 道具の役割（色分けの表は `AppTheme.ToolAccent`）。**動画側の同じ道具と同じ色。**
    var accent: Color {
        switch self {
        case .face, .background: return AppTheme.ToolAccent.mask
        case .colorGrade, .text: return AppTheme.ToolAccent.decorate
        case .crop: return AppTheme.ToolAccent.shape
        }
    }

    var symbolName: String {
        switch self {
        case .face: return "face.smiling"
        case .background: return "photo"
        case .colorGrade: return "slider.horizontal.3"
        case .crop: return "crop"
        case .text: return "textformat"
        }
    }

    /// 道具に対応するモザイクの対象（顔・背景のみ）。
    var effectTab: MosaicEditorModel.EffectTab? {
        switch self {
        case .face: return .face
        case .background: return .background
        default: return nil
        }
    }
}

/// 写真ドックのチップ 1 個ぶんの見た目。
///
/// **モザイクの対象（`EffectTabBar.tabButton`）と加工の道具（`PhotoToolButton`）で
/// 共有する。** 同じ段に並ぶ以上、大きさ・文字・色の載せ方が少しでも違うと
/// 段が揃って見えない。見た目を変えるならここ 1 か所を変える。
///
/// **色は絵だけに載せ、文字は白のまま**（動画側 `TimelineToolbarView.button` と
/// 同じ流儀。両方を色にすると読みにくくなる）。`isActive` のときは絵の背景を
/// 濃くして「触ってある／ON である」ことを示す。
struct PhotoDockChip: View {
    let symbolName: String
    let title: String
    let accent: Color
    let isActive: Bool
    /// 選択中の道具（パネルを出している道具）。ハイライトの地を敷く。
    var isSelected = false

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbolName)
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(accent)
                .frame(width: 38, height: 32)
                .background(accent.opacity(isActive ? 0.34 : 0.16),
                            in: RoundedRectangle(cornerRadius: AppTheme.chipRadius,
                                                 style: .continuous))
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppTheme.ink)
        }
        .frame(width: 68, height: 62)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.chipRadius + 4, style: .continuous)
                .fill(isSelected ? Color.white.opacity(0.1) : .clear)
        )
    }
}

/// 加工の道具 1 個ぶんのボタン。並べるのは `EffectTabBar`（写真ドックの唯一の段）。
///
/// 押した結果（シートを開く・段を降りる・帯を出す）は呼び出し側が持つ。
/// ここは見た目と識別子だけを受け持つ。
struct PhotoToolButton: View {
    let tool: PhotoTool
    let isActive: Bool
    var isSelected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            PhotoDockChip(symbolName: tool.symbolName, title: tool.title,
                          accent: tool.accent, isActive: isActive,
                          isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("editor.photoTool.\(tool.rawValue)")
    }
}
