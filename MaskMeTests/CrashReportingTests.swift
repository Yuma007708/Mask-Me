import XCTest
@testable import MaskMe

/// Sentry の送信設定の番人。プライバシーアプリなので、送らないものを固定する。
final class CrashReportingTests: XCTestCase {
    func test_DEBUGビルドでは起動しない() {
        XCTAssertFalse(CrashReporting.shouldStart(isDebugBuild: true, dsn: CrashReporting.dsn))
    }

    func test_リリースビルドでDSNがあれば起動する() {
        XCTAssertTrue(CrashReporting.shouldStart(isDebugBuild: false, dsn: CrashReporting.dsn))
    }

    func test_DSNが空なら起動しない() {
        XCTAssertFalse(CrashReporting.shouldStart(isDebugBuild: false, dsn: ""))
    }

    func test_DSNはUSリージョンの公開値の形式() throws {
        let url = try XCTUnwrap(URL(string: CrashReporting.dsn))
        XCTAssertEqual(url.scheme, "https")
        XCTAssertTrue(url.host?.hasSuffix(".ingest.us.sentry.io") == true)
    }

    func test_個人情報と画面内容を送らない設定が固定されている() {
        let s = CrashReporting.Settings.standard
        XCTAssertFalse(s.sendDefaultPii)
        XCTAssertFalse(s.attachScreenshot)
        XCTAssertFalse(s.attachViewHierarchy)
        XCTAssertEqual(s.sessionReplaySessionSampleRate, 0)
        XCTAssertEqual(s.sessionReplayOnErrorSampleRate, 0)
        XCTAssertFalse(s.enableNetworkBreadcrumbs)
        XCTAssertFalse(s.enableNetworkTracking)
    }

    func test_トレースは10パーセントでログは有効() {
        let s = CrashReporting.Settings.standard
        XCTAssertEqual(s.tracesSampleRate, 0.1)
        XCTAssertTrue(s.enableLogs)
    }
}
