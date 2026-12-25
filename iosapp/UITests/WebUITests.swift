import XCTest

/// Against a stand-in model server that asks for one search, with a key that Tavily refuses.
final class WebUITests: XCTestCase {
    @MainActor func testSettingAndASearch() throws {
        guard let server = ProcessInfo.processInfo.environment["WEB_SERVER"] else { throw XCTSkip("needs a model server that searches") }
        let app = XCUIApplication()
        app.launchArguments = ["-server", server, "-tab", "chat", "-model", "eyes"]
        app.launch()
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: app.screenshot())
            (a.name, a.lifetime) = (name, .keepAlways)
            add(a)
        }
        func setKey(_ key: String, _ says: String) {
            app.buttons["Chats"].tap()
            app.navigationBars.buttons["Settings"].tap()
            let field = app.secureTextFields["Tavily key"]
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.tap()
            field.typeText(key)
            app.buttons["Save key"].tap()
            XCTAssertTrue(app.staticTexts[says].waitForExistence(timeout: 15))
            shot("settings")
            app.buttons["Done"].tap()
        }
        setKey("wrong", "Tavily refused the key. Check it in Settings.")
        app.buttons["New chat"].tap()
        app.textViews["Message"].tap()
        app.textViews["Message"].typeText("Any news?")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["Here is what I found."].waitForExistence(timeout: 20))
        shot("searched")
        app.staticTexts["Searched for “news today”"].tap()
        sleep(1)
        shot("opened")
        setKey(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5), "Web search is off")
    }
}
