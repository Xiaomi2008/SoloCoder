import Accelerate
import Foundation

/// Takes the agent's own voice out of the microphone, for the devices Apple's
/// voice processing will not start with.
///
/// It is given what is played (`reference`) and what is heard (`microphone`),
/// both 16 kHz mono with the time of their first sample, and returns the mic
/// with the reply removed:
///
/// 1. **Delay.** A TV and a wireless mic add a few hundred milliseconds between
///    them. The lag is found by correlating the two signals (GCC-PHAT).
/// 2. **Echo path.** An adaptive filter (partitioned-block frequency-domain
///    Kalman) learns what the speaker, the room and the mic do to the sound, and
///    subtracts its prediction. It slows down by itself when the person talks.
/// 3. **What is left.** The filter never gets everything, and a speech detector
///    hears a faint voice as a voice. So while the reply plays, the mic is let
///    through only when it holds clearly more than the leftover expected.
///
/// With an `EchoRemover` (`LocalVQE`) that does steps 2 and 3 far better, and from
/// the first word; the rest here is for when it is missing.
///
/// Without one, until the first two have settled, a few seconds into the first reply, the mic
/// is silent while the reply plays: a missed interruption is better than a reply
/// that stops itself. Not thread-safe; `VoiceAudio` holds a lock around it.
public final class EchoCanceller {
    public enum State: Equatable, Sendable {
        /// Not known yet how the reply reaches the mic.
        case learning
        /// The reply is being removed: talking over it works.
        case cancelling
        /// The reply does not reach the mic (headphones): nothing to remove.
        case noEcho
    }

    public static let rate = 16_000.0
    static let block = 256                    // 16 ms
    private static let bins = block + 1
    private static let partitions = 20        // a 320 ms echo tail
    private static let headroom = 512         // the filter starts this far before the lag found
    private static let replay = 16            // blocks sent again when the gate opens, for the first words
    private static let maxLag = 20_800, minLag = -3_200
    private static let ringSize = 1 << 17

    public private(set) var state: State = .learning
    /// Lag from playing a sound to hearing it.
    public private(set) var delay: TimeInterval?
    /// How much quieter the filter makes the echo, in dB.
    public var reduction: Double { micPower > 0 && errPower > 0 ? 10 * log10(micPower / errPower) : 0 }
    /// What happened since this was last emptied, for the log: numbers, no audio.
    public var notes: [String] = []
    private var sinceNote = 0
    private var peakRatio: Float = 0
    private var level: Float = 0, loudest: Float = 0
    private var hush = 0                      // blocks still to silence after speech was last queued
    /// Pass everything the filter leaves, without waiting for clear speech.
    public var alwaysOpen = false

    private let fft = RealDFT(2 * EchoCanceller.block)
    private lazy var longFFT = RealDFT(1 << 16)

    // The two signals on one timeline, in samples.
    private var origin: Double?
    private var ref = Track(size: EchoCanceller.ringSize)
    private var mic = Track(size: EchoCanceller.ringSize)
    private var next: Int?                    // the next mic sample to process
    private var lastSound = Int.min / 2       // the last reference sample that was not silence

    // Delay search.
    private var cross = Spectrum(1 << 15 + 1)
    private var sinceSearch = 0
    private var candidate: Int?
    private var lag: Int?

    // The filter: one spectrum per partition, newest reference first.
    private var refSpectra: [Spectrum] = []
    private var weights: [Spectrum] = []
    private var uncertainty: [[Float]] = []
    private var errorPower: [Float] = []

    // Leftover echo, on windowed frames.
    private let window: [Float]
    private var lastError = [Float](repeating: 0, count: EchoCanceller.block)
    private var lastEcho = [Float](repeating: 0, count: EchoCanceller.block)
    private var overlap = [Float](repeating: 0, count: EchoCanceller.block)
    private var echoPower = [Float](repeating: 0, count: EchoCanceller.bins)
    /// The share of the predicted echo that is left, bin by bin: two running
    /// energies, since an average of ratios is ruled by the quiet moments.
    private var leftEnergy = [Float](repeating: 0, count: EchoCanceller.bins)
    private var echoEnergy = [Float](repeating: 0, count: EchoCanceller.bins)
    private var leak = [Float](repeating: 1, count: EchoCanceller.bins)
    private var noise = [Float](repeating: 1e-3, count: EchoCanceller.bins)
    private var steady = [Float](repeating: 1e-3, count: EchoCanceller.bins)
    private var micPower = 0.0, errPower = 0.0
    private var goodBlocks = 0
    private var quietShare = 0.0, quietSeen = 0.0

    /// The last blocks' excess over the expected leftover, in dB.
    private var recent: [Float] = []
    /// The best the filter has done lately, which talking over the reply does not lower.
    private var bestReduction = 0.0
    private var openFor = 0
    private var held: [[Float]] = []
    /// The mic is being passed on, not silenced.
    public private(set) var isOpen = true

    private var remover: EchoRemover?
    /// The neural remover is doing the work.
    public var hasRemover: Bool { remover != nil }
    /// With a remover: which of the last blocks were loud enough to be a voice.
    private var loudBlocks: [Bool] = []
    /// Seconds since a block last was: how long the person has been quiet.
    public private(set) var quietFor: TimeInterval = 0
    /// The loudest the voice has been since the gate last opened, in dB.
    public private(set) var voicePeak: Float = 0
    /// What a remover leaves of the reply is near silence; a voice is far above.
    private static let voiceLevel: Float = -50

    public init(remover: EchoRemover? = nil) {
        self.remover = remover
        window = (0..<(2 * Self.block)).map { sin(Float.pi * (Float($0) + 0.5) / Float(2 * Self.block)) }
        resetFilter()
    }

    /// Forget everything: other devices, another room.
    public func reset() {
        origin = nil
        ref = Track(size: Self.ringSize)
        mic = Track(size: Self.ringSize)
        next = nil
        lastSound = Int.min / 2
        cross = Spectrum(1 << 15 + 1)
        candidate = nil
        lag = nil
        delay = nil
        quietShare = 0
        quietSeen = 0
        held = []
        isOpen = true
        remover?.reset()
        resetFilter()
    }

    private func resetFilter() {
        refSpectra = Array(repeating: Spectrum(Self.bins), count: Self.partitions)
        weights = refSpectra
        // Later parts of an echo are quieter, so less is expected of them.
        uncertainty = (0..<Self.partitions).map {
            [Float](repeating: pow(10, -Float($0) / 10), count: Self.bins)
        }
        errorPower = [Float](repeating: 0, count: Self.bins)
        leftEnergy = [Float](repeating: 0, count: Self.bins)
        echoEnergy = leftEnergy
        leak = [Float](repeating: 1, count: Self.bins)
        echoPower = [Float](repeating: 0, count: Self.bins)
        micPower = 0
        errPower = 0
        goodBlocks = 0
        openFor = 0
        recent = []
        bestReduction = 0
        state = remover == nil ? .learning : .cancelling
    }

    // MARK: the signals

    /// Audio going to the speaker; `time` is when its first sample plays.
    public func reference(_ samples: [Float], at time: TimeInterval?) {
        let start = ref.append(samples, at: position(time))
        if let last = samples.lastIndex(where: { abs($0) > 1e-3 }) { lastSound = start + last }
    }

    /// Audio from the mic; `time` is when its first sample was heard. Returns what
    /// is ready of the cleaned signal. `playing` says speech is
    /// queued, so the reference for this moment is worth waiting for.
    public func microphone(_ samples: [Float], at time: TimeInterval?, playing: Bool) -> [Float] {
        let start = mic.append(samples, at: position(time))
        if next == nil || start > mic.end - samples.count + Self.ringSize / 2 { next = start }
        guard var at = next else { return [] }
        // A gap or a jump in the mic's clock: go on from where it is now.
        if at > mic.end || mic.end - at > Self.ringSize / 4 { at = start }
        var out: [Float] = []
        while at + Self.block <= mic.end {
            let needed = at + Self.block - (lag.map { $0 - Self.headroom } ?? 0)
            let sounding = playing || at - lastSound < 8_000
            if sounding, ref.end < needed, mic.end - at < 4_800 { break }
            out += process(at, playing: playing)
            at += Self.block
        }
        next = at
        return out
    }

    private func position(_ time: TimeInterval?) -> Int? {
        guard let time else { return nil }
        if origin == nil { origin = time - 4 }
        return Int(((time - origin!) * Self.rate).rounded())
    }

    // MARK: one block

    private func process(_ at: Int, playing: Bool) -> [Float] {
        let n = Self.block
        let heard = mic.read(at, n)
        let shift = lag.map { $0 - Self.headroom } ?? 0
        // Is the reply sounding in the room now, or was it a moment ago?
        let from = lag == nil ? at - 9_600 : at - shift - n * Self.partitions
        let far = ref.peak(from, at + n - shift - from) > 1e-3

        searchDelay(at + n, far: far)

        if remover != nil {
            if let out = removed(heard, played: ref.read(at - shift, n), far: far, playing: playing) { return out }
            remover = nil
            notes.append("the echo model failed; using the filter")
            resetFilter()
        }

        // Predict the echo and take it off.
        var error = heard
        var echo = [Float](repeating: 0, count: n)
        if lag != nil, far {
            refSpectra.removeLast()
            refSpectra.insert(fft.forward(ref.read(at - shift - n, 2 * n)), at: 0)
            var sum = Spectrum(Self.bins)
            for p in 0..<Self.partitions { sum.addProduct(weights[p], refSpectra[p]) }
            echo = Array(fft.inverse(sum)[n...])
            for i in 0..<n { error[i] = heard[i] - echo[i] }
            adapt(error)
            track(heard: heard, error: error, loud: ref.peak(at - shift, n) > 0.01)
        } else if lag != nil {
            refSpectra.removeLast()
            refSpectra.insert(Spectrum(Self.bins), at: 0)
        }

        // The player says when it has speech, whatever the reference's timing says:
        // both must be quiet, and the room for a while, before the mic is simply open.
        hush = playing ? (lag == nil ? 50 : 20) : max(0, hush - 1)
        if far || playing {
            sinceNote += 1
            if sinceNote >= 125 {
                sinceNote = 0
                notes.append("\(state), lag \(lag.map { $0 / 16 } ?? -1) ms, match \(Int(peakRatio * 10)), "
                    + "\(Int(reduction)) dB quieter, voice level \(Int(level * 10)), sound \(far)")
            }
        }
        return gate(error: error, echo: echo, sounding: far, far: far || hush > 0)
    }

    /// The block with the reply removed by the model: silence, unless a voice is left.
    private func removed(_ heard: [Float], played: [Float], far: Bool, playing: Bool) -> [Float]? {
        guard let clean = remover?.clean(heard, played: played) else { return nil }
        hush = playing ? 35 : max(0, hush - 1)
        guard far || hush > 0 else {
            loudBlocks = []
            quietFor = 0
            voicePeak = 0  // nothing is playing: whatever is heard is the room
            openFor = 0
            held = []
            isOpen = true
            return heard
        }
        level = 10 * log10(vDSP.meanSquare(clean) + 1e-10)
        loudest = max(loudest, level)
        loudBlocks.append(level > Self.voiceLevel)
        quietFor = level > Self.voiceLevel ? 0 : quietFor + 0.016
        if loudBlocks.count > 5 { loudBlocks.removeFirst() }
        if loudBlocks.filter({ $0 }).count >= 3 {
            if openFor == 0 { voicePeak = level }
            if openFor == 0 { notes.append("opened: a voice at \(Int(level)) dB") }
            // Long, so a pause between words does not cut the sentence: what is
            // let through meanwhile is as good as silent.
            openFor = 75
        } else if openFor > 0 {
            openFor -= 1
        }
        if openFor > 0 { voicePeak = max(voicePeak, level) }
        sinceNote += 1
        if sinceNote >= 125 {
            sinceNote = 0
            notes.append("model, lag \(lag.map { $0 / 16 } ?? -1) ms, loudest left \(Int(loudest)) dB")
            loudest = -100
        }
        if alwaysOpen { return clean }
        guard openFor > 0 else {
            isOpen = false
            held.append(clean)
            if held.count > Self.replay { held.removeFirst() }
            return [Float](repeating: 0, count: clean.count)
        }
        defer { held = [] }
        let opening = !isOpen
        isOpen = true
        return opening ? held.flatMap { $0 } + clean : clean
    }

    /// The Kalman step: how far to trust this block depends, bin by bin, on how
    /// unsure the filter is and how much of the error is not echo.
    private func adapt(_ error: [Float]) {
        let n = Self.block
        let e = fft.forward([Float](repeating: 0, count: n) + error)
        for k in 0..<Self.bins {
            let p = e.re[k] * e.re[k] + e.im[k] * e.im[k]
            errorPower[k] = errorPower[k] == 0 ? p : 0.9 * errorPower[k] + 0.1 * p
        }
        var denominator = errorPower
        for p in 0..<Self.partitions {
            let x = refSpectra[p]
            for k in 0..<Self.bins {
                denominator[k] += 0.5 * uncertainty[p][k] * (x.re[k] * x.re[k] + x.im[k] * x.im[k])
            }
        }
        let keep: Float = 0.9995
        for p in 0..<Self.partitions {
            let x = refSpectra[p]
            var step = Spectrum(Self.bins)
            for k in 0..<Self.bins {
                let gain = uncertainty[p][k] / (denominator[k] + 1e-6)
                step.re[k] = gain * (x.re[k] * e.re[k] + x.im[k] * e.im[k])
                step.im[k] = gain * (x.re[k] * e.im[k] - x.im[k] * e.re[k])
                let power = x.re[k] * x.re[k] + x.im[k] * x.im[k]
                uncertainty[p][k] *= max(0, 1 - 0.5 * gain * power)
            }
            // Keep each partition a filter of `block` taps.
            var taps = fft.inverse(step)
            for i in n..<(2 * n) { taps[i] = 0 }
            let change = fft.forward(taps)
            for k in 0..<Self.bins {
                weights[p].re[k] += change.re[k]
                weights[p].im[k] += change.im[k]
                let w = weights[p].re[k] * weights[p].re[k] + weights[p].im[k] * weights[p].im[k]
                uncertainty[p][k] = keep * uncertainty[p][k] + (1 - keep) * w + 1e-9
            }
        }
    }

    /// The filter is ready once it has made the echo clearly quieter for a while.
    private func track(heard: [Float], error: [Float], loud: Bool) {
        guard loud else { return }
        micPower = 0.97 * micPower + 0.03 * Double(vDSP.meanSquare(heard))
        errPower = 0.97 * errPower + 0.03 * Double(vDSP.meanSquare(error))
        bestReduction = max(bestReduction - 0.005, reduction)
        goodBlocks = reduction > 6 ? goodBlocks + 1 : max(0, goodBlocks - 1)
        if state != .cancelling, goodBlocks >= 40 { state = .cancelling }
    }

    // MARK: what is let through

    private func gate(error: [Float], echo: [Float], sounding: Bool, far: Bool) -> [Float] {
        let n = Self.block
        var spectrum = fft.forward(vDSP.multiply(lastError + error, window))
        let predicted = fft.forward(vDSP.multiply(lastEcho + echo, window))
        lastError = error
        lastEcho = echo

        var power = [Float](repeating: 0, count: Self.bins)
        for k in 0..<Self.bins {
            power[k] = spectrum.re[k] * spectrum.re[k] + spectrum.im[k] * spectrum.im[k]
            let y = predicted.re[k] * predicted.re[k] + predicted.im[k] * predicted.im[k]
            // The room rings on a little after the prediction ends.
            echoPower[k] = max(y, 0.8 * echoPower[k])
        }
        // A speaker that distorts puts sound where the prediction has none, so
        // every bin expects a share of the whole echo as well as its own.
        let spill = 0.1 * vDSP.mean(echoPower[4..<140])
        let expected = vDSP.add(spill, echoPower)

        // How far above the leftover expected is it, over the bands of speech?
        var excess: Float = 0, overNoise: Float = 0
        let bands = 8, width = 16, first = 6
        for b in 0..<bands {
            var got: Float = 0, leftover: Float = 0, floor: Float = 0
            for k in (first + b * width)..<(first + (b + 1) * width) {
                got += power[k]
                leftover += leak[k] * expected[k]
                floor += 2 * noise[k]
            }
            excess += min(15, max(0, 10 * log10((got + 1e-9) / (leftover + floor + 1e-9))))
            overNoise += min(15, max(0, 10 * log10((got + 1e-9) / (2 * floor + 1e-9))))
        }
        excess /= Float(bands)
        overNoise /= Float(bands)

        // Leftover echo comes in bursts and speech goes on, so it is the average
        // of 200 ms that counts. A room that cancels badly has bigger bursts and
        // asks for louder talking, rather than have the reply stop itself.
        if far, state == .cancelling {
            recent.append(excess)
            if recent.count > 12 { recent.removeFirst() }
            let bar = 4.5 + 0.25 * Float(max(0, 17 - bestReduction))
            level = recent.reduce(0, +) / 12
            if level > bar, openFor == 0 { notes.append("opened: voice level \(Int(level * 10)) over \(Int(bar * 10))") }
            loudest = max(loudest, level)
            if level > bar { openFor = 25 } else if openFor > 0 {
                openFor -= 1
                if openFor == 0 { notes.append("closed: voice level reached \(Int(loudest * 10))") }
            }
            if openFor == 0 { loudest = 0 }
        } else {
            recent = []
            openFor = 0
        }

        if far, lag != nil {
            // What is above the expected is probably the person, and is learned
            // from only slowly: enough to recover when it was echo after all.
            let speed: Float = state != .cancelling || excess < 5 ? 0.02 : 0.002
            for k in 0..<Self.bins where expected[k] > 4 * noise[k] {
                leftEnergy[k] += speed * (power[k] - leftEnergy[k])
                echoEnergy[k] += speed * (expected[k] - echoEnergy[k])
                leak[k] = min(4, leftEnergy[k] / (echoEnergy[k] + 1e-9))
            }
        }
        for k in 0..<Self.bins {
            steady[k] += 0.1 * (power[k] - steady[k])
            noise[k] = steady[k] < noise[k] ? 0.8 * noise[k] + 0.2 * steady[k] : min(noise[k] * 1.005 + 1e-9, 10)
        }
        if sounding, lag == nil { listenForNoEcho(quiet: overNoise < 2) }

        if far, state == .cancelling {
            for k in 0..<Self.bins {
                let g = max(0.1, 1 - 1.5 * leak[k] * expected[k] / (power[k] + 1e-9))
                spectrum.re[k] *= g
                spectrum.im[k] *= g
            }
        }
        let frame = vDSP.multiply(fft.inverse(spectrum), window)
        let clean = vDSP.add(overlap, frame[..<n])
        overlap = Array(frame[n...])

        let silence = [Float](repeating: 0, count: n)
        guard !far || alwaysOpen || state == .noEcho || openFor > 0 else {
            isOpen = false
            held.append(clean)
            if held.count > Self.replay { held.removeFirst() }
            return silence
        }
        defer { held = [] }
        // Opened by speech: what led up to it goes first. Opened because the reply
        // ended: that was only echo.
        let opening = !isOpen && far && openFor > 0
        isOpen = true
        return opening ? held.flatMap { $0 } + clean : clean
    }

    /// The reply has played for seconds and the mic is as quiet as before it.
    private func listenForNoEcho(quiet: Bool) {
        quietSeen = 0.998 * quietSeen + 1
        quietShare = 0.998 * quietShare + (quiet ? 1 : 0)
        guard quietSeen > 90 else { return }
        if quietShare / quietSeen > 0.9 { state = .noEcho }
        else if state == .noEcho, quietShare / quietSeen < 0.5 { state = .learning }
    }

    // MARK: delay

    /// Every half second of reply, look at the last two for the lag that lines
    /// the two signals up. Two looks must agree before it is believed.
    private func searchDelay(_ end: Int, far: Bool) {
        guard far else { return }
        sinceSearch += 1
        guard sinceSearch >= 32 else { return }
        sinceSearch = 0
        let span = 32_000
        let start = end - span
        let played = ref.read(start - Self.maxLag, span + Self.maxLag - Self.minLag)
        let heard = mic.read(start, span)
        guard vDSP.meanSquare(played) > 1e-6, vDSP.meanSquare(heard) > 1e-10 else { return }
        let size = longFFT.size
        let x = longFFT.forward(played + [Float](repeating: 0, count: size - played.count))
        let d = longFFT.forward(heard + [Float](repeating: 0, count: size - span))
        // Phases only, 150 Hz to 4 kHz: loudness and room colour do not move the peak.
        let low = 150 * size / 16_000, high = 4_000 * size / 16_000
        for k in low..<high {
            let re = x.re[k] * d.re[k] + x.im[k] * d.im[k]
            let im = x.im[k] * d.re[k] - x.re[k] * d.im[k]
            let m = (re * re + im * im).squareRoot() + 1e-12
            cross.re[k] = 0.6 * cross.re[k] + re / m
            cross.im[k] = 0.6 * cross.im[k] + im / m
        }
        let c = longFFT.inverse(cross)[0...(Self.maxLag - Self.minLag)]
        let (index, peak) = vDSP.indexOfMaximum(c)
        peakRatio = peak / (vDSP.rootMeanSquare(c) + 1e-12)
        guard peakRatio > 7 else { candidate = nil; return }
        let found = Self.maxLag - Int(index)
        defer { candidate = found }
        guard let candidate, abs(candidate - found) < 48 else { return }
        if let lag, found - lag > -Self.headroom + 64, found - lag < 2_048 { return }
        lag = found
        delay = Double(found) / Self.rate
        notes.append("found the reply in the mic, \(found / 16) ms late")
        resetFilter()
    }
}

/// Samples on the shared timeline, the last few seconds of them.
private struct Track {
    private var ring: [Float]
    private(set) var end = 0
    private var started = false
    /// How far this stream's timestamps sit from its sample count. A slow change
    /// is the clocks drifting, which the filter follows; a jump is lost audio.
    private var offset = 0.0
    private var strays = 0

    init(size: Int) { ring = [Float](repeating: 0, count: size) }

    /// Returns where the first sample went.
    mutating func append(_ samples: [Float], at position: Int?) -> Int {
        if let position {
            if !started {
                end = position
                started = true
            }
            let off = Double(position - end)
            if abs(off - offset) < 480 {
                offset += 0.05 * (off - offset)
                strays = 0
            } else {
                strays += 1
                if strays >= 3 {
                    let to = position - Int(offset)
                    if to > end { for i in end..<min(to, end + ring.count) { ring[i & (ring.count - 1)] = 0 } }
                    end = to
                    strays = 0
                }
            }
        }
        started = true
        let start = end
        for (i, s) in samples.enumerated() { ring[(start + i) & (ring.count - 1)] = s }
        end = start + samples.count
        return start
    }

    func read(_ from: Int, _ count: Int) -> [Float] {
        (from..<(from + count)).map { valid($0) ? ring[$0 & (ring.count - 1)] : 0 }
    }

    func peak(_ from: Int, _ count: Int) -> Float {
        var top: Float = 0
        for i in from..<(from + max(0, count)) where valid(i) { top = max(top, abs(ring[i & (ring.count - 1)])) }
        return top
    }

    private func valid(_ i: Int) -> Bool { i >= 0 && i < end && i >= end - ring.count }
}

private struct Spectrum {
    var re: [Float]
    var im: [Float]

    init(_ bins: Int) {
        re = [Float](repeating: 0, count: bins)
        im = re
    }

    mutating func addProduct(_ a: Spectrum, _ b: Spectrum) {
        for k in 0..<re.count {
            re[k] += a.re[k] * b.re[k] - a.im[k] * b.im[k]
            im[k] += a.re[k] * b.im[k] + a.im[k] * b.re[k]
        }
    }
}

/// A Fourier transform of real signals: bins 0 to size/2, the inverse scaled back.
private final class RealDFT {
    let size: Int
    private let ahead: vDSP_DFT_Setup
    private let back: vDSP_DFT_Setup

    init(_ size: Int) {
        self.size = size
        ahead = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .FORWARD)!
        back = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .INVERSE)!
    }

    deinit {
        vDSP_DFT_DestroySetup(ahead)
        vDSP_DFT_DestroySetup(back)
    }

    func forward(_ signal: [Float]) -> Spectrum {
        let zero = [Float](repeating: 0, count: size)
        var re = zero, im = zero
        vDSP_DFT_Execute(ahead, signal, zero, &re, &im)
        var out = Spectrum(0)
        out.re = Array(re[0...(size / 2)])
        out.im = Array(im[0...(size / 2)])
        return out
    }

    func inverse(_ s: Spectrum) -> [Float] {
        var inRe = s.re, inIm = s.im
        inRe.reserveCapacity(size)
        inIm.reserveCapacity(size)
        for k in stride(from: size / 2 - 1, to: 0, by: -1) {
            inRe.append(s.re[k])
            inIm.append(-s.im[k])
        }
        var re = [Float](repeating: 0, count: size), im = re
        vDSP_DFT_Execute(back, inRe, inIm, &re, &im)
        return vDSP.divide(re, Float(size))
    }
}
