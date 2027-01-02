@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import ObjCExceptions
import os

/// The microphone and the speaker, for voice mode.
///
/// One `AVAudioEngine` holds both, with Apple's voice processing on the input:
/// echo cancellation needs to hear what is being played, and it hears it because
/// the playback goes out through the same engine. Without it the agent's own
/// voice comes back through the mic and the speech server hears the person
/// talking over the reply, stopping it a second after it starts.
///
/// Voice processing does not start with every pair of devices (an iPhone's
/// mic through Continuity with a display's speakers, for one: error -10875).
/// Then the engine starts without it, `echoCancelling` is false, and the app's
/// own `EchoCanceller` takes over, fed with what the mixer plays. It needs a few
/// seconds of the first reply to learn the room; until then the mic sends silence
/// while the reply plays, and the voice bar's stop button stops it.
/// `muteWhileSpeaking` false keeps the mic open anyway, for headphones or a close mic.
///
/// The mic is delivered as 16 kHz mono 16-bit PCM, what `/v1/listen` takes; the
/// speech comes in as 24 kHz PCM from `/v1/tts`.
public final class VoiceAudio: @unchecked Sendable {
    public static let micRate: Double = 16_000

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let micFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: micRate, channels: 1, interleaved: true)!
    private var playFormat: AVAudioFormat
    private var converter: AVAudioConverter?

    private let lock = NSLock()
    /// Buffers scheduled and not yet played, and how long they last.
    private var queued = 0
    private var queuedSeconds: TimeInterval = 0
    /// Bumped by `stopPlayback`, so buffers it threw away do not count as played.
    private var generation = 0

    /// The app's own echo cancellation, when Apple's would not start.
    private var canceller: EchoCanceller?
    private let cancellerLock = NSLock()
    private var referenceConverter: AVAudioConverter?
    private let referenceFormat = AVAudioFormat(standardFormatWithSampleRate: EchoCanceller.rate, channels: 1)!
    private static let log = Logger(subsystem: "dev.solocoder.app", category: "voice")

    /// Apple's echo cancellation is on. False when it would not start with
    /// these devices, and voice mode went on without it.
    public private(set) var echoCancelling = true
    /// Why echo cancellation is off.
    public private(set) var echoCancellingProblem: String?

    private var _muteWhileSpeaking = true
    /// Without echo cancellation, silence the mic while the reply plays.
    public var muteWhileSpeaking: Bool {
        get { lock.withLock { _muteWhileSpeaking } }
        set {
            lock.withLock { _muteWhileSpeaking = newValue }
            cancellerLock.withLock { canceller?.alwaysOpen = !newValue }
        }
    }

    /// Mic audio, on the audio thread.
    public var onMic: (@Sendable (Data) -> Void)?
    /// The app's own echo cancellation learned the room, or has to learn it
    /// again; on the audio thread.
    public var onEchoState: (@Sendable (EchoCanceller.State) -> Void)?
    /// The app's own cancellation has the neural model, and can be trusted more.
    public var hasEchoModel: Bool { cancellerLock.withLock { canceller?.hasRemover ?? false } }
    /// How long the person has been quiet during the reply, by the model.
    public var quietFor: TimeInterval { cancellerLock.withLock { canceller?.quietFor ?? 0 } }
    /// What is heard during the reply is too loud to be what the model leaves of it.
    public var clearlyPerson: Bool {
        cancellerLock.withLock { canceller.map { $0.hasRemover && $0.voicePeak > -35 } ?? false }
    }
    /// The test recording asked for in the settings began or ended.
    public var onTestRecording: (@Sendable (Bool) -> Void)?
    private var recording: VoiceTestRecording?
    /// Every scheduled buffer has been heard; on the audio thread.
    public var onPlaybackIdle: (@Sendable () -> Void)?
    /// The engine stopped and could not be started again (the device went away).
    public var onFailure: (@Sendable (String) -> Void)?
    private var configurationObserver: NSObjectProtocol?
    /// Started and not stopped. Main thread only, as `reopening` is.
    private var active = false
    private var reopening: DispatchWorkItem?
    private var hold: HeadsetHold?
    /// Tries since the mic last worked: opening it can itself make headphones change over.
    private var tries = 0
    /// The mic has given sound since the engine was last started.
    private var micArrived = false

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

    /// AVFoundation raises an Objective-C exception where it finds no usable
    /// device, and an iPhone's mic comes and goes. Swift does not survive one: the
    /// app crashes a moment later, somewhere else. So it becomes an error here.
    public static func catching(_ body: () throws -> Void) throws {
        var thrown: Error?
        let exception = SCCatchException {
            do { try body() } catch { thrown = error }
        }
        if let exception {
            log.error("audio exception: \(exception.reason ?? exception.name.rawValue, privacy: .public)")
            throw hasMicrophone ? VoiceAudioError.device(exception.reason ?? "unknown error") : VoiceAudioError.noMicrophone
        }
        if let thrown { throw thrown }
    }

    /// The system has an input device. A Mac mini has none of its own.
    public static var hasMicrophone: Bool {
        var device = AudioDeviceID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown
    }

    /// Before `start`: a Bluetooth headset is given the time to change over to calls.
    @MainActor
    public func prepare() async {
        hold = HeadsetHold()
        guard hold != nil else { return }
        // First the change, then the engine: one that saw the mic before keeps
        // its old rate. The first touch of a headset's mic takes seconds, so it
        // is not on the main thread.
        await HeadsetHold.settle()
        let engine = Unshared(engine)
        await Task.detached { try? Self.catching { _ = engine.value.inputNode } }.value
    }

    /// Handed to one task at a time.
    private struct Unshared: @unchecked Sendable {
        let value: AVAudioEngine
        init(_ value: AVAudioEngine) { self.value = value }
    }

    public func start() throws {
        guard Self.hasMicrophone else { throw VoiceAudioError.noMicrophone }
        do {
            // With a Bluetooth headset it never starts (-10875), takes many seconds
            // to say so, and can leave the mic unusable.
            if hold != nil { throw VoiceAudioError.device("not used with a Bluetooth headset") }
            try Self.catching { try self.startEngine(voiceProcessing: true) }
            echoCancelling = true
            echoCancellingProblem = nil
            cancellerLock.withLock { canceller = nil }
        } catch {
            if hold == nil { forgetEngine() }
            let canceller = EchoCanceller(remover: LocalVQE())
            canceller.alwaysOpen = !muteWhileSpeaking
            cancellerLock.withLock { self.canceller = canceller }
            recording = VoiceTestRecording.ifRequested()
            recording?.onChange = onTestRecording
            do {
                try Self.catching { try self.startEngine(voiceProcessing: false) }
            } catch where hold != nil {
                forgetEngine()
                try Self.catching { try self.startEngine(voiceProcessing: false) }
            }
            echoCancelling = false
            echoCancellingProblem = error.localizedDescription
            Self.log.notice("voice processing is off (\(String(describing: error), privacy: .public)); using the app's echo cancellation, \(canceller.hasRemover ? "with" : "without", privacy: .public) the model")
        }
        active = true
        tries = 0
        expectMic(attempt: 0)
    }

    private func startEngine(voiceProcessing: Bool) throws {
        let input = engine.inputNode
        if voiceProcessing {
            try input.setVoiceProcessingEnabled(true)
            // Voice processing turns other apps down while it runs; music in
            // the background should stay as it was.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)

        // With voice processing on, the input can have several channels; the
        // first is the processed one.
        let inFormat = input.outputFormat(forBus: 0)
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              inFormat.sampleRate > 0, inFormat.channelCount > 0, let converter = AVAudioConverter(from: inFormat, to: micFormat) else {
            throw VoiceAudioError.noMicrophone
        }
        if inFormat.channelCount > 1 { converter.channelMap = [0] }
        self.converter = converter
        let ratio = Self.micRate / inFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, when in
            self?.deliver(buffer, ratio: ratio, at: Self.seconds(when))
        }
        if !voiceProcessing {
            // The mixer says 44.1 kHz until the engine runs, then takes the
            // device's rate: only the buffers themselves say what they hold.
            referenceConverter = nil
            engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, when in
                self?.played(buffer, at: Self.seconds(when))
            }
        }
        lock.withLock { micArrived = false }
        engine.prepare()
        // Headphones plugged in, a Bluetooth mic connecting: the engine stops
        // itself. Opening it again keeps voice mode going on the new device.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            // Not here: the engine must not be let go inside its own notification.
            DispatchQueue.main.async {
                guard let self, self.active else { return }
                self.reopen(after: 0.3, attempt: self.tries + 1)
            }
        }
        try engine.start()
        player.play()
    }

    // MARK: devices that change

    /// AirPods change over from music to calls when their mic opens: the engine
    /// stops, and what it was set up with (48 kHz) is not what they now take
    /// (24 kHz), so starting it again fails with -10868. It is built anew instead,
    /// a few times over: they need a moment, and may change more than once.
    private static let reopenTries = 8

    /// On the main thread, as is all that touches the engine.
    private func reopen(after delay: TimeInterval, attempt: Int) {
        reopening?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reopen(attempt: attempt) }
        reopening = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func reopen(attempt: Int) {
        guard active else { return }
        tries = attempt
        if engine.isRunning, lock.withLock({ micArrived }) { return expectMic(attempt: attempt) }
        // Another mic since: hold that one, and give it its moment.
        if hold?.isCurrent != true {
            hold = HeadsetHold()
            if hold != nil, attempt < Self.reopenTries { return reopen(after: 1.5, attempt: attempt + 1) }
        }
        let voiceProcessing = echoCancelling
        dropQueue()
        forgetEngine()
        cancellerLock.withLock { canceller?.reset() }
        onEchoState?(cancellerLock.withLock { canceller?.state } ?? .learning)
        do {
            guard Self.hasMicrophone else { throw VoiceAudioError.noMicrophone }
            try Self.catching { try self.startEngine(voiceProcessing: voiceProcessing) }
            Self.log.notice("audio reopened after a device change, attempt \(attempt)")
            onPlaybackIdle?()  // what was queued is gone
            expectMic(attempt: attempt)
        } catch {
            Self.log.notice("audio not reopened, attempt \(attempt): \(error.localizedDescription, privacy: .public)")
            guard attempt < Self.reopenTries else {
                onFailure?((error as? VoiceAudioError)?.description
                    ?? "the audio device changed and could not be reopened: \(error.localizedDescription)")
                return
            }
            reopen(after: 0.5, attempt: attempt + 1)
        }
    }

    /// An engine can say it runs and give nothing. If no sound has come from the
    /// mic in a while, open it again.
    private func expectMic(attempt: Int) {
        reopening?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active else { return }
            if self.engine.isRunning, self.lock.withLock({ self.micArrived }) {
                self.tries = 0
                return
            }
            guard attempt < Self.reopenTries else {
                self.onFailure?("the microphone is open but no sound comes from it. Try another in System Settings → Sound → Input")
                return
            }
            self.reopen(attempt: attempt + 1)
        }
        reopening = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// A new engine: a failed one can keep half of what it was set up with.
    private func forgetEngine() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        tearDown()
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
    }

    public func stop() {
        active = false
        defer { hold = nil }
        reopening?.cancel()
        reopening = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        dropQueue()
        tearDown()
        recording?.stop()
        recording = nil
    }

    /// Caught as well: the devices may have just gone, which is often why it stops.
    private func tearDown() {
        try? Self.catching { self.dismantle() }
    }

    private func dismantle() {
        engine.inputNode.removeTap(onBus: 0)
        engine.mainMixerNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        // Off again, so the next start sets it up from a clean engine and other
        // apps get their normal audio back.
        if engine.inputNode.isVoiceProcessingEnabled {
            try? engine.inputNode.setVoiceProcessingEnabled(false)
        }
        if engine.attachedNodes.contains(player) { engine.detach(player) }
    }

    /// When a tap's first sample was heard, or will be: both taps on one clock.
    private static func seconds(_ time: AVAudioTime) -> TimeInterval? {
        time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : nil
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter,
                                to format: AVAudioFormat, ratio: Double) -> AVAudioPCMBuffer? {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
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
        return error == nil && out.frameLength > 0 ? out : nil
    }

    private func deliver(_ buffer: AVAudioPCMBuffer, ratio: Double, at time: TimeInterval?) {
        guard let converter, let out = Self.convert(buffer, with: converter, to: micFormat, ratio: ratio),
              let samples = out.int16ChannelData?[0] else { return }
        let count = Int(out.frameLength)
        lock.withLock { micArrived = true }
        let playing = isPlaying
        recording?.heard((0..<count).map { Float(samples[$0]) / 32768 }, at: time)
        cancellerLock.lock()
        guard let canceller else {
            cancellerLock.unlock()
            onMic?(Data(bytes: samples, count: count * 2))
            return
        }
        let before = canceller.state
        let heard = (0..<count).map { Float(samples[$0]) / 32768 }
        let clean = canceller.microphone(heard, at: time, playing: playing)
        let state = canceller.state, delay = canceller.delay ?? 0, reduction = canceller.reduction
        let notes = canceller.notes
        canceller.notes = []
        cancellerLock.unlock()
        for note in notes { Self.log.notice("echo: \(note, privacy: .public)") }
        if state != before {
            Self.log.notice("echo: \(String(describing: state), privacy: .public), delay \(Int(delay * 1000)) ms, \(Int(reduction)) dB quieter")
            onEchoState?(state)
        }
        guard !clean.isEmpty else { return }
        let pcm = clean.map { Int16(max(-1, min(1, $0)) * 32767).littleEndian }
        onMic?(pcm.withUnsafeBytes { Data($0) })
    }

    /// What the speaker is given, for the canceller to look for in the mic.
    private func played(_ buffer: AVAudioPCMBuffer, at time: TimeInterval?) {
        if referenceConverter?.inputFormat != buffer.format {
            referenceConverter = AVAudioConverter(from: buffer.format, to: referenceFormat)
            if buffer.format.channelCount > 1 { referenceConverter?.channelMap = [0] }
            Self.log.notice("reference: \(buffer.format.sampleRate) Hz, \(buffer.format.channelCount) channels")
        }
        guard let referenceConverter,
              let out = Self.convert(buffer, with: referenceConverter, to: referenceFormat,
                                     ratio: EchoCanceller.rate / buffer.format.sampleRate),
              let samples = out.floatChannelData?[0] else { return }
        let sound = Array(UnsafeBufferPointer(start: samples, count: Int(out.frameLength)))
        recording?.played(sound, at: time)
        cancellerLock.withLock { canceller?.reference(sound, at: time) }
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
        let seconds = Double(frames) / playFormat.sampleRate
        let mine: Int = lock.withLock {
            queued += 1
            queuedSeconds += seconds
            return generation
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.played(generation: mine, seconds: seconds)
        }
        if !player.isPlaying { resumePlayer() }
    }

    /// Quieter while the person may be talking, before their words say so.
    public func duck(_ on: Bool) { player.volume = on ? 0.2 : 1 }

    /// Stop talking now: everything queued is dropped.
    public func stopPlayback() {
        dropQueue()
        resumePlayer()
    }

    private func dropQueue() {
        duck(false)
        lock.withLock {
            generation += 1
            queued = 0
            queuedSeconds = 0
        }
        player.stop()
    }

    /// Starting a player raises on a stopped engine, and also on one that says it
    /// runs while headphones change over. It is started again with the engine then.
    private func resumePlayer() {
        guard engine.isRunning else { return }
        try? Self.catching { self.player.play() }
    }

    public var isPlaying: Bool { lock.withLock { queued > 0 } }

    /// How much of the speech queued is still to be heard.
    public var secondsQueued: TimeInterval { lock.withLock { queuedSeconds } }

    private func played(generation mine: Int, seconds: TimeInterval) {
        let idle: Bool = lock.withLock {
            guard mine == generation else { return false }
            queued = max(0, queued - 1)
            queuedSeconds = queued == 0 ? 0 : max(0, queuedSeconds - seconds)
            return queued == 0
        }
        if idle { onPlaybackIdle?() }
    }

    private func reconnect(_ rate: Double) {
        stopPlayback()
        player.stop()
        playFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        try? Self.catching { self.engine.connect(self.player, to: self.engine.mainMixerNode, format: self.playFormat) }
        resumePlayer()
    }
}

public enum VoiceAudioError: Error, CustomStringConvertible {
    case noMicrophone
    case microphoneDenied
    case device(String)

    public var description: String {
        switch self {
        case .noMicrophone: return "no microphone found. If you use your iPhone's, bring it near, locked, and try again"
        case .microphoneDenied: return "SoloCoder may not use the microphone: allow it in System Settings → Privacy & Security → Microphone"
        case .device(let why): return "the microphone or speaker would not start: \(why)"
        }
    }
}
