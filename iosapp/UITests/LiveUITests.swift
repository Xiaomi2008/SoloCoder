import XCTest

/// Live mode by tapping, with a recording in place of the microphone: a real talk with a real server.
final class LiveUITests: XCTestCase {
    @MainActor func testTalking() throws {
        let env = ProcessInfo.processInfo.environment
        guard let box = env["VOICE_HOST"], let file = env["VOICE_KEY_FILE"], let recording = env["VOICE_RECORDING"] else {
            throw XCTSkip("needs a live server")
        }
        let key = try String(contentsOfFile: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let app = XCUIApplication()
        app.launchArguments = ["-server", "http://\(box):8150", "-tab", "chat", "-speech-server", env["LIVE_HOST"] ?? box]
        app.launchEnvironment = ["VOICE_RECORDING": recording]
        app.launch()
        func shot(_ name: String) {
            let picture = XCTAttachment(screenshot: app.screenshot())
            picture.name = name
            picture.lifetime = .keepAlways
            add(picture)
        }
        if app.buttons["Chats"].exists { app.buttons["Chats"].tap() }
        app.buttons["Settings"].firstMatch.tap()
        let keyField = app.secureTextFields["API key"]
        XCTAssertTrue(keyField.waitForExistence(timeout: 5))
        keyField.tap()
        keyField.typeText(key)
        app.buttons["Save and connect"].tap()
        sleep(3)
        shot("live-settings")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Connected:'")).firstMatch.waitForExistence(timeout: 20))
        app.buttons["Done"].tap()

        shot("live-chat")
        app.buttons["Live mode"].tap()
        shot("live-connecting")
        XCTAssertTrue(app.staticTexts["Live"].waitForExistence(timeout: 60))
        shot("live-ready")
        XCTAssertTrue(app.staticTexts["Speaking"].waitForExistence(timeout: 90))
        sleep(2)
        shot("live-speaking")
        XCTAssertTrue(app.staticTexts["Live"].waitForExistence(timeout: 30))
        if env["LIVE_HANDS"] != nil {  // the recording asks for something that has to be looked up
            let asked = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'weather'")).firstMatch
            XCTAssertTrue(asked.waitForExistence(timeout: 20))
            shot("live-doing")
            for i in 0..<6 { sleep(3); shot("live-answer-\(i)") }
        }
        app.buttons["Mute"].tap()
        XCTAssertTrue(app.staticTexts["Muted"].waitForExistence(timeout: 5))
        app.buttons["Unmute"].tap()
        shot("live-after")
        app.buttons["End live mode"].tap()
        XCTAssertTrue(app.buttons["Live mode"].waitForExistence(timeout: 5))
        shot("live-left")
    }
}
