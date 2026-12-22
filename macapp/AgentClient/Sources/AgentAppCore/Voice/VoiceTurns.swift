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
        hearing = true
        var actions: [Action] = []
        let wasSpeaking = speaking
        if speaking {
            actions.append(.stopSpeaking)
            speaking = false
        }
        let young = runStartedAt.map { now.timeIntervalSince($0) < splitWindow } ?? false
        if runActive, !talkedOver, wasSpeaking || young {
            actions.append(.cancelRun)
            talkedOver = true
            sentences = SpokenSentences()
        }
        return actions
    }

    public mutating func turnEnded(_ text: String) -> [Action] {
        hearing = false
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        if runActive, talkedOver {
            held.append(text)
            return []
        }
        return [.send(text)]
    }

    /// A turn with no words (a cough, a door): nothing to send.
    public mutating func turnDiscarded() {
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
    public mutating func playbackFinished() {
        speaking = false
    }

    private mutating func say(_ list: [String]) -> [Action] {
        if !list.isEmpty { speaking = true }
        return list.map(Action.speak)
    }
}
