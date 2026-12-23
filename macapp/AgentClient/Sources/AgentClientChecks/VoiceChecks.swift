import AgentAppCore
import AgentClient
import Foundation

/// Voice mode's rules: what is said of an answer, and who talks when.
func voiceChecks(_ checks: Checks) {
    spokenSentenceChecks(checks)
    speechPieceChecks(checks)
    voiceTurnChecks(checks)
}

private func speechPieceChecks(_ checks: Checks) {
    var queue = ["I found it.", "The config pointed at the old address.", "I fixed it."]
    checks.equal(SpeechPieces.take(&queue), "I found it. The config pointed at the old address. I fixed it.",
                 "the sentences waiting go as one piece")
    checks.equal(queue, [], "and leave the queue")
    checks.equal(SpeechPieces.take(&queue), nil, "nothing waiting, no piece")

    queue = ["测试都通过了。", "我改了 server.py。", "Want me to commit?"]
    checks.equal(SpeechPieces.take(&queue), "测试都通过了。我改了 server.py。",
                 "Chinese runs on without a space, and a file name does not make it English")
    checks.equal(queue, ["Want me to commit?"], "a change of language starts the next piece")

    queue = ["One two three.", "Four five six.", "Seven."]
    checks.equal(SpeechPieces.take(&queue, maxChars: 30), "One two three. Four five six.", "a piece stops at its size")
    queue = [String(repeating: "a", count: 50)]
    checks.equal(SpeechPieces.take(&queue, maxChars: 30)?.count, 50, "a sentence longer than that still goes whole")

    checks.equal(SpeechPieces.language(of: "Run the tests."), "en", "English")
    checks.equal(SpeechPieces.language(of: "跑一下 tests"), "zh", "Chinese with an English word")
}

private func spoken(_ deltas: [String]) -> [String] {
    var s = SpokenSentences()
    var out: [String] = []
    for d in deltas { out += s.feed(d) }
    return out + s.finish()
}

private func spokenAll(_ text: String) -> [String] { spoken([text]) }

private func spokenByCharacter(_ text: String) -> [String] { spoken(text.map { String($0) }) }

private func spokenSentenceChecks(_ checks: Checks) {
    // A sentence is released by the space after it, not by the end of the line.
    var s = SpokenSentences()
    checks.equal(s.feed("The tests pass"), [], "no ending yet: nothing to say")
    checks.equal(s.feed("ed."), [], "a period with nothing after it may be a file name")
    checks.equal(s.feed(" Now the"), ["The tests passed."], "the space after it makes it an ending")
    checks.equal(s.feed(" docs"), [], "a space after a word is not")
    s = SpokenSentences()
    checks.equal(s.feed("The tests passed. Now"), ["The tests passed."], "the first sentence goes as soon as it ends")
    checks.equal(s.finish(), ["Now"], "the rest at the end of the message")

    checks.equal(spokenByCharacter("I edited server.py and bumped it to 3.5 today. Done!"),
                 ["I edited server.py and bumped it to 3.5 today.", "Done!"],
                 "a dot inside a word or a number is not an ending, even one character at a time")
    checks.equal(spokenAll("Use a tool, e.g. ripgrep, for that. Then commit."),
                 ["Use a tool, e.g. ripgrep, for that.", "Then commit."], "e.g. is not an ending")
    checks.equal(spokenAll("测试都通过了。我还修了一个错误！好吗？"),
                 ["测试都通过了。", "我还修了一个错误！", "好吗？"], "Chinese punctuation ends a sentence without a space")
    checks.equal(spokenAll("He said \"done.\" Then left."),
                 ["He said \"done.\"", "Then left."], "a closing quote stays with its sentence")

    // Markdown.
    checks.equal(spokenAll("**Git merge** keeps both histories, and `git rebase` rewrites yours."),
                 ["Git merge keeps both histories, and git rebase rewrites yours."], "bold and code spans keep only their words")
    checks.equal(spokenAll("## Summary\n- First, the parser.\n- Then *the* tests\n1. Last step"),
                 ["Summary", "First, the parser.", "Then the tests", "Last step"],
                 "headings and list items are their own sentences, without their markers")
    checks.equal(spokenAll("Run this:\n```bash\nsudo lsof -i :8160\n```\nIt shows the process."),
                 ["Run this:", "It shows the process."], "a code block is not read out")
    checks.equal(spokenByCharacter("Run this:\n```bash\nsudo lsof -i :8160. ok\n```\nIt shows the process."),
                 ["Run this:", "It shows the process."], "nor when it streams in one character at a time")
    checks.equal(spokenAll("| a | b |\n|---|---|\n| 1 | 2 |\nThat's the table.\n---\nDone."),
                 ["That's the table.", "Done."], "tables and rules are skipped")
    checks.equal(spokenAll("See [the docs](https://example.com/x) or https://example.com/y now."),
                 ["See the docs or a link now."], "links keep their words, addresses are not read")
    checks.equal(spokenAll("snake_case_name and 2*3*4 stay"), ["snake_case_name and 2*3*4 stay"],
                 "underscores and stars inside words are not emphasis")
    checks.equal(spokenAll("...\n> Quoted line.\n"), ["Quoted line."], "punctuation alone says nothing; a quote loses its marker")

    // A run-on sentence is cut at a comma, so speech can begin.
    var long = SpokenSentences()
    long.longSentence = 40
    let first = long.feed("This sentence goes on and on, past any reasonable length, and keeps going")
    checks.equal(first, ["This sentence goes on and on, past any reasonable length,"], "a long sentence is cut at its last comma")
    checks.equal(long.finish(), ["and keeps going"], "and the rest follows")
}

private func voiceTurnChecks(_ checks: Checks) {
    let t0 = Date(timeIntervalSince1970: 1_000)
    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    // An ordinary turn: words out, the answer spoken sentence by sentence.
    var v = VoiceTurns()
    checks.equal(v.speechStarted(at: at(0)), [], "speech with nothing going on does nothing yet")
    checks.expect(v.hearing, "the person is heard")
    checks.equal(v.turnEnded("what does rebase do"), [.send("what does rebase do")], "the finished turn is sent")
    v.runStarted(at: at(2))
    checks.equal(v.answerDelta("It replays your commits. It"), [.speak("It replays your commits.")], "the first sentence is said at once")
    checks.expect(v.speaking, "speaking while sentences are queued")
    checks.equal(v.runEnded(), [.speak("It")], "the rest when the run ends")
    v.playbackFinished()
    checks.expect(!v.speaking, "quiet once the audio has played")

    // Barge-in while it speaks: stop, cancel, and say nothing more of that run.
    v = VoiceTurns()
    _ = v.turnEnded("explain the parser")
    v.runStarted(at: at(0))
    _ = v.answerDelta("The parser has three stages. ")
    checks.equal(v.speechStarted(at: at(10)), [.stopSpeaking, .cancelRun], "talking over the reply stops it and its run")
    checks.equal(v.answerDelta("The first one tokenizes. "), [], "nothing more of the cancelled run is said")
    checks.equal(v.turnEnded("no, just the lexer"), [], "what is said meanwhile waits for the run to end")
    checks.equal(v.runEnded(), [.send("no, just the lexer")], "and goes out as the next message")

    // A turn split at a pause: the second half cancels the run the first half started.
    v = VoiceTurns()
    _ = v.turnEnded("the tests passed,")
    v.runStarted(at: at(0))
    checks.equal(v.speechStarted(at: at(1.2)), [.cancelRun], "speech right after a run began cancels it, though nothing was said yet")
    checks.equal(v.turnEnded("but two are flaky"), [], "the second half waits")
    checks.equal(v.runEnded(), [.send("but two are flaky")], "then is sent")

    // Long quiet work is not cancelled by speech: it is steered.
    v = VoiceTurns()
    _ = v.turnEnded("refactor the session store")
    v.runStarted(at: at(0))
    checks.equal(v.speechStarted(at: at(30)), [], "speech during long quiet work cancels nothing")
    checks.equal(v.turnEnded("and keep the old format readable"), [.send("and keep the old format readable")],
                 "it goes to the run as steering")

    // A cough: speech that turns out to have no words.
    v = VoiceTurns()
    _ = v.speechStarted(at: at(0))
    v.turnDiscarded()
    checks.expect(!v.hearing, "a discarded turn is not still being heard")
    checks.equal(v.turnEnded("   "), [], "an empty turn sends nothing")

    // A typed message in voice mode is spoken too, and each message of a run is flushed.
    v = VoiceTurns()
    v.runStarted(at: at(0))
    checks.equal(v.answerDelta("Let me look at the file"), [], "an unfinished sentence waits")
    checks.equal(v.messageEnded(), [.speak("Let me look at the file")], "a message that ends before a tool call is said whole")
    checks.equal(v.answerDelta("Found it. "), [.speak("Found it.")], "the next message starts clean")
}

/// The speech server, for real: what voice mode's sockets say and hear.
///
/// Runs when `VOICE_SERVER_URL` names a server (and `VOICE_API_KEY_FILE` its
/// key). The server speaks a sentence, and that audio goes back to it as if it
/// came from the mic: what it heard must be the sentence, as one turn.
func liveVoiceChecks(_ checks: Checks) async {
    let env = ProcessInfo.processInfo.environment
    guard let server = env["VOICE_SERVER_URL"], !server.isEmpty else {
        checks.note("skipped: no speech server (set VOICE_SERVER_URL and VOICE_API_KEY_FILE)")
        return
    }
    // Read as a stream, not with String(contentsOfFile:): the key can come in
    // through a pipe (`<(ssh host cat key)`), so it is never written to disk here.
    let keyData = env["VOICE_API_KEY_FILE"].flatMap { FileHandle(forReadingAtPath: $0) }.map { $0.readDataToEndOfFile() }
    let key = String(decoding: keyData ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    checks.note("speech server \(server), key of \(key.count) characters")
    checks.equal((try? VoiceServerSettings.endpoint("gpu-box.local", path: "/v1/tts"))?.absoluteString,
                 "ws://gpu-box.local:8160/v1/tts", "a bare host gets ws:// and the server's port")
    checks.equal((try? VoiceServerSettings.endpoint("http://10.0.0.5:9000/", path: "/v1/listen"))?.absoluteString,
                 "ws://10.0.0.5:9000/v1/listen", "http:// becomes ws://, a port is kept")
    do {
        let sentence = "Please run the tests and tell me which ones failed."
        let started = Date()
        let (pcm, rate) = try await speakAll(sentence, server: server, key: key)
        checks.expect(pcm.count > Int(rate), "the server spoke the sentence (\(pcm.count / 2) samples at \(Int(rate)) Hz)")
        checks.note("speech: \(String(format: "%.1f", Double(pcm.count / 2) / rate)) s of audio in \(String(format: "%.2f", Date().timeIntervalSince(started))) s")

        let events = try await listenTo(resample(pcm, from: rate, to: VoiceAudio.micRate), server: server, key: key)
        let kinds = events.compactMap { $0["type"]?.stringValue }.filter { $0 != "partial" }
        checks.equal(kinds, ["ready", "speech_started", "final"], "one turn: started, then final")
        let heard = events.last?["text"]?.stringValue ?? ""
        let words = { (s: String) in s.lowercased().filter { $0.isLetter || $0 == " " } }
        checks.equal(words(heard), words(sentence), "it heard what it said")
        checks.note("heard: \(heard) (ended by \(events.last?["ended_by"]?.stringValue ?? "?"))")
    } catch {
        checks.expect(false, "speech server round trip: \(error)")
    }
    // A wrong key is refused, in words the voice bar can show.
    do {
        _ = try await speakAll("hello", server: server, key: "not-the-key")
        checks.expect(false, "a wrong key must be refused")
    } catch {
        checks.equal("\(error)", "the speech server refused the API key", "a wrong key says so")
    }
}

private struct VoiceTimeout: Error, CustomStringConvertible {
    let what: String
    var description: String { "timed out: \(what)" }
}

private func within<T: Sendable>(_ seconds: Double, _ what: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw VoiceTimeout(what: what)
        }
        let first = try await group.next()!
        group.cancelAll()
        return first
    }
}

private func speakAll(_ text: String, server: String, key: String) async throws -> (Data, Double) {
    let socket = VoiceSocket(url: try VoiceServerSettings.endpoint(server, path: "/v1/tts"), apiKey: key)
    defer { socket.close() }
    socket.send(["type": "speak", "id": "1", "text": text, "voice": "aiden"])
    return try await within(30, "speech") {
        var pcm = Data()
        var rate = 24_000.0
        for try await message in socket.incoming() {
            switch message {
            case .audio(let chunk): pcm.append(chunk)
            case .json(let json):
                switch json["type"]?.stringValue {
                case "start": rate = Double(json["sample_rate"]?.intValue ?? 24_000)
                case "end": return (pcm, rate)
                case "error", "cancelled": throw VoiceServerError.closed(json["message"]?.stringValue ?? "cancelled")
                default: break
                }
            }
        }
        throw VoiceServerError.closed("the speech socket closed early")
    }
}

/// Stream PCM to `/v1/listen` the way the mic would, then a second and a half
/// of silence, and collect what the server says until the turn's final.
private func listenTo(_ pcm: Data, server: String, key: String) async throws -> [[String: JSONValue]] {
    let socket = VoiceSocket(url: try VoiceServerSettings.endpoint(server, path: "/v1/listen"), apiKey: key)
    defer { socket.close() }
    socket.send(["type": "start", "language": "auto"])
    let audio = pcm + Data(count: Int(VoiceAudio.micRate * 1.5) * 2)
    return try await within(30, "listening") {
        var events: [[String: JSONValue]] = []
        for try await message in socket.incoming() {
            guard case .json(let json) = message else { continue }
            events.append(json)
            switch json["type"]?.stringValue {
            case "ready":
                // 20 ms frames, faster than real time: the server's clock is the audio.
                var offset = 0
                while offset < audio.count {
                    let end = min(offset + 640, audio.count)
                    socket.send(audio: audio.subdata(in: offset..<end))
                    offset = end
                }
            case "final", "discarded":
                return events
            default:
                break
            }
        }
        throw VoiceServerError.closed("the listen socket closed early")
    }
}

private func resample(_ pcm: Data, from: Double, to: Double) -> Data {
    let input: [Int16] = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    let count = Int(Double(input.count) * to / from)
    var output = [Int16](repeating: 0, count: count)
    for i in 0..<count {
        let x = Double(i) * from / to
        let j = Int(x)
        let f = x - Double(j)
        let a = Double(input[min(j, input.count - 1)]), b = Double(input[min(j + 1, input.count - 1)])
        output[i] = Int16(a + (b - a) * f)
    }
    return output.withUnsafeBufferPointer { Data(buffer: $0) }
}
