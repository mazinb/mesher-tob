import SwiftUI

/// Suggest a rule from a To Review email, refine it by typed text or on-device
/// dictation, then Approve/Reject. Read-only until Approve — nothing touches
/// the person's rules without an explicit press. Voice never leaves the phone:
/// the transcript is typed into the field first and sent as text (input_kind voice).
struct RuleProposalView: View {
    let emailTitle: String
    let messageId: String

    @State private var phase = Phase.suggesting
    @State private var proposal: RuleProposal?
    @State private var error: String?
    @State private var draft = ""
    @State private var dictated = false
    @State private var busy = false
    @State private var note: String?
    @Environment(\.dismiss) private var dismiss

    private enum Phase { case suggesting, ready }

    private var client: ProposalClient { ProposalClient() }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    switch phase {
                    case .suggesting: suggesting
                    case .ready: proposalCard
                    }
                    if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
                }
                .padding(20)
                .frame(maxWidth: Theme.maxContentWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Suggest a rule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Theme.background, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await suggest() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(emailTitle).font(.headline).foregroundStyle(Theme.textPrimary).lineLimit(2)
            Text("Nothing is saved to your rules until you press Approve.")
                .font(.footnote).foregroundStyle(Theme.textSecondary)
        }
    }

    private var suggesting: some View {
        HStack(spacing: 10) {
            ProgressView().tint(Theme.textSecondary)
            Text("Asking the assistant for a rule…").font(.subheadline).foregroundStyle(Theme.textSecondary)
        }
        .padding(.vertical, 30)
    }

    private var proposalCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let p = proposal {
                ruleSummary(p)
                if let q = p.clarifying_question, !q.isEmpty {
                    card(label: "QUESTION") { Text(q).font(.subheadline).foregroundStyle(Theme.textPrimary) }
                }
                dryRun(p)
                diffSection(p)
                refineSection(p)
                decisionSection(p)
                if let note {
                    Text(note).font(.footnote.weight(.semibold)).foregroundStyle(Theme.success)
                }
            }
        }
    }

    private func ruleSummary(_ p: RuleProposal) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Proposed rule").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                Spacer()
                if p.isHeuristic {
                    Text("basic guess").font(.caption2).foregroundStyle(Theme.textSecondary)
                }
                statusChip(p.status)
            }
            Text(p.proposed_rule?.name ?? "(unnamed)").font(.title3.weight(.bold)).foregroundStyle(Theme.textPrimary)
            if let upd = p.updates_existing, !upd.id.isEmpty {
                Text("Updates your existing rule\(upd.name.map { " \($0)" } ?? "") instead of creating a duplicate.")
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
            } else {
                Text("New rule.").font(.footnote).foregroundStyle(Theme.textSecondary)
            }
            card(label: "TRIGGER") {
                Text("email.received").font(.subheadline).foregroundStyle(Theme.textPrimary)
            }
            card(label: "CONDITIONS") {
                let clauses = p.proposed_rule?.match?.clauses ?? []
                if clauses.isEmpty {
                    Text("any email").font(.subheadline).foregroundStyle(Theme.textSecondary)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(clauses, id: \.self) { Text($0).font(.subheadline).foregroundStyle(Theme.textPrimary) }
                    }
                    Text("all must match").font(.caption2).foregroundStyle(Theme.textTertiary)
                }
            }
            card(label: "ACTIONS") {
                let actions = p.proposed_rule?.actions ?? []
                if actions.isEmpty {
                    Text("none yet — pick when you approve on the web").font(.subheadline).foregroundStyle(Theme.textSecondary)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(actions.enumerated()), id: \.offset) { pair in
                            Text(pair.element.summary).font(.subheadline).foregroundStyle(Theme.textPrimary)
                        }
                    }
                }
            }
        }
    }

    private func dryRun(_ p: RuleProposal) -> some View {
        card(label: "DRY RUN (READ-ONLY)") {
            VStack(alignment: .leading, spacing: 4) {
                if let d = p.dry_run {
                    Text("Would match \(d.matched ?? 0) of \(d.checked ?? 0) recent emails").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                    if d.this_email_matches == true {
                        Label("including this email", systemImage: "checkmark.circle").font(.footnote).foregroundStyle(Theme.success)
                    }
                    ForEach((d.results ?? []).prefix(5), id: \.self) { row in
                        Text("• \(row.subject ?? "(no subject)")").font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                } else {
                    Text("not run").font(.footnote).foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    @ViewBuilder
    private func diffSection(_ p: RuleProposal) -> some View {
        let diff = p.diff ?? [:]
        if !diff.isEmpty {
            card(label: "CHANGES VS PREVIOUS DRAFT") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(diff.keys.sorted(), id: \.self) { field in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(field).font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                            Text(p.diffBefore(field)).font(.caption).foregroundStyle(Theme.textSecondary)
                            Text("→ \(p.diffAfter(field))").font(.caption).foregroundStyle(Theme.textPrimary)
                        }
                    }
                }
            }
        }
    }

    private func refineSection(_ p: RuleProposal) -> some View {
        guard p.status == nil || p.status == "pending" else { return AnyView(EmptyView()) }
        return AnyView(
            VStack(alignment: .leading, spacing: 8) {
                Text("REFINE").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                HStack(alignment: .top, spacing: 8) {
                    TextField("Change something…", text: $draft, axis: .vertical)
                        .lineLimit(2...5)
                        .textFieldStyle(.roundedBorder)
                    Button {
                        dictated = true
                        Task {
                            await Voice.shared.startListening(autoStopAfterPause: true, partial: { text in
                                Task { @MainActor in draft = text } }, finished: { _ in })
                        }
                    } label: {
                        Image(systemName: Voice.shared.isListening ? "mic.fill" : "mic")
                            .foregroundStyle(Theme.textPrimary)
                    }
                    .accessibilityLabel("Dictate the change")
                }
                if Voice.shared.isListening {
                    Text("Listening… the transcript lands above — correct it before sending.")
                        .font(.caption2).foregroundStyle(Theme.textTertiary)
                }
                PrimaryActionButton(title: "Suggest changes", icon: "arrow.triangle.2.circlepath", busy: busy) {
                    Task { await revise() }
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        )
    }

    private func decisionSection(_ p: RuleProposal) -> some View {
        let decided = p.status != nil && p.status != "pending"
        return VStack(alignment: .leading, spacing: 10) {
            Text("DECISION").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
            if decided {
                Text(p.status == "approved" ? "Approved – rule saved" : "Rejected – nothing changed")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.success)
            } else {
                HStack(spacing: 12) {
                    PrimaryActionButton(title: "Approve", icon: "checkmark", busy: busy) { Task { await decide(approve: true) } }
                    Button {
                        Task { await decide(approve: false) }
                    } label: {
                        Text("Reject").font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.strokeStrong))
                    }
                    .disabled(busy)
                }
            }
        }
    }

    // MARK: actions

    private func suggest() async {
        do {
            proposal = try await client.suggest(messageId: messageId)
            phase = .ready
        } catch { self.error = error.localizedDescription }
    }

    private func revise() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let kind = dictated ? "voice" : "text"
            let next = try await client.revise(id: proposal?.id ?? "", instruction: text, kind: kind)
            proposal = next
            dictated = false
            draft = ""
            note = nil
        } catch { self.error = error.localizedDescription }
    }

    private func decide(approve: Bool) async {
        busy = true; error = nil
        defer { busy = false }
        do {
            let next = try await client.decide(id: proposal?.id ?? "", approve: approve)
            proposal = next
            note = approve ? "Saved to your rules." : "Rejected — your rules are unchanged."
        } catch { self.error = error.localizedDescription }
    }

    // MARK: small pieces

    private func card(label: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption2.weight(.semibold)).foregroundStyle(Theme.textTertiary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
    }

    private func statusChip(_ status: String?) -> some View {
        let (label, color): (String, Color) = {
            switch status {
            case "approved": return ("approved", Theme.success)
            case "rejected": return ("rejected", Theme.textSecondary)
            case "superseded": return ("superseded", Theme.textSecondary)
            case "stale": return ("stale", Theme.danger)
            default: return ("pending review", Theme.textPrimary)
            }
        }()
        return Text(label).font(.caption2.weight(.semibold)).foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}

extension RuleProposal {
    fileprivate func diffBefore(_ field: String) -> String {
        (diff?[field]?.beforeText) ?? "—"
    }
    fileprivate func diffAfter(_ field: String) -> String {
        (diff?[field]?.afterText) ?? "—"
    }
}
