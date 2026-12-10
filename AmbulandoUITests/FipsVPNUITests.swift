import XCTest

#if targetEnvironment(simulator)

@MainActor
final class FipsVPNUITests: XCTestCase {
    func testSimulatorShowsFipsStartConfirmationAndRecovery() {
        let app = XCUIApplication()
        app.launchArguments = ["-AmbulandoUITestFixture", "-AmbulandoFixtureReset", "-AmbulandoFixtureNoWorkspaceChoice"]
        app.launch()

        let settings = app.buttons["settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()

        let start = app.buttons["fips.start"]
        for _ in 0..<4 where !start.isHittable { app.swipeUp() }
        XCTAssertTrue(start.isHittable)
        start.tap()
        let dialog = app.sheets["Start Ambulando FIPS?"]
        XCTAssertTrue(dialog.waitForExistence(timeout: 5))
        XCTAssertTrue(dialog.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "another active VPN")).firstMatch.exists)
        dialog.buttons["Start FIPS"].tap()

        let error = app.staticTexts["FIPS VPN requires a physical iPhone or iPad."]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertTrue(start.isEnabled)
    }
}
#endif
