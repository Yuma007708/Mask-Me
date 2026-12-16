import XCTest

/// 写真モードの道具立てが実機（Simulator）で成立していることの検証（XCUITest）。
///
/// **写真モードには UI テストが 1 本も無かった。** 動画モードは
/// `-uiTestSeedVideo` で編集画面へ直行できたが、写真は写真ライブラリを開く経路しか
/// なく、PHPicker の自動操作が端末・OS 版で揺れるため誰も書けなかった。
/// `-uiTestSeedPhoto`（`UITestBootstrap.seedPhotoImage`）で同じ直行路を用意したので、
/// ここから先は写真モードも普通に触って確かめられる。
///
/// ここで守るのは**道具が全部そこにあり、押せること**。
/// 見た目（配色・アイコン）は目で見るしかないが、「押せる道具が消えた」
/// 「トグルが効かない」は機械で捕まえられる。
final class PhotoModeUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-uiTestSeedPhoto"]
        app.launch()
        // 写真は合成が軽い（動画のような書き出しが無い）ので、動画側ほど長く待たない。
        XCTAssertTrue(app.buttons["editor.photoTool.crop"].waitForExistence(timeout: 60),
                      "写真の編集画面が出てこない（種の写真で直行できていない）")
    }

    override func tearDownWithError() throws {
        app = nil
    }

    /// 道具列は 顔・背景・フィルター・切り抜き・テキスト の 5 つで、**払わなくても全部押せる**こと
    /// （右端のテキストが画面で見切れない）。1 つずつ名前で確かめる。
    func test_写真の道具が5つとも払わずに押せる() {
        for tool in ["face", "background", "colorGrade", "crop", "text"] {
            let button = app.buttons["editor.photoTool.\(tool)"]
            XCTAssertTrue(button.waitForExistence(timeout: 10), "道具が無い: \(tool)")
            XCTAssertTrue(isOnScreen(button), "道具が画面に収まっていない: \(tool)")
            XCTAssertTrue(button.isHittable, "道具に手が届かない: \(tool)")
        }
    }

    /// 開いた直後は「顔」が選択済みで、強度バー（%表示）が出ていること。
    func test_開いた直後は顔が選択され強度バーが出る() {
        let face = app.buttons["editor.photoTool.face"]
        XCTAssertTrue(face.waitForExistence(timeout: 10))
        XCTAssertTrue(face.isSelected, "開いた直後に「顔」が選択されていない")
        XCTAssertTrue(app.sliders["editor.strengthBar"].waitForExistence(timeout: 10),
                      "顔の強度バーが出ていない")
        XCTAssertTrue(app.staticTexts["editor.strengthPercent"].exists, "%表示が無い")
    }

    /// 何も変えずに戻るときは、破棄の確認を出さずにそのまま戻ること。
    func test_変更なしで戻ると確認を出さずに戻る() {
        app.buttons["戻る"].tap()
        XCTAssertFalse(app.staticTexts["編集を破棄して戻りますか？"].waitForExistence(timeout: 2),
                       "何も変えていないのに破棄の確認が出た")
        XCTAssertTrue(app.buttons["editor.photoTool.crop"].waitForNonExistence(timeout: 10),
                      "編集画面から戻れていない")
    }

    /// 右上は「書き出す」1 つだけ（保存／共有は押した後に選ぶ）。
    func test_右上は書き出すだけで押すと保存と共有を選べる() {
        let export = app.buttons["editor.export"]
        XCTAssertTrue(export.waitForExistence(timeout: 10), "「書き出す」が無い")
        XCTAssertFalse(app.buttons["共有"].exists, "共有の専用ボタンが残っている")
        export.tap()
        XCTAssertTrue(app.buttons["写真に保存"].waitForExistence(timeout: 10), "保存の選択肢が無い")
        XCTAssertTrue(app.buttons["共有"].exists, "共有の選択肢が無い")
    }

    /// 要素の中心が窓の中にあるか。`isHittable` と違って例外を投げない。
    private func isOnScreen(_ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        guard frame.width > 0, frame.height > 0 else { return false }
        return app.windows.firstMatch.frame
            .contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    /// 「背景」を選ぶとパネルが背景の選択肢に替わり、「モザイク」で強度バーが効くこと。
    func test_背景を選ぶと選択肢が出てモザイクで強度バーが効く() {
        app.buttons["editor.photoTool.background"].tap()
        let mosaic = app.buttons["editor.photoBackground.mosaic"]
        XCTAssertTrue(mosaic.waitForExistence(timeout: 10), "背景の選択肢が出てこない")
        mosaic.tap()
        XCTAssertTrue(app.sliders["editor.strengthBar"].isEnabled, "モザイクにしても強度バーが効かない")
    }

    /// 「切り抜き」を押すと切り抜きの段へ降り、通常の道具列と入れ替わること。
    /// **入れ替わりまで見る**のは、段が二重に積まれる（両方出る）壊れ方があるため。
    func test_切り抜きを押すと段が入れ替わる() {
        app.buttons["editor.photoTool.crop"].tap()
        app.buttons["editor.photoCrop.begin"].tap()
        let filter = app.buttons["editor.photoTool.colorGrade"]
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: filter)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 15), .completed,
                       "切り抜きの段に降りたのに通常の道具列が残っている")
    }
}
