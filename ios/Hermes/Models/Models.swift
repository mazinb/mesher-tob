import Foundation
import SwiftUI

// MARK: - Bots (Bot Mode: one bot = one Hermes profile)

struct Bot: Identifiable, Hashable {
    var id: String { "\(machineID.uuidString)::\(name)" }
    let machineID: UUID
    let name: String
    var path: String                     // profile home on the machine (memories live here)
    var displayName: String
    var title: String
    var description: String
    var model: String?
    var provider: String?
    var isDefault: Bool
    var hasAvatar: Bool
    var colorHex: String?
    /// Avatar body from the desktop's vocabulary (circle, squircle, pill, triangle, hexagon, cloud, drop).
    var shapeName: String?
    /// Set once someone picked a look, so defaults stop applying.
    var customLook: Bool
    var canonicalSessionID: String?      // the "Bot Chat" registry row (stored id)
    var canonicalResolvedID: String?     // its live compression tip
    var preview: String
    var lastActive: Date?
    var isWorking: Bool

    /// From a `profiles.list` row (`tui_gateway/contracts/profiles_*.py::ProfileRow`).
    init?(row: JSONValue, machineID: UUID) {
        guard let n = row["name"]?.string, !n.isEmpty else { return nil }
        self.machineID = machineID
        name = n
        path = row["path"]?.string ?? ""
        // Bot Mode keeps its look under ui_meta["hermes-bots"]; older phone builds wrote top-level keys.
        let legacy = row["ui_meta"]
        let meta = legacy?["hermes-bots"]?.object != nil ? legacy?["hermes-bots"] : legacy
        let dn = row["display_name"]?.string ?? ""
        displayName = dn.isEmpty ? (n == "default" ? "Hermes" : n.capitalized) : dn
        title = meta?["title"]?.string ?? legacy?["title"]?.string ?? ""
        description = row["description"]?.string ?? meta?["description"]?.string ?? ""
        model = row["model"]?.string
        provider = row["provider"]?.string
        isDefault = row["is_default"]?.bool ?? false
        hasAvatar = row["has_avatar"]?.bool ?? false
        colorHex = meta?["color"]?.string ?? legacy?["color"]?.string
        shapeName = meta?["shape"]?.string
        customLook = meta?["custom"]?.bool ?? legacy?["custom"]?.bool ?? false
        let canonical = row["canonical_session"]
        canonicalSessionID = canonical?["id"]?.string
        canonicalResolvedID = canonical?["resolved_id"]?.string
        let preview = canonical?["preview"]?.string ?? row["last_session"]?["preview"]?.string ?? ""
        self.preview = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        let ts = canonical?["last_active"]?.double ?? row["last_session"]?["last_active"]?.double
        lastActive = ts.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        let worker = row["worker_session"]?["last_active"]?.double ?? 0
        isWorking = worker > Date().timeIntervalSince1970 - 90
    }

    private var isPrimary: Bool { name.trimmingCharacters(in: .whitespaces).lowercased() == "default" }

    /// The bot's colour as RGB: its picked colour, else the desktop's hue from the name.
    var accentRGB: AvatarRGB {
        if let c = AvatarRGB(colorHex), !isPrimary || customLook { return c }
        if isPrimary { return .primary }
        return AvatarRGB(h: Double(avatarNameHash(name) % 360), s: 0.68, l: 0.58)
    }

    var accent: Color { accentRGB.color }

    /// The avatar body, as the desktop draws it (`avatar.tsx::botAppearance`).
    var shape: AvatarShape {
        if isPrimary && !customLook { return .squircle }
        return AvatarShape(rawValue: shapeName ?? "") ?? AvatarShape.allCases[Int(avatarNameHash(name) % UInt64(AvatarShape.allCases.count))]
    }
}

/// The desktop's string hash (`(h * 31 + code) >>> 0` over UTF-16), so a bot gets the same default look everywhere.
func avatarNameHash(_ text: String) -> UInt64 {
    var h: UInt64 = 0
    for u in text.utf16 { h = (h &* 31 &+ UInt64(u)) & 0xFFFF_FFFF }
    return h
}

enum AvatarShape: String, CaseIterable, Identifiable {
    case circle, squircle, pill, triangle, hexagon, cloud, drop
    var id: String { rawValue }
    static func random() -> (AvatarShape, String) { (allCases.randomElement()!, AvatarRGB.swatches.randomElement()!) }
}

/// A face colour. Stored the way the desktop stores it: `#rrggbb` or `hsl(h s% l%)`.
struct AvatarRGB: Equatable {
    var r, g, b: Double

    static let primary = AvatarRGB(r: 0x8B / 255, g: 0x5C / 255, b: 0xF6 / 255)
    /// The desktop's twelve identity hues (`PROFILE_SWATCHES`).
    static let swatches: [String] = (0..<12).map { "hsl(\($0 * 30) 68% 58%)" }

    init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }

    init(h: Double, s: Double, l: Double) {
        let c = (1 - abs(2 * l - 1)) * s
        let hp = (h.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
        let x = c * (1 - abs(hp.truncatingRemainder(dividingBy: 2) - 1))
        let (r1, g1, b1): (Double, Double, Double)
        switch Int(hp) {
        case 0: (r1, g1, b1) = (c, x, 0)
        case 1: (r1, g1, b1) = (x, c, 0)
        case 2: (r1, g1, b1) = (0, c, x)
        case 3: (r1, g1, b1) = (0, x, c)
        case 4: (r1, g1, b1) = (x, 0, c)
        default: (r1, g1, b1) = (c, 0, x)
        }
        let m = l - c / 2
        self.init(r: r1 + m, g: g1 + m, b: b1 + m)
    }

    init?(_ text: String?) {
        guard var t = text?.trimmingCharacters(in: .whitespaces), !t.isEmpty else { return nil }
        if t.hasPrefix("hsl") {
            let nums = t.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted).compactMap(Double.init)
            guard nums.count >= 3 else { return nil }
            self.init(h: nums[0], s: nums[1] / 100, l: nums[2] / 100)
            return
        }
        if t.hasPrefix("#") { t.removeFirst() }
        guard t.count == 6, let v = UInt32(t, radix: 16) else { return nil }
        self.init(r: Double((v >> 16) & 255) / 255, g: Double((v >> 8) & 255) / 255, b: Double(v & 255) / 255)
    }

    var color: Color { Color(red: r, green: g, blue: b) }
    var isDark: Bool { 0.2126 * r + 0.7152 * g + 0.0722 * b < 110.0 / 255 }
}

/// What a navigation push points at.
enum ChatRoute: Hashable {
    case bot(Bot)                                   // the bot's canonical Bot Chat
    case side(Bot, sessionID: String?, title: String) // an ordinary chat with the bot (nil = new)
    case group(machineID: UUID, roomID: String, name: String)
}

// MARK: - Group chats (hosted rooms)

struct Room: Identifiable, Hashable {
    let id: String
    let machineID: UUID
    var name: String
    var memberProfiles: [String]
    var updatedAt: Date

    init?(json: JSONValue, machineID: UUID) {
        guard let rid = json["room_id"]?.string, json["disbanded_at"]?.double == nil else { return nil }
        id = rid
        self.machineID = machineID
        name = json["name"]?.string ?? "Group"
        memberProfiles = (json["members"]?.array ?? []).compactMap { $0["profile"]?.string ?? $0["handle"]?.string }
        updatedAt = Date(timeIntervalSince1970: json["updated_at"]?.double ?? 0)
    }
}

struct RoomMessage: Identifiable, Hashable {
    let id: String
    let seq: Int
    let isUser: Bool
    let authorProfile: String?
    let authorName: String
    let text: String
    let date: Date

    /// `groups.log` events of kind `message.user` / `message.member` (others are bookkeeping).
    init?(event e: JSONValue) {
        let kind = e["kind"]?.string ?? ""
        guard ["message", "message.user", "message.member"].contains(kind) else { return nil }
        let p = e["payload"]
        let t = p?["text"]?.string ?? p?["content"]?.string ?? ""
        guard !t.isEmpty else { return nil }
        id = e["event_id"]?.string ?? UUID().uuidString
        seq = Int(e["seq"]?.double ?? 0)
        let actor = e["actor"]
        isUser = kind == "message.user" || actor?["kind"]?.string == "user"
        authorProfile = actor?["profile"]?.string
        authorName = actor?["display_name"]?.string ?? actor?["profile"]?.string ?? (isUser ? "You" : "Bot")
        text = t
        date = Date(timeIntervalSince1970: e["created_at"]?.double ?? 0)
    }
}

// MARK: - Models (LLMs)

struct ModelProvider: Identifiable, Hashable {
    var id: String { slug }
    let slug: String
    let name: String
    let models: [String]
    let authenticated: Bool

    init(slug: String, name: String, models: [String], authenticated: Bool) {
        self.slug = slug; self.name = name; self.models = models; self.authenticated = authenticated
    }

    init?(json: JSONValue) {
        guard let s = json["slug"]?.string else { return nil }
        slug = s
        name = json["name"]?.string ?? s
        models = (json["models"]?.array ?? []).compactMap(\.string)
        authenticated = json["authenticated"]?.bool ?? true
    }
}

// MARK: - Routines (cron jobs)

struct Routine: Identifiable, Hashable {
    let id: String
    var name: String
    var schedule: String
    var prompt: String
    var enabled: Bool
    var nextRun: String?
    var lastStatus: String?

    init?(row: JSONValue) {
        guard let jid = row["job_id"]?.string ?? row["id"]?.string else { return nil }
        id = jid
        name = row["name"]?.string ?? ""
        schedule = row["schedule"]?.string ?? "?"
        prompt = row["prompt_preview"]?.string ?? ""
        enabled = (row["enabled"]?.bool ?? true) && row["state"]?.string != "paused"
        nextRun = row["next_run_at"]?.string
        lastStatus = row["last_status"]?.string
    }
}

// MARK: - Messages

struct ToolActivity: Identifiable, Hashable {
    let id: String
    var name: String
    var preview: String
    var done: Bool
    var isError: Bool = false
    var args: String = ""
    var result: String = ""
}

struct ChatMessage: Identifiable, Hashable {
    enum Role: String { case user, assistant, system }

    let id: String
    var role: Role
    var text: String
    var reasoning: String = ""
    var tools: [ToolActivity] = []
    var attachments: [String] = []
    var isStreaming: Bool = false
    var thinkingStartedAt: Date?
    var thinkingDuration: TimeInterval?
    var errorText: String?
    /// Sent with Steer into a reply that was running (shown with a small label until the transcript reloads).
    var steered = false

    init(id: String = UUID().uuidString, role: Role, text: String) {
        self.id = id
        self.role = role
        self.text = text
    }

    /// Build display rows from a stored transcript. Accepts both shapes the gateway serves:
    /// raw stored rows from `GET /api/sessions/{id}/messages` (what the Webapp renders:
    /// assistant `tool_calls` + `tool` result rows, `reasoning`, compaction summaries) and
    /// the projected `TranscriptMessage` rows of `session.resume` (`text`, `context`, `args`).
    static func fromTranscript(_ raw: [JSONValue]) -> [ChatMessage] {
        var out: [ChatMessage] = []
        var toolIndex: [String: (msg: Int, tool: Int)] = [:]

        func appendToAssistant(_ idx: Int, _ build: (inout ChatMessage) -> Void) {
            if var last = out.last, last.role == .assistant {
                build(&last)
                out[out.count - 1] = last
            } else {
                var m = ChatMessage(id: "a\(idx)", role: .assistant, text: "")
                build(&m)
                out.append(m)
            }
        }

        for (idx, m) in raw.enumerated() {
            let role = m["role"]?.string ?? ""
            let kind = m["display_kind"]?.string ?? ""
            if kind == "hidden" { continue }
            let rowID = m["id"]?.string ?? m["row_id"]?.string ?? "\(idx)"
            let text = m["text"]?.string ?? (m["content"] ?? .null).messageText

            if m["_compressed_summary"]?.bool == true || kind.contains("compact") {
                var sys = ChatMessage(id: "s\(rowID)", role: .system, text: "Earlier messages were compacted")
                sys.reasoning = text
                out.append(sys)
                continue
            }

            switch role {
            case "user":
                let t = BrowserProtocol.strip(text).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty, !t.hasPrefix("[System:") else { continue }
                let split = Self.splitFileRefs(t)
                var u = ChatMessage(id: "u\(rowID)", role: .user, text: split.text)
                u.attachments = split.files
                out.append(u)

            case "assistant":
                let reasoning = m["reasoning"]?.string ?? m["reasoning_content"]?.string ?? ""
                let calls: [ToolActivity] = (m["tool_calls"]?.array ?? []).enumerated().map { i, c in
                    let fn = c["function"]
                    let args = fn?["arguments"]?.string ?? ""
                    return ToolActivity(id: c["id"]?.string ?? "t\(rowID)-\(i)",
                                        name: fn?["name"]?.string ?? c["name"]?.string ?? "tool",
                                        preview: Self.argPreview(args), done: true, args: args)
                }
                if text.isEmpty && calls.isEmpty && reasoning.isEmpty { continue }
                appendToAssistant(idx) { a in
                    if !text.isEmpty { a.text += (a.text.isEmpty ? "" : "\n\n") + text }
                    if !reasoning.isEmpty { a.reasoning += (a.reasoning.isEmpty ? "" : "\n\n") + reasoning }
                    for c in calls {
                        toolIndex[c.id] = (0, a.tools.count)
                        a.tools.append(c)
                    }
                }
                for c in calls { toolIndex[c.id] = (out.count - 1, toolIndex[c.id]?.tool ?? 0) }

            case "tool":
                let callID = m["tool_call_id"]?.string ?? ""
                let result = (m["content"] ?? .null).messageText
                if let loc = toolIndex[callID], loc.msg < out.count, loc.tool < out[loc.msg].tools.count {
                    out[loc.msg].tools[loc.tool].result = result
                } else {
                    // Projected shape: the tool row carries name / context / args itself.
                    let name = m["name"]?.string ?? m["tool_name"]?.string ?? "tool"
                    let args = m["args"].map { Self.jsonString($0) } ?? ""
                    let t = ToolActivity(id: callID.isEmpty ? "t\(rowID)" : callID, name: name,
                                         preview: m["context"]?.string ?? Self.argPreview(args),
                                         done: true, args: args, result: result)
                    appendToAssistant(idx) { $0.tools.append(t) }
                }

            case "system":
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty, !kind.isEmpty else { continue }   // only typed timeline notices
                out.append(ChatMessage(id: "s\(rowID)", role: .system, text: t))

            default:
                continue
            }
        }
        return out
    }

    /// Lifts the `@file:` references (and "[User attached …]" markers) a prompt starts with
    /// into attachment chips, so the bubble shows what you typed.
    static func splitFileRefs(_ t: String) -> (text: String, files: [String]) {
        var files: [String] = []
        var rest: [String] = []
        var leading = true
        for line in t.components(separatedBy: "\n") {
            let l = line.trimmingCharacters(in: .whitespaces)
            if leading, l.hasPrefix("@file:") {
                var v = String(l.dropFirst(6))
                if v.hasPrefix("`") || v.hasPrefix("\"") { v = String(v.dropFirst().dropLast()) }
                files.append((v as NSString).lastPathComponent)
                continue
            }
            if leading, l.hasPrefix("[User attached "), l.hasSuffix("]") {
                let inner = String(l.dropFirst(15).dropLast())
                let parts: [String] = inner.components(separatedBy: ": ")
                files.append(parts.last ?? inner)
                continue
            }
            if leading && l.isEmpty && !files.isEmpty { continue }
            leading = false
            rest.append(line)
        }
        return (rest.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), files)
    }

    static func argPreview(_ args: String) -> String {
        guard let data = args.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return String(args.prefix(80))
        }
        for key in ["command", "query", "path", "url", "name", "prompt", "goal", "text"] {
            if let v = obj[key] as? String, !v.isEmpty { return String(v.prefix(80)) }
        }
        return String(args.prefix(80))
    }

    static func jsonString(_ v: JSONValue) -> String {
        guard let d = try? JSONEncoder().encode(v) else { return "" }
        return String(decoding: d, as: UTF8.self)
    }
}

// MARK: - Prompts the agent raises mid-turn

/// A command approval. On the canonical wire it arrives as an `approval.request`
/// event (answered with `approval.respond`); on the legacy wire as a server→client
/// `approval` request (answered with a JSON-RPC result).
struct PendingApproval: Identifiable, Hashable {
    let id: String
    let command: String
    let description: String
    let choices: [String]
    let rpcID: JSONValue?
    let generation: Int?
    /// Which gate raised it: "vault-payment" is Hermes asking before it fills a saved card.
    let surface: String

    var isPaymentFill: Bool { surface == "vault-payment" }

    /// For a card fill, the card's label and the site, from "Fill payment card 'Visa' on https://shop.example".
    var paymentParts: (card: String, site: String) {
        let c = command
        guard let open = c.firstIndex(of: "'"), let close = c[c.index(after: open)...].firstIndex(of: "'") else {
            return ("your saved card", "")
        }
        let card = String(c[c.index(after: open)..<close])
        let rest = c[c.index(after: close)...]
        let site = rest.range(of: " on ").map { String(rest[$0.upperBound...]) } ?? ""
        return (card, site)
    }

    init(promptID: String, params: JSONValue, rpcID: JSONValue?, generation: Int?) {
        id = promptID
        surface = params["surface"]?.string ?? ""
        command = params["command"]?.string ?? params["path"]?.string ?? params["host"]?.string ?? ""
        description = params["description"]?.string ?? params["risk"]?.string ?? "Hermes wants to run a command."
        let raw = (params["choices"]?.array ?? []).compactMap(\.string)
        choices = raw.isEmpty ? ["once", "session", "always", "deny"] : raw
        self.rpcID = rpcID
        self.generation = generation
    }
}

/// A masked prompt the agent sends mid-task (`tui_gateway/contracts/server_requests.py`): a skill's API key,
/// a sudo password, a website login to save in the vault, a one-time code, or a password manager's master
/// password. The answer is `{value}` in the JSON-RPC response, never part of the chat.
struct SecureRequest: Identifiable, Equatable {
    enum Kind: Equatable {
        case secret(envVar: String, prompt: String)
        case sudo(command: String)
        case saveLogin(origin: String, site: String)
        case code(site: String, hint: String)
        case unlock(backend: String, name: String)
    }

    static let methods: Set<String> = ["secret", "sudo", "vault.save_login", "vault.code", "vault.unlock_prompt"]

    let id = UUID()
    let kind: Kind
    let rpcID: JSONValue
    let receivedAt = Date()

    init?(method: String, params p: JSONValue, rpcID: JSONValue) {
        self.rpcID = rpcID
        switch method {
        case "secret": kind = .secret(envVar: p["env_var"]?.string ?? "", prompt: p["prompt"]?.string ?? "")
        case "sudo": kind = .sudo(command: p["command"]?.string ?? "")
        case "vault.save_login":
            let origin = p["origin"]?.string ?? ""
            kind = .saveLogin(origin: origin, site: p["site"]?.string ?? origin)
        case "vault.code": kind = .code(site: p["site"]?.string ?? "", hint: p["hint"]?.string ?? "")
        case "vault.unlock_prompt":
            let backend = p["backend"]?.string ?? ""
            kind = .unlock(backend: backend, name: p["display_name"]?.string ?? backend)
        default: return nil
        }
    }

    /// Hermes's deadline for each prompt (gateway/session_secret_prompt.py, session_vault_prompt.py).
    var timeout: TimeInterval {
        switch kind {
        case .saveLogin, .code: return 180
        default: return 120
        }
    }

    static func == (a: SecureRequest, b: SecureRequest) -> Bool { a.id == b.id }
}

struct PendingClarify: Identifiable, Hashable {
    struct Question: Hashable {
        let qid: String
        let text: String
        let choices: [String]
        /// "Pick any": the answer is a JSON array of the picked choices.
        var multi = false
    }

    let id: String
    let questions: [Question]
    /// Answers the gateway already locked (only on a reconnect replay), by qid.
    let locked: [String: String]
    let rpcID: JSONValue?
    let generation: Int?

    init(promptID: String, params: JSONValue, rpcID: JSONValue?, generation: Int?) {
        id = promptID
        if let qs = params["questions"]?.array, !qs.isEmpty {
            questions = qs.enumerated().map { i, q in
                Question(qid: q["qid"]?.string ?? "q\(i)", text: q["question"]?.string ?? "",
                         choices: (q["choices"]?.array ?? []).compactMap(\.string),
                         multi: q["multi_select"]?.bool == true)
            }
        } else {
            questions = [Question(qid: promptID, text: params["question"]?.string ?? "",
                                  choices: (params["choices"]?.array ?? []).compactMap(\.string))]
        }
        var l: [String: String] = [:]
        if case .object(let o)? = params["answers"] {
            for (k, v) in o { if let s = v.string, !s.isEmpty { l[k] = s } }
        }
        locked = l
        self.rpcID = rpcID
        self.generation = generation
    }
}

/// What the user just answered, shown for a moment while the agent carries on.
struct ClarifyReceipt: Identifiable, Hashable {
    let id = UUID()
    let questions: [PendingClarify.Question]
    let answers: [String: String]
}

/// A clarify tool call as it sits in the transcript: the questions from its stored input and, once
/// the user has answered, what they said (the tool result). Nil while the input isn't valid JSON
/// yet (cut off or still arriving), so the caller shows the plain tool row instead.
struct ClarifyForm: Equatable {
    struct Item: Equatable {
        var text: String
        var choices: [String]
        var multi: Bool
        var status: String? = nil          // answered / skipped / unanswered, once settled
        var answers: [String] = []
    }

    var items: [Item]
    var settled: Bool

    static func parse(args: String, result: String) -> ClarifyForm? {
        guard let data = args.data(using: .utf8),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              let qs = root["questions"]?.array, !qs.isEmpty else { return nil }
        var items: [Item] = []
        for q in qs {
            let text = (q["question"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let choices = (q["choices"]?.array ?? []).compactMap(\.string)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            items.append(Item(text: text, choices: choices, multi: q["multi_select"]?.bool == true && !choices.isEmpty))
        }
        var settled = false
        if let rd = result.data(using: .utf8), let r = try? JSONDecoder().decode(JSONValue.self, from: rd),
           let responses = r["responses"]?.array {
            settled = true
            for (i, resp) in responses.enumerated() where i < items.count {
                items[i].status = resp["status"]?.string
                if let list = resp["user_response"]?.array { items[i].answers = list.compactMap(\.string) }
                else if let s = resp["user_response"]?.string { items[i].answers = [s] }
            }
        } else if !result.isEmpty {
            settled = true
        }
        return ClarifyForm(items: items, settled: settled)
    }

    /// One answer as the gateway stores it: a plain string, or a JSON array for "pick any".
    static func encodeList(_ list: [String]) -> String {
        guard let d = try? JSONEncoder().encode(list) else { return list.joined(separator: ", ") }
        return String(decoding: d, as: UTF8.self)
    }

    static func answerList(_ raw: String) -> [String] {
        if raw.hasPrefix("["), let d = raw.data(using: .utf8), let l = try? JSONDecoder().decode([String].self, from: d) { return l }
        return raw.isEmpty ? [] : [raw]
    }
}

/// A photo or file waiting to be sent. Images go through `image.attach_bytes` (the model sees
/// them); any other file through `file.attach`, which stages it in the session workspace and
/// returns an `@file:` reference for the prompt (as the Webapp does).
struct PendingAttachment: Identifiable, Hashable {
    let id = UUID()
    let filename: String
    let data: Data
    var mime: String = "image/jpeg"
    var isImage: Bool { mime.hasPrefix("image/") }
    #if canImport(UIKit)
    /// Watch target compiles this file too, where UIKit is absent; the thumbnail is phone-only.
    var thumbnail: UIImage? { isImage ? UIImage(data: data) : nil }
    #endif
}

/// Structured context for a chat handoff (the flow editor): shown as a card above
/// the composer - name, step chips, mailboxes, enabled state - while the raw JSON
/// only rides with the sent message, never in the visible prefill.
struct FlowContextCard: Hashable {
    /// What the handoff carries: a flow config (flow editor) or a vault brief
    /// (password entry). Only the JSON payload and the chip's dressing differ;
    /// the transport is the same - hidden metadata on the next sent message.
    enum Kind: Hashable { case flow, vault, brief }

    let kind: Kind
    let slug: String
    let name: String
    let steps: [String]
    /// The flow's raw `steps` JSON from the snapshot, carried through untouched.
    var stepsRaw: String = "[]"
    let watch: String?
    let reply: String?
    let enabled: Bool
    /// Vault brief (kind == .vault): instructions + flow/document/sender/
    /// encrypted-filename/suggested-name. Never rendered - it rides the message.
    var vault: [String: String] = [:]
    /// Free-text note riding a flow card (the editing brief) -- hidden payload.
    var taskNote: String? = nil

    init(slug: String, name: String, steps: [String], stepsRaw: String = "[]",
         watch: String?, reply: String?, enabled: Bool, taskNote: String? = nil) {
        kind = .flow
        self.slug = slug
        self.name = name
        self.steps = steps
        self.stepsRaw = stepsRaw
        self.watch = watch
        self.reply = reply
        self.enabled = enabled
        self.taskNote = taskNote
    }

    /// The vault handoff card: `title` is the one human line the chip shows;
    /// everything else travels invisibly in `jsonPayload`.
    init(vaultTitle: String, payload: [String: String]) {
        self.init(brief: .vault, title: vaultTitle, payload: payload)
    }

    /// A free-form handoff brief (run-this / keep-this / creation): same
    /// transport as the vault card, neutral chip dressing.
    init(briefTitle: String, payload: [String: String]) {
        self.init(brief: .brief, title: briefTitle, payload: payload)
    }

    private init(brief kind: Kind, title: String, payload: [String: String]) {
        self.kind = kind
        slug = ""
        name = title
        steps = []
        stepsRaw = "[]"
        watch = nil
        reply = nil
        enabled = true
        vault = payload
    }

    var filename: String {
        if kind != .flow { return "context.json" }
        return slug.isEmpty ? "context.json" : "\(slug)-config.json"
    }

    /// Label above the JSON block that rides with the sent message.
    var payloadLabel: String { kind == .flow ? "Task config (JSON)" : "Context (JSON)" }

    /// The machine-readable half: same shape the old inline prefill carried.
    var jsonPayload: String {
        let doc: [String: Any]
        switch kind {
        case .flow:
            var d: [String: Any] = ["watch_mailbox": watch ?? "", "reply_mailbox": reply ?? ""]
            if let raw = try? JSONSerialization.jsonObject(with: Data(stepsRaw.utf8)) { d["steps"] = raw }
            if let taskNote, !taskNote.isEmpty { d["task"] = taskNote }
            doc = d
        case .vault, .brief:
            doc = Dictionary(uniqueKeysWithValues: vault.map { ($0.key, $0.value) })
        }
        let data = try? JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys])
        return String(data: data ?? Data("{}".utf8), encoding: .utf8) ?? "{}"
    }
}

extension Color {
    init?(hexString: String) {
        var s = hexString.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(hex: v)
    }
}
