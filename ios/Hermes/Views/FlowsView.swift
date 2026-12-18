import Observation
import SwiftUI

// MARK: - Model

/// Local mirror of the console snapshot the engine writes
/// (`~/.hermes/gmail-workflows-data/console/flows.json`). The app never edits
/// flows.json: every change is a small request file dropped in
/// `console/requests/`, applied by the engine on its next run. After sending a
/// request the snapshot is simply re-read.
@MainActor
@Observable
final class FlowsModel {
    struct LastRun: Equatable {
        var status: String?
        var updated: String?
        var stepsDone: Int
    }

    struct Flow: Identifiable, Equatable {
        let id: String
        let name: String
        let enabled: Bool
        let watch: String?
        let reply: String?
        let steps: [String]
        var bot: String?
        /// The raw `steps` JSON from the snapshot (kept for the edit-mode JSON editor).
        let stepsJSON: String
        var lastRun: LastRun?
    }

    struct PendingRule: Identifiable, Equatable {
        let slug: String
        let name: String?
        let from: String?
        let proposedAt: String?
        let steps: [String]
        var id: String { slug }
    }

    /// One line of `state/runs.jsonl`, filtered to one flow.
    struct RunLine: Identifiable, Equatable {
        let n: Int
        let ts: String
        let actions: [String]
        let outcome: String
        let detail: String?
        var id: String { String(n) }
    }

    /// One meeting draft from `state/meetings.json`, keyed by source message id.
    struct Meeting: Identifiable, Equatable {
        let id: String
        let title: String
        let status: String
        let start: String?
        let attendees: [String]
        let location: String?
        let timeblob: String?
    }

    /// Latest engine run that touched a meeting, by meeting (source-message) id.
    struct MeetingRun: Equatable {
        let ts: String
        let outcome: String
    }

    /// One reusable prompt-action, from the snapshot's `actions` list.
    struct ActionItem: Identifiable, Equatable {
        let slug: String
        let name: String
        let status: String
        let lastRun: String?
        let confirmDelete: Bool
        var id: String { slug }
    }

    /// One question a run asked (`## Questions`), with the saved answer if any.
    struct ActionQuestion: Identifiable, Equatable {
        let id: String
        let question: String
        let answer: String?
    }

    /// The `## Prompt / Questions / Answers / Runs` of one action md.
    struct ActionDetail: Equatable {
        var prompt: String
        var questions: [ActionQuestion]
        var runs: [String]
    }

    /// One direct child of the agent's data dir, from `console/storage.json`.
    struct StorageEntry: Identifiable, Equatable {
        let name: String
        let bytes: Int
        let files: Int
        var id: String { name }
    }

    /// Data-dir totals plus the filesystem they live on (`df`-style).
    struct StorageInfo: Equatable {
        var totalBytes: Int
        var entries: [StorageEntry]
        var usedBytes: Int
        var freeBytes: Int
        var generated: String?
    }

    private(set) var actions: [ActionItem] = []
    private(set) var storage: StorageInfo?
    private(set) var flows: [Flow] = []
    private(set) var pending: [PendingRule] = []
    private(set) var meetings: [Meeting] = []
    /// meeting id -> last engine run that named it
    private(set) var meetingRuns: [String: MeetingRun] = [:]
    private(set) var generated: String?
    private(set) var loading = false
    private(set) var error: String?
    /// A snapshot has been read at least once (the console has content to show).
    private(set) var loadedOnce = false

    /// Toggles tapped but not yet reflected in a snapshot (the engine applies
    /// requests on its next run); kept until the snapshot agrees.
    var toggleIntent: [String: Bool] = [:]

    // The machine and paths the snapshot came from; requests go to the same place.
    private(set) var machine: Machine?
    private(set) var profile = "default"
    private(set) var baseDir = "~/.hermes"
    private var lastGoodMachine: Machine?

    static func consoleDir(_ base: String) -> String { base + "/gmail-workflows-data/console" }
    static func snapshotPath(_ base: String) -> String { consoleDir(base) + "/flows.json" }
    static func runsPath(_ base: String) -> String { base + "/gmail-workflows-data/state/runs.jsonl" }
    static func meetingsPath(_ base: String) -> String { base + "/gmail-workflows-data/state/meetings.json" }
    static func storagePath(_ base: String) -> String { consoleDir(base) + "/storage.json" }
    static func actionPath(_ base: String, slug: String) -> String { base + "/actions/\(slug).md" }

    /// Read the snapshot from the first signed-in machine that has one. The
    /// machine that answered last time is tried first.
    func load(machines: [Machine]) async {
        loading = true
        defer { loading = false }
        var candidates: [(Machine, String, String)] = []
        for m in machines where m.isSignedIn {
            let bot = m.bots.first(where: { $0.isDefault }) ?? m.bots.first
            let base = (bot?.path.isEmpty ?? true) ? "~/.hermes" : bot!.path
            candidates.append((m, bot?.name ?? "default", base))
        }
        if let prev = lastGoodMachine, let i = candidates.firstIndex(where: { $0.0 === prev }) {
            candidates.insert(candidates.remove(at: i), at: 0)
        }
        var lastError: String?
        for (m, profile, base) in candidates {
            do {
                let file = try await m.readText(path: Self.snapshotPath(base), profile: profile)
                guard !file.binary, let parsed = Self.parse(file.text) else {
                    lastError = "The automation snapshot on \(m.label) could not be read."
                    continue
                }
                // Keep a toggle intent only where the snapshot doesn't reflect it yet.
                toggleIntent = toggleIntent.filter { id, on in
                    parsed.flows.first(where: { $0.id == id })?.enabled != on
                }
                flows = parsed.flows
                pending = parsed.pending
                actions = parsed.actions
                generated = parsed.generated
                machine = m
                self.profile = profile
                self.baseDir = base
                lastGoodMachine = m
                self.error = nil
                loadedOnce = true
                await loadMeetings(machine: m, profile: profile, base: base)
                await loadStorage(machine: m, profile: profile, base: base)
                return
            } catch {
                lastError = error.localizedDescription
            }
        }
        if let e = lastError { self.error = e }
        if !loadedOnce {
            flows = []
            pending = []
            actions = []
            storage = nil
            meetings = []
            meetingRuns = [:]
            generated = nil
            if self.error == nil { self.error = "No connected machine has the mail automations." }
        }
    }

    /// Best-effort read of the engine's meeting state plus the run log lines
    /// that tie runs to meetings. A missing file just means no meetings yet.
    private func loadMeetings(machine m: Machine, profile: String, base: String) async {
        meetings = []
        meetingRuns = [:]
        do {
            let file = try await m.readText(path: Self.meetingsPath(base), profile: profile)
            let doc = (try? JSONSerialization.jsonObject(with: Data(file.text.utf8))) as? [String: Any]
            guard !file.binary, let doc,
                  let dict = doc["meetings"] as? [String: Any] else { return }
            meetings = dict.compactMap { (id: String, any: Any) -> Meeting? in
                guard let e = any as? [String: Any], let title = e["title"] as? String else { return nil }
                return Meeting(id: id,
                               title: title,
                               status: e["status"] as? String ?? "draft",
                               start: e["start"] as? String,
                               attendees: (e["attendees"] as? [Any])?.compactMap { $0 as? String } ?? [],
                               location: e["location"] as? String,
                               timeblob: e["timeblob"] as? String)
            }
            .sorted { Self.date($0.start) ?? .distantFuture < Self.date($1.start) ?? .distantFuture }
        } catch {
            return
        }
        // Tie runs to meetings: a `meeting` run whose trigger message is the
        // meeting's source message, or whose actions name it (draft-created:<id>).
        do {
            let file = try await m.readText(path: Self.runsPath(base), profile: profile)
            guard !file.binary else { return }
            for line in file.text.split(separator: "\n").reversed() {
                guard let d = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      d["workflow"] as? String == "meeting" else { continue }
                let triggers = (d["trigger_message_ids"] as? [Any])?.compactMap { $0 as? String } ?? []
                let actions = (d["actions"] as? [Any])?.compactMap { $0 as? String } ?? []
                let run = MeetingRun(ts: d["ts"] as? String ?? "",
                                     outcome: d["outcome"] as? String ?? "")
                for id in triggers where meetings.contains(where: { $0.id == id }) {
                    if meetingRuns[id] == nil { meetingRuns[id] = run }
                }
                for a in actions {
                    for id in meetings.map({ $0.id }) where a.contains(id) {
                        if meetingRuns[id] == nil { meetingRuns[id] = run }
                    }
                }
            }
        } catch {
            // run log unavailable; the list still stands without run ties
        }
    }

    /// Best-effort read of `console/storage.json`, rewritten beside the
    /// snapshot on every engine cycle. A missing file just means no row.
    private func loadStorage(machine m: Machine, profile: String, base: String) async {
        storage = nil
        guard let file = try? await m.readText(path: Self.storagePath(base), profile: profile),
              !file.binary,
              let doc = try? JSONSerialization.jsonObject(with: Data(file.text.utf8)) as? [String: Any]
        else { return }
        let entries: [StorageEntry] = ((doc["entries"] as? [[String: Any]]) ?? []).compactMap { e in
            guard let name = e["name"] as? String else { return nil }
            return StorageEntry(name: name,
                                bytes: e["bytes"] as? Int ?? 0,
                                files: e["files"] as? Int ?? 0)
        }
        let fs = doc["fs"] as? [String: Any]
        storage = StorageInfo(totalBytes: doc["total_bytes"] as? Int ?? 0,
                              entries: entries,
                              usedBytes: fs?["used_bytes"] as? Int ?? 0,
                              freeBytes: fs?["free_bytes"] as? Int ?? 0,
                              generated: doc["generated"] as? String)
    }

    /// Fetch and parse one action md (`~/.hermes/actions/<slug>.md`):
    /// its Prompt, the Questions a run raised with saved Answers, and the run log.
    func actionDetail(slug: String) async -> ActionDetail? {
        guard let m = machine,
              let file = try? await m.readText(path: Self.actionPath(baseDir, slug: slug), profile: profile),
              !file.binary else { return nil }
        return Self.parseActionDetail(file.text)
    }

    /// Split a markdown doc on its `## ` headings.
    static func actionSections(_ text: String) -> [String: [String]] {
        var out: [String: [String]] = [:]
        var cur: String?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("## ") {
                let head = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                cur = head.isEmpty ? nil : head
                if let c = cur, out[c] == nil { out[c] = [] }
                continue
            }
            if let c = cur { out[c]?.append(line) }
        }
        return out
    }

    /// The `- id: text` lines of one section.
    static func pairs(_ lines: [String]) -> [(id: String, text: String)] {
        guard let re = try? NSRegularExpression(pattern: "^-\\s+([A-Za-z0-9_+-]+)\\s*:\\s*(.*)$") else { return [] }
        return lines.compactMap { ln in
            let ns = ln as NSString
            guard let m = re.firstMatch(in: ln, range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges >= 3 else { return nil }
            return (ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces),
                    ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces))
        }
    }

    static func parseActionDetail(_ text: String) -> ActionDetail? {
        let sec = actionSections(text)
        guard sec["Prompt"] != nil || sec["Questions"] != nil || sec["Runs"] != nil else { return nil }
        let answers = Dictionary(pairs(sec["Answers"] ?? []).map { ($0.id, $0.text) },
                                 uniquingKeysWith: { _, new in new })
        let questions = pairs(sec["Questions"] ?? []).map {
            ActionQuestion(id: $0.id, question: $0.text, answer: answers[$0.id])
        }
        let runs = (sec["Runs"] ?? [])
            .map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : $0 }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let prompt = (sec["Prompt"] ?? []).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ActionDetail(prompt: prompt, questions: questions, runs: runs)
    }

    /// Human-readable bytes, one formatter everywhere.
    static func bytes(_ n: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }

    func effectiveEnabled(_ flow: Flow) -> Bool { toggleIntent[flow.id] ?? flow.enabled }

    /// Optimistic toggle: remember the intent, send the request, re-read.
    func pressToggle(_ flow: Flow, to on: Bool, machines: [Machine]) {
        toggleIntent[flow.id] = on
        Task {
            if await send(["action": "toggle", "flow": flow.id, "enabled": on]) {
                await load(machines: machines)
            } else {
                toggleIntent[flow.id] = nil
            }
        }
    }

    /// Flow edits are applied by Hermes in chat (console flow-update requests);
    /// the app only sends toggles and approvals and re-reads the snapshot.

    /// Write one request file into `console/requests/`; the engine takes it from there.
    @discardableResult
    func send(_ payload: [String: Any]) async -> Bool {
        guard let m = machine else {
            error = "No machine connected."
            return false
        }
        let path = Self.consoleDir(baseDir) + "/requests/" + Self.requestName()
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            try await m.writeText(path: path, text: String(decoding: data, as: UTF8.self), profile: profile)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    static func requestName() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        return "r" + fmt.string(from: Date()) + "-" + String(Int.random(in: 100...999)) + ".json"
    }

    /// The last runs of one flow, newest first, from `state/runs.jsonl`.
    func runLog(flowID: String, flowName: String?) async -> [RunLine] {
        guard let m = machine else { return [] }
        do {
            let file = try await m.readText(path: Self.runsPath(baseDir), profile: profile)
            guard !file.binary else { return [] }
            var out: [RunLine] = []
            for (n, line) in file.text.split(separator: "\n").enumerated() {
                guard let d = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                let wf = d["workflow"] as? String ?? ""
                guard wf == flowID || wf == flowName else { continue }
                out.append(RunLine(n: n,
                                   ts: d["ts"] as? String ?? "",
                                   actions: (d["actions"] as? [Any])?.compactMap { $0 as? String } ?? [],
                                   outcome: d["outcome"] as? String ?? "",
                                   detail: d["detail"] as? String))
            }
            return Array(out.suffix(20).reversed())
        } catch {
            return []
        }
    }

    /// Tolerant parse: `pending` is a list in today's snapshot, a dict in older ones.
    static func parse(_ text: String) -> (flows: [Flow], pending: [PendingRule], actions: [ActionItem], generated: String?)? {
        guard let doc = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
        let flows: [Flow] = ((doc["flows"] as? [[String: Any]]) ?? []).compactMap { f in
            guard let id = f["id"] as? String else { return nil }
            let lr = f["last_run"] as? [String: Any]
            return Flow(id: id,
                        name: f["name"] as? String ?? id,
                        enabled: f["enabled"] as? Bool ?? true,
                        watch: f["watch_mailbox"] as? String,
                        reply: f["reply_mailbox"] as? String,
                        steps: (f["steps"] as? [Any])?.compactMap { $0 as? String } ?? [],
                        bot: f["bot"] as? String,
                        stepsJSON: (f["steps"] as? [Any])
                            .flatMap { try? String(data: JSONSerialization.data(withJSONObject: $0), encoding: .utf8) } ?? "[]",
                        lastRun: lr.map {
                            LastRun(status: $0["status"] as? String,
                                    updated: $0["updated"] as? String,
                                    stepsDone: ($0["steps_done"] as? [Any])?.count ?? 0)
                        })
        }
        var pending: [PendingRule] = []
        switch doc["pending"] {
        case let list as [[String: Any]]:
            pending = list.compactMap { pendingRule($0) }
        case let outer as [String: Any]:
            let inner = (outer["pending"] as? [String: Any]) ?? outer
            pending = inner.sorted { $0.key < $1.key }.compactMap { slug, entry in
                guard let e = entry as? [String: Any] else { return nil }
                return pendingRule(e, slug: slug)
            }
        default:
            break
        }
        let actions: [ActionItem] = ((doc["actions"] as? [[String: Any]]) ?? []).compactMap { a in
            guard let slug = a["slug"] as? String, !slug.isEmpty else { return nil }
            return ActionItem(slug: slug,
                              name: (a["name"] as? String) ?? slug,
                              status: a["status"] as? String ?? "idle",
                              lastRun: a["last_run"] as? String,
                              confirmDelete: a["confirm_delete"] as? Bool ?? false)
        }
        return (flows, pending, actions, doc["generated"] as? String)
    }

    private static func pendingRule(_ e: [String: Any], slug: String? = nil) -> PendingRule? {
        let s = slug ?? (e["slug"] as? String) ?? ""
        guard !s.isEmpty else { return nil }
        return PendingRule(slug: s,
                           name: e["name"] as? String,
                           from: e["from"] as? String,
                           proposedAt: e["proposed_at"] as? String,
                           steps: (e["steps"] as? [Any])?.compactMap { $0 as? String } ?? [])
    }

    static func date(_ iso: String?) -> Date? {
        guard let iso, !iso.isEmpty else { return nil }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        if let d = fmt.date(from: iso) { return d }
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.date(from: iso)
    }
}

// MARK: - List (the tab)

/// Dismiss the keyboard from anywhere (tap Done on the keyboard bar).
func hideKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

/// The Flows tab: the mail automations that run on the agent's machine. Read the
/// snapshot, toggle flows, approve or reject pending rules, describe a change.
struct FlowsView: View {
    let menu: () -> Void
    /// Opens Settings (used by the empty state's mailbox onboarding).
    var openSettings: (() -> Void)? = nil
    @Environment(AppStore.self) private var store
    @Environment(\.openChatRoute) private var openRoute
    @State private var model = FlowsModel()
    @State private var describeText = ""
    @State private var busySlug: String?

    /// The bot edit/create chats are addressed to (the machine's default).
    private var defaultBot: Bot? {
        let signedIn = store.machines.first(where: { $0.isSignedIn })
        return signedIn?.pulseDefault ?? signedIn?.bots.first
    }

    var body: some View {
        List {
            if model.loadedOnce {
                flowsSection
                if !model.pending.isEmpty { pendingSection }
                if !model.actions.isEmpty { actionsSection }
                meetingsSection
                if model.storage != nil { storageSection }
                describeSection
            } else if !model.loading {
                emptySection
            }
            if let e = model.error {
                Text(e).font(.footnote).foregroundStyle(Theme.danger)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
        }
        .listRowBackground(Theme.surface)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("Flows")
        .navigationBarTitleDisplayMode(.large)
        .workspaceBar()
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { MenuToggle(action:menu) }
            ToolbarItem(placement: .topBarTrailing) {
                Button { newFlowWithHermes() } label: {
                    Image(systemName: "plus").foregroundStyle(Theme.textPrimary)
                }
                .accessibilityLabel("New flow with Hermes")
                .disabled(defaultBot == nil)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { hideKeyboard() }
            }
        }
        .refreshable { await model.load(machines: store.machines) }
        .onAppear { Task { await model.load(machines: store.machines) } }
        .overlay { if model.loading && !model.loadedOnce { ProgressView().tint(Theme.textSecondary) } }
    }

    private var flowsSection: some View {
        Section {
            if model.flows.isEmpty {
                Text("No flows yet. Connect a companion Gmail in Settings > Mailboxes, forward mail to it, or tap + to create one.")
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
            }
            ForEach(model.flows) { flow in
                NavigationLink {
                    FlowDetailView(model: model, flowID: flow.id)
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(flow.name).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                            Text(lastRunLine(flow)).font(.caption).foregroundStyle(Theme.textSecondary)
                        }
                        Spacer(minLength: 8)
                        Toggle("", isOn: toggleBinding(flow)).labelsHidden().fixedSize()
                            .accessibilityLabel("Toggle \(flow.name)")
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("Flows")
        }
    }

    private func toggleBinding(_ flow: FlowsModel.Flow) -> Binding<Bool> {
        Binding(
            get: { model.effectiveEnabled(flow) },
            set: { on in
                guard on != model.effectiveEnabled(flow) else { return }
                Haptics.tap()
                model.pressToggle(flow, to: on, machines: store.machines)
            }
        )
    }

    /// "+" hands flow creation to Hermes in chat - the same handoff the
    /// Edit button uses, with a creation brief instead of an edit one.
    private func newFlowWithHermes() {
        guard let bot = defaultBot else { return }
        let prompt = """
        Create a new mail flow for me. A flow watches a mailbox, matches messages, and runs steps - ask what this one should watch and do, one question at a time; keep replies under 3 lines. Confirm the watch and reply mailboxes with me before writing anything. Apply the finished flow with a console flow-update request, confirm it in one line, and end with a line "Done editing" followed by the flow's final config as one line of JSON.
        """
        openChat(prompt, bot: bot)
    }

    /// Shared chat handoff: open the bot's chat with `prompt` pre-filled in the
    /// composer (same pattern as the Pulse hub handoff) - the user just sends it.
    private func openChat(_ prompt: String, bot: Bot) {
        store.openBotChat(bot)
        if let c = store.chat, c.bot.id == bot.id {
            c.draft += (c.draft.isEmpty ? "" : "\n") + prompt
        }
        openRoute(.bot(bot))
    }

    private var pendingSection: some View {
        Section {
            ForEach(model.pending) { p in
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name ?? p.slug).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        Text(pendingSubtitle(p)).font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                    HStack(spacing: 10) {
                        requestButton("Approve", icon: "checkmark", tint: Theme.success, key: p.slug) {
                            ["action": "approve", "slug": p.slug]
                        }
                        requestButton("Reject", icon: "xmark", tint: Theme.textSecondary, key: p.slug) {
                            ["action": "reject", "slug": p.slug]
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Pending rules")
        } footer: {
            Text("Rule proposals waiting to be armed. Approving adds the flow; rejecting discards it.")
        }
    }

    /// Reusable prompt-actions (`~/.hermes/actions/<slug>.md`): open one to run
    /// it, answer the questions a run raised, or read its history. Runs are
    /// console requests, applied by the engine on its next cycle.
    private var actionsSection: some View {
        Section {
            ForEach(model.actions) { a in
                NavigationLink {
                    ActionDetailView(model: model, slug: a.slug)
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(a.name).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                            Text(actionSubtitle(a)).font(.caption).foregroundStyle(Theme.textSecondary)
                        }
                        Spacer(minLength: 8)
                        Circle().fill(actionTint(a.status)).frame(width: 8, height: 8)
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("Actions")
        } footer: {
            Text("Jobs the agent runs on the machine, one prompt each. It asks here when a run needs a decision; nothing is deleted unless the run was confirmed.")
        }
    }

    /// Compact storage breakdown, exactly what the engine measures on disk
    /// (`console/storage.json`, cross-checked against df/du in its tests).
    private var storageSection: some View {
        Section {
            if let s = model.storage {
                LabeledContent("Mail data", value: FlowsModel.bytes(s.totalBytes))
                LabeledContent("Disk", value: "\(FlowsModel.bytes(s.usedBytes)) used · \(FlowsModel.bytes(s.freeBytes)) free")
                ForEach(s.entries.prefix(4)) { e in
                    HStack {
                        Text(e.name).font(.footnote).foregroundStyle(Theme.textPrimary)
                        Spacer()
                        Text("\(FlowsModel.bytes(e.bytes)) · \(e.files) file\(e.files == 1 ? "" : "s")")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
        } header: {
            Text("Storage")
        } footer: {
            Text("What the mail automation keeps on the machine, biggest items first. Refreshed every engine cycle; nothing is removed automatically.")
        }
    }

    private func actionTint(_ status: String) -> Color {
        switch status {
        case "done": return Theme.success
        case "needs-answers": return Theme.warning
        case "error": return Theme.danger
        case "queued", "running": return Theme.textPrimary
        default: return Theme.textTertiary
        }
    }

    private func actionSubtitle(_ a: FlowsModel.ActionItem) -> String {
        var parts = [a.status]
        if let d = FlowsModel.date(a.lastRun) {
            parts.append(d.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
        } else if let r = a.lastRun, !r.isEmpty, r != "-" {
            parts.append(r)
        }
        return parts.joined(separator: " · ")
    }

    /// Meetings the engine saw in the mail, read-only: drafts and approved
    /// events, split into upcoming / unscheduled / past, each tied to the last
    /// engine run that touched it.
    private var meetingsSection: some View {
        Section {
            if model.meetings.isEmpty {
                Text("No meetings seen in the mail yet.")
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
            } else {
                let now = Date()
                let upcoming = model.meetings.filter { m in
                    guard let d = FlowsModel.date(m.start) else { return false }
                    return d >= now
                }
                let unscheduled = model.meetings.filter { FlowsModel.date($0.start) == nil }
                let past = model.meetings.filter {
                    guard let d = FlowsModel.date($0.start) else { return false }
                    return d < now
                }
                if !upcoming.isEmpty {
                    ForEach(upcoming) { meetingRow($0) }
                }
                if !unscheduled.isEmpty {
                    Text("Unscheduled").font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.top, 4)
                    ForEach(unscheduled) { meetingRow($0) }
                }
                if !past.isEmpty {
                    Text("Past").font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.top, 4)
                    ForEach(past.reversed()) { meetingRow($0) }
                }
            }
        } header: {
            Text("Meetings")
        } footer: {
            Text("Invitations and events the agent saw in the mailbox. Nothing is created until a meeting is approved.")
        }
    }

    private func meetingRow(_ m: FlowsModel.Meeting) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle().fill(meetingTint(m.status)).frame(width: 7, height: 7)
                Text(m.title).font(.body).foregroundStyle(Theme.textPrimary).lineLimit(1)
            }
            Text(meetingSubtitle(m)).font(.caption).foregroundStyle(Theme.textSecondary)
            if let run = model.meetingRuns[m.id] {
                Text("Last run \(meetingRunLine(run))").font(.caption2).foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(.vertical, 2)
    }

    private func meetingTint(_ status: String) -> Color {
        switch status {
        case "approved": return Theme.success
        case "draft": return Theme.warning
        default: return Theme.textTertiary
        }
    }

    private func meetingSubtitle(_ m: FlowsModel.Meeting) -> String {
        var parts: [String] = []
        if let d = FlowsModel.date(m.start) {
            parts.append(d.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
        } else if let t = m.timeblob, !t.isEmpty {
            parts.append(t)
        } else {
            parts.append("Time not parsed yet")
        }
        if !m.attendees.isEmpty { parts.append("\(m.attendees.count) attendee\(m.attendees.count == 1 ? "" : "s")") }
        parts.append(m.status)
        return parts.joined(separator: " · ")
    }

    private func meetingRunLine(_ r: FlowsModel.MeetingRun) -> String {
        var parts: [String] = []
        if let d = FlowsModel.date(r.ts) {
            parts.append(d.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
        }
        if !r.outcome.isEmpty { parts.append(r.outcome) }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    private func requestButton(_ title: String, icon: String, tint: Color, key: String,
                               payload: @escaping () -> [String: Any]) -> some View {
        Button {
            guard busySlug == nil else { return }
            busySlug = key
            Task {
                if await model.send(payload()) { await model.load(machines: store.machines) }
                busySlug = nil
            }
        } label: {
            HStack(spacing: 5) {
                if busySlug == key {
                    ProgressView().tint(tint)
                } else {
                    Image(systemName: icon)
                }
                Text(title)
            }
            .font(.footnote.weight(.semibold)).foregroundStyle(tint)
            .frame(maxWidth: .infinity).padding(.vertical, 7)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(busySlug != nil)
    }

    private var describeSection: some View {
        Section {
            HStack(spacing: 10) {
                TextField("Describe a change", text: $describeText, axis: .vertical)
                    .lineLimit(1...4)
                    .submitLabel(.send)
                    .onSubmit(sendDescribe)
                Button(action: sendDescribe) {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                        .foregroundStyle(canDescribe ? Theme.textPrimary : Theme.textTertiary)
                }
                .buttonStyle(.plain)
                .disabled(!canDescribe)
            }
            .padding(.vertical, 2)
        } header: {
            Text("Describe a change")
        } footer: {
            Text("Tell the agent what the flows should do differently. It lands as a proposal and waits for approval like any other change.")
        }
    }

    private var canDescribe: Bool {
        !describeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func sendDescribe() {
        guard canDescribe, busySlug == nil else { return }
        let text = describeText.trimmingCharacters(in: .whitespacesAndNewlines)
        busySlug = "describe"
        Task {
            if await model.send(["action": "describe", "text": text]) {
                describeText = ""
                await model.load(machines: store.machines)
            }
            busySlug = nil
        }
    }

    private var emptySection: some View {
        Section {
            VStack(spacing: 10) {
                Image(systemName: "checklist").font(.system(size: 36, weight: .light)).foregroundStyle(Theme.textTertiary)
                Text("No automations found").font(.headline).foregroundStyle(Theme.textPrimary)
                Text("Connect a machine that runs the mail agent in Settings, then pull to refresh. To give the agent mail to act on, connect a companion Gmail in Settings > Mailboxes and forward mail to it.")
                    .font(.footnote).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                Button {
                    openSettings?()
                } label: {
                    Text("Open Settings")
                        .font(.footnote.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(Theme.textPrimary.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 48)
            .listRowBackground(Color.clear).listRowSeparator(.hidden)
        }
    }

    private func lastRunLine(_ flow: FlowsModel.Flow) -> String {
        guard let r = flow.lastRun else { return "Never run" }
        var parts: [String] = []
        if let s = r.status, !s.isEmpty { parts.append(s) }
        if let d = FlowsModel.date(r.updated) {
            parts.append(d.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
        } else if let u = r.updated, !u.isEmpty {
            parts.append(u)
        }
        return parts.isEmpty ? "Never run" : parts.joined(separator: " · ")
    }

    private func pendingSubtitle(_ p: FlowsModel.PendingRule) -> String {
        var parts: [String] = []
        if let f = p.from, !f.isEmpty { parts.append(f) }
        if let d = FlowsModel.date(p.proposedAt) {
            parts.append(d.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
        }
        return parts.isEmpty ? p.slug : parts.joined(separator: " · ")
    }
}

// MARK: - Detail

    /// One flow: what it does, its last run, and the recent run log
    /// (the last lines of `state/runs.jsonl` that belong to this flow).
    /// Edit hands the flow to Hermes in chat: the button pre-fills a focused
    /// brief and Hermes applies changes via console flow-update requests.
    struct FlowDetailView: View {
        let model: FlowsModel
        let flowID: String
        @Environment(AppStore.self) private var store
        @Environment(\.openChatRoute) private var openRoute
        @State private var log: [FlowsModel.RunLine] = []
        @State private var logLoading = false

        private var flow: FlowsModel.Flow? { model.flows.first(where: { $0.id == flowID }) }

    var body: some View {
        List {
            if let flow {
                Section("Last run") {
                    if let r = flow.lastRun {
                        LabeledContent("Status", value: r.status ?? "unknown")
                        if let d = FlowsModel.date(r.updated) {
                            LabeledContent("When", value: d.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
                        } else if let u = r.updated, !u.isEmpty {
                            LabeledContent("When", value: u)
                        }
                        LabeledContent("Steps done", value: "\(r.stepsDone)")
                    } else {
                        Text("This flow has not run yet.").font(.footnote).foregroundStyle(Theme.textSecondary)
                    }
                }

                Section {
                    Toggle("Enabled", isOn: enabledBinding(flow)).tint(Theme.success)
                    if let b = flow.bot, !b.isEmpty { LabeledContent("Bot", value: b) }
                    if !flow.steps.isEmpty { LabeledContent("Steps", value: flow.steps.joined(separator: " → ")) }
                    if let w = flow.watch, !w.isEmpty { LabeledContent("Watches", value: w) }
                    if let r = flow.reply, !r.isEmpty { LabeledContent("Replies from", value: r) }
                } header: {
                    Text("Configuration")
                } footer: {
                    Text("Edit hands this flow to Hermes in chat; it applies changes as flow-update requests.")
                }

                Section("Recent activity") {
                    if log.isEmpty && !logLoading {
                        Text("No runs recorded.").font(.footnote).foregroundStyle(Theme.textSecondary)
                            .listRowBackground(Color.clear)
                    }
                    ForEach(log) { line in
                        RunRow(line: line)
                            .listRowBackground(Theme.surface)
                    }
                }
            } else {
                Text("This flow is gone from the snapshot. Pull to refresh.").font(.footnote).foregroundStyle(Theme.textSecondary)
            }
        }
        .listRowBackground(Theme.surface)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle(flow?.name ?? flowID)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.background, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit") { editWithHermes() }
                    .disabled(flow == nil)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { hideKeyboard() }
            }
        }
        .refreshable { await load() }
        .task { await load() }
        .overlay { if logLoading && log.isEmpty { ProgressView().tint(Theme.textSecondary) } }
    }

    // MARK: Edit with Hermes

    /// The flow's live config as JSON - the context handed to Hermes in chat.
    private var configJSON: String {
        guard let flow else { return "{}" }
        var doc: [String: Any] = ["watch_mailbox": flow.watch ?? "", "reply_mailbox": flow.reply ?? ""]
        if let b = flow.bot, !b.isEmpty { doc["bot"] = b }
        if let raw = try? JSONSerialization.jsonObject(with: Data(flow.stepsJSON.utf8)) { doc["steps"] = raw }
        let data = try? JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys])
        return String(data: data ?? Data("{}".utf8), encoding: .utf8) ?? "{}"
    }

    /// Edit opens the Hermes chat with a focused, pre-filled brief (the
    /// instruction channel lives inside the prompt); the user just sends it.
    /// Hermes proposes changes and applies the accepted ones itself by writing
    /// console flow-update requests - the app adds no request path here.
    private func editWithHermes() {
        guard let flow else { return }
        let named = store.machines.compactMap { $0.bot(named: flow.bot ?? "") }.first
        let signedIn = store.machines.first(where: { $0.isSignedIn })
        guard let bot = named ?? model.machine?.pulseDefault ?? signedIn?.pulseDefault
                          ?? signedIn?.bots.first ?? model.machine?.bots.first else { return }
        var prompt = ""
        if flow.lastRun == nil {
            // First contact with a brand-new flow: two lines of what a flow is.
            prompt += "Quick context: a flow watches a mailbox, matches messages, and runs steps in order - this one is new, so we are shaping it together.\n"
        }
        prompt += """
        Editing flow \(flow.name) (`\(flow.id)`). Current config: \(configJSON)
        Keep replies under 3 lines, focused only on editing this flow; propose the exact config change; ask me a follow-up only when truly ambiguous; confirm each applied change in one line. If the watch or reply mailbox is missing or unclear, confirm it with me before applying. Apply accepted changes with a console flow-update request (action "update", flow `\(flow.id)`). When finished, end with a line "Done editing" followed by the full final config as one line of JSON.
        """
        store.openBotChat(bot)
        if let c = store.chat, c.bot.id == bot.id {
            c.draft += (c.draft.isEmpty ? "" : "\n") + prompt
        }
        openRoute(.bot(bot))
    }

    private func enabledBinding(_ flow: FlowsModel.Flow) -> Binding<Bool> {
        Binding(
            get: { model.effectiveEnabled(flow) },
            set: { on in
                guard on != model.effectiveEnabled(flow) else { return }
                Haptics.tap()
                model.pressToggle(flow, to: on, machines: store.machines)
            }
        )
    }

    private func load() async {
        logLoading = true
        defer { logLoading = false }
        log = await model.runLog(flowID: flowID, flowName: flow?.name)
    }
}

private struct RunRow: View {
    let line: FlowsModel.RunLine

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(line.outcome.contains("error") ? Theme.danger : Theme.success)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(when).font(.footnote.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                if !actions.isEmpty {
                    Text(actions).font(.caption).foregroundStyle(Theme.textSecondary)
                }
                if !outcome.isEmpty {
                    Text(outcome).font(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .padding(.vertical, 1)
    }

    private var when: String {
        if let d = FlowsModel.date(line.ts) {
            return d.formatted(.dateTime.day().month(.abbreviated).hour().minute().second())
        }
        return line.ts.isEmpty ? "Run" : line.ts
    }

    private var actions: String { line.actions.joined(separator: " · ") }

    private var outcome: String {
        var parts: [String] = []
        if !line.outcome.isEmpty { parts.append(line.outcome) }
        if let d = line.detail, !d.isEmpty { parts.append(d) }
        return parts.joined(separator: " — ")
    }
}

/// One reusable prompt-action: run it (confirming deletes only when the action
/// is a delete-style run), answer the questions a run raised - the answers are
/// saved into the action's ## Answers for its next run - and read its history.
private struct ActionDetailView: View {
    let model: FlowsModel
    let slug: String
    @Environment(AppStore.self) private var store
    @State private var detail: FlowsModel.ActionDetail?
    @State private var loadingDetail = true
    @State private var answerDraft: [String: String] = [:]
    @State private var confirmDelete = false
    @State private var sending = false

    private var item: FlowsModel.ActionItem? { model.actions.first(where: { $0.slug == slug }) }

    var body: some View {
        List {
            if let item {
                Section {
                    if let p = detail?.prompt, !p.isEmpty {
                        Text(p).font(.footnote).foregroundStyle(Theme.textSecondary)
                    }
                    if item.confirmDelete {
                        Toggle("Delete old files on this run", isOn: $confirmDelete).tint(Theme.success)
                    }
                    runButton
                } header: {
                    Text("Run")
                } footer: {
                    Text(item.confirmDelete
                         ? "The agent deletes nothing unless this run is confirmed."
                         : "The agent writes summaries and proposes deletions; it never deletes on its own.")
                }

                if let qs = detail?.questions, !qs.isEmpty {
                    Section {
                        ForEach(qs) { q in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(q.question).font(.footnote.weight(.semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                TextField("Answer…", text: answerBinding(q.id))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.footnote)
                            }
                        }
                        Button(action: saveAnswers) {
                            HStack(spacing: 6) {
                                if sending { ProgressView().tint(Theme.success) }
                                else { Image(systemName: "checkmark") }
                                Text("Save answers")
                            }
                            .font(.footnote.weight(.semibold)).foregroundStyle(Theme.success)
                            .frame(maxWidth: .infinity).padding(.vertical, 7)
                            .background(Theme.success.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(savingAnswersDisabled)
                    } header: {
                        Text("Questions")
                    } footer: {
                        Text("Saved into the action and used by its next run.")
                    }
                }

                if let runs = detail?.runs, !runs.isEmpty {
                    Section {
                        ForEach(runs.indices.reversed(), id: \.self) { i in
                            Text(runs[i]).font(.caption2).foregroundStyle(Theme.textSecondary)
                        }
                    } header: {
                        Text("Activity")
                    }
                }
            } else {
                Text("This action is gone from the snapshot. Pull to refresh.")
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
            }
        }
        .listRowBackground(Theme.surface)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle(item?.name ?? slug)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.background, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { hideKeyboard() }
            }
        }
        .refreshable {
            await model.load(machines: store.machines)
            await loadDetail()
        }
        .task { await loadDetail() }
        .overlay { if loadingDetail && detail == nil { ProgressView().tint(Theme.textSecondary) } }
    }

    private var runButton: some View {
        Button(action: run) {
            HStack(spacing: 6) {
                if sending { ProgressView().tint(Theme.textPrimary) }
                else { Image(systemName: "play.fill") }
                Text(runLabel)
            }
            .font(.footnote.weight(.semibold)).foregroundStyle(Theme.textPrimary)
            .frame(maxWidth: .infinity).padding(.vertical, 9)
            .background(Theme.textPrimary.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(sending)
    }

    private var runLabel: String {
        switch item?.status ?? "idle" {
        case "needs-answers", "done", "error": return "Run again"
        default: return "Run now"
        }
    }

    /// Only offer saving when some answer field actually changed.
    private var savingAnswersDisabled: Bool {
        sending || !hasAnswerEdits
    }

    private var hasAnswerEdits: Bool {
        (detail?.questions ?? []).contains { q in
            guard let draft = answerDraft[q.id] else { return false }
            return draft.trimmingCharacters(in: .whitespacesAndNewlines)
                != (q.answer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Prefills each field with the saved answer; edits land in the draft.
    private func answerBinding(_ id: String) -> Binding<String> {
        Binding(
            get: { answerDraft[id] ?? detail?.questions.first(where: { $0.id == id })?.answer ?? "" },
            set: { answerDraft[id] = $0 }
        )
    }

    private func run() {
        guard !sending else { return }
        sending = true
        let confirm = (item?.confirmDelete ?? false) && confirmDelete
        Task {
            if await model.send(["action": "run-action", "slug": slug, "confirm": confirm]) {
                await model.load(machines: store.machines)
                await loadDetail()
            }
            sending = false
        }
    }

    private func saveAnswers() {
        guard !sending, hasAnswerEdits else { return }
        let answers: [String: String] = (detail?.questions ?? []).reduce(into: [:]) { acc, q in
            let v = (answerDraft[q.id] ?? q.answer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { acc[q.id] = v }
        }
        sending = true
        Task {
            if await model.send(["action": "answer-action", "slug": slug, "answers": answers]) {
                answerDraft = [:]
                await model.load(machines: store.machines)
                await loadDetail()
            }
            sending = false
        }
    }

    private func loadDetail() async {
        detail = await model.actionDetail(slug: slug)
        loadingDetail = false
    }
}
