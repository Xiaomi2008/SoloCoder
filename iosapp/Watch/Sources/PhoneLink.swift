import LocalAuthentication
import SwiftUI
import WatchConnectivity

/// The way to the iPhone, which does everything the watch asks for.
@MainActor
final class PhoneLink: NSObject, ObservableObject {
    static let shared = PhoneLink()
    @Published private(set) var ready = false

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ why: String) { errorDescription = why }
    }

    func start() {
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Nil: nothing changed since the page the request names.
    func ask(_ request: WatchRequest) async throws -> (page: WatchPage, mark: String)? {
        let answer = try await send(request)
        if answer.isEmpty { return nil }
        return (try JSONDecoder().decode(WatchPage.self, from: answer), WatchPage.mark(answer))
    }

    /// The next stretch of an answer read aloud.
    func sound(_ speak: WatchRequest.Speak) async throws -> WatchSound {
        guard let sound = WatchSound(try await send(WatchRequest(place: .home, speak: speak))) else { throw Failure("The iPhone's answer was not understood.") }
        return sound
    }

    private func send(_ request: WatchRequest) async throws -> Data {
        let data = try JSONEncoder().encode(request)
        #if targetEnvironment(simulator)
        return try await SimulatorWire.ask(data)
        #else
        for _ in 0..<30 where !WCSession.default.isReachable { try await Task.sleep(for: .milliseconds(100)) }
        guard WCSession.default.isReachable else {
            throw Failure(WCSession.default.isCompanionAppInstalled ? "Your iPhone is out of reach. Keep it near the watch." : "Install SoloCoder on your iPhone first.")
        }
        return try await withCheckedThrowingContinuation { waiting in
            // Called on a thread of the system's.
            WCSession.default.sendMessageData(data, replyHandler: { @Sendable in waiting.resume(returning: $0) },
                                              errorHandler: { @Sendable _ in waiting.resume(throwing: Failure("Your iPhone did not answer.")) })
        }
        #endif
    }

    /// The owner, with the watch unlocked on the wrist since; else the watch's passcode.
    static func isOwner(_ why: String) async -> Bool {
        #if targetEnvironment(simulator)
        // No wrist there, and no passcode.
        if let owner = ProcessInfo.processInfo.environment["APP_OWNER"] { return owner == "yes" }
        #endif
        return (try? await LAContext().evaluatePolicy(.deviceOwnerAuthenticationWithWristDetection, localizedReason: why)) ?? false
    }
}

extension PhoneLink: WCSessionDelegate {
    nonisolated func session(_: WCSession, activationDidCompleteWith state: WCSessionActivationState, error _: Error?) {
        Task { @MainActor in ready = state == .activated }
    }
}
