import AVFoundation
import SwiftUI

/// Live mode: one model hears the person, sees through the camera and talks, all at
/// once (`voice_server/live/`). What it cannot know or do itself, such as the weather or
/// a timer, it hands over: `Store` asks the chat's kind of model, with the chat's tools,
/// and the live model says what came of it. That part is kept as a chat.
@MainActor
final class LiveTalk: ObservableObject {
    enum Phase: Equatable { case off, starting, listening, speaking }

    @Published private(set) var phase = Phase.off
    /// While starting: what is being waited for.
    @Published private(set) var loading = ""
    /// What it is saying, or said last.
    @Published private(set) var said = ""
    @Published private(set) var camera: LiveCamera?
    @Published private(set) var front = false
    @Published var muted = false { didSet { mic.muted = muted } }
    @Published var problem: String?
    /// What it handed over, while that is being done.
    @Published private(set) var doing = ""

    private var audio: VoiceAudio?
    private var socket: SpeechSocket?
    private let mic = LiveMic()
    private var sayingNew = true
    private var changingCamera = false
    private static let rate = 24_000.0
    private let store: Store
    /// The chat of this talk's requests, and those that wait for the one being done.
    private var chat: UUID?
    private var waiting: [String] = []
    private var lastPicture: Data?

    init(store: Store? = nil) { self.store = store ?? .shared }

    /// It fits beside the live model on the same cards; a larger one would push it out.
    private static let worker = "Qwen4-35B-A3B"
    static func worker(of models: [Model], chosen: String) -> String {
        (models.first { $0.id == worker } ?? models.first { $0.loaded })?.id ?? chosen
    }

    func start() {
        guard phase == .off else { return }
        (problem, said, loading, sayingNew, muted) = (nil, "", "", true, false)
        (chat, waiting, doing, lastPicture) = (nil, [], "", nil)
        phase = .starting
        store.onReply = { [weak self] in self?.observe($0) }
        if store.models.isEmpty { Task { await store.refreshModels() } }
        Task { await begin() }
    }

    func stop() {
        guard phase != .off else { return }
        phase = .off
        // What is being done goes on, and its answer is in the chat.
        store.onReply = nil
        (waiting, doing) = ([], "")
        mic.socket = nil
        socket?.send(["type": "stop"])
        socket?.close()
        socket = nil
        camera?.stop()
        camera = nil
        audio?.stop()
        audio = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func fail(_ why: String) {
        guard phase != .off else { return }
        stop()
        problem = why
    }

    private func begin() async {
        do {
            let server = SpeechServer.address
            guard !server.isEmpty, let url = SpeechServer.live(server) else { throw VoiceError.notSetUp }
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw VoiceError.denied }
            guard phase == .starting else { return }  // closed while asking
            let mic = mic
            mic.listensWhileSpeaking = SpeechServer.talkOver
            let audio = VoiceAudio { mic.heard($0) }
            audio.onIdle = { [weak self] in
                self?.mic.speaking = false
                if self?.phase == .speaking { self?.phase = .listening }
            }
            audio.onFailure = { [weak self] in self?.fail($0.localizedDescription) }
            self.audio = audio
            try audio.start()
            let socket = SpeechSocket(url)
            self.socket = socket
            // Always with a picture: a talk begun without one could not see later.
            socket.send(["type": "start", "hands": "phone", "picture": LiveCamera.off.base64EncodedString()])
            follow(socket)
            UIApplication.shared.isIdleTimerDisabled = true
        } catch { fail(error.localizedDescription) }
    }

    private func follow(_ socket: SpeechSocket) {
        Task { [weak self] in
            do {
                while true {
                    let incoming = try await socket.next()
                    guard let self, self.socket === socket else { return }
                    switch incoming {
                    case .audio(let data):
                        self.mic.speaking = true
                        self.audio?.play(data, rate: Self.rate)
                        self.phase = .speaking
                    case .message(let m): self.received(m, on: socket)
                    case nil: break
                    }
                }
            } catch {
                if let self, self.socket === socket {
                    self.fail(error as? VoiceError == .unreachable ? "Live mode's server does not answer. Is Tailscale on, on this device and on the computer?" : error.localizedDescription)
                }
            }
        }
    }

    private func received(_ m: SpeechMessage, on socket: SpeechSocket) {
        switch m.type {
        case "loading": loading = m.what ?? ""
        case "ready":
            // Again after the server had to begin a new session.
            mic.socket = socket
            if phase == .starting { phase = .listening }
        case "say":
            let text = m.text ?? ""
            said = sayingNew ? text.trimmingCharacters(in: .whitespaces) : said + text
            sayingNew = false
        case "said": sayingNew = true
        case "do": asked(m.cmd ?? "", m.task ?? "")
        case "closed": fail(m.message ?? "The server ended it.")
        default: break
        }
    }

    // MARK: What it hands over

    /// One thing at a time, in turn. An answer in progress is stopped only when asked
    /// to: half done, a timer could be set twice.
    private func asked(_ command: String, _ task: String) {
        let task = task.trimmingCharacters(in: .whitespacesAndNewlines)
        sayingNew = true
        switch command {
        case "stop":
            waiting = []
            audio?.stopPlayback()
            if !doing.isEmpty { store.stop() }
        case "replace" where !task.isEmpty:
            waiting = [task]
            if doing.isEmpty { next() } else { store.stop() }
        case "new" where !task.isEmpty, "also" where !task.isEmpty:
            waiting.append(task)
            if doing.isEmpty { next() }
        default: break
        }
    }

    private func next() {
        // The chat may be writing an answer of its own from before: `observe` comes back here.
        guard !waiting.isEmpty, store.answering == nil else { return }
        doing = waiting.removeFirst()
        chat = store.work(doing, image: camera == nil ? nil : lastPicture, in: chat,
                          model: Self.worker(of: store.models, chosen: store.model), note: Self.note)
    }

    private func observe(_ reply: SpokenReply) {
        guard phase != .off, reply == .ended else { return }
        if !doing.isEmpty, let answer = store.conversations.first(where: { $0.id == chat })?.messages.last, answer.role == .assistant {
            if let words = Self.report(answer) { socket?.send(["type": "tell", "text": words]) }
        }
        doing = ""
        next()
    }

    /// What it should say of an answer. Nil when it was stopped.
    static func report(_ answer: Message) -> String? {
        if answer.problem == "Stopped." { return nil }
        let text = answer.text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if answer.problem != nil || text.isEmpty { return "That did not work. The reason is in the chat." }
        return text
    }

    static let note = """
        This request comes from a live voice talk: another model talks with the person, handed you this, and will read your whole answer aloud. \
        Write only the words to be spoken, never your reasoning or anything about the request. Give one or two short sentences, under 60 words, with the answer itself: no links, sources, lists or symbols, and units in words, such as \
        72 degrees. When something needed is missing, such as the city for the weather, ask for it in one short question. \
        Use the web tools for anything that changes. When you have no tool for it, say what to turn on in this app's Settings: \
        Web search needs a Tavily key; Calendar, Reminders, Timers and alarms, and Email and text drafts have switches. \
        If a picture is attached, it is what the camera shows now. Answer in the language of the request: 中文的请求，用中文回答。
        """

    // MARK: The camera

    func toggleCamera() { Task { await use(camera: camera == nil, front: front) } }
    func flip() { Task { await use(camera: true, front: !front) } }

    private func use(camera on: Bool, front: Bool) async {
        guard phase != .off, !changingCamera else { return }
        changingCamera = true
        problem = nil
        defer { changingCamera = false }
        guard on else {
            camera?.stop()
            camera = nil
            show(LiveCamera.off)
            return
        }
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            problem = "Allow SoloCoder to use the camera in this device's Settings."
            return
        }
        let used = camera ?? LiveCamera { [weak self] jpeg in Task { @MainActor in self?.saw(jpeg) } }
        let works = await used.start(front: front)
        guard works, phase != .off else {
            used.stop()
            camera = nil
            show(LiveCamera.off)
            if !works { problem = "The camera would not start." }
            return
        }
        (camera, self.front) = (used, front)
    }

    /// One may still be on its way when the camera is turned off.
    private func saw(_ jpeg: Data) { if camera != nil { lastPicture = jpeg; show(jpeg) } }
    private func show(_ jpeg: Data) { socket?.send(["type": "picture", "jpeg": jpeg.base64EncodedString()]) }
}

/// Where the microphone's sound goes, asked on the audio thread. The model lives by
/// the second of sound: it gets silence, never nothing, or it would stop mid-word.
final class LiveMic: @unchecked Sendable {
    private let lock = NSLock()
    private var state: (socket: SpeechSocket?, muted: Bool, speaking: Bool, over: Bool) = (nil, false, false, true)

    var socket: SpeechSocket? { get { lock.withLock { state.socket } } set { lock.withLock { state.socket = newValue } } }
    var muted: Bool { get { lock.withLock { state.muted } } set { lock.withLock { state.muted = newValue } } }
    var speaking: Bool { get { lock.withLock { state.speaking } } set { lock.withLock { state.speaking = newValue } } }
    var listensWhileSpeaking: Bool { get { lock.withLock { state.over } } set { lock.withLock { state.over = newValue } } }

    func passes(_ sound: Data) -> Data {
        lock.withLock { state.muted || (state.speaking && !state.over) } ? Data(count: sound.count) : sound
    }
    func heard(_ sound: Data) { socket?.send(audio: passes(sound)) }
}

/// The whole screen while live mode is on.
struct LiveScreen: View {
    @EnvironmentObject var live: LiveTalk
    @EnvironmentObject var store: Store

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let camera = live.camera { CameraPreview(camera: camera, front: live.front).ignoresSafeArea().accessibilityHidden(true) }
            else {
                Image(systemName: "waveform").font(.system(size: 96, weight: .light)).foregroundStyle(.accent)
                    .symbolEffect(.variableColor.iterative, isActive: live.phase == .speaking || live.phase == .starting)
                    .accessibilityHidden(true)
            }
            VStack(spacing: 16) {
                Label(title, systemImage: live.muted ? "mic.slash.fill" : "circle.fill").labelStyle(LiveLabel(on: live.phase != .starting && !live.muted))
                    .padding(.top, 8)
                Spacer()
                if !live.doing.isEmpty, store.ask == nil {
                    HStack(spacing: 10) { ProgressView().tint(.white); Text(live.doing).font(.subheadline).lineLimit(2).foregroundStyle(.white) }
                        .padding(.horizontal, 16).padding(.vertical, 10).background(.black.opacity(0.55), in: Capsule()).accessibilityElement(children: .combine)
                }
                if let ask = store.ask { PhoneAskCard(ask: ask) { store.decide($0) }.id(ask.id).clipShape(RoundedRectangle(cornerRadius: 16)) }
                if let problem = live.problem { caption(problem).foregroundStyle(.orange) }
                else if !live.said.isEmpty { caption(live.said) }
                else if live.phase == .listening { caption("Go ahead and talk. Turn the camera on to show it something.") }
                HStack(spacing: 22) {
                    button(live.camera == nil ? "Turn the camera on" : "Turn the camera off", live.camera == nil ? "video.slash.fill" : "video.fill", lit: live.camera != nil) { live.toggleCamera() }
                    if live.camera != nil { button("Other camera", "arrow.triangle.2.circlepath.camera.fill") { live.flip() } }
                    button(live.muted ? "Unmute" : "Mute", live.muted ? "mic.slash.fill" : "mic.fill", lit: live.muted) { live.muted.toggle() }
                    Button("End live mode", systemImage: "xmark") { live.stop() }
                        .labelStyle(.iconOnly).font(.title2.weight(.semibold)).foregroundStyle(.white).frame(width: 60, height: 60).background(.red, in: Circle())
                }
                .disabled(live.phase == .off)
                .padding(.bottom, 12)
            }
            .padding(.horizontal, 20)
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .sheet(item: Binding(get: { store.draft }, set: { if $0 == nil { store.closeDraft("The user closed it without sending.") } })) { draft in
            DraftSheet(draft: draft) { store.closeDraft($0) }.ignoresSafeArea().interactiveDismissDisabled()
        }
    }

    private var title: String {
        switch live.phase {
        case .off, .starting: live.loading.isEmpty ? "Connecting…" : live.loading.prefix(1).uppercased() + live.loading.dropFirst() + "…"
        case .listening: live.muted ? "Muted" : "Live"
        case .speaking: "Speaking"
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.title3).multilineTextAlignment(.center).lineLimit(6).foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 10).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16)).frame(maxWidth: 640)
    }

    private func button(_ title: String, _ icon: String, lit: Bool = false, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: icon, action: action).labelStyle(.iconOnly).font(.title2)
            .foregroundStyle(lit ? .black : .white).frame(width: 60, height: 60).background(lit ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.22)), in: Circle())
    }
}

private struct LiveLabel: LabelStyle {
    let on: Bool
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon.font(.caption).foregroundStyle(on ? .green : .secondary)
            configuration.title.font(.subheadline.weight(.semibold)).foregroundStyle(.white)
        }
        .padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.55), in: Capsule())
    }
}
