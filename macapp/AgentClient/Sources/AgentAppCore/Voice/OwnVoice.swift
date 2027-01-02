import Foundation

/// Tells the person's words from the reply's own, heard back through the mic.
public enum OwnVoice {
    /// A word or two is worth stopping for only with one of these in it: a scrap
    /// of echo is short, and misheard as something the reply never said.
    private static let commands = Set([
        "stop", "wait", "no", "hey", "pause", "hold", "停", "等", "不", "别", "喂",
    ].flatMap(tokens))

    /// `said` is what the reply has said lately. Unfinished text has to show more
    /// before it counts, since its last word may still change.
    public static func isPerson(_ text: String, said: String, finished: Bool, trusting: Bool = false) -> Bool {
        let heard = tokens(text)
        guard heard.count >= (trusting ? 1 : 4) || (finished && heard.contains(where: commands.contains)) else { return false }
        if heard.count == 1 {
            // One word so far that the reply also has may be either: wait for more,
            // or for the end of the turn.
            return !trusting || commands.contains(heard[0]) || finished || !tokens(said).contains(heard[0])
        }
        let reply = tokens(said)
        let known = Set(zip(reply, reply.dropFirst()).map { $0 + " " + $1 })
        // Pairs of words, not words: "the" and "的" are in everything.
        let own = zip(heard, heard.dropFirst()).map { known.contains($0 + " " + $1) }
        // The person can start while the echo is being heard, in the same turn.
        var run = 0, longest = 0
        for matched in own {
            run = matched ? 0 : run + 1
            longest = max(longest, run)
        }
        return longest >= 5 || own.filter { $0 }.count * 5 < own.count * 2
    }

    /// What a noise is often heard as, and what people say while they listen.
    private static let hums = Set(["um", "uh", "umm", "uhh", "hm", "hmm", "mm", "mmm", "mhm", "ah", "oh", "ooh", "er", "eh", "huh", "嗯", "啊", "呃", "哦", "噢", "唔", "诶", "哎", "呵"].flatMap(tokens))
    private static let nods = Set(["ok", "okay", "yeah", "yep", "yes", "right", "sure", "thanks", "thank", "you", "bye", "so", "the", "and", "well", "好", "的", "对", "是", "谢", "观", "看", "行"].flatMap(tokens))

    /// Nothing but a hum: not worth sending at any time.
    static func isHum(_ text: String) -> Bool { tokens(text).allSatisfy(hums.contains) }

    /// Enough to break into what the agent does: a command, two words, or three Chinese characters.
    /// Nothing but "stop", however many times.
    static func isStop(_ text: String) -> Bool {
        let bare = text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
        return bare.wholeMatch(of: /((stop|stop it|please stop|halt|cancel|never ?mind)( |$))+|((停(下|下来|止|一下)?|别动|住手|取消|算了|够了)(吧|了)?( |$)*)+/) != nil
    }

    static func isMeant(_ text: String) -> Bool {
        let words = tokens(text).filter { !hums.contains($0) }
        if words.contains(where: commands.contains) { return true }
        guard !words.allSatisfy(nods.contains) else { return false }
        return words.reduce(0) { $0 + ($1.hasPrefix("~") ? 1 : 2) } >= 3
    }

    /// Words, and each Chinese character by its sound without the tone, since echo
    /// is misheard as words that sound alike; no case, no punctuation.
    static func tokens(_ text: String) -> [String] {
        var out: [String] = [], word = ""
        for c in text.lowercased() {
            if c.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) {
                if !word.isEmpty { out.append(word); word = "" }
                out.append(sound(c))
            } else if c.isLetter || c.isNumber {
                word.append(c)
            } else if c != "'", c != "\u{2019}", !word.isEmpty {
                out.append(word)
                word = ""
            }
        }
        if !word.isEmpty { out.append(word) }
        return out
    }

    private static func sound(_ character: Character) -> String {
        let latin = String(character).applyingTransform(.mandarinToLatin, reverse: false)?
            .applyingTransform(.stripCombiningMarks, reverse: false)
        // Marked, so that 不 is not the English "bu".
        return "~" + (latin ?? String(character))
    }
}
