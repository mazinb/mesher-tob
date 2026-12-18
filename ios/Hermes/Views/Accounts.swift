import SwiftUI
import UIKit

// MARK: - Shared account UI pieces (one style for every connection)

/// Every status in the app: a small coloured dot. Tap it to expand the label; it collapses again on
/// the next tap or by itself after a few seconds. Use this everywhere a status is shown.
struct StatusDot: View {
    let label: String
    let color: Color
    var size: CGFloat = 9
    /// Start expanded (screenshot harness only).
    var startExpanded = false
    /// Which way the label opens: leftwards from a dot at the right edge, rightwards from a dot at the left.
    var opensLeft = true
    /// Push neighbouring content aside instead of floating over it (dots at the left of a text row).
    var inline = false
    @State private var expanded = false
    @State private var collapseTask: Task<Void, Never>?

    var body: some View {
        if inline { inlineBody } else { floatingBody }
    }

    private var inlineBody: some View {
        HStack(spacing: expanded ? 6 : 0) {
            Circle().fill(color).frame(width: size, height: size)
            if expanded {
                Text(label).font(.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1).fixedSize()
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            }
        }
        .padding(.horizontal, expanded ? 8 : 0)
        .frame(minWidth: size + 8, minHeight: 26)
        .background(expanded ? Theme.surfaceRaised : Color.clear, in: Capsule())
        .contentShape(Rectangle())
        .highPriorityGesture(TapGesture().onEnded { toggle() })
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle() }
        .animation(.snappy(duration: 0.25), value: expanded)
        .onAppear {
            #if DEBUG
            if startExpanded || UserDefaults.standard.bool(forKey: "DotExpand") { expanded = true }
            #endif
        }
    }

    private var floatingBody: some View {
        // The dot keeps its small footprint; the label floats out to the left over empty space,
        // so expanding never squeezes or truncates the row's title.
        Circle().fill(color).frame(width: size, height: size)
        .padding(.horizontal, 8)
        .frame(minWidth: 26, minHeight: 26)
        .overlay(alignment: opensLeft ? .trailing : .leading) {
            if expanded {
                HStack(spacing: 6) {
                    Circle().fill(color).frame(width: size, height: size)
                    Text(label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .padding(.horizontal, 9)
                .frame(minHeight: 26)
                .background(Theme.surfaceRaised, in: Capsule())
                .overlay(Capsule().stroke(Theme.stroke))
                .fixedSize()
                .transition(.opacity.combined(with: .scale(scale: 0.6, anchor: opensLeft ? .trailing : .leading)))
            }
        }
        .contentShape(Rectangle())
        // High priority so a dot inside a NavigationLink or a row button takes the tap itself.
        .highPriorityGesture(TapGesture().onEnded { toggle() })
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle() }
        .animation(.snappy(duration: 0.25), value: expanded)
        .onAppear {
            #if DEBUG
            if startExpanded || UserDefaults.standard.bool(forKey: "DotExpand") { expanded = true }
            #endif
        }
        .zIndex(expanded ? 1 : 0)
    }

    private func toggle() {
        Haptics.tap()
        expanded.toggle()
        collapseTask?.cancel()
        if expanded {
            collapseTask = Task {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { expanded = false }
            }
        }
    }
}

/// Status line under an account name: the status dot.
struct AccountStatusLabel: View {
    let text: String
    let color: Color
    var body: some View {
        StatusDot(label: text, color: color, size: 8)
            .padding(.leading, -8)
    }
}

/// One row per connection in Settings → Accounts. Same layout for every account.
struct AccountRow: View {
    let icon: String
    let title: String
    let status: String
    let statusColor: Color
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 34, height: 34)
                .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            Text(title).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            StatusDot(label: status, color: statusColor)
        }
        .padding(.vertical, 2)
    }
}

/// A plain "+" row used for "Add machine" / "Add mailbox".
struct AddRow: View {
    let title: String
    var busy = false
    /// Optional right-aligned note (e.g. "Coming soon" on a placeholder row).
    var trailing: String? = nil
    var body: some View {
        HStack(spacing: 12) {
            Group {
                if busy { ProgressView() }
                else { Image(systemName: "plus").font(.system(size: 16, weight: .medium)) }
            }
            .foregroundStyle(Theme.textPrimary)
            .frame(width: 34, height: 34)
            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            Text(title).foregroundStyle(Theme.textPrimary)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing).font(.caption).foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// The single primary action on an account page: filled, full width.
struct PrimaryActionButton: View {
    let title: String
    var icon: String? = nil
    var busy = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().tint(Theme.onPrimary) }
                else if let icon { Image(systemName: icon) }
                Text(title).fontWeight(.semibold)
            }
            .foregroundStyle(Theme.onPrimary)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(Theme.textPrimary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

/// Secondary action: outlined, full width.
struct SecondaryActionButton: View {
    let title: String
    var icon: String? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let icon { Image(systemName: icon) }
                Text(title).fontWeight(.medium)
            }
            .foregroundStyle(Theme.textPrimary)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.strokeStrong))
        }
        .buttonStyle(.plain)
    }
}

/// Destructive action: red text, full width, always last on the page.
struct DestructiveActionButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(role: .destructive, action: action) {
            Text(title).fontWeight(.medium).foregroundStyle(Theme.danger)
                .frame(maxWidth: .infinity).frame(height: 48)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Settings → Mailboxes (Safari + Nous connector, serverless)

extension Notification.Name {
    static let openHermesPrompt = Notification.Name("hermes.openPrompt")
}

struct MailboxesSection: View {
    @Environment(AppStore.self) private var store
    @State private var agentReady = false
    @State private var mainGmailConnected = false
    @State private var loaded = false
    /// One row per connected mailbox, from the engine's console/mailboxes.json
    /// snapshot (flows-polish S1). Empty/nil -> fall back to the static rows.
    @State private var mailboxes: [MailboxEntry] = []

    struct MailboxEntry: Identifiable {
        let id: String
        let title: String
        let kind: String
        let health: String
    }

    private var machine: Machine? { store.machines.first(where: \.isShownConnected) }
    private var defaultBot: Bot? { machine?.bots.first(where: \.isDefault) ?? machine?.bots.first }

    var body: some View {
        Section("Mailboxes") {
            NavigationLink {
                WorkflowOnboardingView()
            } label: {
                AccountRow(icon: "checklist", title: "Setup checklist",
                           status: (agentReady && mainGmailConnected) ? "Ready" : (machine == nil ? "Offline" : "Guide"),
                           statusColor: (agentReady && mainGmailConnected) ? Theme.success : Color.accentColor)
            }
            if mailboxes.isEmpty {
                mailboxFallbackRows
            } else {
                ForEach(mailboxes) { mb in
                    AccountRow(icon: mb.kind == "agent" ? "paperplane.fill" : "envelope",
                               title: mb.title,
                               status: statusText(mb.health),
                               statusColor: statusColor(mb.health))
                }
            }
            NavigationLink {
                MailboxOnboardingView(initialStep: .agent, agentReady: agentReady, mainGmailConnected: mainGmailConnected) {
                    Task { await refresh() }
                }
            } label: {
                AddRow(title: "Add mailbox")
            }
        }
        .task(id: machine?.id) { await refresh() }
    }

    /// The pre-snapshot rows (agent + main Gmail), kept as the fallback when
    /// console/mailboxes.json is missing or empty.
    @ViewBuilder private var mailboxFallbackRows: some View {
        NavigationLink {
            MailboxOnboardingView(initialStep: .agent, agentReady: agentReady, mainGmailConnected: mainGmailConnected) {
                Task { await refresh() }
            }
        } label: {
            AccountRow(icon: "paperplane.fill", title: "Agent mailbox",
                       status: agentReady ? "Connected" : (machine == nil ? "Offline" : "Set up"),
                       statusColor: agentReady ? Theme.success : Theme.textTertiary)
        }
        NavigationLink {
            MailboxOnboardingView(initialStep: .main, agentReady: agentReady, mainGmailConnected: mainGmailConnected) {
                Task { await refresh() }
            }
        } label: {
            AccountRow(icon: "envelope", title: "Main Gmail",
                       status: mainGmailConnected ? "Connected" : (machine == nil ? "Offline" : "Set up"),
                       statusColor: mainGmailConnected ? Theme.success : Theme.textTertiary)
        }
    }

    private func statusText(_ health: String) -> String {
        switch health {
        case "ok": return "Connected"
        case "stale": return "Stale"
        case "error": return "Error"
        default: return "Unknown"
        }
    }

    private func statusColor(_ health: String) -> Color {
        switch health {
        case "ok": return Theme.success
        case "stale": return Theme.warning
        case "error": return Theme.danger
        default: return Theme.textTertiary
        }
    }

    private func refresh() async {
        guard let m = machine, let bot = defaultBot else {
            agentReady = false
            mainGmailConnected = false
            mailboxes = []
            loaded = true
            return
        }
        let base = bot.path.isEmpty ? "~/.hermes" : bot.path
        let path = base + "/gmail-workflows-data/console/flows.json"
        if let f = try? await m.readText(path: path, profile: bot.name), !f.binary, !f.text.isEmpty {
            agentReady = true
        } else {
            agentReady = false
        }
        if let state = try? await m.connectorStates(bot) {
            mainGmailConnected = state.connected.contains("gmail")
        } else {
            mainGmailConnected = false
        }
        mailboxes = await Self.loadMailboxes(m, bot: bot, base: base)
        loaded = true
    }

    /// Read + parse console/mailboxes.json (same channel as flows.json).
    static func loadMailboxes(_ machine: Machine, bot: Bot, base: String) async -> [MailboxEntry] {
        let path = base + "/gmail-workflows-data/console/mailboxes.json"
        guard
            let f = try? await machine.readText(path: path, profile: bot.name),
            !f.binary,
            let data = f.text.data(using: .utf8),
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let arr = obj["mailboxes"] as? [[String: Any]]
        else { return [] }
        var out: [MailboxEntry] = []
        for entry in arr {
            guard let id = entry["id"] as? String, !id.isEmpty else { continue }
            let address = entry["address"] as? String ?? ""
            let label = entry["label"] as? String ?? id
            out.append(MailboxEntry(id: id,
                                    title: address.isEmpty ? label : address,
                                    kind: entry["kind"] as? String ?? "unknown",
                                    health: entry["health"] as? String ?? "unknown"))
        }
        return out
    }
}

struct MailboxOnboardingView: View {
    enum Step: String, CaseIterable, Identifiable {
        case agent = "1. Agent Gmail"
        case main = "2. Main Gmail"
        var id: String { rawValue }
    }

    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    @State private var step: Step
    @State private var agentReady: Bool
    @State private var mainGmailConnected: Bool
    @State private var busy = false
    @State private var statusText: String?
    @State private var errorText: String?
    var onChanged: (() -> Void)? = nil

    init(initialStep: Step, agentReady: Bool, mainGmailConnected: Bool, onChanged: (() -> Void)? = nil) {
        _step = State(initialValue: initialStep)
        _agentReady = State(initialValue: agentReady)
        _mainGmailConnected = State(initialValue: mainGmailConnected)
        self.onChanged = onChanged
    }

    private var machine: Machine? { store.machines.first(where: \.isShownConnected) }
    private var defaultBot: Bot? { machine?.bots.first(where: \.isDefault) ?? machine?.bots.first }

    var body: some View {
        Form {
            Section {
                Picker("Step", selection: $step) {
                    ForEach(Step.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
            }

            if step == .agent {
                Section("Agent Gmail") {
                    HStack {
                        Text("Status")
                        Spacer()
                        StatusDot(label: agentReady ? "Connected" : "Not connected",
                                  color: agentReady ? Theme.success : Theme.textTertiary)
                    }
                    Button {
                        if let url = URL(string: "https://accounts.google.com/AddSession?service=mail") {
                            openURL(url)
                        }
                    } label: {
                        Label("Sign in to Gmail in Safari", systemImage: "safari")
                    }
                    Button {
                        Task { await connectGmailViaNous() }
                    } label: {
                        HStack {
                            Label("Connect via Nous in Safari", systemImage: "link")
                            Spacer()
                            if busy { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(busy || machine == nil || defaultBot == nil)
                }
            } else {
                Section("Main Gmail") {
                    HStack {
                        Text("Nous Gmail")
                        Spacer()
                        StatusDot(label: mainGmailConnected ? "Connected" : "Not connected",
                                  color: mainGmailConnected ? Theme.success : Theme.textTertiary)
                    }
                    Button {
                        Task { await connectGmailViaNous() }
                    } label: {
                        HStack {
                            Label("Connect in Safari", systemImage: "safari")
                            Spacer()
                            if busy { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(busy || machine == nil || defaultBot == nil)

                    Button {
                        openMainGmailPrompt()
                    } label: {
                        Label("Connect with Hermes prompt", systemImage: "bubble.left.and.text.bubble.right")
                    }
                    .disabled(defaultBot == nil)
                }
            }

            if let statusText {
                Section {
                    Text(statusText).font(.footnote).foregroundStyle(Theme.textSecondary)
                }
            }
            if let errorText {
                Section {
                    Text(errorText).font(.footnote).foregroundStyle(Theme.danger)
                }
            }
        }
        .navigationTitle("Mailboxes")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func connectGmailViaNous() async {
        guard let m = machine, let bot = defaultBot else {
            errorText = "Connect a machine first."
            return
        }
        busy = true
        errorText = nil
        statusText = "Starting Nous connector…"
        defer { busy = false }
        do {
            var op = try await m.connectApp("gmail", bot: bot)
            var opened = false
            for _ in 0..<150 {
                if op.state == "connected" {
                    mainGmailConnected = true
                    statusText = "Gmail connected."
                    Haptics.success()
                    onChanged?()
                    return
                }
                if ["failed", "expired", "skipped"].contains(op.state) {
                    errorText = op.detail ?? "Gmail didn't connect. Try again."
                    statusText = nil
                    return
                }
                if let url = op.connectURL, !opened {
                    opened = true
                    statusText = "Finish signing in in Safari…"
                    openURL(url)
                }
                if op.settled { break }
                try await Task.sleep(for: .seconds(2))
                guard !op.opID.isEmpty else { break }
                op = try await m.connectStatus(op.opID, slug: "gmail", bot: bot)
            }
            if let state = try? await m.connectorStates(bot), state.connected.contains("gmail") {
                mainGmailConnected = true
                statusText = "Gmail connected."
                Haptics.success()
                onChanged?()
            } else if !opened {
                errorText = op.detail ?? "Gmail connector needs Nous sign-in in Capabilities."
                statusText = nil
            }
        } catch {
            errorText = error.localizedDescription
            statusText = nil
        }
    }

    private func openMainGmailPrompt() {
        guard let bot = defaultBot else { return }
        let prompt = "Connect my main Gmail using the Nous Gmail connector (open Safari OAuth link if needed), confirm the connected account, and refresh the gmail-workflows mailbox snapshot."
        NotificationCenter.default.post(name: .openHermesPrompt, object: nil, userInfo: ["bot": bot, "prompt": prompt])
        dismiss()
    }
}


// MARK: - Agent-driven Markdown Workflow Onboarding Checklist

struct WorkflowOnboardingView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    @State private var markdown = WorkflowOnboardingView.defaultChecklist
    @State private var editing = false
    @State private var loading = true
    @State private var saving = false
    @State private var busySafari = false
    @State private var statusText: String?
    @State private var errorText: String?

    private var machine: Machine? { store.machines.first(where: \.isShownConnected) ?? store.machines.first }
    private var defaultBot: Bot? { machine?.bots.first(where: \.isDefault) ?? machine?.bots.first }
    private var checklistPath: String {
        let base = (defaultBot?.path.isEmpty ?? true) ? "~/.hermes" : defaultBot!.path
        return base + "/gmail-workflows-data/onboarding.md"
    }

    struct ChecklistLine: Identifiable {
        let id: Int
        let lineIndex: Int
        let checked: Bool
        let title: String
    }

    private var items: [ChecklistLine] {
        var out: [ChecklistLine] = []
        let lines = markdown.components(separatedBy: "\n")
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- [ ] ") {
                out.append(ChecklistLine(id: idx, lineIndex: idx, checked: false,
                                         title: String(trimmed.dropFirst(6))))
            } else if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") {
                out.append(ChecklistLine(id: idx, lineIndex: idx, checked: true,
                                         title: String(trimmed.dropFirst(6))))
            }
        }
        return out
    }

    private var doneCount: Int { items.filter(\.checked).count }
    private var allDone: Bool { !items.isEmpty && doneCount == items.count }

    var body: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    StatusDot(label: allDone ? "Complete" : "\(doneCount)/\(items.count) done",
                              color: allDone ? Theme.success : Color.accentColor, inline: true)
                    Text("\(doneCount) of \(items.count) steps done")
                        .font(.subheadline.weight(.medium)).foregroundStyle(Theme.textPrimary)
                    Spacer()
                    if saving { ProgressView().controlSize(.small) }
                }
                Button {
                    Task { await runWithHermes() }
                } label: {
                    Label("Run with Hermes", systemImage: "sparkles")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.accentColor)
                .disabled(defaultBot == nil)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            if editing {
                Section("Markdown") {
                    TextEditor(text: $markdown)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 320)
                }
            } else {
                Section("Steps") {
                    if items.isEmpty {
                        Text("No checklist items. Tap Edit to add - [ ] steps.")
                            .font(.footnote).foregroundStyle(Theme.textSecondary)
                    } else {
                        ForEach(items) { item in
                            Button {
                                toggleItem(item)
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: item.checked ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(item.checked ? Theme.success : Theme.textTertiary)
                                        .padding(.top, 2)
                                    Text(item.title)
                                        .font(.subheadline)
                                        .foregroundStyle(item.checked ? Theme.textSecondary : Theme.textPrimary)
                                        .strikethrough(item.checked)
                                        .multilineTextAlignment(.leading)
                                }
                                .padding(.vertical, 2)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Section("Safari shortcuts") {
                Button {
                    Task { await openGmailSafari() }
                } label: {
                    HStack {
                        Label("Connect Gmail in Safari", systemImage: "safari")
                        Spacer()
                        if busySafari { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(busySafari || machine == nil)

                NavigationLink {
                    MailboxOnboardingView(initialStep: .agent, agentReady: false, mainGmailConnected: false)
                } label: {
                    Label("Mailbox sign-in options", systemImage: "envelope")
                }
            }

            if let s = statusText {
                Section { Text(s).font(.footnote).foregroundStyle(Theme.textSecondary) }
            }
            if let e = errorText {
                Section { Text(e).font(.footnote).foregroundStyle(Theme.danger) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("Setup checklist")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(editing ? "Save" : "Edit") {
                    if editing {
                        editing = false
                        Task { await save() }
                    } else {
                        editing = true
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Reload from machine") { Task { await load() } }
                    Button("Reset to default", role: .destructive) {
                        markdown = Self.defaultChecklist
                        Task { await save() }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .task { await load() }
    }

    private func toggleItem(_ item: ChecklistLine) {
        var lines = markdown.components(separatedBy: "\n")
        guard item.lineIndex < lines.count else { return }
        let line = lines[item.lineIndex]
        if item.checked {
            lines[item.lineIndex] = line.replacingOccurrences(of: "- [x] ", with: "- [ ] ")
                .replacingOccurrences(of: "- [X] ", with: "- [ ] ")
        } else {
            lines[item.lineIndex] = line.replacingOccurrences(of: "- [ ] ", with: "- [x] ")
        }
        markdown = lines.joined(separator: "\n")
        Haptics.tap()
        Task { await save() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        guard let m = machine, let bot = defaultBot else { return }
        do {
            let f = try await m.readText(path: checklistPath, profile: bot.name)
            if !f.binary, !f.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                markdown = f.text
                errorText = nil
                return
            }
        } catch {
            // File does not exist yet — initialize with default template below.
        }
        markdown = Self.defaultChecklist
        await save(silent: true)
    }

    private func save(silent: Bool = false) async {
        guard let m = machine, let bot = defaultBot else { return }
        saving = true
        defer { saving = false }
        do {
            try await m.writeText(path: checklistPath, text: markdown, profile: bot.name)
            errorText = nil
            if !silent { statusText = "Saved." }
        } catch {
            if !silent { errorText = error.localizedDescription }
        }
    }

    private func runWithHermes() async {
        guard let bot = defaultBot else { return }
        if editing { editing = false }
        await save(silent: true)
        let prompt = """
        Guide me through my email workflow setup checklist step by step.

        Checklist file on head: \(checklistPath)

        Current checklist:
        \(markdown)

        Instructions:
        - Walk through each unchecked - [ ] step in order.
        - For Gmail steps, use the Nous Gmail connector (opening Safari OAuth links when needed so my existing Google cookies work).
        - Verify each step on the machine before marking it - [x] in \(checklistPath).
        - Finish with the end-to-end test (forward an email, capture & save any PDF password, approve the suggested rule, and verify an idempotent re-run).
        """
        Haptics.tap()
        NotificationCenter.default.post(
            name: .openHermesPrompt,
            object: nil,
            userInfo: ["bot": bot, "prompt": prompt, "autoSend": true]
        )
        dismiss()
    }

    private func openGmailSafari() async {
        guard let m = machine, let bot = defaultBot else { return }
        busySafari = true
        errorText = nil
        statusText = "Starting Safari sign-in…"
        defer { busySafari = false }
        do {
            let op = try await m.connectApp("gmail", bot: bot)
            if let url = op.connectURL {
                statusText = "Finish signing in in Safari."
                openURL(url)
            } else if op.state == "connected" {
                statusText = "Gmail is already connected."
            } else {
                errorText = op.detail ?? "Sign in to Nous in Capabilities first."
                statusText = nil
            }
        } catch {
            errorText = error.localizedDescription
            statusText = nil
        }
    }

    static let defaultChecklist = """
    # Email Workflow Setup Checklist

    - [ ] **Agent mailbox**: Sign in to the dedicated agent Gmail in Safari and connect it via the Nous connector (serverless).
    - [ ] **Main Gmail**: Connect main Gmail in Safari via the Nous connector for on-demand reads.
    - [ ] **Security & allowlist**: Confirm only my address can create or approve flows and all saves stay inside results/.
    - [ ] **Forward & password capture**: Verify forwarded email detection, encrypted PDF check, and chat password capture (attach.py).
    - [ ] **Timer & push alerts**: Confirm the 3-minute gmail-workflows.timer is active and this device is registered for APNs push alerts.
    - [ ] **End-to-end test**: Forward an SBI or test email to the agent mailbox, capture & save the password in chat, unlock & save the PDF, approve the suggested rule, and re-run run_once.sh to verify idempotency.
    """
}
