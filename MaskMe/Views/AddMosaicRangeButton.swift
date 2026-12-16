import MosaicCore
import SwiftUI

/// 「モザイク」の画面に出す区間の追加ボタン。
///
/// タイムラインには掛かっている区間の帯だけを出すので、区間が 1 本も無いときの入口はここ。
struct AddMosaicRangeButton: View {
    @ObservedObject var model: MosaicEditorModel
    let tool: PhotoTool

    var body: some View {
        if model.mode == .video, !model.timeline.clips.isEmpty, model.effectiveApplyRanges.isEmpty {
            Button {
                model.addMosaicRange(for: tool == .background ? .background : .face)
            } label: {
                Label("区間を追加", systemImage: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(Capsule().fill(AppTheme.accent))
            }
            .buttonStyle(.plain)
            .padding(.trailing, 10)
            .accessibilityIdentifier("editor.addMosaicRange")
        }
    }
}
