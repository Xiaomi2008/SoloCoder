import AgentClient
import Foundation
import Security

/// One WebSocket to the speech server (`voice_server/` in the repository).
///
/// Thin on purpose: JSON goes out as text frames, audio as binary frames, and
/// whatever comes back is handed over in order. Sends from the audio thread go
/// straight to the task, which keeps them in order.
public final class VoiceSocket: @unchecked Sendable {
    public enum Incoming: Sendable {
        case json([String: JSONValue])
        case audio(Data)
    }

    private let task: URLSessionWebSocketTask

    public init(url: URL, apiKey: String) {
        var request = URLRequest(url: url)
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        task = URLSession.shared.webSocketTask(with: request)
        // A second of 16 kHz audio is 32 KB; replies are small. The default is 1 MB.
        task.maximumMessageSize = 1 << 20
        task.resume()
    }

    public func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    public func send(audio: Data) {
        task.send(.data(audio)) { _ in }
    }

    /// Everything the server sends, until the socket closes. The error says why
    /// it closed, when it was not this side that closed it.
    public func incoming() -> AsyncThrowingStream<Incoming, Error> {
        AsyncThrowingStream { continuation in
            @Sendable func next() {
                task.receive { result in
                    switch result {
                    case .failure(let error):
                        continuation.finish(throwing: VoiceServerError.closed(Self.reason(error, self.task)))
                    case .success(.data(let data)):
                        continuation.yield(.audio(data))
                        next()
                    case .success(.string(let text)):
                        if let data = text.data(using: .utf8),
                           let object = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue {
                            continuation.yield(.json(object))
                        }
                        next()
                    @unknown default:
                        next()
                    }
                }
            }
            next()
        }
    }

    public func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }

    private static func reason(_ error: Error, _ task: URLSessionWebSocketTask) -> String {
        switch task.closeCode.rawValue {
        case 1008: return "the speech server refused the API key"
        case 1011: return "the speech server has no listening models loaded"
        case 1013: return "live mode is in use on another device"
        default: break
        }
        if let response = task.response as? HTTPURLResponse, response.statusCode == 403 || response.statusCode == 401 {
            return "the speech server refused the API key"
        }
        return error.localizedDescription
    }
}

public enum VoiceServerError: Error, CustomStringConvertible {
    case closed(String)
    case notConfigured
    case badURL(String)
    case unreachable(String)

    public var description: String {
        switch self {
        case .closed(let why): return why
        case .notConfigured: return "set the speech server in Settings → Voice mode"
        case .unreachable(let host): return "no answer from the speech server at \(host). Check that it is on, and its address in Settings → Voice mode"
        case .badURL(let url): return "not a speech server address: \(url) (want ws://host:8160)"
        }
    }
}

/// Where the speech server is, and its key.
///
/// The address is a preference; the key is a password, so it lives in the
/// Keychain like the provider keys do.
public enum VoiceServerSettings {
    private static let urlKey = "openagent.voiceServer"
    private static let languageKey = "openagent.voiceLanguage"
    private static let listenWhileSpeakingKey = "openagent.voiceListenWhileSpeaking"
    private static let keychainService = "dev.solocoder.voice-server"

    public static var url: String {
        get { UserDefaults.standard.string(forKey: urlKey) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { UserDefaults.standard.removeObject(forKey: urlKey) }
            else { UserDefaults.standard.set(trimmed, forKey: urlKey) }
        }
    }

    public static var language: VoiceLanguage {
        get { VoiceLanguage(rawValue: UserDefaults.standard.string(forKey: languageKey) ?? "") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: languageKey) }
    }

    /// Without echo cancellation, keep the mic open while the reply plays: for
    /// headphones or a mic close to the mouth, which hear little of the reply.
    public static var listenWhileSpeaking: Bool {
        get { UserDefaults.standard.bool(forKey: listenWhileSpeakingKey) }
        set { UserDefaults.standard.set(newValue, forKey: listenWhileSpeakingKey) }
    }

    /// The socket address for one of the server's routes, from what the person typed.
    ///
    /// `host`, `host:8160`, `http://host:8160` and `ws://host:8160` all mean the
    /// same server; no port means the server's default, 8160.
    public static func endpoint(_ typed: String, path: String) throws -> URL {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw VoiceServerError.notConfigured }
        if text.hasPrefix("http://") { text = "ws://" + text.dropFirst(7) }
        else if text.hasPrefix("https://") { text = "wss://" + text.dropFirst(8) }
        else if !text.hasPrefix("ws://"), !text.hasPrefix("wss://") { text = "ws://" + text }
        guard var parts = URLComponents(string: text), let host = parts.host, !host.isEmpty else {
            throw VoiceServerError.badURL(typed)
        }
        if parts.port == nil { parts.port = 8160 }
        parts.path = path
        guard let url = parts.url else { throw VoiceServerError.badURL(typed) }
        return url
    }

    /// Live mode's own server runs beside the speech server, ten ports up: 8170.
    public static func liveEndpoint(_ typed: String) throws -> URL {
        let speech = try endpoint(typed, path: "/v1/live")
        guard var parts = URLComponents(url: speech, resolvingAgainstBaseURL: false), let port = parts.port else { return speech }
        parts.port = port + 10
        return parts.url ?? speech
    }

    public static var hasKey: Bool { apiKey != nil }

    public static var apiKey: String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Save the key, or remove it when `key` is empty. Nil on success, else why not.
    @discardableResult
    public static func saveApiKey(_ key: String) -> String? {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
        ]
        SecItemDelete(base as CFDictionary)
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var add = base
        add[kSecAttrAccount as String] = "api-key"
        add[kSecAttrLabel as String] = "SoloCoder speech server"
        add[kSecValueData as String] = Data(trimmed.utf8)
        let status = SecItemAdd(add as CFDictionary, nil)
        return status == errSecSuccess ? nil : (SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)")
    }
}

/// What the speech recogniser listens for: either language, or one pinned.
public enum VoiceLanguage: String, CaseIterable, Sendable, Identifiable {
    case auto, en, zh
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .auto: return "Auto"
        case .en: return "English"
        case .zh: return "中文"
        }
    }
}
