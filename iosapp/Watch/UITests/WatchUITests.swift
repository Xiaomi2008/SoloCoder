import XCTest

/// By hand on the watch's screens. The iPhone app runs in the simulator paired with this one:
/// with a Mac from `tests/phone_server.py` for the job, and with a model server for the chat.
final class WatchUITests: XCTestCase {
    @MainActor private func open(owner: Bool = true, voice: String? = nil) throws -> XCUIApplication {
        guard ProcessInfo.processInfo.environment["WATCH_UI"] != nil else { throw XCTSkip("no iPhone to talk to") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["APP_OWNER"] = owner ? "yes" : "no"
        app.launchEnvironment["TALK_RECORDING"] = ProcessInfo.processInfo.environment["TALK_RECORDING"]
        if let voice { app.launchArguments = ["-voice", voice] }
        app.launch()
        return app
    }

    @MainActor private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        (a.name, a.lifetime) = (name, .keepAlways)
        add(a)
    }

    @MainActor private func say(_ text: String, in app: XCUIApplication) {
        app.buttons["Type"].firstMatch.tap()
        sleep(2)
        shot("typing")
        app.typeText(text)
        for name in ["Done", "Send", "done"] where app.buttons[name].exists { app.buttons[name].firstMatch.tap(); break }
    }

    @MainActor func testAJob() throws {
        let app = try open()
        XCTAssertTrue(app.staticTexts["My Mac"].waitForExistence(timeout: 30))
        shot("home")
        app.buttons["New Mac job"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Type"].waitForExistence(timeout: 20))
        shot("new job")
        say("Run the tests", in: app)
        XCTAssertTrue(app.staticTexts["make test"].waitForExistence(timeout: 30))
        shot("asks")
        for _ in 0..<4 where !app.buttons["Approve"].isHittable { app.swipeUp(velocity: .slow) }
        app.buttons["Approve"].tap()
        XCTAssertTrue(app.staticTexts["All green."].waitForExistence(timeout: 30))
        shot("done")
    }

    @MainActor func testOnlyTheOwnerApproves() throws {
        let app = try open(owner: false)
        app.buttons["New Mac job"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Type"].waitForExistence(timeout: 30))
        say("Run the tests", in: app)
        XCTAssertTrue(app.staticTexts["make test"].waitForExistence(timeout: 30))
        for _ in 0..<4 where !app.buttons["Approve"].isHittable { app.swipeUp(velocity: .slow) }
        app.buttons["Approve"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Not approved.'")).firstMatch.waitForExistence(timeout: 10))
        sleep(4)
        shot("still asks")
        XCTAssertTrue(app.staticTexts["make test"].exists)
        XCTAssertFalse(app.staticTexts["All green."].exists)
        for _ in 0..<4 where !app.buttons["Refuse"].isHittable { app.swipeUp(velocity: .slow) }
        app.buttons["Refuse"].tap()
        XCTAssertTrue(app.buttons["Type"].waitForExistence(timeout: 30))
    }

    @MainActor func testAChat() throws {
        let app = try open()
        app.buttons["New chat"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Type"].waitForExistence(timeout: 30))
        say("What is the capital of France?", in: app)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Paris'")).firstMatch.waitForExistence(timeout: 150))
        XCTAssertTrue(app.buttons["Read aloud"].waitForExistence(timeout: 60))
        shot("chat")
    }

    /// `TALK_RECORDING` (16 kHz PCM) asks in Chinese for the capital of France. It needs a real speech server.
    @MainActor func testTalkingInChinese() throws {
        guard ProcessInfo.processInfo.environment["TALK_RECORDING"] != nil else { throw XCTSkip("nothing to say") }
        let app = try open()
        app.buttons["New chat"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Talk"].waitForExistence(timeout: 30))
        shot("before")
        app.buttons["Talk"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Send"].waitForExistence(timeout: 5))
        sleep(2)
        shot("listening")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '法国'")).firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["Stop reading"].waitForExistence(timeout: 90))
        shot("reading")
        app.buttons["Talk"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Read aloud"].waitForExistence(timeout: 5))
    }

    /// With the speech server's voice, or the watch's own when that server is away.
    @MainActor func testReadingWithTheServersVoice() throws {
        let app = try open(voice: "server")
        app.buttons["New chat"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Type"].waitForExistence(timeout: 30))
        say("What is the capital of France?", in: app)
        let read = app.buttons["Read aloud"]
        XCTAssertTrue(read.waitForExistence(timeout: 60))
        for _ in 0..<4 where !read.isHittable { app.swipeUp(velocity: .slow) }
        read.tap()
        XCTAssertTrue(app.buttons["Stop reading"].waitForExistence(timeout: 5))
        let start = Date()
        XCTAssertTrue(read.waitForExistence(timeout: 60))
        print("READING took", Date().timeIntervalSince(start))
        read.tap()
        sleep(2)
        app.buttons["Stop reading"].tap()
        XCTAssertTrue(read.waitForExistence(timeout: 3))
    }

    @MainActor func testTheVoiceIsChosen() throws {
        let app = try open()
        XCTAssertTrue(app.staticTexts["My Mac"].waitForExistence(timeout: 30))
        let voice = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Voice'")).firstMatch
        for _ in 0..<8 where !(voice.exists && voice.isHittable) { app.swipeUp() }
        shot("setting")
        voice.tap()
        XCTAssertTrue(app.buttons["Speech server"].waitForExistence(timeout: 5))
        shot("voices")
    }
}
