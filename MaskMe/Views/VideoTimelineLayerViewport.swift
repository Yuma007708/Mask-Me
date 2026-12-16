import MosaicCore
import SwiftUI

/// タイムラインの「レイヤー段」の器（`VideoTimelineView` の一部）。
///
/// 本体から切り出してあるのは行数の都合だが、境界は意味とも合っている:
/// **ここに入るのは動画クリップより上に載る段だけ**で、クリップ帯・目盛り・
/// プレイヘッド（＝時間軸そのものの表現）は本体に残る。
extension VideoTimelineView {
    /// テキストの帯（E3）。**合成尺で切った実効だけ**を見せる
    /// （`TimelineBandLayout.textSpans` の doc 参照。`audioSpans` と同じ規則）。
    var textSpans: [TimelineApplySpan] {
        TimelineBandLayout.textSpans(items: model.timeline.textItems,
                                     totalDuration: totalDuration)
    }

    /// 種を指定したレイヤー選択の `Binding`（`rangeSelection` の kind 対応版）。
    ///
    /// **`rangeSelection`（`TimelineSelection.rangeID` shim）を経由しないこと。**
    /// あの shim は setter が常に `kind: .mosaic` を付けるため、`.audio` / `.text` の
    /// 段でこれを使うと選択そのものは（UUID の一致だけで比較する帯のハイライトには）
    /// 効いて見えるが、内部の選択は `.mosaic` として記録される。その結果、種で絞り込む
    /// 判定（`TimelineVolumeAvailability.target` や削除の `switch layer.kind`）が
    /// 誤った種を見て「選んだのに音量ボタンが出ない／削除ボタンが違うものを消そうとして
    /// 何も起きない」を作る。テキストの段はこの shim を経由させず、素直に
    /// `TimelineSelection.selectLayer` を直接呼ぶ。
    func layerSelection(for kind: TimelineLayerKind) -> Binding<UUID?> {
        Binding(
            get: {
                guard let layer = model.timelineSelection.layer, layer.kind == kind else { return nil }
                return layer.id
            },
            set: { id in
                model.timelineSelection.selectLayer(id.map { TimelineLayerSelection(kind: kind, id: $0) })
            })
    }

    /// クリップ帯の下の段。**モザイクの細い帯は常に、音声・文字の段は中身があるときだけ**出す。
    /// 追加は下のツールバー（音声を追加・テキスト）と「モザイク」の画面から。
    var layerRows: some View {
        VStack(spacing: TimelineMetrics.trackSpacing) {
            layerTrack(applySpans, selection: rangeSelection,
                       rowHeight: TimelineMetrics.mosaicRowHeight,
                       barHeight: TimelineMetrics.mosaicBarHeight)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("timeline.applyTrack")
            if !audioSpans.isEmpty {
                layerTrack(audioSpans, selection: layerSelection(for: .audio))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("timeline.audioTrack")
            }
            if !textSpans.isEmpty {
                // 帯のラベルを「テキスト」「ステッカー」へ出し分けるために `textItems` を渡す。
                layerTrack(textSpans, selection: layerSelection(for: .text), textItems: model.timeline.textItems)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("timeline.textTrack")
            }
        }
        .frame(width: contentWidth, height: layerRowsHeight, alignment: .top)
        // 段の上のドラッグは区間の編集用。横スクロール（＝シーク）は押した時点で止める。
        .blocksTimelinePan(autoScroll)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("timeline.layerStack")
    }

    var layerRowsHeight: CGFloat {
        TimelineMetrics.layerRowsHeight(extraRows: (audioSpans.isEmpty ? 0 : 1) + (textSpans.isEmpty ? 0 : 1))
    }

    private func layerTrack(
        _ spans: [TimelineApplySpan], selection: Binding<UUID?>,
        rowHeight: CGFloat = TimelineMetrics.applyTrackHeight,
        barHeight: CGFloat = TimelineMetrics.applyTrackHeight,
        textItems: [TextItem] = []
    ) -> some View {
        TimelineLayerTrackView(
            geometry: geometry, spans: spans, totalDuration: totalDuration,
            layouts: clipLayouts, playheadTime: playheadTime,
            trimPreviewRelay: trimPreviewRelay,
            selectedRangeID: selection, onCommit: commit,
            textItems: textItems, rowHeight: rowHeight, barHeight: barHeight)
    }

    // MARK: - レイヤー段の確定（`VideoTimelineView.commit(_:)` から呼ばれる）
    //
    // `VideoTimelineView.swift` が file_length の閾値に張り付いているため、
    // モザイク・BGM・テキストに共通する「区間の確定」一式をこちらへ寄せてある。

    /// 掴んだセグメント（`rangeID` × `clipID`）の新区間だけを渡す。
    /// 差し替えは素材時刻で行われ、他セグメントぶん・クリップ使用範囲外の素材区間は
    /// コア層が温存する（`TimelineState.replacingApplyRange(id:clipID:compositionInterval:)`）。
    /// **種ごとの `switch` で全 case を網羅し、`default` は書かない**
    /// （`TimelineSelection.prune` と同じ理由。種が増えたときに書き忘れると、
    /// つまみは動くのに指を離すと必ず元へ戻る＝無言の no-op になる）。
    func commitApplyEdge(rangeID: UUID, clipID: UUID?, kind: TimelineLayerKind,
                         interval: CompositionInterval) {
        let (start, end) = (interval.start, interval.end)
        switch kind {
        case .mosaic:
            // `.mosaic` の clipID は必ず非 nil（`TimelineApplySpan.anchorClipID` の約束）。
            // nil で来たら型の不変条件が壊れているので、黙って別のものを編集せず何もしない。
            guard let clipID else { return }
            model.setMosaicApplyRange(id: rangeID, clipID: clipID,
                                      interval: CompositionInterval(start: start, end: end))
        case .audio:
            // BGM の端ドラッグは「差し替え」ではなく**現在位置からの差分**で確定する
            // （素材時刻の伸縮に写す必要があるため。`TimelineState.trimmingAudioItem`）。
            guard let item = model.timeline.audioItems.first(where: { $0.id == rangeID })
            else { return }
            let startDelta = start - item.compositionStart
            let endDelta = end - item.compositionEnd
            // 動いた方の端だけを確定する（両端が同時に動くことはない）。
            if abs(startDelta) > abs(endDelta) {
                model.trimAudioItem(id: rangeID, edge: .start, byCompositionDelta: startDelta)
            } else {
                model.trimAudioItem(id: rangeID, edge: .end, byCompositionDelta: endDelta)
            }
        case .text:
            // テキストの端ドラッグも BGM と同じく「現在位置からの差分」で確定する
            // （`TimelineState.trimmingTextItem` は delta 引数のみを受ける）。
            guard let item = model.timeline.textItems.first(where: { $0.id == rangeID })
            else { return }
            let startDelta = start - item.compositionStart
            let endDelta = end - item.compositionEnd
            if abs(startDelta) > abs(endDelta) {
                model.trimTextItem(id: rangeID, edge: .start, byCompositionDelta: startDelta)
            } else {
                model.trimTextItem(id: rangeID, edge: .end, byCompositionDelta: endDelta)
            }
        }
        // **引き直すのはモザイクだけ。** 適用区間はマージで id が変わり得るので
        // 引き直しが要るが、BGM・テキストは id が変わらない。種を問わず
        // `reselectApplyRange` を呼ぶと、BGM を編集した直後にモザイク区間の選択へ
        // 化ける（該当する区間が無ければ選択が外れる）。
        if kind == .mosaic { reselectApplyRange(near: (start + end) / 2) }
    }

    /// 本体ドラッグ（移動）の確定。`start` / `end` はドラッグ表示と同じ最終位置で、
    /// 確定後の選択引き直し（マージで id が変わり得る）に使うだけ。実際の編集は
    /// `TimelineState.movingApplyRange` へそのまま渡す `delta`（合成時刻）が行う。
    func commitApplyMove(rangeID: UUID, clipID: UUID?, kind: TimelineLayerKind,
                         delta: Double, interval: CompositionInterval) {
        let (start, end) = (interval.start, interval.end)
        switch kind {
        case .mosaic:
            guard let clipID else { return }
            model.moveMosaicApplyRange(id: rangeID, clipID: clipID, byCompositionDelta: delta)
        case .audio:
            model.moveAudioItem(id: rangeID, byCompositionDelta: delta)
        case .text:
            model.moveTextItem(id: rangeID, byCompositionDelta: delta)
        }
        // 引き直すのはモザイクだけ（`commitApplyEdge` と同じ理由）。
        if kind == .mosaic { reselectApplyRange(near: (start + end) / 2) }
    }

    /// 編集後に区間を引き直す（マージで id が変わり得るため id を保持し続けない）。
    /// 相互排他を効かせるため `rangeSelection` 経由で書く（クリップ選択が残らない）。
    func reselectApplyRange(near time: Double) {
        let spans = TimelineBandLayout.applySpans(ranges: model.timeline.applyRanges,
                                                  mapping: model.mapping,
                                                  photoSourceIDs: model.timeline.photoSourceIDs)
        rangeSelection.wrappedValue = spans.first { time >= $0.start && time < $0.end }?.rangeID
    }
}
