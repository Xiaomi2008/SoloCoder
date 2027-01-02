import AgentClient
import Foundation
import os

/// Live mode: one model hears the person, sees the screen and talks, all at once
/// (`voice_server/live/`). It works the Mac by handing requests to the pilot, and
/// says what the pilot reports.
///
/// `AppModel` owns one and gives it a way to send a request and to stop the run.
/// What to do with a request, and when, is `LiveHands`.
@MainActor
public final class LiveMode: ObservableObject {
    public enum Phase: Equatable, Sendable { case off, starting, listening, speaking }

    @Published public private(set) var phase: Phase = .off
    /// While starting: what is being waited for.
    @Published public private(set) var loading = ""
    /// What it is saying, or said last.
    @Published public private(set) var said = ""
    /// The last request it handed over.
    @Published public private(set) var asked = ""
    @Published public var problem: String?

    public var isOn: Bool { phase != .off }

    public var title: String {
        switch phase {
        case .off: return "Off"
        case .starting: return "Starting live mode…"
        case .listening: return "Live"
        case .speaking: return "Speaking"
        }
    }

    public var detail: String {
        if phase == .starting { return loading }
        if !said.isEmpty { return said }
        return asked.isEmpty ? "go ahead and talk" : "“\(asked)”"
    }

    /// Nil when it went, else why not.
    var send: ((String) -> AppModel.SendBlock?)?
    var cancelRun: (() -> Void)?
    var onReady: (() -> Void)?
    var onEnd: (() -> Void)?

    private var hands = LiveHands()
    private var socket: VoiceSocket?
    private var audio: VoiceAudio?
    private let mic = MicRoute()
    private let eyes = LiveEyes()
    private var looking: Task<Void, Never>?
    private var sayingNew = true
    private static let rate = 24_000.0
    private static let connectWithin: Duration = .seconds(8)
    private static let log = Logger(subsystem: "dev.solocoder.app", category: "live")

    public init() {}

    func start() {
        guard phase == .off else { return }
        problem = nil
        said = ""
        asked = ""
        loading = ""
        hands = LiveHands()
        phase = .starting
        Task { await begin() }
    }

    public func stop() {
        guard phase != .off else { return }
        phase = .off
        looking?.cancel()
        looking = nil
        mic.socket = nil
        socket?.send(["type": "stop"])
        socket?.close()
        socket = nil
        audio?.stop()
        audio = nil
        onEnd?()
    }

    func fail(_ why: String) {
        guard isOn else { return }
        stop()
        problem = why
    }

    private func begin() async {
        do {
            let url = try VoiceServerSettings.liveEndpoint(VoiceServerSettings.url)
            guard LiveEyes.allowed else {
                LiveEyes.ask()
                return fail("it needs to see the screen. Allow SoloCoder in System Settings → Privacy & Security → Screen & System Audio Recording, then open SoloCoder again")
            }
            guard await VoiceAudio.requestMicrophone() else { throw VoiceAudioError.microphoneDenied }
            let picture = await eyes.picture()
            guard phase == .starting else { return }  // turned off meanwhile

            let socket = VoiceSocket(url: url, apiKey: VoiceServerSettings.apiKey ?? "")
            self.socket = socket
            var hello: [String: Any] = ["type": "start"]
            hello["picture"] = picture
            socket.send(hello)
            consume(socket)
            Task { [weak self] in
                try? await Task.sleep(for: Self.connectWithin)
                guard let self, self.socket === socket, self.phase == .starting, self.loading.isEmpty else { return }
                self.fail("no answer from live mode's server at \(url.host ?? "")")
            }

            let audio = VoiceAudio()
            let mic = self.mic
            audio.onMic = { data in mic.socket?.send(audio: data) }
            audio.onPlaybackIdle = { [weak self] in
                Task { @MainActor in if self?.phase == .speaking { self?.phase = .listening } }
            }
            audio.onFailure = { [weak self] why in Task { @MainActor in self?.fail(why) } }
            audio.muteWhileSpeaking = !VoiceServerSettings.listenWhileSpeaking
            await audio.prepare()
            guard phase == .starting || phase == .listening, self.socket === socket else { return audio.stop() }
            try audio.start()
            self.audio = audio
        } catch {
            fail((error as? VoiceServerError)?.description ?? (error as? VoiceAudioError)?.description ?? error.localizedDescription)
        }
    }

    private func consume(_ socket: VoiceSocket) {
        Task { [weak self] in
            do {
                for try await message in socket.incoming() {
                    guard let self, self.socket === socket else { return }
                    self.received(message, on: socket)
                }
            } catch {
                guard let self, self.socket === socket else { return }
                self.fail((error as? VoiceServerError)?.description ?? error.localizedDescription)
            }
        }
    }

    private func received(_ message: VoiceSocket.Incoming, on socket: VoiceSocket) {
        guard case .json(let json) = message else {
            if case .audio(let data) = message, let audio {
                audio.play(pcm16: data, rate: Self.rate)
                phase = .speaking
            }
            return
        }
        let text = json["text"]?.stringValue ?? ""
        switch json["type"]?.stringValue {
        case "loading":
            loading = json["what"]?.stringValue ?? ""
        case "ready":
            // Again after the server had to begin a new session: nothing to do then.
            mic.socket = socket
            guard phase == .starting else { return }
            phase = .listening
            look(for: socket)
            onReady?()
        case "say":
            said = sayingNew ? text.trimmingCharacters(in: .whitespaces) : said + text
            sayingNew = false
        case "said":
            sayingNew = true
        case "do":
            let task = json["task"]?.stringValue ?? "", command = json["cmd"]?.stringValue ?? ""
            Self.log.notice("handed over: \(command, privacy: .public), \(task.count) characters")
            asked = task
            sayingNew = true
            perform(hands.asked(command, task))
        case "closed":
            fail(json["message"]?.stringValue ?? "the server ended it")
        default:
            break
        }
    }

    private func look(for socket: VoiceSocket) {
        looking = Task { [weak self, eyes] in
            var last: String?
            while !Task.isCancelled {
                let next = ContinuousClock.now + .seconds(1)
                if let picture = await eyes.picture(), picture != last {
                    last = picture
                    guard self?.socket === socket else { return }
                    socket.send(["type": "picture", "jpeg": picture])
                }
                try? await Task.sleep(until: next, clock: .continuous)
            }
        }
    }

    private func perform(_ actions: [LiveHands.Action]) {
        for action in actions {
            switch action {
            case .stopSpeaking: audio?.stopPlayback()
            case .cancelRun: cancelRun?()
            case .send(let task):
                switch send?(task) {
                case nil: break
                case .busy: hands.refused(task)
                case let block?:
                    _ = hands.runEnded()
                    tell(block.reason)
                }
            }
        }
    }

    /// Have it say something.
    private func tell(_ words: String) {
        socket?.send(["type": "tell", "text": words])
    }

    // MARK: the run

    /// An event of the run on screen.
    func observe(_ event: AgentEvent) {
        guard isOn else { return }
        switch event {
        case .runStarted: perform(hands.runStarted())
        case .messageCompleted(let message): tell(message.outputText)
        case .permissionRequested: tell("I need your OK for that. Please answer in SoloCoder's window.")
        case .runFailed:
            tell("Something went wrong, so I stopped. The reason is in SoloCoder's window.")
            perform(hands.runEnded())
        case .runCompleted, .runCancelled: perform(hands.runEnded())
        default: break
        }
    }

    /// The run never started, so no event says so.
    func startFailed() {
        guard isOn else { return }
        tell("I could not start on that. The reason is in SoloCoder's window.")
        _ = hands.runEnded()
    }
}
