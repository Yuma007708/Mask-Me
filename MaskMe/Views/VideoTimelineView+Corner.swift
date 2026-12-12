import SwiftUI

// タイムライン右端の「＋」（素材の追加。CapCut 型）と、左上の小さな ＋/−（ズーム）。
// ズームは右上に置くと目盛り帯を払う操作（払ってシーク）と重なるので、空いている左上へ置く。
// 下部ツールバーの幅を取らないよう、ここへ移した。ピンチズームの代替（アクセシビリティ）も兼ねる。

extension VideoTimelineView {
    /// 左上の ＋/−（ズーム）。ピンチが使えないときの代替。
    var zoomCornerButtons: some View {
        HStack(spacing: 4) {
            cornerButton("minus", label: "縮小", enabled: geometry.zoomedOut() != geometry) {
                geometry = geometry.zoomedOut()
            }
            cornerButton("plus", label: "拡大", enabled: geometry.zoomedIn() != geometry) {
                geometry = geometry.zoomedIn()
            }
        }
        .padding(.leading, 8)
        .padding(.top, 2)
    }

    /// 右端の「＋」（素材の追加）。クリップ帯の高さに合わせる。
    var addMediaCornerButton: some View {
        Button { showMediaPicker = true } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(Circle().fill(AppTheme.accent))
                .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
        }
        .buttonStyle(.plain)
        .disabled(model.timeline.clips.isEmpty)
        .opacity(model.timeline.clips.isEmpty ? 0.3 : 1)
        .padding(.trailing, 8)
        .padding(.top, TimelineMetrics.rulerHeight + 11)
        .accessibilityLabel("追加")
        .accessibilityIdentifier("timeline.addMedia")
    }

    private func cornerButton(_ symbol: String, label: String, enabled: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.black.opacity(0.45)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.3)
        .accessibilityLabel(label)
    }
}
