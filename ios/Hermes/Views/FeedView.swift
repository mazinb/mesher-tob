import SwiftUI

// MARK: - Unified Ideas & Proactive Feed Models

struct MuseFeedSnapshot: Codable {
    let generated: String?
    let prefs: IdeasPrefs?
    let items: [MuseFeedItem]
}

struct IdeasPrefs: Codable, Equatable {
    var focus: String = "both" // "both" | "work" | "personal"
    var updateFrequency: String = "hourly" // "hourly" | "few_times_a_day" | "daily" | "weekly" | "never"
    var showStarters: Bool = true
    var showUpdates: Bool = true
    var compactCards: Bool = false
    var userPromptOverride: String = ""
    var learnedPrompt: String = ""
    var pagePrompt: String = "Prioritize actionable meetings, inbox items, and ready tools. Keep each card brief."
    var lastProactiveRefreshAt: String = ""

    enum CodingKeys: String, CodingKey {
        case focus
        case updateFrequency = "update_frequency"
        case showStarters = "show_starters"
        case showUpdates = "show_updates"
        case compactCards = "compact_cards"
        case userPromptOverride = "user_prompt_override"
        case learnedPrompt = "learned_prompt"
        case pagePrompt = "page_prompt"
        case lastProactiveRefreshAt = "last_proactive_refresh_at"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        focus = (try? c.decode(String.self, forKey: .focus)) ?? "both"
        updateFrequency = (try? c.decode(String.self, forKey: .updateFrequency)) ?? "hourly"
        showStarters = (try? c.decode(Bool.self, forKey: .showStarters)) ?? true
        showUpdates = (try? c.decode(Bool.self, forKey: .showUpdates)) ?? true
        compactCards = (try? c.decode(Bool.self, forKey: .compactCards)) ?? false
        userPromptOverride = (try? c.decode(String.self, forKey: .userPromptOverride)) ?? ""
        learnedPrompt = (try? c.decode(String.self, forKey: .learnedPrompt)) ?? ""
        pagePrompt = (try? c.decode(String.self, forKey: .pagePrompt)) ?? "Prioritize actionable meetings, inbox items, and ready tools. Keep each card brief."
        lastProactiveRefreshAt = (try? c.decode(String.self, forKey: .lastProactiveRefreshAt)) ?? ""
    }
}

struct MuseIdeaQuestion: Identifiable, Codable, Equatable {
    let id: String
    let label: String
    let kind: String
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
    let style: String
    let kind: String
    let slug: String
    let prompt: String
    /// Prefilled args for `tool` actions; the curator decided them, the
    /// executor runs them as code (no chat round-trip).
    var options: [String: String]

    init(id: String, label: String, icon: String = "sparkles", style: String = "primary",
         kind: String = "chat", slug: String = "", prompt: String = "", options: [String: String] = [:]) {
        self.id = id
        self.label = label
        self.icon = icon
        self.style = style
        self.kind = kind
        self.slug = slug
        self.prompt = prompt
        self.options = options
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
        options = (try? c.decode([String: String].self, forKey: .options)) ?? [:]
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
    let audience: String
    var hearted: Bool
    let discussPrompt: String
    let configured: Bool
    let statusLabel: String
    let stepsMarkdown: String
    let questions: [MuseIdeaQuestion]
    let actions: [MuseIdeaAction]
    /// "model" on the Make a new Bot idea: show a Model picker instead of "Run with".
    let pickerMode: String
    /// Bot that published this idea (bot_ideas.json), if any.
    let authorBot: String

    var isInteractiveIdea: Bool {
        !actions.isEmpty || !stepsMarkdown.isEmpty || !questions.isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case id, icon, title, body, bullets, reason, timestamp, kind, topic, audience, hearted
        case configured, questions, actions
        case discussPrompt = "discuss_prompt"
        case statusLabel = "status_label"
        case stepsMarkdown = "steps_md"
        case pickerMode = "picker_mode"
        case authorBot = "author_bot"
    }

    init(id: String, icon: String, title: String, body: String, bullets: [String] = [],
         reason: String, timestamp: String, kind: String, topic: String, audience: String = "both",
         hearted: Bool = false, discussPrompt: String,
         configured: Bool = false, statusLabel: String = "",
         stepsMarkdown: String = "", questions: [MuseIdeaQuestion] = [],
         actions: [MuseIdeaAction] = [], pickerMode: String = "", authorBot: String = "") {
        self.id = id
        self.icon = icon
        self.title = title
        self.body = body
        self.bullets = bullets
        self.reason = reason
        self.timestamp = timestamp
        self.kind = kind
        self.topic = topic
        self.audience = audience
        self.hearted = hearted
        self.discussPrompt = discussPrompt
        self.configured = configured
        self.statusLabel = statusLabel
        self.stepsMarkdown = stepsMarkdown
        self.questions = questions
        self.actions = actions
        self.pickerMode = pickerMode
        self.authorBot = authorBot
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        icon = (try? c.decode(String.self, forKey: .icon)) ?? "💡"
        title = try c.decode(String.self, forKey: .title)
        body = (try? c.decode(String.self, forKey: .body)) ?? ""
        bullets = (try? c.decode([String].self, forKey: .bullets)) ?? []
        reason = (try? c.decode(String.self, forKey: .reason)) ?? "Surfaced from your recent workspace activity."
        timestamp = (try? c.decode(String.self, forKey: .timestamp)) ?? ""
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "feed"
        topic = (try? c.decode(String.self, forKey: .topic)) ?? kind
        audience = (try? c.decode(String.self, forKey: .audience)) ?? "both"
        hearted = (try? c.decode(Bool.self, forKey: .hearted)) ?? false
        discussPrompt = (try? c.decode(String.self, forKey: .discussPrompt)) ?? "Let's discuss \"\(title)\"."
        configured = (try? c.decode(Bool.self, forKey: .configured)) ?? false
        statusLabel = (try? c.decode(String.self, forKey: .statusLabel)) ?? ""
        stepsMarkdown = (try? c.decode(String.self, forKey: .stepsMarkdown)) ?? ""
        questions = (try? c.decode([MuseIdeaQuestion].self, forKey: .questions)) ?? []
        actions = (try? c.decode([MuseIdeaAction].self, forKey: .actions)) ?? []
        pickerMode = (try? c.decode(String.self, forKey: .pickerMode)) ?? ""
        authorBot = (try? c.decode(String.self, forKey: .authorBot)) ?? ""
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

// MARK: - Console I/O & Self-Learning Feedback Store

enum MuseConsoleIO {
    static let defaultBotKey = "ideas.defaultBotID"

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

    /// The bot with this profile name on a connected machine, if it exists.
    @MainActor static func authorBot(in store: AppStore, named name: String) -> Bot? {
        let want = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard !want.isEmpty else { return nil }
        return store.allBots.first { $0.name.lowercased() == want || $0.displayName.lowercased() == want }
    }

    @MainActor static func resolvedBot(in store: AppStore, preferredID: String) -> Bot? {
        if !preferredID.isEmpty, let match = store.allBots.first(where: { $0.id == preferredID }) {
            return match
        }
        return primaryMachineAndBot(in: store)?.1 ?? store.allBots.first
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
        await recordFeedbackBatch(machine: machine, bot: bot,
                                  items: [(id: itemID, kind: kind, topic: topic)],
                                  action: action)
    }

    /// Impression telemetry: mark feed items as seen (once per id ever, kept
    /// in defaults), batched into a single read-modify-write so a full screen
    /// of cards costs one write. Feeds the curator's rotate/double-down logic.
    static func recordSeen(machine: Machine, bot: Bot, itemIDs: [String], kind: String, topic: String) async {
        let defaults = UserDefaults.standard
        let key = "feedSeenItemIds"
        let known = Set(defaults.stringArray(forKey: key) ?? [])
        let fresh = itemIDs.filter { !known.contains($0) }
        guard !fresh.isEmpty else { return }
        await recordFeedbackBatch(machine: machine, bot: bot,
                                  items: fresh.map { (id: $0, kind: kind, topic: topic) },
                                  action: "seen")
        var updated = known.union(fresh)
        if updated.count > 1000 { updated = Set(updated.suffix(1000)) }
        defaults.set(Array(updated).sorted(), forKey: key)
    }

    private static func recordFeedbackBatch(machine: Machine, bot: Bot,
                                            items: [(id: String, kind: String, topic: String)],
                                            action: String) async {
        let path = basePath(for: bot) + "/feed_feedback.json"
        var doc = await loadFeedback(machine: machine, bot: bot)
        let now = ISO8601DateFormatter().string(from: Date())
        var hearted = Set(doc.hearted)
        var deleted = Set(doc.deleted)
        for item in items {
            switch action {
            case "heart":
                hearted.insert(item.id)
                deleted.remove(item.id)
            case "unheart":
                hearted.remove(item.id)
            case "delete":
                deleted.insert(item.id)
                hearted.remove(item.id)
            default:
                break
            }
            doc.events.append(MuseFeedbackEvent(id: item.id, kind: item.kind, topic: item.topic, action: action, ts: now))
        }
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

    /// FM curator telemetry: local ring append always; machine mirror
    /// (console/curator_events.jsonl) via the same read-modify-write
    /// whole-file transport as feed_feedback.json. Best-effort both ways:
    /// never blocks the UI, never surfaces a failure.
    @MainActor
    static func recordCuratorEvent(in store: AppStore, event: CuratorTelemetryEvent) {
        guard let line = event.jsonLine() else { return }
        CuratorTelemetry.appendLocal(line)
        guard let (machine, bot) = primaryMachineAndBot(in: store) else { return }
        let path = basePath(for: bot) + "/curator_events.jsonl"
        Task {
            var lines: [String] = []
            if let f = try? await machine.readText(path: path, profile: bot.name), !f.binary {
                lines = CuratorTelemetry.parseLines(f.text)
            }
            lines = CuratorTelemetry.trimmed(lines + [line])
            let text = lines.joined(separator: "\n") + "\n"
            try? await machine.writeText(path: path, text: text, profile: bot.name)
        }
    }

    static func loadPrefs(machine: Machine, bot: Bot) async -> IdeasPrefs? {
        let path = basePath(for: bot) + "/ideas_prefs.json"
        guard let f = try? await machine.readText(path: path, profile: bot.name),
              !f.binary,
              let data = f.text.data(using: .utf8),
              let prefs = try? JSONDecoder().decode(IdeasPrefs.self, from: data) else {
            return nil
        }
        return prefs
    }

    static func savePrefs(_ prefs: IdeasPrefs, machine: Machine, bot: Bot) async {
        let path = basePath(for: bot) + "/ideas_prefs.json"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(prefs), let text = String(data: data, encoding: .utf8) {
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

// MARK: - Unified Ideas View (Matching Bots & Chats Chrome)

struct FeedView: View {
    @Environment(AppStore.self) private var store
    @Binding var showSettings: Bool
    let menu: () -> Void
    let selectTab: (RootView.Tab) -> Void
    let capabilities: () -> Void

    @AppStorage(MuseConsoleIO.defaultBotKey) private var rememberedBotID = ""
    @AppStorage(CuratorService.settingsKey) private var aiCuration = true
    @State private var query = ""
    @State private var items: [MuseFeedItem] = []
    @State private var prefs = IdeasPrefs()
    @State private var expandedInfoIDs: Set<String> = []
    @State private var selectedIdea: MuseFeedItem?
    @State private var showPrefs = false
    @State private var loading = false
    @State private var hasLoadedOnce = false

    private static let introFallbackItems: [MuseFeedItem] = [
        MuseFeedItem(
            id: "intro:ready",
            icon: "💡",
            title: "Your Ideas stream is getting ready",
            body: "Proactive updates from your inbox and meetings will mix in here alongside ready-to-run starter ideas.",
            reason: "Every card has a (i) button so you can see why it appeared — or delete it to teach Hermes what to show less of.",
            timestamp: ISO8601DateFormatter().string(from: Date()),
            kind: "intro",
            topic: "intro",
            discussPrompt: "What are you currently monitoring behind the scenes for my Ideas page?"
        ),
    ]

    private var filteredItems: [MuseFeedItem] {
        let source = (items.isEmpty && hasLoadedOnce) ? Self.introFallbackItems : items
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return source.filter { item in
            if item.kind == "idea" && !prefs.showStarters { return false }
            if item.kind != "idea" && item.kind != "intro" && !prefs.showUpdates { return false }
            let aud = item.audience.lowercased()
            let focus = prefs.focus.lowercased()
            if focus != "both" && aud != "both" && aud != focus { return false }
            if !term.isEmpty {
                let hay = (item.title + " " + item.body + " " + item.topic).lowercased()
                if !hay.contains(term) { return false }
            }
            return true
        }
    }

    var body: some View {
        List {
            ForEach(filteredItems) { item in
                FeedPostRow(
                    item: item,
                    compact: prefs.compactCards,
                    isInfoExpanded: expandedInfoIDs.contains(item.id),
                    onOpenIdea: item.isInteractiveIdea ? { selectedIdea = item } : nil,
                    onRunIdea: item.isInteractiveIdea ? { quickRun(item) } : nil,
                    onToggleHeart: { toggleHeart(item) },
                    onDiscuss: { discuss(item) },
                    onDelete: { deleteItem(item) },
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
                .listRowInsets(EdgeInsets(top: prefs.compactCards ? 10 : 14, leading: 16, bottom: prefs.compactCards ? 10 : 14, trailing: 16))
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
        .background(Theme.background.ignoresSafeArea())
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HomeDock(query: $query, selected: .feed, placeholder: "Search ideas", selectTab: selectTab, capabilities: capabilities)
        }
        .refreshable { await load() }
        .overlay {
            if loading && !hasLoadedOnce {
                ProgressView().tint(Theme.textSecondary)
            }
        }
        .navigationTitle("Ideas")
        .navigationBarTitleDisplayMode(.large)
        .workspaceBar()
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                MenuToggle(action: menu)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showPrefs = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(Theme.textPrimary)
                }
                .accessibilityLabel("Ideas preferences")
            }
        }
        .sheet(isPresented: $showPrefs) {
            IdeasPreferencesSheet(prefs: $prefs, rememberedBotID: $rememberedBotID) { updated in
                prefs = updated
                if let (machine, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) {
                    Task {
                        await MuseConsoleIO.savePrefs(updated, machine: machine, bot: bot)
                    }
                }
            }
        }
        .sheet(item: $selectedIdea) { idea in
            IdeaDetailSheet(
                idea: idea,
                rememberedBotID: $rememberedBotID,
                onActionSignal: {
                    if let (machine, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) {
                        Task {
                            await MuseConsoleIO.recordFeedback(
                                machine: machine, bot: bot,
                                itemID: idea.id, kind: idea.kind, topic: idea.topic, action: "action"
                            )
                        }
                    }
                },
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
            if let p = snap.prefs { prefs = p }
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
        if rememberedBotID.isEmpty {
            rememberedBotID = bot.id
        }
        let console = MuseConsoleIO.basePath(for: bot)
        let fb = await MuseConsoleIO.loadFeedback(machine: machine, bot: bot)
        if let remotePrefs = await MuseConsoleIO.loadPrefs(machine: machine, bot: bot) {
            prefs = remotePrefs
        }
        let deleted = Set(fb.deleted)
        let hearted = Set(fb.hearted)

        func deliver(_ raw: [MuseFeedItem]) -> Int {
            let rendered = raw
                .filter { !deleted.contains($0.id) }
                .map { item -> MuseFeedItem in
                    var copy = item
                    if hearted.contains(copy.id) { copy.hearted = true }
                    return copy
                }
            items = rendered
            // Impression telemetry: seen-once per id, batched single write.
            if let (machine, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) {
                Task {
                    await MuseConsoleIO.recordSeen(machine: machine, bot: bot,
                                                   itemIDs: rendered.map(\.id),
                                                   kind: "feed", topic: "ideas")
                }
            }
            return rendered.count
        }

        // FM execution telemetry state (one event per render decision).
        var curatorError: String? = nil
        var curatorPccFallback: String? = nil
        var poolCount = 0
        var curateMs = 0

        // P2: on-device FM curation straight from the raw candidate pool.
        if aiCuration,
           let cf = try? await machine.readText(path: console + "/candidates.json", profile: bot.name),
           !cf.binary,
           let poolSnap = CuratorService.decodeSnapshot(cf.text) {
            CandidateCache.store(cf.text) // last good pool, for offline rendering
            poolCount = poolSnap.pool.items.count
            // Background pass already curated this exact pool -> render instantly.
            if let bgOrder = CuratorBackgroundCache.matching(
                CuratorBackgroundOrder.fingerprint(of: cf.text)) {
                let out = deliver(CuratorService.render(bgOrder.curatedOrder, cards: poolSnap.cards))
                logCuratorEvent(mode: "fm_bg", ok: true,
                                itemsIn: poolCount, itemsOut: out, ms: 0,
                                err: nil, pccFallback: nil)
                return
            }
            let curateStart = Date()
            let attempt = await CuratorService.curate(snapshot: poolSnap)
            curateMs = Int(Date().timeIntervalSince(curateStart) * 1000)
            if let order = attempt.order {
                let out = deliver(CuratorService.render(order, cards: poolSnap.cards))
                logCuratorEvent(mode: attempt.usedPCC ? "pcc" : "fm", ok: true,
                                itemsIn: poolCount, itemsOut: out, ms: curateMs,
                                err: nil, pccFallback: attempt.pccFallback)
                return
            }
            // FM unavailable/failed -> fall through to today's exact rendering.
            curatorError = attempt.error ?? "fm_unavailable"
            curatorPccFallback = attempt.pccFallback
        }

        let path = console + "/feed.json"
        guard let f = try? await machine.readText(path: path, profile: bot.name),
              !f.binary,
              let data = f.text.data(using: .utf8),
              let snap = try? JSONDecoder().decode(MuseFeedSnapshot.self, from: data) else {
            // P3-lite: relay unreachable -> curate the last good cached pool.
            if let cached = CandidateCache.load(),
               let poolSnap = CuratorService.decodeSnapshot(cached) {
                var order: CuratedOrder
                var offlineMode = "offline_cache"
                var offlineErr = curatorError
                var offlinePccFallback = curatorPccFallback
                if aiCuration {
                    let offlineStart = Date()
                    let attempt = await CuratorService.curate(snapshot: poolSnap)
                    curateMs = Int(Date().timeIntervalSince(offlineStart) * 1000)
                    if let fmOrder = attempt.order {
                        order = fmOrder
                        offlineMode = attempt.usedPCC ? "pcc" : "fm"
                        offlineErr = nil
                        offlinePccFallback = attempt.pccFallback
                    } else {
                        order = CuratorInvariants.resolve(picks: nil, pool: poolSnap.pool)
                        offlineErr = offlineErr ?? attempt.error
                        offlinePccFallback = offlinePccFallback ?? attempt.pccFallback
                    }
                } else {
                    order = CuratorInvariants.resolve(picks: nil, pool: poolSnap.pool)
                }
                let out = deliver(CuratorService.render(order, cards: poolSnap.cards))
                logCuratorEvent(mode: offlineMode, ok: true, itemsIn: poolSnap.pool.items.count,
                                itemsOut: out, ms: curateMs, err: offlineErr,
                                pccFallback: offlinePccFallback)
            }
            return
        }
        if let p = snap.prefs, prefs.pagePrompt.isEmpty {
            prefs = p
        }
        let out = deliver(snap.items)
        if aiCuration {
            // Toggle on but the FM pass did not render: server order it is.
            logCuratorEvent(mode: "fallback", ok: false, itemsIn: poolCount, itemsOut: out,
                            ms: curateMs, err: curatorError ?? "no_candidates",
                            pccFallback: curatorPccFallback)
        } else {
            logCuratorEvent(mode: "legacy", ok: true, itemsIn: 0, itemsOut: out, ms: 0, err: nil)
        }
    }

    /// Exactly one telemetry line per render decision; fire-and-forget.
    private func logCuratorEvent(mode: String, ok: Bool, itemsIn: Int, itemsOut: Int, ms: Int,
                                 err: String?, pccFallback: String? = nil) {
        let event = CuratorTelemetryEvent(
            ts: ISO8601DateFormatter().string(from: Date()),
            mode: mode, ok: ok, itemsIn: itemsIn, itemsOut: itemsOut, ms: ms,
            fmAvailable: CuratorService.onDeviceAvailable, toggle: aiCuration, err: err,
            pccFallback: pccFallback)
        MuseConsoleIO.recordCuratorEvent(in: store, event: event)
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
        guard let fallbackBot = MuseConsoleIO.resolvedBot(in: store, preferredID: rememberedBotID) else {
            showSettings = true
            return
        }
        let targetBot = MuseConsoleIO.authorBot(in: store, named: item.authorBot) ?? fallbackBot
        if item.authorBot.isEmpty { rememberedBotID = targetBot.id }
        NotificationCenter.default.post(
            name: .openHermesPrompt,
            object: nil,
            userInfo: ["bot": targetBot, "prompt": item.discussPrompt, "autoSend": false]
        )
    }

    /// One-tap execution of a card's primary action: tool actions file a
    /// deterministic tool request (code path on the agent, args the curator
    /// prefilled); chat actions route to discuss. Logs the engagement either way.
    private func quickRun(_ item: MuseFeedItem) {
        guard let a = item.actions.first else { discuss(item); return }
        if a.kind == "chat" || a.slug.isEmpty { discuss(item); return }
        guard let (machine, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) else {
            showSettings = true
            return
        }
        let reqID = "\(Int(Date().timeIntervalSince1970))-quick-\(item.id.prefix(32))"
        // Executor contract: tool args nested under "args" (spaces.run_tool).
        let payload: [String: Any] =
            ["action": "tool", "tool": a.slug, "id": reqID, "args": a.options]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }
        let path = MuseConsoleIO.basePath(for: bot) + "/requests/\(reqID).json"
        Task {
            try? await machine.writeText(path: path, text: text, profile: bot.name)
            await MuseConsoleIO.recordFeedback(
                machine: machine, bot: bot,
                itemID: item.id, kind: item.kind, topic: item.topic, action: "action"
            )
            await MainActor.run { Haptics.success() }
        }
    }
}

// MARK: - Unified Card Row (Muse Format + Delete inside (i))

private struct FeedPostRow: View {
    let item: MuseFeedItem
    let compact: Bool
    let isInfoExpanded: Bool
    let onOpenIdea: (() -> Void)?
    let onRunIdea: (() -> Void)?
    let onToggleHeart: () -> Void
    let onDiscuss: () -> Void
    let onDelete: () -> Void
    let onToggleInfo: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text(item.icon)
                .font(.system(size: compact ? 26 : 32))
                .frame(width: compact ? 34 : 40, alignment: .top)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: compact ? 5 : 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.title)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if !item.authorBot.isEmpty && item.statusLabel.isEmpty {
                        Text(item.authorBot)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Theme.textPrimary.opacity(0.1), in: Capsule())
                    }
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
                        .lineLimit(compact ? 2 : nil)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !compact && !item.bullets.isEmpty {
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
                    Button {
                        if let onRunIdea { onRunIdea() } else { onOpenIdea() }
                    } label: {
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
                    VStack(alignment: .leading, spacing: 8) {
                        Divider()
                            .padding(.vertical, 2)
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

// MARK: - Ideas Preferences Sheet (Focus, Frequency, Default Bot, Concise Prompt)

private struct IdeasPreferencesSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @Binding var prefs: IdeasPrefs
    @Binding var rememberedBotID: String
    let onSave: (IdeasPrefs) -> Void

    @State private var draft: IdeasPrefs
    @State private var promptDraft: String

    private static let frequencies: [(id: String, label: String)] = [
        ("hourly", "Hourly"),
        ("few_times_a_day", "Few times a day"),
        ("daily", "Daily"),
        ("weekly", "Weekly"),
        ("never", "Never"),
    ]

    init(prefs: Binding<IdeasPrefs>, rememberedBotID: Binding<String>, onSave: @escaping (IdeasPrefs) -> Void) {
        _prefs = prefs
        _rememberedBotID = rememberedBotID
        self.onSave = onSave
        _draft = State(initialValue: prefs.wrappedValue)
        _promptDraft = State(initialValue: prefs.wrappedValue.pagePrompt)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Focus") {
                    Picker("Focus", selection: $draft.focus) {
                        Text("Both").tag("both")
                        Text("Work").tag("work")
                        Text("Personal").tag("personal")
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                }

                Section("Updates") {
                    Picker("Update frequency", selection: $draft.updateFrequency) {
                        ForEach(Self.frequencies, id: \.id) { f in
                            Text(f.label).tag(f.id)
                        }
                    }

                    if !store.allBots.isEmpty {
                        Picker("Default bot", selection: $rememberedBotID) {
                            ForEach(store.allBots) { bot in
                                Text(bot.displayName).tag(bot.id)
                            }
                        }
                    }
                }

                Section("Display") {
                    Toggle("Show starter ideas", isOn: $draft.showStarters)
                        .tint(Theme.success)
                    Toggle("Show live updates", isOn: $draft.showUpdates)
                        .tint(Theme.success)
                    Toggle("Compact cards", isOn: $draft.compactCards)
                        .tint(Theme.success)
                }

                Section {
                    TextEditor(text: $promptDraft)
                        .font(.subheadline)
                        .frame(minHeight: 72)
                        .onChange(of: promptDraft) { _, val in
                            if val.count > 240 {
                                promptDraft = String(val.prefix(240))
                            }
                        }
                    HStack {
                        Text("\(promptDraft.count)/240")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                        Spacer()
                        Button("Reset to auto-learned") {
                            draft.userPromptOverride = ""
                            promptDraft = draft.learnedPrompt.isEmpty
                                ? "Prioritize actionable meetings, inbox items, and ready tools. Keep each card brief."
                                : draft.learnedPrompt
                        }
                        .font(.caption)
                    }
                } header: {
                    Text("Page prompt")
                } footer: {
                    Text("Hermes updates this concisely as you heart, discuss, or delete cards.")
                }
            }
            .navigationTitle("Ideas settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        let trimmed = promptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed != draft.learnedPrompt && !trimmed.isEmpty {
                            draft.userPromptOverride = trimmed
                            draft.pagePrompt = trimmed
                        } else if trimmed.isEmpty {
                            draft.userPromptOverride = ""
                            draft.pagePrompt = draft.learnedPrompt
                        }
                        onSave(draft)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}

// MARK: - Interactive Idea Detail Sheet (Bot Picker, Steps Markdown, Questions, Actions)

private struct IdeaDetailSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    let idea: MuseFeedItem
    @Binding var rememberedBotID: String
    let onActionSignal: () -> Void
    let onDismissIdea: () -> Void
    let onOpenSettings: () -> Void
    let onRefresh: () -> Void

    @State private var steps: [MuseIdeaStep]
    @State private var answers: [String: String]
    @State private var selectedBotID: String
    @State private var busyActionID: String?
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var modelChoices: [String] = []
    @State private var selectedModel = ""
    @State private var defaultModel = ""

    private var usesModelPicker: Bool {
        idea.pickerMode == "model" || idea.id == "starter:bot" || idea.id == "starter-new-bot"
    }

    init(idea: MuseFeedItem, rememberedBotID: Binding<String>,
         onActionSignal: @escaping () -> Void,
         onDismissIdea: @escaping () -> Void,
         onOpenSettings: @escaping () -> Void, onRefresh: @escaping () -> Void) {
        self.idea = idea
        _rememberedBotID = rememberedBotID
        self.onActionSignal = onActionSignal
        self.onDismissIdea = onDismissIdea
        self.onOpenSettings = onOpenSettings
        self.onRefresh = onRefresh
        _steps = State(initialValue: MuseIdeaStep.parse(idea.stepsMarkdown))
        _selectedBotID = State(initialValue: rememberedBotID.wrappedValue)
        var initialAnswers: [String: String] = [:]
        for q in idea.questions {
            initialAnswers[q.id] = q.defaultValue
        }
        _answers = State(initialValue: initialAnswers)
    }

    private var activeBot: Bot? {
        MuseConsoleIO.resolvedBot(in: store, preferredID: selectedBotID)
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

                    // Make a new Bot: pick the model (default pre-selected), not a bot.
                    if usesModelPicker {
                        HStack {
                            Label("Model", systemImage: "cpu")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.textSecondary)
                            Spacer()
                            if modelChoices.isEmpty {
                                Text(selectedModel.isEmpty ? "Default" : selectedModel)
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                            } else {
                                Picker("Model", selection: $selectedModel) {
                                    ForEach(modelChoices, id: \.self) { m in
                                        Text(m == defaultModel ? "\(m) (default)" : m).tag(m)
                                    }
                                }
                                .pickerStyle(.menu)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    // Remembered Bot Picker
                    if !usesModelPicker && !store.allBots.isEmpty {
                        HStack {
                            Label("Run with", systemImage: "person.circle")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Picker("Bot", selection: $selectedBotID) {
                                ForEach(store.allBots) { bot in
                                    Text(bot.displayName).tag(bot.id)
                                }
                            }
                            .pickerStyle(.menu)
                            .onChange(of: selectedBotID) { _, newID in
                                if !newID.isEmpty { rememberedBotID = newID }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
            .onAppear {
                if selectedBotID.isEmpty, let b = activeBot {
                    selectedBotID = b.id
                }
            }
            .task {
                if usesModelPicker { await loadModels() }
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

    private func loadModels() async {
        guard let (machine, bot) = MuseConsoleIO.primaryMachineAndBot(in: store) else { return }
        let fallback = bot.model ?? ""
        if let cat = try? await machine.modelCatalog() {
            defaultModel = cat.currentModel.isEmpty ? fallback : cat.currentModel
            var seen = Set<String>()
            var list: [String] = []
            for p in cat.providers where p.authenticated {
                for m in p.models where !seen.contains(m) {
                    seen.insert(m)
                    list.append(m)
                }
            }
            if !defaultModel.isEmpty && !seen.contains(defaultModel) { list.insert(defaultModel, at: 0) }
            modelChoices = list
        } else if let providers = try? await machine.modelOptions(for: bot) {
            defaultModel = fallback
            modelChoices = Array(Set(providers.flatMap(\.models))).sorted()
        } else {
            defaultModel = fallback
        }
        if selectedModel.isEmpty { selectedModel = defaultModel }
    }

    /// Dispatch bot: new-bot design always goes through the default Hermes bot;
    /// bot-published ideas go to their author when it exists; others use "Run with".
    private var dispatchBot: Bot? {
        if usesModelPicker {
            return MuseConsoleIO.primaryMachineAndBot(in: store)?.1 ?? activeBot
        }
        if !idea.authorBot.isEmpty, let b = MuseConsoleIO.authorBot(in: store, named: idea.authorBot) {
            return b
        }
        return activeBot
    }

    private func runAction(_ action: MuseIdeaAction) {
        errorMessage = nil
        statusMessage = nil
        if !usesModelPicker && idea.authorBot.isEmpty, let b = activeBot {
            rememberedBotID = b.id
        }
        onActionSignal()

        switch action.kind {
        case "open_settings":
            onOpenSettings()
        case "connect_gmail":
            Task { await runGmailOAuth(actionID: action.id) }
        case "console_action", "tool":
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
        let args = action.kind == "tool"
            ? (action.options.isEmpty ? answers : action.options)
            : answers
        // Executor contract: tool args nested under "args"; run-action nests too.
        let payload: [String: Any] = action.kind == "tool"
            ? ["action": "tool", "tool": action.slug, "id": reqID, "args": args]
            : ["action": "run-action", "slug": action.slug, "options": args]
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
        guard let bot = dispatchBot else {
            onOpenSettings()
            return
        }
        if !usesModelPicker && idea.authorBot.isEmpty { rememberedBotID = bot.id }
        var lines: [String] = [action.prompt.isEmpty ? idea.discussPrompt : action.prompt]
        for q in idea.questions {
            var val = (answers[q.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if usesModelPicker && q.id == "bot_suggestion" && val == "Custom" { continue }
            if !val.isEmpty {
                lines.append("- \(q.label): \(val)")
            }
        }
        if usesModelPicker && !selectedModel.isEmpty {
            lines.append("- Model: \(selectedModel)\(selectedModel == defaultModel ? " (default)" : "")")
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

