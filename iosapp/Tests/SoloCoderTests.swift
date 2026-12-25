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

    func testToolCallsInTheStream() throws {
        XCTAssertEqual(try ServerClient.events(#"data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"a","function":{"name":"web_search","arguments":"{\"q"}}]}}]}"#),
                       [.call(index: 1, id: "a", name: "web_search", arguments: "{\"q")])
        XCTAssertEqual(try ServerClient.events(#"data: {"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"\"}"}}]},"finish_reason":"tool_calls"}]}"#),
                       [.call(index: 1, id: nil, name: nil, arguments: "\"}")])
    }

    func testBodyCarriesToolResults() throws {
        let long = String(repeating: "x", count: 5_000)
        let call = ToolCall(id: "c", name: "web_search", arguments: #"{"query":"q"}"#, result: long)
        let question = Message(role: .user, text: "q")
        let answer = Message(role: .assistant, text: "a", rounds: [ToolRound(text: "", calls: [call])])
        func sent(_ messages: [Message]) throws -> [[String: Any]] {
            let body = try ServerClient.body(model: "m", effort: nil, messages: messages, tools: WebTools.specs)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual((json["tools"] as? [Any])?.count, 2)
            return try XCTUnwrap(json["messages"] as? [[String: Any]])
        }
        let now = try sent([question, answer])
        XCTAssertEqual(now.map { $0["role"] as? String }, ["user", "assistant", "tool"])
        XCTAssertEqual(now[2]["content"] as? String, long)
        let later = try sent([question, answer, question])
        XCTAssertEqual(later.map { $0["role"] as? String }, ["user", "assistant", "tool", "assistant", "user"])
        XCTAssertLessThan((later[2]["content"] as? String ?? long).count, 1_600)
    }

    func testChatsKeptBeforeWebSearchStillOpen() throws {
        let old = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","role":"assistant","text":"hi","thinking":"","images":[]}"#
        XCTAssertNil(try JSONDecoder().decode(Message.self, from: Data(old.utf8)).rounds)
    }

    /// With `TEST_RUNNER_TAVILY_KEY` too: the model searches, answers, and is asked about it.
    @MainActor func testLiveWebSearch() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SOLOCODER_URL"], let key = env["SOLOCODER_KEY"], let tavily = env["TAVILY_KEY"] else { throw XCTSkip("no server and key given") }
        (ServerSettings.address, ServerSettings.key, Keychain.tavily.value) = (url, key, tavily)
        let store = Store()
        await store.refreshModels()
        XCTAssertNil(store.modelsProblem)
        for model in (env["SOLOCODER_MODELS"] ?? store.model).split(separator: ",").map(String.init) {
            store.model = model
            store.newChat()
            for text in ["Search the web for the latest stable Python release, open one of the pages you find, then tell me the version.",
                         "Which site did you read that on? One line."] {
                store.send(text, images: [])
                while store.answering != nil { try await Task.sleep(for: .milliseconds(100)) }
                let answer = try XCTUnwrap(store.conversation?.messages.last)
                print("WEB", model, "|", (answer.rounds ?? []).flatMap(\.calls).map { "\($0.name) \($0.arguments) -> \($0.result?.count ?? -1) \($0.result?.prefix(60) ?? "")" }, "|", answer.problem ?? "ok", "|", answer.text)
                XCTAssertNil(answer.problem)
                XCTAssertFalse(answer.text.isEmpty)
            }
            XCTAssertFalse(store.conversation?.messages[1].rounds?.isEmpty ?? true, "\(model) did not search")
        }
        Keychain.tavily.value = "wrong"
        let refused = try await WebTools(key: "wrong").run(ToolCall(id: "", name: "web_search", arguments: #"{"query":"a"}"#))
        XCTAssertTrue(refused.contains("refused the key"), refused)
        Keychain.tavily.value = ""
        XCTAssertNil(WebTools.current())
    }

    func testMarkdown() {
        XCTAssertEqual(Block.parse("# Hi\ntext\nmore\n\n- a\n  - b\n2. c\n```swift\nlet x = 1\n\n# no\n```\n> q"), [
            .heading(1, "Hi"), .text("text\nmore"), .item("•", "a", 0), .item("•", "b", 1), .item("2.", "c", 0),
            .code("swift", "let x = 1\n\n# no"), .quote("q"),
        ])
        XCTAssertEqual(Block.parse("```\nhalf"), [.code("", "half")])
    }

    func testTables() {
        XCTAssertEqual(Block.parse("Here:\n| A | B |\n|:--|--:|\n| 1 | x \\| y |\n| 2 |\nafter"), [
            .text("Here:"), .table([["A", "B"], ["1", "x | y"], ["2", ""]], [.leading, .trailing]), .text("after"),
        ])
        XCTAssertEqual(Block.parse("a | b\n--- | :-:\nc<br>d | e"), [.table([["a", "b"], ["c\nd", "e"]], [.leading, .center])])
        XCTAssertEqual(Block.parse("this | that\nor"), [.text("this | that\nor")])
        XCTAssertEqual(Block.parse("```\n| a |\n|---|\n```"), [.code("", "| a |\n|---|")])
        XCTAssertEqual(TableLayout.widths([50, 60], available: 300), [50, 60])
        XCTAssertEqual(TableLayout.widths([50, 250, 250], available: 350), [50, 150, 150])
        XCTAssertEqual(TableLayout.widths([200, 200, 200, 200, 200], available: 350), [180, 180, 180, 180, 180])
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
