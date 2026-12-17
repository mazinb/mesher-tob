import Foundation
import Security
import AuthenticationServices
import Observation
import UIKit

// MARK: - Events feed (recon emails + Vexa meetings), read-only.
// Served by the events-api adapter at https://recon.getzoro.com/events-api, authorised with the
// person's recon API key (mbk_…), which lives in the Keychain.

enum EventKind: String, Codable, Hashable { case email, meeting }

enum WorkflowState: String, Codable, Hashable {
    case none, ran, error, pending
    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? "none"
        self = WorkflowState(rawValue: raw) ?? .none
    }
}

struct WorkflowRun: Codable, Hashable, Identifiable {
    var id: String { "\(name ?? "")|\(action ?? "")|\(at ?? "")|\(status ?? "")" }
    let name: String?
    let action: String?
    let status: String?
    let at: String?
    let detail: String?

    enum CodingKeys: String, CodingKey { case name, rule_name, action, status, at, ts, detail }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? (try? c.decodeIfPresent(String.self, forKey: .rule_name)) ?? nil
        action = try? c.decodeIfPresent(String.self, forKey: .action)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
        at = (try? c.decodeIfPresent(String.self, forKey: .at)) ?? (try? c.decodeIfPresent(String.self, forKey: .ts)) ?? nil
        detail = try? c.decodeIfPresent(String.self, forKey: .detail)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(name, forKey: .name); try c.encodeIfPresent(action, forKey: .action)
        try c.encodeIfPresent(status, forKey: .status); try c.encodeIfPresent(at, forKey: .at)
        try c.encodeIfPresent(detail, forKey: .detail)
    }
    var ok: Bool { (status ?? "").lowercased() == "ok" }
}

struct WorkflowInfo: Codable, Hashable {
    let status: WorkflowState
    let runs: Int?
    let last_run: WorkflowRun?
}

struct EventItem: Codable, Hashable, Identifiable {
    let id: String
    let type: EventKind
    let time: String
    let end_time: String?
    let title: String
    let participants: [String]?
    let source_link: String?
    let meeting_status: String?
    let attempts: Int?
    let failure_reason: String?
    let workflow: WorkflowInfo?
    let preview: String?

    var date: Date { EventDates.parse(time) ?? .distantPast }
    var endDate: Date? { end_time.flatMap(EventDates.parse) }
    var workflowState: WorkflowState { workflow?.status ?? .none }
    var botCouldNotJoin: Bool { type == .meeting && meeting_status == "failed" }
    var people: [String] { participants ?? [] }
}

extension EventItem {
    /// The mailbridge message id behind an email event ("email:<uuid>" → uuid),
    /// used by the rule-proposal flow on the recon server.
    var mailbridgeMessageId: String? {
        guard type == .email else { return nil }
        if id.hasPrefix("email:") { return String(id.dropFirst("email:".count)) }
        return id
    }
}

struct EventAttachment: Codable, Hashable, Identifiable {
    var id: String { "\(filename ?? "file")-\(size ?? 0)" }
    let filename: String?
    let content_type: String?
    let size: Int?
}

struct TranscriptSegment: Codable, Hashable, Identifiable {
    var id: String { "\(start ?? 0)-\(speaker ?? "")-\(text.prefix(24))" }
    let speaker: String?
    let text: String
    let start: Double?
}

struct EventDetail: Decodable {
    let item: EventItem
    let bodyPreview: String?
    let from: String?
    let to: [String]
    let attachments: [EventAttachment]
    let runs: [WorkflowRun]
    let segments: [TranscriptSegment]

    enum CodingKeys: String, CodingKey { case body_preview, from, to, attachments, runs, segments }
    init(from decoder: Decoder) throws {
        item = try EventItem(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bodyPreview = try? c.decodeIfPresent(String.self, forKey: .body_preview)
        from = try? c.decodeIfPresent(String.self, forKey: .from)
        if let list = try? c.decodeIfPresent([String].self, forKey: .to) { to = list }
        else if let one = try? c.decodeIfPresent(String.self, forKey: .to) { to = [one] }
        else { to = [] }
        attachments = (try? c.decodeIfPresent([EventAttachment].self, forKey: .attachments)) ?? []
        runs = (try? c.decodeIfPresent([WorkflowRun].self, forKey: .runs)) ?? []
        segments = (try? c.decodeIfPresent([TranscriptSegment].self, forKey: .segments)) ?? []
    }
}

struct EventPage: Decodable {
    let data: [EventItem]
    let next_before: String?
}

enum EventDates {
    private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()
    static func parse(_ s: String) -> Date? { withFraction.date(from: s) ?? plain.date(from: s) }
}

// MARK: - Settings + Keychain

enum EventsSettings {
    static let defaultBase = "https://recon.getzoro.com/events-api"
    private static let baseKey = "events.baseURL"
    private static let service = "app.hermes.events"
    private static let account = "recon_api_key"

    static var baseURL: URL {
        get { URL(string: UserDefaults.standard.string(forKey: baseKey) ?? defaultBase) ?? URL(string: defaultBase)! }
        set { UserDefaults.standard.set(newValue.absoluteString, forKey: baseKey) }
    }

    /// Keychain-backed; DEBUG builds fall back to defaults when keychain ops fail (simulator/previews).
    static var apiKey: String? {
        get {
            if let k = keychainValue() { return k }
            #if DEBUG
            return UserDefaults.standard.string(forKey: "events.key.debug")
            #else
            return nil
            #endif
        }
        set {
            setKeychain(newValue)
            #if DEBUG
            if let v = newValue, !v.isEmpty { UserDefaults.standard.set(v, forKey: "events.key.debug") }
            else { UserDefaults.standard.removeObject(forKey: "events.key.debug") }
            #endif
        }
    }

    private static func keychainValue() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        let s = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (s?.isEmpty ?? true) ? nil : s
    }

    private static func setKeychain(_ newValue: String?) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard let v = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(v.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static var hasKey: Bool { apiKey != nil }

    /// Email of the recon account the app key belongs to (from the connect callback).
    static var email: String? {
        get { UserDefaults.standard.string(forKey: "events.email") }
        set { if let v = newValue, !v.isEmpty { UserDefaults.standard.set(v, forKey: "events.email") } else { UserDefaults.standard.removeObject(forKey: "events.email") } }
    }

    /// Debug-only: launch with "-EventsDemo YES" to show bundled sample data (screenshots, no network).
    static var demoMode: Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "EventsDemo")
        #else
        return false
        #endif
    }
}

// MARK: - Client

enum EventsError: LocalizedError {
    case noKey, unauthorized, notFound, serviceMissing(String), upstream, server(Int), unreachable(String), transport(String)
    var errorDescription: String? {
        switch self {
        case .noKey: return "Add your recon key in Settings → Events."
        case .unauthorized: return "Key rejected (401). Check your recon key in Settings → Events."
        case .notFound: return "This event no longer exists."
        case .serviceMissing(let base): return "Can't find the events service at \(base) (404). Check the server in Settings → Events."
        case .upstream: return "The events service can't reach the mailbox or meetings right now (502). Pull to retry."
        case .server(let c): return "The events service returned an error (\(c)). Pull to retry."
        case .unreachable(let m): return "Can't reach the events service: \(m)"
        case .transport(let m): return m
        }
    }
}

struct EventsClient {
    var base: URL = EventsSettings.baseURL
    var key: String? = EventsSettings.apiKey

    private func get<T: Decodable>(_ path: String, _ query: [URLQueryItem] = [], isList: Bool = false) async throws -> T {
        guard let key else { throw EventsError.noKey }
        var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query }
        var req = URLRequest(url: comps.url!, timeoutInterval: 30)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: req) }
        catch { throw EventsError.unreachable(error.localizedDescription) }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200..<300: break
        case 401, 403: throw EventsError.unauthorized
        case 404: throw isList ? EventsError.serviceMissing(base.absoluteString) : EventsError.notFound
        case 502, 503, 504: throw EventsError.upstream
        default: throw EventsError.server(code)
        }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw EventsError.transport("Couldn't read the events feed: \(error.localizedDescription)") }
    }

    func list(kind: EventKind?, before: String? = nil, limit: Int = 200) async throws -> EventPage {
        if EventsSettings.demoMode { return EventsDemo.page(kind) }
        var q = [URLQueryItem(name: "type", value: kind?.rawValue ?? "all"), URLQueryItem(name: "limit", value: String(limit))]
        if let before { q.append(URLQueryItem(name: "before", value: before)) }
        return try await get("v1/events", q, isList: true)
    }

    func detail(_ id: String) async throws -> EventDetail {
        if EventsSettings.demoMode, let d = EventsDemo.detail(id) { return d }
        return try await get("v1/events/\(id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id)")
    }

    /// Checks the key against the feed (Settings → Events → Test).
    func test() async throws -> Int { try await list(kind: nil, limit: 1).data.count }

    // MARK: Re-run rules (P3.6) — POST /v1/messages/:id/rerun-rules on recon itself
    // (the events-api adapter is GET-only). Same mbk bearer; tagged source "ios"
    // so the server-side audit row records the app as the caller.

    struct RerunOutcome: Decodable, Hashable {
        let ok: Bool?
        let ran: Int?
        let skipped: Int?
        let failed: Int?

        var summary: String {
            let ran = ran ?? 0, skipped = skipped ?? 0, failed = failed ?? 0
            if failed > 0 { return "Re-run finished: \(ran) action\(ran == 1 ? "" : "s") run, \(failed) failed" }
            return "Re-run finished: \(ran) action\(ran == 1 ? "" : "s") run, \(skipped) already done"
        }
    }

    /// The recon origin behind the events-api base (https://…/events-api → https://…/).
    private var reconOrigin: URL {
        var path = base.path
        if path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/events-api") { path = String(path.dropLast("events-api".count)) }
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        comps.path = path
        return comps.url ?? URL(string: "https://recon.getzoro.com")!
    }

    func rerunRules(messageId: String) async throws -> RerunOutcome {
        guard let key else { throw EventsError.noKey }
        let id = messageId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? messageId
        var comps = URLComponents(url: reconOrigin.appendingPathComponent("v1/messages/\(id)/rerun-rules"), resolvingAgainstBaseURL: false)!
        comps.queryItems = nil
        var req = URLRequest(url: comps.url!, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["source": "ios"])
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: req) }
        catch { throw EventsError.unreachable(error.localizedDescription) }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200..<300: break
        case 401, 403: throw EventsError.unauthorized
        case 404: throw EventsError.notFound
        case 502, 503, 504: throw EventsError.upstream
        default: throw EventsError.server(code)
        }
        do { return try JSONDecoder().decode(RerunOutcome.self, from: data) }
        catch { throw EventsError.transport("Couldn't read the re-run result: \(error.localizedDescription)") }
    }
}

// MARK: - Demo data (DEBUG screenshots only)

enum EventsDemo {
    static let json = """
    {"data":[
     {"id":"email:7e567ec3","type":"email","time":"2026-12-16T07:10:49Z","title":"Monthly statement (locked PDF)","participants":["UOB Statements <statements@uob.example>"],"source_link":"https://recon.getzoro.com/messages/7e567ec3","workflow":{"status":"ran","runs":2,"last_run":{"name":"Unlock bank PDFs","action":"pdf_unlock","status":"ok","at":"2026-12-16T07:10:52Z"}},"preview":"Your December statement is attached."},
     {"id":"email:168b6e50","type":"email","time":"2026-12-16T07:11:23Z","title":"Electricity bill – Supalai","participants":["MEA <noreply@mea.example>"],"source_link":"https://recon.getzoro.com/messages/168b6e50","workflow":{"status":"none","runs":0},"preview":"Bill for account 014641711"},
     {"id":"email:b1a18a0a","type":"email","time":"2026-12-16T05:05:01Z","title":"Invoice INV-2291","participants":["billing@vendor.example"],"source_link":"https://recon.getzoro.com/messages/b1a18a0a","workflow":{"status":"error","runs":1,"last_run":{"name":"Forward invoices","action":"webhook","status":"error","at":"2026-12-16T05:05:03Z","detail":"fetch failed"}},"preview":""},
     {"id":"meeting:vexa:17","type":"meeting","time":"2026-12-14T05:01:10Z","title":"Devesh + Mazin","participants":[],"source_link":"https://meet.google.com/dvx-ynao-ovx","meeting_status":"failed","attempts":2,"failure_reason":"Could not locate join button","workflow":{"status":"none","runs":0}},
     {"id":"meeting:vexa:16","type":"meeting","time":"2026-12-11T02:12:26Z","end_time":"2026-12-11T03:19:47Z","title":"Mohammad + Mazin","participants":["Mazin Biviji","Mohammad Salman Arain"],"source_link":"https://meet.google.com/hht-maxv-nhp","meeting_status":"completed","attempts":1,"workflow":{"status":"none","runs":0},"preview":"Mazin Biviji: We believe him. Mohammad Salman Arain: How are you?"}
    ],"next_before":null}
    """

    static func page(_ kind: EventKind?) -> EventPage {
        let all = (try? JSONDecoder().decode(EventPage.self, from: Data(json.utf8)))?.data ?? []
        return EventPage(data: all.filter { kind == nil || $0.type == kind }.sorted { $0.date > $1.date }, next_before: nil)
    }

    static func detail(_ id: String) -> EventDetail? {
        guard let item = page(nil).data.first(where: { $0.id == id }),
              var obj = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(item))) as? [String: Any] else { return nil }
        if item.type == .meeting, item.meeting_status == "completed" {
            let lines: [(String, String)] = [("Mazin Biviji", "We believe him. Mm-hmm."), ("Mohammad Salman Arain", "How are you?"),
                                             ("Mazin Biviji", "Good, good. That's funny."), ("Mohammad Salman Arain", "So, where were we last time?"),
                                             ("Mazin Biviji", "We were going through the hiring plan for Q1.")]
            obj["segments"] = lines.enumerated().map { ["speaker": $1.0, "text": $1.1, "start": 1796955406.0 + Double($0) * 20] }
        } else if item.type == .email {
            obj["from"] = item.people.first ?? ""
            obj["to"] = ["bot26test@getzoro.com"]
            obj["body_preview"] = "Dear customer,\n\nYour statement for December 2026 is attached. The PDF is protected with your usual password.\n\nRegards"
            obj["attachments"] = [["filename": "statement-dec.pdf", "content_type": "application/pdf", "size": 182344]]
            if let r = item.workflow?.last_run {
                obj["runs"] = [["rule_name": r.name ?? "", "action": r.action ?? "", "status": r.status ?? "", "ts": r.at ?? "", "detail": (r.detail as Any?) ?? NSNull()]]
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        return try? JSONDecoder().decode(EventDetail.self, from: data)
    }
}

// MARK: - Recon connection state (observable) + one-tap connect

@MainActor @Observable
final class ReconConnection {
    static let shared = ReconConnection()
    private(set) var connected: Bool = EventsSettings.hasKey
    private(set) var email: String? = EventsSettings.email
    var connecting = false
    var lastError: String?

    func refresh() {
        connected = EventsSettings.hasKey || EventsSettings.demoMode
        email = EventsSettings.demoMode && EventsSettings.email == nil ? "demo@example.com" : EventsSettings.email
    }

    /// Opens recon in a secure web sheet: Google sign-in if needed, then "Connect Zoro local agent?".
    func connect() async {
        guard !connecting else { return }
        connecting = true
        lastError = nil
        defer { connecting = false }
        do {
            let result = try await ReconConnectFlow().start()
            EventsSettings.apiKey = result.key
            EventsSettings.email = result.email
            refresh()
            NotificationCenter.default.post(name: .reconConnectionChanged, object: nil)
        } catch ReconConnectFlow.Failure.cancelled {
            // user closed the sheet
        } catch {
            lastError = error.localizedDescription
        }
    }

    func disconnect() {
        EventsSettings.apiKey = nil
        EventsSettings.email = nil
        lastError = nil
        refresh()
        NotificationCenter.default.post(name: .reconConnectionChanged, object: nil)
    }
}

extension Notification.Name {
    static let reconConnectionChanged = Notification.Name("reconConnectionChanged")
}

@MainActor
final class ReconConnectFlow: NSObject, ASWebAuthenticationPresentationContextProviding {
    enum Failure: LocalizedError {
        case cancelled, denied, badCallback, cannotStart
        var errorDescription: String? {
            switch self {
            case .cancelled: return "Cancelled."
            case .denied: return "Connection was cancelled on recon."
            case .badCallback: return "Recon didn't return a key. Try again."
            case .cannotStart: return "Couldn't open the recon sign-in."
            }
        }
    }

    static let scheme = "zoroagent"
    static let callback = "zoroagent://recon-callback"
    private var session: ASWebAuthenticationSession?

    func start() async throws -> (key: String, email: String?) {
        let state = UUID().uuidString
        var comps = URLComponents(string: "https://recon.getzoro.com/app/connect")!
        comps.queryItems = [URLQueryItem(name: "redirect_uri", value: Self.callback), URLQueryItem(name: "state", value: state)]
        let url = comps.url!
        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: Self.scheme) { cb, err in
                if let cb { cont.resume(returning: cb) }
                else if let e = err as? ASWebAuthenticationSessionError, e.code == .canceledLogin { cont.resume(throwing: Failure.cancelled) }
                else { cont.resume(throwing: err ?? Failure.badCallback) }
            }
            s.presentationContextProvider = self
            s.prefersEphemeralWebBrowserSession = false   // reuse the Safari Google login
            self.session = s
            if !s.start() { cont.resume(throwing: Failure.cannotStart) }
        }
        let q = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if q.first(where: { $0.name == "error" }) != nil { throw Failure.denied }
        guard q.first(where: { $0.name == "state" })?.value == state,
              let key = q.first(where: { $0.name == "key" })?.value, key.hasPrefix("mbk_") else { throw Failure.badCallback }
        return (key, q.first(where: { $0.name == "email" })?.value)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first ?? ASPresentationAnchor()
    }
}
