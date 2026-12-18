import SwiftUI
import UIKit

/// Lightweight block-level Markdown renderer (no third-party dependencies).
/// Handles headings, paragraphs, bullet / numbered lists, block quotes,
/// horizontal rules, fenced code blocks and pipe tables. Inline styling
/// (bold, italic, `code`, links) uses Foundation's AttributedString parser.
struct MarkdownText: View {
    let text: String
    @State private var rendered: [MDBlock]?
    @State private var lastParse = Date.distantPast

    var body: some View {
        let blocks = rendered ?? MarkdownParser.parse(text)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                BlockView(block: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: text) {
            let remaining = 0.08 - Date().timeIntervalSince(lastParse)
            if remaining > 0 && remaining <= 0.08 {
                try? await Task.sleep(for: .seconds(remaining))
                guard !Task.isCancelled else { return }
            }
            lastParse = Date()
            rendered = MarkdownParser.parse(text)
        }
    }
}

enum MDBlock: Hashable {
    case heading(Int, String)
    case paragraph(String)
    case bullet([String])
    case numbered([String], start: Int)
    case quote(String)
    case code(lang: String, body: String)
    case table([[String]])
    case rule
}

enum MarkdownParser {
    static func parse(_ src: String) -> [MDBlock] {
        var blocks: [MDBlock] = []
        let lines = src.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var i = 0
        var para: [String] = []

        func flushPara() {
            if !para.isEmpty { blocks.append(.paragraph(para.joined(separator: "\n"))); para = [] }
        }

        while i < lines.count {
            let line = lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)

            if t.hasPrefix("```") || t.hasPrefix("~~~") {
                flushPara()
                let fence = String(t.prefix(3))
                let lang = String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    body.append(lines[i]); i += 1
                }
                blocks.append(.code(lang: lang, body: body.joined(separator: "\n")))
                i += 1
                continue
            }
            if t.isEmpty { flushPara(); i += 1; continue }
            if t == "---" || t == "***" || t == "___" { flushPara(); blocks.append(.rule); i += 1; continue }

            if let h = heading(t) { flushPara(); blocks.append(h); i += 1; continue }

            if t.hasPrefix("|"), i + 1 < lines.count,
               lines[i + 1].trimmingCharacters(in: .whitespaces).range(of: #"^\|?\s*:?-+"#, options: .regularExpression) != nil {
                flushPara()
                var rows: [[String]] = [cells(t)]
                i += 2
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    rows.append(cells(lines[i])); i += 1
                }
                blocks.append(.table(rows))
                continue
            }

            if t.hasPrefix(">") {
                flushPara()
                var q: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    q.append(String(lines[i].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                blocks.append(.quote(q.joined(separator: "\n")))
                continue
            }

            if bulletItem(t) != nil {
                flushPara()
                var items: [String] = []
                while i < lines.count {
                    let lt = lines[i].trimmingCharacters(in: .whitespaces)
                    if let item = bulletItem(lt) {
                        let indent = lines[i].prefix { $0 == " " }.count
                        items.append(String(repeating: "    ", count: indent / 2) + item)
                        i += 1
                    } else if !lt.isEmpty, !items.isEmpty, lines[i].hasPrefix("  ") {
                        items[items.count - 1] += " " + lt; i += 1
                    } else { break }
                }
                blocks.append(.bullet(items))
                continue
            }

            if let first = numberedItem(t) {
                flushPara()
                var items: [String] = []
                while i < lines.count, let next = numberedItem(lines[i].trimmingCharacters(in: .whitespaces)) {
                    items.append(next.1); i += 1
                }
                blocks.append(.numbered(items, start: first.0))
                continue
            }

            para.append(t)
            i += 1
        }
        flushPara()
        return blocks
    }

    private static func heading(_ t: String) -> MDBlock? {
        let hashes = t.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), t.dropFirst(hashes).first == " " else { return nil }
        return .heading(hashes, String(t.dropFirst(hashes + 1)))
    }

    private static func bulletItem(_ t: String) -> String? {
        for p in ["- ", "* ", "+ ", "• "] where t.hasPrefix(p) {
            var s = String(t.dropFirst(p.count))
            if s.hasPrefix("[ ] ") { s = "☐ " + s.dropFirst(4) }
            else if s.hasPrefix("[x] ") || s.hasPrefix("[X] ") { s = "☑ " + s.dropFirst(4) }
            return s
        }
        return nil
    }

    private static func numberedItem(_ t: String) -> (Int, String)? {
        guard let r = t.range(of: #"^\d{1,3}[\.\)] "#, options: .regularExpression) else { return nil }
        let n = Int(t[r].dropLast(2)) ?? 1
        return (n, String(t[r.upperBound...]))
    }

    private static func cells(_ row: String) -> [String] {
        var s = row.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

func inlineMarkdown(_ s: String) -> AttributedString {
    let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                       failurePolicy: .returnPartiallyParsedIfPossible)
    var a = (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
    for run in a.runs {
        if let intent = run.inlinePresentationIntent, intent.contains(.code) {
            a[run.range].font = Font.system(.callout, design: .monospaced)
            a[run.range].backgroundColor = Theme.surfaceRaised
        }
        if run.link != nil {
            a[run.range].foregroundColor = Theme.textPrimary
            a[run.range].underlineStyle = Text.LineStyle.single
        }
    }
    return a
}

private struct BlockView: View {
    let block: MDBlock

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Text(inlineMarkdown(text))
                .font(level == 1 ? .title2.weight(.bold) : level == 2 ? .title3.weight(.semibold) : .headline)
                .foregroundStyle(Theme.textPrimary)
                .padding(.top, 4)
        case .paragraph(let text):
            Text(inlineMarkdown(text))
                .font(.body)
                .foregroundStyle(Theme.textPrimary)
                .lineSpacing(4)
                .textSelection(.enabled)
        case .bullet(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    let depth = item.prefix { $0 == " " }.count / 4
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(depth > 0 ? "◦" : "•").foregroundStyle(Theme.textSecondary)
                        Text(inlineMarkdown(item.trimmingCharacters(in: .whitespaces)))
                            .foregroundStyle(Theme.textPrimary)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                    }
                    .padding(.leading, CGFloat(depth) * 18)
                }
            }
        case .numbered(let items, let start):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(start + idx).")
                            .monospacedDigit()
                            .foregroundStyle(Theme.textSecondary)
                        Text(inlineMarkdown(item))
                            .foregroundStyle(Theme.textPrimary)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                    }
                }
            }
        case .quote(let text):
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.strokeStrong).frame(width: 3)
                Text(inlineMarkdown(text)).foregroundStyle(Theme.textSecondary).italic()
            }
        case .code(let lang, let body):
            if lang == BrowserProtocol.fence {
                BrowserActionLog(json: body)
            } else {
                CodeBlock(language: lang, code: body)
            }
        case .table(let rows):
            TableBlock(rows: rows)
        case .rule:
            Rectangle().fill(Theme.stroke).frame(height: 1).padding(.vertical, 4)
        }
    }
}

struct CodeBlock: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    Haptics.tap()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Theme.surface)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .padding(14)
            }
        }
        .background(Theme.codeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.stroke))
    }
}

private struct TableBlock: View {
    let rows: [[String]]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { r, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(inlineMarkdown(cell))
                                .font(r == 0 ? .subheadline.weight(.semibold) : .subheadline)
                                .foregroundStyle(Theme.textPrimary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(minWidth: 80, alignment: .leading)
                        }
                    }
                    .background(r == 0 ? Theme.surfaceRaised : (r.isMultiple(of: 2) ? Theme.surface : Color.clear))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.stroke))
    }
}
