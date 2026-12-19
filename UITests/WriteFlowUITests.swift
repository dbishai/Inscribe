import XCTest

/// Drives the real app through a whole write, the way a person would: the Open panel, the
/// drive menu, the erase confirmation and the write sheet.
///
/// Run it with scripts/ui-test.sh. The script attaches a file as a disk, passes its name and
/// an image to write (as `TEST_RUNNER_INSCRIBE_UI_TEST_*`, which reach this test without the
/// prefix), and afterwards checks byte for byte that the image landed on the disk.
@MainActor
final class WriteFlowUITests: XCTestCase {
    /// How the app names the test disk (see App/UITestDrive.swift).
    let driveName = "Inscribe Test Stick"

    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testWritesAnImageToADrive() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let drive = environment["INSCRIBE_UI_TEST_DRIVE"], let imagePath = environment["INSCRIBE_UI_TEST_IMAGE"]
        else {
            throw XCTSkip("Run scripts/ui-test.sh, which attaches a disk for the app to write to.")
        }
        let imageName = (imagePath as NSString).lastPathComponent

        let app = XCUIApplication()
        app.launchEnvironment["INSCRIBE_UI_TEST_DRIVE"] = drive
        app.launch()
        defer { attachScreenshot(of: app, named: "Last screen") }

        let write = app.buttons["Write…"]
        XCTAssertTrue(write.waitForExistence(timeout: 10))
        XCTAssertFalse(write.isEnabled, "Nothing is chosen yet, so there's nothing to write")

        // Choose the image in the Open panel, going to its path as a person would with ⇧⌘G.
        app.buttons["Choose…"].click()
        let panel = app.sheets["open-panel"]
        XCTAssertTrue(panel.waitForExistence(timeout: 10), "The Open panel should appear")
        app.typeKey("g", modifierFlags: [.command, .shift])
        let path = panel.sheets["GoToWindow"].textFields["PathTextField"]
        XCTAssertTrue(path.waitForExistence(timeout: 10), "Go to Folder should appear")
        app.typeKey("a", modifierFlags: .command)  // It starts with the last path it was given.
        app.typeText(imagePath)
        app.typeKey(.return, modifierFlags: [])
        let open = panel.buttons["OKButton"]
        XCTAssertTrue(
            open.wait(for: \.isEnabled, toEqual: true, timeout: 10), "The image should be selected in the Open panel")
        open.click()
        XCTAssertTrue(app.staticTexts[imageName].waitForExistence(timeout: 10), "The window should show the image")
        XCTAssertFalse(write.isEnabled, "No drive is chosen yet")

        // Choose the drive. Only the test disk is listed.
        let picker = app.popUpButtons["drive-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertTrue(picker.wait(for: \.isEnabled, toEqual: true, timeout: 10), "The test disk should be listed")
        picker.click()
        let item = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", driveName)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "The drive menu should offer “\(driveName)”")
        item.click()
        XCTAssertTrue(write.wait(for: \.isEnabled, toEqual: true, timeout: 5), "An image and a drive are chosen")

        // Write… asks first, and Cancel leaves everything as it was.
        write.click()
        let erase = app.buttons["Erase and Write"]
        XCTAssertTrue(erase.waitForExistence(timeout: 5), "Writing must be confirmed")
        XCTAssertTrue(app.staticTexts["Erase “\(driveName)”?"].exists)
        app.buttons["Cancel"].click()
        XCTAssertTrue(erase.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Stop…"].exists, "Canceling must not start a write")
        XCTAssertTrue(write.isEnabled)

        // Now really write it.
        write.click()
        XCTAssertTrue(erase.waitForExistence(timeout: 5))
        erase.click()
        let ready = app.staticTexts["“\(driveName)” is ready"]
        XCTAssertTrue(ready.waitForExistence(timeout: 120), "The write should finish and verify")
        attachScreenshot(of: app, named: "Finished")

        app.buttons["Done"].click()
        XCTAssertTrue(ready.waitForNonExistence(timeout: 5))
        // The drive was ejected, so it's no longer offered.
        XCTAssertTrue(
            picker.wait(for: \.isEnabled, toEqual: false, timeout: 10), "The ejected drive should leave the list")
    }

    private func attachScreenshot(of app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
