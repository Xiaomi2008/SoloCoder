import XCTest
@testable import SoloCoder

/// The iPhone's side of the watch app.
final class WatchTests: XCTestCase {
    func testAPageIsCutToFit() {
        let lines = (0..<40).map { WatchPage.Line(id: "\($0)", kind: .answer, text: String(repeating: "字", count: 5_000)) }
        let fit = WatchPage.fit(lines)
        XCTAssertEqual(fit.map(\.id), ["38", "39"])
        XCTAssertTrue(fit[1].text.hasSuffix("The rest is on your iPhone."))
        XCTAssertLessThan(WatchPage(lines: fit).encoded().count, WatchPage.room)
        XCTAssertEqual(WatchPage.fit([lines[0]], bytes: 10).count, 1)
    }

    @MainActor func testTheWholeOfAnAskIsPassedOn() throws {
        let ask = try XCTUnwrap(Ask(["request_id": "a", "run_id": "r", "tool_name": "bash", "arguments": ["command": "ls\u{202E}", "timeout": 5]]))
        let shown = WatchRelay.ask(ask, folder: "/p")
        XCTAssertEqual(shown.parts.map(\.text), ["ls⟨U+202E⟩", "5", "/p"])
        XCTAssertTrue(shown.locked)
    }

    @MainActor
    func testUnchangedPagesAreNotSentAgain() async throws {
        let relay = WatchRelay(store: Store(folder: .temporaryDirectory.appending(path: UUID().uuidString)), mac: MacStore(mac: nil))
        func ask(_ have: String?) async throws -> Data {
            await relay.reply(to: try JSONEncoder().encode(WatchRequest(place: .home, have: have)))
        }
        let first = try await ask(nil)
        XCTAssertEqual(try JSONDecoder().decode(WatchPage.self, from: first).macNote, "Pair your Mac in SoloCoder on the iPhone.")
        let again = try await ask(WatchPage.mark(first))
        XCTAssertTrue(again.isEmpty)
        let nonsense = await relay.reply(to: Data("?".utf8))
        XCTAssertNotNil(try JSONDecoder().decode(WatchPage.self, from: nonsense).problem)
    }

    func testSoundSurvivesTheTrip() {
        var pcm = Data()
        let samples: [Int16] = [0, 1, -1, 100, -100, 1_000, -5_000, 20_000, .max, .min]
        for s in samples { withUnsafeBytes(of: s.littleEndian) { pcm.append(contentsOf: $0) } }
        let back = MuLaw.decode(MuLaw.encode(pcm))
        XCTAssertEqual(back.count, pcm.count)
        for (i, s) in samples.enumerated() {
            let got = Int(back.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i * 2, as: Int16.self) })
            XCTAssertLessThanOrEqual(abs(got - Int(s)), max(8, abs(Int(s)) / 16), "\(s) came back as \(got)")
        }
    }

    /// Recordings through a real speech server, as the watch sends them, and a real model for the first.
    @MainActor func testTalkingOnTheWatch() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let box = env["VOICE_HOST"], let keyFile = env["VOICE_KEY_FILE"], let folder = env["TALK_FOLDER"] else { throw XCTSkip("needs a speech server") }
        let old = (ServerSettings.address, ServerSettings.key, SpeechServer.address)
        defer { (ServerSettings.address, ServerSettings.key, SpeechServer.address) = old }
        ServerSettings.key = try String(contentsOfFile: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        ServerSettings.address = env["TALK_MODELS"] ?? "http://\(box):8150"
        SpeechServer.address = box
        /// `tap`: the person taps Send as the recording ends, and does not wait to be heard out.
        func talk(_ relay: WatchRelay, _ name: String, tap: Bool) async throws -> (page: WatchPage, partials: [String], again: WatchPage) {
            let pcm = try Data(contentsOf: URL(filePath: folder).appending(path: name + ".pcm"))
            let id = UUID()
            var partials: [String] = [], at = 0
            for part in 0..<100 {
                try await Task.sleep(for: .milliseconds(300))
                let end = min(at + 9_600, pcm.count)
                let audio = at < pcm.count ? pcm.subdata(in: at..<end) : Data(count: 9_600)
                at += 9_600
                let request = WatchRequest(place: .chat(nil), sound: .init(id: id, part: part, audio: MuLaw.encode(audio), last: tap && at >= pcm.count || part == 99))
                let page = try JSONDecoder().decode(WatchPage.self, from: await relay.reply(to: JSONEncoder().encode(request)))
                if let heard = page.heard { if heard != partials.last { partials.append(heard) }; continue }
                let again = try JSONDecoder().decode(WatchPage.self, from: await relay.reply(to: JSONEncoder().encode(request)))
                return (page, partials, again)
            }
            throw VoiceError.said("never ended")
        }
        for (name, tap) in [("zh", false), ("mixed", false), ("en", true), ("silence", true)] {
            let store = Store(folder: .temporaryDirectory.appending(path: UUID().uuidString))
            await store.refreshModels()
            if let model = env["VOICE_MODEL"] { store.model = model }
            let relay = WatchRelay(store: store, mac: MacStore(mac: nil))
            let (page, partials, _) = try await talk(relay, name, tap: tap)
            print("TALK", name, "|", page.lines.first?.text ?? "-", "|", page.problem ?? "ok", "|", partials.count, "partials")
            if name == "silence" { XCTAssertEqual(page.problem, "I did not hear any words."); XCTAssertTrue(store.conversations.isEmpty); continue }
            XCTAssertNil(page.problem)
            XCTAssertFalse(partials.isEmpty)
            XCTAssertEqual(store.conversations.count, 1)
            XCTAssertEqual(store.conversations.first?.messages.filter { $0.role == .user }.count, 1)
            let said = page.lines.first?.text ?? ""
            switch name {
            case "zh": XCTAssertTrue(said.contains("法国") && said.contains("首都"), said)
            case "mixed": XCTAssertTrue(said.contains("运行") && said.localizedCaseInsensitiveContains("test"), said)
            default: XCTAssertTrue(said.localizedCaseInsensitiveContains("capital of France"), said)
            }
            for _ in 0..<600 where store.answering != nil { try await Task.sleep(for: .milliseconds(100)) }
            print("TALK answer", store.conversations.first?.messages.last?.text.prefix(200) ?? "-", store.conversations.first?.messages.last?.problem ?? "")
        }
    }

    /// An answer read by a real speech server, a stretch at a time, as the watch fetches it.
    @MainActor func testReadingOnTheWatch() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let box = env["VOICE_HOST"], let keyFile = env["VOICE_KEY_FILE"], let folder = env["TALK_FOLDER"] else { throw XCTSkip("needs a speech server") }
        let old = (ServerSettings.key, SpeechServer.address)
        defer { (ServerSettings.key, SpeechServer.address) = old }
        ServerSettings.key = try String(contentsOfFile: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        SpeechServer.address = box
        let relay = WatchRelay(store: Store(folder: .temporaryDirectory.appending(path: UUID().uuidString)), mac: MacStore(mac: nil))
        func next(_ speak: WatchRequest.Speak) async throws -> WatchSound {
            let data = await relay.reply(to: try JSONEncoder().encode(WatchRequest(place: .home, speak: speak)))
            return try XCTUnwrap(WatchSound(data))
        }
        let id = UUID(), text = "测试已经**全部通过**了。我改了 `server.py`，现在可以正常运行。\n\n- 第一步，更新配置\n- 第二步，重新启动\n\nAll the tests are green now."
        var sound = Data(), stretches = 0
        let start = Date()
        while true {
            let got = try await next(.init(id: id, text: sound.isEmpty ? text : "", from: sound.count))
            if got.state == .failed { return XCTFail(String(decoding: got.body, as: UTF8.self)) }
            if stretches == 0 { print("READ first after", Int(Date().timeIntervalSince(start) * 1000), "ms,", got.body.count, "bytes") }
            if stretches == 1 { let same = try await next(.init(id: id, text: "", from: sound.count)); XCTAssertEqual(same.body.prefix(got.body.count), got.body.prefix(same.body.count)) }
            sound += got.body
            stretches += 1
            XCTAssertLessThan(got.encoded().count, WatchPage.room)
            if got.state == .done { break }
        }
        print("READ", stretches, "stretches,", Double(sound.count) / 24_000, "s of sound in", Date().timeIntervalSince(start), "s")
        XCTAssertGreaterThan(sound.count, 24_000 * 5)
        try MuLaw.decode(sound).write(to: URL(filePath: folder).appending(path: "read.pcm"))
        let lost = try await next(.init(id: UUID(), text: "", from: 5))
        XCTAssertEqual(lost.state, .failed)
        SpeechServer.address = ""
        let none = try await next(.init(id: UUID(), text: text, from: 0))
        XCTAssertEqual(none.state, .failed)
    }

    /// Against `tests/phone_server.py`, as the watch would.
    @MainActor
    func testAWholeJobFromTheWatch() async throws {
        guard let link = ProcessInfo.processInfo.environment["WATCH_PAIRING_LINK"] else { throw XCTSkip("no Mac to talk to") }
        let mac = MacStore(mac: nil)
        defer { mac.forget() }
        mac.confirm = { _ in XCTFail("the watch checks, not the phone"); return false }
        try await mac.pair(XCTUnwrap(PairingCode(link)))
        let relay = WatchRelay(store: Store(folder: .temporaryDirectory.appending(path: UUID().uuidString)), mac: mac)
        var page = await relay.answer(WatchRequest(place: .job(nil), fresh: true))
        XCTAssertEqual(page.folders.map(\.name), ["demo-project"])
        page = await relay.answer(WatchRequest(place: .job(nil), act: .send("Run the tests")))
        XCTAssertNil(page.problem)
        let place = page.place
        XCTAssertNotEqual(place, .job(nil))
        func until(_ what: String, _ done: (WatchPage) -> Bool) async throws {
            for _ in 0..<100 where !done(page) {
                try await Task.sleep(for: .milliseconds(100))
                page = await relay.answer(WatchRequest(place: place))
            }
            XCTAssertTrue(done(page), what)
        }
        try await until("asks") { $0.ask != nil }
        XCTAssertEqual(page.ask?.parts.first?.text, "make test")
        // iOS lets go of the connection between two looks.
        mac.disconnect()
        page = await relay.answer(WatchRequest(place: place, fresh: true))
        try await until("asks again") { $0.ask != nil }
        let id = try XCTUnwrap(page.ask?.id)
        page = await relay.answer(WatchRequest(place: place, act: .answer(id: id, yes: true)))
        try await until("done") { $0.working == nil && $0.lines.last?.text == "All green." }
        XCTAssertEqual(page.lines.map(\.kind), [.user, .step, .answer])
        page = await relay.answer(WatchRequest(place: place, act: .answer(id: id, yes: true)))
        XCTAssertNotNil(page.problem)
        page = await relay.answer(WatchRequest(place: .home))
        XCTAssertEqual(page.jobs.first?.place, place)
    }
}
