import AVFoundation
import NaturalLanguage
import SwiftUI
import WatchKit

/// One screen's page: it is asked for again and again while the screen is looked at.
@MainActor
final class PageModel: ObservableObject {
    @Published private(set) var page: WatchPage?
    /// Why the iPhone cannot be asked. Gone when it can.
    @Published private(set) var problem: String?
    /// Why the last act was not done. It stays until the next one.
    @Published var undone: String?
    /// An act is on its way to the iPhone.
    @Published private(set) var acting = false
    /// It listens to the person.
    @Published private(set) var listening = false
    /// The words so far of what they say.
    @Published private(set) var heard = ""
    private(set) var place: WatchRequest.Place
    private let microphone = Microphone()
    private var done = false
    /// They spoke, so the answer is spoken too.
    private var spoken = false
    private var mark: String?
    private var opened = false

    init(_ place: WatchRequest.Place) { self.place = place }

    /// Until the screen goes away.
    func follow() async {
        opened = false
        while !Task.isCancelled {
            if !acting, !listening { await look() }
            try? await Task.sleep(for: .seconds(page?.working != nil ? 1.5 : 4))
        }
    }

    private func look() async {
        do {
            let asked = place
            let new = try await PhoneLink.shared.ask(WatchRequest(place: asked, fresh: !opened, have: mark))
            opened = true
            guard !acting, !listening, asked == place else { return }  // older than what was done since
            if let new { show(new) }
            if problem != nil { problem = nil }
        } catch is CancellationError {
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
    }

    /// True when the iPhone did it.
    @discardableResult
    func act(_ act: WatchRequest.Act) async -> Bool {
        guard !acting else { return false }
        acting = true
        undone = nil
        spoken = false
        defer { acting = false }
        do {
            guard let new = try await PhoneLink.shared.ask(WatchRequest(place: place, act: act)) else { return false }
            place = new.page.place
            show(new)
            undone = new.page.problem
        } catch { undone = error.localizedDescription }
        if undone != nil { WKInterfaceDevice.current().play(.failure) }
        return undone == nil
    }

    /// Listens until the person is done, which the speech server hears or a second tap says.
    /// What they said is then on its way as if typed.
    func talk() async {
        guard !acting, !listening else { return }
        Speaker.shared.stop()
        (listening, done, spoken, heard, undone) = (true, false, false, "", nil)
        WKInterfaceDevice.current().play(.start)
        defer { microphone.stop(); listening = false; heard = "" }
        do {
            try await microphone.start()
            let id = UUID(), start = Date()
            for part in 0... {
                try await Task.sleep(for: .milliseconds(300))
                let time = Date().timeIntervalSince(start)
                if time > 90 || time > 10 && heard.isEmpty { done = true }
                if done { microphone.stop() }
                let sound = microphone.take()
                let request = WatchRequest(place: place, sound: .init(id: id, part: part, audio: sound, last: done && microphone.isEmpty))
                var answer: (page: WatchPage, mark: String)?
                // The iPhone knows a stretch it has had already.
                do { answer = try await PhoneLink.shared.ask(request) } catch {
                    try Task.checkCancellation()
                    answer = try await PhoneLink.shared.ask(request)
                }
                try Task.checkCancellation()
                guard let answer else { continue }
                if let words = answer.page.heard { heard = words; continue }
                place = answer.page.place
                undone = answer.page.problem
                spoken = undone == nil
                show(answer)
                WKInterfaceDevice.current().play(undone == nil ? .stop : .failure)
                return
            }
        } catch is CancellationError {
        } catch {
            undone = error.localizedDescription
            WKInterfaceDevice.current().play(.failure)
        }
    }

    /// The second tap.
    func doneTalking() { done = true }

    private func show(_ new: (page: WatchPage, mark: String)) {
        let before = page
        (page, mark) = (new.page, new.mark)
        guard place != .home, let before else { return }
        if let ask = new.page.ask, ask.id != before.ask?.id { WKInterfaceDevice.current().play(.notification) }
        if before.working != nil, new.page.working == nil {
            WKInterfaceDevice.current().play(.success)
            defer { spoken = false }
            if spoken || UserDefaults.standard.bool(forKey: "aloud"), let last = new.page.lines.last, last.kind == .answer { Speaker.shared.say(last.text) }
        }
    }
}

/// Reads answers aloud, with the watch's own voices or the speech server's.
@MainActor
final class Speaker: NSObject, ObservableObject, @preconcurrency AVSpeechSynthesizerDelegate {
    static let shared = Speaker()
    @Published private(set) var text: String?
    private let synthesizer = AVSpeechSynthesizer()
    private var reading: Task<Void, Never>?
    private var engine: AVAudioEngine?

    func say(_ text: String) {
        stop()
        self.text = text
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        guard UserDefaults.standard.string(forKey: "voice") == "server" else { return sayHere(text) }
        reading = Task {
            var begun = false
            do { try await stream(text) { begun = true } } catch {
                if Task.isCancelled { return }
                quiet()
                // Better the watch's voice than none, but not the whole of it again.
                if !begun { return sayHere(text) }
            }
            if !Task.isCancelled { finished() }
        }
    }

    func stop() {
        reading?.cancel()
        reading = nil
        text = nil
        synthesizer.stopSpeaking(at: .immediate)
        quiet()
    }

    private func quiet() {
        engine?.stop()
        engine = nil
    }

    private func finished() {
        quiet()
        text = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// The iPhone gets the sound from the speech server, and the watch plays it as it comes.
    private func stream(_ text: String, begun: () -> Void) async throws {
        let id = UUID(), clock = ContinuousClock()
        var from = 0, player: AVAudioPlayerNode?, format: AVAudioFormat?
        /// When what is queued has been played.
        var end = clock.now
        while true {
            let speak = WatchRequest.Speak(id: id, text: from == 0 ? text : "", from: from)
            var sound: WatchSound
            // Asked for twice, it is the same stretch.
            do { sound = try await PhoneLink.shared.sound(speak) } catch {
                try Task.checkCancellation()
                sound = try await PhoneLink.shared.sound(speak)
            }
            try Task.checkCancellation()
            if sound.state == .failed { throw PhoneLink.Failure(String(decoding: sound.body, as: UTF8.self)) }
            if !sound.body.isEmpty {
                if player == nil {
                    let engine = AVAudioEngine(), node = AVAudioPlayerNode()
                    format = AVAudioFormat(standardFormatWithSampleRate: Double(sound.rate), channels: 1)
                    engine.attach(node)
                    engine.connect(node, to: engine.mainMixerNode, format: format)
                    try engine.start()
                    (self.engine, player) = (engine, node)
                    begun()
                }
                guard let player, let format, engine?.isRunning == true,
                      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sound.body.count)),
                      let out = buffer.floatChannelData?[0] else { throw PhoneLink.Failure("The speaker would not start.") }
                buffer.frameLength = buffer.frameCapacity
                MuLaw.decode(sound.body).withUnsafeBytes { raw in
                    for i in 0..<raw.count / 2 { out[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768 }
                }
                player.scheduleBuffer(buffer, completionHandler: nil)
                if !player.isPlaying { player.play() }
                end = max(end, clock.now) + .seconds(Double(sound.body.count) / Double(sound.rate))
                from += sound.body.count
            }
            if sound.state == .done { break }
            // Enough for a while: a stopped answer is then not fetched for nothing.
            while end - clock.now > .seconds(20) { try await Task.sleep(for: .seconds(1)) }
        }
        try await Task.sleep(until: end + .milliseconds(300), clock: clock)
    }

    private func sayHere(_ text: String) {
        synthesizer.delegate = self
        let plain = text.replacingOccurrences(of: "[*_`#|>]", with: "", options: .regularExpression)
        let said = AVSpeechUtterance(string: plain)
        if let language = NLLanguageRecognizer.dominantLanguage(for: plain)?.rawValue {
            // The user's own English, say, before another one.
            let own = AVSpeechSynthesisVoice.currentLanguageCode()
            said.voice = AVSpeechSynthesisVoice(language: own.hasPrefix(language.prefix(2)) ? own : language == "zh-Hant" ? "zh-TW" : language == "zh-Hans" ? "zh-CN" : language)
        }
        synthesizer.speak(said)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish _: AVSpeechUtterance) {
        guard !synthesizer.isSpeaking, engine == nil, text != nil else { return }
        finished()
    }
}
