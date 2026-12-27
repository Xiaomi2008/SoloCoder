import CryptoKit
import Foundation

/// What the watch and the iPhone say to each other. The watch only ever asks; the
/// iPhone has the servers, the keys and the chats, and answers with a page to draw.
struct WatchRequest: Codable, Sendable {
    /// A chat or a job. Without an id it is a new one.
    enum Place: Codable, Hashable, Sendable { case home, chat(UUID?), job(String?) }
    enum Act: Codable, Equatable, Sendable {
        case send(String), stop, answer(id: String, yes: Bool), model(String), folder(String)
    }

    /// The next stretch of something being said.
    struct Sound: Codable, Sendable {
        /// The same for all of what is said at once.
        var id: UUID
        var part: Int
        /// `MuLaw`, 16 kHz.
        var audio: Data
        /// The person tapped that they are done. Without it the speech server finds the end.
        var last = false
    }

    /// Read this aloud with the speech server's voice. Answered with a `WatchSound`, not a page.
    struct Speak: Codable, Sendable {
        var id: UUID
        var text: String
        /// How much of the sound the watch has already.
        var from: Int
    }

    var place: Place
    var act: Act?
    var speak: Speak?
    var sound: Sound?
    /// The place was just opened: the iPhone looks for what is new in it.
    var fresh = false
    /// The mark of the page the watch has. The answer is empty when nothing changed.
    var have: String?
}

/// The next stretch of an answer read aloud: two bytes, then the sound (`MuLaw`), or why there is none.
struct WatchSound: Sendable {
    enum State: UInt8, Sendable { case more, done, failed }
    var state: State
    var rate = 24_000
    var body: Data

    func encoded() -> Data { Data([state.rawValue, UInt8(clamping: rate / 1000)]) + body }
    init(state: State, rate: Int = 24_000, body: Data) { (self.state, self.rate, self.body) = (state, rate, body) }
    init?(_ data: Data) {
        guard data.count >= 2, let state = State(rawValue: data[data.startIndex]) else { return nil }
        self.init(state: state, rate: Int(data[data.startIndex + 1]) * 1000, body: Data(data.dropFirst(2)))
        if rate == 0 { return nil }
    }
}

struct WatchPage: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Identifiable, Sendable {
        var place: WatchRequest.Place, title: String, updated: Date
        var working = false, asking = false
        var id: WatchRequest.Place { place }
    }
    struct Line: Codable, Equatable, Identifiable, Sendable {
        enum Kind: String, Codable, Sendable { case user, answer, step, note, problem }
        var id: String, kind: Kind, text: String
    }
    struct Choice: Codable, Equatable, Identifiable, Sendable { var id: String, name: String }
    struct Ask: Codable, Equatable, Identifiable, Sendable {
        struct Part: Codable, Equatable, Sendable { var label: String, text: String }
        var id: String, title: String, parts: [Part]
        /// A yes needs the watch to be on its owner's wrist, unlocked.
        var locked = false
        /// It cannot be shown whole, so it cannot be approved here.
        var tooLong = false
    }

    var place = WatchRequest.Place.home
    var title = ""
    var chats: [Item] = [], jobs: [Item] = []
    /// Why there are no jobs to see or start, when there are none.
    var macNote: String?
    var lines: [Line] = []
    /// What it is doing. Nil when it is done.
    var working: String?
    var ask: Ask?
    /// The words so far of what is being said. Nil once it is over: the page is then a whole one.
    var heard: String?
    /// What just went wrong.
    var problem: String?
    var models: [Choice] = [], model = ""
    var folders: [Choice] = [], folder = ""

    /// One message between the two takes 64 KB.
    static let room = 60_000

    func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(self)) ?? Data()
    }
    static func mark(_ data: Data) -> String { Data(SHA256.hash(data: data)).base64EncodedString() }

    /// The latest lines that fit, long ones cut.
    static func fit(_ lines: [Line], each: Int = 3_000, bytes: Int = 20_000) -> [Line] {
        var out: [Line] = [], left = bytes
        for var line in lines.reversed() {
            if line.text.count > each { line.text = line.text.prefix(each) + "…\n\nThe rest is on your iPhone." }
            left -= line.text.utf8.count
            if left < 0, !out.isEmpty { break }
            out.append(line)
        }
        return out.reversed()
    }
}
