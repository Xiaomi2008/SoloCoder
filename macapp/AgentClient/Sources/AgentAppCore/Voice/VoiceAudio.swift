@preconcurrency import AVFoundation
import Foundation

/// The microphone and the speaker, for voice mode.
///
/// One `AVAudioEngine` holds both, with Apple's voice processing on the input:
/// echo cancellation needs to hear what is being played, and it hears it because
/// the playback goes out through the same engine. Without it the agent's own
/// voice comes back through the mic and the speech server hears the person
/// talking over the reply, stopping it a second after it starts.
///
/// The mic is delivered as 16 kHz mono 16-bit PCM, what `/v1/listen` takes; the
/// speech comes in as 24 kHz PCM from `/v1/tts`.
public final class VoiceAudio: @unchecked Sendable {
    public static let micRate: Double = 16_000

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let micFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: micRate, channels: 1, interleaved: true)!
    private var playFormat: AVAudioFormat
    private var converter: AVAudioConverter?

    private let lock = NSLock()
    /// Buffers scheduled and not yet played.
    private var queued = 0
    /// Bumped by `stopPlayback`, so buffers it threw away do not count as played.
    private var generation = 0

    /// Mic audio, on the audio thread.
    public var onMic: (@Sendable (Data) -> Void)?
    /// Every scheduled buffer has been heard; on the audio thread.
    public var onPlaybackIdle: (@Sendable () -> Void)?
    /// The engine stopped and could not be started again (the device went away).
    public var onFailure: (@Sendable (String) -> Void)?
    private var configurationObserver: NSObjectProtocol?

    public init(playRate: Double = 24_000) {
        playFormat = AVAudioFormat(standardFormatWithSampleRate: playRate, channels: 1)!
    }

    /// Ask for the microphone. False when the person said no, now or before.
    public static func requestMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    public func start() throws {
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(true)
        // Voice processing turns other apps down while it runs; music in the
        // background should stay as it was.
        input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)

        // With voice processing on, the input can have several channels; the
        // first is the processed one.
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, let converter = AVAudioConverter(from: inFormat, to: micFormat) else {
            throw VoiceAudioError.noMicrophone
        }
        if inFormat.channelCount > 1 { converter.channelMap = [0] }
        self.converter = converter
        let ratio = Self.micRate / inFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
            self?.deliver(buffer, ratio: ratio)
        }
        engine.prepare()
        try engine.start()
        player.play()
        // Headphones plugged in, a Bluetooth mic connecting: the engine stops
        // itself. Starting it again keeps voice mode going on the new device.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.restartAfterDeviceChange()
        }
    }

    private func restartAfterDeviceChange() {
        guard !engine.isRunning else { return }
        stopPlayback()
        do {
            try engine.start()
            player.play()
        } catch {
            onFailure?("the audio device changed and could not be reopened: \(error.localizedDescription)")
        }
    }

    public func stop() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        stopPlayback()
        player.stop()
        engine.stop()
        // Off again, so the next start sets it up from a clean engine and other
        // apps get their normal audio back.
        try? engine.inputNode.setVoiceProcessingEnabled(false)
    }

    private func deliver(_ buffer: AVAudioPCMBuffer, ratio: Double) {
        guard let converter else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: micFormat, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        // `.noDataNow` rather than `.endOfStream` after the one buffer: the
        // resampler keeps its state for the next tap, so there is no click at
        // every buffer edge.
        converter.convert(to: out, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData else { return }
        onMic?(Data(bytes: samples[0], count: Int(out.frameLength) * 2))
    }

    // MARK: playback

    /// Queue 16-bit PCM at `rate` (the speech server says which in its `start`).
    public func play(pcm16 data: Data, rate: Double) {
        if rate != playFormat.sampleRate { reconnect(rate) }
        let frames = data.count / 2
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { channel[i] = Float(Int16(littleEndian: samples[i])) / 32768 }
        }
        let mine: Int = lock.withLock {
            queued += 1
            return generation
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.played(generation: mine)
        }
        if engine.isRunning, !player.isPlaying { player.play() }
    }

    /// Stop talking now: everything queued is dropped.
    public func stopPlayback() {
        lock.withLock {
            generation += 1
            queued = 0
        }
        player.stop()
        // Starting a player on a stopped engine raises; it is started with the engine.
        if engine.isRunning { player.play() }
    }

    public var isPlaying: Bool { lock.withLock { queued > 0 } }

    private func played(generation mine: Int) {
        let idle: Bool = lock.withLock {
            guard mine == generation else { return false }
            queued = max(0, queued - 1)
            return queued == 0
        }
        if idle { onPlaybackIdle?() }
    }

    private func reconnect(_ rate: Double) {
        stopPlayback()
        player.stop()
        playFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        if engine.isRunning { player.play() }
    }
}

public enum VoiceAudioError: Error, CustomStringConvertible {
    case noMicrophone
    case microphoneDenied

    public var description: String {
        switch self {
        case .noMicrophone: return "no microphone to listen with"
        case .microphoneDenied: return "SoloCoder may not use the microphone: allow it in System Settings → Privacy & Security → Microphone"
        }
    }
}
