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
        let via: String?
        let matchFrom: [String]
        let matchSubject: [String]
        let secret: String?
        let steps: [String]
        let prompt: String?
        var id: String { slug }
    }

    struct PendingCapture: Identifiable, Equatable {
        let id: String
        let status: String
        let reason: String
        let secret: String
        let flowID: String?
        let origFrom: String
        let origSubject: String
        let encNames: [String]
        let askedAt: String?
        let prompt: String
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

    /// One step outcome in a stored execution trace (`console/traces/<id>.json`).
    struct TraceStep: Equatable {
        let step: String
        let index: Int
        let status: String
        let note: String
    }

    /// One run in the engine's per-flow execution trace (flows-polish S2).
    struct TraceRun: Identifiable, Equatable {
        let run: Int?
        let ts: String
        let trigger: String
        let sender: String
        let subject: String
        let status: String
        let steps: [TraceStep]
        var id: String { "\(run ?? -1)-\(ts)-\(subject)" }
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

    /// One trail row under a meeting: the invite that started it and each
    /// engine run whose mail touched it (icon + one line; detail on tap).
    struct MeetingTrailEntry: Identifiable, Equatable {
        let id: String
        let icon: String
        let label: String
        let detail: String
        let ts: String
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

    /// One "Suggested from your inbox" row: a category the engine found in the
    /// real mail headers (console/suggestions.json -- never bodies), with a
    /// ready-to-send chat prompt that turns it into a tracked flow.
    struct InboxSuggestion: Identifiable, Equatable {
        let id: String
        let title: String
        let icon: String
        let count: Int
        let subtitle: String
        let prompt: String
        /// Flow ids already watching this kind of mail (shown as tracked, not new).
        let tracked: [String]
    }

    /// One learned-feed card (`state/feed.json`): a live mail/meeting moment
    /// the ranker surfaced, with the bot its kind prefers. Rendered as a
    /// suggestion card -- title, one-line evidence, Run now / Keep. No JSON.
    struct FeedCard: Identifiable, Equatable {
        let id: String
        let kind: String
        let title: String
        let evidence: String
        let bot: String?
        let sender: String
        let ts: String?
    }

    private(set) var actions: [ActionItem] = []
    private(set) var suggestions: [InboxSuggestion] = []
    /// The "Something else" free-form prompt, when the engine published one.
    private(set) var inboxSomethingElse: String?
    /// Learned-feed cards (state/feed.json), engine-ranked, best first.
    private(set) var feed: [FeedCard] = []
    /// workflow id/name -> recent runs, oldest first (home bead strips).
    private(set) var runIndex: [String: [RunLine]] = [:]
    /// Rolling week counters for the ring + digest card (device-local days).
    private(set) var weekRuns = 0
    private(set) var priorWeekRuns = 0
    private(set) var weekErrors = 0
    /// flow id -> edit/approve events in the last 30d (memory-snippet evidence).
    private(set) var tuneCounts: [String: Int] = [:]
    private(set) var storage: StorageInfo?
    private(set) var flows: [Flow] = []
    private(set) var pending: [PendingRule] = []
    private(set) var captures: [PendingCapture] = []
    private(set) var meetings: [Meeting] = []
    /// meeting id -> last engine run that named it
    private(set) var meetingRuns: [String: MeetingRun] = [:]
    /// meeting id -> mail/activity trail, oldest first
    private(set) var meetingTrail: [String: [MeetingTrailEntry]] = [:]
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
    static func tracePath(_ base: String, flowID: String) -> String {
        consoleDir(base) + "/traces/\(flowID).json"
    }
    static func meetingsPath(_ base: String) -> String { base + "/gmail-workflows-data/state/meetings.json" }
    static func storagePath(_ base: String) -> String { consoleDir(base) + "/storage.json" }
    static func suggestionsPath(_ base: String) -> String { consoleDir(base) + "/suggestions.json" }
    static func feedPath(_ base: String) -> String { base + "/gmail-workflows-data/state/feed.json" }
    static func historyPath(_ base: String) -> String { base + "/gmail-workflows-data/state/history.jsonl" }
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
                captures = parsed.captures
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
                await loadSuggestions(machine: m, profile: profile, base: base)
                await loadFeed(machine: m, profile: profile, base: base)
                await loadRunIndex(machine: m, profile: profile, base: base)
                await loadTuneCounts(machine: m, profile: profile, base: base)
                return
            } catch {
                lastError = error.localizedDescription
            }
        }
        if let e = lastError { self.error = e }
        if !loadedOnce {
            flows = []
            pending = []
            captures = []
            actions = []
            storage = nil
            suggestions = []
            inboxSomethingElse = nil
            feed = []
            runIndex = [:]
            weekRuns = 0
            priorWeekRuns = 0
            weekErrors = 0
            tuneCounts = [:]
            meetings = []
            meetingRuns = [:]
            meetingTrail = [:]
            generated = nil
            if self.error == nil { self.error = "No connected machine has the mail automations." }
        }
    }

    /// Best-effort read of the engine's meeting state plus the run log lines
    /// that tie runs to meetings. A missing file just means no meetings yet.
    private func loadMeetings(machine m: Machine, profile: String, base: String) async {
        meetings = []
        meetingRuns = [:]
        meetingTrail = [:]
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
        // The same scan builds each meeting's trail: the invite (its source mail,
        // the meeting id) plus every run whose trigger mail or actions touch it.
        do {
            let file = try await m.readText(path: Self.runsPath(base), profile: profile)
            guard !file.binary else { return }
            let ids = Set(meetings.map(\.id))
            var n = 0
            for line in file.text.split(separator: "\n").reversed() {
                guard let d = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                let wf = d["workflow"] as? String ?? ""
                let triggers = (d["trigger_message_ids"] as? [Any])?.compactMap { $0 as? String } ?? []
                let actions = (d["actions"] as? [Any])?.compactMap { $0 as? String } ?? []
                let ts = d["ts"] as? String ?? ""
                let run = MeetingRun(ts: ts,
                                     outcome: d["outcome"] as? String ?? "")
                var touched = Set(triggers).intersection(ids)
                for a in actions {
                    touched.formUnion(ids.filter { a.contains($0) })
                }
                guard !touched.isEmpty else { continue }
                if wf == "meeting" {
                    for id in touched where meetingRuns[id] == nil { meetingRuns[id] = run }
                }
                let entry = MeetingTrailEntry(id: "t\(n)",
                                              icon: Self.trailIcon(wf),
                                              label: Self.trailLabel(wf, actions),
                                              detail: actions.joined(separator: "\n"),
                                              ts: ts)
                n += 1
                for id in touched {
                    meetingTrail[id, default: []].append(entry)
                }
            }
            // The scan ran newest-first; flip each trail to chronological and
            // keep only the most recent window, headed by the invite row.
            for (id, trail) in meetingTrail {
                let trimmed = trail.reversed().suffix(9)
                let invite = MeetingTrailEntry(id: "invite",
                                               icon: "calendar.badge.plus",
                                               label: "Invite received",
                                               detail: "source mail \(id)",
                                               ts: meetings.first(where: { $0.id == id })?.start ?? "")
                meetingTrail[id] = [invite] + Array(trimmed)
            }
        } catch {
            // run log unavailable; the list still stands without run ties
        }
    }

    private static func trailIcon(_ workflow: String) -> String {
        switch workflow {
        case "meeting": return "calendar"
        case "capture": return "doc.text"
        case "router": return "arrow.triangle.turn.up.right.diamond"
        case "console": return "gearshape"
        default: return "envelope"
        }
    }

    /// One line, no log-speak: the run's first informative action, prefixes stripped.
    private static func trailLabel(_ workflow: String, _ actions: [String]) -> String {
        var s = actions.first { !$0.isEmpty } ?? ""
        for p in ["step0 notify: ok ", "step0 notify: ", "draft-created:", "approved:", "payload-emitted:"] {
            if s.hasPrefix(p) { s = String(s.dropFirst(p.count)); break }
        }
        s = s.replacingOccurrences(of: "draft-created:", with: "draft created ")
        return s.isEmpty ? workflow : s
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

    /// Best-effort read of the engine's inbox-derived flow suggestions
    /// (flows-polish S6). A missing file just means no suggestions yet -- the
    /// section hides; headers only, the engine never writes bodies here.
    private func loadSuggestions(machine m: Machine, profile: String, base: String) async {
        suggestions = []
        inboxSomethingElse = nil
        guard let file = try? await m.readText(path: Self.suggestionsPath(base), profile: profile),
              !file.binary,
              let doc = try? JSONSerialization.jsonObject(with: Data(file.text.utf8)) as? [String: Any]
        else { return }
        suggestions = ((doc["suggestions"] as? [[String: Any]]) ?? []).compactMap { s in
            guard let id = s["id"] as? String,
                  let title = s["title"] as? String,
                  let prompt = s["prompt"] as? String, !prompt.isEmpty else { return nil }
            let senders = ((s["examples"] as? [[String: Any]]) ?? []).compactMap {
                $0["sender"] as? String
            }
            // Subtitle stays subtle and real: who it is from + how much mail.
            var seen: Set<String> = []
            let pattern = senders.filter { seen.insert($0).inserted }.prefix(2).joined(separator: ", ")
            let n = s["count"] as? Int ?? senders.count
            var bits: [String] = []
            if !pattern.isEmpty { bits.append("from \(pattern)") }
            if n > 0 { bits.append("\(n) recent") }
            return InboxSuggestion(id: id,
                                   title: title,
                                   icon: s["icon"] as? String ?? "tray.full",
                                   count: n,
                                   subtitle: bits.joined(separator: " · "),
                                   prompt: prompt,
                                   tracked: (s["trackedFlows"] as? [String]) ?? [])
        }
        if let se = doc["somethingElse"] as? [String: Any] {
            inboxSomethingElse = se["prompt"] as? String
        }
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

    /// Best-effort read of the learned feed (`state/feed.json`): the engine's
    /// ranked action cards. Missing file / older engine -> empty, section hides.
    private func loadFeed(machine m: Machine, profile: String, base: String) async {
        feed = []
        guard let file = try? await m.readText(path: Self.feedPath(base), profile: profile),
              !file.binary,
              let doc = try? JSONSerialization.jsonObject(with: Data(file.text.utf8)) as? [String: Any]
        else { return }
        feed = ((doc["feed"] as? [[String: Any]]) ?? []).compactMap { c in
            guard let id = c["id"] as? String, let title = c["title"] as? String else { return nil }
            let meta = c["meta"] as? [String: Any]
            return FeedCard(id: id,
                            kind: c["kind"] as? String ?? "mail",
                            title: title,
                            evidence: c["evidence"] as? String ?? "",
                            bot: c["bot"] as? String,
                            sender: (meta?["sender"] as? String) ?? "",
                            ts: (meta?["ts"] as? String) ?? (meta?["start"] as? String))
        }
    }

    /// One pass over `state/runs.jsonl`: per-flow recent runs for the home bead
    /// strips, plus this-week / prior-week / error counts for the ring + digest.
    /// Day windows use the device calendar, never UTC.
    private func loadRunIndex(machine m: Machine, profile: String, base: String) async {
        runIndex = [:]
        weekRuns = 0
        priorWeekRuns = 0
        weekErrors = 0
        guard let file = try? await m.readText(path: Self.runsPath(base), profile: profile), !file.binary else { return }
        let cal = Calendar.current
        let weekAgo = cal.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        let priorAgo = cal.date(byAdding: .day, value: -14, to: Date()) ?? Date()
        var n = 0
        for line in file.text.split(separator: "\n") {
            guard let d = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let wf = d["workflow"] as? String ?? ""
            let line = RunLine(n: n,
                               ts: d["ts"] as? String ?? "",
                               actions: (d["actions"] as? [Any])?.compactMap { $0 as? String } ?? [],
                               outcome: d["outcome"] as? String ?? "",
                               detail: d["detail"] as? String)
            n += 1
            runIndex[wf, default: []].append(line)
            guard let ts = Self.date(line.ts) else { continue }
            if ts >= weekAgo {
                weekRuns += 1
                if line.outcome.contains("error") { weekErrors += 1 }
            } else if ts >= priorAgo {
                priorWeekRuns += 1
            }
        }
        for (key, runs) in runIndex where runs.count > 60 {
            runIndex[key] = Array(runs.suffix(60))
        }
    }

    /// The stored runs of one flow, newest first (home bead strip).
    func runs(for flow: Flow) -> [RunLine] {
        (runIndex[flow.id] ?? runIndex[flow.name] ?? []).reversed()
    }

    /// Best-effort read of the hidden history: how often the user tuned each
    /// flow (edit/approve) in the last 30 days -- the memory-snippet evidence.
    private func loadTuneCounts(machine m: Machine, profile: String, base: String) async {
        tuneCounts = [:]
        guard let file = try? await m.readText(path: Self.historyPath(base), profile: profile), !file.binary else { return }
        let cutoff = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
        for line in file.text.split(separator: "\n").suffix(400) {
            guard let d = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = d["type"] as? String, type == "edit" || type == "approve",
                  let entity = d["entity"] as? String, !entity.isEmpty else { continue }
            if let ts = Self.date(d["ts"] as? String), ts < cutoff { continue }
            tuneCounts[entity, default: 0] += 1
        }
    }

    /// Append one `bot_choice` event to the engine's hidden history -- the
    /// learning signal behind per-kind auto-selection. Best-effort: the history
    /// is analytics; a missed append never blocks the handoff.
    func logBotChoice(kind: String, botName: String) {
        guard let m = machine else { return }
        let base = baseDir
        let profile = self.profile
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        let rec: [String: Any] = ["ts": fmt.string(from: Date()) + "+00:00",
                                  "type": "bot_choice",
                                  "entity": kind,
                                  "actor": "mazin",
                                  "meta": ["bot": botName]]
        guard let data = try? JSONSerialization.data(withJSONObject: rec),
              let line = String(data: data, encoding: .utf8) else { return }
        Task {
            guard let file = try? await m.readText(path: Self.historyPath(base), profile: profile), !file.binary else { return }
            let joined = file.text.hasSuffix("\n") || file.text.isEmpty ? file.text + line + "\n" : file.text + "\n" + line + "\n"
            try? await m.writeText(path: Self.historyPath(base), text: joined, profile: profile)
        }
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

    /// The stored execution trace of one flow, newest first. nil when there is
    /// no trace file (engine too old) so the caller falls back to the run log.
    func loadTrace(flowID: String) async -> [TraceRun]? {
        guard let m = machine else { return nil }
        do {
            let file = try await m.readText(path: Self.tracePath(baseDir, flowID: flowID),
                                            profile: profile)
            guard !file.binary else { return nil }
            return Self.parseTrace(file.text)?.reversed()
        } catch {
            return nil
        }
    }

    /// Parse `console/traces/<id>.json`; nil when the doc shape is unknown.
    static func parseTrace(_ text: String) -> [TraceRun]? {
        guard let doc = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let runs = doc["runs"] as? [[String: Any]] else { return nil }
        return runs.compactMap { r in
            let steps = ((r["steps"] as? [[String: Any]]) ?? []).map {
                TraceStep(step: $0["step"] as? String ?? "?",
                          index: $0["i"] as? Int ?? 0,
                          status: $0["status"] as? String ?? "ok",
                          note: $0["note"] as? String ?? "")
            }
            return TraceRun(run: r["run"] as? Int,
                            ts: r["ts"] as? String ?? "",
                            trigger: r["trigger"] as? String ?? "live",
                            sender: r["sender"] as? String ?? "",
                            subject: r["subject"] as? String ?? "",
                            status: r["status"] as? String ?? "",
                            steps: steps)
        }
    }

    /// Tolerant parse: `pending` is a list in today's snapshot, a dict in older ones.
    static func parse(_ text: String) -> (flows: [Flow], pending: [PendingRule], captures: [PendingCapture], actions: [ActionItem], generated: String?)? {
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
        let captures: [PendingCapture] = ((doc["captures"] as? [[String: Any]]) ?? []).compactMap { c in
            guard let id = c["id"] as? String, !id.isEmpty else { return nil }
            return PendingCapture(
                id: id,
                status: c["status"] as? String ?? "needs_password",
                reason: c["reason"] as? String ?? "missing_secret",
                secret: c["secret"] as? String ?? "",
                flowID: c["flow_id"] as? String,
                origFrom: c["orig_from"] as? String ?? "",
                origSubject: c["orig_subject"] as? String ?? "Forwarded email",
                encNames: (c["enc_names"] as? [Any])?.compactMap { $0 as? String } ?? [],
                askedAt: c["asked_at"] as? String,
                prompt: c["prompt"] as? String ?? ""
            )
        }
        let actions: [ActionItem] = ((doc["actions"] as? [[String: Any]]) ?? []).compactMap { a in
            guard let slug = a["slug"] as? String, !slug.isEmpty else { return nil }
            return ActionItem(slug: slug,
                              name: (a["name"] as? String) ?? slug,
                              status: a["status"] as? String ?? "idle",
                              lastRun: a["last_run"] as? String,
                              confirmDelete: a["confirm_delete"] as? Bool ?? false)
        }
        return (flows, pending, captures, actions, doc["generated"] as? String)
    }

    private static func pendingRule(_ e: [String: Any], slug: String? = nil) -> PendingRule? {
        let s = slug ?? (e["slug"] as? String) ?? ""
        guard !s.isEmpty else { return nil }
        let match = e["match"] as? [String: Any]
        return PendingRule(slug: s,
                           name: e["name"] as? String,
                           from: e["from"] as? String,
                           proposedAt: e["proposed_at"] as? String,
                           via: e["via"] as? String,
                           matchFrom: (match?["from"] as? [Any])?.compactMap { $0 as? String } ?? [],
                           matchSubject: (match?["subject"] as? [Any])?.compactMap { $0 as? String } ?? [],
                           secret: e["secret"] as? String,
                           steps: (e["steps"] as? [Any])?.compactMap { $0 as? String } ?? [],
                           prompt: e["prompt"] as? String)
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

// MARK: - Task types

/// What a Tasks-tab card is, at the UI-contract level. Agent-created tasks will
/// arrive tagged from the engine (flows-learning S8); until those fields land,
/// every card classifies heuristically from its snapshot fields, so no card is
/// ever glyph-less.
enum TaskKind: String, CaseIterable, Equatable {
    case meeting, email, goal, reminder, doc, custom
}

/// One Tasks row as the list renders it: the union of the snapshot entities
/// (tracked flow, pending rule, capture, inbox suggestion, stored action) plus
/// the agent-task fields the engine will fill in (S8): `sourceAgent` chips the
/// bot that created/owns it, `routineLink` ties it to a recurring routine.
struct TaskItem: Equatable {
    let id: String
    let title: String
    let subtitle: String
    var kind: TaskKind = .custom
    var sourceAgent: String?
    var routineLink: String?
}

/// Symbol + accent for one task kind. The registry is the single map the cards
/// consult; an unknown kind degrades to the doc treatment so a card from a
/// newer engine snapshot still renders with a sensible glyph.
struct TaskTypeDescriptor: Equatable {
    let kind: TaskKind
    let symbol: String
    let accent: Color
}

struct TaskTypeRegistry {
    static func descriptor(for kind: TaskKind) -> TaskTypeDescriptor {
        switch kind {
        case .meeting: return TaskTypeDescriptor(kind: .meeting, symbol: "calendar", accent: Color.accentColor)
        case .email: return TaskTypeDescriptor(kind: .email, symbol: "envelope", accent: Theme.success)
        case .goal: return TaskTypeDescriptor(kind: .goal, symbol: "flag", accent: Theme.danger)
        case .reminder: return TaskTypeDescriptor(kind: .reminder, symbol: "bell", accent: Theme.warning)
        case .doc: return TaskTypeDescriptor(kind: .doc, symbol: "doc.text", accent: Theme.textSecondary)
        case .custom: return TaskTypeDescriptor(kind: .custom, symbol: "sparkles", accent: Theme.textSecondary)
        }
    }

    /// Raw kind string from a snapshot (future engine versions) -> descriptor.
    static func descriptor(kindRaw raw: String?) -> TaskTypeDescriptor {
        guard let raw, let kind = TaskKind(rawValue: raw) else { return descriptor(for: .doc) }
        return descriptor(for: kind)
    }

    /// Heuristic classification from the fields the snapshot has today.
    /// Meeting-adjacent words win, then reminders/goals/documents (storage
    /// included), then mail words; anything else takes the caller's default
    /// (flows are mail-watchers, so they default to email).
    static func infer(title: String, icon: String? = nil, steps: [String] = [],
                      default fallback: TaskKind = .custom) -> TaskKind {
        let hay = (title + " " + (icon ?? "") + " " + steps.joined(separator: " ")).lowercased()
        func has(_ words: String...) -> Bool { words.contains { hay.contains($0) } }
        if has("meeting", "calendar", "invite", "recap", "prep ", "agenda", "rsvp") { return .meeting }
        if has("remind", "reminder", "nudge", "follow up", "follow-up", "followup") { return .reminder }
        if has("goal", "target", "streak", "okrs") { return .goal }
        if has("doc", "storage", "file", "folder", "attachment", "pdf", "invoice", "receipt") { return .doc }
        if has("mail", "email", "inbox", "envelope", "reply", "draft", "sender", "subject", "mailbox", "newsletter") { return .email }
        return fallback
    }
}

/// Leading icon slot: the type glyph on a rounded accent tile, identical on
/// every task/suggestion card.
struct TaskTypeGlyph: View {
    let descriptor: TaskTypeDescriptor

    var body: some View {
        Image(systemName: descriptor.symbol)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(descriptor.accent)
            .frame(width: 28, height: 28)
            .background(descriptor.accent.opacity(0.13),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityLabel("Type: \(descriptor.kind.rawValue)")
    }
}

/// Source-agent chip: the bot behind the task, when the snapshot names one.
struct TaskAgentChip: View {
    let name: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "person.crop.circle.fill").font(.system(size: 9))
            Text(name).font(.caption2.weight(.medium)).lineLimit(1)
        }
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Theme.surfaceRaised, in: Capsule())
        .accessibilityLabel("From bot \(name)")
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
    @Binding var showSettings: Bool
    var menu: (() -> Void)? = nil
    /// Switches to one of the other home roots from the shared bottom strip.
    var selectTab: (RootView.Tab) -> Void = { _ in }
    /// Opens the shared capabilities sheet from the bottom dock (same wiring
    /// as the Bots/Chats tabs).
    var capabilities: (() -> Void)? = nil
    @Environment(AppStore.self) private var store
    @Environment(\.openChatRoute) private var openRoute
    @State private var model = FlowsModel()
    /// Home-dock search: filters the visible cards by title, type and source.
    @State private var query = ""
    @State private var describeText = ""
    @State private var busySlug: String?
    /// Bot picker for every chat handoff (standing rule: best-fit bot
    /// suggested, user-changeable, NEW session every time).
    @State private var handoff: FlowsHandoff?
    /// Trail row currently expanded (meeting history).
    @State private var expandedMeetingTrail: String?
    /// Feed cards already handled this session (run / keep) -- they leave the
    /// surface instead of piling up.
    @State private var handledFeedIDs: Set<String> = []
    /// Feed card currently expanded to its facets (sender, when).
    @State private var expandedFeedID: String?
    /// Meeting recorder (Vexa): connection + one session per meeting.
    @StateObject private var recorder = RecorderStore()
    /// Recorder row currently expanded (live lines / transcript).
    @State private var expandedRecorder: String?
    /// Screenshot harness (DEBUG): `-StartScreen flowDetail -FlowID <slug>` covers the list
    /// with that flow's detail screen once the snapshot loads, so headless simulator runs can
    /// capture rule detail + execution traces without UI automation.
    /// One-time setup: the checklist card shows only until the agent's machine is
    /// connected AND a first flow exists; the flag persists, so a later empty flow
    /// list never brings the checklist back.
    @AppStorage("flowsOnboardingComplete") private var onboardingDone = false

    /// The bot edit/create chats are addressed to (the machine's default).
    private var defaultBot: Bot? {
        let signedIn = store.machines.first(where: { $0.isSignedIn })
        return signedIn?.pulseDefault ?? signedIn?.bots.first
    }

    // MARK: Search (home dock, Chats parity)

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// A card survives the filter when its title, kind or source agent matches.
    private func matches(_ item: TaskItem) -> Bool {
        let t = term
        guard !t.isEmpty else { return true }
        return item.title.localizedCaseInsensitiveContains(t)
            || item.subtitle.localizedCaseInsensitiveContains(t)
            || item.kind.rawValue.localizedCaseInsensitiveContains(t)
            || (item.sourceAgent?.localizedCaseInsensitiveContains(t) ?? false)
    }

    // MARK: Task-card adapters (snapshot entity -> TaskItem)

    private func taskItem(flow: FlowsModel.Flow) -> TaskItem {
        TaskItem(id: flow.id, title: flow.name, subtitle: lastRunLine(flow),
                 kind: TaskTypeRegistry.infer(title: flow.name, steps: flow.steps, default: .email),
                 sourceAgent: flow.bot, routineLink: nil)
    }

    private func taskItem(pending: FlowsModel.PendingRule) -> TaskItem {
        TaskItem(id: pending.slug, title: pending.name ?? pending.slug, subtitle: suggestedSubtitle(pending),
                 kind: TaskTypeRegistry.infer(title: (pending.name ?? "") + " " + pending.slug,
                                              steps: pending.steps, default: .email),
                 sourceAgent: nil, routineLink: nil)
    }

    private func taskItem(capture: FlowsModel.PendingCapture) -> TaskItem {
        TaskItem(id: capture.id, title: capture.origSubject, subtitle: captureSubtitle(capture),
                 kind: TaskTypeRegistry.infer(title: capture.origSubject, default: .doc),
                 sourceAgent: nil, routineLink: nil)
    }

    private func taskItem(suggestion: FlowsModel.InboxSuggestion) -> TaskItem {
        TaskItem(id: suggestion.id, title: suggestion.title, subtitle: suggestion.subtitle,
                 kind: TaskTypeRegistry.infer(title: suggestion.title, icon: suggestion.icon, default: .email),
                 sourceAgent: nil, routineLink: nil)
    }

    private func taskItem(action: FlowsModel.ActionItem) -> TaskItem {
        TaskItem(id: action.slug, title: action.name, subtitle: actionSubtitle(action),
                 kind: TaskTypeRegistry.infer(title: action.name + " " + action.slug),
                 sourceAgent: nil, routineLink: nil)
    }

    private func taskItem(feed c: FlowsModel.FeedCard) -> TaskItem {
        TaskItem(id: "feed-" + c.id, title: c.title, subtitle: c.evidence,
                 kind: TaskTypeRegistry.infer(title: c.kind + " " + c.title, default: .email),
                 sourceAgent: c.bot, routineLink: nil)
    }

    private var visibleFlows: [FlowsModel.Flow] { model.flows.filter { matches(taskItem(flow: $0)) } }
    private var visibleCaptures: [FlowsModel.PendingCapture] { model.captures.filter { matches(taskItem(capture: $0)) } }
    private var visiblePending: [FlowsModel.PendingRule] { model.pending.filter { matches(taskItem(pending: $0)) } }
    private var visibleSuggestions: [FlowsModel.InboxSuggestion] { model.suggestions.filter { matches(taskItem(suggestion: $0)) } }
    private var visibleActions: [FlowsModel.ActionItem] { model.actions.filter { matches(taskItem(action: $0)) } }
    /// Live feed cards, engine-ranked; ones handled this session leave the
    /// surface (kept nothing-visible-after-action, like onboarding).
    private var visibleFeed: [FlowsModel.FeedCard] {
        model.feed.filter { handledFeedIDs.contains($0.id) == false }
            .filter { term.isEmpty || matches(taskItem(feed: $0)) }
    }
    private var showsFeedSection: Bool { !visibleFeed.isEmpty }
    private var showsSomethingElse: Bool {
        guard let prompt = model.inboxSomethingElse else { return false }
        return term.isEmpty || "something else".localizedCaseInsensitiveContains(term) || matches(TaskItem(id: "else", title: "Something else", subtitle: prompt, kind: .custom, sourceAgent: nil, routineLink: nil))
    }

    /// While the home search is up, every card section can go empty at once;
    /// the list then shows the standard no-results view.
    private var searchEmpty: Bool {
        guard !term.isEmpty else { return false }
        return visibleFlows.isEmpty && visibleCaptures.isEmpty && visiblePending.isEmpty
            && visibleSuggestions.isEmpty && !showsSomethingElse && visibleActions.isEmpty
            && !showsFeedSection
    }

    var body: some View {
        List {
            if model.loadedOnce {
                if searchEmpty {
                    ContentUnavailableView.search(text: term)
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                if !onboardingDone && term.isEmpty { onboardingSection }
                if term.isEmpty { weekSection }
                if showsFeedSection { suggestedFeedSection }
                trackingSection
                if showsSuggestions { suggestedInboxSection }
                if !visibleActions.isEmpty { actionsSection }
                if !model.meetings.isEmpty { meetingsSection }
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
        .safeAreaInset(edge:.bottom,spacing:0) {
            HomeDock(query:$query, selected:.flows, placeholder:"Search tasks", selectTab:selectTab,
                     capabilities: capabilities ?? {})
        }
        .navigationTitle("Tasks")
        .navigationBarTitleDisplayMode(.large)
        .workspaceBar()
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if let menu {
                    MenuToggle(action: menu)
                } else {
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape").foregroundStyle(Theme.textPrimary)
                    }
                    .accessibilityLabel("Settings")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                // Same trailing round plus as Bots/Chats: creation menu, not a
                // bare button. New task hands off in chat (new session, bot
                // picker per the standing rule); the rest are the tab's
                // existing actions.
                Menu {
                    Button { presentHandoff(newTaskPlan) } label: {
                        Label("New task", systemImage: "plus.bubble")
                    }
                    .disabled(store.allBots.isEmpty)
                    Button { Task { await model.load(machines: store.machines) } } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "plus").font(.title3).frame(width:44,height:44)
                }
                .accessibilityLabel("Task actions")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { hideKeyboard() }
            }
        }
        .sheet(item: $handoff) { plan in
            // The bot picker AT the prefilled first message: best-fit bot
            // preselected, one tap changes it, Send starts the new session.
            TaskTargetPicker(defaultBot: handoffDefaultBot(plan),
                             context: plan.line, title: plan.pickerTitle) { bot in
                performHandoff(plan, bot: bot)
            }
        }
        .refreshable {
            recorder.restore()
            await model.load(machines: store.machines)
            settleOnboarding()
        }
        .onAppear {
            recorder.restore()
            Task {
                await model.load(machines: store.machines)
                settleOnboarding()
            }
        }
        .overlay {
            if model.loading && !model.loadedOnce { ProgressView().tint(Theme.textSecondary) }
            #if DEBUG
            if let fid = debugFlowID, !model.flows.isEmpty {
                NavigationStack { FlowDetailView(model: model, flowID: fid) }
            }
            #endif
        }
    }

    #if DEBUG
    /// Screenshot harness: `-StartScreen flowDetail -FlowID <slug>`.
    private var debugFlowID: String? {
        guard UserDefaults.standard.string(forKey: "StartScreen") == "flowDetail" else { return nil }
        return UserDefaults.standard.string(forKey: "FlowID")
    }
    #endif

    /// One-time setup card: only while setup is incomplete, then gone for good.
    private var onboardingSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                Text("Two steps and your mail runs itself.")
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
                onboardingRow(done: model.machine != nil,
                              icon: "desktopcomputer",
                              title: "Connect the agent's machine",
                              subtitle: "Sign in to the machine that runs the mail automations.") {
                    showSettings = true
                }
                onboardingRow(done: !model.flows.isEmpty,
                              icon: "plus.bubble",
                              title: "Create your first task",
                              subtitle: "Hermes builds it with you in chat - watch a mailbox, run steps.") {
                    newFlowWithHermes()
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Finish setup")
        }
    }

    private func onboardingRow(done: Bool, icon: String, title: String, subtitle: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(done ? Theme.success : Theme.textTertiary)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary).strikethrough(done)
                    Text(subtitle).font(.caption).foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 8)
                if !done {
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.textTertiary).padding(.top, 4)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(done)
    }

    /// The checklist's job is done once a signed-in machine answered AND at least
    /// one flow exists; persisted, so it never comes back.
    private func settleOnboarding() {
        if model.loadedOnce, model.machine != nil, !model.flows.isEmpty {
            onboardingDone = true
        }
    }

    /// The week at a glance: one ring for volume, the digest as three written
    /// bullets the run log earns -- a number and sentences, never a table.
    private var weekSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    WeekRing(count: model.weekRuns)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(model.weekRuns) matched this week")
                            .font(.footnote.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        Text(trendLine).font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer(minLength: 0)
                }
                ForEach(digestBullets, id: \.self) { line in
                    HStack(alignment: .top, spacing: 8) {
                        Circle().fill(Color.accentColor.opacity(0.7)).frame(width: 4, height: 4).padding(.top, 5)
                        Text(line).font(.footnote).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Digest")
        }
    }

    private var trendLine: String {
        guard model.weekRuns > 0 else { return "history builds as tasks run" }
        let d = model.weekRuns - model.priorWeekRuns
        if d == 0 { return "same volume as last week" }
        return d > 0 ? "up \(d) on last week" : "down \(-d) from last week"
    }

    /// Three bullets, written: volume, cleanliness, what needs the user.
    private var digestBullets: [String] {
        let active = model.flows.filter { model.effectiveEnabled($0) }
        if model.weekRuns == 0 {
            return [
                active.isEmpty
                    ? "No tasks are armed yet -- suggest or create one below."
                    : "\(active.count) task\(active.count == 1 ? "" : "s") armed, waiting for matching mail.",
                "Runs land as beads on each task's strip.",
                "The engine speaks up only when a run needs you.",
            ]
        }
        let weekAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        var busiest: (String, Int)?
        for f in model.flows {
            let n = model.runs(for: f).filter { r in FlowsModel.date(r.ts).map { $0 >= weekAgo } ?? false }.count
            if n > 0, n > (busiest?.1 ?? 0) { busiest = (f.name, n) }
        }
        var bullets: [String] = []
        bullets.append(model.weekErrors == 0
            ? "Every run finished clean."
            : "\(model.weekErrors) run\(model.weekErrors == 1 ? "" : "s") needed a look -- amber dots mark them.")
        if let b = busiest {
            bullets.append("“\(b.0)” ran most (\(b.1) time\(b.1 == 1 ? "" : "s")).")
        }
        let waiting = model.pending.count + model.captures.count
        bullets.append(waiting == 0
            ? "Nothing is waiting on you."
            : "\(waiting) item\(waiting == 1 ? "" : "s") waiting on you below.")
        return bullets
    }

    /// The learned feed as stacked cards: icon, verb title, one-line evidence;
    /// tap for the facets (sender, when), never raw JSON. Run now hands the
    /// moment to a bot; Keep turns the pattern into a task.
    private var suggestedFeedSection: some View {
        Section {
            ForEach(visibleFeed) { c in
                FeedCardRow(card: c,
                            expanded: expandedFeedID == c.id,
                            onToggle: { expandedFeedID = expandedFeedID == c.id ? nil : c.id },
                            onRun: { runFeedCard(c) },
                            onKeep: { keepFeedCard(c) })
            }
        } header: {
            Text("Suggested now")
        } footer: {
            Text("One tap runs it in a new chat; handled cards leave the surface.")
        }
    }

    /// Muse layout: everything the engine is watching, one section -- tracked
    /// flows with a state dot and run beads, then Needs-password captures and
    /// suggested rules (Approve / Chat / Dismiss) when the engine raised any.
    private var trackingSection: some View {
        Section {
            if term.isEmpty && model.flows.isEmpty && model.captures.isEmpty && model.pending.isEmpty {
                Text("Nothing is being tracked yet.")
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
            }
            ForEach(visibleFlows) { flow in
                NavigationLink {
                    FlowDetailView(model: model, flowID: flow.id)
                } label: {
                    HStack(spacing: 12) {
                        ZStack(alignment: .topTrailing) {
                            TaskTypeGlyph(descriptor: TaskTypeRegistry.descriptor(for: taskItem(flow: flow).kind))
                            FlowStateDot(state: flowState(flow))
                                .offset(x: 4, y: -2)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(flowStatusLabel(flow)), type \(taskItem(flow: flow).kind.rawValue)")
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Text(flow.name).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                                if let agent = taskItem(flow: flow).sourceAgent {
                                    TaskAgentChip(name: agent)
                                }
                            }
                            // The run trail as beads, not log lines.
                            FlowBeads(runs: model.runs(for: flow))
                            if let snippet = memorySnippet(flow) {
                                Text(snippet).font(.caption).foregroundStyle(Color.accentColor).lineLimit(1)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            ForEach(visibleCaptures) { c in
                HStack(alignment: .top, spacing: 12) {
                    TaskTypeGlyph(descriptor: TaskTypeRegistry.descriptor(for: taskItem(capture: c).kind))
                    VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        StatusDot(label: c.reason == "wrong_password" ? "Wrong password" : "Needs password",
                                  color: Theme.warning, inline: true)
                        Text(c.origSubject).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    }
                    Text(captureSubtitle(c))
                        .font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    HStack(spacing: 10) {
                        handoffCapsule("Enter password", icon: "lock.open", prominent: true) {
                            enterPasswordWithHermes(c)
                        }
                        requestButton("Dismiss", icon: "xmark", tint: Theme.textSecondary, key: "cap-" + c.id) {
                            ["action": "dismiss-capture", "id": c.id]
                        }
                    }
                    }
                }
                .padding(.vertical, 2)
            }
            ForEach(visiblePending) { p in
                HStack(alignment: .top, spacing: 12) {
                    TaskTypeGlyph(descriptor: TaskTypeRegistry.descriptor(for: taskItem(pending: p).kind))
                    VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        StatusDot(label: "Suggested", color: Color.accentColor, inline: true)
                        Text(p.name ?? p.slug).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    }
                    Text(suggestedSubtitle(p)).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    HStack(spacing: 10) {
                        requestButton("Approve", icon: "checkmark", tint: Theme.success, key: p.slug) {
                            ["action": "approve", "slug": p.slug]
                        }
                        if let prompt = p.prompt, !prompt.isEmpty {
                            handoffCapsule("Chat", icon: "bubble.left", prominent: true) {
                                tuneHandoff(p)
                            }
                        }
                        requestButton("Dismiss", icon: "xmark", tint: Theme.textSecondary, key: p.slug) {
                            ["action": "reject", "slug": p.slug]
                        }
                    }
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Tracking")
        }
    }

    /// State, one dot: quiet gray when off, breathing accent while listening,
    /// green ran clean, amber needs-you (a run errored or stalled on a match).
    private func flowState(_ flow: FlowsModel.Flow) -> FlowRunState {
        if !model.effectiveEnabled(flow) { return .idle }
        guard let s = flow.lastRun?.status, !s.isEmpty else { return .listening }
        if s.contains("error") || s == "matched" { return .needsYou }
        return .ran
    }

    private func flowStatusLabel(_ flow: FlowsModel.Flow) -> String {
        switch flowState(flow) {
        case .idle: return "Idle"
        case .listening: return "Listening"
        case .ran: return "Ran clean"
        case .needsYou: return "Needs you"
        }
    }

    /// Memory snippet: when the user's own history says this task ate repeated
    /// edits, say so -- evidence, not a guess (hidden history, edit/approve).
    private func memorySnippet(_ flow: FlowsModel.Flow) -> String? {
        guard flowState(flow) != .idle, let n = model.tuneCounts[flow.id], n >= 2 else { return nil }
        return "You tuned this \(n)× this month — refine it in chat?"
    }

    /// "Suggested from your inbox": what the engine actually saw in the
    /// mailboxes, one tap from becoming a tracked flow in chat.
    private var showsSuggestions: Bool {
        term.isEmpty ? (!model.suggestions.isEmpty || model.inboxSomethingElse != nil)
                     : (!visibleSuggestions.isEmpty || showsSomethingElse)
    }

    private var suggestedInboxSection: some View {
        Section {
            ForEach(visibleSuggestions) { s in
                Button {
                    trackSuggestion(s)
                } label: {
                    HStack(spacing: 12) {
                        TaskTypeGlyph(descriptor: TaskTypeRegistry.descriptor(for: taskItem(suggestion: s).kind))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.title).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                            Text(s.tracked.isEmpty ? s.subtitle : s.subtitle + " · tracking")
                                .font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: s.tracked.isEmpty ? "plus" : "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(s.tracked.isEmpty ? Color.accentColor : Theme.textTertiary)
                    }
                }
                .buttonStyle(.plain)
            }
            if showsSomethingElse {
                Button {
                    // Free-form ask: staged draft in a NEW side chat, the user
                    // finishes the sentence -- no auto-send, no learning event.
                    presentHandoff(FlowsHandoff(
                        title: "Something else",
                        pickerTitle: "New chat",
                        line: model.inboxSomethingElse ?? "",
                        card: nil,
                        kind: "compose",
                        suggestBot: nil,
                        autoSend: false))
                } label: {
                    HStack(spacing: 12) {
                        TaskTypeGlyph(descriptor: TaskTypeRegistry.descriptor(for: .custom))
                        Text("Something else").font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        Spacer(minLength: 8)
                        Image(systemName: "plus").font(.body.weight(.semibold)).foregroundStyle(Color.accentColor)
                    }
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("Suggested from your inbox")
        }
    }

    private func captureSubtitle(_ c: FlowsModel.PendingCapture) -> String {
        var parts: [String] = []
        if !c.encNames.isEmpty { parts.append(c.encNames.joined(separator: ", ")) }
        if !c.secret.isEmpty { parts.append("secret: " + c.secret) }
        if !c.origFrom.isEmpty { parts.append(c.origFrom) }
        return parts.joined(separator: " · ")
    }

    /// "+" / onboarding creation: the same handoff as every other action,
    /// via the bot picker; the creation brief rides the card's hidden payload.
    private func newFlowWithHermes() {
        presentHandoff(newTaskPlan)
    }

    // MARK: Chat handoff (the one path)

    /// Stage a handoff: the picker sheet is the next thing the user sees.
    private func presentHandoff(_ plan: FlowsHandoff) {
        Haptics.tap()
        handoff = plan
    }

    /// Best-fit bot for this handoff: the engine's hint (feed card `bot`)
    /// wins, else the machine's default.
    private func handoffDefaultBot(_ plan: FlowsHandoff) -> Bot? {
        if let name = plan.suggestBot?.lowercased(),
           let hit = store.allBots.first(where: { $0.name.lowercased() == name }) {
            return hit
        }
        return defaultBot
    }

    /// The ONE handoff path, per the standing rule: NEW session (never a
    /// resume), context card staged, ONE visible line auto-sent, and the bot
    /// choice logged as a `bot_choice` history event for the engine's
    /// per-kind learning. Machine still connecting: line + card stay staged,
    /// one tap on Send finishes the handoff. `autoSend == false` stages the
    /// draft for the user to finish (free-form asks) and logs nothing.
    private func performHandoff(_ plan: FlowsHandoff, bot: Bot) {
        store.openBotChat(bot, sessionID: nil, side: true, fresh: true)
        openRoute(.side(bot, sessionID: nil, title: "New chat"))
        let card = plan.card
        let line = plan.line
        let autoSend = plan.autoSend
        let kind = plan.kind
        Task {
            var sent = false
            if autoSend {
                for _ in 0..<20 {
                    if let chat = store.chat, chat.bot.id == bot.id, chat.isSideChat,
                       store.machine(bot.machineID)?.isConnected == true {
                        chat.flowContext = card
                        await chat.send(line)
                        sent = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            if !sent, let chat = store.chat, chat.bot.id == bot.id {
                chat.flowContext = card
                chat.draft = line
            }
            if sent {
                model.logBotChoice(kind: kind, botName: bot.name)
            }
        }
    }

    /// The creation handoff: one visible line; the full brief (etiquette,
    /// confirm-before-write, flow-update request, "Done editing" contract)
    /// travels in the card's hidden payload.
    private var newTaskPlan: FlowsHandoff {
        FlowsHandoff(
            title: "New task",
            pickerTitle: "New task",
            line: "Set up a new task with me.",
            card: FlowContextCard(briefTitle: "New task", payload: ["task": creationBrief]),
            kind: "compose",
            suggestBot: nil)
    }

    private var creationBrief: String {
        """
        Create a new mail flow for me. A flow watches a mailbox, matches messages, and runs steps - ask what this one should watch and do, one question at a time; keep replies under 3 lines. Confirm the watch and reply mailboxes with me before writing anything. Apply the finished flow with a console flow-update request, confirm it in one line, and end with a line "Done editing" followed by the flow's final config as one line of JSON.
        """
    }

    /// Feed card "Run now": hand the live moment to a bot in a NEW session.
    /// One visible line; kind/sender/when ride hidden. Handled cards leave the
    /// surface (the engine re-ranks the feed anyway).
    private func runFeedCard(_ c: FlowsModel.FeedCard) {
        handledFeedIDs.insert(c.id)
        presentHandoff(FlowsHandoff(
            title: c.title,
            pickerTitle: "New chat",
            line: "Handle this now: \(c.title) — ask one question only if the right action isn't obvious.",
            card: FlowContextCard(briefTitle: c.title, payload: feedPayload(c)),
            kind: c.kind,
            suggestBot: c.bot))
    }

    /// Feed card "Keep": turn the repeated moment into a tracked task.
    private func keepFeedCard(_ c: FlowsModel.FeedCard) {
        handledFeedIDs.insert(c.id)
        var payload = feedPayload(c)
        payload["task"] = "Create a task that watches mail like the context below - propose the match and steps, one question at a time, then apply with a console flow-update request."
        presentHandoff(FlowsHandoff(
            title: "Keep: \(c.title)",
            pickerTitle: "New chat",
            line: "Keep this: make it a task that watches mail like \(c.title).",
            card: FlowContextCard(briefTitle: "Keep · \(c.title)", payload: payload),
            kind: "mail",
            suggestBot: c.bot))
    }

    private func feedPayload(_ c: FlowsModel.FeedCard) -> [String: String] {
        ["kind": c.kind, "sender": c.sender, "ts": c.ts ?? "", "source": "feed"]
    }

    /// Inbox suggestion -> tracked task, via the picker like every handoff.
    private func trackSuggestion(_ s: FlowsModel.InboxSuggestion) {
        presentHandoff(FlowsHandoff(
            title: s.title,
            pickerTitle: "New chat",
            line: "Track this: \(s.title).",
            card: FlowContextCard(briefTitle: "Track · \(s.title)", payload: ["task": s.prompt]),
            kind: "mail",
            suggestBot: nil))
    }

    /// Pending rule "Chat": tune the proposed task in a NEW session; the
    /// engine's ready prompt rides hidden, the visible line stays human.
    private func tuneHandoff(_ p: FlowsModel.PendingRule) {
        presentHandoff(FlowsHandoff(
            title: "Tune: \(p.name ?? p.slug)",
            pickerTitle: "New chat",
            line: "Tune the suggested task \"\(p.name ?? p.slug)\" with me.",
            card: FlowContextCard(briefTitle: "Tune · \(p.name ?? p.slug)",
                                  payload: ["task": p.prompt ?? "", "match": suggestedSubtitle(p)]),
            kind: "edit",
            suggestBot: nil))
    }

    /// Password entry: the chat IS the editor. The vault (`pdf-passwords`
    /// section) is Hermes's to read and write; if it is unreachable it says so
    /// in chat, so the app keeps no error state here. Same handoff path as
    /// every action -- bot picker, NEW session, one visible line; the full
    /// instructions + context (flow, document, sender, encrypted names,
    /// suggested name) travel in the card's hidden JSON.
    private func enterPasswordWithHermes(_ c: FlowsModel.PendingCapture) {
        var payload: [String: String] = [
            "task": "Add a password to the vault (section pdf-passwords) for the document below; the password may already be in suggested_name. Otherwise ask me for it (one question at a time), save the entry, and confirm in one line. I may also ask about existing entries - answer from the vault, masked. If the vault is unreachable, say so in one line.",
            "document": c.origSubject,
        ]
        if let fid = c.flowID, let f = model.flows.first(where: { $0.id == fid }) {
            payload["flow"] = "\(f.name) (`\(f.id)`)"
        }
        if !c.origFrom.isEmpty { payload["from"] = c.origFrom }
        if !c.encNames.isEmpty { payload["encrypted"] = c.encNames.joined(separator: ", ") }
        if !c.secret.isEmpty { payload["suggested_name"] = c.secret }
        presentHandoff(FlowsHandoff(
            title: "Password · \(c.origSubject)",
            pickerTitle: "New chat",
            line: "Add a password for \(c.origSubject).",
            card: FlowContextCard(vaultTitle: "Password · \(c.origSubject)", payload: payload),
            kind: "vault",
            suggestBot: nil))
    }

    private func suggestedSubtitle(_ p: FlowsModel.PendingRule) -> String {
        var parts: [String] = []
        if !p.matchFrom.isEmpty { parts.append("from " + p.matchFrom.joined(separator: ", ")) }
        else if let from = p.from, !from.isEmpty { parts.append(from) }
        if !p.matchSubject.isEmpty { parts.append("subj: " + p.matchSubject.joined(separator: ", ")) }
        if let sec = p.secret, !sec.isEmpty { parts.append("unlock: " + sec) }
        else if !p.steps.isEmpty { parts.append(p.steps.joined(separator: " → ")) }
        return parts.joined(separator: " · ")
    }

    /// Reusable prompt-actions (`~/.hermes/actions/<slug>.md`): open one to run
    /// it, answer the questions a run raised, or read its history. Runs are
    /// console requests, applied by the engine on its next cycle.
    private var actionsSection: some View {
        Section {
            ForEach(visibleActions) { a in
                NavigationLink {
                    ActionDetailView(model: model, slug: a.slug)
                } label: {
                    HStack(spacing: 12) {
                        TaskTypeGlyph(descriptor: TaskTypeRegistry.descriptor(for: taskItem(action: a).kind))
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
            Text("Asks here when a run needs a decision; nothing deletes without confirmation.")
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
            Text("Biggest items first; refreshed every engine cycle.")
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
            if !recorder.connected { recorderConnect }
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
        } header: {
            Text("Meetings")
        } footer: {
            Text("Nothing is created until a meeting is approved.")
        }
    }

    private func meetingRow(_ m: FlowsModel.Meeting) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                StatusDot(label: m.status.isEmpty ? "draft" : m.status, color: meetingTint(m.status), size: 7, inline: true)
                Text(m.title).font(.body).foregroundStyle(Theme.textPrimary).lineLimit(1)
            }
            Text(meetingSubtitle(m)).font(.caption).foregroundStyle(Theme.textSecondary)
            if let run = model.meetingRuns[m.id] {
                Text("Last run \(meetingRunLine(run))").font(.caption2).foregroundStyle(Theme.textTertiary)
            }
            if let trail = model.meetingTrail[m.id], !trail.isEmpty {
                ForEach(trail) { e in
                    Button {
                        expandedMeetingTrail = expandedMeetingTrail == e.id ? nil : e.id
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: e.icon)
                                .font(.caption2).foregroundStyle(Theme.textTertiary)
                                .frame(width: 14)
                            Text(e.label).font(.caption2).foregroundStyle(Theme.textSecondary).lineLimit(1)
                            Spacer(minLength: 8)
                            if let d = FlowsModel.date(e.ts) {
                                Text(d.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
                                    .font(.caption2).foregroundStyle(Theme.textTertiary)
                            }
                        }
                        .padding(.leading, 13)
                    }
                    .buttonStyle(.plain)
                    .disabled(e.detail.isEmpty)
                    if expandedMeetingTrail == e.id, !e.detail.isEmpty {
                        Text(e.detail).font(.caption2).foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 33)
                    }
                }
            }
            recorderRow(m)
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

    // MARK: Meeting recorder (Vexa)

    /// Not connected: one row that asks Hermes for the gateway URL + token, and
    /// two fields + Save that probe `GET /bots` for 200 before connecting.
    private var recorderConnect: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "record.circle").font(.footnote).foregroundStyle(Theme.textSecondary)
                Text("Connect recorder").font(.footnote.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 8)
                Button {
                    connectRecorderWithHermes()
                } label: {
                    Label("Ask Hermes", systemImage: "plus.bubble")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.plain)
            }
            TextField("Gateway URL  (https://host:port)", text: $recorder.urlDraft)
                .font(.caption)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            TextField("API token", text: $recorder.keyDraft)
                .font(.caption)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            HStack(spacing: 10) {
                Button {
                    Task { await recorder.saveAndVerify() }
                } label: {
                    Label("Save", systemImage: "checkmark")
                        .font(.footnote.weight(.medium))
                }
                .buttonStyle(.borderedProminent)
                .disabled(recorder.verifying || recorder.urlDraft.isEmpty || recorder.keyDraft.isEmpty)
                if recorder.verifying {
                    ProgressView().controlSize(.small)
                }
                if let n = recorder.notice {
                    Text(n).font(.caption2).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }
            }
            Text("A meeting bot joins your Google Meet calls and streams the transcript back here.")
                .font(.caption2).foregroundStyle(Theme.textTertiary)
        }
        .padding(.vertical, 2)
    }

    /// Per-meeting recorder controls, once connected: a Record toggle for
    /// meetings with a Meet link, the live phase chip, live caption rows and
    /// the ended transcript trail.
    @ViewBuilder
    private func recorderRow(_ m: FlowsModel.Meeting) -> some View {
        if recorder.connected {
            if let link = RecorderStore.meetLink(from: m.location) {
                recorderSession(link, meeting: m)
            } else {
                recorderNoLink
            }
        }
    }

    /// Controls + live trail for one meeting with a Meet link.
    private func recorderSession(_ link: (url: String, id: String), meeting m: FlowsModel.Meeting) -> some View {
        let key = "google_meet/\(link.id)"
        let session = recorder.sessions[key]
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                let recording = recorder.isRecording(platform: "google_meet", nativeID: link.id)
                Button {
                    recorder.toggleRecord(platform: "google_meet", nativeID: link.id, title: m.title)
                } label: {
                    Label(recording ? "Stop recorder" : "Record",
                          systemImage: recording ? "stop.circle" : "record.circle")
                        .font(.footnote.weight(.medium))
                }
                .buttonStyle(.plain)
                if let s = session {
                    StatusDot(label: s.phase == .failed ? "failed" : s.phase.rawValue,
                              color: recorderTint(s.phase), size: 7, inline: true)
                }
            }
            if let s = session {
                if s.phase == .live {
                    ForEach(Array(s.suggestions.suffix(4).enumerated().reversed()), id: \.offset) { _, line in
                        recorderLineRow(icon: "waveform", text: line)
                    }
                    if s.suggestions.count > 4 {
                        Text("+\(s.suggestions.count - 4) earlier lines").font(.caption2)
                            .foregroundStyle(Theme.textTertiary).padding(.leading, 13)
                    }
                }
                if s.phase == .ended || s.phase == .failed {
                    recorderEndedRows(key: key, session: s)
                }
                if let e = s.error, !e.isEmpty {
                    Text(e).font(.caption2).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true).padding(.leading, 13)
                }
            }
            recorderFollowUpRow(m)
        }
        .padding(.top, 1)
    }

    /// A meeting without a Meet link: disabled toggle + hint.
    private var recorderNoLink: some View {
        HStack(spacing: 6) {
            Label("Record", systemImage: "record.circle")
                .font(.footnote.weight(.medium)).foregroundStyle(Theme.textTertiary)
            Text("no Meet link on this invite").font(.caption2).foregroundStyle(Theme.textTertiary)
        }
        .padding(.top, 1)
    }

    /// Ended: the transcript as an expandable trail row (line-capped), plus
    /// summary/action items when the document carries them.
    @ViewBuilder
    private func recorderEndedRows(key: String, session: RecorderSession) -> some View {
        if let transcript = session.transcript, !transcript.isEmpty {
            let lines = transcript.map { RecorderStore.render($0) }
            Button {
                expandedRecorder = expandedRecorder == key ? nil : key
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "text.quote").font(.caption2).foregroundStyle(Theme.textTertiary)
                        .frame(width: 14)
                    Text("Transcript · \(lines.count) lines").font(.caption2)
                        .foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                .padding(.leading, 13)
            }
            .buttonStyle(.plain)
            if expandedRecorder == key {
                let shown = lines.prefix(24)
                ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption2).foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 33)
                }
                if lines.count > shown.count {
                    Text("…\(lines.count - shown.count) more lines").font(.caption2)
                        .foregroundStyle(Theme.textTertiary).padding(.leading, 33)
                }
                recorderExtras(trailer: lines)
            }
        } else if session.phase == .ended {
            Text("No transcript yet — the bot may still be wrapping up.").font(.caption2)
                .foregroundStyle(Theme.textTertiary).padding(.leading, 13)
        }
    }

    /// Summary / action items, only when the trail carries them (upstream
    /// reserves the fields; S2 wires the real producer).
    @ViewBuilder
    private func recorderExtras(trailer lines: [String]) -> some View {
        let extras = lines.filter {
            $0.localizedCaseInsensitiveContains("action item") || $0.localizedCaseInsensitiveContains("summary:")
        }
        if !extras.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Summary / actions").font(.caption2.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                ForEach(Array(extras.prefix(6).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption2).foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.leading, 33)
        }
    }

    /// Follow-up row, rendered only once the engine emits follow-up data on the
    /// meeting's trail (S2).
    @ViewBuilder
    private func recorderFollowUpRow(_ m: FlowsModel.Meeting) -> some View {
        let followUps = (model.meetingTrail[m.id] ?? []).filter {
            $0.label.localizedCaseInsensitiveContains("follow-up")
                || $0.detail.localizedCaseInsensitiveContains("follow-up")
        }
        if !followUps.isEmpty {
            let id = m.id + "-followup"
            Button {
                expandedRecorder = expandedRecorder == id ? nil : id
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.turn.up.right").font(.caption2).foregroundStyle(Theme.textTertiary)
                        .frame(width: 14)
                    Text("Follow-up").font(.caption2).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                .padding(.leading, 13)
            }
            .buttonStyle(.plain)
            if expandedRecorder == id {
                Text(followUps.map(\.detail).joined(separator: "\n")).font(.caption2)
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 33)
            }
        }
    }

    /// Trail-styled single line (live suggestion).
    private func recorderLineRow(icon: String, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.caption2).foregroundStyle(Theme.textTertiary).frame(width: 14)
            Text(text).font(.caption2).foregroundStyle(Theme.textSecondary).lineLimit(2)
        }
        .padding(.leading, 13)
    }

    private func recorderTint(_ phase: RecorderSession.Phase) -> Color {
        switch phase {
        case .joining: return Theme.warning
        case .live: return Theme.success
        case .ended, .failed: return Theme.textTertiary
        }
    }

    /// The connect handoff: a dedicated Hermes chat that asks for this
    /// deployment's gateway URL + API token; the answer is pasted into the
    /// fields above. Same handoff path -- bot picker, NEW session, the hunt
    /// instructions ride the card's hidden payload.
    private func connectRecorderWithHermes() {
        presentHandoff(FlowsHandoff(
            title: "Connect recorder",
            pickerTitle: "New chat",
            line: "Find my meeting-recorder gateway URL and token.",
            card: FlowContextCard(briefTitle: "Recorder setup", payload: [
                "task": "Recorder setup: I want meeting transcripts in the app. Find the self-hosted Vexa gateway base URL and its API token on my machine (the deployment notes or `make token` output in the vexa checkout). Reply with just the URL and the token on two lines, so I can paste them into the recorder fields in Tasks > Meetings.",
            ]),
            kind: "record",
            suggestBot: nil))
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
            Text("Lands as a suggested rule, approved like any other change.")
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
                Text("Connect a machine in Settings, then pull to refresh.")
                    .font(.footnote).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                Button { showSettings = true } label: {
                    Label("Open Settings", systemImage: "gearshape")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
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
/// (the last lines of state/runs.jsonl that belong to this flow).
/// Edit hands the flow to Hermes in chat: the button pre-fills a focused
/// brief and Hermes applies changes via console flow-update requests.
struct FlowDetailView: View {
    let model: FlowsModel
    let flowID: String
    @Environment(AppStore.self) private var store
    @Environment(\.openChatRoute) private var openRoute
    @State private var trace: [FlowsModel.TraceRun]?
    @State private var expandedRun: String?
    @State private var log: [FlowsModel.RunLine] = []
    @State private var logLoading = false
    @State private var busyAction: String?
    @State private var timedOutAction: String?
    @State private var actionNote: String?

        private var flow: FlowsModel.Flow? { model.flows.first(where: { $0.id == flowID }) }

    var body: some View {
        List {
            if let flow {
                actionSection
                Section("Last run") {
                    if let r = flow.lastRun {
                        HStack {
                            Text("Status")
                            Spacer()
                            StatusDot(label: r.status?.isEmpty == false ? r.status! : "unknown",
                                      color: runStatusColor(r.status))
                        }
                        if let d = FlowsModel.date(r.updated) {
                            LabeledContent("When", value: d.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
                        } else if let u = r.updated, !u.isEmpty {
                            LabeledContent("When", value: u)
                        }
                        LabeledContent("Steps done", value: "\(r.stepsDone)")
                    } else {
                        Text("Not run yet.").font(.footnote).foregroundStyle(Theme.textSecondary)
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
                    Text("Edits apply as task-update requests via chat.")
                }

                if let runs = trace, !runs.isEmpty {
                    Section("Activity") {
                        ForEach(runs) { run in
                            TraceRunRow(run: run,
                                        expanded: expandedRun == run.id) {
                                expandedRun = expandedRun == run.id ? nil : run.id
                            }
                            .listRowBackground(Theme.surface)
                        }
                    }
                } else {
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
                }
            } else {
                Text("Gone from the snapshot. Pull to refresh.").font(.footnote).foregroundStyle(Theme.textSecondary)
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
        .sheet(item: $handoff) { plan in
            TaskTargetPicker(defaultBot: handoffDefaultBot(plan),
                             context: plan.line, title: plan.pickerTitle) { bot in
                performHandoff(plan, bot: bot)
            }
        }
        .overlay { if logLoading && log.isEmpty && (trace?.isEmpty ?? true) { ProgressView().tint(Theme.textSecondary) } }
    }

    private func runStatusColor(_ s: String?) -> Color {
        guard let s, !s.isEmpty else { return Theme.textTertiary }
        if s.contains("error") { return Theme.danger }
        return Theme.success
    }

    // MARK: Edit with Hermes

    /// The flow's live config as JSON - now carried by the chat handoff's
    /// context card (`FlowContextCard.jsonPayload`) instead of the draft.

    /// Edit opens the Hermes chat with a one-line human brief plus the flow
    /// context card (name, step chips, mailboxes, state); the config JSON rides
    /// with the sent message, never in the visible prefill. Hermes applies the
    /// accepted changes itself by writing console flow-update requests.
    /// Editing: same handoff path as creation -- bot picker, NEW session, one
    /// visible line; the flow's live config rides the context card and the
    /// editing etiquette rides its hidden `task` note.
    @State private var handoff: FlowsHandoff?

    private func presentHandoff(_ plan: FlowsHandoff) {
        Haptics.tap()
        handoff = plan
    }

    private func editWithHermes() {
        guard let flow else { return }
        let brief = """
        Editing flow \(flow.name) (`\(flow.id)`) - tell me what to change. Its current config is in the flow config JSON below. Keep replies under 3 lines, focused only on editing this flow; propose the exact config change; ask me a follow-up only when truly ambiguous; confirm each applied change in one line. If the watch or reply mailbox is missing or unclear, confirm it with me before applying. Apply accepted changes with a console flow-update request (action "update", flow `\(flow.id)`). When finished, end with a line "Done editing" followed by the full final config as one line of JSON.
        """
        if flow.lastRun == nil {
            presentHandoff(FlowsHandoff(
                title: "Edit \(flow.name)",
                pickerTitle: "Edit task",
                line: "Tune \(flow.name) with me — it's new, so we shape it together.",
                card: FlowContextCard(slug: flow.id, name: flow.name, steps: flow.steps,
                                      stepsRaw: flow.stepsJSON, watch: flow.watch, reply: flow.reply,
                                      enabled: model.effectiveEnabled(flow),
                                      taskNote: "Quick context: a task watches a mailbox, matches messages, and runs steps in order - this one is new, so we are shaping it together.\n" + brief),
                kind: "edit",
                suggestBot: flow.bot))
        } else {
            presentHandoff(FlowsHandoff(
                title: "Edit \(flow.name)",
                pickerTitle: "Edit task",
                line: "Tune \(flow.name) with me — tell me what to change.",
                card: FlowContextCard(slug: flow.id, name: flow.name, steps: flow.steps,
                                      stepsRaw: flow.stepsJSON, watch: flow.watch, reply: flow.reply,
                                      enabled: model.effectiveEnabled(flow),
                                      taskNote: brief),
                kind: "edit",
                suggestBot: flow.bot))
        }
    }

    /// Best-fit bot for the edit: the flow's own bot, then the defaults.
    private func handoffDefaultBot(_ plan: FlowsHandoff) -> Bot? {
        if let name = plan.suggestBot?.lowercased() {
            let named = store.machines.compactMap { $0.bot(named: name) }.first
            if let named { return named }
        }
        let signedIn = store.machines.first(where: { $0.isSignedIn })
        return model.machine?.pulseDefault ?? signedIn?.pulseDefault
            ?? signedIn?.bots.first ?? model.machine?.bots.first
    }

    private func performHandoff(_ plan: FlowsHandoff, bot: Bot) {
        store.openBotChat(bot, sessionID: nil, side: true, fresh: true)
        openRoute(.side(bot, sessionID: nil, title: "New chat"))
        let card = plan.card
        let line = plan.line
        Task {
            var sent = false
            for _ in 0..<20 {
                if let chat = store.chat, chat.bot.id == bot.id, chat.isSideChat,
                   store.machine(bot.machineID)?.isConnected == true {
                    chat.flowContext = card
                    await chat.send(line)
                    sent = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            if !sent, let chat = store.chat, chat.bot.id == bot.id {
                chat.flowContext = card
                chat.draft = line
            }
            if sent {
                model.logBotChoice(kind: "edit", botName: bot.name)
            }
        }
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
        trace = await model.loadTrace(flowID: flowID)
        // no trace file (older engine) or nothing recorded yet: raw run log
        if trace?.isEmpty ?? true {
            log = await model.runLog(flowID: flowID, flowName: flow?.name)
        }
    }

    // MARK: Test / Re-run (flows-polish S3)

    /// Compact one-shot actions: Test = dry-run (nothing saved, nothing sent),
    /// Re-run = execute for real. Both drop a request into `console/requests/`;
    /// the spinner turns until the flow's trace shows the new run, with a
    /// timeout dot when the engine hasn't picked the request up.
    private var actionSection: some View {
        Section {
            HStack(spacing: 10) {
                actionButton("Test", icon: "wand.and.stars", key: "test", tint: Color.accentColor) {
                    ["action": "test", "flow": flowID]
                }
                actionButton("Re-run", icon: "arrow.clockwise", key: "rerun", tint: Theme.success) {
                    ["action": "rerun", "flow": flowID, "force": true]
                }
            }
            if timedOutAction != nil {
                StatusDot(label: "Timed out waiting for the engine", color: Theme.danger, inline: true)
            }
            if let actionNote {
                Text(actionNote).font(.caption).foregroundStyle(Theme.textSecondary)
            }
        } header: {
            Text("Try it")
        } footer: {
            Text("Test = dry-run. Re-run = execute for real.")
        }
    }

    private func actionButton(_ title: String, icon: String, key: String, tint: Color,
                              payload: @escaping () -> [String: Any]) -> some View {
        Button {
            guard busyAction == nil else { return }
            Haptics.tap()
            busyAction = key
            timedOutAction = nil
            actionNote = nil
            Task { await runAction(key, payload()) }
        } label: {
            HStack(spacing: 5) {
                if busyAction == key {
                    ProgressView().tint(tint)
                } else if timedOutAction == key {
                    Image(systemName: "exclamationmark.circle")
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
        .disabled(busyAction != nil)
    }

    private func runAction(_ key: String, _ payload: [String: Any]) async {
        let before = trace?.first?.id
        guard await model.send(payload) else {
            busyAction = nil
            return
        }
        // the engine applies requests on its next cycle: poll the stored trace
        // until this run shows up, then refresh the whole view around it
        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            let fresh = await model.loadTrace(flowID: flowID)
            if let fresh, !fresh.isEmpty, fresh.first?.id != before {
                trace = fresh
                expandedRun = fresh.first?.id
                busyAction = nil
                return
            }
        }
        busyAction = nil
        timedOutAction = key
        actionNote = "No new trace entry yet. Pull to refresh."
    }
}

/// One row of the execution trace: collapsed = dot + when/who + a mini dot per
/// step; tapped = the per-step outcome trail. No walls of text.
private struct TraceRunRow: View {
    let run: FlowsModel.TraceRun
    let expanded: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onToggle) {
                HStack(spacing: 10) {
                    StatusDot(label: run.status.isEmpty ? "run" : run.status,
                              color: statusColor(run.status), opensLeft: false)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(when).font(.footnote.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                            if run.trigger != "live" {
                                Text(run.trigger).font(.caption2.weight(.semibold))
                                    .foregroundStyle(Theme.textSecondary)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Theme.surfaceRaised, in: Capsule())
                            }
                        }
                        if !headline.isEmpty {
                            Text(headline).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 3) {
                        ForEach(Array(run.steps.enumerated()), id: \.offset) { _, s in
                            Circle().fill(stepColor(s.status)).frame(width: 6, height: 6)
                        }
                        if run.steps.isEmpty {
                            Circle().fill(Theme.textTertiary).frame(width: 6, height: 6)
                        }
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                }
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(run.steps.enumerated()), id: \.offset) { _, s in
                        HStack(alignment: .top, spacing: 8) {
                            StatusDot(label: "\(s.step) · \(s.status)",
                                      color: stepColor(s.status), opensLeft: false)
                                .padding(.top, 1)
                            if !s.note.isEmpty {
                                Text(inlineMarkdown(s.note)).font(.caption).foregroundStyle(Theme.textSecondary)
                            }
                        }
                    }
                    if run.steps.isEmpty {
                        Text("No step detail.")
                            .font(.caption).foregroundStyle(Theme.textTertiary)
                    }
                }
                .padding(.leading, 17)
                .transition(.opacity)
            }
        }
        .padding(.vertical, 1)
    }

    private var when: String {
        if let d = FlowsModel.date(run.ts) {
            return d.formatted(.dateTime.day().month(.abbreviated).hour().minute().second())
        }
        return run.ts.isEmpty ? "Run" : run.ts
    }

    private var headline: String {
        var parts: [String] = []
        if !run.sender.isEmpty { parts.append(run.sender) }
        if !run.subject.isEmpty { parts.append(run.subject) }
        return parts.joined(separator: " · ")
    }

    private func statusColor(_ s: String) -> Color {
        if s.contains("error") { return Theme.danger }
        if s.isEmpty || s == "matched" { return Color.accentColor }
        return Theme.success
    }

    private func stepColor(_ s: String) -> Color {
        switch s {
        case "ok": return Theme.success
        case "error": return Theme.danger
        case "skipped": return Theme.warning
        default: return Theme.textTertiary
        }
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
                    Text(inlineMarkdown(outcome)).font(.caption).foregroundStyle(Theme.textSecondary)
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
                        Text(inlineMarkdown(p)).font(.footnote).foregroundStyle(Theme.textSecondary)
                    }
                    if item.confirmDelete {
                        Toggle("Delete old files on this run", isOn: $confirmDelete).tint(Theme.success)
                    }
                    runButton
                } header: {
                    Text("Run")
                } footer: {
                    Text(item.confirmDelete
                         ? "Nothing deletes until this run is confirmed."
                         : "Summaries and deletion proposals; it never deletes on its own.")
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
                        Text("Reused by the next run.")
                    }
                }

                if let runs = detail?.runs, !runs.isEmpty {
                    Section {
                        ForEach(runs.indices.reversed(), id: \.self) { i in
                            Text(inlineMarkdown(runs[i])).font(.caption2).foregroundStyle(Theme.textSecondary)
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

/// A staged chat handoff (Tasks -> Hermes): the ONE visible line, the hidden
/// context card, the action kind used for the `bot_choice` learning event, and
/// the engine's bot hint. The picker sheet is the last gate; sending always
/// starts a NEW chat session.
struct FlowsHandoff: Identifiable {
    let id = UUID()
    var title: String
    /// The picker sheet's navigation title ("New task" / "New chat").
    var pickerTitle: String
    var line: String
    var card: FlowContextCard?
    var kind: String
    var suggestBot: String?
    var autoSend: Bool = true
}

/// Task state, one dot: quiet gray when off, breathing accent while listening,
/// green ran clean, amber needs-you.
enum FlowRunState {
    case idle, listening, ran, needsYou
}

/// The state dot with a breathing halo while the task is listening.
private struct FlowStateDot: View {
    let state: FlowRunState
    @State private var breath = false

    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
            .overlay(
                Circle().stroke(color, lineWidth: 1.5)
                    .scaleEffect(breath ? 2.1 : 1.3)
                    .opacity(state == .listening ? (breath ? 0.05 : 0.55) : 0)
            )
            .onAppear {
                guard state == .listening else { return }
                withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { breath = true }
            }
    }

    private var color: Color {
        switch state {
        case .idle: return Theme.textTertiary.opacity(0.55)
        case .listening: return Color.accentColor
        case .ran: return Theme.success
        case .needsYou: return Theme.warning
        }
    }
}

/// Seven days of runs as beads, one column per day; tap a day with runs and
/// the newest one-line result expands under the strip. Shapes, not log lines.
private struct FlowBeads: View {
    let runs: [FlowsModel.RunLine] // newest first
    @State private var picked: Date?
    private let cal = Calendar.current

    private var days: [Date] {
        let today = cal.startOfDay(for: Date())
        return (0..<7).reversed().compactMap { cal.date(byAdding: .day, value: -$0, to: today) }
    }

    private func runsOn(_ day: Date) -> [FlowsModel.RunLine] {
        runs.filter { r in
            guard let t = FlowsModel.date(r.ts) else { return false }
            return cal.isDate(t, inSameDayAs: day)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 0) {
                ForEach(days, id: \.self) { day in
                    let dayRuns = runsOn(day)
                    VStack(spacing: 2) {
                        Text(day, format: .dateTime.weekday(.narrow))
                            .font(.system(size: 8))
                            .foregroundStyle(cal.isDateInToday(day) ? Theme.textSecondary : Theme.textTertiary.opacity(0.7))
                        HStack(spacing: 2) {
                            ForEach(dayRuns.prefix(3)) { r in
                                Circle()
                                    .fill(r.outcome.contains("error") ? Theme.warning : Theme.success)
                                    .frame(width: 5, height: 5)
                            }
                            if dayRuns.count > 3 {
                                Text("+\(dayRuns.count - 3)")
                                    .font(.system(size: 7)).foregroundStyle(Theme.textTertiary)
                            }
                        }
                        .frame(height: 7)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard !dayRuns.isEmpty else { return }
                        picked = picked == day ? nil : day
                    }
                }
            }
            if let day = picked, let newest = runsOn(day).first {
                Text(beadLine(newest))
                    .font(.caption2).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(runs.isEmpty ? "No runs yet" : "\(runs.count) runs in the last weeks")
    }

    private func beadLine(_ r: FlowsModel.RunLine) -> String {
        var parts: [String] = []
        if let d = FlowsModel.date(r.ts) {
            parts.append(d.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
        }
        if !r.outcome.isEmpty { parts.append(r.outcome) }
        if let det = r.detail, !det.isEmpty {
            parts.append(det)
        } else if let first = r.actions.first, !first.isEmpty {
            parts.append(first)
        }
        return parts.isEmpty ? "ran" : parts.joined(separator: " · ")
    }
}

/// The week volume as a ring + number: "47 matched this week" is a number
/// with a ring, not rows.
private struct WeekRing: View {
    let count: Int

    var body: some View {
        ZStack {
            Circle().stroke(Theme.textTertiary.opacity(0.25), style: StrokeStyle(lineWidth: 5))
            Circle()
                .trim(from: 0, to: count == 0 ? 0 : min(1, Double(count) / 40))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(count)")
                .font(.footnote.weight(.semibold)).monospacedDigit()
                .foregroundStyle(Theme.textPrimary)
        }
        .frame(width: 44, height: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(count) runs this week")
    }
}

/// One learned-feed card. Title <= a line, evidence <= a line; the facets
/// (sender, when) expand in place on tap. Run now / Keep, then it's gone.
private struct FeedCardRow: View {
    let card: FlowsModel.FeedCard
    let expanded: Bool
    let onToggle: () -> Void
    let onRun: () -> Void
    let onKeep: () -> Void

    private var icon: String {
        switch card.kind {
        case "meeting": return "calendar"
        case "record": return "mic"
        case "reminder": return "bell"
        default: return "envelope"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onToggle) {
                HStack(spacing: 12) {
                    Image(systemName: icon)
                        .font(.body).foregroundStyle(Color.accentColor)
                        .frame(width: 28, height: 28)
                        .background(Color.accentColor.opacity(0.13),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.title)
                            .font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                            .lineLimit(2)
                        if !card.evidence.isEmpty {
                            Text(card.evidence)
                                .font(.caption).foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2).foregroundStyle(Theme.textTertiary)
                }
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 3) {
                    if !card.sender.isEmpty {
                        Label("from \(card.sender)", systemImage: "person.crop.circle")
                            .font(.caption2).foregroundStyle(Theme.textTertiary)
                    }
                    if let d = FlowsModel.date(card.ts) {
                        Label(d.formatted(.dateTime.day().month(.abbreviated).hour().minute()),
                              systemImage: "clock")
                            .font(.caption2).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            HStack(spacing: 10) {
                handoffCapsule("Run now", icon: "paper.plane.fill", prominent: true, action: onRun)
                handoffCapsule("Keep", icon: "folder.badge.plus", prominent: false, action: onKeep)
            }
        }
        .padding(.vertical, 2)
    }
}

/// The shared handoff capsule (Run now / Keep / Chat / Enter password):
/// one voice for every chat-handoff affordance on the Tasks tab.
func handoffCapsule(_ title: String, icon: String, prominent: Bool,
                    action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Label(title, systemImage: icon)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(prominent ? Color.accentColor.opacity(0.16) : Theme.textTertiary.opacity(0.13),
                        in: Capsule())
            .foregroundStyle(prominent ? Color.accentColor : Theme.textSecondary)
    }
    .buttonStyle(.plain)
}

/// Pick which bot runs a handoff (the standing rule: best-fit bot suggested,
/// user-changeable, and the handoff itself always starts a new session).
private struct TaskTargetPicker: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let defaultBot: Bot?
    /// The prefilled first message, shown above the list so the choice is
    /// made with the message in view.
    var context: String? = nil
    var title: String = "New task"
    let onPick: (Bot) -> Void

    var body: some View {
        NavigationStack {
            List {
                if let context, !context.isEmpty {
                    Section {
                        Text(context).font(.footnote).foregroundStyle(Theme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    } header: {
                        Text("First message")
                    }
                }
                ForEach(store.machines.filter(\.isShownConnected)) { m in
                    Section(store.machines.count > 1 ? m.label : title) {
                        ForEach(m.bots) { b in
                            Button {
                                dismiss()
                                onPick(b)
                            } label: {
                                HStack(spacing: 12) {
                                    BotAvatar(bot: b, size: 34)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(b.displayName).foregroundStyle(Theme.textPrimary)
                                            if b.id == defaultBot?.id {
                                                Text("Suggested").font(.caption2.weight(.semibold))
                                                    .foregroundStyle(Color.accentColor)
                                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                                    .background(Color.accentColor.opacity(0.13), in: Capsule())
                                            }
                                        }
                                        if !b.title.isEmpty {
                                            Text(b.title).font(.caption).foregroundStyle(Theme.textTertiary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } } }
        }
        .tint(Theme.textPrimary)
        .presentationDetents([.medium, .large])
        .presentationBackground(Theme.background)
        // Single bot: no choice to make, straight to the handoff.
        .onAppear {
            let bots = store.allBots
            if bots.count == 1, let only = bots.first {
                dismiss()
                onPick(only)
            }
        }
    }
}
