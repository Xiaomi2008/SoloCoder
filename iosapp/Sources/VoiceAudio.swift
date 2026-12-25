@preconcurrency import AVFoundation

/// The microphone and the speaker for voice mode, through one engine with Apple's
/// echo cancellation, so the reply is not heard as the person talking.
@MainActor
final class VoiceAudio {
    /// 16 kHz mono 16-bit PCM, on the audio thread.
    let onMic: @Sendable (Data) -> Void
    var onIdle: () -> Void = {}
    var onFailure: (Error) -> Void = { _ in }

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private var format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var observers: [NSObjectProtocol] = []
    private var tapped: AVAudioFormat?
    private var restarting: Task<Void, Never>?
    private var queued = 0
    private(set) var secondsQueued: TimeInterval = 0
    /// Raised by `stopPlayback`, so what it threw away does not count as heard.
    private var generation = 0

    init(onMic: @escaping @Sendable (Data) -> Void) { self.onMic = onMic }

    var isPlaying: Bool { queued > 0 }

    /// Nothing of the reply gets from there to the microphone.
    var headphones: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            [.headphones, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE].contains($0.portType)
        }
    }

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        } catch { throw VoiceError.audio("setting up, \((error as NSError).code)") }
        do { try session.setActive(true) } catch {
            let code = (error as NSError).code
            throw code == AVAudioSession.ErrorCode.insufficientPriority.rawValue || code == AVAudioSession.ErrorCode.isBusy.rawValue
                ? VoiceError.noMicrophone : .audio("turning on, \(code)")
        }
        try startEngine()
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
                MainActor.assumeIsolated { self?.onFailure(VoiceError.said("Voice mode stopped: something else needed the microphone.")) }
            },
            // Headphones came or went, or echo cancellation just came on: the engine stops itself.
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restart() }
            },
        ]
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        restarting?.cancel()
        restarting = nil
        tearDown()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// The devices take a moment to be there again, and until then there is no
    /// microphone, or one of 0 Hz.
    private func restart() {
        guard !observers.isEmpty, !engine.isRunning, restarting == nil else { return }
        restarting = Task { [weak self] in
            var problem: Error?
            for wait in [50, 150, 300, 500, 1000] {
                try? await Task.sleep(for: .milliseconds(wait))
                guard let self, !Task.isCancelled else { return }
                if self.engine.isRunning { problem = nil; break }
                do { try self.resume(); problem = nil; break } catch { problem = error }
            }
            guard let self, !Task.isCancelled else { return }
            self.restarting = nil
            if let problem { self.onFailure(problem) }
        }
    }

    private func resume() throws {
        let wasPlaying = isPlaying
        let now = engine.inputNode.outputFormat(forBus: 0)
        if now.sampleRate > 0, now == tapped {
            // The same devices: a new engine would only set all of this off again.
            dropQueue()
            var thrown: Error?
            let exception = SCCatchException {
                do { try self.engine.start(); self.player.stop(); self.player.play() } catch { thrown = error }
            }
            if exception == nil, thrown == nil { if wasPlaying { onIdle() }; return }
        }
        tearDown()
        try startEngine()
        if wasPlaying { onIdle() }
    }

    private func tearDown() {
        dropQueue()
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
    }

    /// AVFoundation raises Objective-C exceptions over devices that are not ready,
    /// which Swift does not survive.
    private func startEngine() throws {
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        var thrown: Error?
        let exception = SCCatchException { do { try self.setUp() } catch { thrown = error } }
        if let exception { throw VoiceError.audio(exception.reason ?? exception.name.rawValue) }
        if let thrown { throw thrown as? VoiceError ?? .audio(thrown.localizedDescription) }
    }

    private func setUp() throws {
        #if targetEnvironment(simulator)
        if let path = ProcessInfo.processInfo.environment["VOICE_RECORDING"] { return try playInstead(path) }
        #endif
        let input = engine.inputNode
        #if !targetEnvironment(simulator)
        try input.setVoiceProcessingEnabled(true)
        input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        #endif
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        let heard = input.outputFormat(forBus: 0)
        guard heard.sampleRate > 0, heard.channelCount > 0, let mic = MicTap(from: heard, to: onMic) else {
            throw VoiceError.audio("no usable sound from it, \(Int(heard.sampleRate)) Hz, \(heard.channelCount) channels")
        }
        mic.install(on: input)
        tapped = heard
        engine.prepare()
        try engine.start()
        player.play()
    }

    #if targetEnvironment(simulator)
    /// For the tests: a recording in place of the microphone, and a silent speaker.
    private func playInstead(_ path: String) throws {
        let sound = try Data(contentsOf: URL(filePath: path)), onMic = onMic
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0
        engine.prepare()
        try engine.start()
        player.play()
        Task { [weak self] in
            let start = ContinuousClock.now
            for i in 0... {
                guard let self, !self.observers.isEmpty || i < 5 else { return }
                let from = i * 640
                onMic(from + 640 <= sound.count ? sound.subdata(in: from..<from + 640) : Data(count: 640))
                try? await Task.sleep(until: start + .milliseconds(20 * (i + 1)))
            }
        }
    }
    #endif

    // MARK: Playback

    func play(_ data: Data, rate: Double) {
        if rate != format.sampleRate, let new = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) {
            stopPlayback()
            format = new
            engine.connect(player, to: engine.mainMixerNode, format: new)
        }
        let frames = data.count / 2
        guard engine.isRunning, frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let out = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            for i in 0..<frames { out[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768 }
        }
        let seconds = Double(frames) / rate, mine = generation
        queued += 1
        secondsQueued += seconds
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
            Task { @MainActor in self?.played(mine, seconds) }
        }
        if !player.isPlaying { player.play() }
    }

    private func played(_ mine: Int, _ seconds: TimeInterval) {
        guard mine == generation else { return }
        queued -= 1
        secondsQueued = queued == 0 ? 0 : max(0, secondsQueued - seconds)
        if queued == 0 { onIdle() }
    }

    /// Quieter while the person may be talking, before their words say so.
    func duck(_ on: Bool) { player.volume = on ? 0.4 : 1 }

    private func dropQueue() {
        generation += 1
        queued = 0
        secondsQueued = 0
        duck(false)
    }

    func stopPlayback() {
        dropQueue()
        player.stop()
        if engine.isRunning { player.play() }
    }
}

/// The microphone's buffers as the speech server takes them. Used on the audio thread only.
private final class MicTap: @unchecked Sendable {
    private let format: AVAudioFormat
    private let converter: AVAudioConverter
    private let wanted = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private let send: @Sendable (Data) -> Void

    init?(from format: AVAudioFormat, to send: @escaping @Sendable (Data) -> Void) {
        guard let converter = AVAudioConverter(from: format, to: wanted) else { return nil }
        // With echo cancellation there can be several channels; the first is the clean one.
        if format.channelCount > 1 { converter.channelMap = [0] }
        (self.format, self.converter, self.send) = (format, converter, send)
    }

    func install(on input: AVAudioInputNode) {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in self.deliver(buffer) }
    }

    private func deliver(_ buffer: AVAudioPCMBuffer) {
        let room = AVAudioFrameCount(Double(buffer.frameLength) * wanted.sampleRate / format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: wanted, frameCapacity: room) else { return }
        nonisolated(unsafe) var given = false
        var error: NSError?
        // `.noDataNow`, not the end: the resampler goes on into the next buffer without a click.
        converter.convert(to: out, error: &error) { _, status in
            status.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : buffer
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }
        send(Data(bytes: samples, count: Int(out.frameLength) * 2))
    }
}
