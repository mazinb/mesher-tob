import SwiftUI

// MARK: - Unified Muse Feed & Contextual Idea Models

struct MuseFeedSnapshot: Codable {
    let generated: String?
    let items: [MuseFeedItem]
}

struct MuseIdeaQuestion: Identifiable, Codable, Equatable {
    let id: String
    let label: String
    let kind: String // "choice" | "text"
    let options: [String]
    let placeholder: String
    let defaultValue: String

    enum CodingKeys: String, CodingKey {
        case id, label, kind, options, placeholder
        case defaultValue = "default"
    }

    init(id: String, label: String, kind: String = "choice",
         options: [String] = [], placeholder: String = "", defaultValue: String = "") {
        self.id = id
        self.label = label
        self.kind = kind
        self.options = options
        self.placeholder = placeholder
        self.defaultValue = defaultValue
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "choice"
        options = (try? c.decode([String].self, forKey: .options)) ?? []
        placeholder = (try? c.decode(String.self, forKey: .placeholder)) ?? ""
        defaultValue = (try? c.decode(String.self, forKey: .defaultValue)) ?? (options.first ?? "")
    }
}

struct MuseIdeaAction: Identifiable, Codable, Equatable {
    let id: String
    let label: String
    let icon: String
    let style: String // "primary" | "secondary"
    let kind: String  // "connect_gmail" | "console_action" | "open_settings" | "chat"
    let slug: String
    let prompt: String

    init(id: String, label: String, icon: String = "sparkles", style: String = "primary",
         kind: String = "chat", slug: String = "", prompt: String = "") {
        self.id = id
        self.label = label
        self.icon = icon
        self.style = style
        self.kind = kind
        self.slug = slug
        self.prompt = prompt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        label = try c.decode(String.self, forKey: .label)
        icon = (try? c.decode(String.self, forKey: .icon)) ?? "sparkles"
        style = (try? c.decode(String.self, forKey: .style)) ?? "primary"
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "chat"
        slug = (try? c.decode(String.self, forKey: .slug)) ?? ""
        prompt = (try? c.decode(String.self, forKey: .prompt)) ?? ""
    }
}

struct MuseIdeaStep: Identifiable, Equatable {
    let id: Int
    var done: Bool
    let title: String

    static func parse(_ markdown: String) -> [MuseIdeaStep] {
        var out: [MuseIdeaStep] = []
        for (idx, raw) in markdown.components(separatedBy: "\n").enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("- [x] ") || line.hasPrefix("- [X] ") {
                out.append(MuseIdeaStep(id: idx, done: true, title: String(line.dropFirst(6))))
            } else if line.hasPrefix("- [ ] ") {
                out.append(MuseIdeaStep(id: idx, done: false, title: String(line.dropFirst(6))))
            }
        }
        return out
    }
}

struct MuseFeedItem: Identifiable, Codable, Equatable {
    let id: String
    let icon: String
    let title: String
    let body: String
    let bullets: [String]
    let reason: String
    let timestamp: String
    let kind: String
    let topic: String
    var hearted: Bool
    let discussPrompt: String
    let configured: Bool
    let statusLabel: String
    let stepsMarkdown: String
    let questions: [MuseIdeaQuestion]
    let actions: [MuseIdeaAction]

    var isInteractiveIdea: Bool {
        !actions.isEmpty || !stepsMarkdown.isEmpty || !questions.isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case id, icon, title, body, bullets, reason, timestamp, kind, topic, hearted
        case configured, questions, actions
        case discussPrompt = "discuss_prompt"
        case statusLabel = "status_label"
        case stepsMarkdown = "steps_md"
    }

    init(id: String, icon: String, title: String, body: String, bullets: [String] = [],
         reason: String, timestamp: String, kind: String, topic: String,
         hearted: Bool = false, discussPrompt: String,
         configured: Bool = false, statusLabel: String = "",
         stepsMarkdown: String = "", questions: [MuseIdeaQuestion] = [],
         actions: [MuseIdeaAction] = []) {
        self.id = id
        self.icon = icon
        self.title = title
        self.body = body
        self.bullets = bullets
        self.reason = reason
        self.timestamp = timestamp
        self.kind = kind
        self.topic = topic
        self.hearted = hearted
        self.discussPrompt = discussPrompt
        self.configured = configured
        self.statusLabel = statusLabel
        self.stepsMarkdown = stepsMarkdown
        self.questions = questions
        self.actions = actions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        icon = (try? c.decode(String.self, forKey: .icon)) ?? "✨"
        title = try c.decode(String.self, forKey: .title)
        body = (try? c.decode(String.self, forKey: .body)) ?? ""
        bullets = (try? c.decode([String].self, forKey: .bullets)) ?? []
        reason = (try? c.decode(String.self, forKey: .reason)) ?? "Surfaced from your recent workspace activity."
        timestamp = (try? c.decode(String.self, forKey: .timestamp)) ?? ""
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "feed"
        topic = (try? c.decode(String.self, forKey: .topic)) ?? kind
        hearted = (try? c.decode(Bool.self, forKey: .hearted)) ?? false
        discussPrompt = (try? c.decode(String.self, forKey: .discussPrompt)) ?? "Let's discuss \"\(title)\"."
        configured = (try? c.decode(Bool.self, forKey: .configured)) ?? false
        statusLabel = (try? c.decode(String.self, forKey: .statusLabel)) ?? ""
        stepsMarkdown = (try? c.decode(String.self, forKey: .stepsMarkdown)) ?? ""
        questions = (try? c.decode([MuseIdeaQuestion].self, forKey: .questions)) ?? []
        actions = (try? c.decode([MuseIdeaAction].self, forKey: .actions)) ?? []
    }
}

struct MuseFeedbackEvent: Codable {
    let id: String
    let kind: String
    let topic: String
    let action: String
    let ts: String
}

struct MuseFeedbackDoc: Codable {
    var updated: String
    var events: [MuseFeedbackEvent]
    var hearted: [String]
    var deleted: [String]

    static let empty = MuseFeedbackDoc(updated: "", events: [], hearted: [], deleted: [])
}

// MARK: - Shared Muse Self-Learning Feedback Store

enum MuseConsoleIO {
    static func basePath(for bot: Bot) -> String {
        let base = bot.path.isEmpty ? "~/.hermes" : bot.path
        return base + "/gmail-workflows-data/console"
    }

    @MainActor static func primaryMachineAndBot(in store: AppStore) -> (Machine, Bot)? {
        if let m = store.machines.first(where: \.isShownConnected),
           let b = m.bots.first(where: \.isDefault) ?? m.bots.first {
            return (m, b)
        }
        if let m = store.machines.first(where: \.isSignedIn),
           let b = m.bots.first(where: \.isDefault) ?? m.bots.first {
            return (m, b)
        }
        return nil
    }

    static func loadFeedback(machine: Machine, bot: Bot) async -> MuseFeedbackDoc {
        let path = basePath(for: bot) + "/feed_feedback.json"
        guard let f = try? await machine.readText(path: path, profile: bot.name),
              !f.binary,
              let data = f.text.data(using: .utf8),
              let doc = try? JSONDecoder().decode(MuseFeedbackDoc.self, from: data) else {
            return .empty
        }
        return doc
    }

    static func recordFeedback(machine: Machine, bot: Bot, itemID: String, kind: String, topic: String, action: String) async {
        let path = basePath(for: bot) + "/feed_feedback.json"
        var doc = await loadFeedback(machine: machine, bot: bot)
        let now = ISO8601DateFormatter().string(from: Date())
        var hearted = Set(doc.hearted)
        var deleted = Set(doc.deleted)
        switch action {
        case "heart":
            hearted.insert(itemID)
            deleted.remove(itemID)
        case "unheart":
            hearted.remove(itemID)
        case "delete":
            deleted.insert(itemID)
            hearted.remove(itemID)
        default:
            break
        }
        doc.events.append(MuseFeedbackEvent(id: itemID, kind: kind, topic: topic, action: action, ts: now))
        if doc.events.count > 500 {
            doc.events = Array(doc.events.suffix(500))
        }
        doc.hearted = hearted.sorted()
        doc.deleted = deleted.sorted()
        doc.updated = now

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(doc), let text = String(data: data, encoding: .utf8) {
            try? await machine.writeText(path: path, text: text, profile: bot.name)
        }
    }

    static func parseISO(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: raw) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: raw)
    }

    static func relativeLabel(for raw: String) -> String {
        guard let date = parseISO(raw) else { return "" }
        let secs = max(0, Int(Date().timeIntervalSince(date)))
        if secs < 60 { return "now" }
        if secs < 3600 { return "\(secs / 60)m" }
        if secs < 86400 { return "\(secs / 3600)h" }
        let days = secs / 86400
        return days == 1 ? "1 day" : "\(days) days"
    }

    static func fullDateLabel(for raw: String) -> String {
        guard let date = parseISO(raw) else { return "" }
        let df = DateFormatter()
        df.dateFormat = "EEEE 'at' h:mm a"
        return df.string(from: date)
    }
}

// MARK: - Muse Top Header

struct MuseTopBar: View {
    @Environment(AppStore.self) private var store
    let menu: () -> Void
    var onSettings: (() -> Void)? = nil

    private var primaryBot: Bot? {
        MuseConsoleIO.primaryMachineAndBot(in: store)?.1
    }

    private var liveStatus: String? {
        guard let chat = store.chat else { return nil }
        if let line = chat.statusLine, !line.isEmpty { return line }
        if chat.isStreaming { return "Working…" }
        return nil
    }

    var body: some View {
        ZStack(alignment: .top) {
            HStack {
                Button(action: menu) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 42, height: 42)
                        .floatingSurface(Circle())
                }
                .accessibilityLabel("Open menu")

                Spacer()

                if let onSettings {
                    Button(action: onSettings) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(width: 42, height: 42)
                            .floatingSurface(Circle())
                    }
                    .accessibilityLabel("Settings")
                } else {
                    Color.clear.frame(width: 42, height: 42)
                }
            }
            .padding(.horizontal, 16)

            VStack(spacing: 4) {
                if let bot = primaryBot {
                    BotAvatar(bot: bot, size: 52)
                } else {
                    Circle()
                        .fill(Theme.surfaceRaised)
                        .frame(width: 52, height: 52)
                        .overlay {
                            Image(systemName: "sparkles")
                                .font(.title3)
                                .foregroundStyle(Theme.textSecondary)
                        }
                }
                VStack(spacing: 2) {
                    Text(primaryBot?.displayName ?? "Hermes")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    if let status = liveStatus {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .floatingSurface(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 8)
    }
}

// MARK: - Unified Feed View (Proactive Feed + Contextual Ideas in ONE tab)

struct FeedView: View {
    @Environment(AppStore.self) private var store
    @Binding var showSettings: Bool
    let menu: () -> Void
    let selectTab: (RootView.Tab) -> Void

    @State private var items: [MuseFeedItem] = []
    @State private var expandedInfoIDs: Set<String> = []
    @State private var selectedIdea: MuseFeedItem?
    @State private var loading = false
    @State private var hasLoadedOnce = false

    private static let introFallbackItems: [MuseFeedItem] = [
        MuseFeedItem(
            id: "intro:feed-ready",
            icon: "🖼️",
            title: "Your feed isn't quite ready yet",
            body: "You'll start to see proactive posts and interactive ideas here as Hermes learns from your inbox, meetings, and workspace.",
            reason: "This is where I'll explain why I created each post for you. Tap (i) on any post to see the reasoning behind it.",
            timestamp: ISO8601DateFormatter().string(from: Date()),
            kind: "intro",
            topic: "intro",
            discussPrompt: "What are you currently monitoring behind the scenes for my Feed?"
        ),
        MuseFeedItem(
            id: "setup:gmail",
            icon: "✉️",
            title: "Connect your main Gmail",
            body: "Connect your main Gmail account so Hermes can watch for statements, receipts, and invites behind the scenes.",
            reason: "Suggested setup so your Feed can surface real inbox updates automatically.",
            timestamp: ISO8601DateFormatter().string(from: Date()),
            kind: "idea",
            topic: "setup",
            discussPrompt: "Help me connect my main Gmail account.",
            configured: false,
            statusLabel: "0/3 steps",
            stepsMarkdown: "- [ ] Connect main Gmail via OAuth\n- [ ] Enable background inbox watchers\n- [ ] Surface priority mail in Feed",
            questions: [
                MuseIdeaQuestion(id: "watch_focus", label: "What should I watch first?", kind: "choice",
                                 options: ["Statements & bills", "Receipts & orders", "Meeting invites", "All of these"],
                                 defaultValue: "All of these"),
            ],
            actions: [
                MuseIdeaAction(id: "gmail-oauth", label: "Connect Gmail in Safari", icon: "safari",
                               style: "primary", kind: "connect_gmail"),
                MuseIdeaAction(id: "gmail-configure", label: "Configure inbox rules", icon: "sparkles",
                               style: "secondary", kind: "chat",
                               prompt: "Configure my background Gmail watchers for my Feed:"),
            ]
        ),
    ]

    private var displayedItems: [MuseFeedItem] {
        items.isEmpty && hasLoadedOnce ? Self.introFallbackItems : items
    }

    var body: some View {
        VStack(spacing: 0) {
            MuseTopBar(menu: menu, onSettings: { showSettings = true })

            List {
                Section {
                    Text("Feed")
                        .font(.title.bold())
                        .foregroundStyle(Theme.textPrimary)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }

                ForEach(displayedItems) { item in
                    FeedPostRow(
                        item: item,
                        isInfoExpanded: expandedInfoIDs.contains(item.id),
                        onOpenIdea: item.isInteractiveIdea ? { selectedIdea = item } : nil,
                        onToggleHeart: { toggleHeart(item) },
                        onDiscuss: { discuss(item) },
                        onToggleInfo: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                if expandedInfoIDs.contains(item.id) {
                                    expandedInfoIDs.remove(item.id)
                                } else {
                                    expandedInfoIDs.insert(item.id)
                                }
                            }
                        }
                    )
                    .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16))
                    .listRowBackground(Color.clear)
                    .contextMenu {
                        if item.isInteractiveIdea {
                            Button {
                                selectedIdea = item
                            } label: {
                                Label(item.actions.first?.label ?? "Open details", systemImage: "sparkles")
                            }
                        }
                        Button(role: .destructive) {
                            deleteItem(item)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            deleteItem(item)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .refreshable { await load() }
            .overlay {
                if loading && !hasLoadedOnce {
                    ProgressView().tint(Theme.textSecondary)
                }
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HomeTabs(selected: .feed, selectTab: selectTab)
                .frame(maxWidth: 320)
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(item: $selectedIdea) { idea in
            IdeaDetailSheet(
                idea: idea,
                onDismissIdea: {
                    selectedIdea = nil
                    deleteItem(idea)
                },
                onOpenSettings: {
                    selectedIdea = nil
                    showSettings = true
                },
                onRefresh: {
                    Task { await load() }
                }
            )
        }
        .task(id: store.machines.map(\.isShownConnected)) {
            await load()
        }
    }

    private func load() async {
        loading = true
        defer {
            loading = false
            hasLoadedOnce = true
        }
        #if DEBUG
        if let localPath = UserDefaults.standard.string(forKey: "DemoFeedPath"),
           let data = try? Data(contentsOf: URL(fileURLWithPath: localPath)),
           let snap = try? JSONDecoder().decode(MuseFeedSnapshot.self, from: data) {
            items = snap.items
            if UserDefaults.standard.bool(forKey: "ExpandFirstInfo"), let first = snap.items.first {
                expandedInfoIDs.insert(first.id)
            }
            if let openID = UserDefaults.standard.string(forKey: "OpenIdeaID"),
               selectedIdea == nil,
               let match = snap.items.first(where: { $0.id == openID }) {
                selectedIdea = match
            }
            return
        }
        #endif

        guard let (machine, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) else { return }
        let path = MuseConsoleIO.basePath(for: bot) + "/feed.json"
        let fb = await MuseConsoleIO.loadFeedback(machine: machine, bot: bot)
        let deleted = Set(fb.deleted)
        let hearted = Set(fb.hearted)

        guard let f = try? await machine.readText(path: path, profile: bot.name),
              !f.binary,
              let data = f.text.data(using: .utf8),
              let snap = try? JSONDecoder().decode(MuseFeedSnapshot.self, from: data) else {
            return
        }
        items = snap.items
            .filter { !deleted.contains($0.id) }
            .map { item in
                var copy = item
                if hearted.contains(copy.id) { copy.hearted = true }
                return copy
            }
    }

    private func toggleHeart(_ item: MuseFeedItem) {
        guard !item.kind.elementsEqual("intro") else { return }
        let nextHearted = !item.hearted
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            items[idx].hearted = nextHearted
        }
        guard let (machine, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) else { return }
        let action = nextHearted ? "heart" : "unheart"
        Task {
            await MuseConsoleIO.recordFeedback(
                machine: machine, bot: bot,
                itemID: item.id, kind: item.kind, topic: item.topic, action: action
            )
        }
    }

    private func deleteItem(_ item: MuseFeedItem) {
        withAnimation(.easeInOut(duration: 0.2)) {
            items.removeAll { $0.id == item.id }
            expandedInfoIDs.remove(item.id)
        }
        guard !item.kind.elementsEqual("intro"),
              let (machine, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) else { return }
        Task {
            await MuseConsoleIO.recordFeedback(
                machine: machine, bot: bot,
                itemID: item.id, kind: item.kind, topic: item.topic, action: "delete"
            )
        }
    }

    private func discuss(_ item: MuseFeedItem) {
        if let (machine, bot) = MuseConsoleIO.primaryMachineAndBot(in: store),
           !item.kind.elementsEqual("intro") {
            Task {
                await MuseConsoleIO.recordFeedback(
                    machine: machine, bot: bot,
                    itemID: item.id, kind: item.kind, topic: item.topic, action: "discuss"
                )
            }
        }
        guard let (_, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) else {
            showSettings = true
            return
        }
        NotificationCenter.default.post(
            name: .openHermesPrompt,
            object: nil,
            userInfo: ["bot": bot, "prompt": item.discussPrompt, "autoSend": false]
        )
    }
}

// MARK: - Unified Feed Post Row (Muse Format + Inline Contextual Action)

private struct FeedPostRow: View {
    let item: MuseFeedItem
    let isInfoExpanded: Bool
    let onOpenIdea: (() -> Void)?
    let onToggleHeart: () -> Void
    let onDiscuss: () -> Void
    let onToggleInfo: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text(item.icon)
                .font(.system(size: 32))
                .frame(width: 40, alignment: .top)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.title)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if !item.statusLabel.isEmpty {
                        Text(item.statusLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(item.configured ? Theme.success : Theme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                (item.configured ? Theme.success : Theme.textPrimary).opacity(0.1),
                                in: Capsule()
                            )
                    }
                }

                if !item.body.isEmpty {
                    Text(item.body)
                        .font(.subheadline)
                        .foregroundStyle(Theme.textPrimary.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !item.bullets.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(item.bullets, id: \.self) { bullet in
                            HStack(alignment: .top, spacing: 8) {
                                Text("•")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                Text(bullet)
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.textPrimary.opacity(0.9))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.top, 2)
                }

                if let onOpenIdea, let primaryAction = item.actions.first {
                    Button(action: onOpenIdea) {
                        HStack(spacing: 6) {
                            Image(systemName: primaryAction.icon)
                                .font(.system(size: 13, weight: .semibold))
                            Text(primaryAction.label)
                                .font(.subheadline.weight(.semibold))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .opacity(0.65)
                        }
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .background(Theme.textPrimary.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }

                if isInfoExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        Divider()
                            .padding(.vertical, 4)
                        Text("Why I created this post")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                        Text(item.reason)
                            .font(.subheadline)
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        let fullDate = MuseConsoleIO.fullDateLabel(for: item.timestamp)
                        if !fullDate.isEmpty {
                            Text(fullDate)
                                .font(.footnote)
                                .foregroundStyle(Theme.textTertiary)
                                .padding(.top, 2)
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                HStack(spacing: 18) {
                    Button(action: onToggleHeart) {
                        Image(systemName: item.hearted ? "heart.fill" : "heart")
                            .font(.system(size: 18, weight: .regular))
                            .foregroundStyle(item.hearted ? Color.red : Theme.textPrimary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.hearted ? "Unlike post" : "Like post")

                    Button(action: onDiscuss) {
                        HStack(spacing: 5) {
                            Image(systemName: "bubble.left")
                                .font(.system(size: 17, weight: .regular))
                            Text("Discuss")
                                .font(.subheadline.weight(.medium))
                        }
                        .foregroundStyle(Theme.textPrimary)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    let rel = MuseConsoleIO.relativeLabel(for: item.timestamp)
                    if !rel.isEmpty {
                        Text(rel)
                            .font(.footnote)
                            .foregroundStyle(Theme.textTertiary)
                    }

                    Button(action: onToggleInfo) {
                        Image(systemName: isInfoExpanded ? "info.circle.fill" : "info.circle")
                            .font(.system(size: 18, weight: .regular))
                            .foregroundStyle(isInfoExpanded ? Theme.textPrimary : Theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Why I created this post")
                }
                .padding(.top, 6)
            }
        }
    }
}

// MARK: - Interactive Idea Detail Sheet (Steps Markdown, Questions, Contextual Actions)

private struct IdeaDetailSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    let idea: MuseFeedItem
    let onDismissIdea: () -> Void
    let onOpenSettings: () -> Void
    let onRefresh: () -> Void

    @State private var steps: [MuseIdeaStep]
    @State private var answers: [String: String]
    @State private var busyActionID: String?
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    init(idea: MuseFeedItem, onDismissIdea: @escaping () -> Void,
         onOpenSettings: @escaping () -> Void, onRefresh: @escaping () -> Void) {
        self.idea = idea
        self.onDismissIdea = onDismissIdea
        self.onOpenSettings = onOpenSettings
        self.onRefresh = onRefresh
        _steps = State(initialValue: MuseIdeaStep.parse(idea.stepsMarkdown))
        var initialAnswers: [String: String] = [:]
        for q in idea.questions {
            initialAnswers[q.id] = q.defaultValue
        }
        _answers = State(initialValue: initialAnswers)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .top, spacing: 14) {
                        Text(idea.icon)
                            .font(.system(size: 40))
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text(idea.title)
                                    .font(.title3.bold())
                                    .foregroundStyle(Theme.textPrimary)
                                if !idea.statusLabel.isEmpty {
                                    Text(idea.statusLabel)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(idea.configured ? Theme.success : Theme.textSecondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(
                                            (idea.configured ? Theme.success : Theme.textPrimary).opacity(0.1),
                                            in: Capsule()
                                        )
                                }
                            }
                            Text(idea.body)
                                .font(.subheadline)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }

                    if !steps.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            let doneCount = steps.filter(\.done).count
                            HStack {
                                Text("Steps")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.textSecondary)
                                Spacer()
                                Text("\(doneCount)/\(steps.count) done")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(doneCount == steps.count ? Theme.success : Theme.textTertiary)
                            }
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                                    Button {
                                        steps[index].done.toggle()
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: step.done ? "checkmark.circle.fill" : "circle")
                                                .font(.system(size: 18))
                                                .foregroundStyle(step.done ? Theme.success : Theme.textTertiary)
                                            Text(step.title)
                                                .font(.subheadline)
                                                .foregroundStyle(step.done ? Theme.textSecondary : Theme.textPrimary)
                                                .strikethrough(step.done)
                                                .multilineTextAlignment(.leading)
                                            Spacer()
                                        }
                                        .padding(.vertical, 10)
                                        .padding(.horizontal, 12)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    if index < steps.count - 1 {
                                        Divider().padding(.leading, 42)
                                    }
                                }
                            }
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }

                    if !idea.questions.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Options")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textSecondary)

                            ForEach(idea.questions) { q in
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(q.label)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(Theme.textPrimary)

                                    if q.kind == "text" {
                                        TextField(q.placeholder, text: Binding(
                                            get: { answers[q.id] ?? "" },
                                            set: { answers[q.id] = $0 }
                                        ))
                                        .textFieldStyle(.plain)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 10)
                                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    } else {
                                        ScrollView(.horizontal, showsIndicators: false) {
                                            HStack(spacing: 8) {
                                                ForEach(q.options, id: \.self) { opt in
                                                    let selected = (answers[q.id] ?? q.defaultValue) == opt
                                                    Button {
                                                        answers[q.id] = opt
                                                    } label: {
                                                        Text(opt)
                                                            .font(.subheadline.weight(selected ? .semibold : .regular))
                                                            .foregroundStyle(selected ? Theme.background : Theme.textPrimary)
                                                            .padding(.horizontal, 14)
                                                            .padding(.vertical, 8)
                                                            .background(
                                                                selected ? Theme.textPrimary : Theme.surface,
                                                                in: Capsule()
                                                            )
                                                    }
                                                    .buttonStyle(.plain)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if let statusMessage {
                        Label(statusMessage, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(Theme.success)
                    }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(Theme.danger)
                    }

                    VStack(spacing: 10) {
                        let actionList = idea.actions.isEmpty
                            ? [MuseIdeaAction(id: "default", label: "Continue with Hermes", icon: "sparkles",
                                              style: "primary", kind: "chat", prompt: idea.discussPrompt)]
                            : idea.actions

                        ForEach(actionList) { action in
                            actionButton(action)
                        }

                        Button(role: .destructive) {
                            onDismissIdea()
                        } label: {
                            Label("Not interested", systemImage: "trash")
                                .font(.subheadline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.top, 4)
                    }
                }
                .padding(20)
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private func actionButton(_ action: MuseIdeaAction) -> some View {
        let isBusy = busyActionID == action.id
        if action.style == "primary" {
            Button {
                runAction(action)
            } label: {
                HStack(spacing: 8) {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: action.icon)
                    }
                    Text(action.label)
                        .font(.body.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.textPrimary)
            .foregroundStyle(Theme.background)
            .disabled(busyActionID != nil)
        } else {
            Button {
                runAction(action)
            } label: {
                HStack(spacing: 8) {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: action.icon)
                    }
                    Text(action.label)
                        .font(.subheadline.weight(.medium))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .tint(Theme.textPrimary)
            .disabled(busyActionID != nil)
        }
    }

    private func runAction(_ action: MuseIdeaAction) {
        errorMessage = nil
        statusMessage = nil

        switch action.kind {
        case "open_settings":
            onOpenSettings()
        case "connect_gmail":
            Task { await runGmailOAuth(actionID: action.id) }
        case "console_action":
            Task { await queueConsoleAction(action) }
        default:
            sendStructuredChat(action)
        }
    }

    private func runGmailOAuth(actionID: String) async {
        guard let (machine, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) else {
            errorMessage = "Connect a machine first."
            return
        }
        busyActionID = actionID
        statusMessage = "Opening Gmail OAuth…"
        defer { busyActionID = nil }
        do {
            var op = try await machine.connectApp("gmail", bot: bot)
            var opened = false
            for _ in 0..<120 {
                if op.state == "connected" {
                    statusMessage = "Gmail connected."
                    Haptics.success()
                    onRefresh()
                    return
                }
                if ["failed", "expired", "skipped"].contains(op.state) {
                    errorMessage = op.detail ?? "Gmail did not connect. Try again."
                    statusMessage = nil
                    return
                }
                if let url = op.connectURL, !opened {
                    opened = true
                    statusMessage = "Finish signing in in Safari…"
                    openURL(url)
                }
                if op.settled { break }
                try await Task.sleep(for: .seconds(2))
                guard !op.opID.isEmpty else { break }
                op = try await machine.connectStatus(op.opID, slug: "gmail", bot: bot)
            }
            onRefresh()
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = nil
        }
    }

    private func queueConsoleAction(_ action: MuseIdeaAction) async {
        guard let (machine, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) else {
            errorMessage = "Connect a machine first."
            return
        }
        busyActionID = action.id
        defer { busyActionID = nil }
        let reqID = String(Int(Date().timeIntervalSince1970)) + "-" + action.slug
        let reqPath = MuseConsoleIO.basePath(for: bot) + "/requests/\(reqID).json"
        let payload: [String: Any] = [
            "action": "run-action",
            "slug": action.slug,
            "options": answers,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            errorMessage = "Could not encode request."
            return
        }
        do {
            try await machine.writeText(path: reqPath, text: text, profile: bot.name)
            statusMessage = "Queued \(action.slug) in the background."
            Haptics.success()
            onRefresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func sendStructuredChat(_ action: MuseIdeaAction) {
        guard let (_, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) else {
            onOpenSettings()
            return
        }
        var lines: [String] = [action.prompt.isEmpty ? idea.discussPrompt : action.prompt]
        for q in idea.questions {
            let val = (answers[q.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !val.isEmpty {
                lines.append("- \(q.label): \(val)")
            }
        }
        let remaining = steps.filter { !$0.done }.map(\.title)
        if !remaining.isEmpty {
            lines.append("Remaining steps: " + remaining.joined(separator: "; "))
        }
        let composed = lines.joined(separator: "\n")
        dismiss()
        NotificationCenter.default.post(
            name: .openHermesPrompt,
            object: nil,
            userInfo: ["bot": bot, "prompt": composed, "autoSend": false]
        )
    }
}

