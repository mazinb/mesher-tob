import SwiftUI
import UIKit

// "Add capabilities": Grok-style "Connect apps" for Hermes. Two kinds of capability, both per bot:
//  - Apps: Hermes's hosted connectors (Gmail, Notion, Google Calendar…), the Webapp's Capabilities →
//    Apps tab (`connectors.catalog`, `connectors.list`, `connectors.connect`, `connectors.operation.status`).
//    Connecting opens the provider's sign-in in the browser; the machine finishes the link.
//  - Skills: the Skills Hub (`skills.manage` browse / search / install).

struct ConnectorApp: Identifiable, Hashable {
    var id: String { slug }
    let slug: String
    let name: String
    let description: String
    let category: String
    let logoURL: URL?
}

struct HubSkill: Identifiable, Hashable {
    var id: String { identifier ?? name }
    let name: String
    let description: String
    let source: String
    let identifier: String?
}

/// One app's sign-in as the machine tracks it.
struct ConnectOperation {
    let opID: String
    let settled: Bool
    let state: String          // pending / initiated / connected / skipped / failed / expired / not_connected
    let connectURL: URL?
    let detail: String?
}

extension Machine {
    func connectorCatalog(_ bot: Bot) async throws -> [ConnectorApp] {
        let res = try await gateway.request("connectors.catalog", ["profile": bot.name], timeout: 60)
        return (res["connectors"]?.array ?? []).compactMap { c in
            guard let slug = c["slug"]?.string else { return nil }
            return ConnectorApp(slug: slug, name: c["name"]?.string ?? slug, description: c["description"]?.string ?? "",
                                category: c["category"]?.string ?? "", logoURL: c["logo_url"]?.string.flatMap(URL.init(string:)))
        }
    }

    /// Which apps this bot's machine has connected. `available` is false when the machine can't offer apps.
    func connectorStates(_ bot: Bot) async throws -> (available: Bool, connected: Set<String>) {
        let res = try await gateway.request("connectors.list", ["owner": ["type": "account"], "profile": bot.name], timeout: 60)
        let rows = res["connectors"]?.array ?? []
        return (res["available"]?.bool ?? false,
                Set(rows.filter { $0["connected"]?.bool == true }.compactMap { $0["connector"]?.string }))
    }

    func connectApp(_ slug: String, bot: Bot) async throws -> ConnectOperation {
        let res = try await gateway.request("connectors.connect",
                                            ["owner": ["type": "account"], "connectors": [slug], "profile": bot.name], timeout: 90)
        return Self.operation(res, slug: slug)
    }

    func connectStatus(_ opID: String, slug: String, bot: Bot) async throws -> ConnectOperation {
        let res = try await gateway.request("connectors.operation.status",
                                            ["owner": ["type": "account"], "op_id": opID, "profile": bot.name], timeout: 30)
        return Self.operation(res, slug: slug)
    }

    private static func operation(_ res: JSONValue, slug: String) -> ConnectOperation {
        let targets = res["targets"]?.array ?? []
        let t = targets.first { $0["name"]?.string == slug } ?? targets.first
        return ConnectOperation(opID: res["op_id"]?.string ?? "", settled: res["settled"]?.bool ?? false,
                                state: t?["state"]?.string ?? "pending",
                                connectURL: t?["connect_url"]?.string.flatMap(URL.init(string:)),
                                detail: t?["detail"]?.string ?? t?["instructions"]?.string)
    }

    func browseSkills(_ bot: Bot) async throws -> [HubSkill] {
        let res = try await gateway.request("skills.manage", ["action": "browse", "query": "1", "page": 1, "page_size": 30,
                                                              "profile": bot.name], timeout: 60)
        return (res["items"]?.array ?? []).compactMap(Self.hubSkill)
    }

    func searchSkills(_ q: String, bot: Bot) async throws -> [HubSkill] {
        let res = try await gateway.request("skills.manage", ["action": "search", "query": q, "profile": bot.name], timeout: 60)
        return (res["results"]?.array ?? []).compactMap(Self.hubSkill)
    }

    private static func hubSkill(_ j: JSONValue) -> HubSkill? {
        guard let n = j["name"]?.string, !n.isEmpty else { return nil }
        return HubSkill(name: n, description: j["description"]?.string ?? "", source: j["source"]?.string ?? "",
                        identifier: j["identifier"]?.string)
    }
}

/// The home screen's grid+ button.
struct CapabilitiesButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 20, weight: .medium))
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "plus").font(.system(size: 11, weight: .heavy)).offset(x: 6, y: 6)
                }
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 56, height: 56)
                .floatingSurface(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add capabilities")
    }
}

struct CapabilitiesSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    enum Filter: Hashable { case all, apps, skills, category(String) }

    @State private var machineID: UUID?
    @State private var filter: Filter = .all
    @State private var query = ""
    @State private var apps: [ConnectorApp] = []
    @State private var appsAvailable = true
    @State private var appsReason: String?
    /// The machine's Nous account: nil when unknown. Apps need a real (non free-tier) sign-in.
    @State private var nous: NousStatus?
    @State private var signingIn = false
    @State private var connected: Set<String> = []
    @State private var connecting: [String: String] = [:]      // slug → status line
    @State private var featured: [HubSkill] = []
    @State private var found: [HubSkill] = []
    /// Skill names each bot on the machine already has.
    @State private var installedByBot: [String: Set<String>] = [:]
    @State private var choosing: HubSkill?
    @State private var targetMachine: Machine?
    @State private var installing: Set<String> = []
    @State private var loading = false
    @State private var error: String?

    private var machines: [Machine] { store.machines.filter { $0.isConnected && !$0.bots.isEmpty } }
    /// The chosen machine, and the bot whose profile answers machine-wide questions (its default bot).
    private var scope: (Machine, Bot)? {
        guard let m = machines.first(where: { $0.id == machineID }) ?? machines.first,
              let b = m.bots.first(where: \.isDefault) ?? m.bots.first else { return nil }
        return (m, b)
    }
    /// A skill counts as added once every bot on the machine has it.
    private func isInstalled(_ s: HubSkill) -> Bool {
        guard let m = scope?.0, !m.bots.isEmpty else { return false }
        return m.bots.allSatisfy { installedByBot[$0.name]?.contains(s.name) == true }
    }

    private var categories: [String] {
        Array(Set(apps.map(\.category).filter { !$0.isEmpty })).sorted()
    }

    private var shownApps: [ConnectorApp] {
        guard filter != .skills else { return [] }
        var list = apps
        if case .category(let c) = filter { list = list.filter { $0.category == c } }
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.description.localizedCaseInsensitiveContains(q) } }
        // Connected first, then by name.
        return list.sorted { (connected.contains($0.slug) ? 0 : 1, $0.name) < (connected.contains($1.slug) ? 0 : 1, $1.name) }
    }

    private var shownSkills: [HubSkill] {
        switch filter { case .apps, .category: return [] default: break }
        return query.trimmingCharacters(in: .whitespaces).isEmpty ? featured : found
    }

    var body: some View {
        NavigationStack {
            List {
                if case let (m, b)? = scope {
                    if machines.count > 1 {
                        Section {
                            Menu {
                                ForEach(machines) { mm in
                                    Button { machineID = mm.id } label: {
                                        if mm.id == m.id { Label(mm.label, systemImage: "checkmark") } else { Text(mm.label) }
                                    }
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "desktopcomputer").foregroundStyle(Theme.textSecondary)
                                    Text(m.label).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                                    Spacer()
                                    Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(Theme.textSecondary)
                                }
                            }
                        }
                        .listRowBackground(Theme.surface)
                    }

                    Section {
                        chips
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }

                    if let error {
                        Text(error).font(.footnote).foregroundStyle(Theme.danger).listRowBackground(Color.clear)
                    }

                    if filter != .skills {
                        Section {
                            if !appsAvailable, let nous, nous.needsSignIn {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(nous.freeTier ? "\(m.label) is on the Nous free tier" : "\(m.label) isn't signed in to Nous")
                                        .font(.footnote.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                                    Text("Apps need a Nous account. Sign in from here, with no terminal needed. It's the same as running `hermes auth upgrade` on the machine, and keeps anything the free tier already connected.")
                                        .font(.footnote).foregroundStyle(Theme.textSecondary)
                                    Button { signingIn = true } label: {
                                        Text("Sign in with Nous").font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Theme.background)
                                            .frame(maxWidth: .infinity).padding(.vertical, 10)
                                            .background(Theme.textPrimary, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.vertical, 4)
                            } else if !appsAvailable {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Apps aren't turned on for \(m.label).").font(.footnote.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                                    Text("Hermes offers apps only when the machine is signed in to a Nous account that has apps, and apps aren't switched off in its settings. Check Hermes on that machine (Settings → Providers).")
                                        .font(.footnote).foregroundStyle(Theme.textSecondary)
                                    if let appsReason {
                                        Text("\(m.label) says: \(appsReason)").font(.caption).foregroundStyle(Theme.textTertiary)
                                    }
                                }
                            } else if loading && apps.isEmpty {
                                ProgressView().frame(maxWidth: .infinity)
                            } else if shownApps.isEmpty {
                                Text(query.isEmpty ? "No apps here." : "No apps match.").font(.footnote).foregroundStyle(Theme.textTertiary)
                            }
                            ForEach(shownApps) { app in appRow(app, bot: b, machine: m) }
                        } header: { header("Apps", count: shownApps.count) } footer: {
                            if appsAvailable && !apps.isEmpty {
                                Text("Apps connected here are available to the bots on \(m.label).")
                            }
                        }
                        .listRowBackground(Theme.surface)
                    }

                    if filter == .all || filter == .skills {
                        Section {
                            if shownSkills.isEmpty {
                                Text(loading ? "Loading…" : (query.isEmpty ? "No featured skills right now." : "No skills match. Press Search on the keyboard to search the Skills Hub."))
                                    .font(.footnote).foregroundStyle(Theme.textTertiary)
                            }
                            ForEach(shownSkills) { s in skillRow(s, bot: b, machine: m) }
                        } header: { header(query.isEmpty ? "Featured skills" : "Skills", count: shownSkills.count) } footer: {
                            Text("Choose which bots receive each skill on \(m.label). To remove one from a single bot, open that bot's Skills.")
                        }
                        .listRowBackground(Theme.surface)
                    }
                } else {
                    Text("Connect a machine first.").foregroundStyle(Theme.textSecondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search apps and skills")
            .onSubmit(of: .search) { Task { await search() } }
            .onChange(of: query) { _, q in if q.isEmpty { found = [] } }
            .navigationTitle("Add capabilities")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if !connected.isEmpty {
                        Text("\(connected.count) connected").font(.footnote.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .refreshable { await load() }
            .task(id: scope?.0.id) { await load() }
            .onChange(of: scope?.0.id) { _, _ in choosing = nil }
            .sheet(item: $choosing) { skill in
                if let m = targetMachine, scope?.0 === m {
                    SkillTargets(skill: skill, machine: m, installed: installedByBot) { names in
                        Task { await install(skill, targets: names, machine: m) }
                    }
                }
            }
            .sheet(isPresented: $signingIn) {
                if let m = scope?.0 {
                    NousSignInSheet(machine: m) { Task { await load() } }
                }
            }
            // Coming back from the browser: pick up a connection the machine just finished.
            .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await refreshConnected() } } }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All", .all)
                chip("Apps", .apps)
                chip("Skills", .skills)
                ForEach(categories, id: \.self) { c in chip(c.capitalized, .category(c)) }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
        }
    }

    private func chip(_ title: String, _ f: Filter) -> some View {
        Button { withAnimation(.snappy) { filter = f } } label: {
            Text(title).font(.subheadline.weight(.medium))
                .padding(.horizontal, 14).frame(height: 34)
                .foregroundStyle(filter == f ? Theme.onPrimary : Theme.textPrimary)
                .background(filter == f ? Theme.textPrimary : Theme.surfaceRaised, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func header(_ title: String, count: Int) -> some View {
        HStack { Text(title); Spacer(); if count > 0 { Text("\(count)") } }
    }

    private func appRow(_ app: ConnectorApp, bot: Bot, machine: Machine) -> some View {
        HStack(spacing: 12) {
            AsyncImage(url: app.logoURL) { img in img.resizable().scaledToFit() } placeholder: {
                Text(String(app.name.prefix(1))).font(.headline).foregroundStyle(Theme.textSecondary)
            }
            .frame(width: 30, height: 30)
            .frame(width: 44, height: 44)
            .background(.white, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(Theme.stroke))
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                Text(connecting[app.slug] ?? app.description).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            if connected.contains(app.slug) {
                pill("Connected", filled: false) {}.disabled(true)
            } else if connecting[app.slug] != nil {
                ProgressView().controlSize(.small)
            } else {
                pill("Connect", filled: true) { Task { await connect(app, bot: bot, machine: machine) } }
            }
        }
        .padding(.vertical, 4)
    }

    private func skillRow(_ s: HubSkill, bot: Bot, machine: Machine) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "puzzlepiece.extension").font(.title3).foregroundStyle(Theme.textSecondary)
                .frame(width: 44, height: 44)
                .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(s.name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                    if !s.source.isEmpty {
                        Text(s.source).font(.caption2.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 6).padding(.vertical, 2).background(Theme.surfaceRaised, in: Capsule())
                    }
                }
                if !s.description.isEmpty {
                    Text(s.description).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if isInstalled(s) {
                pill("Added", filled: false) {}.disabled(true)
            } else if installing.contains(s.id) {
                ProgressView().controlSize(.small)
            } else {
                pill("Add", filled: true) { targetMachine = machine; choosing = s }
            }
        }
        .padding(.vertical, 4)
    }

    private func pill(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.footnote.weight(.semibold))
                .padding(.horizontal, 14).frame(height: 32)
                .foregroundStyle(filled ? Theme.onPrimary : Theme.textSecondary)
                .background(filled ? Theme.textPrimary : Theme.surfaceRaised, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: Data

    private func load() async {
        guard case let (m, b)? = scope else { return }
        // Start clean: nothing from the previous machine may linger while this one loads.
        apps = []; connected = []; featured = []; found = []; installedByBot = [:]
        appsAvailable = true; appsReason = nil; error = nil; nous = nil
        loading = true
        defer { if scope?.0.id == m.id { loading = false } }
        let c = await Self.attempt { try await m.connectorCatalog(b) }
        let s = await Self.attempt { try await m.connectorStates(b) }
        let f = await Self.attempt { try await m.browseSkills(b) }
        let n = await Self.attempt { try await m.nousStatus() }
        var have: [String: Set<String>] = [:]
        for bot in m.bots { have[bot.name] = Set(((try? await m.installedSkills(for: bot)) ?? []).map(\.name)) }
        // A switch to another machine cancelled this load: drop what it found.
        guard !Task.isCancelled, scope?.0.id == m.id else { return }
        apps = c.value ?? []
        let available = s.value?.available ?? false
        appsAvailable = available || !apps.isEmpty
        appsReason = appsAvailable ? nil : (c.error ?? s.error)
        connected = available ? (s.value?.connected ?? []) : []
        nous = n.value
        featured = f.value ?? []
        installedByBot = have
        if let e = f.error, featured.isEmpty { error = "Couldn't load skills from \(m.label): \(e)" }
    }

    /// A result or the machine's error message, so the screen can say why something is missing.
    private static func attempt<T>(_ body: () async throws -> T) async -> (value: T?, error: String?) {
        do { return (try await body(), nil) } catch { return (nil, error.localizedDescription) }
    }

    private func refreshConnected() async {
        guard case let (m, b)? = scope, let s = try? await m.connectorStates(b), s.available else { return }
        connected = s.connected
    }

    private func search() async {
        guard case let (m, b)? = scope else { return }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, filter != .apps else { return }
        do { found = try await m.searchSkills(q, bot: b) } catch { self.error = error.localizedDescription }
    }

    private func install(_ s: HubSkill, targets: Set<String>, machine: Machine) async {
        guard scope?.0 === machine, installing.insert(s.id).inserted else { return }
        error = nil
        defer { installing.remove(s.id) }
        var failed: [String] = []
        for b in machine.bots where targets.contains(b.name) && installedByBot[b.name]?.contains(s.name) != true {
            guard scope?.0 === machine else { return }
            do {
                try await machine.installSkill(s.identifier ?? s.name, bot: b)
                guard scope?.0 === machine else { return }
                installedByBot[b.name, default: []].insert(s.name)
            } catch {
                failed.append(b.displayName)
            }
        }
        if failed.isEmpty { Haptics.success() }
        else { self.error = "Couldn't add \(s.name) to \(failed.joined(separator: ", "))." }
    }

    /// Starts the app's sign-in on the machine, opens the provider's page once the machine has the link,
    /// and follows the operation until it connects, fails or times out (about 5 minutes).
    private func connect(_ app: ConnectorApp, bot: Bot, machine: Machine) async {
        error = nil
        connecting[app.slug] = "Starting sign-in…"
        defer { connecting[app.slug] = nil }
        do {
            var op = try await machine.connectApp(app.slug, bot: bot)
            var opened = false
            for _ in 0..<150 {
                if op.state == "connected" { connected.insert(app.slug); Haptics.success(); return }
                if ["failed", "expired", "skipped"].contains(op.state) {
                    error = op.detail ?? "\(app.name) didn't connect. Try again."
                    return
                }
                if let url = op.connectURL, !opened {
                    opened = true
                    connecting[app.slug] = "Finish signing in to \(app.name) in the browser…"
                    openURL(url)
                }
                if op.settled { break }
                try await Task.sleep(for: .seconds(2))
                guard !op.opID.isEmpty else { break }
                op = try await machine.connectStatus(op.opID, slug: app.slug, bot: bot)
            }
            await refreshConnected()
            if !connected.contains(app.slug) && !opened {
                error = op.detail ?? "\(app.name) needs setting up in Hermes on \(machine.label)."
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}


// MARK: - Nous sign-in (what `hermes auth upgrade` does, from the phone)

struct NousStatus {
    var loggedIn: Bool
    var freeTier: Bool
    var needsSignIn: Bool { !loggedIn || freeTier }
}

struct NousSignInStart {
    let sessionID: String
    let code: String
    let url: URL?
    let expiresAt: Date
}

extension Machine {
    private func providersURL(_ path: String, _ query: [URLQueryItem] = []) -> URL {
        var c = URLComponents(url: url.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query }
        return c.url!
    }

    private func json(_ req: URLRequest) async throws -> JSONValue {
        let (data, code) = try await http(req)
        guard (200..<300).contains(code) else { throw httpError(data, code) }
        return (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
    }

    /// The machine's Nous login, from Hermes's Accounts list (never a token: only its status).
    func nousStatus() async throws -> NousStatus {
        let res = try await json(URLRequest(url: providersURL("api/providers/oauth")))
        let rows = res["providers"]?.array ?? res.array ?? []
        let status = rows.first { $0["id"]?.string == "nous" }?["status"]
        return NousStatus(loggedIn: status?["logged_in"]?.bool ?? false, freeTier: status?["free_tier"]?.bool ?? false)
    }

    /// Starts Hermes's Nous device sign-in. The person approves it on the Nous page in their browser.
    func startNousSignIn() async throws -> NousSignInStart {
        var req = URLRequest(url: providersURL("api/providers/oauth/nous/start"))
        req.httpMethod = "POST"
        let res = try await json(req)
        guard let sid = res["session_id"]?.string, let code = res["user_code"]?.string else {
            throw GatewayClient.RPCError(code: -1, message: "Hermes didn't start the Nous sign-in")
        }
        return NousSignInStart(sessionID: sid, code: code, url: res["verification_url"]?.string.flatMap(URL.init(string:)),
                               expiresAt: Date().addingTimeInterval(res["expires_in"]?.double ?? 900))
    }

    /// Waits up to ~20s for the sign-in to finish; returns the session's status fields.
    func pollNousSignIn(_ sid: String) async throws -> JSONValue {
        var req = URLRequest(url: providersURL("api/providers/oauth/nous/poll/\(sid)", [.init(name: "wait", value: "20")]))
        req.timeoutInterval = 40
        return try await json(req)
    }

    func cancelNousSignIn(_ sid: String) async {
        var req = URLRequest(url: providersURL("api/providers/oauth/sessions/\(sid)"))
        req.httpMethod = "DELETE"
        _ = try? await http(req)
    }
}

/// Shows the Nous sign-in code, opens the Nous page, and waits for Hermes to finish the sign-in.
struct NousSignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let machine: Machine
    var onSignedIn: () -> Void

    @State private var start: NousSignInStart?
    @State private var phase: Phase = .starting
    @State private var copied = false

    enum Phase: Equatable { case starting, waiting, done(String?), failed(String) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                switch phase {
                case .starting:
                    ProgressView("Asking \(machine.label) to start the sign-in…").padding(.top, 40)
                case .waiting:
                    if let start { waitingView(start) }
                case .done(let email):
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 52)).foregroundStyle(Theme.success)
                        Text("Signed in").font(.title3.weight(.semibold))
                        Text(email.map { "\(machine.label) is now signed in as \($0). Apps are ready to connect." }
                             ?? "\(machine.label) is now signed in to Nous. Apps are ready to connect.")
                            .multilineTextAlignment(.center).foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.top, 40)
                case .failed(let message):
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 44)).foregroundStyle(.orange)
                        Text(message).multilineTextAlignment(.center).foregroundStyle(Theme.textSecondary)
                        Button("Try again") { Task { await begin() } }.buttonStyle(.bordered)
                    }
                    .padding(.top, 40)
                }
                Spacer()
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity)
            .background(Theme.background)
            .navigationTitle("Sign in with Nous")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if case .done = phase {
                        Button("Done") { onSignedIn(); dismiss() }.fontWeight(.semibold)
                    } else {
                        Button("Cancel") {
                            if let sid = start?.sessionID { Task { await machine.cancelNousSignIn(sid) } }
                            dismiss()
                        }
                    }
                }
            }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
        .interactiveDismissDisabled(phase == .waiting)
        .task { await begin() }
    }

    private func waitingView(_ s: NousSignInStart) -> some View {
        VStack(spacing: 18) {
            Text("Open the Nous page, sign in, and approve this code:")
                .multilineTextAlignment(.center).foregroundStyle(Theme.textSecondary).padding(.top, 12)
            Button {
                UIPasteboard.general.string = s.code
                copied = true
                Haptics.tap()
            } label: {
                VStack(spacing: 6) {
                    Text(s.code).font(.system(size: 34, weight: .bold, design: .monospaced)).foregroundStyle(Theme.textPrimary)
                    Text(copied ? "Copied" : "Tap to copy").font(.caption).foregroundStyle(Theme.textTertiary)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 18)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            if let url = s.url {
                Button { openURL(url) } label: {
                    Label("Open Nous sign-in", systemImage: "safari").font(.headline)
                        .foregroundStyle(Theme.background)
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(Theme.textPrimary, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 8) {
                ProgressView()
                Text("Waiting for you to approve…").font(.footnote).foregroundStyle(Theme.textSecondary)
            }
            Text("This signs \(machine.label) in to your Nous account, the same as `hermes auth upgrade`. Apps the free tier connected carry over.")
                .font(.caption).multilineTextAlignment(.center).foregroundStyle(Theme.textTertiary)
        }
    }

    private func begin() async {
        phase = .starting
        copied = false
        do {
            let s = try await machine.startNousSignIn()
            start = s
            phase = .waiting
            if let url = s.url { openURL(url) }
            await wait(s)
        } catch {
            phase = .failed("Couldn't start the sign-in: \(error.localizedDescription)")
        }
    }

    private func wait(_ s: NousSignInStart) async {
        while !Task.isCancelled, phase == .waiting {
            if Date() > s.expiresAt { phase = .failed("The code expired. Try again."); return }
            guard let res = try? await machine.pollNousSignIn(s.sessionID) else {
                try? await Task.sleep(for: .seconds(3)); continue
            }
            switch res["status"]?.string ?? "pending" {
            case "pending": continue
            case "approved":
                Haptics.success()
                phase = .done(res["account_email"]?.string)
            case "cancelled":
                phase = .failed("The sign-in was cancelled.")
            default:
                phase = .failed(res["error_message"]?.string ?? "The sign-in didn't finish. Try again.")
            }
        }
    }
}

private struct SkillTargets: View {
    let skill: HubSkill
    let machine: Machine
    let installed: [String: Set<String>]
    let confirm: (Set<String>) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []

    var body: some View {
        let eligible = Set(machine.bots.map(\.name).filter { installed[$0]?.contains(skill.name) != true })
        let targets = selected.intersection(eligible)
        NavigationStack {
            List {
                Section {
                    Button(targets == eligible ? "Clear selection" : "Select all available") {
                        selected = targets == eligible ? [] : eligible
                    }
                    ForEach(machine.bots, id: \.name) { bot in
                        if eligible.contains(bot.name) {
                            Toggle(isOn: Binding(get: { selected.contains(bot.name) }, set: { on in
                                if on { selected.insert(bot.name) } else { selected.remove(bot.name) }
                            })) {
                                Text(bot.displayName)
                                Text(bot.name)
                            }
                        } else {
                            Text("\(bot.displayName) · Already added").foregroundStyle(.secondary)
                        }
                    }
                } header: { Text("\(skill.name) · \(machine.label)") }
            }
            .navigationTitle("Choose bots")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add (\(targets.count))") { confirm(targets); dismiss() }
                        .disabled(targets.isEmpty || !machine.isConnected)
                }
            }
        }
    }
}
