import UIKit
import WatchConnectivity

/// Answers the Apple Watch app, which has no connection of its own: a watch cannot be on
/// Tailscale. iOS wakes the app for each question, also with the phone locked in a pocket.
@MainActor
final class WatchRelay: NSObject {
    static let shared = WatchRelay(store: .shared, mac: .shared)

    let store: Store, mac: MacStore
    private var background = UIBackgroundTaskIdentifier.invalid
    private var letGo: Task<Void, Never>?
    private var ear: WatchEar?
    private var voice: WatchVoice?

    init(store: Store, mac: MacStore) { (self.store, self.mac) = (store, mac) }

    func start() {
        #if targetEnvironment(simulator)
        SimulatorWire.serve { await WatchRelay.shared.reply(to: $0) }
        #endif
        guard WCSession.isSupported() else { return }  // an iPad has no watch
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Keeps the app awake and the Mac connected while the watch is asking, and a little longer.
    private func hold() {
        let before = background
        background = UIApplication.shared.beginBackgroundTask { MainActor.assumeIsolated { WatchRelay.shared.release() } }
        if before != .invalid { UIApplication.shared.endBackgroundTask(before) }
        letGo?.cancel()
        letGo = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { self?.release() }
        }
    }

    private func release() {
        letGo?.cancel()
        ear?.close()
        voice?.close()
        (ear, voice) = (nil, nil)
        // Cut off by iOS, the connection would look alive when the app wakes.
        if UIApplication.shared.applicationState == .background { mac.disconnect() }
        if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        background = .invalid
    }

    func reply(to data: Data) async -> Data {
        guard let request = try? JSONDecoder().decode(WatchRequest.self, from: data) else {
            return WatchPage(problem: "The apps on the watch and the iPhone do not match. Install SoloCoder again.").encoded()
        }
        hold()
        if let speak = request.speak { return await read(speak).encoded() }
        var page = if let sound = request.sound { await hear(sound, at: request.place) } else { await answer(request) }
        var out = page.encoded()
        if out.count > WatchPage.room { page.lines = page.lines.suffix(1); out = page.encoded() }
        return request.act == nil && request.have == WatchPage.mark(out) ? Data() : out
    }

    /// One stretch of what is said on the watch. When it is over, it is sent as if typed.
    private func hear(_ sound: WatchRequest.Sound, at place: WatchRequest.Place) async -> WatchPage {
        func failed(_ why: String) -> WatchPage {
            var page = page(place)
            page.problem = why
            return page
        }
        if ear?.id != sound.id {
            ear?.close()
            ear = nil
            guard sound.part == 0 else { return failed("Your iPhone lost what you said. Say it again.") }
            // Known before a word is said, not after.
            if case .chat = place, let why = cannotChat { return failed(why) }
            if case .job = place { mac.connect() }
            do { ear = try WatchEar(sound.id, said: said(at: place)) } catch { return failed(error.localizedDescription) }
        }
        guard let ear else { return failed("Say it again.") }
        // A stretch asked for twice, as its answer was lost, is heard and sent once.
        if let sending = ear.sending { return await sending.value }
        await ear.take(sound)
        if let sending = ear.sending { return await sending.value }
        switch ear.end {
        case nil: return WatchPage(place: place, heard: ear.heard)
        case .failed(let why): return failed(why)
        case .said(""): return failed("I did not hear any words.")
        case .said(let text):
            let sending = Task {
                var page = await self.answer(WatchRequest(place: place, act: .send(text)), spoken: true)
                if let problem = page.problem { page.problem = problem + "\n\nYou said: " + text }
                return page
            }
            ear.sending = sending
            return await sending.value
        }
    }

    private func read(_ speak: WatchRequest.Speak) async -> WatchSound {
        if voice?.id != speak.id {
            voice?.close()
            voice = nil
            guard speak.from == 0 else { return .init(state: .failed, body: Data("Your iPhone lost the rest of it.".utf8)) }
            do { voice = try WatchVoice(speak.id, speak.text) } catch { return .init(state: .failed, body: Data(error.localizedDescription.utf8)) }
        }
        return await voice?.next(from: speak.from) ?? .init(state: .done, body: Data())
    }

    /// Lately said there, the latest first.
    private func said(at place: WatchRequest.Place) -> [String] {
        switch place {
        case .home: []
        case .chat(let id): (store.conversations.first { $0.id == id }?.messages ?? []).suffix(8).reversed().map(\.text)
        case .job(let session): mac.said(in: session)
        }
    }

    private var cannotChat: String? {
        if store.answering != nil { return "It is still answering. Stop it first, or wait." }
        if store.onReply != nil { return "The iPhone is in voice mode." }
        return nil
    }

    func answer(_ request: WatchRequest, spoken: Bool = false) async -> WatchPage {
        var place = request.place
        var wrong: String?
        switch place {
        case .home:
            mac.connect()
            if store.models.isEmpty { Task { await store.refreshModels() } }
        case .chat(let id):
            if store.models.isEmpty { await store.refreshModels() }
            switch request.act {
            case .send(let text):
                if let why = cannotChat { wrong = why }
                else if store.model.isEmpty { wrong = store.modelsProblem ?? "Choose a model on the iPhone first." }
                else { place = .chat(store.send(text, fromWatch: id, spoken: spoken)) }
            case .stop: if id == store.answering { store.stop() }
            case .answer(let ask, let yes): if store.ask?.id.uuidString == ask { store.decide(yes) } else { wrong = Self.late }
            case .model(let model): if store.models.contains(where: { $0.id == model }) { store.model = model }
            case .folder, nil: break
            }
        case .job(let session):
            mac.connect()
            // Not known here: iOS may have closed the app since the watch opened it.
            let unread = session.map { request.fresh || mac.jobs[$0] == nil } ?? false
            if request.fresh || unread || request.act != nil { await connected() }
            if unread, let session, mac.status == .connected { await mac.open(session) }
            // The watch may still show a job of a Mac that is no longer the one in use.
            let missing = mac.status == .connected && session.map { mac.jobs[$0] == nil } ?? false
            if missing { wrong = mac.problem ?? "That job is not on this Mac." }
            if missing || request.act != nil { mac.problem = nil }
            switch missing ? nil : request.act {
            case .send(let text):
                // A job goes on in the folder it began in.
                if let last = mac.runs.last(where: { $0.session == session }), mac.folders.contains(last.folder) { mac.folder = last.folder }
                if mac.status != .connected { wrong = Self.away(mac) }
                else if mac.folder.isEmpty { wrong = "Share a folder on the Mac first." }
                else if let id = await mac.send(text, to: session, spoken: spoken) { place = .job(id) }
            case .stop: if let session { await mac.stop(session) }
            case .answer(let id, let yes):
                if let ask = mac.asks.first(where: { $0.id == id }) { await mac.answer(ask, yes, checked: true) } else { wrong = Self.late }
            case .folder(let folder): if mac.folders.contains(folder) { mac.folder = folder }
            case .model(let model): if model.isEmpty || mac.models.contains(where: { $0.id == model }) { mac.model = model }
            case nil: break
            }
            if request.act != nil, let problem = mac.problem { (wrong, mac.problem) = (problem, nil) }
        }
        var page = page(place)
        page.problem = wrong
        return page
    }

    private static let late = "That was already answered, or has gone."
    private static func away(_ mac: MacStore) -> String {
        switch mac.status {
        case .unpaired: "Pair your Mac in SoloCoder on the iPhone."
        case .connecting, .connected: "Connecting to the Mac…"
        case .failed(let why): why
        }
    }

    private func connected() async {
        for _ in 0..<80 where mac.status == .connecting { try? await Task.sleep(for: .milliseconds(100)) }
    }

    // MARK: Pages

    func page(_ place: WatchRequest.Place) -> WatchPage {
        var page = WatchPage(place: place)
        switch place {
        case .home:
            page.chats = store.conversations.sorted { $0.updated > $1.updated }.prefix(12).map {
                .init(place: .chat($0.id), title: $0.title, updated: $0.updated, working: store.answering == $0.id, asking: store.answering == $0.id && store.ask != nil)
            }
            var seen = Set<String>()
            for session in mac.runs.reversed().map(\.session) + mac.saved.map(\.id) where seen.insert(session).inserted && seen.count <= 12 {
                page.jobs.append(.init(place: .job(session), title: String(mac.title(session).prefix(60)),
                                       updated: mac.saved.first { $0.id == session }?.updated ?? Date(timeIntervalSince1970: 0),
                                       working: mac.working(session) != nil, asking: ask(in: session) != nil))
            }
            if mac.status != .connected { page.macNote = Self.away(mac) }
        case .chat(let id):
            let chat = store.conversations.first { $0.id == id }
            page.title = chat?.title ?? "New chat"
            page.lines = WatchPage.fit((chat?.messages ?? []).suffix(12).flatMap(Self.lines))
            if let id, store.answering == id {
                let last = chat?.messages.last
                page.working = store.draft != nil ? "Finish it on your iPhone." : store.loadingModel ? "Loading the model…" : last?.text.isEmpty == false ? "Answering…" : "Thinking…"
                page.ask = store.ask.map { .init(id: $0.id.uuidString, title: $0.title, parts: [.init(label: "", text: $0.lines.joined(separator: "\n"))]) }
            }
            page.models = store.models.map { .init(id: $0.id, name: $0.id) }
            page.model = store.model
        case .job(let session):
            page.title = session.map(mac.title) ?? "New job"
            page.lines = WatchPage.fit((session.flatMap { mac.jobs[$0]?.steps } ?? []).suffix(30).compactMap(Self.line))
            if let session, let run = mac.working(session) {
                page.working = "Working…"
                page.ask = ask(in: session).map { Self.ask($0, folder: run.folder) }
            }
            if mac.status != .connected { page.macNote = Self.away(mac) }
            page.models = mac.models.isEmpty ? [] : [.init(id: "", name: "The Mac's choice")] + mac.models.map { .init(id: $0.id, name: $0.name) }
            page.model = mac.model
            page.folders = mac.folders.map { .init(id: $0, name: URL(filePath: $0).lastPathComponent) }
            page.folder = mac.folder
        }
        if let ask = page.ask, ask.parts.reduce(0, { $0 + $1.text.utf8.count }) > 24_000 {
            page.ask?.parts = []
            page.ask?.tooLong = true
        }
        return page
    }

    private func ask(in session: String) -> Ask? { mac.asks.first { a in mac.runs.contains { $0.id == a.run && $0.session == session } } }

    static func ask(_ ask: Ask, folder: String) -> WatchPage.Ask {
        .init(id: ask.id, title: ask.title, parts: ask.parts.map { .init(label: $0.label, text: $0.text) } + [.init(label: "In", text: folder)], locked: ask.needsFace)
    }

    static func lines(_ m: Message) -> [WatchPage.Line] {
        var out: [WatchPage.Line] = []
        func add(_ kind: WatchPage.Line.Kind, _ text: String) {
            if !text.isEmpty { out.append(.init(id: "\(m.id)-\(out.count)", kind: kind, text: text)) }
        }
        if m.role == .user { add(.user, m.text.isEmpty ? "Picture" : m.text); return out }
        for round in m.rounds ?? [] {
            add(.answer, round.text)
            for call in round.calls { add(.step, call.title) }
        }
        add(.answer, m.text)
        add(.problem, m.problem ?? "")
        return out
    }

    static func line(_ step: Step) -> WatchPage.Line? {
        let made: (WatchPage.Line.Kind, String)? = switch step.kind {
        case .user: (.user, step.text.isEmpty ? "Picture" : step.text)
        case .text: (.answer, step.text)
        case .thinking: nil
        case .note: (.note, step.text)
        case .problem: (.problem, step.text)
        case .tool(let name, let state):
            (.step, (state == .failed ? "✗ " : state == .done ? "✓ " : "… ") + name.replacingOccurrences(of: "_", with: " ") + " " + step.text.prefix(120))
        }
        return made.flatMap { $0.1.isEmpty ? nil : .init(id: step.id, kind: $0.0, text: $0.1) }
    }
}

/// One thing said on the watch: its sound goes on to the speech server, which hears
/// Chinese, English and both in one sentence, and when the person is done.
@MainActor
final class WatchEar {
    enum End: Equatable { case said(String), failed(String) }

    let id: UUID
    private(set) var heard = ""
    private(set) var end: End?
    /// Its words on their way to the chat or the Mac.
    var sending: Task<WatchPage, Never>?
    private let socket: SpeechSocket
    private let context: String
    private var part = -1
    private var turns = 0
    private var finishing = false

    init(_ id: UUID, said: [String]) throws {
        let server = SpeechServer.address
        guard !server.isEmpty, let url = SpeechServer.url(server, "/v1/listen") else {
            throw VoiceError.said("Add your speech server in SoloCoder's Settings on the iPhone first.")
        }
        self.id = id
        context = VoiceContext.text(said: said)
        socket = SpeechSocket(url)
        // More patient than voice mode: here the next word cannot be added after the end.
        socket.send(["type": "start", "language": SpeechServer.language, "context": context, "start_ms": 250, "vad_threshold": 0.8,
                     "preroll_ms": 480, "stop_ms": 700, "hold_ms": 1500, "max_silence_ms": 2500])
        Task { [weak self, socket] in
            do {
                while self?.end == nil {
                    if case .message(let m) = try await socket.next() { self?.got(m) }
                }
            } catch { if self?.end == nil { self?.end = .failed(error.localizedDescription) } }
            socket.close()
        }
    }

    func close() {
        if end == nil { end = .said("") }
        socket.close()
    }

    func take(_ sound: WatchRequest.Sound) async {
        if sound.part > part, end == nil {
            part = sound.part
            socket.send(audio: MuLaw.decode(sound.audio))
        }
        guard sound.last else { return }
        if !finishing, end == nil {
            finishing = true
            socket.send(["type": "flush"])
            // Answered once all of the sound was gone through: without a turn by then, nothing was said.
            socket.send(["type": "stop"])
        }
        for _ in 0..<160 where end == nil { try? await Task.sleep(for: .milliseconds(50)) }
        if end == nil { end = .failed("The speech server took too long.") }
    }

    private func got(_ m: SpeechMessage) {
        guard end == nil else { return }
        let text = m.text ?? "", real = !VoiceContext.recites(text, context)
        switch m.type {
        case "speech_started": turns += 1
        case "partial": if real { heard = text }
        case "final" where real && !text.isEmpty: end = .said(text)
        // A cough, or a door.
        case "final", "discarded":
            turns -= 1
            heard = ""
            if finishing { end = .said("") }
        case "stopped": if turns <= 0 { end = .said("") }
        case "error": end = .failed(m.message ?? "The speech server had a problem.")
        default: break
        }
    }
}

/// An answer read aloud by the speech server, for the watch to fetch.
@MainActor
final class WatchVoice {
    let id: UUID
    private let socket: SpeechSocket
    private var sound = Data()
    private var rate = 24_000
    private var left: Int
    private var problem: String?

    init(_ id: UUID, _ text: String) throws {
        let server = SpeechServer.address
        guard !server.isEmpty, let url = SpeechServer.url(server, "/v1/tts") else { throw VoiceError.notSetUp }
        self.id = id
        var cutter = SpokenSentences(), pieces: [String] = []
        var sentences = cutter.feed(text) + cutter.finish()
        while let piece = SpeechPieces.take(&sentences) { pieces.append(piece) }
        left = pieces.count
        socket = SpeechSocket(url)
        for (i, piece) in pieces.enumerated() { socket.send(["type": "speak", "id": String(i), "text": piece, "voice": "aiden"]) }
        Task { [weak self, socket] in
            do {
                while let self, self.left > 0, self.problem == nil {
                    switch try await socket.next() {
                    case .audio(let pcm): self.sound += MuLaw.encode(pcm)
                    case .message(let m):
                        if m.type == "start", let rate = m.sample_rate { self.rate = Int(rate) }
                        if m.type == "end" { self.left -= 1 }
                        if m.type == "error" { self.problem = m.message ?? "The speech server had a problem." }
                    case nil: break
                    }
                }
            } catch { self?.problem = error.localizedDescription }
            socket.close()
        }
    }

    func close() {
        if left > 0, problem == nil { problem = "Stopped." }
        socket.close()
    }

    /// A second of it or more, or what is left.
    func next(from: Int) async -> WatchSound {
        for _ in 0..<160 where left > 0 && problem == nil && sound.count - from < rate { try? await Task.sleep(for: .milliseconds(50)) }
        let some = Data(sound.dropFirst(from).prefix(48_000))
        if some.isEmpty, left > 0 { return .init(state: .failed, body: Data((problem ?? "The speech server took too long.").utf8)) }
        return .init(state: left == 0 && from + some.count == sound.count ? .done : .more, rate: rate, body: some)
    }
}

/// The system calls this from its own thread, and takes the answer on any.
private struct Reply: @unchecked Sendable { let send: (Data) -> Void }

extension WatchRelay: WCSessionDelegate {
    nonisolated func session(_: WCSession, didReceiveMessageData data: Data, replyHandler: @escaping (Data) -> Void) {
        let reply = Reply(send: replyHandler)
        Task { @MainActor in reply.send(await WatchRelay.shared.reply(to: data)) }
    }
    nonisolated func session(_: WCSession, activationDidCompleteWith _: WCSessionActivationState, error _: Error?) {}
    nonisolated func sessionDidBecomeInactive(_: WCSession) {}
    /// Another watch was put on.
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}

/// The watch can wake the app with no window opened, so this does not wait for one.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        WatchRelay.shared.start()
        return true
    }
}
