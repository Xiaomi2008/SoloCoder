import XCTest
@testable import SoloCoder

final class VoiceTests: XCTestCase {
    func testSpeechServerAddresses() {
        for typed in ["box", " box:8160 ", "http://box:8160", "ws://box"] {
            XCTAssertEqual(SpeechServer.url(typed, "/v1/tts")?.absoluteString, "ws://box:8160/v1/tts")
        }
        XCTAssertEqual(SpeechServer.url("https://box.example", "/v1/status", socket: false)?.absoluteString, "https://box.example/v1/status")
        XCTAssertNil(SpeechServer.url(" ", "/"))
    }

    func testLiveModeIsBesideTheSpeechServer() {
        XCTAssertEqual(SpeechServer.live("box")?.absoluteString, "ws://box:8170/v1/live")
        XCTAssertEqual(SpeechServer.live("http://box:9000")?.absoluteString, "ws://box:9010/v1/live")
        XCTAssertNil(SpeechServer.live(""))
    }

    func testLiveModeHearsSilenceAndNotNothing() {
        let mic = LiveMic(), sound = Data([1, 2, 3, 4])
        XCTAssertEqual(mic.passes(sound), sound)
        mic.speaking = true
        XCTAssertEqual(mic.passes(sound), sound)
        mic.listensWhileSpeaking = false
        XCTAssertEqual(mic.passes(sound), Data(count: 4))
        mic.speaking = false
        XCTAssertEqual(mic.passes(sound), sound)
        mic.muted = true
        XCTAssertEqual(mic.passes(sound), Data(count: 4))
    }

    @MainActor func testWhatLiveModeSaysOfAnAnswer() {
        XCTAssertEqual(LiveTalk.report(Message(role: .assistant, text: "It is 58 degrees.\n\nRain tonight. ")), "It is 58 degrees. Rain tonight.")
        XCTAssertNil(LiveTalk.report(Message(role: .assistant, text: "It", problem: "Stopped.")))
        XCTAssertEqual(LiveTalk.report(Message(role: .assistant, text: "", problem: "No server")), "That did not work. The reason is in the chat.")
    }

    @MainActor func testWhoWorksForLiveMode() {
        let big = Model(id: "Big", loaded: true), small = Model(id: "Qwen4-35B-A3B")
        XCTAssertEqual(LiveTalk.worker(of: [big, small], chosen: "Big"), small.id)
        XCTAssertEqual(LiveTalk.worker(of: [Model(id: "Other"), big], chosen: "Other"), "Big")
        XCTAssertEqual(LiveTalk.worker(of: [], chosen: "Other"), "Other")
    }

    func testTheCameraThatIsOffIsAPicture() {
        XCTAssertEqual(UIImage(data: LiveCamera.off)?.size.width, 640)
    }

    func testWhatIsSpokenOfARun() {
        XCTAssertEqual(SpokenReply(["type": "run_started"]), .started)
        XCTAssertEqual(SpokenReply(["type": "message_delta", "delta": "hi"]), .text("hi"))
        XCTAssertEqual(SpokenReply(["type": "run_cancelled"]), .ended)
        XCTAssertNil(SpokenReply(["type": "reasoning_delta", "delta": "hm"]))
    }

    func testTheVoiceNoteGoesFirst() throws {
        let body = try ServerClient.body(model: "m", effort: nil, messages: [Message(role: .user, text: "hi")], system: "Speak.")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? JSON)
        XCTAssertEqual((json["messages"] as? [JSON])?.compactMap { $0["role"] as? String }, ["system", "user"])
    }

    /// A recording through a real speech server and model: a story, talked over by a question.
    @MainActor func testTalkingAndInterrupting() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let box = env["VOICE_HOST"], let keyFile = env["VOICE_KEY_FILE"], env["VOICE_RECORDING"] != nil else {
            throw XCTSkip("needs a speech server")
        }
        let old = (ServerSettings.address, ServerSettings.key, SpeechServer.address)
        defer { (ServerSettings.address, ServerSettings.key, SpeechServer.address) = old }
        ServerSettings.key = try String(contentsOfFile: keyFile, encoding: .utf8)
        ServerSettings.address = "http://\(box):8150"
        SpeechServer.address = box
        let wrong = await SpeechServer.check(box)
        XCTAssertNil(wrong)

        let store = Store(folder: .temporaryDirectory.appending(path: UUID().uuidString)), voice = VoiceMode()
        await store.refreshModels()
        if let model = env["VOICE_MODEL"] { store.model = model }
        store.newChat()
        store.onReply = { voice.observe($0) }
        voice.start("chat", send: { store.say($0) }, cancel: { store.stop() }, said: { store.said })
        var phases: [VoiceMode.Phase] = []
        let start = Date()
        while Date().timeIntervalSince(start) < 90 {
            if phases.last != voice.phase { phases.append(voice.phase); print("VOICE", Int(Date().timeIntervalSince(start) * 1000), voice.phase) }
            let asked = store.conversation?.messages.filter { $0.role == .user }.count ?? 0
            if voice.phase == .off || asked >= 2 && voice.phase == .listening && store.answering == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        for m in store.conversation?.messages ?? [] { print("VOICE", m.role, m.text.prefix(160), "|", m.problem ?? "") }
        print("VOICE problem", voice.problem ?? "none")
        voice.stop()
        let messages = store.conversation?.messages ?? []
        XCTAssertEqual(messages.map(\.role), [.user, .assistant, .user, .assistant])
        guard messages.count == 4 else { return }
        XCTAssertTrue(messages[0].text.localizedCaseInsensitiveContains("fox"))
        XCTAssertEqual(messages[2].text.localizedCaseInsensitiveContains("capital"), true)
        XCTAssertTrue(messages[3].text.contains("Paris"))
        XCTAssertTrue(phases.contains(.speaking))
    }
}
