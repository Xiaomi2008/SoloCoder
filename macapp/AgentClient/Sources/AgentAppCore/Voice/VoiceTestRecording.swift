import Foundation

/// Half a minute of the mic and of what was played, kept once for tuning the
/// echo cancellation to a real room. Off unless asked for:
///
///     defaults write dev.solocoder.app openagent.voiceTestRecording -bool true
///
/// The next voice session records from the start of its first reply, the voice
/// bar says so while it does, and the setting turns itself off. The files stay in
/// `directory` on this Mac; nothing sends them anywhere.
final class VoiceTestRecording: @unchecked Sendable {
    static let key = "openagent.voiceTestRecording"
    static let length: TimeInterval = 40
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SoloCoder/voice-test", isDirectory: true)
    }

    /// Nil unless it was asked for.
    static func ifRequested() -> VoiceTestRecording? {
        UserDefaults.standard.bool(forKey: key) ? VoiceTestRecording() : nil
    }

    /// Recording began (true) or ended (false); on an audio thread.
    var onChange: (@Sendable (Bool) -> Void)?

    private struct Signal {
        var samples: [Float] = []
        /// Where each buffer starts in `samples`, and the time of that sample.
        var starts: [[Double]] = []

        mutating func append(_ new: [Float], at time: TimeInterval?) {
            starts.append([Double(samples.count), time ?? -1])
            samples += new
        }
    }

    private let lock = NSLock()
    private var mic = Signal(), played = Signal()
    private var began: Date?
    private var finished = false

    func heard(_ samples: [Float], at time: TimeInterval?) {
        let done: Bool = lock.withLock {
            guard let began, !finished else { return false }
            mic.append(samples, at: time)
            finished = Date().timeIntervalSince(began) > Self.length
            return finished
        }
        if done { write() }
    }

    func played(_ samples: [Float], at time: TimeInterval?) {
        let first: Bool = lock.withLock {
            guard !finished else { return false }
            let first = began == nil && samples.contains { abs($0) > 1e-3 }
            if first { began = Date() }
            if began != nil { played.append(samples, at: time) }
            return first
        }
        if first { onChange?(true) }
    }

    /// Voice mode ended early: keep what there is.
    func stop() {
        let some: Bool = lock.withLock {
            guard began != nil, !finished else { return false }
            finished = true
            return true
        }
        if some { write() }
    }

    private func write() {
        UserDefaults.standard.set(false, forKey: Self.key)
        let folder = Self.directory
        let private_: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: private_)
        for (name, signal) in [("mic", mic), ("played", played)] {
            try? signal.samples.withUnsafeBytes { Data($0) }.write(to: folder.appendingPathComponent(name + ".f32"))
            try? JSONEncoder().encode(signal.starts).write(to: folder.appendingPathComponent(name + ".json"))
        }
        onChange?(false)
    }
}
