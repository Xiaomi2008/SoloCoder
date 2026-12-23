import Foundation

/// A reply's sentences, grouped into the pieces that go to the speech server.
///
/// The model gives a sentence spoken on its own a tone and pace of its own, so a
/// reply said a sentence at a time sounds uneven. The first sentence still goes
/// alone, for a quick start; the ones written while it plays go together as the
/// next piece (`VoiceMode` decides when). A piece keeps to one language, since
/// the server reads a whole piece in one, and stops at `maxChars`.
public enum SpeechPieces {
    public static let maxChars = 600

    /// The next piece from the front of `sentences`, removing what it took.
    public static func take(_ sentences: inout [String], maxChars: Int = maxChars) -> String? {
        guard let first = sentences.first else { return nil }
        let language = language(of: first)
        var piece = first
        var taken = 1
        while taken < sentences.count {
            let next = sentences[taken]
            guard Self.language(of: next) == language, piece.count + 1 + next.count <= maxChars else { break }
            piece = joined(piece, next)
            taken += 1
        }
        sentences.removeFirst(taken)
        return piece
    }

    /// `zh` when Chinese characters outnumber Latin words, else `en`: the speech
    /// server's own rule, so a Chinese sentence with a file name in it stays Chinese.
    public static func language(of text: String) -> String {
        var cjk = 0
        var words = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            if isCJK(scalar) { cjk += 1 }
            let latin = (scalar >= "A" && scalar <= "Z") || (scalar >= "a" && scalar <= "z")
            if latin, !inWord { words += 1 }
            inWord = latin
        }
        return cjk > 0 && cjk >= words ? "zh" : "en"
    }

    private static func joined(_ a: String, _ b: String) -> String {
        // Chinese runs on without spaces after its own punctuation.
        if let last = a.unicodeScalars.last, isCJK(last) || "。！？；，：".unicodeScalars.contains(last) {
            return a + b
        }
        return a + " " + b
    }

    private static func isCJK(_ s: Unicode.Scalar) -> Bool {
        (0x3400...0x4DBF).contains(s.value) || (0x4E00...0x9FFF).contains(s.value) || (0xF900...0xFAFF).contains(s.value)
    }
}
