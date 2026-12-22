import Foundation

/// An answer streaming in as markdown, cut into the sentences worth saying aloud.
///
/// Voice mode speaks a reply sentence by sentence as it arrives, so the first
/// sentence goes to the speech server the moment it ends, not when the line or
/// the message does. What a listener cannot use is dropped: code blocks and
/// tables are skipped, markup (`**`, `#`, list bullets, backticks) is removed, a
/// link keeps its words and loses its address. The voice prompt asks the model
/// for plain speech; this is what makes a model that ignores it still bearable.
public struct SpokenSentences: Sendable {
    /// The current line, from where the last emitted sentence ended.
    private var line = ""
    /// Whether `line` starts at the beginning of a line (its markers not yet stripped).
    private var atLineStart = true
    private var inFence = false
    /// A sentence over this many characters is cut at a comma, so speech can
    /// start before a run-on sentence ends.
    public var longSentence = 220

    public init() {}

    /// Add a delta; the sentences it completed.
    public mutating func feed(_ delta: String) -> [String] {
        var out: [String] = []
        line += delta
        while let newline = line.firstIndex(of: "\n") {
            let whole = String(line[..<newline])
            line = String(line[line.index(after: newline)...])
            out += completeLine(whole)
            atLineStart = true
        }
        out += partialLine()
        return out
    }

    /// The message ended: whatever is left.
    public mutating func finish() -> [String] {
        let rest = line
        line = ""
        let out = completeLine(rest)
        atLineStart = true
        inFence = false
        return out
    }

    // MARK: lines

    private mutating func completeLine(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if atLineStart, trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            inFence.toggle()
            return []
        }
        if inFence { return [] }
        if atLineStart, Self.isSkippedLine(trimmed) { return [] }
        var text = atLineStart ? Self.stripLineMarkers(trimmed) : raw
        var out: [String] = []
        while let cut = Self.sentenceEnd(in: text) {
            out += Self.speakable(String(text[..<cut]))
            text = String(text[cut...])
        }
        // A line end ends a sentence: a heading, a list item, a paragraph.
        out += Self.speakable(text)
        return out
    }

    /// Sentences finished inside the line still being written.
    private mutating func partialLine() -> [String] {
        if inFence { return [] }
        if atLineStart {
            let head = line.trimmingCharacters(in: .whitespaces)
            // Not yet known to be prose: it could still become a fence or a table row.
            if head.count < 4 || head.hasPrefix("`") || head.hasPrefix("~") || head.hasPrefix("|") { return [] }
            if Self.isSkippedLine(head) { return [] }
            // Only the leading space goes: a trailing one is what ends a sentence.
            line = Self.stripLineMarkers(String(line.drop(while: { $0 == " " || $0 == "\t" })))
            atLineStart = false
        }
        var out: [String] = []
        while let cut = Self.sentenceEnd(in: line) {
            out += Self.speakable(String(line[..<cut]))
            line = String(line[cut...])
        }
        if line.count > longSentence, let comma = Self.lastBreak(in: line) {
            out += Self.speakable(String(line[..<comma]))
            line = String(line[comma...])
        }
        return out
    }

    private static func isSkippedLine(_ line: String) -> Bool {
        if line.hasPrefix("|") { return true }  // a table row
        // A rule (---, ***) or a line of nothing but punctuation.
        return !line.isEmpty && line.allSatisfy { "-*_=#|:> ".contains($0) }
    }

    private static let markers = try! NSRegularExpression(
        pattern: #"^(#{1,6}\s+|>\s*|[-*+]\s+(\[[ xX]\]\s+)?|\d{1,3}[.)]\s+)"#
    )

    private static func stripLineMarkers(_ line: String) -> String {
        let range = NSRange(line.startIndex..., in: line)
        return markers.stringByReplacingMatches(in: line, range: range, withTemplate: "")
    }

    // MARK: sentences

    private static let abbreviations: Set<String> = ["e.g", "i.e", "etc", "vs", "mr", "mrs", "ms", "dr", "st", "approx", "no"]

    /// Where the first complete sentence in `text` ends, after its punctuation.
    ///
    /// `.`, `!`, `?` end a sentence only when whitespace follows, which is what
    /// tells "3.5", "file.py" and "e.g." apart from an ending; the delta that
    /// brings the space is the one that releases the sentence. Chinese
    /// punctuation needs no space.
    static func sentenceEnd(in text: String) -> String.Index? {
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            let next = text.index(after: index)
            if "。！？；".contains(ch) {
                var end = next
                while end < text.endIndex, "」』”）)".contains(text[end]) { end = text.index(after: end) }
                return end
            }
            if ".!?".contains(ch) {
                var end = next
                while end < text.endIndex, "\"'”’)".contains(text[end]) { end = text.index(after: end) }
                if end < text.endIndex, text[end].isWhitespace, !(ch == "." && endsInAbbreviation(text[..<index])) {
                    return end
                }
            }
            index = next
        }
        return nil
    }

    private static func endsInAbbreviation(_ head: Substring) -> Bool {
        let word = head.split(whereSeparator: { $0.isWhitespace || $0 == "(" }).last.map(String.init) ?? ""
        return abbreviations.contains(word.lowercased())
    }

    private static func lastBreak(in text: String) -> String.Index? {
        guard let comma = text.lastIndex(where: { ",;，、".contains($0) }) else { return nil }
        return text.index(after: comma)
    }

    // MARK: inline markup

    private static let inline: [(NSRegularExpression, String)] = [
        (#"!\[[^\]]*\]\([^)]*\)"#, ""),          // an image
        (#"\[([^\]]+)\]\([^)]*\)"#, "$1"),       // a link keeps its words
        (#"https?://\S+"#, "a link"),           // a bare address is not read out
        (#"<[^>\s]+>"#, ""),                     // html tags
        (#"(\*\*|__|~~)"#, ""),                  // bold, strike
        (#"(?<![\w*])\*(?!\s)([^*\n]+?)(?<!\s)\*(?![\w*])"#, "$1"),  // *italic*
        (#"(?<!\w)_(?!\s)([^_\n]+?)(?<!\s)_(?!\w)"#, "$1"),           // _italic_
        (#"`+"#, ""),                            // code spans keep their words
        (#"\s+"#, " "),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// The words of one sentence, or nothing when it has none worth saying.
    static func speakable(_ raw: String) -> [String] {
        var text = raw
        for (pattern, template) in inline {
            text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return [] }
        return [text]
    }
}
