#if DEBUG
    import Foundation
    import InscribeCore

    /// Debug builds only, for the UI tests in UITests/: update checks that never reach GitHub.
    ///
    /// - `INSCRIBE_UI_TEST_LATEST_VERSION`: the version GitHub is to report as the latest.
    /// - `INSCRIBE_UI_TEST_UPDATE_DELAY`: seconds each check takes, so a test can act meanwhile.
    ///
    /// Settings start from the defaults at each launch, in a suite of their own. A UI test that
    /// sets neither (the write test) gets a checker with no version, which never checks by itself.
    enum UITestUpdates {
        static let latestKey = "INSCRIBE_UI_TEST_LATEST_VERSION"
        static let delayKey = "INSCRIBE_UI_TEST_UPDATE_DELAY"

        @MainActor
        static func checker() -> UpdateChecker? {
            let environment = ProcessInfo.processInfo.environment
            guard let latest = environment[latestKey] else {
                return UITestDrive.isActive ? UpdateChecker(current: nil) { _ in throw URLError(.cancelled) } : nil
            }
            let delay = environment[delayKey].flatMap(Double.init) ?? 0
            let suite = "Inscribe.UITests.Updates"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            return UpdateChecker(
                current: version.flatMap(AppVersion.init), defaults: UserDefaults(suiteName: suite) ?? .standard
            ) { request in
                try await Task.sleep(for: .seconds(delay))
                let json = Data(#"{"tag_name": "v\#(latest)"}"#.utf8)
                return (json, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
    }
#endif
