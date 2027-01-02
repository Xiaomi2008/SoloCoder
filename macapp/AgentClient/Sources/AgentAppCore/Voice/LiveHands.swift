import Foundation

/// Live mode's rules for the work: what the live model hands over becomes a run of
/// the pilot, words for the run going on, or its end. No clocks, no sockets.
///
/// A run takes a moment to start and a moment to stop, and people do not wait for
/// either: what cannot go now waits here.
public struct LiveHands: Sendable {
    public enum Action: Equatable, Sendable {
        case stopSpeaking
        case cancelRun
        case send(String)
    }

    private enum Run { case none, starting, going, stopping }
    private var run = Run.none
    private var waiting: [String] = []

    public init() {}

    public var isWorking: Bool { run != .none }

    public mutating func asked(_ command: String, _ task: String) -> [Action] {
        let task = task.trimmingCharacters(in: .whitespacesAndNewlines)
        switch command {
        case "stop":
            waiting = []
            return [.stopSpeaking] + halt()
        case "replace" where !task.isEmpty:
            waiting = []
            guard run != .none else { return [.stopSpeaking] + begin([task]) }
            waiting = [task]
            return [.stopSpeaking] + halt()
        case "new" where !task.isEmpty, "also" where !task.isEmpty:
            switch run {
            case .none: return begin([task])
            case .going: return [.send(task)]
            case .starting, .stopping:
                waiting.append(task)
                return []
            }
        default:
            return []
        }
    }

    /// It could not go out: another run was just starting. It goes when that has.
    public mutating func refused(_ task: String) {
        waiting.append(task)
        if run == .none { run = .starting }
    }

    public mutating func runStarted() -> [Action] {
        if run == .stopping { return [.cancelRun] }
        run = .going
        defer { waiting = [] }
        return waiting.map(Action.send)
    }

    public mutating func runEnded() -> [Action] {
        run = .none
        defer { waiting = [] }
        return waiting.isEmpty ? [] : begin(waiting)
    }

    private mutating func halt() -> [Action] {
        defer { if run != .none { run = .stopping } }
        // Not started yet: `runStarted` stops it.
        return run == .going ? [.cancelRun] : []
    }

    private mutating func begin(_ tasks: [String]) -> [Action] {
        run = .starting
        return [.send(tasks.joined(separator: "\n"))]
    }
}
