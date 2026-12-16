import SwiftUI
import UIKit

struct MessageRow: View {
    let message: ChatMessage
    let isLast: Bool
    var clarify = ClarifyContext()
    var onRegenerate: () -> Void = {}

    var body: some View {
        switch message.role {
        case .user: UserBubble(message: message)
        case .system: SystemNotice(message: message)
        default: AssistantBlock(message: message, isLast: isLast, onRegenerate: onRegenerate, clarify: clarify)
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
    let clarify: ClarifyContext

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !message.reasoning.isEmpty {
                ThinkingDisclosure(message: message)
            }
            if !message.tools.isEmpty {
                ToolTimeline(tools: message.tools, clarify: clarify)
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
    let clarify: ClarifyContext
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
                if tool.name == "clarify", let form = ClarifyForm.parse(args: tool.args, result: tool.result) {
                    ClarifyToolRow(tool: tool, form: form, icon: icon(for: tool.name), context: clarify)
                } else {
                    ToolRow(tool: tool, icon: icon(for: tool.name))
                }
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
    @State private var chosen: [String: String] = [:]       // single-choice pick, by qid
    @State private var picks: [String: [String]] = [:]      // multi-select picks, by qid
    @State private var typed: [String: String] = [:]        // custom answer, by qid
    @State private var submitted = false

    /// The answer for one question as the gateway wants it, or nil while it's unanswered.
    private func value(_ q: PendingClarify.Question) -> String? {
        let t = (typed[q.qid] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if q.multi {
            var list = picks[q.qid] ?? []
            if !t.isEmpty { list.append(t) }
            return list.isEmpty ? clarify.locked[q.qid] : ClarifyForm.encodeList(list)
        }
        if let c = chosen[q.qid] { return c }
        return t.isEmpty ? clarify.locked[q.qid] : t
    }

    private var complete: Bool { clarify.questions.allSatisfy { value($0) != nil } }

    private func submit() {
        guard !submitted, complete else { return }
        var out: [String: String] = [:]
        for q in clarify.questions { if let v = value(q) { out[q.qid] = v } }
        submitted = true
        onAnswer(out)
    }

    private func tap(_ q: PendingClarify.Question, _ c: String) {
        guard !submitted else { return }
        Haptics.tap()
        if q.multi {
            var list = picks[q.qid] ?? []
            if let i = list.firstIndex(of: c) { list.remove(at: i) } else { list.append(c) }
            picks[q.qid] = list
        } else {
            chosen[q.qid] = c
            typed[q.qid] = ""
            // One single-choice question: the tap is the answer.
            if clarify.questions.count == 1 { submit() }
        }
    }

    private func isOn(_ q: PendingClarify.Question, _ c: String) -> Bool {
        q.multi ? (picks[q.qid] ?? []).contains(c) : chosen[q.qid] == c
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Hermes has a question", systemImage: "questionmark.bubble.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
            // Long forms scroll instead of pushing the composer off screen.
            ViewThatFits(in: .vertical) {
                questions
                ScrollView { questions }
            }
            .frame(maxHeight: 420)
            HStack {
                pill("Skip", style: .secondary) { guard !submitted else { return }; submitted = true; onAnswer([:]) }
                Spacer()
                pill("Send", style: .primary) { submit() }
                    .opacity(complete && !submitted ? 1 : 0.4)
            }
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Theme.strokeStrong))
        .disabled(submitted)
        .opacity(submitted ? 0.6 : 1)
    }

    private var questions: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(clarify.questions, id: \.qid) { q in
                VStack(alignment: .leading, spacing: 8) {
                    Text(q.text)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    if q.multi {
                        Text("Select all that apply").font(.caption).foregroundStyle(Theme.textTertiary)
                    }
                    ForEach(q.choices, id: \.self) { c in
                        let on = isOn(q, c)
                        Button { tap(q, c) } label: {
                            HStack(alignment: .top, spacing: 10) {
                                if q.multi {
                                    Image(systemName: on ? "checkmark.square.fill" : "square")
                                        .foregroundStyle(on ? Theme.textPrimary : Theme.textTertiary)
                                }
                                Text(c)
                                    .font(.subheadline)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 8)
                                if on && !q.multi { Image(systemName: "checkmark") }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(on ? Theme.strokeStrong : Color.clear))
                            .foregroundStyle(Theme.textPrimary)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    TextField(q.choices.isEmpty ? "Type an answer" : "Or type your own answer",
                              text: Binding(get: { typed[q.qid] ?? "" },
                                            set: { typed[q.qid] = $0; if !$0.isEmpty, !q.multi { chosen[q.qid] = nil } }),
                              axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.plain)
                        .foregroundStyle(Theme.textPrimary)
                        .submitLabel(.send)
                        .onSubmit { if clarify.questions.count == 1 { submit() } }
                        .padding(10)
                        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }
}

/// What the user just answered, kept on screen until the agent's turn moves on.
struct ClarifyReceiptCard: View {
    let receipt: ClarifyReceipt

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("You answered", systemImage: "checkmark.circle.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)
            ForEach(receipt.questions, id: \.qid) { q in
                VStack(alignment: .leading, spacing: 2) {
                    Text(q.text).font(.caption).foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(ClarifyForm.answerList(receipt.answers[q.qid] ?? "").joined(separator: ", "))
                        .font(.subheadline).foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.stroke))
    }
}

/// A clarify tool call in the transcript: the question and its options in place of the raw JSON
/// (which stays one tap away in the usual tool row underneath). While the question is still open
/// the live card above the composer is where it's answered; if nothing is waiting for an answer
/// any more (e.g. the gateway restarted), a single question's options become reply buttons.
private struct ClarifyToolRow: View {
    let tool: ToolActivity
    let form: ClarifyForm
    let icon: String
    let context: ClarifyContext

    private var canReply: Bool {
        !form.settled && !context.pending && form.items.count == 1 && !form.items[0].multi && !form.items[0].choices.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(header, systemImage: form.settled ? "checkmark.bubble" : "questionmark.bubble")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)
            ForEach(Array(form.items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.text)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(item.choices, id: \.self) { c in
                        let picked = item.answers.contains(c)
                        if canReply {
                            Button { Haptics.tap(); context.reply(c) } label: { choice(c, picked: false) }
                                .buttonStyle(.plain)
                        } else {
                            choice(c, picked: picked)
                        }
                    }
                    let typedAnswers = item.answers.filter { !item.choices.contains($0) }
                    if form.settled, !typedAnswers.isEmpty {
                        Text("You: " + typedAnswers.joined(separator: ", "))
                            .font(.footnote).foregroundStyle(Theme.textSecondary)
                    } else if form.settled, item.status == "skipped" || item.status == "unanswered" {
                        Text(item.status == "skipped" ? "Skipped" : "No answer")
                            .font(.footnote).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            ToolRow(tool: quietTool, icon: icon)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.stroke))
    }

    private var header: String {
        if form.settled { return "Question" }
        return context.pending ? "Hermes is asking · answer below" : (canReply ? "Hermes asked · tap to reply" : "Hermes asked")
    }

    /// The raw-JSON chip, without the preview that just repeats the question.
    private var quietTool: ToolActivity { var t = tool; t.preview = ""; return t }

    private func choice(_ c: String, picked: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(c).font(.subheadline).multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if picked { Image(systemName: "checkmark") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(picked ? Theme.strokeStrong : Color.clear))
        .foregroundStyle(picked || !form.settled ? Theme.textPrimary : Theme.textSecondary)
        .contentShape(Rectangle())
    }
}

/// What the transcript needs to know about the open clarify card, and how to reply without one.
struct ClarifyContext {
    var pending = false
    var reply: (String) -> Void = { _ in }
}

enum PillStyle { case primary, secondary }

@ViewBuilder
func pill(_ title: String, style: PillStyle, action: @escaping () -> Void) -> some View {
    Button(action: { Haptics.tap(); action() }) {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(style == .primary ? Theme.textPrimary : Theme.surfaceRaised, in: Capsule())
            .foregroundStyle(style == .primary ? Theme.onPrimary : Theme.textPrimary)
    }
    .buttonStyle(.plain)
}
