import AVFoundation
import AgentAppCore
import AgentClient
import Foundation

/// Voice mode's rules: what is said of an answer, and who talks when.
func voiceChecks(_ checks: Checks) {
    spokenSentenceChecks(checks)
    speechPieceChecks(checks)
    voiceTurnChecks(checks)
    ownVoiceChecks(checks)
    echoCancellerChecks(checks)
    audioExceptionChecks(checks)
    liveHandsChecks(checks)
}

private func liveHandsChecks(_ checks: Checks) {
    var hands = LiveHands()
    checks.equal(hands.asked("new", " Open Safari "), [.send("Open Safari")], "live: a request starts a run")
    checks.equal(hands.asked("also", "in a new window"), [], "while the run starts, more waits")
    checks.equal(hands.runStarted(), [.send("in a new window")], "and goes to it once it has started")
    checks.equal(hands.asked("new", "Open Mail"), [.send("Open Mail")], "a run going on takes the next request")
    checks.equal(hands.asked("replace", "Open Notes"), [.stopSpeaking, .cancelRun], "another request instead stops it first")
    checks.equal(hands.asked("new", "write milk"), [], "what follows waits as well")
    checks.equal(hands.runEnded(), [.send("Open Notes\nwrite milk")], "then both go out as one")
    checks.equal(hands.asked("stop", ""), [.stopSpeaking], "stop, before the run has started")
    checks.equal(hands.runStarted(), [.cancelRun], "stops it when it has")
    checks.equal(hands.runEnded(), [], "and nothing is left over")
    checks.equal(hands.asked("stop", ""), [.stopSpeaking], "stop with nothing going on is only quiet")
    checks.equal(hands.asked("replace", "Open Maps"), [.stopSpeaking, .send("Open Maps")], "nor is there anything to wait for then")
    checks.equal(hands.asked("new", ""), [], "a request with no words is none")
    hands = LiveHands()
    hands.refused("Open Mail")
    checks.equal(hands.runStarted(), [.send("Open Mail")], "one refused because a typed run was starting goes to that run")
    checks.equal((try? VoiceServerSettings.liveEndpoint("gpu-box"))?.absoluteString, "ws://gpu-box:8170/v1/live", "live mode's server is ten ports up")
}

private func ownVoiceChecks(_ checks: Checks) {
    let said = "我等着，你想说什么直接说。找到了：空中出招会把状态从跳跃切到攻击，而重力只对跳跃状态生效。"
    func person(_ text: String, _ said: String, finished: Bool = true) -> Bool {
        OwnVoice.isPerson(text, said: said, finished: finished)
    }
    checks.expect(!person("空中出招会把", said), "the reply's words are its own")
    checks.expect(!person("空中出照会把状态", said), "also with a character misheard")
    checks.expect(person("先别改这个文件", said), "other words are the person's")
    checks.expect(person("停", said), "one word stops it, when it is a command")
    checks.expect(!person("蝙蝠", "编译通过。我再补一个专门的回归测试。"), "a scrap of echo misheard as another word is not the person")
    checks.expect(!person("编一通过我在补", "编译通过。我再补一个专门的回归测试。"), "nor are words that only sound like the reply's")
    checks.expect(person("等一下", said) && person("别改了", said), "a short phrase with a command in it is")
    checks.expect(OwnVoice.isPerson("好的", said: said, finished: true, trusting: true), "with the echo model a short answer counts")
    checks.expect(!OwnVoice.isPerson("空中出招", said: said, finished: true, trusting: true), "and its own words still do not")
    checks.expect(OwnVoice.isPerson("OK", said: said, finished: false, trusting: true), "nor does one word have to wait for the end of the turn")
    checks.expect(!OwnVoice.isPerson("空", said: said, finished: false, trusting: true), "unless the reply has it too")
    let start = Date(timeIntervalSince1970: 5_000)
    var story = VoiceTurns()
    story.cautious = true
    story.trusting = true
    story.runStarted(at: start)
    _ = story.answerDelta("好，我给你换一个，讲一个故事。从前")
    _ = story.speechStarted(at: start + 10)
    story.sure = true
    checks.equal(story.heardSoFar("换一个故事", at: start + 11), [.stopSpeaking, .cancelRun], "a clear voice counts even in the reply's own words")
    var talk = Transcript()
    talk.addUserMessage("把 timeout 改一下")
    talk.addAssistantMessage("我改了 server.py")
    let context = VoiceContext.text(talk)
    checks.expect(context.hasSuffix(", server.py, timeout."), "the recogniser is told the terms used, the latest first (\(context))")
    checks.expect(!context.contains("我改了"), "and no sentences, which it would recite")
    checks.expect(VoiceContext.recites("停，停止，停下来，等一下，", context), "the list recited is nothing heard")
    checks.expect(!VoiceContext.recites("停，停止。", context), "a word or two of it may have been said")
    talk.addAssistantMessage("The tests pass in AppModel.swift now")
    checks.expect(!VoiceContext.text(talk).contains("tests"), "plain English words are not terms")
    checks.expect(!person("嗯", said), "and not when it is a noise")
    checks.expect(!person("先别", said, finished: false), "two characters so far are too few to tell")
    let english = "The server address was missing its version path, so every request went to the wrong place."
    checks.expect(!person("missing its version path so every", english), "English, its own")
    checks.expect(person("wait, check the other file first", english), "English, the person")
    checks.expect(person("went to the wrong place no stop and check the other file", english), "the person starting over the echo")

    let now = Date()
    var turns = VoiceTurns()
    turns.cautious = true
    turns.runStarted(at: now)
    _ = turns.answerDelta(said + " ")
    let later = now.addingTimeInterval(10)
    checks.equal(turns.speechStarted(at: later), [], "sound alone does not interrupt a cautious reply")
    checks.equal(turns.heardSoFar("空中出招会", at: later), [], "nor do its own words")
    checks.equal(turns.turnEnded("空中出招会把", at: later), [], "which are not sent, and the run goes on")
    checks.expect(turns.speaking && turns.runActive, "it is still speaking and working")
    _ = turns.speechStarted(at: later)
    checks.equal(turns.heardSoFar("先别改这个", at: later), [.stopSpeaking, .cancelRun], "other words interrupt before the turn ends")
    checks.equal(turns.turnEnded("先别改这个文件", at: later), [], "the message waits for the run to end")
    checks.equal(turns.runEnded(), [.send("先别改这个文件")], "and is sent then")
}

/// The exception AVFoundation raises when the device is not there is an error,
/// not the end of the app. A second tap on one bus raises the same kind.
private func audioExceptionChecks(_ checks: Checks) {
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    engine.attach(node)
    do {
        try VoiceAudio.catching {
            node.installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in }
            node.installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in }
        }
        checks.expect(false, "a second tap raises")
    } catch {
        checks.expect(error is VoiceAudioError, "an audio exception becomes an error to show (\(error))")
    }
    do {
        try VoiceAudio.catching { throw VoiceAudioError.microphoneDenied }
        checks.expect(false, "errors pass through")
    } catch {
        checks.expect("\(error)".contains("Privacy"), "an ordinary error passes through")
    }
}

/// A room, simulated: a "voice" played late and with reverberation into a mic.
private func echoCancellerChecks(_ checks: Checks) {
    let rate = 16_000
    var seed: UInt64 = 7
    func noise() -> Float {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float(seed >> 40) / Float(1 << 23) - 1
    }
    /// Noise through a wandering resonance, in syllables: busy like speech.
    func babble(_ seconds: Double) -> [Float] {
        var a: Float = 0, b: Float = 0, centre: Float = 0.2, loud: Float = 0
        return (0..<Int(seconds * Double(rate))).map { i in
            if i % 2_400 == 0 {
                centre = 0.08 + 0.3 * abs(noise())
                loud = abs(noise()) < 0.2 ? 0 : 0.3 + 0.7 * abs(noise())
            }
            let y = 0.05 * noise() * loud + 1.9 * cos(centre) * a - 0.9025 * b
            b = a
            a = y
            return 0.5 * y
        }
    }
    func power(_ x: ArraySlice<Float>) -> Float { x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count)) }

    let reply = babble(16)
    let person = babble(2)
    let lag = 4_000
    let taps: [(Int, Float)] = (0..<60).map { ($0 * 37, $0 == 0 ? 0.6 : 0.15 * noise() * exp(-Float($0) / 15)) }
    func room(echo: Bool, talkAt: Int?) -> [Float] {
        var mic = reply.indices.map { _ in 0.0005 * noise() }
        if echo {
            for i in mic.indices { for (d, g) in taps where i - lag - d >= 0 { mic[i] += g * reply[i - lag - d] } }
        }
        if let talkAt { for (i, s) in person.enumerated() { mic[talkAt + i] += s } }
        return mic
    }
    /// The seconds the mic was let through, from when the canceller settled.
    func run(_ mic: [Float]) -> (canceller: EchoCanceller, open: [Double]) {
        let canceller = EchoCanceller()
        var open: [Double] = []
        for i in stride(from: 0, to: reply.count - 256, by: 256) {
            let time = 50 + Double(i) / Double(rate)
            canceller.reference(Array(reply[i..<(i + 256)]), at: time)
            let out = canceller.microphone(Array(mic[i..<(i + 256)]), at: time, playing: true)
            // Louder than the room's own noise: in a pause of the reply the mic is open, rightly.
            if i > lag + 9_600, power(out[...]) > 1e-5 { open.append(Double(i) / Double(rate)) }
        }
        return (canceller, open)
    }

    let alone = run(room(echo: true, talkAt: nil))
    checks.equal(alone.canceller.state, .cancelling, "the echo's path is learned from one reply")
    checks.expect(abs((alone.canceller.delay ?? 0) - 0.25) < 0.01, "its delay is found")
    checks.expect(alone.canceller.reduction > 10, "and the echo is made much quieter")
    checks.equal(alone.open, [], "the reply on its own is never let through")

    let over = run(room(echo: true, talkAt: 10 * rate))
    checks.expect(over.open.first.map { $0 >= 10 && $0 < 11 } ?? false, "talking over the reply is, within a second")

    // A reference that never arrives, or arrives wrong: the reply still must not
    // be heard as the person.
    let blind = EchoCanceller()
    let echoOnly = room(echo: true, talkAt: nil)
    var leaked = false
    for i in stride(from: 0, to: 8 * rate, by: 256) {
        let out = blind.microphone(Array(echoOnly[i..<(i + 256)]), at: 50 + Double(i) / Double(rate), playing: true)
        if out.contains(where: { $0 != 0 }) { leaked = true }
    }
    checks.expect(!leaked, "without a reference the mic is silent for as long as speech is queued")

    // With a model that removes the echo: no learning, from the first words.
    final class Perfect: EchoRemover {
        var voice: [Float]
        var at = 0
        init(_ voice: [Float]) { self.voice = voice }
        func clean(_ mic: [Float], played: [Float]) -> [Float]? {
            defer { at += mic.count }
            return Array(voice[at..<(at + mic.count)])
        }
        func reset() {}
    }
    var early = [Float](repeating: 0, count: reply.count)
    for (i, s) in person.enumerated() { early[2 * rate + i] = s }
    let model = EchoCanceller(remover: Perfect(early))
    let noisyRoom = room(echo: true, talkAt: 2 * rate)
    var heardAt: [Double] = []
    for i in stride(from: 0, to: 8 * rate, by: 256) {
        let time = 50 + Double(i) / Double(rate)
        model.reference(Array(reply[i..<(i + 256)]), at: time)
        let out = model.microphone(Array(noisyRoom[i..<(i + 256)]), at: time, playing: true)
        if out.contains(where: { $0 != 0 }) { heardAt.append(Double(i) / Double(rate)) }
    }
    checks.expect(heardAt.first.map { $0 >= 2 && $0 < 2.5 } ?? false, "with the model, talking is heard two seconds into the first reply")
    checks.expect(heardAt.allSatisfy { $0 >= 2 && $0 < 5 }, "and only talking")
    // The real one, when it has been built.
    let built = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT_REPO_ROOT"] ?? ".")
        .appendingPathComponent(".build/localvqe/out")
    if let real = LocalVQE(directory: built) {
        var left: [Float] = [], echo: [Float] = []
        let mic = room(echo: true, talkAt: nil)
        for i in stride(from: 0, to: 6 * rate, by: 256) {
            let out = real.clean(Array(mic[i..<(i + 256)]), played: Array(reply[i..<(i + 256)])) ?? []
            if i > 2 * rate { left += out; echo += mic[i..<(i + 256)] }
        }
        checks.expect(power(left[...]) < power(echo[...]) / 1_000, "LocalVQE takes off 30 dB of echo")
    } else {
        print("  · skipped: LocalVQE is not built (scripts/build_app.sh builds it)")
    }

    let headphones = run(room(echo: false, talkAt: 10 * rate))
    checks.equal(headphones.canceller.state, .noEcho, "headphones: no echo to remove")
    checks.expect(headphones.open.contains { $0 >= 10 && $0 < 10.5 }, "and talking is heard at once")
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
    // A noisy place: what a phone hears while the agent works.
    let noon = Date()
    func atWork(speaking: Bool = false, for seconds: TimeInterval = 1) -> VoiceTurns {
        var t = VoiceTurns()
        (t.cautious, t.trusting, t.steady) = (true, true, true)
        t.runStarted(at: noon.addingTimeInterval(-seconds))
        if speaking { _ = t.answerDelta("The tests are green now. ") }
        return t
    }
    for speaking in [false, true] {
        for noise in ["", "Oh.", "嗯。", "Okay.", "Thank you.", "好的。", "The"] {
            var t = atWork(speaking: speaking)
            checks.equal(t.speechStarted(at: noon) + t.heardSoFar(noise, at: noon) + t.turnEnded(noise, at: noon), [], "noise heard as “\(noise)” leaves the work alone")
        }
        for words in ["Stop.", "停。", "等一下。", "换一个故事。", "What about tomorrow?"] {
            var t = atWork(speaking: speaking)
            checks.equal(t.speechStarted(at: noon), [], "sound alone does nothing")
            checks.equal(t.heardSoFar(words, at: noon), speaking ? [.stopSpeaking, .cancelRun] : [.cancelRun], "“\(words)” does")
            checks.equal(t.turnEnded(words, at: noon) + t.runEnded(), [.send(words)], "and is sent")
        }
    }
    var long = atWork(for: 60)
    _ = long.speechStarted(at: noon)
    checks.equal(long.turnEnded("Use the other file.", at: noon), [.send("Use the other file.")], "long work is steered and not cancelled")
    var second = atWork(for: 3)
    _ = second.speechStarted(at: noon)
    checks.equal(second.heardSoFar("and then the other one", at: noon.addingTimeInterval(2)), [.cancelRun], "a split turn counts from when it began")
    var deaf = atWork(speaking: true)
    deaf.deaf = true
    checks.equal(deaf.speechStarted(at: noon) + deaf.heardSoFar("Stop.", at: noon) + deaf.turnEnded("Stop.", at: noon), [], "with talking over it off, only the button stops it")
    checks.equal(deaf.interrupted(at: noon), [.stopSpeaking, .cancelRun], "and the button does")
    var idle = VoiceTurns()
    idle.steady = true
    checks.equal(idle.speechStarted(at: noon) + idle.turnEnded("嗯。", at: noon), [], "a hum is not sent")
    checks.equal(idle.speechStarted(at: noon) + idle.turnEnded("Yes.", at: noon), [.send("Yes.")], "a short answer is")

    // Working the Mac: talking changes its course, and only "stop" ends it.
    func piloting(speaking: Bool = false) -> VoiceTurns {
        var t = VoiceTurns()
        t.piloting = true
        t.runStarted(at: noon)
        if speaking { _ = t.answerDelta("Your mail is open now. ") }
        return t
    }
    var pilot = piloting()
    checks.equal(pilot.speechStarted(at: noon + 1) + pilot.heardSoFar("and then", at: noon + 1) + pilot.turnEnded("and then open the first one", at: noon + 2),
                 [.send("and then open the first one")], "more words within a second go to the work, which goes on")
    pilot = piloting(speaking: true)
    checks.equal(pilot.speechStarted(at: noon + 1) + pilot.turnEnded("no, the other one", at: noon + 2), [.stopSpeaking, .send("no, the other one")], "talking over its voice stops only the voice")
    for word in ["Stop.", "stop stop", "Stop it!", "停。", "停下来", "停停", "取消。"] {
        pilot = piloting()
        checks.equal(pilot.speechStarted(at: noon + 9) + pilot.heardSoFar(word, at: noon + 9), [.cancelRun], "“\(word)” ends it before the turn does")
        checks.equal(pilot.turnEnded(word, at: noon + 10) + pilot.runEnded(), [], "and is not itself a request")
    }
    for words in ["stop the music", "停止播放音乐", "don't stop"] {
        pilot = piloting()
        checks.equal(pilot.speechStarted(at: noon + 9) + pilot.turnEnded(words, at: noon + 10), [.send(words)], "“\(words)” is a request")
    }
    pilot = piloting()
    checks.equal(pilot.interrupted(at: noon + 1), [.cancelRun], "the button ends it")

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
