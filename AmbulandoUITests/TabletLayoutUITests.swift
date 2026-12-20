import XCTest

/// Layout and retained-draft checks on explicitly labelled local sample data. These do not verify live Tower data.
@MainActor
final class TabletLayoutUITests: XCTestCase {
    override func setUp() async throws { continueAfterFailure = false }

    private func launch(compact: Bool = false, longSidebar: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-AmbulandoUITestFixture", "-sections.chat", "YES", "-AmbulandoFixtureReset", "-appearance", "light"]
        if compact { app.launchArguments.append("-AmbulandoFixtureCompactWindow") }
        if longSidebar { app.launchArguments.append("-AmbulandoFixtureLongSidebar") }
        app.launch()
        app.section("Chat")
        XCTAssertTrue(conversation(app).waitForExistence(timeout: 20))
        XCTAssertTrue(app.descendants(matching: .any)["fixture.banner"].firstMatch.exists)
        return app
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "sample-data-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func conversation(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'chat.conversation.'")).firstMatch
    }

    private func composer(_ app: XCUIApplication) -> XCUIElement {
        let view = app.textViews["composer.field"]
        let field = view.exists ? view : app.textFields["composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        return field
    }

    func testTabletSidebarScrollAndChannelNavigation() {
        let app = launch(longSidebar: true)
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let scroll = app.scrollViews["sidebar.scroll"].firstMatch
        let solo = app.buttons["sidebar.chiefOfStaff.topics"].firstMatch
        let directory = app.buttons["sidebar.dmDirectory"].firstMatch
        let pins = ["home", "inbox", "goals", "loops", "apps", "workspace"].map {
            app.buttons["sidebar.\($0)"].firstMatch
        }
        XCTAssertTrue(solo.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(app.windows.firstMatch.frame.width, app.windows.firstMatch.frame.height)
        let frames = pins.map { $0.frame }
        XCTAssertTrue(pins.allSatisfy { $0.isHittable })
        XCTAssertFalse(directory.isHittable)
        for section in ["deck", "chat", "tasks", "docs", "files"] {
            XCTAssertFalse(app.otherElements["tablet.sidebar"].firstMatch.buttons["section.\(section)"].exists)
        }
        capture(app, "sidebar-top")
        solo.swipeUp()
        XCTAssertFalse(solo.isHittable)
        for _ in 0..<6 where !directory.isHittable { scroll.swipeUp() }
        XCTAssertTrue(directory.isHittable)
        XCTAssertEqual(pins.map { $0.frame }, frames)
        capture(app, "sidebar-bottom")
        for _ in 0..<6 where !solo.isHittable { scroll.swipeDown() }
        scroll.swipeDown()
        XCTAssertTrue(solo.isHittable)
        XCTAssertEqual(pins.map { $0.frame }, frames)
        app.buttons["sidebar.collapse.Ambulando"].firstMatch.tap()
        let channel = app.buttons["sidebar.channel.general"].firstMatch
        channel.tap()
        XCTAssertTrue(channel.isSelected)
        capture(app, "sidebar-channel")
        XCUIDevice.shared.orientation = .portrait
        for section in ["Tasks", "Docs", "Files", "Chat", "Deck"] {
            if section == "Files" {
                let files = app.buttons["section.files"].firstMatch
                let strip = app.descendants(matching: .any)["section.bar"].firstMatch
                let initialX = files.frame.minX
                if files.frame.maxX > strip.frame.maxX {
                    strip.swipeLeft()
                    XCTAssertLessThan(files.frame.minX, initialX)
                }
                XCTAssertTrue(files.isHittable)
                XCTAssertLessThanOrEqual(files.frame.maxX, strip.frame.maxX + 1)
                capture(app, "strip-files")
            }
            app.section(section)
            let selected = app.buttons["section.\(section.lowercased())"].firstMatch
            let strip = app.descendants(matching: .any)["section.bar"].firstMatch
            XCTAssertTrue(strip.frame.insetBy(dx: -1, dy: -1).contains(selected.frame))
            capture(app, "channel-" + section)
            XCTAssertTrue(selected.isSelected)
            XCTAssertTrue(channel.isSelected)
        }
    }

    func testTabletPortraitLandscapeAndDraftRetention() {
        let app = launch()
        let sidebar = app.otherElements["tablet.sidebar"].firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(app.buttons["section.chat"].frame.minX, 280)
        capture(app, "ipad-portrait-directory")
        conversation(app).tap()
        let field = composer(app)
        field.tap()
        field.typeText("Tablet draft survives rotation")
        XCTAssertTrue(field.isHittable)
        capture(app, "ipad-portrait-keyboard")
        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = expectation(for: NSPredicate { _, _ in
            app.windows.firstMatch.frame.width > app.windows.firstMatch.frame.height
        }, evaluatedWith: app)
        wait(for: [landscape], timeout: 10)
        // The orientation notification precedes completion of the window/compositor transition.
        let stableFrame = app.windows.firstMatch.frame
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(app.windows.firstMatch.frame, stableFrame)
        XCTAssertTrue(app.buttons["section.tasks"].waitForExistence(timeout: 10))
        XCTAssertEqual(composer(app).value as? String, "Tablet draft survives rotation")
        let bounds = app.windows.firstMatch.frame
        for id in ["composer.send", "browser.open", "settings"] {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(button.isHittable, id)
            XCTAssertTrue(bounds.contains(button.frame), "\(id) is inside the settled window")
        }
        capture(app, "ipad-landscape-keyboard")
        app.buttons["composer.hideKeyboard"].tap()
        app.buttons["section.tasks"].tap()
        app.buttons["sidebar.open"].tap()
        XCTAssertFalse(sidebar.exists)
        app.buttons["section.chat"].tap()
        XCTAssertEqual(composer(app).value as? String, "Tablet draft survives rotation")
        app.buttons["section.tasks"].tap()
        app.buttons["sidebar.open"].tap()
        app.buttons["section.chat"].tap()
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        XCTAssertEqual(composer(app).value as? String, "Tablet draft survives rotation")
        app.buttons["section.tasks"].tap()
        XCTAssertTrue(app.buttons["tasks.new"].waitForExistence(timeout: 10))
        capture(app, "ipad-landscape-tasks")
        app.buttons["section.docs"].tap()
        let doc = app.buttons["doc.Native app plan"]
        XCTAssertTrue(doc.waitForExistence(timeout: 10))
        doc.tap()
        XCTAssertTrue(app.staticTexts["doc.title"].waitForExistence(timeout: 10))
        capture(app, "ipad-landscape-document")
        app.section("Files")
        XCTAssertTrue(app.buttons["file.sync-results.txt"].waitForExistence(timeout: 10))
        capture(app, "ipad-landscape-files")
        app.buttons["section.chat"].tap()
        XCTAssertEqual(composer(app).value as? String, "Tablet draft survives rotation")
        app.buttons["browser.open"].tap()
        XCTAssertTrue(app.textFields["browser.address"].waitForExistence(timeout: 10))
        capture(app, "ipad-landscape-browser")
        app.buttons["browser.return"].tap()
        XCTAssertEqual(composer(app).value as? String, "Tablet draft survives rotation")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        capture(app, "ipad-portrait-returned-draft")
    }

    func testCompactWindowKeepsNavigationAndDraft() {
        let app = launch(compact: true, longSidebar: true)
        XCTAssertFalse(app.otherElements["tablet.sidebar"].exists)
        conversation(app).tap()
        composer(app).tap()
        composer(app).typeText("Compact draft")
        XCTAssertTrue(composer(app).isHittable)
        capture(app, "compact-420-keyboard")
        app.buttons["composer.hideKeyboard"].tap()
        app.buttons["section.tasks"].tap()
        XCTAssertTrue(app.buttons["tasks.new"].waitForExistence(timeout: 10))
        app.buttons["section.chat"].tap()
        XCTAssertEqual(composer(app).value as? String, "Compact draft")
        app.buttons["chat.thread.back"].firstMatch.tap()
        app.buttons["sidebar.open"].tap()
        XCTAssertTrue(app.buttons["sidebar.home"].waitForExistence(timeout: 10))
        capture(app, "compact-420-drawer")
        let topics = app.buttons["sidebar.chiefOfStaff.topics"].firstMatch
        let start = topics.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -110, dy: -245)))
        XCTAssertTrue(app.buttons["sidebar.home"].firstMatch.isHittable)
        XCTAssertFalse(topics.isHittable)
        capture(app, "compact-scrolled")
        app.buttons["sidebar.apps"].firstMatch.swipeLeft()
        XCTAssertTrue(app.buttons["sidebar.home"].firstMatch.waitForNonExistence(timeout: 5))
    }

    func testPhoneKeepsCompactShell() {
        let app = launch()
        XCTAssertFalse(app.otherElements["tablet.sidebar"].exists)
        conversation(app).tap()
        composer(app).tap()
        composer(app).typeText("Phone draft")
        XCTAssertTrue(composer(app).isHittable)
        capture(app, "iphone-keyboard")
        app.buttons["composer.hideKeyboard"].tap()
        app.buttons["section.tasks"].tap()
        app.buttons["section.chat"].tap()
        XCTAssertEqual(composer(app).value as? String, "Phone draft")
        capture(app, "iphone-returned-draft")
    }
}
