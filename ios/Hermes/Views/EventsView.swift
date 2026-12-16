import SwiftUI
import UIKit

/// The Events tab: everything that happened in the person's recon mailbox and in Vexa meetings,
/// newest first, with whether a workflow ran against each one. Defaults to the "To review"
/// queue (anything not ran clean). Read-only; workflows live on getzoro.
struct EventsView: View {
    enum Filter: String, CaseIterable, Identifiable { case review = "To review", emails = "Emails", meetings = "Meetings"
        var id: String { rawValue }
        var kind: EventKind? { self == .emails ? .email : self == .meetings ? .meeting : nil }
    }

    @Binding var showSettings: Bool
    @AppStorage("events.filter.v2") private var filter: Filter = .review
    @State private var items: [EventItem] = []
    @State private var nextBefore: String?
    @State private var loading = false
    @State private var error: String?
    @State private var hasKey = EventsSettings.hasKey || EventsSettings.demoMode
    @State private var recon = ReconConnection.shared
    @Environment(\.openURL) private var openURL

    private struct DaySection: Identifiable { var id: String { title }; let title: String; let items: [EventItem] }

    private var sections: [DaySection] {
        let cal = Calendar.current
        let fmt = DateFormatter(); fmt.setLocalizedDateFormatFromTemplate("EEEEdMMM")
        var order: [String] = []
        var buckets: [String: [EventItem]] = [:]
        let visible = filter == .review ? items.filter { $0.needsReview } : items
        for i in visible.sorted(by: { $0.date > $1.date }) {
            let key = cal.isDateInToday(i.date) ? "Today" : cal.isDateInYesterday(i.date) ? "Yesterday" : fmt.string(from: i.date)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(i)
        }
        return order.map { DaySection(title: $0, items: buckets[$0] ?? []) }
    }

    var body: some View {
        List {
            Picker("Show", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))

            if !hasKey {
                emptyState(icon: "tray.full", title: "Connect recon",
                           text: "Sign in with Google to see your emails and meetings, and whether a workflow ran on each.") {
                    PrimaryActionButton(title: "Connect recon", icon: "person.crop.circle.badge.checkmark", busy: recon.connecting) {
                        Task { await recon.connect(); await load() }
                    }
                    .frame(maxWidth: 320)
                    if let e = recon.lastError { Text(e).font(.footnote).foregroundStyle(Theme.danger) }
                }
            } else if sections.isEmpty && !loading && error == nil {
                emptyState(icon: filter == .review ? "checkmark.circle" : "tray", title: filter == .review ? "All clear" : "No events yet",
                           text: filter == .review ? "Everything has run or been handled."
                                 : filter == .meetings ? "Meetings recorded by the bot will show up here."
                                 : "New mail and meetings will show up here.") { EmptyView() }
            }

            ForEach(sections) { section in
                Section {
                    ForEach(section.items) { item in
                        NavigationLink(value: item) { EventRow(item: item) }
                            .listRowBackground(Theme.background)
                            .listRowSeparatorTint(Theme.stroke)
                    }
                } header: {
                    Text(section.title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                }
            }

            if let nextBefore, !loading {
                Button("Load more") { Task { await load(before: nextBefore) } }
                    .frame(maxWidth: .infinity).foregroundStyle(Theme.textSecondary)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
            }

            if let error {
                Text(error).font(.footnote).foregroundStyle(Theme.danger)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.background.ignoresSafeArea())
        .refreshable { await load() }
        .overlay { if loading && items.isEmpty { ProgressView().tint(Theme.textSecondary) } }
        .navigationTitle("Events")
        .navigationBarTitleDisplayMode(.large)
        .toolbarBackground(Theme.background, for: .navigationBar)
        .navigationDestination(for: EventItem.self) { EventDetailView(item: $0) }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showSettings = true } label: { Image(systemName: "gearshape").foregroundStyle(Theme.textPrimary) }
                    .accessibilityLabel("Settings")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Show", selection: $filter) {
                        ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.menu)
                    Button { Task { await load() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    if hasKey {
                        Button { openURL(URL(string: "https://recon.getzoro.com/")!) } label: {
                            Label("Manage workflows & mailboxes", systemImage: "safari")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis").foregroundStyle(Theme.textPrimary)
                }
                .accessibilityLabel("Events menu")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .reconConnectionChanged)) { _ in
            Task { await load() }
        }
        .task { await load() }
        .onChange(of: filter) { _, _ in items = []; Task { await load() } }
    }

    private func load(before: String? = nil) async {
        hasKey = EventsSettings.hasKey || EventsSettings.demoMode
        guard hasKey else { items = []; return }
        loading = true
        defer { loading = false }
        do {
            let page = try await EventsClient().list(kind: filter.kind, before: before)
            items = before == nil ? page.data : items + page.data
            nextBefore = page.next_before
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    @ViewBuilder
    private func emptyState<Extra: View>(icon: String, title: String, text: String, @ViewBuilder extra: () -> Extra) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 36, weight: .light)).foregroundStyle(Theme.textTertiary)
            Text(title).font(.headline).foregroundStyle(Theme.textPrimary)
            Text(text).font(.footnote).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
            extra()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}

/// "To review" = anything that has not run clean: workflow error or pending, mail no rule
/// matched, failed joins, meetings with no workflow yet. `ran` is the only done state.
extension EventItem {
    var needsReview: Bool { workflow?.status != .ran }
}

// MARK: - Row

struct EventRow: View {
    let item: EventItem

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            EventTypeIcon(kind: item.type)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Text(subtitle).font(.subheadline).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) {
                Text(item.date, format: .dateTime.hour().minute()).font(.caption).foregroundStyle(Theme.textTertiary)
                if item.botCouldNotJoin { StatusChip.botCouldNotJoin } else { StatusChip(workflow: item.workflowState) }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        switch item.type {
        case .email:
            return item.people.first ?? "Unknown sender"
        case .meeting:
            if item.botCouldNotJoin {
                let n = item.attempts ?? 1
                return n > 1 ? "Google Meet · join failed \(n)×" : "Google Meet · join failed"
            }
            var parts: [String] = []
            if !item.people.isEmpty { parts.append(item.people.map { $0.components(separatedBy: " ").first ?? $0 }.joined(separator: ", ")) }
            if let end = item.endDate { parts.append("\(max(1, Int(end.timeIntervalSince(item.date) / 60))) min") }
            return parts.isEmpty ? "Google Meet" : parts.joined(separator: " · ")
        }
    }
}

struct EventTypeIcon: View {
    let kind: EventKind
    var body: some View {
        Image(systemName: kind == .email ? "envelope" : "video")
            .font(.system(size: 15, weight: .regular))
            .foregroundStyle(Theme.textSecondary)
            .frame(width: 36, height: 36)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Small coloured pill: dot + label (workflow ran / error / pending / no workflow, or bot couldn't join).
struct StatusChip: View {
    let label: String
    let color: Color

    init(label: String, color: Color) { self.label = label; self.color = color }

    init(workflow: WorkflowState) {
        switch workflow {
        case .ran: self.init(label: "Workflow ran", color: Theme.success)
        case .error: self.init(label: "Error", color: Theme.danger)
        case .pending: self.init(label: "Pending", color: Theme.warning)
        case .none: self.init(label: "No workflow", color: Theme.textSecondary)
        }
    }

    static var botCouldNotJoin: StatusChip { StatusChip(label: "Bot couldn't join", color: Theme.danger) }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).font(.caption2.weight(.semibold)).foregroundStyle(color)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(color.opacity(0.13), in: Capsule())
        .fixedSize()
    }
}

extension Theme {
    static let warning = Color(light: 0xD68C14, dark: 0xF2B23A)
}

// MARK: - Detail

struct EventDetailView: View {
    let item: EventItem
    @State private var detail: EventDetail?
    @State private var error: String?
    @Environment(\.openURL) private var openURL
    @Environment(AppStore.self) private var store
    @Environment(\.openEventChat) private var startChat

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if item.botCouldNotJoin { joinFailedCard }
                workflowCard
                if item.type == .email { emailSection } else { meetingSection }
                chatCard
                if let link = item.source_link, let url = URL(string: link) {
                    Button { openURL(url) } label: {
                        Text(item.type == .email ? "Open in recon" : "Open Google Meet link")
                            .font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.strokeStrong))
                    }
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .padding(20)
            .frame(maxWidth: Theme.maxContentWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.background, for: .navigationBar)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do { detail = try await EventsClient().detail(item.id); error = nil }
        catch { self.error = error.localizedDescription }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title).font(.title2.weight(.bold)).foregroundStyle(Theme.textPrimary)
            Text(whenLine).font(.subheadline).foregroundStyle(Theme.textSecondary)
            HStack {
                Text(sourceLine).font(.subheadline).foregroundStyle(Theme.textSecondary).lineLimit(1)
                Spacer()
                StatusChip(workflow: item.workflowState)
            }
        }
    }

    private var whenLine: String {
        let d = item.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        let t = item.date.formatted(.dateTime.hour().minute())
        let kind = item.type == .email ? "Email" : "Meeting"
        if let end = item.endDate { return "\(kind) · \(d), \(t)–\(end.formatted(.dateTime.hour().minute()))" }
        return "\(kind) · \(d), \(t)"
    }

    private var sourceLine: String {
        if item.type == .email { return detail?.from ?? item.people.first ?? "" }
        let code = item.source_link.flatMap { URL(string: $0)?.lastPathComponent } ?? ""
        return code.isEmpty ? "Google Meet" : "Google Meet · \(code)"
    }

    private var joinFailedCard: some View {
        card(title: "BOT COULDN'T JOIN", tint: Theme.danger) {
            let n = item.attempts ?? 1
            Text(n > 1 ? "The recording bot tried \(n) times and couldn't get into the call." : "The recording bot couldn't get into the call.")
                .font(.subheadline).foregroundStyle(Theme.textPrimary)
            if let r = item.failure_reason, !r.isEmpty {
                Text(r).font(.caption).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private var workflowCard: some View {
        card(title: "WORKFLOW") {
            let runs = detail?.runs ?? []
            switch item.workflowState {
            case .none:
                Text(item.type == .email ? "No workflow ran on this email." : "No workflow has run for this meeting.")
                    .font(.subheadline).foregroundStyle(Theme.textPrimary)
                Text("Workflows are set up on getzoro.").font(.caption).foregroundStyle(Theme.textSecondary)
            case .ran, .error, .pending:
                if runs.isEmpty, let last = item.workflow?.last_run { RunLine(run: last) }
                ForEach(runs) { RunLine(run: $0) }
                if runs.isEmpty && item.workflow?.last_run == nil {
                    Text(item.workflowState == .pending ? "Waiting to run." : "Ran, no details recorded.")
                        .font(.subheadline).foregroundStyle(Theme.textPrimary)
                }
            }
        }
    }

    @ViewBuilder
    private var emailSection: some View {
        if let d = detail {
            if !d.to.isEmpty { labeled("To", d.to.joined(separator: ", ")) }
            if let body = d.bodyPreview, !body.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    sectionTitle("Preview")
                    Text(body).font(.subheadline).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                }
            }
            if !d.attachments.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    sectionTitle("Attachments")
                    ForEach(d.attachments) { a in
                        Label {
                            Text(a.filename ?? "file").foregroundStyle(Theme.textPrimary)
                            + Text(a.size.map { "  " + ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "")
                                .foregroundStyle(Theme.textTertiary)
                        } icon: { Image(systemName: "paperclip").foregroundStyle(Theme.textSecondary) }
                        .font(.subheadline)
                    }
                }
            }
        } else if error == nil {
            ProgressView().tint(Theme.textSecondary).frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var meetingSection: some View {
        let people = (detail?.item.people.isEmpty == false ? detail?.item.people : item.people) ?? []
        if !people.isEmpty { labeled("Participants", people.joined(separator: ", ")) }
        let segs = detail?.segments ?? []
        if !segs.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Transcript preview")
                ForEach(segs.prefix(6)) { TranscriptLine(segment: $0, compact: true) }
                NavigationLink { TranscriptView(title: item.title, segments: segs) } label: {
                    Text("Open full transcript").font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.strokeStrong))
                }
                .padding(.top, 4)
            }
        } else if let p = item.preview, !p.isEmpty {
            VStack(alignment: .leading, spacing: 6) { sectionTitle("Transcript preview"); Text(p).font(.subheadline) }
        } else if detail == nil && error == nil && !item.botCouldNotJoin {
            ProgressView().tint(Theme.textSecondary).frame(maxWidth: .infinity)
        }
    }

    // MARK: Chat about this (read-only handoff; drafting/sending mail comes later)

    private var chatCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Chat about this")
            if store.allBots.isEmpty {
                Text("No bots yet -- connect a machine in the Bots tab.")
                    .font(.footnote).foregroundStyle(Theme.textTertiary)
            } else {
                HStack(spacing: 10) {
                    chatPill("bubble.left", "New chat") { startChat(chatContext, chatTitle, nil) }
                    Menu {
                        ForEach(store.allBots) { bot in
                            Button { startChat(chatContext, chatTitle, bot) } label: {
                                store.machines.count > 1
                                    ? Text("\(bot.displayName) \u{00b7} \(store.machine(bot.machineID)?.label ?? "")")
                                    : Text(bot.displayName)
                            }
                        }
                    } label: {
                        chatPillLabel("person.crop.circle", "A specific bot")
                    }
                }
            }
        }
    }

    private func chatPill(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { chatPillLabel(icon, title) }.buttonStyle(.plain)
    }

    private func chatPillLabel(_ icon: String, _ title: String) -> some View {
        Label(title, systemImage: icon)
            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.strokeStrong))
    }

    private var chatTitle: String {
        let t = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > 40 ? "\(t.prefix(40))\u{2026}" : t
    }

    /// The event as composer context; the person types their ask below it. Read-only:
    /// nothing is sent or changed by staging this.
    private var chatContext: String {
        func clipped(_ s: String, _ n: Int) -> String { s.count > n ? "\(s.prefix(n))\u{2026}" : s }
        let when = item.date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        var lines: [String]
        if item.type == .email {
            let from = detail?.from ?? item.people.first ?? "unknown sender"
            lines = ["About this email \u{201c}\(item.title)\u{201d} from \(from), \(when)."]
            let to = detail?.to.joined(separator: ", ") ?? ""
            if !to.isEmpty { lines.append("To: \(to).") }
            let state = switch item.workflowState {
                case .ran: "a workflow ran"
                case .error: "workflow error"
                case .pending: "workflow pending"
                case .none: "no workflow matched"
            }
            lines.append("Status: \(state).")
            if let body = detail?.bodyPreview, !body.isEmpty { lines.append(""); lines.append(clipped(body, 1200)) }
        } else {
            let people = (detail?.item.people.isEmpty == false ? detail!.item.people : item.people)
                .joined(separator: ", ")
            lines = ["About this meeting \u{201c}\(item.title)\u{201d}, \(when)."]
            if !people.isEmpty { lines.append("Participants: \(people).") }
            if item.botCouldNotJoin {
                lines.append("The recording bot couldn't join (\(item.attempts ?? 1) attempt\(item.attempts == 1 ? "" : "s")).")
            }
            let segs = detail?.segments ?? []
            if !segs.isEmpty {
                lines.append("")
                lines.append("Transcript (start):")
                lines.append(clipped(segs.prefix(8).map { "\($0.speaker ?? "?"): \($0.text)" }.joined(separator: "\n"), 1200))
            } else if let p = item.preview, !p.isEmpty {
                lines.append(""); lines.append(clipped(p, 600))
            }
        }
        lines.append("")   // the ask goes here
        return lines.joined(separator: "\n")
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s).font(.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
    }

    private func labeled(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionTitle(title)
            Text(value).font(.subheadline).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
        }
    }

    private func card<Content: View>(title: String, tint: Color = Theme.textSecondary, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption2.weight(.bold)).foregroundStyle(tint)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct RunLine: View {
    let run: WorkflowRun
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: run.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(run.ok ? Theme.success : Theme.danger)
            VStack(alignment: .leading, spacing: 2) {
                Text([run.name, run.action.map(EventDetailText.action)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(Theme.textPrimary)
                let when = run.at.flatMap(EventDates.parse).map { $0.formatted(.dateTime.day().month(.abbreviated).hour().minute()) }
                Text([run.status, when, run.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
        }
    }
}

enum EventDetailText {
    static func action(_ a: String) -> String {
        switch a {
        case "pdf_unlock": return "Unlock PDF"
        case "parse": return "Parse"
        case "webhook": return "Webhook"
        case "forward": return "Forward"
        case "label": return "Label"
        default: return a
        }
    }
}

private struct TranscriptLine: View {
    let segment: TranscriptSegment
    var compact = false
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let t = time { Text(t).font(.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary) }
            (Text((speaker) + ": ").fontWeight(.semibold) + Text(segment.text))
                .font(.subheadline).foregroundStyle(Theme.textPrimary)
                .lineLimit(compact ? 2 : nil)
        }
    }
    private var speaker: String {
        let s = (segment.speaker ?? "").trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return "?" }
        return compact ? (s.components(separatedBy: " ").first ?? s) : s
    }
    private var time: String? {
        guard let s = segment.start else { return nil }
        if s > 1_000_000_000 { return Date(timeIntervalSince1970: s).formatted(.dateTime.hour().minute()) }
        let m = Int(s) / 60, sec = Int(s) % 60
        return String(format: "%d:%02d", m, sec)
    }
}

struct TranscriptView: View {
    let title: String
    let segments: [TranscriptSegment]
    @State private var query = ""
    private var shown: [TranscriptSegment] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? segments : segments.filter { $0.text.localizedCaseInsensitiveContains(q) || ($0.speaker ?? "").localizedCaseInsensitiveContains(q) }
    }
    var body: some View {
        List(shown) { TranscriptLine(segment: $0).listRowBackground(Theme.background) }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .searchable(text: $query, prompt: "Search transcript")
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

