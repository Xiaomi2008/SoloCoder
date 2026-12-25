import SwiftUI
import UIKit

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
}

struct MarkdownText: View {
    let source: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(Block.parse(source).enumerated()), id: \.offset) { _, block in view(block) }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder private func view(_ block: Block) -> some View {
        switch block {
        case .text(let t): Text(inline(t))
        case .heading(let level, let t): Text(inline(t)).font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
        case .item(let mark, let t, let depth):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(mark).foregroundStyle(.secondary).monospacedDigit()
                Text(inline(t))
            }
            .padding(.leading, CGFloat(min(depth, 4)) * 16)
        case .quote(let t):
            Text(inline(t)).foregroundStyle(.secondary).padding(.leading, 12)
                .overlay(alignment: .leading) { Capsule().fill(.tertiary).frame(width: 3) }
        case .code(let language, let code): CodeBlock(language: language, code: code)
        case .rule: Divider()
        case .table(let rows, let sides): TableBlock(rows: rows.map { $0.map(inline) }, sides: sides)
        }
    }

    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

private struct CodeBlock: View {
    let language: String, code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc").font(.caption)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            ScrollView(.horizontal) {
                Text(code).font(.system(.footnote, design: .monospaced)).padding(12)
            }
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// A table. Long cells wrap so that it fits the screen; one with too many columns for that scrolls sideways.
private struct TableBlock: View {
    let rows: [[AttributedString]], sides: [Block.Side]
    @State private var width: CGFloat = 0

    var body: some View {
        ScrollView(.horizontal) {
            TableLayout(columns: sides.count, available: width, sides: sides) {
                ForEach(Array(rows.enumerated()), id: \.offset) { r, row in
                    ForEach(Array(row.enumerated()), id: \.offset) { c, cell in
                        Text(cell).font(r == 0 ? .subheadline.weight(.semibold) : .subheadline)
                            .multilineTextAlignment(sides[c] == .center ? .center : sides[c] == .trailing ? .trailing : .leading)
                            .padding(.horizontal, 10).padding(.vertical, 7)
                    }
                    Rectangle().fill(r == rows.count - 1 ? Color.clear : Color(.separator)).frame(height: r == 0 ? 1 : 0.5)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

/// Rows of `columns` cells, each row with a line after it.
struct TableLayout: Layout {
    let columns: Int, available: CGFloat, sides: [Block.Side]
    /// Narrower than this a column of words is hard to read.
    private static let least: CGFloat = 96, most: CGFloat = 280, scrolled: CGFloat = 180

    /// As wide as the text wants, or the widest columns cut down until all fit.
    static func widths(_ wanted: [CGFloat], available: CGFloat) -> [CGFloat] {
        let wanted = wanted.map { min($0, most) }
        guard available > 0, wanted.reduce(0, +) > available else { return wanted }
        var left = available, cap = available
        for (i, w) in wanted.sorted().enumerated() {
            cap = left / CGFloat(wanted.count - i)
            if w > cap { break }
            left -= w
        }
        return wanted.map { min($0, cap < least ? scrolled : cap) }  // it scrolls anyway: no need to squeeze
    }

    struct Cache { var widths: [CGFloat] = []; var heights: [CGFloat] = [] }

    func makeCache(subviews: Subviews) -> Cache { measure(subviews) }
    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = measure(subviews) }

    private func measure(_ all: Subviews) -> Cache {
        guard columns > 0 else { return Cache() }
        let rows = all.count / (columns + 1)
        let wanted = (0..<columns).map { c in (0..<rows).map { ceil(all[$0 * (columns + 1) + c].sizeThatFits(.unspecified).width) }.max() ?? 0 }
        let widths = Self.widths(wanted, available: available)
        let heights = (0..<rows).map { r in
            (0..<columns).map { ceil(all[r * (columns + 1) + $0].sizeThatFits(ProposedViewSize(width: widths[$0], height: nil)).height) }.max() ?? 0
        }
        return Cache(widths: widths, heights: heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        CGSize(width: cache.widths.reduce(0, +), height: cache.heights.reduce(0) { $0 + $1 + 1 })
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        var y = bounds.minY
        for (r, height) in cache.heights.enumerated() {
            var x = bounds.minX
            for (c, width) in cache.widths.enumerated() {
                let at: (CGFloat, UnitPoint) = switch sides[c] {
                case .leading: (x, .topLeading)
                case .center: (x + width / 2, .top)
                case .trailing: (x + width, .topTrailing)
                }
                subviews[r * (columns + 1) + c].place(at: CGPoint(x: at.0, y: y), anchor: at.1, proposal: ProposedViewSize(width: width, height: height))
                x += width
            }
            y += height
            subviews[r * (columns + 1) + columns].place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: 1))
            y += 1
        }
    }
}
