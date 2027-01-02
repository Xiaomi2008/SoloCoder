import XCTest
@testable import SoloCoder

final class MacTests: XCTestCase {
    /// The same numbers as `tests/service/test_remote.py`.
    @MainActor func testTheMacIsLockedUntilThePersonIsChecked() async {
        let store = MacStore(mac: PairedMac(host: "100.64.0.1", port: 1, name: "Mac", device: "d", key: Data(count: 32)))
        var asked = 0, yes = false
        store.confirm = { _ in asked += 1; return yes }
        XCTAssertTrue(store.locked)
        await store.unlock()
        await store.unlock()  // refused once: not asked again by itself
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(store.locked)
        yes = true
        await store.unlock(asked: true)
        XCTAssertFalse(store.locked)
        await store.unlock(asked: true)
        XCTAssertEqual(asked, 2)
        store.lock()
        XCTAssertTrue(store.locked)
        await store.unlock()
        XCTAssertFalse(store.locked)
    }

    @MainActor func testRenamingAMac() throws {
        let before = PairedMac.load()
        defer { PairedMac.save(before) }
        // As kept by the version that knew only one Mac.
        let old = Data(#"{"host":"100.64.0.1","port":1,"name":"Mac-mini","device":"d","key":"AAAA"}"#.utf8)
        let one = try JSONDecoder().decode(PairedMac.self, from: old)
        XCTAssertEqual(one.title, "Mac-mini")
        let store = MacStore(mac: one)
        store.rename(to: "  Studio \n Mac ")
        XCTAssertEqual(store.mac?.title, "Studio Mac")
        XCTAssertEqual(PairedMac.load().first?.title, "Studio Mac")
        store.rename(to: " ")
        XCTAssertEqual(store.mac?.title, "Mac-mini")
    }

    func testProofsMatchTheMacs() {
        let code = Data(repeating: 7, count: 32)
        XCTAssertEqual(Proof.make(code, "pair", "aa", "bb", "陶's iPhone"), "e5c0a9680a7b9ee70d173034556518c200946a1f7d482d346d8ebfb4bbff51bc")
        XCTAssertEqual(Proof.hex(Proof.deviceKey(code: code, server: "aa", client: "bb")), "7732733677a53e0fd816f548a14f929ab39b60064bc775a985f4cff0b40dd456")
    }

    func testPairingCode() {
        let c = String(repeating: "A", count: 43)
        let code = PairingCode("solocoder://pair?h=100.101.2.3&p=47823&c=\(c)&n=Ann%27s+Mac")
        XCTAssertEqual(code?.host, "100.101.2.3")
        XCTAssertEqual(code?.port, 47823)
        XCTAssertEqual(code?.name, "Ann's Mac")
        // Nothing outside Tailscale: the connection would not be encrypted.
        for host in ["8.8.8.8", "192.168.1.2", "100.200.1.1", "evil.example.com"] {
            XCTAssertNil(PairingCode("solocoder://pair?h=\(host)&p=47823&c=\(c)"), host)
        }
        XCTAssertNil(PairingCode("solocoder://pair?h=100.101.2.3&p=47823&c=AAAA"))
        XCTAssertNil(PairingCode("https://example.com"))
    }

    func testAJobIsDrawnFromItsEventsOnceEach() {
        var job = Job()
        let events: [JSON] = [
            ["type": "message_delta", "message_id": "m", "delta": "Hel"],
            ["type": "message_delta", "message_id": "m", "delta": "lo"],
            ["type": "message_completed", "message_id": "m", "output_text": "Hello"],
            ["type": "tool_call_started", "tool_call_id": "c", "tool_name": "bash", "arguments": ["command": "ls"]],
            ["type": "tool_call_completed", "tool_call_id": "c", "result": "a b"],
            ["type": "something_new"],
        ]
        for _ in 0..<2 {  // the second time is a reconnect that repeats them
            for (i, e) in events.enumerated() { job.apply(e.merging(["run_id": "r", "seq": i + 1]) { $1 }) }
        }
        XCTAssertEqual(job.steps.map(\.kind), [.text, .tool(name: "bash", state: .done)])
        XCTAssertEqual(job.steps[0].text, "Hello")
        XCTAssertEqual(job.steps[1].output, "a b")
        XCTAssertEqual(job.seen, ["r": 6])
    }

    func testSavedChat() {
        let job = Job(messages: [
            ["role": "user", "content": "hi"],
            ["role": "assistant", "content": [["type": "text", "text": "Looking."], ["type": "tool_use", "id": "c", "name": "read", "arguments": ["path": "/a"]]]],
            ["role": "tool_result", "content": [["type": "tool_result", "tool_use_id": "c", "content": "no", "is_error": true]]],
        ])
        XCTAssertEqual(job.steps.map(\.kind), [.user, .text, .tool(name: "read", state: .failed)])
    }

    func testAPictureForARunIsShownWhenItIsRead() {
        var job = Job()
        job.steered["s"] = [Data([1])]
        job.apply(["type": "steering_delivered", "run_id": "r", "seq": 1, "steer_id": "s", "text": ""])
        job.apply(["type": "steering_delivered", "run_id": "r", "seq": 2, "steer_id": "from before a restart", "text": ""])
        XCTAssertEqual(job.steps.map(\.kind), [.user, .note])
        XCTAssertEqual(job.steps[0].pictures, [Data([1])])
        XCTAssertTrue(job.steered.isEmpty)
    }

    func testNothingIsHiddenInACommand() throws {
        let ask = try XCTUnwrap(Ask(["request_id": "a", "run_id": "r", "tool_name": "bash",
                                     "arguments": ["command": "ls \u{202E}x\u{200B}\n rm", "timeout": 5, "working_dir": "/etc"]]))
        XCTAssertEqual(ask.parts.map(\.text), ["ls ⟨U+202E⟩x⟨U+200B⟩\n rm", "5", "/etc"])
        XCTAssertTrue(ask.needsFace)
        XCTAssertEqual(Ask(["request_id": "a", "run_id": "r", "tool_name": "edit"])?.needsFace, false)
        XCTAssertEqual(Ask(["request_id": "a", "run_id": "r", "tool_name": "anything_new"])?.needsFace, true)
    }

    /// Against two of `tests/phone_server.py`.
    @MainActor
    func testChangingBetweenTwoMacs() async throws {
        let links = ProcessInfo.processInfo.environment
        guard let one = links["PAIRING_LINK_ONE"], let two = links["PAIRING_LINK_TWO"] else { throw XCTSkip("no two Macs to talk to") }
        let store = MacStore(mac: nil)
        defer { while !store.macs.isEmpty { store.forget() } }
        store.confirm = { _ in true }
        func wait(_ what: String, _ done: () -> Bool) async throws {
            for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertTrue(done(), what)
        }
        try await store.pair(XCTUnwrap(PairingCode(one)))
        try await wait("connected to the first") { store.status == .connected && !store.folders.isEmpty }
        let first = try XCTUnwrap(store.mac), folder = store.folder
        let sent = await store.send("Run the tests", to: nil)
        let session = try XCTUnwrap(sent)
        try await wait("asked") { !store.asks.isEmpty }
        store.model = "one/only"

        try await store.pair(XCTUnwrap(PairingCode(two)))
        let second = try XCTUnwrap(store.mac)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(store.model, "")
        XCTAssertTrue(store.jobs.isEmpty && store.asks.isEmpty && store.runs.isEmpty)
        try await wait("connected to the second") { store.status == .connected && !store.folders.isEmpty }
        XCTAssertNotEqual(store.folder, folder)
        XCTAssertTrue(store.asks.isEmpty && store.runs.isEmpty)
        // The watch still shows the first one's job: nothing of it is sent here.
        let relay = WatchRelay(store: Store(folder: .temporaryDirectory.appending(path: UUID().uuidString)), mac: store)
        let page = await relay.answer(WatchRequest(place: .job(session), act: .send("Go on")))
        XCTAssertNotNil(page.problem)
        XCTAssertTrue(store.runs.isEmpty)

        // Both are kept, and the one in use.
        XCTAssertEqual(PairedMac.load(), [second, first])
        store.change(to: first.id)
        store.rename(to: "First")
        try await wait("the first still asks") { store.status == .connected && !store.asks.isEmpty }
        XCTAssertEqual(store.folder, folder)
        await store.answer(store.asks[0], true)
        try await wait("done") { store.runs.last?.ended == "run_completed" }

        XCTAssertEqual(store.macs.map(\.title), ["First", second.name])

        store.forget()
        XCTAssertEqual(store.macs, [second])
        try await wait("back to the second") { store.status == .connected }
        XCTAssertEqual(PairedMac.load(), [second])
    }

    /// Against `tests/phone_server.py`: pair, ask, lose the connection, come back, approve.
    @MainActor
    func testAWholeJob() async throws {
        guard let link = ProcessInfo.processInfo.environment["PAIRING_LINK"] else { throw XCTSkip("no Mac to talk to") }
        let store = MacStore(mac: nil)
        defer { store.forget() }
        var asked = 0
        store.confirm = { _ in asked += 1; return true }
        try await store.pair(XCTUnwrap(PairingCode(link)))
        func wait(_ what: String, _ done: () -> Bool) async throws {
            for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertTrue(done(), what)
        }
        try await wait("connected") { store.status == .connected && !store.folders.isEmpty }
        let sent = await store.send("Run the tests", to: nil)
        let session = try XCTUnwrap(sent)
        try await wait("asked") { !store.asks.isEmpty }
        XCTAssertEqual(store.asks[0].parts.first?.text, "make test")

        store.disconnect()
        try await Task.sleep(for: .seconds(1))
        store.connect()
        try await wait("back") { store.status == .connected && !store.asks.isEmpty }
        await store.answer(store.asks[0], true)
        try await wait("done") { store.runs.last?.ended == "run_completed" && store.jobs[session]?.steps.last?.text == "All green." }
        XCTAssertEqual(store.jobs[session]?.steps.map(\.kind), [.user, .tool(name: "bash", state: .done), .text])
        XCTAssertEqual(store.jobs[session]?.steps[1].output, "ran make test")
        XCTAssertEqual(asked, 1)

        // Pictures: with words and without, in a new job and in one that is there.
        let picture = Data("a picture".utf8)
        let other = await store.send("What is this?", to: nil, images: [picture])
        XCTAssertEqual(store.jobs[try XCTUnwrap(other)]?.steps.first?.pictures, [picture])
        try await wait("asked again") { !store.asks.isEmpty }
        await store.answer(store.asks[0], false)
        try await wait("ended") { store.working(other) == nil }
        _ = await store.send("", to: other, images: [picture, picture])
        XCTAssertEqual(store.jobs[try XCTUnwrap(other)]?.steps.filter { $0.kind == .user }.map(\.pictures.count), [1, 2])
        try await wait("asked about the second") { !store.asks.isEmpty }
        await store.answer(store.asks[0], false)
        try await wait("ended as well") { store.working(other) == nil && store.asks.isEmpty }
        try await wait("saved") { store.saved.contains { $0.id == session } }
        await store.open(session)
        XCTAssertEqual(store.jobs[session]?.steps.map(\.kind), [.user, .tool(name: "bash", state: .done), .text])

        // Voice mode: a job talked over, and the next thing said sent at once.
        var spoken: [SpokenReply] = []
        store.onReply = { spoken.append($0) }
        store.spokenSession = session
        let first = await store.say("Run them again", to: session)
        XCTAssertEqual(first, session)
        try await wait("asked again") { !store.asks.isEmpty }
        await store.stop(session)
        let second = await store.say("No, now", to: session)
        XCTAssertEqual(second, session)
        try await wait("asked for the new one") { store.asks.count == 1 && store.runs.last?.prompt == "No, now" && store.runs.last?.working == true }
        await store.answer(store.asks[0], true)
        try await wait("spoken") { spoken.last == .ended && spoken.count > 4 }
        XCTAssertEqual(spoken.filter { $0 == .started || $0 == .ended }, [.started, .ended, .started, .ended])
        XCTAssertEqual(spoken.reduce("") { if case .text(let t) = $1 { $0 + t } else { $0 } }, "All green.")
        XCTAssertNil(store.problem)

        let again = MacStore(macs: PairedMac.load())
        again.connect()
        try await wait("the key was kept") { again.status == .connected }
        again.disconnect()
    }
}
