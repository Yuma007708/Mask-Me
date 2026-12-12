import Foundation
import Sentry

/// クラッシュ・エラー・簡易トレース・ログを Sentry へ送る。DEBUG ビルドでは送信しない。
///
/// **写真・動画・顔の位置・ファイル名・画面の見た目は送らない。** スクリーンショット、
/// 画面階層、セッションリプレイ、通信の URL の記録を明示的に切ってある。
/// 送信内容を変えたら `PrivacyInfo.xcprivacy`（`NSPrivacyCollectedDataTypes`）と
/// `PrivacyManifestTests`、プライバシーポリシーも同じ変更で直すこと。
enum CrashReporting {
    /// Sentry プロジェクト mask-me の DSN（公開値）。
    static let dsn = "https://b24f33ce5a439017fb7da8297c0ee956@o4512583756742656.ingest.us.sentry.io/4512585758998528"

    /// SDK に渡す設定値（Sentry 非依存・テスト対象）。
    struct Settings: Equatable {
        var sendDefaultPii = false
        var attachScreenshot = false
        var attachViewHierarchy = false
        var sessionReplaySessionSampleRate: Float = 0
        var sessionReplayOnErrorSampleRate: Float = 0
        var enableNetworkBreadcrumbs = false
        var enableNetworkTracking = false
        var tracesSampleRate = 0.1
        var enableLogs = true

        static let standard = Settings()
    }

    static func shouldStart(isDebugBuild: Bool, dsn: String) -> Bool {
        !isDebugBuild && !dsn.isEmpty
    }

    /// アプリ起動時に 1 度だけ呼ぶ。
    static func configure() {
        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif
        guard shouldStart(isDebugBuild: isDebugBuild, dsn: dsn) else { return }

        let settings = Settings.standard
        SentrySDK.start { options in
            options.dsn = dsn
            options.sendDefaultPii = settings.sendDefaultPii
            options.attachScreenshot = settings.attachScreenshot
            options.attachViewHierarchy = settings.attachViewHierarchy
            options.sessionReplay.sessionSampleRate = settings.sessionReplaySessionSampleRate
            options.sessionReplay.onErrorSampleRate = settings.sessionReplayOnErrorSampleRate
            options.enableNetworkBreadcrumbs = settings.enableNetworkBreadcrumbs
            options.enableNetworkTracking = settings.enableNetworkTracking
            options.tracesSampleRate = NSNumber(value: settings.tracesSampleRate)
            options.enableLogs = settings.enableLogs
        }
    }
}
