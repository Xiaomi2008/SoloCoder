import XCTest

/// Pasting into the message box, wherever on it the finger lands.
final class PasteUITests: XCTestCase {
    /// Presses the box at a height from 0 (top) to 1, and taps Paste.
    @MainActor private func paste(at height: CGFloat, focused: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-server", "http://example.invalid", "-tab", "chat"]
        app.launch()
        let field = app.textViews["Message"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        if focused { field.tap(); sleep(1) }
        field.coordinate(withNormalizedOffset: .init(dx: 0.3, dy: height)).press(forDuration: 1.2)
        let item = app.menuItems["Paste"].waitForExistence(timeout: 2) ? app.menuItems["Paste"] : app.buttons["Paste"]
        XCTAssertTrue(item.waitForExistence(timeout: 2), "no Paste at \(height), focused \(focused)")
        if item.exists { item.tap() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Paste"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        return app
    }

    @MainActor private func keep(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        (a.name, a.lifetime) = (name, .keepAlways)
        add(a)
    }

    @MainActor func testText() {
        for focused in [false, true] {
            for height in [0.08, 0.5, 0.92] {
                UIPasteboard.general.string = "pasted words\nand 中文"
                let app = paste(at: height, focused: focused)
                XCTAssertTrue(app.buttons["Send"].waitForExistence(timeout: 3))
                XCTAssertEqual(app.textViews["Message"].value as? String, "pasted words\nand 中文")
                keep(app, "text")
            }
        }
        UIPasteboard.general.string = (1...30).map { "line \($0)" }.joined(separator: "\n")
        let app = paste(at: 0.5, focused: true)
        XCTAssertTrue(app.buttons["Send"].waitForExistence(timeout: 3))
        XCTAssertLessThan(app.textViews["Message"].frame.height, 220)
        keep(app, "long")
    }

    /// No server here, so no model that reads pictures: it says so instead of doing nothing.
    @MainActor func testAPictureTheModelCannotRead() {
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: .init(width: 80, height: 80)).image {
            UIColor.red.setFill()
            $0.fill(.init(x: 0, y: 0, width: 80, height: 80))
        }
        let app = paste(at: 0.5, focused: true)
        XCTAssertTrue(app.staticTexts["This model can't read pictures. Choose another one at the top."].waitForExistence(timeout: 3))
        keep(app, "picture refused")
    }

    @MainActor func testAPicture() throws {
        guard let server = ProcessInfo.processInfo.environment["PICTURE_SERVER"] else { throw XCTSkip("needs a server with a model that reads pictures") }
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: .init(width: 80, height: 80)).image {
            UIColor.red.setFill()
            $0.fill(.init(x: 0, y: 0, width: 80, height: 80))
        }
        let app = XCUIApplication()
        app.launchArguments = ["-server", server, "-tab", "chat", "-model", "eyes"]
        app.launch()
        XCTAssertTrue(app.buttons["Add a picture"].waitForExistence(timeout: 10))
        app.textViews["Message"].press(forDuration: 1.2)
        let item = app.menuItems["Paste"].waitForExistence(timeout: 2) ? app.menuItems["Paste"] : app.buttons["Paste"]
        item.tap()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Paste"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        XCTAssertTrue(app.buttons["Remove picture"].waitForExistence(timeout: 3))
        keep(app, "picture")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["I see it"].waitForExistence(timeout: 10))
        keep(app, "picture sent")
    }
}
