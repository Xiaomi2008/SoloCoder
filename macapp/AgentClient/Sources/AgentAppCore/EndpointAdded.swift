import Foundation

/// How adding a model server ended, in the words the Settings form shows.
///
/// Adding, saving the key and listing the models can each fail on its own, and
/// the server stays added when a later one does, so the line says which.
public struct EndpointAdded: Sendable, Equatable {
    public let name: String
    public let models: Int
    /// Why the server's models could not be listed.
    public let discoveryError: String?
    /// Whether the form sent a key with it.
    public let sentKey: Bool
    /// Why the key could not be saved.
    public let keyError: String?

    public init(name: String, models: Int, discoveryError: String?, sentKey: Bool = false, keyError: String? = nil) {
        self.name = name
        self.models = models
        self.discoveryError = discoveryError
        self.sentKey = sentKey
        self.keyError = keyError
    }

    /// The service's 401 line names a terminal command; the form has a field.
    private var keyRefused: Bool { discoveryError?.contains("needs an API key") == true }

    public var succeeded: Bool { keyError == nil && discoveryError == nil }

    public var message: String {
        if let keyError { return "added \(name), but its API key was not saved: \(keyError)" }
        if keyRefused {
            return sentKey
                ? "added \(name), but the server refused that API key. Paste it again and press Add & discover."
                : "added \(name), but the server needs an API key. Turn on Requires API key, paste it, and press Add & discover."
        }
        if let discoveryError { return "added \(name), but discovery failed: \(discoveryError)" }
        return "added \(name) · \(models) model\(models == 1 ? "" : "s") discovered"
    }
}
