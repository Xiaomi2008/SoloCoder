import XCTest

/// An iPad's two columns, upright, on its side and with nothing open. The servers are the
/// stand-ins of `TableUITests` and `python -m tests.phone_server`.
final class PadUITests: XCTestCase {
    @MainActor func testBothColumns() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["PAD_SERVER"], let link = env["PAD_PAIRING_LINK"] else { throw XCTSkip("needs the stand-in servers") }
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("for an iPad") }
        continueAfterFailure = false
        let app = XCUIApplication()
        func shot(_ name: String) {
            sleep(1)
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            (a.name, a.lifetime) = (name, .keepAlways)
            add(a)
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launchEnvironment["APP_PAIRING_LINK"] = link
        app.launchArguments = ["-server", server, "-tab", "chat", "-model", "eyes"]
        app.launch()
        for ask in ["Tables", "Tables again"] {
            app.buttons["New chat"].firstMatch.tap()
            let field = app.textViews["Message"]
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            field.typeText(ask)
            field.typeKey("\n", modifierFlags: .command)
            if !app.staticTexts["That is all."].waitForExistence(timeout: 15) { shot("0 stuck"); print(app.debugDescription) }
            XCTAssertTrue(app.staticTexts["That is all."].waitForExistence(timeout: 15))
        }
        shot("1 chat on its side")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Tables,'")).firstMatch.tap()
        XCTAssertFalse(app.staticTexts["Tables again"].isHittable && app.textViews["Tables again"].exists)
        shot("2 the first chat")
        app.buttons["Settings"].firstMatch.tap()
        shot("3 settings")
        app.buttons["Done"].tap()

        app.buttons["My Mac"].firstMatch.tap()
        XCTAssertTrue(app.buttons["New job"].waitForExistence(timeout: 20))
        shot("4 no job")
        for job in 1...2 {
            app.buttons["New job"].firstMatch.tap()
            let field = app.textViews.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            field.typeText("Run the tests")
            app.buttons["Send"].tap()
            if job == 1 {
                XCTAssertTrue(app.buttons["Refuse"].waitForExistence(timeout: 20))
                shot("5 asks")
                app.buttons["Refuse"].tap()
                XCTAssertTrue(app.buttons["Voice mode"].waitForExistence(timeout: 20))
                shot("6 done")
            }
        }
        XCUIDevice.shared.orientation = .portrait
        shot("7 job upright")
        app.buttons["Chat"].firstMatch.tap()
        shot("8 chat upright")
    }
}
