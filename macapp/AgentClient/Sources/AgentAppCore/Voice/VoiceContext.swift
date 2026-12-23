import Foundation

/// Words the recogniser should expect: what is said to steer a reply, and the
/// names and terms of the conversation.
///
/// A list, not the conversation itself. Given sentences, Qwen3-ASR 0.6B recites
/// them for a word too short to make out ("停止" came back as the opening of the
/// story being told). In a simulated room, over a reply, 60 of 72 phrases came
/// out exactly right with the list and 49 with the conversation.
public enum VoiceContext {
    static let commands = ["停", "停止", "停下来", "等一下", "继续", "换一个", "好的", "stop"]
    private static let most = 40

    public static func text(_ transcript: Transcript) -> String {
        var terms: [String] = []
        for turn in transcript.turns.suffix(4).reversed() {
            for line in ([turn.user].compactMap { $0 } + turn.lines).reversed() {
                switch line.kind {
                case .user(let text), .assistant(let text):
                    for term in Self.terms(in: String(text.suffix(4_000))) where !terms.contains(term) { terms.append(term) }
                default: continue
                }
            }
        }
        return "Vocabulary: " + (commands + terms.prefix(most)).joined(separator: ", ") + "."
    }

    /// File names, identifiers, acronyms; in Chinese text any Latin word, as there
    /// it is a term.
    static func terms(in text: String) -> [String] {
        let chinese = text.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
        let words = text.split { !($0.isASCII && ($0.isLetter || $0.isNumber || "._-+".contains($0))) }
        return words.compactMap { raw in
            let word = raw.trimmingCharacters(in: CharacterSet(charactersIn: "._-+"))
            guard (2...30).contains(word.count), word.contains(where: \.isLetter) else { return nil }
            let special = word.dropFirst().contains { $0.isUppercase || $0.isNumber || "._".contains($0) }
            return chinese || special ? word : nil
        }
    }

    /// The text is a stretch of the list itself: the recogniser made nothing of
    /// the sound. One item or two may well have been said.
    public static func recites(_ text: String, _ context: String) -> Bool {
        let plain = { (s: String) in s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let items = text.split { ",，、。.".contains($0) }.filter { !plain(String($0)).isEmpty }
        return items.count >= 3 && plain(context).contains(plain(text))
    }
}
