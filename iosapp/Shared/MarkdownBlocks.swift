import Foundation

/// The Markdown models write: code blocks, headings, lists, quotes, tables.
enum Block: Equatable {
    case text(String), heading(Int, String), item(String, String, Int), quote(String), code(String, String), rule
    /// The first row is the header; every row has as many cells as it.
    case table([[String]], [Side])

    enum Side { case leading, center, trailing }

    static func parse(_ source: String) -> [Block] {
        var out: [Block] = [], paragraph: [String] = [], code: [String]?, language = "", fence = ""
        func flush() {
            if !paragraph.isEmpty { out.append(.text(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }
        let lines = source.components(separatedBy: "\n")
        var next = 0
        while next < lines.count {
            let line = lines[next]
            next += 1
            let bare = line.trimmingCharacters(in: .whitespaces)
            if code != nil {
                if bare.hasPrefix(fence), bare.allSatisfy({ $0 == "`" || $0 == "~" }) {
                    out.append(.code(language, code!.joined(separator: "\n")))
                    code = nil
                } else { code!.append(line) }
                continue
            }
            if bare.hasPrefix("```") || bare.hasPrefix("~~~") {
                flush()
                fence = String(bare.prefix { $0 == bare.first })
                language = bare.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                code = []
                continue
            }
            if bare.isEmpty { flush(); continue }
            if bare.contains("|"), next < lines.count, let sides = sides(lines[next]), case let header = cells(bare), header.count == sides.count {
                flush()
                next += 1
                var rows = [header]
                while next < lines.count, lines[next].contains("|") {
                    let row = cells(lines[next])
                    rows.append((0..<header.count).map { $0 < row.count ? row[$0] : "" })
                    next += 1
                }
                out.append(.table(rows, sides))
                continue
            }
            if ["---", "***", "___"].contains(bare) { flush(); out.append(.rule); continue }
            let hashes = bare.prefix { $0 == "#" }.count
            if (1...6).contains(hashes), bare.dropFirst(hashes).first == " " {
                flush()
                out.append(.heading(hashes, bare.dropFirst(hashes).trimmingCharacters(in: .whitespaces)))
                continue
            }
            if bare.hasPrefix(">") { flush(); out.append(.quote(bare.dropFirst().trimmingCharacters(in: .whitespaces))); continue }
            let depth = line.prefix { $0 == " " || $0 == "\t" }.count / 2
            if let mark = bare.first, "-*+".contains(mark), bare.dropFirst().first == " " {
                flush()
                out.append(.item("•", String(bare.dropFirst(2)), depth))
                continue
            }
            let digits = bare.prefix { $0.isASCII && $0.isNumber }
            if (1...3).contains(digits.count), [".", ")"].contains(bare.dropFirst(digits.count).prefix(1)),
               bare.dropFirst(digits.count + 1).first == " " {
                flush()
                out.append(.item(digits + ".", String(bare.dropFirst(digits.count + 2)), depth))
                continue
            }
            paragraph.append(line)
        }
        flush()
        if let code { out.append(.code(language, code.joined(separator: "\n"))) }  // still being written
        return out
    }

    /// The cells of a table's line. `\\|` is a bar in the text.
    private static func cells(_ line: String) -> [String] {
        var line = line.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\|", with: "\u{0}")
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|") { line.removeLast() }
        return line.components(separatedBy: "|").map {
            $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\u{0}", with: "|")
                .replacingOccurrences(of: "<br ?/?>", with: "\n", options: .regularExpression)
        }
    }

    /// The line under a header, such as `|:---|---:|`, or nil when it is not one.
    private static func sides(_ line: String) -> [Side]? {
        guard line.contains("|"), line.contains("-") else { return nil }
        var out: [Side] = []
        for cell in cells(line) {
            guard cell.range(of: "^:?-+:?$", options: .regularExpression) != nil else { return nil }
            out.append(cell.hasSuffix(":") ? (cell.hasPrefix(":") ? .center : .trailing) : .leading)
        }
        return out
    }

    /// Bold, italics, code and links in a line.
    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}
