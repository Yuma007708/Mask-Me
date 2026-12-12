import XCTest

/// 動画編集の**選択まわりの実操作シナリオ**（選択 → モザイク → 解除 → 別の道具 → …）の検証と、
/// 画面の記録（`MASKME_SHOT_DIR` があるときだけ PNG を書く。before/after の比較用）。
///
/// 前提: `-uiTestSeedVideo` 付きで起動すると合成した 10 秒の動画で編集画面へ直行する。
final class EditorSelectionFlowUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchArguments = ["-uiTestSeedVideo"]
        app.launch()
        XCTAssertTrue(app.otherElements["timeline.clipBand"].waitForExistence(timeout: 120))
        let play = app.buttons["再生"]
        XCTAssertTrue(play.waitForExistence(timeout: 30))
        let ready = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: play)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 180), .completed)
    }

    private func shot(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["MASKME_SHOT_DIR"] else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
        try? app.screenshot().pngRepresentation.write(to: url)
    }

    private func tap(x: CGFloat, y: CGFloat) {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).tap()
        Thread.sleep(forTimeInterval: 0.5)
    }

    private func buttonTitles() -> [String] {
        app.buttons.allElementsBoundByIndex.map(\.label).filter { !$0.isEmpty }
    }

    private var clipCenter: CGPoint {
        CGPoint(x: app.windows.firstMatch.frame.midX, y: app.otherElements["timeline.clipBand"].frame.midY)
    }

    private var splitExists: Bool { app.buttons["分割"].exists }

    /// 「選択しても 5 つの道具（顔・背景…）が使える」「同じクリップをもう一度タップで外れる」
    /// 「操作群の先頭の『選択解除』でも外れる」「『探索中』の表示が画面に出ない」。
    func test_selectClip_keepsMosaicToolsReachable_andCanBeDeselected() {
        shot("01_initial")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '探索中'")).firstMatch.exists,
                       "「探索中」の表示が画面に出ている")
        XCTAssertFalse(splitExists, "何も選んでいないのに分割が出ている")

        tap(x: clipCenter.x, y: clipCenter.y)
        shot("02_clipSelected")
        XCTAssertTrue(splitExists, "クリップを選んだのに操作群（分割）が出ない")
        // **選んでも 5 つの道具が画面内で押せる**（以前は操作群が先頭へ自動スクロールされ、
        // 顔・背景…が画面の外へ追い出されて「モザイクがかけられない」になっていた）。
        let face = app.buttons["モザイク"]
        XCTAssertTrue(face.isHittable, "クリップ選択中に「モザイク」が押せない（画面の外へ出ている）")
        face.tap()
        Thread.sleep(forTimeInterval: 0.5)
        shot("03_faceToolWhileSelected")
        XCTAssertTrue(app.buttons["背景"].isHittable, "クリップ選択中に「背景」が押せない")
        app.buttons["背景"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        shot("04_backgroundToolWhileSelected")

        // 同じクリップをもう一度タップ → 選択が外れる。
        tap(x: clipCenter.x, y: clipCenter.y)
        shot("05_tapClipAgain")
        XCTAssertFalse(splitExists, "同じクリップを再タップしても選択が外れない")

        // 選び直し → 操作群の先頭の「選択解除」で外れる。
        tap(x: clipCenter.x, y: clipCenter.y)
        XCTAssertTrue(splitExists)
        shot("06_selectionGroup")
        XCTAssertTrue(app.buttons["選択解除"].isHittable, "「選択解除」が操作群に見つからない")
        app.buttons["選択解除"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        shot("07_afterDeselect")
        XCTAssertFalse(splitExists, "「選択解除」を押しても選択が外れない")

        // ツールバーの「クリップ」ツール: 未選択で押すとプレイヘッド直下のクリップを選んで
        // オプション（分割…）が出る。もう一度押すと外れる。
        app.buttons["クリップ"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        shot("08_clipTool")
        XCTAssertTrue(splitExists, "「クリップ」ツールを押しても操作群が出ない")
        // 選択中でも他の道具へ切り替えられ、ツールバーは 1 本のまま。
        app.buttons["モザイク"].tap()
        XCTAssertFalse(splitExists, "モザイクへ切り替えてもクリップの操作が残っている")
        XCTAssertTrue(app.buttons["書き出す"].exists, "書き出すが見つからない")
    }
}
