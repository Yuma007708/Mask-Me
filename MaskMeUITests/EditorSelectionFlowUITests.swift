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

    /// 通しシナリオ: 何も選ばない → モザイク（顔・背景）→ クリップを選ぶとツールバーが操作に入れ替わる →
    /// ‹／再タップで外れて元のツールバーへ → 別ツール → 書き出すが常に見える。
    func test_selectClip_swapsToolbar_andCanBeDeselected() {
        shot("01_initial")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '探索中'")).firstMatch.exists,
                       "「探索中」の表示が画面に出ている")
        XCTAssertFalse(splitExists, "何も選んでいないのに分割が出ている")
        // 起動時は何も選んでいない（パネル無し・ツールバー 1 本）。モザイクを押すと
        // ツールバーが 戻る/顔/背景/範囲を指定 に入れ替わる。
        XCTAssertFalse(app.buttons["顔"].exists, "起動時から顔のバーが出ている")
        app.buttons["モザイク"].tap()
        XCTAssertTrue(app.buttons["顔"].waitForExistence(timeout: 5), "モザイクを押しても 顔/背景 に入れ替わらない")
        app.buttons["背景"].tap()
        shot("02_mosaicBackground")

        // クリップを選ぶと、ツールバーが操作（分割…）に入れ替わる。段は重ならない。
        tap(x: clipCenter.x, y: clipCenter.y)
        shot("03_clipSelected")
        XCTAssertTrue(splitExists, "クリップを選んだのに操作（分割）が出ない")
        XCTAssertFalse(app.buttons["顔"].exists, "選択中にツールバーが 2 段になっている")

        // 同じクリップをもう一度タップ → 外れて元のツールバーへ戻る。
        tap(x: clipCenter.x, y: clipCenter.y)
        XCTAssertFalse(splitExists, "同じクリップを再タップしても選択が外れない")
        XCTAssertTrue(app.buttons["顔"].isHittable, "選択を外してもモザイクのバーへ戻らない")

        // 選び直し → ‹（選択解除）で外れる。
        tap(x: clipCenter.x, y: clipCenter.y)
        XCTAssertTrue(app.buttons["選択解除"].isHittable, "「選択解除」が見つからない")
        app.buttons["選択解除"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        shot("04_afterDeselect")
        XCTAssertFalse(splitExists, "「選択解除」を押しても選択が外れない")

        // 戻る → 別ツールへ。書き出すは常に見える。
        // 画面上端の「戻る」と区別するため、いちばん下にある「戻る」（モザイクのバーの ‹）を押す。
        let backs = app.buttons.matching(identifier: "戻る").allElementsBoundByIndex
        backs.max { $0.frame.minY < $1.frame.minY }?.tap()
        app.buttons["フィルター"].tap()
        shot("05_filter")
        XCTAssertTrue(app.buttons["書き出す"].exists, "書き出すが見つからない")
    }

    /// 帯の下は細いモザイクの帯だけ（空の音声・文字の段は出さない）。区間を消したら
    /// 「モザイク」の画面の「区間を追加」で掛け直せる。
    func test_mosaicBand_canBeDeletedAndAddedAgain() {
        XCTAssertFalse(app.otherElements["timeline.audioTrack"].exists, "空の音声の段が出ている")
        XCTAssertFalse(app.otherElements["timeline.textTrack"].exists, "空の文字の段が出ている")
        app.buttons["モザイク"].tap()
        let add = app.buttons["editor.addMosaicRange"]
        XCTAssertTrue(add.waitForExistence(timeout: 10), "区間が無いのに「区間を追加」が出ない")
        shot("06_mosaicNoRange")
        add.tap()
        let span = app.descendants(matching: .any).matching(identifier: "timeline.applySpan").firstMatch
        XCTAssertTrue(span.waitForExistence(timeout: 15), "追加しても帯が出ない")
        XCTAssertFalse(add.exists, "区間があるのに追加ボタンが残っている")
        shot("07_mosaicBand")

        // 帯を選んで削除 → 追加ボタンが戻る。
        tap(x: app.windows.firstMatch.frame.midX + 40, y: span.frame.midY)
        shot("08_bandSelected")
        let delete = app.buttons["削除"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "帯を選んでも削除が出ない buttons=\(buttonTitles())")
        delete.tap()
        XCTAssertTrue(add.waitForExistence(timeout: 10), "消したのに「区間を追加」が戻らない")

        // テキストを足すと文字の段が出る。
        let backs = app.buttons.matching(identifier: "戻る").allElementsBoundByIndex
        backs.max { $0.frame.minY < $1.frame.minY }?.tap()
        shot("09_rootToolbar")
    }
}
