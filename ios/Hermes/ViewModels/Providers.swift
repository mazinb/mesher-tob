import Foundation

// Providers & models for one machine, through the same REST routes the official
// Desktop / Webapp settings use (`hermes_cli/web_routers/{models,config_env,oauth,local_models}.py`).
// Four ways a provider can be connected, each with its own add / remove path:
//   • API key          GET/PUT/DELETE /api/env, POST /api/providers/validate
//   • Account sign-in  /api/providers/oauth (device-code or browser/PKCE; "external" = CLI only)
//   • Custom endpoint  /api/providers/custom-endpoints (+ /validate, /{id}/activate, DELETE /{id})
//   • Local models     /api/local-models/* (catalog, download, activate, delete, quickstart)
// Models: GET /api/model/options, POST /api/model/set (scope "main").

enum ProviderMethod: String, Hashable {
    case apiKey = "API key", account = "Account", custom = "Custom endpoint", local = "Local"
    var icon: String {
        switch self {
        case .apiKey: return "key"
        case .account: return "person.crop.circle.badge.checkmark"
        case .custom: return "server.rack"
        case .local: return "cpu"
        }
    }
}

/// A provider as the Providers screen lists it (connected or available).
struct ProviderEntry: Identifiable, Hashable {
    var id: String { slug }
    let slug: String
    var name: String
    var methods: Set<ProviderMethod> = []
    var connected = false
    var models: [String] = []
    var detail = ""                     // masked key, account email, base URL…
    var docsURL: String?
}

struct ApiKeyVar: Identifiable, Hashable {
    var id: String { key + "|" + provider }
    let key: String
    let provider: String
    let providerLabel: String
    let description: String
    let isSet: Bool
    let isSecret: Bool
    let redacted: String?
    let url: String?
}

struct OAuthProviderInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let flow: String                    // device_code | pkce | external
    let loggedIn: Bool
    let account: String?
    let cliCommand: String
    let docsURL: String?
    let subtitle: String?
    let splitSignOut: Bool
    let inherited: Bool
}

struct CustomEndpointInfo: Identifiable, Hashable {
    let id: String
    var name: String
    var baseURL: String
    var model: String
    var models: [String]
    var apiMode: String
    var hasKey: Bool
    var isCurrent: Bool
}

struct LocalModelRow: Identifiable, Hashable {
    let id: String
    let name: String
    let description: String
    let sizeLabel: String
    let recommended: Bool
    let downloaded: Bool
    let downloadedID: String?
    let fits: Bool
    let fitSummary: String
}

struct LocalStatus: Hashable {
    var enabled = false
    var runtimeInstalled = false
    var serverRunning = false
    var activeModel: String?
    var downloaded: [LocalFile] = []
}

struct LocalFile: Identifiable, Hashable {
    let id: String
    let size: String
}

struct LocalJob: Hashable {
    let id: String
    let status: String
    let label: String
    let percent: Int?
    let error: String?
    var finished: Bool { ["done", "completed", "failed", "error", "cancelled"].contains(status) }
}

enum OAuthStart {
    case deviceCode(session: String, userCode: String, verifyURL: URL, interval: Double)
    case browser(session: String, authURL: URL)
}

extension Machine {
    // MARK: Generic REST helper

    @discardableResult
    func api(_ method: String, _ path: String, query: [String: String] = [:],
             body: [String: Any]? = nil, timeout: TimeInterval = 60) async throws -> JSONValue {
        var comps = URLComponents(url: url.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var req = URLRequest(url: comps.url!, timeoutInterval: timeout)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, code) = try await http(req)
        guard (200..<300).contains(code) else { throw httpError(data, code) }
        return (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
    }

    // MARK: Models

    /// Every provider's models (`include_unconfigured` adds providers not yet connected).
    func modelCatalog(includeUnconfigured: Bool = false, refresh: Bool = false)
        async throws -> (providers: [ModelProvider], currentModel: String, currentProvider: String) {
        var q: [String: String] = [:]
        if includeUnconfigured { q["include_unconfigured"] = "1" }
        if refresh { q["refresh"] = "1" }
        let j = try await api("GET", "api/model/options", query: q, timeout: 90)
        let providers = (j["providers"]?.array ?? []).compactMap(ModelProvider.init(json:))
        return (providers, j["model"]?.string ?? "", j["provider"]?.string ?? "")
    }

    /// Sets the machine's default model. Returns a confirmation message when Hermes asks first.
    func setDefaultModel(provider: String, model: String, confirmed: Bool = false) async throws -> String? {
        var body: [String: Any] = ["scope": "main", "provider": provider, "model": model]
        if confirmed { body["confirm_expensive_model"] = true }
        let j = try await api("POST", "api/model/set", body: body)
        if j["confirm_required"]?.bool == true { return j["confirm_message"]?.string ?? "Switch to this model?" }
        await loadBots()
        return nil
    }

    // MARK: API keys

    func apiKeyVars() async throws -> [ApiKeyVar] {
        let j = try await api("GET", "api/env")
        guard let obj = j.object else { return [] }
        var out: [ApiKeyVar] = []
        for (key, info) in obj where info["channel_managed"]?.bool != true {
            var owners: [(String, String, String?)] = []
            for p in info["provider_profiles"]?.array ?? [] {
                if let slug = p["provider"]?.string, !slug.isEmpty {
                    owners.append((slug, p["provider_label"]?.string ?? slug, p["url"]?.string))
                }
            }
            if owners.isEmpty, let slug = info["provider"]?.string, !slug.isEmpty {
                owners.append((slug, info["provider_label"]?.string ?? slug, info["url"]?.string))
            }
            for (slug, label, link) in owners {
                out.append(ApiKeyVar(key: key, provider: slug, providerLabel: label,
                                     description: info["description"]?.string ?? "",
                                     isSet: info["is_set"]?.bool ?? false,
                                     isSecret: info["is_password"]?.bool ?? false,
                                     redacted: info["redacted_value"]?.string, url: link ?? info["url"]?.string))
            }
        }
        return out.sorted { ($0.providerLabel, $0.key) < ($1.providerLabel, $1.key) }
    }

    /// Live-checks a credential before saving. `ok == false && reachable` means the key is wrong.
    func validateKey(_ key: String, value: String) async -> (ok: Bool, message: String) {
        guard let j = try? await api("POST", "api/providers/validate",
                                     body: ["key": key, "value": value, "api_key": ""], timeout: 30) else {
            return (true, "")   // couldn't check: let the save decide
        }
        let ok = j["ok"]?.bool ?? true
        let reachable = j["reachable"]?.bool ?? false
        return (ok || !reachable, j["message"]?.string ?? "")
    }

    func saveKey(_ key: String, value: String) async throws {
        try await api("PUT", "api/env", body: ["key": key, "value": value, "provider_setup": true])
    }

    func deleteKey(_ key: String) async throws {
        try await api("DELETE", "api/env", body: ["key": key])
    }

    /// Removes every credential Hermes holds for a provider (keys and sign-ins).
    func disconnectProvider(slug: String) async throws {
        _ = try await gateway.request("model.disconnect", ["slug": slug])
    }

    // MARK: Account sign-in (OAuth)

    func oauthProviders() async throws -> [OAuthProviderInfo] {
        let j = try await api("GET", "api/providers/oauth")
        return (j["providers"]?.array ?? []).compactMap { p in
            guard let id = p["id"]?.string else { return nil }
            let st = p["status"]
            return OAuthProviderInfo(
                id: id, name: p["name"]?.string ?? id, flow: p["flow"]?.string ?? "external",
                loggedIn: st?["logged_in"]?.bool ?? false,
                account: st?["account_email"]?.string ?? st?["email"]?.string,
                cliCommand: p["cli_command"]?.string ?? "", docsURL: p["docs_url"]?.string,
                subtitle: p["subtitle"]?.string, splitSignOut: p["split_sign_out"]?.bool ?? false,
                inherited: st?["inherited"]?.bool ?? false)
        }
    }

    func startOAuth(_ id: String) async throws -> OAuthStart {
        let j = try await api("POST", "api/providers/oauth/\(id)/start", body: [:])
        let sid = j["session_id"]?.string ?? ""
        if j["flow"]?.string == "device_code", let code = j["user_code"]?.string,
           let u = j["verification_url"]?.string.flatMap(URL.init(string:)) {
            return .deviceCode(session: sid, userCode: code, verifyURL: u, interval: j["poll_interval"]?.double ?? 5)
        }
        guard let u = j["auth_url"]?.string.flatMap(URL.init(string:)) else {
            throw GatewayClient.RPCError(code: -1, message: "This provider didn't return a sign-in link.")
        }
        return .browser(session: sid, authURL: u)
    }

    /// Long-polls a sign-in until it leaves `pending` (or 25 s pass). Returns status + message.
    func pollOAuth(_ id: String, session: String) async throws -> (status: String, message: String?, model: String?) {
        let j = try await api("GET", "api/providers/oauth/\(id)/poll/\(session)", query: ["wait": "25"], timeout: 45)
        return (j["status"]?.string ?? "pending", j["error_message"]?.string, j["model"]?.string)
    }

    func submitOAuthCode(_ id: String, session: String, code: String) async throws -> (ok: Bool, message: String?) {
        let j = try await api("POST", "api/providers/oauth/\(id)/submit", body: ["session_id": session, "code": code])
        return (j["ok"]?.bool ?? false, j["message"]?.string)
    }

    func cancelOAuth(session: String) async {
        _ = try? await api("DELETE", "api/providers/oauth/sessions/\(session)")
    }

    func signOutOAuth(_ id: String, mode: String? = nil) async throws {
        try await api("DELETE", "api/providers/oauth/\(id)", query: mode.map { ["mode": $0] } ?? [:])
    }

    // MARK: Custom endpoints

    func customEndpoints() async throws -> [CustomEndpointInfo] {
        let j = try await api("GET", "api/providers/custom-endpoints")
        return Self.parseEndpoints(j)
    }

    static func parseEndpoints(_ j: JSONValue) -> [CustomEndpointInfo] {
        (j["endpoints"]?.array ?? []).compactMap { e in
            guard let id = e["id"]?.string else { return nil }
            return CustomEndpointInfo(id: id, name: e["name"]?.string ?? id, baseURL: e["base_url"]?.string ?? "",
                                      model: e["model"]?.string ?? "",
                                      models: (e["models"]?.array ?? []).compactMap(\.string),
                                      apiMode: e["api_mode"]?.string ?? "",
                                      hasKey: e["has_api_key"]?.bool ?? false,
                                      isCurrent: e["is_current"]?.bool ?? false)
        }
    }

    func validateEndpoint(baseURL: String, apiKey: String, apiMode: String)
        async throws -> (ok: Bool, message: String, models: [String], baseURL: String) {
        let j = try await api("POST", "api/providers/custom-endpoints/validate", body: [
            "name": "check", "base_url": baseURL, "api_key": apiKey, "api_mode": apiMode, "model": "",
        ], timeout: 45)
        return (j["ok"]?.bool ?? false, j["message"]?.string ?? "",
                (j["models"]?.array ?? []).compactMap(\.string), j["resolved_base_url"]?.string ?? baseURL)
    }

    func saveEndpoint(id: String?, name: String, baseURL: String, apiKey: String?, apiMode: String,
                      model: String, models: [String], makeDefault: Bool) async throws {
        var body: [String: Any] = ["name": name, "base_url": baseURL, "api_mode": apiMode, "model": model,
                                   "models": models, "discover_models": models.isEmpty, "make_default": makeDefault]
        if let id { body["id"] = id }
        if let apiKey, !apiKey.isEmpty { body["api_key"] = apiKey }
        try await api("POST", "api/providers/custom-endpoints", body: body)
    }

    func activateEndpoint(_ id: String) async throws {
        try await api("POST", "api/providers/custom-endpoints/\(id)/activate")
    }

    func deleteEndpoint(_ id: String) async throws {
        try await api("DELETE", "api/providers/custom-endpoints/\(id)")
    }

    // MARK: Local models

    func localStatus() async throws -> LocalStatus {
        let j = try await api("GET", "api/local-models/status")
        var s = LocalStatus()
        s.enabled = j["enabled"]?.bool ?? false
        s.runtimeInstalled = j["runtime_installed"]?.bool ?? false
        s.serverRunning = j["server_running"]?.bool ?? false
        s.activeModel = j["active_model_id"]?.string
        s.downloaded = (j["models"]?.array ?? []).compactMap { m in
            m["id"]?.string.map { LocalFile(id: $0, size: m["size_label"]?.string ?? "") }
        }
        return s
    }

    func localCatalog() async throws -> [LocalModelRow] {
        let j = try await api("GET", "api/local-models/catalog", timeout: 60)
        return (j["models"]?.array ?? []).compactMap { m in
            guard let id = m["id"]?.string else { return nil }
            return LocalModelRow(id: id, name: m["display_name"]?.string ?? id,
                                 description: m["description"]?.string ?? "",
                                 sizeLabel: m["size_label"]?.string ?? "",
                                 recommended: m["recommended"]?.bool ?? false,
                                 downloaded: m["downloaded"]?.bool ?? false,
                                 downloadedID: m["downloaded_model_id"]?.string,
                                 fits: m["fits"]?.bool ?? true,
                                 fitSummary: m["fit_summary"]?.string ?? "")
        }
    }

    /// Starts a download (or the one-step quickstart: engine + recommended model + make default).
    func startLocal(download modelID: String?, quickstart: Bool) async throws -> String? {
        let j = quickstart
            ? try await api("POST", "api/local-models/quickstart", body: modelID.map { ["model_id": $0] } ?? [:])
            : try await api("POST", "api/local-models/download", body: ["model_id": modelID ?? ""])
        return j["job_id"]?.string
    }

    func localJob(_ id: String) async throws -> LocalJob {
        let j = try await api("GET", "api/local-models/jobs/\(id)")
        return LocalJob(id: id, status: j["status"]?.string ?? "running",
                        label: j["message"]?.string ?? j["label"]?.string ?? j["phase"]?.string ?? "",
                        percent: j["percent"]?.double.map { Int($0) }, error: j["error"]?.string)
    }

    func activateLocal(_ modelID: String) async throws {
        try await api("POST", "api/local-models/activate", body: ["model_id": modelID])
    }

    func deleteLocal(_ modelID: String) async throws {
        try await api("DELETE", "api/local-models/models/\(modelID)")
    }

    // MARK: The combined list

    /// Every provider with how it's (or can be) connected, for the Providers screen.
    func providerEntries() async -> (entries: [ProviderEntry], keys: [ApiKeyVar], oauth: [OAuthProviderInfo],
                                     endpoints: [CustomEndpointInfo], local: LocalStatus?) {
        async let catalogR = try? modelCatalog(includeUnconfigured: true)
        async let keysR = try? apiKeyVars()
        async let oauthR = try? oauthProviders()
        async let endpointsR = try? customEndpoints()
        async let localR = try? localStatus()
        let (catalog, keys, oauth, endpoints, local) = await (catalogR, keysR, oauthR, endpointsR, localR)

        var bySlug: [String: ProviderEntry] = [:]
        for p in catalog?.providers ?? [] {
            var e = bySlug[p.slug] ?? ProviderEntry(slug: p.slug, name: p.name)
            e.models = p.models
            if p.authenticated { e.connected = true }
            bySlug[p.slug] = e
        }
        for k in keys ?? [] where k.isSecret {
            var e = bySlug[k.provider] ?? ProviderEntry(slug: k.provider, name: k.providerLabel)
            e.methods.insert(.apiKey)
            if k.isSet { e.connected = true; e.detail = k.redacted ?? e.detail }
            e.docsURL = e.docsURL ?? k.url
            bySlug[k.provider] = e
        }
        for o in oauth ?? [] {
            var e = bySlug[o.id] ?? ProviderEntry(slug: o.id, name: o.name)
            e.methods.insert(.account)
            if o.loggedIn { e.connected = true; e.detail = o.account ?? "Signed in" }
            e.docsURL = e.docsURL ?? o.docsURL
            bySlug[o.id] = e
        }
        return (bySlug.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
                keys ?? [], oauth ?? [], endpoints ?? [], local)
    }
}
