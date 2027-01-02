import SwiftUI
import UIKit

struct Message: Codable, Identifiable, Equatable, Sendable {
    enum Role: String, Codable, Sendable { case user, assistant }
    var id = UUID()
    var role: Role
    var text: String
    var thinking = ""
    var images: [Data] = []
    /// When the user sent it.
    var sent: Date?
    /// The tools used for the answer. Optional, as chats kept before have none.
    var rounds: [ToolRound]?
    /// Why the answer stopped short, when it did.
    var problem: String?
}

struct Conversation: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var messages: [Message] = []
    var updated = Date()

    var title: String {
        let first = messages.first { $0.role == .user }?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return first.isEmpty ? (messages.isEmpty ? "New chat" : "Picture") : String(first.prefix(60))
    }
}

/// The conversations, the models, and the answer being written.
@MainActor
final class Store: ObservableObject {
    static let shared = Store()

    @Published var conversations: [Conversation] = []
    /// Kept, as iOS closes apps in the background: the chat left open is there again.
    @Published var current: UUID? { didSet { UserDefaults.standard.set(current?.uuidString, forKey: "current") } }
    @Published var models: [Model] = []
    @Published var modelsProblem: String?
    @Published var model: String { didSet { UserDefaults.standard.set(model, forKey: "model") } }
    @Published var effort: String { didSet { UserDefaults.standard.set(effort, forKey: "effort") } }
    /// The conversation being answered.
    @Published private(set) var answering: UUID?
    @Published private(set) var loadingModel = false

    /// Voice mode listens to the answer here, and asks for one to be read aloud.
    var onReply: ((SpokenReply) -> Void)?
    /// Said while an answer was being written: it goes out once that one has stopped.
    private var saidNext: [String] = []

    /// A change on the phone that waits for the user, and an email or text that is open.
    @Published private(set) var ask: PhoneAsk?
    @Published private(set) var draft: Draft?
    private var decided: CheckedContinuation<Bool, Error>?
    private var drafted: CheckedContinuation<String, Error>?
    private lazy var phone = PhoneTools(
        approve: { [weak self] in try await self?.approve($0) ?? false },
        open: { [weak self] in try await self?.open($0) ?? "" })

    private let folder: URL
    private var run: Task<Void, Never>?

    init(folder: URL = .documentsDirectory.appending(path: "chats")) {
        self.folder = folder
        model = UserDefaults.standard.string(forKey: "model") ?? ""
        effort = UserDefaults.standard.string(forKey: "effort") ?? ""
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        conversations = files.compactMap { try? JSONDecoder().decode(Conversation.self, from: Data(contentsOf: $0)) }
            .sorted { $0.updated > $1.updated }
        current = UserDefaults.standard.string(forKey: "current").flatMap(UUID.init)
        if conversation == nil { current = nil }
    }

    var chosen: Model? { models.first { $0.id == model } }
    var conversation: Conversation? { conversations.first { $0.id == current } }

    func refreshModels() async {
        do {
            models = try await ServerClient.current().models()
            modelsProblem = nil
            if chosen == nil { model = (models.first { $0.loaded } ?? models.first)?.id ?? "" }
        } catch is CancellationError {
        } catch {
            modelsProblem = error.localizedDescription
        }
    }

    func newChat() { current = nil }

    func delete(_ id: UUID) {
        if answering == id { stop() }
        if current == id { current = nil }
        conversations.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: file(id))
    }

    func send(_ text: String, images: [Data]) {
        guard answering == nil else { return }
        let id = chat(current)
        current = id
        change(id) { $0.messages.append(Message(role: .user, text: text, images: images, sent: Date())) }
        answer(id)
    }

    /// From the watch: what is open on the phone stays open. Returns the chat it went to.
    func send(_ text: String, fromWatch chat: UUID?, spoken: Bool = false) -> UUID {
        let id = self.chat(chat)
        change(id) { $0.messages.append(Message(role: .user, text: text, sent: Date())) }
        answer(id, note: spoken ? SpokenReply.note : "The user is on an Apple Watch. Answer in a few short sentences, with no tables or code unless asked for.")
        return id
    }

    /// From live mode: what its model handed over, for the model that works beside it.
    func work(_ text: String, image: Data?, in chat: UUID?, model: String, note: String) -> UUID {
        let id = self.chat(chat)
        current = id
        change(id) { $0.messages.append(Message(role: .user, text: text, images: image.map { [$0] } ?? [], sent: Date())) }
        answer(id, note: note, by: model)
        return id
    }

    /// The one there is, or a new one.
    private func chat(_ id: UUID?) -> UUID {
        if let id, conversations.contains(where: { $0.id == id }) { return id }
        let new = Conversation()
        conversations.insert(new, at: 0)
        return new.id
    }

    /// Ask again for the last answer.
    func retry() {
        guard answering == nil, let id = current else { return }
        change(id) {
            while $0.messages.last?.role == .assistant { $0.messages.removeLast() }
            if !$0.messages.isEmpty { $0.messages[$0.messages.count - 1].sent = Date() }
        }
        answer(id)
    }

    func stop() { run?.cancel() }

    /// Something said in voice mode. It takes the place of an answer in progress.
    func say(_ text: String) {
        guard draft == nil else { return }  // said while writing in it, and not to the model
        guard answering != nil else { return send(text, images: []) }
        saidNext.append(text)
        stop()
    }

    /// Lately said, the latest first.
    var said: [String] { (conversation?.messages ?? []).suffix(8).reversed().map(\.text).filter { !$0.isEmpty } }

    private func answer(_ id: UUID, note: String? = nil, by other: String? = nil) {
        guard let messages = conversations.first(where: { $0.id == id })?.messages, !messages.isEmpty else { return }
        answering = id
        loadingModel = false
        onReply?(.started)
        let web = WebTools.current()
        let skills = PhoneSkill.on
        let notes = [web == nil ? nil : WebTools.system(), skills.isEmpty ? nil : PhoneTools.system(skills), onReply == nil ? nil : SpokenReply.note, note].compactMap { $0 }
        let system = notes.isEmpty ? nil : notes.joined(separator: "\n\n")
        change(id) { $0.messages.append(Message(role: .assistant, text: "")) }
        save(id)
        let model = other ?? model
        // One that is spoken should not be long in coming. Not "none": it then thinks aloud in the answer.
        let efforts = models.first { $0.id == model }?.efforts ?? []
        let effort = other == nil ? (efforts.contains(effort) ? effort : nil) : ["low", "none"].first(where: efforts.contains)
        // Leaving the app gives the answer some seconds more to finish.
        let background = UIApplication.shared.beginBackgroundTask { [weak self] in
            MainActor.assumeIsolated { self?.stop() }
        }
        run = Task { [weak self] in
            var problem: String?
            do {
                // An answer that failed with nothing said is no part of the conversation.
                let asked = messages.filter { $0.role == .user || !$0.text.isEmpty }
                for turn in 0... {
                    guard let self else { return }
                    var calls: [Int: ToolCall] = [:]
                    var sent = asked
                    if turn > 0, let answer = self.conversations.first(where: { $0.id == id })?.messages.last { sent.append(answer) }
                    let mayAsk = (web != nil || !skills.isEmpty) && turn < WebTools.rounds
                    let tools = mayAsk ? (web == nil ? [] : WebTools.specs) + PhoneTools.specs(skills) : []
                    for try await event in try ServerClient.current().chat(model: model, effort: effort, messages: sent, system: system, tools: tools, stamped: !skills.isEmpty) {
                        switch event {
                        case .waiting: self.loadingModel = true
                        case .thinking(let t): self.loadingModel = false; self.changeAnswer(id) { $0.thinking += t }
                        case .text(let t): self.loadingModel = false; self.changeAnswer(id) { $0.text += t }; self.onReply?(.text(t))
                        case .call(let index, let callID, let name, let arguments):
                            self.loadingModel = false
                            var call = calls[index] ?? ToolCall(id: "", name: "", arguments: "")
                            if let callID, !callID.isEmpty { call.id = callID }
                            if let name, !name.isEmpty { call.name = name }
                            call.arguments += arguments
                            calls[index] = call
                        case .cutShort: problem = "The answer reached its length limit."
                        }
                    }
                    guard mayAsk, !calls.isEmpty, problem == nil, !Task.isCancelled else { break }
                    try await self.look(up: calls.sorted { $0.key < $1.key }.map(\.value), with: web, skills, turn, in: id)
                }
                if Task.isCancelled { problem = "Stopped." }
            } catch {
                problem = Task.isCancelled ? "Stopped." : error.localizedDescription
            }
            if let self {
                self.changeAnswer(id) { $0.problem = problem }
                self.answering = nil
                self.loadingModel = false
                self.run = nil
                self.save(id)
                self.onReply?(.ended)
                if !self.saidNext.isEmpty {
                    let text = self.saidNext.joined(separator: " ")
                    self.saidNext = []
                    if self.onReply != nil { self.say(text) }
                }
            }
            UIApplication.shared.endBackgroundTask(background)
        }
    }

    // MARK: The phone's tools

    private func approve(_ ask: PhoneAsk) async throws -> Bool {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (decided, self.ask) = ($0, ask) }
        } onCancel: { Task { @MainActor in self.decide(nil) } }
    }

    /// Nil when the answer was stopped before the user chose.
    func decide(_ yes: Bool?) {
        let waiting = decided
        (decided, ask) = (nil, nil)
        if let yes { waiting?.resume(returning: yes) } else { waiting?.resume(throwing: CancellationError()) }
    }

    private func open(_ draft: Draft) async throws -> String {
        guard DraftSheet.canOpen(draft) else {
            guard draft.isEmail, let link = DraftSheet.link(draft), await UIApplication.shared.open(link) else {
                return "Error: this \(Device.name) cannot open \(draft.isEmail ? "an email" : "a text message")."
            }
            return "It is open in the user's mail app. Whether it is sent is not known."
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (drafted, self.draft) = ($0, draft) }
        } onCancel: { Task { @MainActor in self.closeDraft(nil) } }
    }

    func closeDraft(_ result: String?) {
        let waiting = drafted
        (drafted, draft) = (nil, nil)
        if let result { waiting?.resume(returning: result) } else { waiting?.resume(throwing: CancellationError()) }
    }

    /// Runs what the model asked for, one after the other. What it said up to then goes with it.
    private func look(up calls: [ToolCall], with web: WebTools?, _ skills: [PhoneSkill], _ turn: Int, in id: UUID) async throws {
        var calls = calls
        // Not every server names its calls, and a result has to say which one it answers.
        for i in calls.indices where calls[i].id.isEmpty { calls[i].id = "call_\(turn)_\(i)" }
        changeAnswer(id) {
            $0.rounds = ($0.rounds ?? []) + [ToolRound(text: $0.text, calls: calls)]
            $0.text = ""
        }
        if conversations.first(where: { $0.id == id })?.messages.last?.thinking.isEmpty == false { changeAnswer(id) { $0.thinking += "\n\n" } }
        for i in calls.indices {
            let result: String
            if let web, calls[i].name.hasPrefix("web_") { result = try await web.run(calls[i]) } else { result = try await phone.run(calls[i], skills) }
            changeAnswer(id) { $0.rounds?[turn].calls[i].result = result }
        }
        save(id)
    }

    private func change(_ id: UUID, _ edit: (inout Conversation) -> Void) {
        guard let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        edit(&conversations[i])
        conversations[i].updated = Date()
    }

    private func changeAnswer(_ id: UUID, _ edit: (inout Message) -> Void) {
        change(id) { if $0.messages.last?.role == .assistant { edit(&$0.messages[$0.messages.count - 1]) } }
    }

    private func file(_ id: UUID) -> URL { folder.appending(path: id.uuidString + ".json") }

    private func save(_ id: UUID) {
        guard let c = conversations.first(where: { $0.id == id }), let data = try? JSONEncoder().encode(c) else { return }
        try? data.write(to: file(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
