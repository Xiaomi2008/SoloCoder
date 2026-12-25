import Foundation
import Security

/// Where the models are, and the key they ask for. The key is kept in the Keychain.
struct ServerSettings {
    static var address: String {
        get { UserDefaults.standard.string(forKey: "server") ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "server") }
    }

    /// What was typed, as the root of the API: `host`, `https://host/` and `https://host/v1` are the same.
    static func base(_ typed: String) -> URL? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        if !text.hasSuffix("/v1") { text += "/v1" }
        guard let url = URL(string: text), url.host() != nil, ["http", "https"].contains(url.scheme) else { return nil }
        return url
    }

    static var key: String {
        get { Keychain.server.value }
        set { Keychain.server.value = newValue }
    }
}

/// A secret of the app's, on this phone only.
struct Keychain {
    static var server: Keychain { Keychain(service: "dev.solocoder.ios.server") }
    static var tavily: Keychain { Keychain(service: "dev.solocoder.ios.tavily") }

    let service: String

    private var item: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: "api-key",
    ] }

    var value: String {
        get {
            var found: CFTypeRef?
            let query = item.merging([kSecReturnData as String: true]) { $1 }
            guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        nonmutating set {
            SecItemDelete(item as CFDictionary)
            let value = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return }
            let new = item.merging([
                kSecValueData as String: Data(value.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]) { $1 }
            SecItemAdd(new as CFDictionary, nil)
        }
    }
}

struct Model: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    var takesImages = false
    var loaded = false
    var efforts: [String] = []

    private enum Keys: String, CodingKey { case id, architecture, status, reasoning }
    private struct Architecture: Decodable { var input_modalities: [String]? }
    private struct Status: Decodable { var value: String? }
    private struct Reasoning: Decodable { var supported_efforts: [String]? }

    init(id: String, takesImages: Bool = false, loaded: Bool = false, efforts: [String] = []) {
        (self.id, self.takesImages, self.loaded, self.efforts) = (id, takesImages, loaded, efforts)
    }

    /// Only `id` is OpenAI's; the rest is Basalt's, and may be missing.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        takesImages = (try? c.decode(Architecture.self, forKey: .architecture))?.input_modalities?.contains("image") ?? false
        loaded = (try? c.decode(Status.self, forKey: .status))?.value == "loaded"
        efforts = (try? c.decode(Reasoning.self, forKey: .reasoning))?.supported_efforts ?? []
    }
}

enum ServerError: LocalizedError, Equatable {
    case notSetUp, refused, tunnelDown, status(Int, String), said(String)

    var errorDescription: String? {
        switch self {
        case .notSetUp: return "Add your server in Settings first."
        case .refused: return "The server refused the API key. Check it in Settings."
        case .tunnelDown: return "The address answers, but there is no model server behind it. Is the computer on and the tunnel running?"
        case .status(let code, let why): return why.isEmpty ? "The server answered with error \(code)." : why
        case .said(let why): return why
        }
    }
}

/// The OpenAI-compatible API of the model server.
struct ServerClient: Sendable {
    let base: URL
    let key: String

    static func current() throws -> ServerClient {
        guard let base = ServerSettings.base(ServerSettings.address) else { throw ServerError.notSetUp }
        return ServerClient(base: base, key: ServerSettings.key)
    }

    enum Event: Equatable, Sendable {
        case thinking(String), text(String)
        /// A piece of a tool call: the name and id come once, the arguments bit by bit.
        case call(index: Int, id: String?, name: String?, arguments: String)
        /// Alive but not answering yet: the model is being loaded.
        case waiting
        case cutShort
    }

    private func request(_ path: String) -> URLRequest {
        var r = URLRequest(url: base.appending(path: path))
        if !key.isEmpty { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return r
    }

    func models() async throws -> [Model] {
        var r = request("models")
        r.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: r)
        try Self.check(response, data)
        struct List: Decodable { var data: [Model] }
        guard let list = try? JSONDecoder().decode(List.self, from: data) else { throw ServerError.tunnelDown }
        return list.data
    }

    /// Of what tools gave for earlier answers, this much is sent again.
    private static let oldResult = 1_500

    static func body(model: String, effort: String?, messages: [Message], system: String? = nil, tools: [[String: Any]] = [], stamped: Bool = false) throws -> Data {
        var list: [[String: Any]] = messages.enumerated().flatMap { i, m -> [[String: Any]] in
            var m = m
            // With the message and not the system prompt, which stays as the server has it cached.
            if stamped, m.role == .user, let sent = m.sent { m.text += (m.text.isEmpty ? "" : "\n\n") + PhoneTools.stamp(sent) }
            return wire(m, answering: i == messages.count - 1 && m.role == .assistant)
        }
        if let system { list.insert(["role": "system", "content": system], at: 0) }
        var body: [String: Any] = ["model": model, "stream": true, "messages": list]
        if let effort { body["reasoning_effort"] = effort }
        if !tools.isEmpty { body["tools"] = tools }
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// `answering`: the answer being written, whose tools have just run.
    private static func wire(_ m: Message, answering: Bool) -> [[String: Any]] {
        guard m.images.isEmpty else {
            let pictures: [[String: Any]] = m.images.map {
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + $0.base64EncodedString()]]
            }
            return [["role": m.role.rawValue, "content": pictures + [["type": "text", "text": m.text]]]]
        }
        var out: [[String: Any]] = []
        for round in m.rounds ?? [] {
            out.append(["role": "assistant", "content": round.text, "tool_calls": round.calls.map {
                ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments]] as [String: Any]
            }])
            for call in round.calls {
                let result = call.result ?? "Stopped."
                let short = answering || result.count <= oldResult ? result : result.prefix(oldResult) + "\n[Shortened.]"
                out.append(["role": "tool", "tool_call_id": call.id, "content": short])
            }
        }
        if !answering { out.append(["role": m.role.rawValue, "content": m.text]) }
        return out
    }

    func chat(model: String, effort: String?, messages: [Message], system: String? = nil, tools: [[String: Any]] = [], stamped: Bool = false) -> AsyncThrowingStream<Event, Error> {
        let body = Result { try Self.body(model: model, effort: effort, messages: messages, system: system, tools: tools, stamped: stamped) }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var r = request("chat/completions")
                    r.httpMethod = "POST"
                    r.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    r.httpBody = try body.get()
                    // Between two bytes: the server sends keep-alives while it loads a model.
                    r.timeoutInterval = 180
                    let (bytes, response) = try await URLSession.shared.bytes(for: r)
                    if (response as? HTTPURLResponse)?.statusCode != 200 {
                        var data = Data()
                        for try await byte in bytes where data.count < 4_000 { data.append(byte) }
                        try Self.check(response, data)
                    }
                    var done = false
                    for try await line in bytes.lines {
                        if line == "data: [DONE]" { done = true; break }
                        for event in try Self.events(line) { continuation.yield(event) }
                    }
                    if !done { throw ServerError.said("The connection ended before the answer did.") }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One line of the event stream.
    static func events(_ line: String) throws -> [Event] {
        if line.hasPrefix(":") { return [.waiting] }
        guard line.hasPrefix("data:"),
              let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any] else { return [] }
        if let error = json["error"] {
            throw ServerError.said((error as? [String: Any])?["message"] as? String ?? "\(error)")
        }
        guard let choice = (json["choices"] as? [[String: Any]])?.first else { return [] }
        let delta = choice["delta"] as? [String: Any] ?? [:]
        var out: [Event] = []
        if let t = (delta["reasoning_content"] ?? delta["reasoning"]) as? String, !t.isEmpty { out.append(.thinking(t)) }
        if let t = delta["content"] as? String, !t.isEmpty { out.append(.text(t)) }
        for (i, call) in (delta["tool_calls"] as? [[String: Any]] ?? []).enumerated() {
            let function = call["function"] as? [String: Any] ?? [:]
            out.append(.call(index: call["index"] as? Int ?? i, id: call["id"] as? String, name: function["name"] as? String,
                             arguments: function["arguments"] as? String ?? ""))
        }
        if choice["finish_reason"] as? String == "length" { out.append(.cutShort) }
        return out
    }

    static func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        if http.statusCode == 200 { return }
        if http.statusCode == 401 || http.statusCode == 403 { throw ServerError.refused }
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        // A page, not JSON: the tunnel's own answer for "nobody there".
        guard let json else { throw ServerError.tunnelDown }
        let error = json["error"]
        throw ServerError.status(http.statusCode, (error as? [String: Any])?["message"] as? String ?? error as? String ?? "")
    }
}
