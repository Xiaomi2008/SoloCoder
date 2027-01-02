import Foundation

/// Who talks when, in voice mode: the rules, apart from the sockets and the audio.
///
/// The speech server says when the person starts and stops talking; the agent's
/// events say what it is answering. This turns both into what to do, so the
/// rules can be checked without a microphone:
///
/// * **Barge-in.** Speech while the reply is being spoken stops the voice at
///   once. If the run is still going, it is cancelled too, and nothing more of it
///   is said: the person is saying something else.
/// * **A split turn.** The server can end a turn at a long pause mid-sentence,
///   and the agent starts answering the first half. The second half then starts
///   within seconds, so speech that soon after a run began cancels it, as if it
///   had been heard speaking. What is said while that run winds down waits and
///   goes out as the next message, so nothing the person said is lost.
/// * **Long work.** Speech while the agent has been working quietly for longer
///   does not cancel it: the finished words go to the run as steering, which the
///   agent reads at its next step.
/// * **Its own voice.** Without Apple's echo cancellation some of the reply can
///   still be taken for speech (`cautious`). Then sound alone interrupts nothing:
///   it takes words, and words other than the ones being spoken.
/// * **A noisy place** (`steady`). Nothing is interrupted, cancelled or steered by
///   sound alone while the agent works or speaks, nor by a scrap such as "oh" or
///   "okay": it takes a few words, or one such as "stop".
/// * **Working the Mac** (`piloting`). Talking stops the voice but not the work:
///   what is said goes to the run, which changes course at once. Only a turn that
///   is nothing but "stop" cancels it.
public struct VoiceTurns: Sendable {
    public enum Action: Equatable, Sendable {
        /// Stop playback and drop every sentence queued for speech.
        case stopSpeaking
        /// Cancel the run on screen.
        case cancelRun
        /// Send this as the person's message: a new run, or steering for one in progress.
        case send(String)
        /// Say this sentence.
        case speak(String)
    }

    /// Speech this soon after a run began cancels it even when nothing has been said yet.
    public var splitWindow: TimeInterval = 4

    /// The mic may still hear the reply: check the words before believing it.
    public var cautious = false
    /// Little of the reply gets through: only its own words are refused, and
    /// short ones are believed.
    public var trusting = false
    /// What was heard was far louder than the echo model ever leaves of the reply:
    /// it is the person, whatever the words. Someone asking for "another story"
    /// uses the story's own words.
    public var sure = false
    /// While the agent works or speaks, only words that are meant for it count.
    public var steady = false
    /// While it works or speaks nothing said counts; the stop button still does.
    public var deaf = false
    /// The run works the person's Mac, and they talk it through.
    public var piloting = false
    /// Speech began during the reply, or just after it, and may be its echo.
    /// When `steady`, also at any time the agent is busy, and may be noise.
    public private(set) var unconfirmed = false
    private var mayBeEcho = false
    private var startedAt: Date?
    private var said = ""
    private var spokeUntil = Date.distantPast

    public private(set) var speaking = false
    public private(set) var runActive = false
    /// The person is talking: between `speech_started` and the turn's end.
    public private(set) var hearing = false
    private var runStartedAt: Date?
    /// The run was talked over: nothing more of it is said, and what the person
    /// says waits for it to end.
    private var talkedOver = false
    private var held: [String] = []
    private var sentences = SpokenSentences()

    public init() {}

    // MARK: the person

    public mutating func speechStarted(at now: Date) -> [Action] {
        mayBeEcho = cautious && (speaking || now.timeIntervalSince(spokeUntil) < 1.5)
        startedAt = now
        if mayBeEcho || busy && (steady || deaf) {
            unconfirmed = true
            return []
        }
        return interrupted(at: now, stopping: false)
    }

    /// The words so far of a turn.
    public mutating func heardSoFar(_ text: String, at now: Date) -> [Action] {
        if piloting, runActive, !talkedOver, !deaf, OwnVoice.isStop(text) { return halt(at: now) }
        guard unconfirmed, counts(text, finished: false) else { return [] }
        return interrupted(at: startedAt ?? now, stopping: false)
    }

    /// "Stop", while it works the Mac: at once, without waiting for the turn to end.
    private mutating func halt(at now: Date) -> [Action] {
        interrupted(at: now, stopping: true)
    }

    /// The person is talking, or pressed stop (`stopping`).
    public mutating func interrupted(at now: Date, stopping: Bool = true) -> [Action] {
        unconfirmed = false
        hearing = true
        var actions: [Action] = []
        let wasSpeaking = speaking
        if speaking {
            actions.append(.stopSpeaking)
            speaking = false
        }
        let young = runStartedAt.map { now.timeIntervalSince($0) < splitWindow } ?? false
        if runActive, !talkedOver, piloting ? stopping : wasSpeaking || young {
            actions.append(.cancelRun)
            talkedOver = true
            sentences = SpokenSentences()
        }
        return actions
    }

    public mutating func turnEnded(_ text: String, at now: Date = Date()) -> [Action] {
        if unconfirmed {
            unconfirmed = false
            guard counts(text, finished: true) else { return [] }
            return interrupted(at: startedAt ?? now, stopping: false) + turnEnded(text, at: now)
        }
        hearing = false
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !steady && !piloting || !OwnVoice.isHum(text) else { return [] }
        if piloting, OwnVoice.isStop(text) { return runActive && !talkedOver ? halt(at: now) : [] }
        if runActive, talkedOver {
            held.append(text)
            return []
        }
        return [.send(text)]
    }

    private var busy: Bool { speaking || runActive }

    private func counts(_ text: String, finished: Bool) -> Bool {
        if busy, deaf { return false }
        if busy, steady, !OwnVoice.isMeant(text) { return false }
        return !mayBeEcho || isPerson(text, finished: finished)
    }

    private func isPerson(_ text: String, finished: Bool) -> Bool {
        if trusting, sure { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return OwnVoice.isPerson(text, said: said, finished: finished, trusting: trusting)
    }

    /// A turn with no words (a cough, a door): nothing to send.
    public mutating func turnDiscarded() {
        unconfirmed = false
        hearing = false
    }

    // MARK: the agent

    public mutating func runStarted(at now: Date) {
        runActive = true
        runStartedAt = now
        talkedOver = false
        sentences = SpokenSentences()
    }

    public mutating func answerDelta(_ delta: String) -> [Action] {
        guard runActive, !talkedOver else { return [] }
        return say(sentences.feed(delta))
    }

    /// One message of the answer is complete (more may follow after a tool call).
    public mutating func messageEnded() -> [Action] {
        guard runActive, !talkedOver else { return [] }
        let rest = sentences.finish()
        sentences = SpokenSentences()
        return say(rest)
    }

    public mutating func runEnded() -> [Action] {
        var actions = talkedOver ? [] : say(sentences.finish())
        runActive = false
        runStartedAt = nil
        talkedOver = false
        sentences = SpokenSentences()
        if !held.isEmpty {
            actions.append(.send(held.joined(separator: " ")))
            held = []
        }
        return actions
    }

    /// Everything queued has been played.
    public mutating func playbackFinished(at now: Date = Date()) {
        if speaking { spokeUntil = now }
        speaking = false
    }

    private mutating func say(_ list: [String]) -> [Action] {
        if !list.isEmpty { speaking = true }
        said = String((said + " " + list.joined(separator: " ")).suffix(1_500))
        return list.map(Action.speak)
    }
}
