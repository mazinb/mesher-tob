import Foundation

// MARK: - AI rule proposals (P3.5).
// The suggest/revise/approve API lives on the recon server itself
// (/v1/rule-proposals…), not under events-api; it authorises with the same
// recon key (Bearer mbk_…) and is scoped to that key's user. Nothing is saved
// to the person's rules until they press Approve.

struct RuleProposal: Codable, Hashable {
    let id: String
    let status: String?
    let rule_id: String?
    let base_version: Int?
    let input_kind: String?
    let created_at: String?
    let decided_at: String?
    let instruction: String?
    let proposed_rule: ProposedRule?
    let updates_existing: ExistingRule?
    let heuristic: Bool?
    let clarifying_question: String?
    let diff: [String: ProposalDiffField]?
    let dry_run: ProposalDryRun?

    /// The rule this proposal would update, when the mail already has one
    /// (the API sends `false` when the proposal is for a new rule).
    struct ExistingRule: Codable, Hashable {
        let id: String
        let name: String?

        init(from decoder: Decoder) throws {
            let v = try decoder.singleValueContainer().decode(JSONValue.self)
            if case .object(let o) = v {
                id = o["id"]?.string ?? ""
                name = o["name"]?.string
            } else {
                id = ""
                name = nil
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            if id.isEmpty { try c.encode(false) } else { try c.encode(["id": id, "name": name].compactMapValues { $0 }) }
        }
    }

    struct ProposalDiffField: Codable, Hashable {
        let before: JSONValue?
        let after: JSONValue?
        var beforeText: String { JSONText(before) }
        var afterText: String { JSONText(after) }
    }

    struct ProposalDryRun: Codable, Hashable {
        let checked: Int?
        let matched: Int?
        let this_email_matches: Bool?
        let results: [Row]?
        struct Row: Codable, Hashable {
            let subject: String?
        }
    }

    var isHeuristic: Bool { heuristic == true }
}

struct ProposedRule: Codable, Hashable {
    let name: String?
    let mailbox_id: String?
    let match: Match?
    let actions: [Action]?

    struct Match: Codable, Hashable {
        let from: String?
        let subject_contains: String?
        let has_attachment: Bool?
        let has_pdf: Bool?

        var clauses: [String] {
            var c: [String] = []
            if let from, !from.isEmpty { c.append("from \(from)") }
            if let s = subject_contains, !s.isEmpty { c.append("subject contains “\(s)”") }
            if has_attachment == true { c.append("has attachment") }
            if has_pdf == true { c.append("has PDF") }
            return c
        }
        var isEmpty: Bool { clauses.isEmpty }
    }

    struct Action: Codable, Hashable {
        let type: String?
        let secret_id: String?
        let url: String?
        let to: String?
        let tag: String?
        let parser: String?

        var summary: String {
            switch type {
            case "pdf_unlock": return "Unlock PDF with stored password"
            case "webhook": return "Call webhook\(url.map { " \($0)" } ?? "")"
            case "forward": return "Forward to\(to.map { " \($0)" } ?? "")"
            case "label": return "Label “\(tag ?? "")”"
            case "parse": return "Parse attachment (stub)"
            default: return type?.replacingOccurrences(of: "_", with: " ").capitalized ?? "Action"
            }
        }
    }
}

/// Renders a loosely-typed JSON diff cell for display.
private func JSONText(_ v: JSONValue?) -> String {
    guard let v else { return "—" }
    switch v {
    case .string(let s): return s
    case .bool(let b): return b ? "true" : "false"
    case .number(let n): return n == n.rounded() ? String(Int(n)) : String(n)
    case .array(let a): return "[" + a.map { JSONText($0) }.joined(separator: ", ") + "]"
    case .object(let o):
        let parts = o.keys.sorted().compactMap { k -> String? in
            guard let t = scalarText(o[k]) else { return nil }
            return "\"\(k)\": \(t)"
        }
        return "{" + parts.joined(separator: ", ") + "}"
    case .null: return "—"
    }
}

private func scalarText(_ v: JSONValue?) -> String? {
    guard let v else { return nil }
    switch v {
    case .string(let s): return "\"\(s)\""
    case .bool(let b): return b ? "true" : "false"
    case .number(let n): return n == n.rounded() ? String(Int(n)) : String(n)
    case .object, .array: return nil // nested shapes collapse; the card shows the top-level fields
    case .null: return nil
    }
}

// MARK: - Client

enum ProposalError: LocalizedError {
    case noKey, http(Int, String)
    var errorDescription: String? {
        switch self {
        case .noKey: return "Add your recon key in Settings → Events."
        case .http(let code, let msg): return "The proposal didn't work (\(code)). \(msg)"
        }
    }
}

struct ProposalClient {
    /// The recon server root, derived from the events base
    /// (…/events-api → server root) so debug/test builds follow the same host.
    static var serverBase: URL {
        let s = EventsSettings.baseURL.absoluteString
        if s.hasSuffix("/events-api") {
            return URL(string: String(s.dropLast("/events-api".count))) ?? URL(string: "https://recon.getzoro.com")!
        }
        return EventsSettings.baseURL
    }

    var base: URL = serverBase
    var key: String? = EventsSettings.apiKey
    var session: URLSession = .shared

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> Data {
        guard let key else { throw ProposalError.noKey }
        var req = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 60) // suggest can take ~30 s on the brain
        req.httpMethod = method
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, resp: URLResponse
        do { (data, resp) = try await session.data(for: req) }
        catch { throw ProposalError.http(0, "couldn't reach recon: \(error.localizedDescription)") }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let msg = (try? JSONSerialization.jsonObject(with: data)).flatMap { $0 as? [String: Any] }
                .flatMap { $0["message"] as? String } ?? ""
            throw ProposalError.http(code, msg)
        }
        return data
    }

    /// Asks the brain for a rule for this email (creates a pending proposal).
    func suggest(messageId: String) async throws -> RuleProposal {
        try JSONDecoder().decode(RuleProposal.self, from: try await request("POST", "v1/rule-proposals/suggest", body: ["message_id": messageId]))
    }

    func get(_ id: String) async throws -> RuleProposal {
        try JSONDecoder().decode(RuleProposal.self, from: try await request("GET", "v1/rule-proposals/\(id)"))
    }

    /// Refines the proposal; `kind` is "text" or "voice" (dictated on this phone, sent as text).
    func revise(_ id: String, instruction: String, kind: String) async throws -> RuleProposal {
        try JSONDecoder().decode(RuleProposal.self, from: try await request("POST", "v1/rule-proposals/\(id)/revise", body: ["instruction": instruction, "input_kind": kind]))
    }

    /// Approve (writes the rule through the normal versioned path) or reject.
    func decide(_ id: String, approve: Bool) async throws -> RuleProposal {
        try JSONDecoder().decode(RuleProposal.self, from: try await request("POST", "v1/rule-proposals/\(id)/\(approve ? "approve" : "reject")", body: [:]))
    }
}
