import Foundation
import CryptoKit
import Observation

// MARK: - Artifacts (markdown files and HTML mini-apps the agent writes)

enum ArtifactKind: String, Codable, Hashable {
    case markdown, html

    init?(path: String) {
        let l = path.lowercased()
        if l.hasSuffix(".md") || l.hasSuffix(".markdown") { self = .markdown }
        else if l.hasSuffix(".html") || l.hasSuffix(".htm") { self = .html }
        else { return nil }
    }
}

/// One file a single tool call wrote or edited, as the chat card shows it. The path is as the tool got it
/// (maybe relative to the chat's working folder); `ArtifactLogic.resolve` turns it into the machine path.
struct ArtifactRef: Hashable, Identifiable {
    var id: String { path }
    let path: String
    let kind: ArtifactKind
    /// The first lines of what was written (empty for an edit, which only carries the changed part).
    let preview: String
    /// Changed by a patch rather than written whole (or written more than once in the reply).
    let edited: Bool

    var name: String { (path as NSString).lastPathComponent }
}

struct ArtifactVersion: Codable, Hashable {
    var id: String
    var at: Double
    var byPhone: Bool
    /// The file as of this call; nil when it couldn't be captured (or was too big to keep).
    var content: String?
}

struct Artifact: Codable, Hashable, Identifiable {
    var id: String { path }
    /// Resolved path on the machine.
    var path: String
    var kind: ArtifactKind
    var firstSeen: Double
    var versions: [ArtifactVersion] = []
    /// Last copy read from the machine: what the latest step shows, and the offline fallback.
    var current: String?
    var currentAt: Double?
    var truncated = false

    var name: String { (path as NSString).lastPathComponent }
    /// Best known content of the newest version.
    var latestContent: String? { current ?? versions.last?.content }
}

struct ArtifactState: Codable, Hashable {
    var artifacts: [Artifact] = []
    var selected: String?
    var expanded = false
    /// Something arrived while the panel was collapsed.
    var unseen = false
    var seenTools: [String] = []
}

/// The pure part: detection, ingest, versions, caps. Mirrored 1:1 in Android's model/Artifacts.kt.
enum ArtifactLogic {
    // The directory is unique to the signed-in machine. Frame each UTF-8 component
    // so profile/session boundaries and punctuation cannot collide.
    static func cacheKey(profile: String, session: String) -> String {
        let framed = String(profile.utf8.count) + ":" + profile + session
        return SHA256.hash(data: Data(framed.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static let tools: Set<String> = ["write_file", "patch", "edit_file"]
    static let maxArtifacts = 30
    static let maxVersions = 20
    static let maxSnapshot = 200_000
    static let maxTotal = 2_000_000
    static let maxSeenTools = 2_000

    static func args(_ s: String) -> JSONValue? {
        guard let d = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: d)
    }

    /// Every artifact file one call touched (V4A patches can name several).
    static func paths(name: String, args raw: String) -> [String] {
        guard tools.contains(name), mentionsArtifact(raw), let o = args(raw) else { return [] }
        let p = (o["path"]?.string ?? o["file_path"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty { return ArtifactKind(path: p) == nil ? [] : [p] }
        guard let patch = o["patch"]?.string else { return [] }
        return v4aPaths(patch)
    }

    /// Cheap check before parsing the args JSON (chats re-scan their tools on every update).
    static func mentionsArtifact(_ raw: String) -> Bool {
        [".md", ".markdown", ".htm"].contains { raw.range(of: $0, options: .caseInsensitive) != nil }
    }

    static func v4aPaths(_ patch: String) -> [String] {
        var out: [String] = []
        for line in patch.split(separator: "\n") {
            for prefix in ["*** Add File:", "*** Update File:"] where line.hasPrefix(prefix) {
                let p = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if ArtifactKind(path: p) != nil, !out.contains(p) { out.append(p) }
            }
        }
        return out
    }

    /// The tool result says it failed (`{"error": …}` or `{"success": false}`). Empty / non-JSON results count as success.
    static func failed(_ result: String) -> Bool {
        guard result.hasPrefix("{"), let o = args(result) else { return false }
        if let e = o["error"]?.string, !e.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        return o["success"]?.bool == false
    }

    /// Cards for one reply: one per file, in the order first touched.
    static func refs(_ tools: [ToolActivity]) -> [ArtifactRef] {
        var out: [ArtifactRef] = []
        for t in tools where t.done && !t.isError && !failed(t.result) {
            let content = t.name == "write_file" ? (args(t.args)?["content"]?.string ?? "") : ""
            for p in paths(name: t.name, args: t.args) {
                guard let kind = ArtifactKind(path: p) else { continue }
                let preview = previewLines(content, kind: kind)
                if let i = out.firstIndex(where: { $0.path == p }) {
                    out[i] = ArtifactRef(path: p, kind: kind, preview: preview.isEmpty ? out[i].preview : preview, edited: true)
                } else {
                    out.append(ArtifactRef(path: p, kind: kind, preview: preview, edited: t.name != "write_file"))
                }
            }
        }
        return out
    }

    static func previewLines(_ text: String, kind: ArtifactKind, max: Int = 3) -> String {
        if kind == .html {
            if let r = text.range(of: "<title[^>]*>([^<]*)</title>", options: [.regularExpression, .caseInsensitive]) {
                let t = text[r].replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return String(t.prefix(120)) }
            }
            return text.isEmpty ? "" : "Interactive page"
        }
        return text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") && !$0.hasPrefix("---") }
            .prefix(max)
            .map { String($0.replacingOccurrences(of: "^#+\\s*", with: "", options: .regularExpression).prefix(120)) }
            .joined(separator: "\n")
    }

    /// The path on the machine: tool paths may be relative to the chat's working folder.
    static func resolve(_ path: String, cwd: String?) -> String {
        if path.hasPrefix("/") || path.hasPrefix("~") { return path }
        guard let cwd, !cwd.isEmpty else { return path }
        var rel = path
        while rel.hasPrefix("./") { rel.removeFirst(2) }
        return cwd.hasSuffix("/") ? cwd + rel : cwd + "/" + rel
    }

    /// What one call left in the file, when the call itself says (write) or can be replayed (replace patch).
    static func content(name: String, args raw: String, previous: String?) -> String? {
        guard let o = args(raw) else { return nil }
        if name == "write_file" { return o["content"]?.string }
        guard name == "patch", (o["mode"]?.string ?? "replace") == "replace",
              let prev = previous, let old = o["old_string"]?.string, !old.isEmpty,
              let new = o["new_string"]?.string, prev.contains(old) else { return nil }
        if o["replace_all"]?.bool == true { return prev.replacingOccurrences(of: old, with: new) }
        guard let r = prev.range(of: old) else { return nil }
        return prev.replacingCharacters(in: r, with: new)
    }

    struct IngestResult {
        var state: ArtifactState
        /// Resolved paths whose newest version has no content yet (read them from the machine).
        var fetch: [String] = []
        /// Newest path that got a new version in this pass.
        var newest: String?
        var added = false
    }

    /// Adds a version for every finished, successful artifact call not seen before.
    /// `older`: the tools come from an earlier transcript page, so their versions go in front.
    static func ingest(_ s0: ArtifactState, tools: [ToolActivity], cwd: String?, now: Double,
                       live: Bool, older: Bool = false) -> IngestResult {
        var s = s0
        var seen = Set(s.seenTools)
        var res = IngestResult(state: s)
        var front: [String: [ArtifactVersion]] = [:]
        for t in tools where t.done && !seen.contains(t.id) {
            let ps = paths(name: t.name, args: t.args)
            guard !ps.isEmpty else { continue }
            if t.isError || failed(t.result) { seen.insert(t.id); s.seenTools.append(t.id); continue }
            seen.insert(t.id); s.seenTools.append(t.id)
            for (n, raw) in ps.enumerated() {
                guard let kind = ArtifactKind(path: raw) else { continue }
                let path = resolve(raw, cwd: cwd)
                let vid = n == 0 ? t.id : "\(t.id)#\(n)"
                let i: Int
                if let j = s.artifacts.firstIndex(where: { $0.path == path }) { i = j } else {
                    s.artifacts.append(Artifact(path: path, kind: kind, firstSeen: now)); i = s.artifacts.count - 1
                    res.added = true
                }
                if older {
                    let prev = front[path]?.last?.content
                    let c = ps.count == 1 ? content(name: t.name, args: t.args, previous: prev) : nil
                    front[path, default: []].append(ArtifactVersion(id: vid, at: now, byPhone: false, content: c))
                } else {
                    let prev = s.artifacts[i].latestContent
                    let c = ps.count == 1 ? content(name: t.name, args: t.args, previous: prev) : nil
                    s.artifacts[i].versions.append(ArtifactVersion(id: vid, at: now, byPhone: false, content: c))
                    if let c { s.artifacts[i].current = c; s.artifacts[i].currentAt = now }
                    else if live { s.artifacts[i].current = nil; if !res.fetch.contains(path) { res.fetch.append(path) } }
                    res.newest = path
                }
            }
        }
        for (path, vs) in front { if let i = s.artifacts.firstIndex(where: { $0.path == path }) { s.artifacts[i].versions.insert(contentsOf: vs, at: 0) } }
        if !older, let path = res.newest {
            if live {
                if s.artifacts.count == 1 && s0.artifacts.isEmpty { s.expanded = true }
                s.selected = path
                if !s.expanded { s.unseen = true }
            } else if s.selected == nil {
                s.selected = path
            }
        }
        if s.selected == nil { s.selected = s.artifacts.last?.path }
        res.state = trim(s)
        return res
    }

    /// A fresh read from the machine: becomes `current`, and fills the newest version when it wasn't captured.
    static func recordRead(_ s0: ArtifactState, path: String, text: String, truncated: Bool, now: Double) -> ArtifactState {
        var s = s0
        guard let i = s.artifacts.firstIndex(where: { $0.path == path }) else { return s }
        s.artifacts[i].current = text
        s.artifacts[i].currentAt = now
        s.artifacts[i].truncated = truncated
        if !truncated, let last = s.artifacts[i].versions.indices.last, s.artifacts[i].versions[last].content == nil {
            s.artifacts[i].versions[last].content = text
        }
        return trim(s)
    }

    /// A save from the phone: a new version marked as the phone's.
    static func recordSave(_ s0: ArtifactState, path: String, text: String, now: Double, id: String) -> ArtifactState {
        var s = s0
        guard let i = s.artifacts.firstIndex(where: { $0.path == path }) else { return s }
        s.artifacts[i].versions.append(ArtifactVersion(id: id, at: now, byPhone: true, content: text))
        s.artifacts[i].current = text
        s.artifacts[i].currentAt = now
        return trim(s)
    }

    /// Caps: artifacts per chat, versions per artifact, snapshot size, total content, seen ids.
    static func trim(_ s0: ArtifactState) -> ArtifactState {
        var s = s0
        while s.artifacts.count > maxArtifacts {
            guard let i = s.artifacts.firstIndex(where: { $0.path != s.selected }) else { break }
            s.artifacts.remove(at: i)
        }
        for i in s.artifacts.indices {
            if s.artifacts[i].versions.count > maxVersions { s.artifacts[i].versions.removeFirst(s.artifacts[i].versions.count - maxVersions) }
            for j in s.artifacts[i].versions.indices where (s.artifacts[i].versions[j].content?.count ?? 0) > maxSnapshot {
                s.artifacts[i].versions[j].content = nil
            }
            if (s.artifacts[i].current?.count ?? 0) > maxSnapshot * 3 { s.artifacts[i].current = nil }
            // Don't keep the same text twice: `latestContent` falls back to the newest version.
            if let c = s.artifacts[i].current, c == s.artifacts[i].versions.last?.content { s.artifacts[i].current = nil }
        }
        // Over budget: drop the oldest older-version bodies first, then the newest copies of the oldest unselected files.
        func size(_ s: ArtifactState) -> Int {
            s.artifacts.reduce(0) { $0 + ($1.current?.count ?? 0) + $1.versions.reduce(0) { $0 + ($1.content?.count ?? 0) } }
        }
        var total = size(s)
        if total > maxTotal {
            var order: [(at: Double, a: Int, v: Int)] = []
            for (a, art) in s.artifacts.enumerated() {
                for (v, ver) in art.versions.enumerated() where ver.content != nil && v < art.versions.count - 1 { order.append((ver.at, a, v)) }
            }
            for o in order.sorted(by: { $0.at < $1.at }) where total > maxTotal {
                total -= s.artifacts[o.a].versions[o.v].content?.count ?? 0
                s.artifacts[o.a].versions[o.v].content = nil
            }
            for a in s.artifacts.indices where total > maxTotal && s.artifacts[a].path != s.selected {
                total -= s.artifacts[a].current?.count ?? 0
                s.artifacts[a].current = nil
                if let v = s.artifacts[a].versions.indices.last {
                    total -= s.artifacts[a].versions[v].content?.count ?? 0
                    s.artifacts[a].versions[v].content = nil
                }
            }
        }
        if s.seenTools.count > maxSeenTools { s.seenTools.removeFirst(s.seenTools.count - maxSeenTools) }
        if let sel = s.selected, !s.artifacts.contains(where: { $0.path == sel }) { s.selected = s.artifacts.last?.path }
        return s
    }

    /// The HTML as the sandbox loads it: a CSP `<meta>` first thing after the doctype, before any page script.
    static let csp = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; media-src data: blob:; connect-src 'none'; form-action 'none'; base-uri 'none'"

    static func sandboxed(_ html: String) -> String {
        let meta = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
        var body = html
        if body.hasPrefix("\u{FEFF}") { body.removeFirst() }
        let lead = body.prefix(while: { $0.isWhitespace })
        let rest = body.dropFirst(lead.count)
        if rest.lowercased().hasPrefix("<!doctype"), let end = rest.firstIndex(of: ">") {
            return String(rest[...end]) + meta + String(rest[rest.index(after: end)...])
        }
        return meta + body
    }
}

// MARK: - Per-chat store

struct ArtifactDraft: Equatable {
    var base: String
    var text: String
    var dirty: Bool { text != base }
}

/// The artifacts of one chat: state + local file, plus in-memory editor state the panel needs.
@Observable
final class ArtifactBook {
    // Session-only. Never restore permission to control a plan from disk.
    var controlledPlans: Set<String> = []
    private(set) var state = ArtifactState()
    /// The plan step a tapped push points at (highlighted in the checklist); not saved.
    var focusStep: String?
    /// Set by the push's "Approve" action: approve this step once the plan is on screen.
    var approveStep: String?
    /// Unsaved editor text per path (`base` is what editing started from, for the conflict check).
    var drafts: [String: ArtifactDraft] = [:]
    /// Version being viewed per path (nil = latest).
    var viewing: [String: Int] = [:]
    /// Source / Edit mode per path.
    var editing: Set<String> = []
    /// Paths updated while another one had unsaved edits (a dot on their chip).
    var dotted: Set<String> = []
    /// Last fresh read failed for this path (showing the cached copy).
    var offline: Set<String> = []
    /// A one-file book (a path a reply mentions), not saved and not a chat's panel.
    private(set) var isSingle = false

    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private(set) var key: String?

    init() {}

    /// A one-file book for paths mentioned in replies (not saved).
    init(single path: String) {
        if let kind = ArtifactKind(path: path) {
            state.artifacts = [Artifact(path: path, kind: kind, firstSeen: Date().timeIntervalSince1970)]
            state.selected = path
            state.expanded = true
        }
        isSingle = true
    }

    var isEmpty: Bool { state.artifacts.isEmpty }
    var artifacts: [Artifact] { state.artifacts }
    var selected: Artifact? { state.artifacts.first { $0.path == state.selected } ?? state.artifacts.last }
    var expanded: Bool { state.expanded }
    var unseen: Bool { state.unseen }

    static func directory(machineID: UUID) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("artifacts", isDirectory: true)
            .appendingPathComponent(machineID.uuidString, isDirectory: true)
    }

    static func fileURL(machineID: UUID, key: String) -> URL {
        let safe = key.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        return directory(machineID: machineID).appendingPathComponent("\(safe).json")
    }

    /// Opens this chat's saved artifacts once its session id is known; anything ingested before is merged in.
    func bind(machineID: UUID, key: String) {
        guard self.key != key else { return }
        if self.key != nil {
            // A different chat now: start clean rather than carrying the old one's artifacts over.
            controlledPlans = []; state = ArtifactState(); drafts = [:]; viewing = [:]; editing = []; dotted = []; offline = []
        }
        self.key = key
        let url = Self.fileURL(machineID: machineID, key: key)
        fileURL = url
        if let d = try? Data(contentsOf: url), var saved = try? JSONDecoder().decode(ArtifactState.self, from: d) {
            let known = Set(saved.seenTools)
            for a in state.artifacts {
                if let i = saved.artifacts.firstIndex(where: { $0.path == a.path }) {
                    saved.artifacts[i].versions += a.versions.filter { v in !known.contains(v.id.components(separatedBy: "#")[0]) }
                } else { saved.artifacts.append(a) }
            }
            saved.seenTools += state.seenTools.filter { !known.contains($0) }
            if saved.selected == nil { saved.selected = state.selected }
            state = ArtifactLogic.trim(saved)
        }
        persist()
    }

    /// Returns the paths to read from the machine (newest version not captured).
    @discardableResult
    func ingest(_ tools: [ToolActivity], cwd: String?, live: Bool, older: Bool = false) -> [String] {
        let before = state
        let r = ArtifactLogic.ingest(state, tools: tools, cwd: cwd, now: Date().timeIntervalSince1970, live: live, older: older)
        guard r.state != before else { return r.fetch }
        var next = r.state
        // Don't pull the panel away from unsaved edits: keep the selection, dot the new one.
        if live, let prev = before.selected, let newest = r.newest, newest != prev, isDirty(prev) {
            next.selected = prev
            dotted.insert(newest)
        }
        if let newest = r.newest { viewing[newest] = nil }
        state = next
        persist()
        return r.fetch
    }

    func recordRead(_ path: String, text: String, truncated: Bool) {
        offline.remove(path)
        let next = ArtifactLogic.recordRead(state, path: path, text: text, truncated: truncated, now: Date().timeIntervalSince1970)
        if next != state { state = next; persist() }
    }

    func recordSave(_ path: String, text: String) {
        state = ArtifactLogic.recordSave(state, path: path, text: text, now: Date().timeIntervalSince1970, id: "phone-\(UUID().uuidString)")
        drafts[path] = nil
        persist()
    }

    /// A plan Hermes pinned on the machine (plans/PINNED), added without a tool call. True when it's new.
    @discardableResult
    func pin(_ path: String) -> Bool {
        let (next, added) = ArtifactLogic.pin(state, path: path, now: Date().timeIntervalSince1970)
        if added { state = next; persist() }
        return added
    }

    func select(_ path: String, expand: Bool = true) {
        state.selected = path
        dotted.remove(path)
        if expand { state.expanded = true; state.unseen = false }
        persist()
    }

    func setExpanded(_ on: Bool) {
        state.expanded = on
        if on { state.unseen = false }
        persist()
    }

    func isDirty(_ path: String) -> Bool { drafts[path]?.dirty ?? false }

    /// One serial queue for every chat's file, so writes land in order (never an older state over a newer one).
    private static let io = DispatchQueue(label: "hermes.artifacts.io", qos: .utility)

    private func persist() {
        guard let url = fileURL, let data = try? JSONEncoder().encode(state) else { return }
        Self.io.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var folder = url.deletingLastPathComponent()
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }

    static func forget(machineID: UUID, key: String) {
        let url = fileURL(machineID: machineID, key: key)
        io.async { try? FileManager.default.removeItem(at: url) }
    }
    static func forgetAll(machineID: UUID) {
        let url = directory(machineID: machineID)
        io.async { try? FileManager.default.removeItem(at: url) }
    }
}
