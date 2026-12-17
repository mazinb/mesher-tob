import SwiftUI

// MARK: - Plan checklist (a pinned hermes-plan v1 file, rendered as live progress)

extension PlanStepStatus {
    var tint: Color {
        switch self {
        case .done: return Theme.success
        case .running: return Theme.textPrimary
        case .needsApproval: return Theme.warning
        case .blocked: return Theme.danger
        case .todo, .skipped: return Theme.textTertiary
        }
    }
}

/// The status glyph: a status dot (tap to read it); a spinner while an agent or subagent is on the step.
struct PlanStatusIcon: View {
    let status: PlanStepStatus
    var size: CGFloat = 20
    var dot = false

    var body: some View {
        if dot {
            StatusDot(label: status.label, color: dotColor, size: 10, inline: true)
        } else {
            glyph
        }
    }

    private var dotColor: Color {
        switch status {
        case .done: return Theme.success
        case .running: return Theme.success
        case .needsApproval: return Theme.warning
        case .blocked: return Theme.danger
        case .todo, .skipped: return Theme.textTertiary
        }
    }

    private var glyph: some View {
        Group {
            switch status {
            case .running:
                ProgressView().controlSize(.small).tint(Theme.textPrimary)
                    .accessibilityLabel("Working")
            case .done:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
            case .needsApproval:
                Image(systemName: "hand.raised.circle.fill").foregroundStyle(Theme.warning)
            case .blocked:
                Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(Theme.danger)
            case .skipped:
                Image(systemName: "arrow.uturn.forward.circle").foregroundStyle(Theme.textTertiary)
            case .todo:
                Image(systemName: "circle").foregroundStyle(Theme.textTertiary)
            }
        }
        .font(.system(size: size))
        .frame(width: size + 4, height: size + 4)
    }
}

/// One-line summary for the collapsed panel bar: "Working · 2/5" with a spinner when something runs.
struct PlanBarSummary: View {
    let plan: PlanDoc

    var body: some View {
        HStack(spacing: 6) {
            if plan.runningCount > 0 && plan.state == .active {
                ProgressView().controlSize(.mini).tint(Theme.textSecondary)
            } else if plan.waitingOnYou > 0 {
                Image(systemName: "hand.raised.fill").font(.caption2).foregroundStyle(Theme.warning)
            } else if plan.state == .done {
                Image(systemName: "checkmark.circle.fill").font(.caption2).foregroundStyle(Theme.success)
            }
            Text(summaryText).font(.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary).lineLimit(1)
        }
    }

    private var summaryText: String {
        let n = "\(plan.doneCount)/\(plan.steps.count)"
        switch plan.state {
        case .paused: return "Paused · " + n
        case .stopped: return "Stopped · " + n
        case .done: return "Done · " + n
        case .active:
            if plan.waitingOnYou > 0 { return "Needs you · " + n }
            return (plan.runningCount > 0 ? "Working · " : "") + n
        }
    }
}

struct PlanChecklistView: View {
    let plan: PlanDoc
    /// nil = read-only (an older version, or no machine).
    var onSetState: ((PlanState) -> Void)? = nil
    var onApprove: ((PlanStep) -> Void)? = nil
    var busy = false
    /// The step a tapped push points at: opened and tinted.
    var highlight: String? = nil

    @State private var expanded: Set<String> = []
    @State private var confirmStop = false
    @State private var showLog = false
    @State private var goalOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if onSetState != nil { controls }
            VStack(spacing: 0) {
                ForEach(Array(plan.steps.enumerated()), id: \.element.id) { i, step in
                    row(step)
                        .padding(.horizontal, step.id == highlight ? 8 : 0)
                        .background(step.id == highlight ? step.status.tint.opacity(0.12) : .clear,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .id(step.id)
                    if i < plan.steps.count - 1 {
                        Rectangle().fill(Theme.stroke).frame(height: 1).padding(.leading, 44)
                    }
                }
            }
            .background(Theme.background.opacity(0.0001))
            if !plan.log.isEmpty { activity }
        }
        .padding(16)
        .frame(maxWidth: Theme.maxContentWidth, alignment: .leading)
        .frame(maxWidth: .infinity)
        .onChange(of: highlight, initial: true) { _, h in if let h { expanded.insert(h) } }
        .confirmationDialog("Stop this plan?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop plan", role: .destructive) { onSetState?(.stopped) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hermes stops picking up steps. A step that's running finishes its current action, then halts.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(plan.title).font(.headline).foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 8)
                statePill
            }
            if let goal = plan.goal {
                // One line; tap to read the whole goal.
                Text(goal).font(.subheadline).foregroundStyle(Theme.textSecondary)
                    .lineLimit(goalOpen ? nil : 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.snappy) { goalOpen.toggle() } }
            }
            HStack(spacing: 10) {
                ProgressView(value: plan.progress)
                    .tint(plan.state == .done ? Theme.success : Theme.textPrimary)
                Text("\(plan.doneCount)/\(plan.steps.count)")
                    .font(.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private var statePill: some View {
        let (text, color): (String, Color) = {
            switch plan.state {
            case .active: return plan.waitingOnYou > 0 ? ("Needs you", Theme.warning) : (plan.runningCount > 0 ? "Running" : "Active", Theme.success)
            case .paused: return ("Paused", Theme.textTertiary)
            case .stopped: return ("Stopped", Theme.danger)
            case .done: return ("Done", Theme.success)
            }
        }()
        return StatusDot(label: text, color: color)
    }

    private var controls: some View {
        HStack(spacing: 8) {
            switch plan.state {
            case .active:
                control("Pause", "pause.fill") { onSetState?(.paused) }
                control("Stop", "stop.fill", destructive: true) { confirmStop = true }
            case .paused, .stopped:
                control("Resume", "play.fill") { onSetState?(.active) }
                if plan.state == .paused { control("Stop", "stop.fill", destructive: true) { confirmStop = true } }
            case .done:
                EmptyView()
            }
            if busy { ProgressView().controlSize(.small).padding(.leading, 4) }
            Spacer(minLength: 0)
        }
        .disabled(busy)
    }

    private func control(_ title: String, _ icon: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button { Haptics.tap(); action() } label: {
            Label(title, systemImage: icon)
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Theme.surfaceRaised, in: Capsule())
                .foregroundStyle(destructive ? Theme.danger : Theme.textPrimary)
        }
        .buttonStyle(.plain)
    }

    private func row(_ s: PlanStep) -> some View {
        let open = expanded.contains(s.id)
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy) { if open { expanded.remove(s.id) } else { expanded.insert(s.id) } }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    PlanStatusIcon(status: s.status, dot: true).padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(s.id) · \(s.title)")
                            .font(.subheadline.weight(s.status == .running ? .semibold : .regular))
                            .foregroundStyle(s.status == .todo || s.status == .skipped ? Theme.textSecondary : Theme.textPrimary)
                            .strikethrough(s.status == .skipped)
                            .multilineTextAlignment(.leading)
                        meta(s)
                        if let note = s.note, s.status == .running || s.status == .needsApproval || s.status == .blocked {
                            Text(note).font(.caption).foregroundStyle(s.status == .running ? Theme.textSecondary : s.status.tint)
                                .lineLimit(open ? nil : 2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    Spacer(minLength: 4)
                    Image(systemName: open ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold)).foregroundStyle(Theme.textTertiary).padding(.top, 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if s.status == .needsApproval, let onApprove {
                Button { Haptics.tap(); onApprove(s) } label: {
                    Label("Approve", systemImage: "checkmark")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(Theme.textPrimary, in: Capsule())
                        .foregroundStyle(Theme.onPrimary)
                }
                .buttonStyle(.plain)
                .padding(.leading, 36)
                .disabled(busy)
            }
            if open { details(s).padding(.leading, 36) }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(s.id) \(s.title), \(s.status.label)")
    }

    @ViewBuilder
    private func meta(_ s: PlanStep) -> some View {
        let time: String? = {
            if let f = s.finished, s.status == .done { return "done " + f.formatted(date: .omitted, time: .shortened) }
            if let st = s.started, s.status == .running { return "since " + st.formatted(date: .omitted, time: .shortened) }
            return nil
        }()
        let owner = s.status == .running ? s.ownerLabel : nil
        if owner != nil || time != nil || s.status == .needsApproval || s.status == .blocked {
            HStack(spacing: 6) {
                if let owner {
                    HStack(spacing: 3) {
                        Image(systemName: s.isSubagent ? "person.2.fill" : "sparkle").font(.caption2)
                        Text(owner).font(.caption.weight(.medium)).lineLimit(1)
                    }
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Theme.surfaceRaised, in: Capsule())
                    .foregroundStyle(Theme.textPrimary)
                }
                if let time { Text(time).font(.caption).foregroundStyle(Theme.textTertiary) }
            }
        }
    }

    private func details(_ s: PlanStep) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let a = s.accept { labeled("Done when", a) }
            if let v = s.verify { labeled("Verified", v) }
            if let g = s.gate { labeled("Gate", g) }
            if !s.brief.isEmpty {
                MarkdownText(text: s.brief)
                    .font(.caption)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.codeBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func labeled(_ k: String, _ v: String) -> some View {
        (Text(k + ": ").font(.caption.weight(.semibold)).foregroundColor(Theme.textSecondary)
         + Text(v).font(.caption).foregroundColor(Theme.textPrimary))
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.snappy) { showLog.toggle() } } label: {
                HStack {
                    Text("Activity").font(.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Image(systemName: showLog ? "chevron.up" : "chevron.down").font(.caption2).foregroundStyle(Theme.textTertiary)
                }
            }
            .buttonStyle(.plain)
            if showLog {
                ForEach(Array(plan.log.suffix(8).reversed().enumerated()), id: \.offset) { _, line in
                    Text(Self.prettyLog(line)).font(.caption2.monospaced()).foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// "2026-12-17T16:05+07:00 · S2 · done: ..." -> "16:05 · S2 · done: ..."
    static func prettyLog(_ line: String) -> String {
        guard let sep = line.range(of: " · ") else { return line }
        let ts = String(line[..<sep.lowerBound])
        guard let d = PlanParser.date(ts) else { return line }
        return d.formatted(date: .omitted, time: .shortened) + line[sep.lowerBound...]
    }
}

#if DEBUG
/// Screenshot harness: -PlanShot <path to a plan .md> shows the pinned plan panel over an empty chat,
/// rendered by the real checklist view (no machine needed).
struct PlanShotHarness: View {
    let path: String
    @State private var text: String = ""
    @State private var push = PushService.shared
    @State private var focus: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let plan = PlanParser.parse(text) {
                    HStack(spacing: 10) {
                        Image(systemName: "checklist").font(.subheadline).foregroundStyle(Theme.textSecondary)
                        Text((path as NSString).lastPathComponent).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        PlanBarSummary(plan: plan)
                        Spacer()
                        Image(systemName: "chevron.up").font(.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.horizontal, 16).frame(height: 44)
                    Rectangle().fill(Theme.stroke).frame(height: 1)
                    ScrollView {
                        PlanChecklistView(plan: plan, onSetState: { _ in }, onApprove: { _ in }, highlight: focus)
                    }
                    .onChange(of: push.pendingFocus?.id, initial: true) { _, _ in
                        // A tapped push lands here too (no machine in the harness): highlight its step.
                        if let f = push.pendingFocus { focus = f.step.isEmpty ? nil : f.step; push.pendingFocus = nil }
                    }
                    .frame(maxHeight: .infinity)
                    .background(Theme.surface)
                    Rectangle().fill(Theme.stroke).frame(height: 1)
                    HStack {
                        Text("Message Hermes").font(.body).foregroundStyle(Theme.textTertiary)
                        Spacer()
                        Image(systemName: "mic.fill").foregroundStyle(Theme.textSecondary)
                    }
                    .padding(14)
                    .background(Theme.surface, in: Capsule())
                    .padding(12)
                } else {
                    Text("No plan at \(path)").foregroundStyle(Theme.textSecondary).padding()
                    Spacer()
                }
            }
            .background(Theme.background)
            .navigationTitle("Hermes")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task { text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
    }
}
#endif
