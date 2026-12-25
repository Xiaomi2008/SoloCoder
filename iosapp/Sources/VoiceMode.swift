import AVFoundation
import SwiftUI

/// What voice mode needs to know of an answer as it is written.
enum SpokenReply: Equatable {
    case started, text(String), messageEnded, ended

    /// From an event of a run on the Mac.
    init?(_ event: JSON) {
        switch event["type"] as? String {
        case "run_started": self = .started
        case "message_delta": self = .text(event["delta"] as? String ?? "")
        case "message_completed", "message_failed": self = .messageEnded
        case "run_completed", "run_failed", "run_cancelled": self = .ended
        default: return nil
        }
    }

    /// For the chat's model. The Mac has its own (`openagent/prompts/voice.md`).
    static let note = """
        The person is talking to you by voice: their message is a live transcript, and your reply is read aloud as you write it. \
        Answer in plain spoken sentences, with no markdown, lists, tables, emoji, links or code. Keep it to one to three sentences \
        unless they ask for more. The transcript can mishear: read a word that looks wrong as the nearest thing that makes sense. \
        Answer in the language they spoke.
        """
}

/// Hands-free voice: the microphone goes to the speech server, what was said goes
/// to the chat or the Mac, and the answer is spoken as it comes. Who talks when is
/// `VoiceTurns`, the Mac app's own rules.
@MainActor
final class VoiceMode: ObservableObject {
    enum Phase: Equatable { case off, starting, listening, hearing, thinking, speaking }

    @Published private(set) var phase = Phase.off
    /// The words so far of the person talking.
    @Published private(set) var heard = ""
    @Published var problem: String?

    /// Where it is on: the chat, or one job's screen.
    private(set) var place = ""
    private var send: (String) -> Void = { _ in }
    private var cancel: () -> Void = {}
    private var said: () -> [String] = { [] }

    // Who talks when. Sound alone stops nothing, only words that are meant and are
    // not the reply's own: a phone is used where there is noise.
    private var turns = VoiceTurns()
    private var audio: VoiceAudio?
    private let mic = MicRoute()
    private var listen: SpeechSocket?
    private var speech: SpeechSocket?
    private var takesContext = false
    private var context = ""

    private var nextPiece = 0
    /// Pieces before this one were cancelled, and their audio is not played.
    private var liveFrom = 0
    private var arriving = -1
    private var rate = 24_000.0
    private var open = Set<Int>()
    private var pending: [String] = []
    private var check: Task<Void, Never>?

    func isOn(_ place: String) -> Bool { phase != .off && self.place == place }

    func start(_ place: String, send: @escaping (String) -> Void, cancel: @escaping () -> Void, said: @escaping () -> [String]) {
        stop()
        (self.place, self.send, self.cancel, self.said) = (place, send, cancel, said)
        problem = nil
        phase = .starting
        Task { await begin() }
    }

    func stop() {
        guard phase != .off else { return }
        phase = .off
        heard = ""
        mic.socket = nil
        listen?.close()
        speech?.close()
        (listen, speech) = (nil, nil)
        audio?.stop()
        audio = nil
        open = []
        dropPending()
        (send, cancel, said) = ({ _ in }, {}, { [] })
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func fail(_ error: Error) {
        guard phase != .off else { return }
        stop()
        problem = error.localizedDescription
    }

    private func begin() async {
        do {
            let server = SpeechServer.address
            guard !server.isEmpty, let hear = SpeechServer.url(server, "/v1/listen"), let say = SpeechServer.url(server, "/v1/tts") else {
                throw VoiceError.notSetUp
            }
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw VoiceError.denied }
            guard phase == .starting else { return }  // turned off while asking
            turns = VoiceTurns()
            (turns.cautious, turns.trusting, turns.steady, turns.deaf) = (true, true, true, !SpeechServer.talkOver)
            let mic = mic
            let audio = VoiceAudio { mic.socket?.send(audio: $0) }
            audio.onIdle = { [weak self] in self?.playbackIdle() }
            audio.onFailure = { [weak self] in self?.fail($0) }
            self.audio = audio
            try audio.start()

            let listen = SpeechSocket(hear), speech = SpeechSocket(say)
            (self.listen, self.speech) = (listen, speech)
            // Stricter than the server's own: hums and beeps passed for speech at 160 and
            // 0.5, and a soft "stop" or "停" is still heard at these.
            listen.send(["type": "start", "language": SpeechServer.language, "start_ms": 250, "vad_threshold": 0.8])
            follow(listen) { $0.listen === listen }
            follow(speech) { $0.speech === speech }
            UIApplication.shared.isIdleTimerDisabled = true
        } catch { fail(error) }
    }

    private func follow(_ socket: SpeechSocket, while current: @escaping (VoiceMode) -> Bool) {
        Task { [weak self] in
            do {
                while true {
                    let incoming = try await socket.next()
                    guard let self, current(self) else { return }
                    switch incoming {
                    case .audio(let data): if self.arriving >= self.liveFrom { self.audio?.play(data, rate: self.rate) }
                    case .message(let m): if socket === self.listen { self.heard(m) } else { self.spoke(m) }
                    case nil: break
                    }
                }
            } catch {
                if let self, current(self) { self.fail(error) }
            }
        }
    }

    // MARK: Listening

    private func heard(_ m: SpeechMessage) {
        switch m.type {
        case "ready":
            mic.socket = listen
            takesContext = m.context ?? false
            context = ""
            if phase == .starting { phase = .listening }
            sendContext()
        case "speech_started":
            heard = ""
            turns.sure = audio?.headphones ?? false
            perform(turns.speechStarted(at: Date()))
            if turns.unconfirmed { audio?.duck(true) }
        case "partial":
            let text = m.text ?? ""
            if VoiceContext.recites(text, context) { return }
            perform(turns.heardSoFar(text, at: Date()))
            // Not shown while it may be the reply's own words.
            if !turns.unconfirmed { heard = text }
        case "final":
            let text = m.text ?? ""
            heard = ""
            perform(turns.turnEnded(VoiceContext.recites(text, context) ? "" : text))
            audio?.duck(false)
        case "discarded":
            heard = ""
            audio?.duck(false)
            turns.turnDiscarded()
        case "error": problem = m.message
        default: break
        }
        refresh()
    }

    /// The words to expect go ahead of the turn they are for.
    private func sendContext() {
        guard takesContext else { return }
        let text = VoiceContext.text(said: said())
        guard text != context else { return }
        context = text
        listen?.send(["type": "context", "text": text])
    }

    // MARK: Speaking

    private func spoke(_ m: SpeechMessage) {
        let id = m.id.flatMap { Int($0) } ?? -1
        switch m.type {
        case "start": (arriving, rate) = (id, m.sample_rate ?? 24_000)
        case "end", "cancelled", "error":
            if m.type == "error" { problem = m.message }
            open.remove(id)
            sendPiece()
            if audio?.isPlaying != true { playbackIdle() }
        default: break
        }
    }

    /// The first sentence goes alone, for a quick start. Those written while it
    /// plays go together, as they sound better so (`SpeechPieces`).
    private func sendPiece() {
        guard let speech, !pending.isEmpty else { return }
        if open.isEmpty, (audio?.secondsQueued ?? 0) < 1.5, let piece = SpeechPieces.take(&pending) {
            open.insert(nextPiece)
            speech.send(["type": "speak", "id": String(nextPiece), "text": piece, "voice": "aiden"])
            nextPiece += 1
            sendContext()
        }
        guard !pending.isEmpty, check == nil else { return }
        check = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.check = nil
            self.sendPiece()
        }
    }

    private func dropPending() {
        pending = []
        check?.cancel()
        check = nil
    }

    private func playbackIdle() {
        guard open.isEmpty, pending.isEmpty else { return }
        turns.playbackFinished()
        refresh()
    }

    /// The button that stops the reply, as talking over it does.
    func interrupt() {
        guard turns.speaking || turns.runActive else { return }
        // Pressed, so it is meant, however long the work has gone on.
        if !turns.speaking { cancel() }
        perform(turns.interrupted(at: Date()))
        turns.turnDiscarded()
        refresh()
    }

    // MARK: The answer

    func observe(_ reply: SpokenReply) {
        guard phase != .off else { return }
        switch reply {
        case .started: turns.runStarted(at: Date()); sendContext()
        case .text(let text): perform(turns.answerDelta(text))
        case .messageEnded: perform(turns.messageEnded())
        case .ended: perform(turns.runEnded()); sendContext()
        }
        refresh()
    }

    private func perform(_ actions: [VoiceTurns.Action]) {
        for action in actions {
            switch action {
            case .stopSpeaking:
                liveFrom = nextPiece
                open = []
                dropPending()
                speech?.send(["type": "cancel"])
                audio?.stopPlayback()
            case .cancelRun: cancel()
            case .send(let text): send(text)
            case .speak(let sentence): pending.append(sentence); sendPiece()
            }
        }
    }

    private func refresh() {
        guard phase != .off, phase != .starting else { return }
        phase = turns.hearing ? .hearing : turns.speaking ? .speaking : turns.runActive ? .thinking : .listening
    }
}

/// The socket the microphone's audio goes to, read on the audio thread.
private final class MicRoute: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SpeechSocket?
    var socket: SpeechSocket? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

/// Above the message field while voice mode is on.
struct VoiceBar: View {
    @EnvironmentObject var voice: VoiceMode
    /// What the app waits for instead, such as an approval.
    var waiting: String?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title3).foregroundStyle(.accent)
                .symbolEffect(.variableColor.iterative, isActive: voice.phase == .hearing || voice.phase == .speaking).frame(width: 28)
            Text(voice.heard.isEmpty ? waiting ?? label : voice.heard).font(.subheadline).lineLimit(3)
                .foregroundStyle(voice.heard.isEmpty ? .secondary : .primary).frame(maxWidth: .infinity, alignment: .leading)
            if voice.phase == .speaking || voice.phase == .thinking {
                Button("Stop the reply", systemImage: "stop.fill") { voice.interrupt() }.labelStyle(.iconOnly).buttonStyle(.bordered)
            }
            Button("End") { voice.stop() }.buttonStyle(.bordered).accessibilityLabel("End voice mode")
        }
        .padding(.horizontal, 16).padding(.vertical, 10).frame(maxWidth: 760)
    }

    private var icon: String {
        switch voice.phase {
        case .thinking: "ellipsis"
        case .speaking: "speaker.wave.3.fill"
        case .hearing: "waveform"
        default: "mic.fill"
        }
    }

    private var label: String {
        switch voice.phase {
        case .off, .starting: "Connecting…"
        case .listening: "Listening. Just talk."
        case .hearing: "Listening…"
        case .thinking: "Working on it…"
        case .speaking: SpeechServer.talkOver ? "Speaking. Talk to interrupt." : "Speaking…"
        }
    }
}
