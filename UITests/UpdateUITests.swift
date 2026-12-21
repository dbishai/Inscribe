import XCTest

/// Drives the real app's update checks: the alert, its buttons, the menu commands and the
/// progress sheet. GitHub is never asked: the app is told what to report as the latest version
/// (see App/UITestUpdates.swift). No disk is needed, so these run anywhere.
@MainActor
final class UpdateUITests: XCTestCase {
    let newer = "A new version of Inscribe is available"

    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Launches with GitHub reporting `latest`, each check taking `delay` seconds.
    private func launch(latest: String, delay: Int = 0) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["INSCRIBE_UI_TEST_LATEST_VERSION"] = latest
        app.launchEnvironment["INSCRIBE_UI_TEST_UPDATE_DELAY"] = String(delay)
        app.launch()
        return app
    }

    private func checkForUpdates(in app: XCUIApplication) {
        app.menuBars.menuBarItems["Inscribe"].click()
        let item = app.menuItems["Check for Updates…"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        XCTAssertTrue(item.isEnabled)
        item.click()
    }

    func testAnnouncesANewerReleaseAtLaunch() {
        let app = launch(latest: "99.0.0")
        XCTAssertTrue(app.staticTexts[newer].waitForExistence(timeout: 10), "The launch check should find 99.0.0")
        XCTAssertTrue(app.buttons["View Release"].exists)
        XCTAssertTrue(app.buttons["Skip This Version"].exists)
        app.buttons["Not Now"].click()
        XCTAssertTrue(app.staticTexts[newer].waitForNonExistence(timeout: 5))
    }

    func testSkippingSilencesOnlyAutomaticChecks() {
        let app = launch(latest: "99.0.0")
        XCTAssertTrue(app.staticTexts[newer].waitForExistence(timeout: 10))
        app.buttons["Skip This Version"].click()
        XCTAssertTrue(app.staticTexts[newer].waitForNonExistence(timeout: 5))

        // Asking from the menu still mentions the skipped version.
        checkForUpdates(in: app)
        XCTAssertTrue(app.staticTexts[newer].waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])  // Esc is Not Now.
        XCTAssertTrue(app.staticTexts[newer].waitForNonExistence(timeout: 5))
    }

    func testSaysWhenUpToDate() {
        // An older release: the launch check says nothing, the menu says it's up to date.
        let app = launch(latest: "0.0.1")
        XCTAssertTrue(app.buttons["Write…"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts[newer].waitForExistence(timeout: 2))
        checkForUpdates(in: app)
        XCTAssertTrue(app.staticTexts["You’re up to date"].waitForExistence(timeout: 10))
        app.buttons["OK"].click()
        XCTAssertTrue(app.staticTexts["You’re up to date"].waitForNonExistence(timeout: 5))
    }

    func testShowsProgressAndCancels() {
        let app = launch(latest: "99.0.0", delay: 60)
        XCTAssertTrue(app.buttons["Write…"].waitForExistence(timeout: 10))
        // The launch check is still running; asking from the menu shows its progress.
        checkForUpdates(in: app)
        let checking = app.staticTexts["Checking for Updates…"]
        XCTAssertTrue(checking.waitForExistence(timeout: 5))
        app.buttons["Cancel"].click()
        XCTAssertTrue(checking.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts[newer].waitForExistence(timeout: 2), "A cancelled check says nothing")
    }

    func testWaitsForTheOpenPanelToClose() {
        let app = launch(latest: "99.0.0", delay: 4)
        let choose = app.buttons["Choose…"]
        XCTAssertTrue(choose.waitForExistence(timeout: 10))
        choose.click()
        let panel = app.sheets["open-panel"]
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        // The check ends while the panel is up: the alert waits.
        XCTAssertFalse(app.staticTexts[newer].waitForExistence(timeout: 6))
        panel.buttons["CancelButton"].click()
        XCTAssertTrue(app.staticTexts[newer].waitForExistence(timeout: 10), "The alert follows once the panel closes")
    }
}
