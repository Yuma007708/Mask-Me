import XCTest
@testable import MaskMe

/// クリップ帯の下の段の高さ（`TimelineMetrics.layerRowsHeight`）。
final class TimelineLayerRowsTests: XCTestCase {
    /// 中身が無ければ細いモザイクの段だけ。音声・文字は中身がある数だけ増える。
    func test_rowsGrowOnlyWithContent() {
        let base = TimelineMetrics.layerRowsHeight(extraRows: 0)
        XCTAssertEqual(base, TimelineMetrics.mosaicRowHeight)
        XCTAssertLessThan(TimelineMetrics.mosaicBarHeight, base)
        XCTAssertEqual(TimelineMetrics.layerRowsHeight(extraRows: 2) - base,
                       2 * (TimelineMetrics.applyTrackHeight + TimelineMetrics.trackSpacing))
    }
}
