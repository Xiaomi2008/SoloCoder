import AgentClient
import Foundation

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
    /// Echo cancellation would not start with this mic and speaker: the mic
    /// is silenced while the reply plays, so talking over it does nothing.
    @Published public private(set) var echoCancelling = true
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

    var send: ((String) -> Void)?
    var cancelRun: (() -> Void)?

    private var turns = VoiceTurns()
    private var audio: VoiceAudio?
    private let mic = MicRoute()
    private var listen: VoiceSocket?
    private var speech: VoiceSocket?
    private var listenURL: URL?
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
        echoCancelling = true
        openJobs = []
        dropPending()
        turns = VoiceTurns()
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
            audio.muteWhileSpeaking = !listenWhileSpeaking
            try audio.start()
            self.audio = audio
            echoCancelling = audio.echoCancelling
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
        if turns.hearing { turns.turnDiscarded() }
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
        case "speech_started":
            heard = ""
            perform(turns.speechStarted(at: Date()))
        case "partial":
            heard = json["text"]?.stringValue ?? heard
        case "final":
            let text = json["text"]?.stringValue ?? ""
            heard = ""
            if !text.trimmingCharacters(in: .whitespaces).isEmpty { lastSent = text }
            perform(turns.turnEnded(text))
        case "discarded":
            heard = ""
            turns.turnDiscarded()
        case "error":
            problem = json["message"]?.stringValue
        default:
            break
        }
        refreshPhase()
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
        perform(turns.speechStarted(at: Date()))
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
        case .messageDelta(let delta):
            perform(turns.answerDelta(delta.delta))
        case .messageCompleted, .messageFailed:
            perform(turns.messageEnded())
        case .runCompleted, .runFailed, .runCancelled:
            perform(turns.runEnded())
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
        guard isOn, audio != nil else { return }
        if turns.hearing { phase = .hearing }
        else if turns.speaking { phase = .speaking }
        else if turns.runActive { phase = .thinking }
        else { phase = .listening }
    }
}

/// The socket the mic's audio goes to, read on the audio thread.
private final class MicRoute: @unchecked Sendable {
    private let lock = NSLock()
    private var _socket: VoiceSocket?
    var socket: VoiceSocket? {
        get { lock.withLock { _socket } }
        set { lock.withLock { _socket = newValue } }
    }
}
