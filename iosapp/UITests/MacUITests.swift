import XCTest

/// By hand on the screens, against `tests/phone_server.py real`: a job with a real model.
/// The simulator needs Face ID enrolled.
final class MacUITests: XCTestCase {
    @MainActor
    func testAJobByHand() throws {
        guard let link = ProcessInfo.processInfo.environment["REAL_PAIRING_LINK"] else { throw XCTSkip("no Mac to talk to") }
        continueAfterFailure = false
        let app = XCUIApplication()
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: app.screenshot())
            (a.name, a.lifetime) = (name, .keepAlways)
            add(a)
        }
        app.launchEnvironment["APP_PAIRING_LINK"] = link
        app.launchArguments = ["-tab", "mac", "-server", "example.invalid"]
        app.launch()
        XCTAssertTrue(app.buttons["New job"].waitForExistence(timeout: 20))
        shot("1 list")
        app.buttons["New job"].tap()
        let field = app.textViews.firstMatch.waitForExistence(timeout: 5) ? app.textViews.firstMatch : app.textFields.firstMatch
        shot("2 new job")
        field.tap()
        field.typeText("Fix the bug in hello.py with the edit tool, then run: python3 -c \"import hello; print(hello.greet('Ann'))\"")
        app.buttons["Send"].tap()

        let approve = app.buttons["Approve"]
        for i in 1...6 {
            guard approve.waitForExistence(timeout: 150) else { break }
            shot("3 ask \(i)")
            if i == 1 {  // the phone goes away and comes back
                XCUIDevice.shared.press(.home)
                sleep(3)
                app.activate()
                XCTAssertTrue(approve.waitForExistence(timeout: 20))
            }
            for _ in 0..<20 where !approve.isEnabled { usleep(300_000) }
            approve.tap()
            sleep(4)
            shot("4 after \(i)")
            if app.staticTexts["Working…"].exists == false && !approve.exists { break }
        }
        XCTAssertTrue(app.buttons["Voice mode"].waitForExistence(timeout: 120))
        sleep(3)
        shot("5 done")
        app.navigationBars.buttons.firstMatch.tap()
        sleep(2)
        shot("6 list after")
    }

    /// `phone_server.py job`, with a finger on the simulator's Face ID (`LOCK_PAIRING_LINK`): locked each time it is left.
    @MainActor
    func testTheLock() throws {
        guard let link = ProcessInfo.processInfo.environment["LOCK_PAIRING_LINK"] else { throw XCTSkip("no Mac to talk to") }
        continueAfterFailure = false
        let app = XCUIApplication()
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            (a.name, a.lifetime) = (name, .keepAlways)
            add(a)
        }
        app.launchEnvironment["APP_PAIRING_LINK"] = link
        app.launchArguments = ["-tab", "mac", "-server", "example.invalid"]
        app.launch()
        XCTAssertTrue(app.buttons["New job"].waitForExistence(timeout: 20))
        app.buttons["New job"].tap()
        let field = app.textViews.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("half a thought")
        shot("lock 1 open")
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for name in ["Allow", "OK"] where system.buttons[name].waitForExistence(timeout: 2) { system.buttons[name].tap() }
        shot("lock 2 back")
        // Whoever runs this shows the face after about 15 seconds.
        print("LOCK SEEN")
        XCTAssertTrue(app.staticTexts["My Mac is locked"].waitForExistence(timeout: 5))
        // XCTest still lists what is behind it, and it cannot be used.
        XCTAssertFalse(app.textViews.firstMatch.isEnabled)
        XCTAssertFalse(app.buttons["Send"].isEnabled)
        for _ in 0..<60 where app.staticTexts["My Mac is locked"].exists { sleep(1) }
        XCTAssertFalse(app.staticTexts["My Mac is locked"].exists)
        XCTAssertTrue(app.textViews.firstMatch.isEnabled)
        shot("lock 3 unlocked")
        XCTAssertEqual(app.textViews.firstMatch.value as? String, "half a thought")
        app.navigationBars.buttons.firstMatch.tap()  // the keyboard is over the tabs
        sleep(1)
        app.buttons["Chat"].firstMatch.tap()
        app.buttons["My Mac"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["My Mac is locked"].waitForExistence(timeout: 5))
        shot("lock 4 from the chat")
    }

    /// `phone_server.py job`: approved as a whole, and asked all the same before it deletes.
    @MainActor
    func testAJobApprovedAsAWhole() throws {
        guard let link = ProcessInfo.processInfo.environment["JOB_PAIRING_LINK"] else { throw XCTSkip("no Mac to talk to") }
        continueAfterFailure = false
        let app = XCUIApplication()
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: app.screenshot())
            (a.name, a.lifetime) = (name, .keepAlways)
            add(a)
        }
        app.launchEnvironment["APP_PAIRING_LINK"] = link
        app.launchArguments = ["-tab", "mac", "-server", "example.invalid"]
        app.launch()
        XCTAssertTrue(app.buttons["New job"].waitForExistence(timeout: 20))
        app.buttons["New job"].tap()
        let field = app.textViews.firstMatch.waitForExistence(timeout: 5) ? app.textViews.firstMatch : app.textFields.firstMatch
        field.tap()
        field.typeText("Build it")
        app.buttons["Send"].tap()
        let job = app.buttons["Approve for this job"]
        XCTAssertTrue(job.waitForExistence(timeout: 20))
        sleep(1)
        shot("ask")
        job.tap()
        XCTAssertTrue(app.staticTexts["rm -rf build"].waitForExistence(timeout: 30))
        sleep(1)
        shot("still asks")
        XCTAssertFalse(job.exists)
        app.buttons["Refuse"].tap()
        XCTAssertTrue(app.buttons["Voice mode"].waitForExistence(timeout: 20))
        shot("done")
    }

    /// `phone_server.py job` again: turned on in one job, and still on in the next.
    @MainActor
    func testAutoApprove() throws {
        guard let link = ProcessInfo.processInfo.environment["AUTO_PAIRING_LINK"] else { throw XCTSkip("no Mac to talk to") }
        continueAfterFailure = false
        let app = XCUIApplication()
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: app.screenshot())
            (a.name, a.lifetime) = (name, .keepAlways)
            add(a)
        }
        app.launchEnvironment["APP_PAIRING_LINK"] = link
        app.launchArguments = ["-tab", "mac", "-server", "example.invalid"]
        app.launch()
        for job in 1...2 {
            XCTAssertTrue(app.buttons["New job"].waitForExistence(timeout: 20))
            app.buttons["New job"].tap()
            let field = app.textViews.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            if job == 2 { shot("2 next") }
            field.tap()
            field.typeText("Build it")
            app.buttons["Send"].tap()
            if job == 1 {
                let auto = app.buttons["Auto-approve every job…"]
                XCTAssertTrue(auto.waitForExistence(timeout: 20))
                sleep(1)
                shot("1 offer")
                auto.tap()
                // The first time, iOS asks whether the app may use Face ID.
                let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
                for name in ["Allow", "OK"] where system.buttons[name].waitForExistence(timeout: 2) { system.buttons[name].tap() }
            }
            XCTAssertTrue(app.staticTexts["rm -rf build"].waitForExistence(timeout: 30))
            sleep(1)
            shot("\(job) still asks")
            app.buttons["Refuse"].tap()
            XCTAssertTrue(app.buttons["Voice mode"].waitForExistence(timeout: 20))
            if job == 1 { app.navigationBars.buttons.firstMatch.tap() }
        }
        app.navigationBars.buttons["Auto-approve is on"].tap()
        sleep(1)
        shot("3 menu")
        app.switches.firstMatch.exists ? app.switches.firstMatch.tap() : app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Auto-approve'")).allElementsBoundByIndex.last!.tap()
        sleep(1)
        XCTAssertTrue(app.navigationBars.buttons["Auto-approve is off"].waitForExistence(timeout: 5))
        shot("4 off")
    }

    /// `phone_server.py real`: one picture pasted and one from the library, then sent without a word.
    @MainActor
    func testPictures() throws {
        guard let link = ProcessInfo.processInfo.environment["PICTURE_PAIRING_LINK"] else { throw XCTSkip("no Mac to talk to") }
        continueAfterFailure = false
        let app = XCUIApplication()
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: app.screenshot())
            (a.name, a.lifetime) = (name, .keepAlways)
            add(a)
        }
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: .init(width: 700, height: 300)).image {
            UIColor.white.setFill()
            $0.fill(.init(x: 0, y: 0, width: 700, height: 300))
            ("PURPLE 4817" as NSString).draw(at: .init(x: 40, y: 100), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 90)])
        }
        app.launchEnvironment["APP_PAIRING_LINK"] = link
        app.launchArguments = ["-tab", "mac", "-server", "example.invalid"]
        app.launch()
        XCTAssertTrue(app.buttons["New job"].waitForExistence(timeout: 20))
        app.buttons["New job"].tap()
        let field = app.textViews.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.press(forDuration: 1.2)
        let item = app.menuItems["Paste"].waitForExistence(timeout: 2) ? app.menuItems["Paste"] : app.buttons["Paste"]
        item.tap()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Paste"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        XCTAssertTrue(app.buttons["Remove picture"].waitForExistence(timeout: 5))
        shot("1 pasted")

        app.buttons["Add a picture"].tap()
        let photo = app.scrollViews.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 20))
        sleep(1)
        photo.tap()
        let done = app.buttons["Add"].exists ? app.buttons["Add"] : app.buttons["Done"]
        done.tap()
        for _ in 0..<20 where app.buttons.matching(identifier: "Remove picture").count < 2 { usleep(500_000) }
        XCTAssertEqual(app.buttons.matching(identifier: "Remove picture").count, 2)
        shot("2 both")
        app.buttons.matching(identifier: "Remove picture").element(boundBy: 1).tap()

        field.tap()
        field.typeText("Do not use any tool. Write out the word and number in this picture.")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.images["Picture"].waitForExistence(timeout: 20))
        shot("3 sent")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '4817'")).firstMatch.waitForExistence(timeout: 240))
        shot("4 read")
    }
}
