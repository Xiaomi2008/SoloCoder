import SwiftUI
import UIKit

struct Message: Codable, Identifiable, Equatable, Sendable {
    enum Role: String, Codable, Sendable { case user, assistant }
    var id = UUID()
    var role: Role
    var text: String
    var thinking = ""
    var images: [Data] = []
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
        let id: UUID
        if let current, conversations.contains(where: { $0.id == current }) {
            id = current
        } else {
            let new = Conversation()
            conversations.insert(new, at: 0)
            id = new.id
            current = id
        }
        change(id) { $0.messages.append(Message(role: .user, text: text, images: images)) }
        answer(id)
    }

    /// Ask again for the last answer.
    func retry() {
        guard answering == nil, let id = current else { return }
        change(id) { while $0.messages.last?.role == .assistant { $0.messages.removeLast() } }
        answer(id)
    }

    func stop() { run?.cancel() }

    /// Something said in voice mode. It takes the place of an answer in progress.
    func say(_ text: String) {
        guard answering != nil else { return send(text, images: []) }
        saidNext.append(text)
        stop()
    }

    /// Lately said, the latest first.
    var said: [String] { (conversation?.messages ?? []).suffix(8).reversed().map(\.text).filter { !$0.isEmpty } }

    private func answer(_ id: UUID) {
        guard let messages = conversations.first(where: { $0.id == id })?.messages, !messages.isEmpty else { return }
        answering = id
        loadingModel = false
        onReply?(.started)
        let system = onReply == nil ? nil : SpokenReply.note
        change(id) { $0.messages.append(Message(role: .assistant, text: "")) }
        save(id)
        let model = model, effort = chosen?.efforts.contains(effort) == true ? effort : nil
        // Leaving the app gives the answer some seconds more to finish.
        let background = UIApplication.shared.beginBackgroundTask { [weak self] in
            MainActor.assumeIsolated { self?.stop() }
        }
        run = Task { [weak self] in
            var problem: String?
            do {
                // An answer that failed with nothing said is no part of the conversation.
                let asked = messages.filter { $0.role == .user || !$0.text.isEmpty }
                for try await event in try ServerClient.current().chat(model: model, effort: effort, messages: asked, system: system) {
                    guard let self else { return }
                    switch event {
                    case .waiting: self.loadingModel = true
                    case .thinking(let t): self.loadingModel = false; self.changeAnswer(id) { $0.thinking += t }
                    case .text(let t): self.loadingModel = false; self.changeAnswer(id) { $0.text += t }; self.onReply?(.text(t))
                    case .cutShort: problem = "The answer reached its length limit."
                    }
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
