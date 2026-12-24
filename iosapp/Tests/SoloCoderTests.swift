import XCTest
@testable import SoloCoder

final class SoloCoderTests: XCTestCase {
    func testAddresses() {
        for typed in ["me.a.pinggy.link", "https://me.a.pinggy.link/", " https://me.a.pinggy.link/v1 "] {
            XCTAssertEqual(ServerSettings.base(typed)?.absoluteString, "https://me.a.pinggy.link/v1")
        }
        XCTAssertEqual(ServerSettings.base("http://10.0.0.2:8150")?.absoluteString, "http://10.0.0.2:8150/v1")
        XCTAssertNil(ServerSettings.base(" "))
        XCTAssertNil(ServerSettings.base("ftp://me"))
    }

    func testStreamLines() throws {
        XCTAssertEqual(try ServerClient.events(": keep-alive"), [.waiting])
        XCTAssertEqual(try ServerClient.events(#"data: {"choices":[{"delta":{"reasoning_content":"hm"}}]}"#), [.thinking("hm")])
        XCTAssertEqual(try ServerClient.events(#"data: {"choices":[{"delta":{"content":"你好"},"finish_reason":null}]}"#), [.text("你好")])
        XCTAssertEqual(try ServerClient.events(#"data: {"choices":[{"delta":{},"finish_reason":"length"}]}"#), [.cutShort])
        XCTAssertEqual(try ServerClient.events(#"data: {"choices":[],"usage":{}}"#), [])
        XCTAssertThrowsError(try ServerClient.events(#"data: {"error":{"message":"out of memory"}}"#)) {
            XCTAssertEqual($0.localizedDescription, "out of memory")
        }
    }

    func testModelsWithAndWithoutBasaltsFields() throws {
        let basalt = #"{"id":"a","status":{"value":"loaded"},"architecture":{"input_modalities":["text","image"]},"reasoning":{"supported_efforts":["low"]}}"#
        XCTAssertEqual(try JSONDecoder().decode(Model.self, from: Data(basalt.utf8)), Model(id: "a", takesImages: true, loaded: true, efforts: ["low"]))
        XCTAssertEqual(try JSONDecoder().decode(Model.self, from: Data(#"{"id":"b"}"#.utf8)), Model(id: "b"))
    }

    func testErrorsSayWhatIsWrong() {
        func check(_ code: Int, _ body: String) throws {
            try ServerClient.check(HTTPURLResponse(url: URL(string: "https://a")!, statusCode: code, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        XCTAssertNoThrow(try check(200, ""))
        XCTAssertThrowsError(try check(401, "")) { XCTAssertEqual($0 as? ServerError, .refused) }
        XCTAssertThrowsError(try check(502, "<html>")) { XCTAssertEqual($0 as? ServerError, .tunnelDown) }
        XCTAssertThrowsError(try check(400, #"{"error":{"message":"too long"}}"#)) { XCTAssertEqual($0.localizedDescription, "too long") }
    }

    func testBodyCarriesPictures() throws {
        let body = try ServerClient.body(model: "m", effort: "low", messages: [Message(role: .user, text: "what?", images: [Data([1, 2, 3])])])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["reasoning_effort"] as? String, "low")
        let parts = try XCTUnwrap((json["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["image_url", "text"])
    }

    func testMarkdown() {
        XCTAssertEqual(Block.parse("# Hi\ntext\nmore\n\n- a\n  - b\n2. c\n```swift\nlet x = 1\n\n# no\n```\n> q"), [
            .heading(1, "Hi"), .text("text\nmore"), .item("•", "a", 0), .item("•", "b", 1), .item("2.", "c", 0),
            .code("swift", "let x = 1\n\n# no"), .quote("q"),
        ])
        XCTAssertEqual(Block.parse("```\nhalf"), [.code("", "half")])
    }

    @MainActor func testConversationsAreKept() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let old = ServerSettings.address
        defer { ServerSettings.address = old }
        ServerSettings.address = ""
        let store = Store(folder: folder)
        store.send("hello", images: [])
        while store.answering != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.conversation?.messages.last?.problem, ServerError.notSetUp.localizedDescription)
        let again = Store(folder: folder)
        XCTAssertEqual(again.conversations.map(\.title), ["hello"])
        again.delete(again.conversations[0].id)
        XCTAssertTrue(Store(folder: folder).conversations.isEmpty)
    }

    /// A chat with a real server, when `TEST_RUNNER_SOLOCODER_URL` and `TEST_RUNNER_SOLOCODER_KEY`
    /// are set. It goes through the app's own settings, and leaves them and the chat in place.
    @MainActor func testLiveServer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SOLOCODER_URL"], let key = env["SOLOCODER_KEY"] else { throw XCTSkip("no server given") }
        ServerSettings.address = url
        ServerSettings.key = "wrong"
        let store = Store()
        await store.refreshModels()
        XCTAssertEqual(store.modelsProblem, ServerError.refused.localizedDescription)
        ServerSettings.key = key
        await store.refreshModels()
        XCTAssertNil(store.modelsProblem)
        XCTAssertFalse(store.models.isEmpty)
        if let model = env["SOLOCODER_MODEL"] { store.model = model }
        func finished() async throws { while store.answering != nil { try await Task.sleep(for: .milliseconds(100)) } }

        store.send("用 Swift 写一个判断回文的函数，然后用两点说明它的原理。", images: [])
        try await finished()
        let answer = try XCTUnwrap(store.conversation?.messages.last)
        XCTAssertNil(answer.problem)
        XCTAssertTrue(answer.text.contains("```"), answer.text)

        store.send("我刚才让你写什么函数？只用一句话回答。", images: [])
        try await finished()
        XCTAssertTrue(store.conversation?.messages.last?.text.contains("回文") ?? false, "it remembers the conversation")

        store.newChat()
        if store.chosen?.takesImages == true {
            let red = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200)).jpegData(withCompressionQuality: 0.8) {
                UIColor.red.setFill()
                $0.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            }
            store.send("What colour is this picture? One word.", images: [red])
            try await finished()
            XCTAssertTrue(store.conversation?.messages.last?.text.lowercased().contains("red") ?? false, "it sees the picture")
        }
        store.newChat()
        store.send("Count slowly from 1 to 500, one number a line.", images: [])
        while store.conversation?.messages.last?.text.isEmpty != false, store.answering != nil { try await Task.sleep(for: .milliseconds(50)) }
        store.stop()
        try await finished()
        XCTAssertEqual(store.conversation?.messages.last?.problem, "Stopped.")
        store.delete(try XCTUnwrap(store.current))
    }
}
