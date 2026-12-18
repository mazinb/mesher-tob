import SwiftUI
import UIKit

struct MessageRow: View {
    let message: ChatMessage
    let isLast: Bool
    var onRegenerate: () -> Void = {}

    var body: some View {
        switch message.role {
        case .user: UserBubble(message: message)
        case .system: SystemNotice(message: message)
        default: AssistantBlock(message: message, isLast: isLast, onRegenerate: onRegenerate)
        }
    }
}

// MARK: - System notices (compaction, model switches, delegation results)

private struct SystemNotice: View {
    let message: ChatMessage
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 8) {
            Button { if !message.reasoning.isEmpty { withAnimation(.snappy) { expanded.toggle() } } } label: {
                HStack(spacing: 8) {
                    Rectangle().fill(Theme.stroke).frame(height: 1)
                    Text(message.text).font(.caption).foregroundStyle(Theme.textTertiary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if !message.reasoning.isEmpty {
                        Image(systemName: "chevron.down").font(.caption2)
                            .foregroundStyle(Theme.textTertiary).rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                    Rectangle().fill(Theme.stroke).frame(height: 1)
                }
            }
            .buttonStyle(.plain)
            if expanded {
                Text(message.reasoning).font(.footnote).foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }
}

// MARK: - User

private struct UserBubble: View {
    let message: ChatMessage

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !message.attachments.isEmpty {
                HStack(spacing: 6) {
                    ForEach(message.attachments, id: \.self) { name in
                        Label(name, systemImage: "paperclip")
                            .font(.caption)
                            .lineLimit(1)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Theme.surface, in: Capsule())
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            if !message.text.isEmpty {
                Text(message.text)
                    .font(.body)
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(Theme.userBubble,
                                in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .contextMenu {
                        Button { UIPasteboard.general.string = message.text } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                    }
                if message.steered {
                    Label("Steered into the reply", systemImage: "arrow.turn.down.right")
                        .font(.caption2).foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 48)
    }
}

// MARK: - Assistant

private struct AssistantBlock: View {
    let message: ChatMessage
    let isLast: Bool
    let onRegenerate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !message.reasoning.isEmpty {
                ThinkingDisclosure(message: message)
            }
            if !message.tools.isEmpty {
                ToolTimeline(tools: message.tools)
                // Markdown / HTML files the agent wrote: outside the timeline so a collapsed list can't hide them.
                let artifacts = ArtifactLogic.refs(message.tools)
                if !artifacts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(artifacts) { ArtifactCard(ref: $0) }
                    }
                }
            }
            if !message.text.isEmpty {
                // While streaming, paths may be half-typed: files appear once the reply is complete.
                let media = message.isStreaming ? (text: message.text, paths: []) : MediaRefs.extract(message.text)
                if !media.text.isEmpty { MarkdownText(text: media.text) }
                MessageMedia(paths: media.paths)
            } else if message.isStreaming && message.reasoning.isEmpty && message.tools.isEmpty {
                TypingIndicator()
            }
            if let err = message.errorText {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(Theme.danger)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            if !message.isStreaming && !message.text.isEmpty {
                ActionBar(text: message.text, showRegenerate: isLast, onRegenerate: onRegenerate)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ThinkingDisclosure: View {
    let message: ChatMessage
    @State private var expanded = false
    @Environment(\.collapseThinking) private var collapseThinking

    private var label: String {
        if let d = message.thinkingDuration { return "Thought for \(max(1, Int(d.rounded())))s" }
        return message.isStreaming && message.text.isEmpty ? "Thinking" : "Thoughts"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
                Haptics.tap()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkle")
                        .symbolEffect(.pulse, isActive: message.isStreaming && message.thinkingDuration == nil)
                    Text(label)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.textSecondary)
            }
            .buttonStyle(.plain)

            if expanded {
                Text(message.reasoning.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Theme.stroke).frame(width: 2)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        // Typing during a reply: fold the live reasoning away so the keyboard stays responsive.
        .onChange(of: collapseThinking) { _, collapse in if collapse { expanded = false } }
    }
}

private struct CollapseThinkingKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True while the user types during a reply; expanded thinking sections collapse.
    var collapseThinking: Bool {
        get { self[CollapseThinkingKey.self] }
        set { self[CollapseThinkingKey.self] = newValue }
    }
}

private struct ToolTimeline: View {
    let tools: [ToolActivity]
    @State private var expanded = false

    var body: some View {
        let shown = expanded ? tools : Array(tools.suffix(3))
        VStack(alignment: .leading, spacing: 6) {
            if tools.count > 3 {
                Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                    Text(expanded ? "Show less" : "\(tools.count) steps · show all")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textTertiary)
                }
                .buttonStyle(.plain)
            }
            ForEach(shown) { tool in
                ToolRow(tool: tool, icon: icon(for: tool.name))
            }
        }
    }

    private func icon(for name: String) -> String {
        switch name {
        case "terminal", "execute_code", "process": return "terminal"
        case "web_search", "web_extract": return "globe"
        case let n where n.hasPrefix("browser"): return "safari"
        case "read_file", "search_files": return "doc.text.magnifyingglass"
        case "write_file", "patch": return "pencil"
        case "memory": return "brain"
        case "delegate_task": return "person.2"
        case "todo": return "checklist"
        case "vision_analyze": return "eye"
        default: return "wrench.and.screwdriver"
        }
    }
}

private struct ActionBar: View {
    let text: String
    let showRegenerate: Bool
    let onRegenerate: () -> Void
    @State private var copied = false

    var body: some View {
        HStack(spacing: 18) {
            Button {
                UIPasteboard.general.string = text
                Haptics.tap()
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            }
            ShareLink(item: text) { Image(systemName: "square.and.arrow.up") }
            if showRegenerate {
                Button(action: onRegenerate) { Image(systemName: "arrow.clockwise") }
            }
        }
        .font(.subheadline)
        .foregroundStyle(Theme.textTertiary)
        .buttonStyle(.plain)
        .padding(.top, 2)
    }
}

struct TypingIndicator: View {
    var body: some View {
        TimelineView(.animation) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 5) {
                ForEach(0..<3) { i in
                    Circle()
                        .fill(Theme.textSecondary)
                        .frame(width: 7, height: 7)
                        .opacity(0.3 + 0.7 * max(0, sin(t * 5 - Double(i) * 0.7)))
                }
            }
            .padding(.vertical, 6)
        }
        .accessibilityLabel("Hermes is responding")
    }
}

/// One tool step. Tap to see its arguments and result, like the Webapp's trace.
private struct ToolRow: View {
    let tool: ToolActivity
    let icon: String
    @State private var expanded = false

    private var hasDetail: Bool { !tool.args.isEmpty || !tool.result.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { if hasDetail { withAnimation(.snappy) { expanded.toggle() } } } label: {
                HStack(spacing: 10) {
                    Group {
                        if !tool.done {
                            ProgressView().controlSize(.mini).tint(Theme.textSecondary)
                        } else {
                            Image(systemName: tool.isError ? "xmark.circle.fill" : icon)
                                .foregroundStyle(tool.isError ? Theme.danger : Theme.textSecondary)
                        }
                    }
                    .frame(width: 16)
                    Text(BotChat.friendlyToolName(tool.name).capitalized)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    if !tool.preview.isEmpty {
                        Text(tool.preview)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if hasDetail {
                        Image(systemName: "chevron.down").font(.caption2)
                            .foregroundStyle(Theme.textTertiary)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.surface, in: Capsule())
                .overlay(Capsule().stroke(Theme.stroke))
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !tool.args.isEmpty { detail("Input", pretty(tool.args)) }
                    if !tool.result.isEmpty { detail("Result", tool.result) }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.codeBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.stroke))
                .transition(.opacity)
            }
        }
    }

    private func detail(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(Theme.textTertiary)
            Text(text.count > 4000 ? String(text.prefix(4000)) + "\n…" : text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
        }
    }

    private func pretty(_ json: String) -> String {
        guard let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d),
              let p = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .withoutEscapingSlashes]) else {
            return json
        }
        return String(decoding: p, as: UTF8.self)
    }
}

// MARK: - Interactive prompts

struct ApprovalCard: View {
    let approval: PendingApproval
    let onChoice: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Approval needed", systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
            Text(approval.description)
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
            if !approval.command.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(approval.command)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Theme.textPrimary)
                        .padding(10)
                }
                .background(Theme.codeBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            HStack(spacing: 8) {
                if approval.choices.contains("deny") {
                    pill("Deny", style: .secondary) { onChoice("deny") }
                }
                Spacer(minLength: 0)
                let extra = approval.choices.filter { $0 == "session" || $0 == "always" }
                if !extra.isEmpty {
                    Menu {
                        if extra.contains("session") { Button("Allow for this chat") { onChoice("session") } }
                        if extra.contains("always") { Button("Always allow") { onChoice("always") } }
                    } label: {
                        Text("More").font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .background(Theme.surfaceRaised, in: Capsule())
                            .foregroundStyle(Theme.textPrimary)
                    }
                }
                pill("Allow once", style: .primary) { onChoice("once") }
            }
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Theme.strokeStrong))
    }
}

struct ClarifyCard: View {
    let clarify: PendingClarify
    let onAnswer: ([String: String]) -> Void
    @State private var answers: [String: String] = [:]

    private var complete: Bool {
        clarify.questions.allSatisfy { !(answers[$0.qid] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Hermes has a question", systemImage: "questionmark.bubble.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
            ForEach(clarify.questions, id: \.qid) { q in
                VStack(alignment: .leading, spacing: 8) {
                    Text(q.text).font(.subheadline).foregroundStyle(Theme.textSecondary)
                    ForEach(q.choices, id: \.self) { c in
                        Button {
                            answers[q.qid] = c
                            if clarify.questions.count == 1 { onAnswer(answers) }
                        } label: {
                            HStack {
                                Text(c).font(.subheadline)
                                Spacer()
                                if answers[q.qid] == c { Image(systemName: "checkmark") }
                            }
                            .padding(12)
                            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(Theme.textPrimary)
                        }
                        .buttonStyle(.plain)
                    }
                    TextField("Type an answer", text: Binding(get: { answers[q.qid] ?? "" },
                                                             set: { answers[q.qid] = $0 }))
                        .textFieldStyle(.plain)
                        .foregroundStyle(Theme.textPrimary)
                        .padding(10)
                        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            HStack {
                pill("Skip", style: .secondary) { onAnswer([:]) }
                Spacer()
                pill("Send", style: .primary) { if complete { onAnswer(answers) } }
                    .opacity(complete ? 1 : 0.4)
            }
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Theme.strokeStrong))
    }
}

enum PillStyle { case primary, secondary }

@ViewBuilder
func pill(_ title: String, style: PillStyle, action: @escaping () -> Void) -> some View {
    Button(action: { Haptics.tap(); action() }) {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background {
                if style == .primary { Capsule().fill(Theme.textPrimary) }
                else { Color.clear.floatingSurface(Capsule(), raised: false) }
            }
            .foregroundStyle(style == .primary ? Theme.onPrimary : Theme.textPrimary)
    }
    .buttonStyle(.plain)
}
