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
    @State private var mainGmailConnected = false
    @State private var loaded = false
    @State private var mailboxes: [MailboxEntry] = []

    struct MailboxEntry: Identifiable {
        let id: String
        let title: String
        let kind: String
        let health: String
        var detail: String = ""
    }

    private var machine: Machine? { store.machines.first(where: \.isShownConnected) }
    private var defaultBot: Bot? { machine?.bots.first(where: \.isDefault) ?? machine?.bots.first }

    var body: some View {
        Section("Mailboxes") {
            if mailboxes.isEmpty {
                NavigationLink {
                    MailboxOnboardingView(mainGmailConnected: mainGmailConnected) {
                        Task { await refresh() }
                    }
                } label: {
                    AccountRow(icon: "envelope", title: "Main Gmail",
                               status: mainGmailConnected ? "Connected" : (machine == nil ? "Offline" : "Set up"),
                               statusColor: mainGmailConnected ? Theme.success : Theme.textTertiary)
                }
            } else {
                ForEach(mailboxes) { mb in
                    AccountRow(icon: "envelope",
                               title: mb.title,
                               status: statusText(mb),
                               statusColor: statusColor(mb.health))
                }
            }
            NavigationLink {
                MailboxOnboardingView(mainGmailConnected: mainGmailConnected) {
                    Task { await refresh() }
                }
            } label: {
                AddRow(title: "Connect Gmail")
            }
        }
        .task(id: machine?.id) { await refresh() }
    }

    private func statusText(_ mb: MailboxEntry) -> String {
        let base: String
        switch mb.health {
        case "ok": base = "Connected"
        case "stale": base = "Not verified"
        case "error": base = "Needs sign-in"
        default: base = "Unknown"
        }
        return mb.detail.isEmpty ? base : "\(base) · \(mb.detail)"
    }

    static func syncLabel(_ iso: String) -> String {
        guard !iso.isEmpty else { return "" }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        var date = f.date(from: iso)
        if date == nil {
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            date = f.date(from: iso)
        }
        guard let date else { return "" }
        let out = DateFormatter()
        out.doesRelativeDateFormatting = true
        out.dateStyle = Calendar.current.isDateInToday(date) ? .none : .short
        out.timeStyle = .short
        return out.string(from: date)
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
            mainGmailConnected = false
            mailboxes = []
            loaded = true
            return
        }
        let base = bot.path.isEmpty ? "~/.hermes" : bot.path
        if let state = try? await m.connectorStates(bot) {
            mainGmailConnected = state.connected.contains("gmail")
        } else {
            mainGmailConnected = false
        }
        mailboxes = await Self.loadMailboxes(m, bot: bot, base: base)
        loaded = true
    }

    static func loadMailboxes(_ machine: Machine, bot: Bot, base: String) async -> [MailboxEntry] {
        let path = base + "/gmail-workflows-data/console/mailboxes.json"
        guard
            let f = try? await machine.readText(path: path, profile: bot.name),
            !f.binary,
            let data = f.text.data(using: .utf8),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let list = root["mailboxes"] as? [[String: Any]]
        else { return [] }
        return list.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            let kind = (row["kind"] as? String) ?? "connector"
            if kind == "agent" { return nil }
            let label = (row["label"] as? String) ?? id
            let address = (row["address"] as? String) ?? ""
            // Show the real address; never a raw connector slug like "gmail_xxxx".
            let isSlug = label.hasPrefix("gmail_") || id.hasPrefix("conn:gmail_")
            let title = !address.isEmpty ? address : (isSlug ? "Gmail account" : label)
            let health = (row["health"] as? String) ?? "unknown"
            let lastSync = (row["last_sync"] as? String) ?? ""
            let lastError = (row["last_error"] as? String) ?? ""
            var parts: [String] = []
            if health == "error", !lastError.isEmpty { parts.append(lastError) }
            let when = Self.syncLabel(lastSync)
            if !when.isEmpty { parts.append("Checked \(when)") }
            return MailboxEntry(id: id, title: title, kind: kind, health: health,
                                detail: parts.joined(separator: " · "))
        }
    }
}

struct MailboxOnboardingView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    @State private var mainGmailConnected: Bool
    @State private var busy = false
    @State private var statusText: String?
    @State private var errorText: String?
    var onChanged: (() -> Void)? = nil

    init(mainGmailConnected: Bool, onChanged: (() -> Void)? = nil) {
        _mainGmailConnected = State(initialValue: mainGmailConnected)
        self.onChanged = onChanged
    }

    private var machine: Machine? { store.machines.first(where: \.isShownConnected) }
    private var defaultBot: Bot? { machine?.bots.first(where: \.isDefault) ?? machine?.bots.first }

    var body: some View {
        Form {
            Section("Main Gmail") {
                HStack {
                    Text("Gmail")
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
                    Label("Connect with Hermes", systemImage: "bubble.left.and.text.bubble.right")
                }
                .disabled(defaultBot == nil)
            }

            if let statusText {
                Section { Text(statusText).font(.footnote).foregroundStyle(Theme.textSecondary) }
            }
            if let errorText {
                Section { Text(errorText).font(.footnote).foregroundStyle(Theme.danger) }
            }
        }
        .navigationTitle("Gmail")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func connectGmailViaNous() async {
        guard let m = machine, let bot = defaultBot else {
            errorText = "Connect a machine first."
            return
        }
        busy = true
        errorText = nil
        statusText = "Starting Gmail connection…"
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
                    errorText = op.detail ?? "Gmail did not connect. Try again."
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
                errorText = op.detail ?? "Gmail connector needs sign-in in Capabilities."
                statusText = nil
            }
        } catch {
            errorText = error.localizedDescription
            statusText = nil
        }
    }

    private func openMainGmailPrompt() {
        guard let bot = defaultBot else { return }
        let prompt = "Connect my main Gmail using the Gmail connector (open Safari OAuth link if needed), confirm the connected account, and refresh my mailbox status."
        NotificationCenter.default.post(name: .openHermesPrompt, object: nil, userInfo: ["bot": bot, "prompt": prompt])
        dismiss()
    }
}
