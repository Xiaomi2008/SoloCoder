import XCTest

/// Pictures of tables, from a stand-in model server.
final class TableUITests: XCTestCase {
    @MainActor func testTables() throws {
        guard let server = ProcessInfo.processInfo.environment["TABLE_SERVER"] else { throw XCTSkip("needs a model server that writes tables") }
        let app = XCUIApplication()
        app.launchArguments = ["-server", server, "-tab", "chat", "-model", "eyes"]
        app.launch()
        app.buttons["New chat"].tap()
        app.textViews["Message"].tap()
        app.textViews["Message"].typeText("Tables")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["That is all."].waitForExistence(timeout: 10))
        app.swipeDown()  // the keyboard goes
        sleep(1)
        let a = XCTAttachment(screenshot: app.screenshot())
        (a.name, a.lifetime) = ("tables", .keepAlways)
        add(a)
    }
}
