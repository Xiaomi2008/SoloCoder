import SwiftUI
import UIKit

/// The Markdown models write: code blocks, headings, lists, quotes, tables as text.
enum Block: Equatable {
    case text(String), heading(Int, String), item(String, String, Int), quote(String), code(String, String), rule

    static func parse(_ source: String) -> [Block] {
        var out: [Block] = [], paragraph: [String] = [], code: [String]?, language = "", fence = ""
        func flush() {
            if !paragraph.isEmpty { out.append(.text(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }
        for line in source.components(separatedBy: "\n") {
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
