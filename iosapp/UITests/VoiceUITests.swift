import XCTest

/// Voice mode by tapping, with a recording in place of the microphone.
final class VoiceUITests: XCTestCase {
    @MainActor func testTalking() throws {
        let env = ProcessInfo.processInfo.environment
        guard let box = env["VOICE_HOST"], let file = env["VOICE_KEY_FILE"], let recording = env["VOICE_RECORDING"] else {
            throw XCTSkip("needs a speech server")
        }
        let key = try String(contentsOfFile: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let app = XCUIApplication()
        app.launchArguments = ["-server", "http://\(box):8150", "-tab", "chat", "-model", env["VOICE_MODEL"] ?? ""]
        app.launchEnvironment = ["VOICE_RECORDING": recording]
        app.launch()
        func shot(_ name: String) {
            let picture = XCTAttachment(screenshot: app.screenshot())
            picture.name = name
            picture.lifetime = .keepAlways
            add(picture)
        }
        app.buttons["Chats"].tap()
        app.navigationBars.buttons["Settings"].tap()
        let keyField = app.secureTextFields["API key"]
        XCTAssertTrue(keyField.waitForExistence(timeout: 5))
        keyField.tap()
        keyField.typeText(key)
        app.buttons["Save and connect"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Connected:'")).firstMatch.waitForExistence(timeout: 20))
        app.swipeUp()
        let speech = app.textFields["Speech server address"]
        speech.tap()
        speech.typeText(box)
        app.buttons["Save and check"].tap()
        XCTAssertTrue(app.staticTexts["Ready to talk"].waitForExistence(timeout: 15))
        shot("settings")
        app.buttons["Done"].tap()

        shot("chat")
        app.buttons["Voice mode"].tap()
        XCTAssertTrue(app.staticTexts["Listening. Just talk."].waitForExistence(timeout: 20))
        shot("listening")
        XCTAssertTrue(app.staticTexts["Speaking. Talk to interrupt."].waitForExistence(timeout: 30))
        shot("speaking")
        app.buttons["Stop the reply"].tap()
        XCTAssertTrue(app.staticTexts["Listening. Just talk."].waitForExistence(timeout: 10))
        app.buttons["End voice mode"].tap()
        XCTAssertTrue(app.buttons["Voice mode"].waitForExistence(timeout: 5))
        shot("ended")
    }
}
