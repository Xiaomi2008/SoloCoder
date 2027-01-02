import AgentClient
import Foundation
import os

/// Hands-free voice: the mic streams to the speech server, finished turns are
/// sent to the agent, and its answer is spoken back a sentence at a time.
///
/// The speech server finds the turns (`/v1/listen`) and speaks (`/v1/tts`); the
/// rules for who talks when are `VoiceTurns`; this class wires them to the
/// audio and to the run on screen. `AppModel` owns one, hands it the visible
/// run's events, and gives it two things to do: send a message, cancel the run.
@MainActor
public final class VoiceMode: ObservableObject {
    public enum Phase: Equatable, Sendable {
        case off, starting, listening, hearing, thinking, speaking
    }

    @Published public private(set) var phase: Phase = .off
    /// What the person is saying, as the recogniser has it so far.
    @Published public private(set) var heard = ""
    /// The last thing that went out as a message.
    @Published public private(set) var lastSent = ""
    /// Why voice mode stopped, or a problem worth showing while it runs.
    @Published public var problem: String?
    /// Apple's echo cancellation is on. When it would not start with this mic and
    /// speaker, the app's own is used, and `echoState` says how far it is.
    @Published public private(set) var echoCancelling = true
    @Published public private(set) var echoState = EchoCanceller.State.learning
    /// The one-time test recording is running (`VoiceTestRecording`).
    @Published public private(set) var testRecording = false
    /// Talking over the reply stops it. Not yet, while the echo is being learned.
    public var canTalkOver: Bool { echoCancelling || listenWhileSpeaking || echoState != .learning }
    /// Without echo cancellation, keep listening while the reply plays, so
    /// talking over it works: for headphones or a mic close to the mouth.
    @Published public var listenWhileSpeaking = VoiceServerSettings.listenWhileSpeaking {
        didSet {
            VoiceServerSettings.listenWhileSpeaking = listenWhileSpeaking
            audio?.muteWhileSpeaking = !listenWhileSpeaking
        }
    }
    @Published public var language: VoiceLanguage = VoiceServerSettings.language {
        didSet {
            guard language != oldValue else { return }
            VoiceServerSettings.language = language
            if isOn, let url = listenURL { openListen(url) }
        }
    }

    /// The Qwen3-TTS speaker, for English and Chinese alike.
    public var voice = "aiden"

    public var isOn: Bool { phase != .off }
    /// What is said works the Mac (`VoiceTurns.piloting`).
    var piloting = false { didSet { turns.piloting = piloting } }

    var send: ((String) -> Void)?
    /// The words to expect (`VoiceContext`).
    var conversation: (() -> String)?
    var cancelRun: (() -> Void)?

    private var turns = VoiceTurns()
    private var audio: VoiceAudio?
    private let mic = MicRoute()
    private var listen: VoiceSocket?
    private var speech: VoiceSocket?
    private var listenURL: URL?
    /// The server said it is listening. Until then nothing said is heard.
    private var connected = false
    private static let connectWithin: Duration = .seconds(8)
    /// The server's recogniser can be told what the conversation is about.
    private var takesContext = false
    private var sentContext = ""
    private var speechBegan = Date()
    private var apiKey = ""

    private var nextJob = 0
    /// Speech jobs below this id were cancelled: their audio is not played.
    private var liveFrom = 0
    /// The job whose audio is arriving now, and its sample rate.
    private var currentJob = -1
    private var currentRate = 24_000.0
    /// Jobs sent and not yet ended.
    private var openJobs = Set<Int>()
    /// Sentences of the reply not yet sent to be spoken: they go together, as
    /// one piece, when the speech queued runs low (`SpeechPieces`).
    private var pending: [String] = []
    private var pendingCheck: Task<Void, Never>?
    /// The next piece is sent when less than this is left to hear: time
    /// enough for the server's first audio even while Basalt is busy.
    private static let lowWater: TimeInterval = 1.5
    private static let log = Logger(subsystem: "dev.solocoder.app", category: "voice")

    public init() {}

    public func toggle() {
        if isOn { stop() } else { start() }
    }

    public func start() {
        guard phase == .off else { return }
        problem = nil
        phase = .starting
        Task { await begin() }
    }

    public func stop() {
        guard phase != .off else { return }
        phase = .off
        heard = ""
        mic.socket = nil
        listen?.send(["type": "stop"])
        listen?.close()
        speech?.close()
        listen = nil
        speech = nil
        audio?.stop()
        audio = nil
        testRecording = false
        echoCancelling = true
        openJobs = []
        connected = false
        dropPending()
        turns = VoiceTurns()
        turns.piloting = piloting
    }

    private func begin() async {
        do {
            let base = VoiceServerSettings.url
            let listenURL = try VoiceServerSettings.endpoint(base, path: "/v1/listen")
            let speakURL = try VoiceServerSettings.endpoint(base, path: "/v1/tts")
            guard await VoiceAudio.requestMicrophone() else { throw VoiceAudioError.microphoneDenied }
            guard phase == .starting else { return }  // turned off while asking
            apiKey = VoiceServerSettings.apiKey ?? ""
            self.listenURL = listenURL

            let speech = VoiceSocket(url: speakURL, apiKey: apiKey)
            self.speech = speech
            consumeSpeech(speech)
            openListen(listenURL)

            let audio = VoiceAudio()
            let mic = self.mic
            audio.onMic = { data in mic.socket?.send(audio: data) }
            audio.onPlaybackIdle = { [weak self] in
                Task { @MainActor in self?.playbackIdle() }
            }
            audio.onFailure = { [weak self] why in
                Task { @MainActor in self?.fail(VoiceServerError.closed(why)) }
            }
            audio.onEchoState = { [weak self] state in
                Task { @MainActor in self?.echoState = state }
            }
            audio.onTestRecording = { [weak self] on in
                Task { @MainActor in self?.testRecording = on }
            }
            echoState = .learning
            audio.muteWhileSpeaking = !listenWhileSpeaking
            await audio.prepare()
            guard phase == .starting, self.speech === speech else { return audio.stop() }  // turned off meanwhile
            try audio.start()
            self.audio = audio
            echoCancelling = audio.echoCancelling
            turns.cautious = !audio.echoCancelling
            turns.trusting = audio.hasEchoModel
            if audio.hasEchoModel { echoState = .cancelling }
            refreshPhase()
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        let why = (error as? VoiceServerError)?.description
            ?? (error as? VoiceAudioError)?.description
            ?? error.localizedDescription
        stop()
        problem = why
    }

    // MARK: listening

    private func openListen(_ url: URL) {
        mic.socket = nil
        listen?.send(["type": "stop"])
        listen?.close()
        let socket = VoiceSocket(url: url, apiKey: apiKey)
        socket.send(["type": "start", "language": language.rawValue])
        listen = socket
        heard = ""
        if turns.hearing || turns.unconfirmed { turns.turnDiscarded() }
        audio?.duck(false)
        connected = false
        phase = .starting
        // A name that no longer resolves takes the system a minute to give up on.
        Task { [weak self] in
            try? await Task.sleep(for: Self.connectWithin)
            guard let self, self.listen === socket, !self.connected else { return }
            self.fail(VoiceServerError.unreachable(url.host ?? VoiceServerSettings.url))
        }
        Task { [weak self] in
            do {
                for try await message in socket.incoming() {
                    guard let self, self.listen === socket else { return }
                    if case .json(let json) = message { self.heard(json, on: socket) }
                }
            } catch {
                guard let self, self.listen === socket, self.isOn else { return }
                self.fail(error)
            }
        }
    }

    private func heard(_ json: [String: JSONValue], on socket: VoiceSocket) {
        switch json["type"]?.stringValue {
        case "ready":
            // Audio flows once the server has the settings.
            mic.socket = socket
            connected = true
            takesContext = json["context"]?.boolValue ?? false
            sentContext = ""
            sendContext()
        case "speech_started":
            heard = ""
            speechBegan = Date()
            perform(turns.speechStarted(at: Date()))
            // At once, so the person knows they are heard; the words decide the rest.
            if turns.unconfirmed, turns.trusting {
                audio?.duck(true)
                endShortTurn(on: socket)
            }
        case "partial":
            let text = json["text"]?.stringValue ?? ""
            if VoiceContext.recites(text, sentContext) { return }
            turns.sure = audio?.clearlyPerson ?? false
            let interrupting = turns.heardSoFar(text, at: Date())
            if !interrupting.isEmpty {
                Self.log.notice("interrupted by \(text.count) characters, \(Int(Date().timeIntervalSince(self.speechBegan) * 1000)) ms after speech began")
            }
            perform(interrupting)
            // Not shown while it may be the reply's own words.
            if !turns.unconfirmed { heard = text }
        case "final":
            var text = json["text"]?.stringValue ?? ""
            if VoiceContext.recites(text, sentContext) { text = "" }
            heard = ""
            let doubted = turns.unconfirmed
            turns.sure = audio?.clearlyPerson ?? false
            let actions = turns.turnEnded(text)
            if doubted {
                Self.log.notice("heard during the reply, \(text.count) characters: \(actions.isEmpty ? "its own voice, ignored" : "the person", privacy: .public)")
            }
            if !actions.isEmpty || !doubted, !text.trimmingCharacters(in: .whitespaces).isEmpty { lastSent = text }
            perform(actions)
            audio?.duck(false)
        case "discarded":
            heard = ""
            audio?.duck(false)
            turns.turnDiscarded()
        case "error":
            problem = json["message"]?.stringValue
        default:
            break
        }
        refreshPhase()
    }

    /// The conversation so far tells the recogniser which terms to expect.
    /// It is for the next turn, so it goes ahead of it: as the reply grows, and
    /// when a run begins and ends.
    private func sendContext() {
        guard takesContext, let text = conversation?(), text != sentContext else { return }
        sentContext = text
        listen?.send(["type": "context", "text": text])
    }

    /// The server can wait two seconds after a cough before it gives up on words,
    /// with the reply turned down all the while. Once it has been quiet for a
    /// moment, ask for the answer now.
    private func endShortTurn(on socket: VoiceSocket) {
        let turn = speechBegan
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, self.listen === socket, self.speechBegan == turn,
                      self.turns.unconfirmed, let audio = self.audio else { return }
                if audio.quietFor >= 0.4 {
                    socket.send(["type": "flush"])
                    return
                }
            }
        }
    }

    // MARK: speaking

    private func consumeSpeech(_ socket: VoiceSocket) {
        Task { [weak self] in
            do {
                for try await message in socket.incoming() {
                    guard let self, self.speech === socket else { return }
                    self.spoke(message)
                }
            } catch {
                guard let self, self.speech === socket, self.isOn else { return }
                self.fail(error)
            }
        }
    }

    private func spoke(_ message: VoiceSocket.Incoming) {
        switch message {
        case .audio(let data):
            if currentJob >= liveFrom { audio?.play(pcm16: data, rate: currentRate) }
        case .json(let json):
            let id = json["id"]?.stringValue.flatMap(Int.init) ?? -1
            switch json["type"]?.stringValue {
            case "start":
                currentJob = id
                currentRate = Double(json["sample_rate"]?.intValue ?? 24_000)
            case "end", "cancelled":
                openJobs.remove(id)
                sendPieceIfDue()
                if openJobs.isEmpty, audio?.isPlaying != true { playbackIdle() }
            case "error":
                openJobs.remove(id)
                problem = json["message"]?.stringValue
                sendPieceIfDue()
                if openJobs.isEmpty, audio?.isPlaying != true { playbackIdle() }
            default:
                break
            }
        }
    }

    private func speak(_ sentence: String) {
        pending.append(sentence)
        sendPieceIfDue()
    }

    /// One piece at a time, and only once what is queued runs low: while the
    /// first sentence plays, the ones written meanwhile gather into the next.
    private func sendPieceIfDue() {
        guard let speech, !pending.isEmpty else { return }
        if openJobs.isEmpty, (audio?.secondsQueued ?? 0) < Self.lowWater,
           let piece = SpeechPieces.take(&pending) {
            let id = nextJob
            nextJob += 1
            openJobs.insert(id)
            speech.send(["type": "speak", "id": String(id), "text": piece, "voice": voice])
            sendContext()
        }
        // Playback drains with no event to say so: look again shortly.
        if !pending.isEmpty, pendingCheck == nil {
            pendingCheck = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled else { return }
                self.pendingCheck = nil
                self.sendPieceIfDue()
            }
        }
    }

    private func dropPending() {
        pending = []
        pendingCheck?.cancel()
        pendingCheck = nil
    }

    private func stopSpeaking() {
        liveFrom = nextJob
        openJobs = []
        dropPending()
        speech?.send(["type": "cancel"])
        audio?.stopPlayback()
    }

    /// Stop the reply now, as talking over it would: the stop button, for when
    /// talking cannot (no echo cancellation).
    public func interrupt() {
        guard isOn, turns.speaking else { return }
        perform(turns.interrupted(at: Date()))
        turns.turnDiscarded()
        refreshPhase()
    }

    private func playbackIdle() {
        guard openJobs.isEmpty, pending.isEmpty else { return }
        turns.playbackFinished()
        refreshPhase()
    }

    // MARK: the agent

    /// An event of the run on screen.
    public func observe(_ event: AgentEvent) {
        guard isOn else { return }
        switch event {
        case .runStarted:
            turns.runStarted(at: Date())
            sendContext()
        case .messageDelta(let delta):
            perform(turns.answerDelta(delta.delta))
        case .messageCompleted, .messageFailed:
            perform(turns.messageEnded())
        case .runCompleted, .runFailed, .runCancelled:
            perform(turns.runEnded())
            sendContext()
        default:
            return
        }
        refreshPhase()
    }

    private func perform(_ actions: [VoiceTurns.Action]) {
        for action in actions {
            switch action {
            case .stopSpeaking: stopSpeaking()
            case .cancelRun: cancelRun?()
            case .send(let text): send?(text)
            case .speak(let sentence): speak(sentence)
            }
        }
    }

    private func refreshPhase() {
        guard isOn, connected, audio != nil else { return }
        if turns.hearing { phase = .hearing }
        else if turns.speaking { phase = .speaking }
        else if turns.runActive { phase = .thinking }
        else { phase = .listening }
    }
}

/// The socket the mic's audio goes to, read on the audio thread.
final class MicRoute: @unchecked Sendable {
    private let lock = NSLock()
    private var _socket: VoiceSocket?
    var socket: VoiceSocket? {
        get { lock.withLock { _socket } }
        set { lock.withLock { _socket = newValue } }
    }
}

extension VoiceContext {
    public static func text(_ transcript: Transcript) -> String {
        text(said: transcript.turns.suffix(4).reversed().flatMap { turn in
            ([turn.user].compactMap { $0 } + turn.lines).reversed().compactMap { line in
                switch line.kind {
                case .user(let text), .assistant(let text): return text
                default: return nil
                }
            }
        })
    }
}
