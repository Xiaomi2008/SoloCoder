import XCTest

/// The phone's tools with a real model: `TEST_RUNNER_PHONE_SERVER`, `…_KEY` and `…_MODEL`.
/// The simulator cannot ask for alarms (iOS 27.3's refuses by itself), so that switch may stay off there.
/// It leaves one event and one reminder in the simulator.
final class PhoneUITests: XCTestCase {
    @MainActor func testByHand() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["PHONE_SERVER"], let key = env["PHONE_KEY"], let model = env["PHONE_MODEL"] else { throw XCTSkip("needs a model server") }
        let app = XCUIApplication(), system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchArguments = ["-server", server, "-tab", "chat", "-model", model]
        app.launch()
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            (a.name, a.lifetime) = (name, .keepAlways)
            add(a)
        }
        func allow() {
            for name in ["Allow Full Access", "Allow", "Continue", "OK"] {
                let b = system.buttons[name].firstMatch
                if b.exists { b.tap(); sleep(1) }
            }
            for screen in [app, system, XCUIApplication(bundleIdentifier: "com.apple.ContactsUI.LimitedAccessPromptView")] {
                let all = screen.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Share All'")).firstMatch
                if all.exists { all.tap(); sleep(2); break }
            }
        }
        app.buttons["Chats"].tap()
        app.navigationBars.buttons["Settings"].tap()
        let field = app.secureTextFields["API key"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(key)
        app.buttons["Save and connect"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Connected:'")).firstMatch.waitForExistence(timeout: 20))
        app.buttons["Done"].tap()  // and in again, without the keyboard
        app.buttons["Chats"].tap()
        app.navigationBars.buttons["Settings"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        app.swipeUp()
        for name in ["Calendar", "Reminders", "Timers and alarms", "Email and text drafts"] {
            let toggle = app.switches[name]
            XCTAssertTrue(toggle.waitForExistence(timeout: 5), name)
            if toggle.value as? String == "0" { toggle.switches.firstMatch.tap() }
            sleep(3)
            shot("0 \(name)")
            allow(); allow()
            if name != "Timers and alarms" { XCTAssertEqual(toggle.value as? String, "1", name) }
        }
        shot("1 settings")
        app.buttons["Done"].tap()
        app.buttons["New chat"].tap()

        func say(_ text: String) {
            app.textViews["Message"].tap()
            app.textViews["Message"].typeText(text)
            app.buttons["Send"].tap()
        }
        func finished() {
            XCTAssertTrue(app.buttons["Try again"].waitForExistence(timeout: 90))
        }
        say("Put dinner with Anna at Luigi's in my calendar for tomorrow at 7pm")
        XCTAssertTrue(app.buttons["Approve"].waitForExistence(timeout: 90))
        shot("2 ask")
        app.buttons["Approve"].tap()
        finished()
        shot("3 added")
        say("Remind me to call Mom at 6pm tomorrow")
        XCTAssertTrue(app.buttons["Refuse"].waitForExistence(timeout: 90))
        app.buttons["Refuse"].tap()
        finished()
        shot("4 refused")
        say("What is on my calendar tomorrow?")
        sleep(2)
        finished()
        shot("5 tomorrow")
        say("Text Kate Bell that I am running ten minutes late")
        sleep(2)
        finished()
        shot("6 text")
        say("Set a 25 second timer for the tea")
        sleep(2)
        allow()
        finished()
        shot("7 timer")
        XCUIDevice.shared.press(.home)
        sleep(28)
        shot("8 ringing")
    }
}
