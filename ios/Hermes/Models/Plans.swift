import Foundation

// MARK: - Plans (hermes-plan v1): self-driving plans Hermes keeps in ~/.hermes/plans/<slug>.md
//
// The file is ordinary markdown that plan.py (Hermes skill "plan-mode") owns. The app only reads the
// marker, the header "- key: value" bullets, "### S<n> · title" step headings with their bullets, and
// the "## Log" lines, and it makes three small line edits (state, approve) the same way plan.py would.
// Mirrored in Android's model/Plans.kt.

enum PlanStepStatus: String, Hashable {
    case todo, running, done, blocked, needsApproval = "needs-approval", skipped

    var label: String {
        switch self {
        case .todo: return "To do"
        case .running: return "Working"
        case .done: return "Done"
        case .blocked: return "Blocked"
        case .needsApproval: return "Needs you"
        case .skipped: return "Skipped"
        }
    }
}

enum PlanState: String, Hashable {
    case active, paused, stopped, done
    var label: String { rawValue.capitalized }
}

struct PlanStep: Identifiable, Hashable {
    var id: String
    var title: String
    var status: PlanStepStatus
    var fields: [String: String]
    var brief: String

    func field(_ k: String) -> String? {
        guard let v = fields[k]?.trimmingCharacters(in: .whitespaces), !v.isEmpty, v != "-" else { return nil }
        return v
    }
    var owner: String? { field("owner") }
    var note: String? { field("note") }
    var accept: String? { field("accept") }
    var verify: String? { field("verify") }
    var gate: String? { field("gate") }
    var started: Date? { field("started").flatMap(PlanParser.date) }
    var finished: Date? { field("finished").flatMap(PlanParser.date) }

    /// "Hermes", "Subagent · <label>", "Tick", or nil.
    var ownerLabel: String? {
        guard let o = owner else { return nil }
        if o.hasPrefix("subagent:") { return "Subagent · " + o.dropFirst("subagent:".count) }
        if o == "subagent" { return "Subagent" }
        if o.hasPrefix("tick") { return "Hermes (tick)" }
        if o == "hermes" { return "Hermes" }
        return o
    }
    var isSubagent: Bool { owner?.hasPrefix("subagent") == true }
}

struct PlanDoc: Hashable {
    var title: String
    var slug: String
    var state: PlanState
    var goal: String?
    var updated: Date?
    var steps: [PlanStep]
    var log: [String]

    var doneCount: Int { steps.filter { $0.status == .done || $0.status == .skipped }.count }
    var runningCount: Int { steps.filter { $0.status == .running }.count }
    var waitingOnYou: Int { steps.filter { $0.status == .needsApproval || $0.status == .blocked }.count }
    /// Worth polling quickly: an active plan with work still to happen.
    var isLive: Bool { state == .active && doneCount < steps.count }
    var progress: Double { steps.isEmpty ? 0 : Double(doneCount) / Double(steps.count) }
}

enum PlanParser {
    static let marker = "<!-- hermes-plan v1 -->"
    static let headerKeys: Set<String> = ["plan", "state", "goal", "owner", "chat", "created", "updated", "tick", "notify",
                                          "max-attempts", "pinged"]
    static let stepKeys: Set<String> = ["status", "owner", "after", "gate", "started", "finished", "lease", "attempts",
                                        "approved", "pinged", "accept", "verify", "note"]

    static func isPlan(_ text: String) -> Bool { text.prefix(300).contains(marker) }

    /// "- key: value" -> (key, value)
    static func field(_ line: Substring) -> (String, String)? {
        guard line.hasPrefix("- "), let colon = line.firstIndex(of: ":") else { return nil }
        let key = line[line.index(line.startIndex, offsetBy: 2)..<colon]
        guard !key.isEmpty, key.allSatisfy({ $0.isLowercase || $0 == "-" }) else { return nil }
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return (String(key), value)
    }

    /// "### S2 · Title" -> ("S2", "Title")
    static func stepHeading(_ line: Substring) -> (String, String)? {
        guard line.hasPrefix("### ") else { return nil }
        let rest = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
        guard rest.first == "S" else { return nil }
        var id = ""
        var i = rest.startIndex
        id.append(rest[i]); i = rest.index(after: i)
        while i < rest.endIndex, rest[i].isNumber || rest[i].isLowercase && id.count > 1 { id.append(rest[i]); i = rest.index(after: i) }
        guard id.count > 1 else { return nil }
        var title = rest[i...].trimmingCharacters(in: .whitespaces)
        for sep in ["·", ":", "—", "-"] where title.hasPrefix(sep) {
            title = title.dropFirst(sep.count).trimmingCharacters(in: .whitespaces)
            break
        }
        return (id, title)
    }

    static func parse(_ text: String) -> PlanDoc? {
        guard isPlan(text) else { return nil }
        var doc = PlanDoc(title: "Plan", slug: "", state: .active, goal: nil, updated: nil, steps: [], log: [])
        var section = "head"
        var cur: PlanStep?
        var briefLines: [Substring] = []
        func flush() {
            if var s = cur {
                s.brief = briefLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                doc.steps.append(s)
            }
            cur = nil
            briefLines = []
        }
        var sawTitle = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces) == marker { continue }
            if section == "head", line.hasPrefix("# "), !sawTitle {
                doc.title = line.dropFirst(2).trimmingCharacters(in: .whitespaces); sawTitle = true; continue
            }
            if line.hasPrefix("## ") {
                flush()
                let name = line.dropFirst(3).lowercased()
                section = name.hasPrefix("steps") ? "steps" : name.hasPrefix("log") ? "log" : "tail"
                continue
            }
            switch section {
            case "head":
                if let (k, v) = field(line), headerKeys.contains(k) {
                    switch k {
                    case "plan": doc.slug = v
                    case "state": doc.state = PlanState(rawValue: v.lowercased()) ?? .active
                    case "goal": doc.goal = v.isEmpty ? nil : v
                    case "updated": doc.updated = date(v)
                    default: break
                    }
                }
            case "steps":
                if let (id, title) = stepHeading(line) {
                    flush()
                    cur = PlanStep(id: id, title: title, status: .todo, fields: [:], brief: "")
                } else if cur != nil {
                    if let (k, v) = field(line), stepKeys.contains(k) {
                        cur?.fields[k] = v
                        if k == "status" { cur?.status = PlanStepStatus(rawValue: v.lowercased()) ?? .todo }
                    } else {
                        briefLines.append(line)
                    }
                }
            case "log":
                if line.hasPrefix("- ") { doc.log.append(String(line.dropFirst(2))) }
            default: break
            }
        }
        flush()
        guard !doc.steps.isEmpty, Set(doc.steps.map(\.id)).count == doc.steps.count else { return nil }
        return doc
    }

    // MARK: dates (plan.py writes ISO 8601 with minutes and an offset: 2026-12-17T16:05+07:00)

    // Only direct children of the selected profile's plans directory can be managed.
    static func pinned(_ index: String, home: String) -> [String] {
        guard home.hasPrefix("/"), !home.split(separator: "/").contains("..") else { return [] }
        let root = home + "/plans/"
        return Array(index.split(separator: "\n").compactMap { line -> String? in
            let p = line.trimmingCharacters(in: .whitespaces)
            guard p.hasPrefix(root), String(p.dropFirst(root.count)).range(
                of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,127}\.md$"#, options: .regularExpression) != nil else { return nil }
            return p
        }.prefix(12))
    }

    static func compatible(_ text: String, path: String) -> Bool {
        guard let doc = parse(text), !text.contains("\r"),
              path.hasSuffix("/" + doc.slug + ".md") else { return false }
        let lines = text.components(separatedBy: "\n")
        let headers = lines.prefix { !$0.hasPrefix("## ") }
        guard lines.filter({ $0 == marker }).count == 1,
              headers.filter({ $0.hasPrefix("- plan:") }) == ["- plan: " + doc.slug],
              headers.filter({ $0.hasPrefix("- state:") }) == ["- state: " + doc.state.rawValue] else { return false }
        return lines.filter { $0.hasPrefix("### ") }.count == doc.steps.count
            && lines.filter { $0.hasPrefix("- status:") } == doc.steps.map { "- status: " + $0.status.rawValue }
            && doc.steps.allSatisfy { $0.fields["status"] == $0.status.rawValue && !$0.title.isEmpty }
    }

    static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        // minutes only: insert ":00" seconds before the offset
        if let r = s.range(of: #"T\d{2}:\d{2}"#, options: .regularExpression) {
            return f.date(from: s.replacingCharacters(in: r, with: String(s[r]) + ":00"))
        }
        return nil
    }

    static func stamp(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f.string(from: d)
    }
    // MARK: phone edits (the same line edits plan.py makes; plan.py re-renders canonically next write)

    /// Sets the header "- state:" line and logs who did it.
    static func setState(_ text: String, to state: PlanState, now: Date = Date()) -> String {
        var lines = text.components(separatedBy: "\n")
        let head = lines.firstIndex { $0.hasPrefix("## ") } ?? lines.count
        if let i = lines[..<head].firstIndex(where: { $0.hasPrefix("- state:") }) {
            lines[i] = "- state: \(state.rawValue)"
        } else if let t = lines.firstIndex(where: { $0.hasPrefix("# ") }) {
            lines.insert("- state: \(state.rawValue)", at: t + 1)
        }
        if let i = lines.firstIndex(where: { $0.hasPrefix("- updated:") }), i < head { lines[i] = "- updated: \(stamp(now))" }
        return appendLog(lines, "plan \(state.rawValue) via authenticated mobile app", now: now)
    }

    /// Approves a needs-approval step: back to todo so the next tick starts it.
    static func approve(_ text: String, step id: String, now: Date = Date()) -> String? {
        guard let doc = parse(text), doc.state == .active,
              doc.steps.contains(where: { $0.id == id && $0.status == .needsApproval }) else { return nil }
        var lines = text.components(separatedBy: "\n")
        guard let h = lines.firstIndex(where: { stepHeading(Substring($0))?.0 == id }) else { return nil }
        var end = lines.index(after: h)
        while end < lines.count, !lines[end].hasPrefix("### "), !lines[end].hasPrefix("## ") { end += 1 }
        // drop managed fields we reset, then write the new ones right under the heading's status line
        var body = Array(lines[(h + 1)..<end]).filter { l in
            guard let (k, _) = field(Substring(l)) else { return true }
            return !["status", "lease", "pinged", "approved", "attempts", "note"].contains(k)
        }
        let insert = ["- status: todo", "- approved: \(stamp(now)) via authenticated mobile app", "- attempts: 0"]
        body.insert(contentsOf: insert, at: 0)
        lines.replaceSubrange((h + 1)..<end, with: body)
        return appendLog(lines, "\(id) · approved via authenticated mobile app", now: now)
    }

    private static func appendLog(_ lines0: [String], _ msg: String, now: Date) -> String {
        var lines = lines0
        let entry = "- \(stamp(now)) · \(msg)"
        if let l = lines.firstIndex(where: { $0.lowercased().hasPrefix("## log") }) {
            var i = l + 1
            while i < lines.count, !lines[i].hasPrefix("## ") { i += 1 }
            var j = i
            while j > l + 1, lines[j - 1].trimmingCharacters(in: .whitespaces).isEmpty { j -= 1 }
            lines.insert(entry, at: j)
        } else {
            lines += ["", "## Log", "", entry]
        }
        return lines.joined(separator: "\n")
    }
}

extension ArtifactLogic {
    /// Adds a plan file pinned on the machine to the panel (no tool call made it). New plans are selected
    /// and flagged as unseen when the panel is collapsed; an existing entry is left alone.
    static func pin(_ s0: ArtifactState, path: String, now: Double) -> (ArtifactState, Bool) {
        var s = s0
        guard !s.artifacts.contains(where: { $0.path == path }) else { return (s, false) }
        s.artifacts.append(Artifact(path: path, kind: .markdown, firstSeen: now))
        s.selected = path
        if !s.expanded { s.unseen = true }
        return (trim(s), true)
    }
}

/// User-visible times of day. Always the device's timezone and locale - never a
/// fixed zone, never UTC - so "done 9:12 PM" reads as the user's clock reads.
enum LocalTime {
    private static let short: DateFormatter = {
        let f = DateFormatter()
        f.timeZone = .current
        f.locale = .autoupdatingCurrent
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    static func time(_ d: Date) -> String { short.string(from: d) }
}
