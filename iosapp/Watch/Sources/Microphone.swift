@preconcurrency import AVFoundation

/// The watch's microphone, a stretch at a time.
@MainActor
final class Microphone {
    /// Filled on the audio thread.
    private final class Tape: @unchecked Sendable {
        private let lock = NSLock()
        private var sound = Data()
        func add(_ more: Data) { lock.withLock { sound += more } }
        func take(_ most: Int) -> Data {
            lock.withLock {
                let some = Data(sound.prefix(most))
                sound = Data(sound.dropFirst(most))
                return some
            }
        }
        var isEmpty: Bool { lock.withLock { sound.isEmpty } }
    }

    private var engine: AVAudioEngine?
    private var tape = Tape()
    #if targetEnvironment(simulator)
    private var playing: Task<Void, Never>?
    #endif

    func start() async throws {
        stop()
        tape = Tape()
        let tape = tape
        #if targetEnvironment(simulator)
        // For the tests: a recording in place of the microphone, then silence.
        if let path = ProcessInfo.processInfo.environment["TALK_RECORDING"] {
            let sound = try Data(contentsOf: URL(filePath: path))
            playing = Task {
                for i in 0... {
                    tape.add(i * 3200 + 3200 <= sound.count ? sound.subdata(in: i * 3200..<i * 3200 + 3200) : Data(count: 3200))
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
            }
            return
        }
        #endif
        guard await AVAudioApplication.requestRecordPermission() else {
            throw PhoneLink.Failure("Allow SoloCoder to use the microphone: on the watch, Settings, Privacy & Security, Microphone.")
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default)
            try session.setActive(true)
            let engine = AVAudioEngine()
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0, let tap = MicTap(from: format, to: { tape.add($0) }) else {
                throw PhoneLink.Failure("The microphone is not available. A call may be using it.")
            }
            tap.install(on: engine.inputNode)
            self.engine = engine
            engine.prepare()
            try engine.start()
        } catch let error as PhoneLink.Failure { throw error } catch {
            stop()
            throw PhoneLink.Failure("The microphone would not start (\((error as NSError).code)).")
        }
    }

    /// What was heard and not taken yet stays.
    func stop() {
        #if targetEnvironment(simulator)
        playing?.cancel()
        playing = nil
        #endif
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// At most two seconds of it.
    func take() -> Data { MuLaw.encode(tape.take(64_000)) }
    var isEmpty: Bool { tape.isEmpty }
}
