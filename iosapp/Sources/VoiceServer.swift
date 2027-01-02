import Foundation

/// The speech server (`voice_server/` in the repository), which hears and speaks.
enum SpeechServer {
    static var address: String {
        get { UserDefaults.standard.string(forKey: "speech-server") ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "speech-server") }
    }
    static var language: String {
        get { UserDefaults.standard.string(forKey: "speech-language") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "speech-language") }
    }

    /// Talking stops the reply or the work going on. Off, only the button does.
    static var talkOver: Bool { UserDefaults.standard.object(forKey: "speech-talk-over") as? Bool ?? true }

    /// `name`, `name:8160` and `http://name:8160` are the same server.
    static func url(_ typed: String, _ path: String, socket: Bool = true) -> URL? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        var secure = false
        for (prefix, tls) in [("http://", false), ("ws://", false), ("https://", true), ("wss://", true)] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
            secure = tls
        }
        guard !text.isEmpty, var parts = URLComponents(string: "x://" + text), parts.host?.isEmpty == false else { return nil }
        parts.scheme = (socket ? "ws" : "http") + (secure ? "s" : "")
        if parts.port == nil, !secure { parts.port = 8160 }
        parts.path = path
        return parts.url
    }

    /// Live mode's server, beside it: ten ports on.
    static func live(_ typed: String) -> URL? {
        guard let url = url(typed, "/v1/live"), var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if let port = parts.port { parts.port = port + 10 }
        return parts.url
    }

    /// It takes the model server's key.
    static func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        let key = ServerSettings.key
        if !key.isEmpty { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return r
    }

    /// Nil when it answers and takes the key, else what is wrong.
    static func check(_ typed: String) async -> String? {
        guard let url = url(typed, "/v1/status", socket: false) else { return "That is not an address." }
        var r = request(url)
        r.timeoutInterval = 10
        do {
            let code = (try await URLSession.shared.data(for: r).1 as? HTTPURLResponse)?.statusCode ?? 0
            return code == 200 ? nil : code == 401 ? VoiceError.refused.errorDescription : "The address answers, but it is not a speech server."
        } catch { return VoiceError.unreachable.errorDescription }
    }
}

enum VoiceError: LocalizedError, Equatable {
    case notSetUp, refused, unreachable, noMicrophone, denied, audio(String), said(String)

    var errorDescription: String? {
        switch self {
        case .notSetUp: "Add your speech server in Settings first."
        case .refused: "The speech server refused the API key."
        case .unreachable: "The speech server does not answer. Is Tailscale on, on this device and on the computer?"
        case .noMicrophone: "The microphone is not available. Another app or a call may be using it."
        case .denied: "Allow SoloCoder to use the microphone in this device's Settings."
        case .audio(let why): "The microphone or speaker would not start: \(why)"
        case .said(let why): why
        }
    }
}

/// What the speech server says, of all its messages.
struct SpeechMessage: Decodable, Sendable {
    var type: String
    var id: String?
    var text: String?
    var message: String?
    var context: Bool?
    var what: String?
    var cmd: String?
    var task: String?
    var sample_rate: Double?
}

/// One WebSocket to it: JSON as text, audio as binary, in order.
final class SpeechSocket: Sendable {
    enum Incoming: Sendable { case message(SpeechMessage), audio(Data) }
    private let task: URLSessionWebSocketTask

    init(_ url: URL) {
        task = URLSession.shared.webSocketTask(with: SpeechServer.request(url))
        task.resume()
    }

    func send(_ object: JSON) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        task.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }

    func send(audio: Data) { task.send(.data(audio)) { _ in } }
    func close() { task.cancel(with: .normalClosure, reason: nil) }

    /// Nil for something not understood.
    func next() async throws -> Incoming? {
        do {
            switch try await task.receive() {
            case .data(let data): return .audio(data)
            case .string(let text): return (try? JSONDecoder().decode(SpeechMessage.self, from: Data(text.utf8))).map(Incoming.message)
            @unknown default: return nil
            }
        } catch {
            let code = (task.response as? HTTPURLResponse)?.statusCode
            if task.closeCode.rawValue == 1013 { throw VoiceError.said("Live mode is in use on another device.") }
            if task.closeCode.rawValue == 1008 || code == 401 || code == 403 { throw VoiceError.refused }
            throw VoiceError.unreachable
        }
    }
}
