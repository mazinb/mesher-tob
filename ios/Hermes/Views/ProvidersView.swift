import SwiftUI

// MARK: - Machine page section

/// "Models & providers" on a machine's page: the default model and the providers list.
struct MachineModelsSection: View {
    let machine: Machine
    @State private var current = ""
    @State private var connectedCount: Int?

    var body: some View {
        Section {
            NavigationLink { DefaultModelPicker(machine: machine) { current = $0 } } label: {
                LabeledContent {
                    Text(current.isEmpty ? "—" : current).lineLimit(1).foregroundStyle(Theme.textSecondary)
                } label: {
                    Label("Default model", systemImage: "bolt")
                }
            }
            NavigationLink { ProvidersView(machine: machine) } label: {
                LabeledContent {
                    Text(connectedCount.map { "\($0) connected" } ?? "").foregroundStyle(Theme.textSecondary)
                } label: {
                    Label("Providers", systemImage: "square.stack.3d.up")
                }
            }
        } header: {
            Text("Models & providers")
        } footer: {
            Text("The default model is what new chats and bots without their own model use on \(machine.label).")
        }
        .task(id: machine.isConnected) {
            guard machine.isConnected, let c = try? await machine.modelCatalog() else { return }
            current = c.currentModel
            connectedCount = c.providers.filter(\.authenticated).count
        }
    }
}

// MARK: - Default model

struct DefaultModelPicker: View {
    let machine: Machine
    var onChanged: (String) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var providers: [ModelProvider] = []
    @State private var current = ""
    @State private var currentProvider = ""
    @State private var query = ""
    @State private var loading = true
    @State private var error: String?
    @State private var confirm: (message: String, provider: String, model: String)?

    private var visible: [ModelProvider] {
        providers.filter(\.authenticated).compactMap { p in
            let m = query.isEmpty ? p.models : p.models.filter { $0.localizedCaseInsensitiveContains(query) }
            let nameHit = !query.isEmpty && p.name.localizedCaseInsensitiveContains(query)
            let models = nameHit ? p.models : m
            return models.isEmpty ? nil : ModelProvider(slug: p.slug, name: p.name, models: models, authenticated: true)
        }
    }

    var body: some View {
        List {
            if loading && providers.isEmpty { HStack { Spacer(); ProgressView(); Spacer() } }
            if !loading && visible.isEmpty {
                Text(query.isEmpty ? "No connected providers yet. Add one under Providers." : "No models match “\(query)”.")
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
            }
            ForEach(visible) { p in
                Section {
                    ModelRows(provider: p, current: current, currentProvider: currentProvider,
                              collapsed: query.isEmpty && visible.count > 1) { m in
                        Task { await pick(p.slug, m) }
                    }
                } header: { Text(p.name) }
                .listRowBackground(Theme.surface)
            }
            if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
        }
        .searchable(text: $query, prompt: "Search models or providers")
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Default model")
        .workspaceBar()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await load(refresh: true) } } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh model lists")
            }
        }
        .refreshable { await load(refresh: true) }
        .task { await load() }
        .alert("Switch model?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
            Button("Keep current", role: .cancel) {}
            Button("Switch anyway") { if let c = confirm { Task { await pick(c.provider, c.model, confirmed: true) } } }
        } message: { Text(confirm?.message ?? "") }
    }

    private func load(refresh: Bool = false) async {
        loading = true
        defer { loading = false }
        do {
            let c = try await machine.modelCatalog(refresh: refresh)
            providers = c.providers; current = c.currentModel; currentProvider = c.currentProvider
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func pick(_ provider: String, _ model: String, confirmed: Bool = false) async {
        do {
            if let msg = try await machine.setDefaultModel(provider: provider, model: model, confirmed: confirmed) {
                confirm = (msg, provider, model); return
            }
            current = model; currentProvider = provider
            onChanged(model)
            Haptics.success()
        } catch { self.error = error.localizedDescription }
    }
}

/// A provider's models: the first few, with "Show all N" for long lists.
private struct ModelRows: View {
    let provider: ModelProvider
    let current: String
    let currentProvider: String
    var collapsed: Bool
    let onPick: (String) -> Void
    @State private var expanded = false

    var body: some View {
        let limit = 6
        let models = (collapsed && !expanded) ? Array(provider.models.prefix(limit)) : provider.models
        ForEach(models, id: \.self) { m in
            Button { onPick(m) } label: {
                HStack {
                    Text(m).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    Spacer()
                    if m == current && (currentProvider.isEmpty || currentProvider == provider.slug) {
                        Image(systemName: "checkmark").foregroundStyle(Theme.textPrimary)
                    }
                }
            }
        }
        if collapsed && provider.models.count > limit {
            Button(expanded ? "Show fewer" : "Show all \(provider.models.count)") {
                withAnimation(.snappy) { expanded.toggle() }
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(Theme.textSecondary)
        }
    }
}

// MARK: - Providers list

struct ProvidersView: View {
    let machine: Machine
    @State private var entries: [ProviderEntry] = []
    @State private var keys: [ApiKeyVar] = []
    @State private var oauth: [OAuthProviderInfo] = []
    @State private var endpoints: [CustomEndpointInfo] = []
    @State private var local: LocalStatus?
    @State private var query = ""
    @State private var loading = true

    private var connected: [ProviderEntry] { entries.filter(\.connected) }
    private var searchHits: [ProviderEntry] {
        entries.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.slug.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            if query.isEmpty {
                Section {
                    NavigationLink {
                        AddProviderView(machine: machine, oauth: oauth, keys: keys) { await load() }
                    } label: {
                        Label("Add a provider", systemImage: "plus.circle.fill").font(.body.weight(.semibold))
                    }
                }
                .listRowBackground(Theme.surface)

                Section {
                    if loading && entries.isEmpty { ProgressView() }
                    if !loading && connected.isEmpty && endpoints.isEmpty && (local?.downloaded.isEmpty ?? true) {
                        Text("Nothing connected yet.").font(.footnote).foregroundStyle(Theme.textSecondary)
                    }
                    ForEach(connected) { e in providerLink(e) }
                    ForEach(endpoints) { ep in
                        NavigationLink { CustomEndpointForm(machine: machine, existing: ep) { await load() } } label: {
                            ProviderRow(name: ep.name, subtitle: ep.baseURL, methods: [.custom],
                                        badge: ep.isCurrent ? "Default" : nil)
                        }
                    }
                    if let local, !local.downloaded.isEmpty {
                        NavigationLink { LocalModelsView(machine: machine) } label: {
                            ProviderRow(name: "Local models", subtitle: "\(local.downloaded.count) on this machine",
                                        methods: [.local], badge: local.activeModel != nil ? "Running" : nil)
                        }
                    }
                } header: { Text("Connected") }
                .listRowBackground(Theme.surface)
            } else {
                Section {
                    ForEach(searchHits) { e in providerLink(e) }
                    if searchHits.isEmpty {
                        Text("No provider matches “\(query)”. Try Add a provider → Custom endpoint.")
                            .font(.footnote).foregroundStyle(Theme.textSecondary)
                    }
                } header: { Text("All providers") }
                .listRowBackground(Theme.surface)
            }
        }
        .searchable(text: $query, prompt: "Search \(entries.count) providers")
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Providers")
        .workspaceBar()
        .refreshable { await load() }
        .task { await load() }
    }

    private func providerLink(_ e: ProviderEntry) -> some View {
        NavigationLink {
            ProviderDetailView(machine: machine, entry: e,
                               keys: keys.filter { $0.provider == e.slug },
                               account: oauth.first { $0.id == e.slug }) { await load() }
        } label: {
            ProviderRow(name: e.name, subtitle: e.connected ? (e.detail.isEmpty ? "\(e.models.count) models" : e.detail)
                                                            : "Not connected",
                        methods: e.methods, badge: nil)
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        let r = await machine.providerEntries()
        entries = r.entries; keys = r.keys; oauth = r.oauth; endpoints = r.endpoints; local = r.local
    }
}

private struct ProviderRow: View {
    let name: String
    let subtitle: String
    let methods: Set<ProviderMethod>
    let badge: String?

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surfaceRaised)
                Text(String(name.prefix(1)).uppercased()).font(.subheadline.weight(.bold)).foregroundStyle(Theme.textPrimary)
            }
            .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    if let badge {
                        Text(badge).font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.surfaceRaised, in: Capsule())
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                Text(subtitle).font(.caption).foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
            Spacer()
            HStack(spacing: 4) {
                ForEach(Array(methods).sorted { $0.rawValue < $1.rawValue }, id: \.self) {
                    Image(systemName: $0.icon).font(.caption).foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }
}

// MARK: - One provider

struct ProviderDetailView: View {
    let machine: Machine
    let entry: ProviderEntry
    let keys: [ApiKeyVar]
    let account: OAuthProviderInfo?
    let onChange: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var keySheet: ApiKeyVar?
    @State private var signIn: OAuthProviderInfo?
    @State private var confirmRemove = false
    @State private var modelQuery = ""
    @State private var current = ""
    @State private var error: String?
    @State private var busy = false
    @State private var confirmModel: (message: String, model: String)?

    private var models: [String] {
        modelQuery.isEmpty ? entry.models : entry.models.filter { $0.localizedCaseInsensitiveContains(modelQuery) }
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Status", value: entry.connected ? "Connected" : "Not connected")
                if !entry.detail.isEmpty { LabeledContent("Using", value: entry.detail) }
                if let d = entry.docsURL, let u = URL(string: d) {
                    Button("Get a key or learn more") { openURL(u) }
                }
            }

            if let account {
                Section {
                    if account.flow == "external" {
                        Text("Sign in on \(machine.label) by running:").font(.footnote).foregroundStyle(Theme.textSecondary)
                        Text(account.cliCommand).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    } else if account.loggedIn {
                        LabeledContent("Account", value: account.account ?? "Signed in")
                        Button("Sign in again") { signIn = account }
                        if !account.inherited {
                            Button("Sign out", role: .destructive) { Task { await signOut(account, mode: account.splitSignOut ? "sign_out" : nil) } }
                        }
                    } else {
                        Button { signIn = account } label: { Label("Sign in with \(account.name)", systemImage: "person.crop.circle.badge.plus") }
                    }
                } header: { Text("Account") }
            }

            if !keys.isEmpty {
                Section {
                    ForEach(keys) { k in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(k.key).font(.system(.footnote, design: .monospaced))
                                Text(k.isSet ? (k.redacted ?? "Set") : "Not set").font(.caption).foregroundStyle(Theme.textTertiary)
                            }
                            Spacer()
                            Button(k.isSet ? "Replace" : "Add") { keySheet = k }.buttonStyle(.bordered)
                        }
                        .swipeActions {
                            if k.isSet {
                                Button(role: .destructive) { Task { await removeKey(k) } } label: { Label("Remove", systemImage: "trash") }
                            }
                        }
                    }
                } header: { Text("API keys") } footer: { Text("Swipe left on a key to remove it.") }
            }

            if entry.connected && !entry.models.isEmpty {
                Section {
                    if entry.models.count > 12 {
                        TextField("Filter \(entry.models.count) models", text: $modelQuery)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    ForEach(models.prefix(200), id: \.self) { m in
                        Button { Task { await makeDefault(m) } } label: {
                            HStack {
                                Text(m).foregroundStyle(Theme.textPrimary).lineLimit(1)
                                Spacer()
                                if m == current { Text("Default").font(.caption).foregroundStyle(Theme.textTertiary) }
                            }
                        }
                    }
                } header: { Text("Models") } footer: { Text("Tap a model to make it \(machine.label)'s default.") }
            }

            if entry.connected {
                Section {
                    Button("Remove \(entry.name)", role: .destructive) { confirmRemove = true }
                } footer: { Text("Removes every key and sign-in Hermes holds for \(entry.name) on \(machine.label).") }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
        }
        .listRowBackground(Theme.surface)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(entry.name)
        .workspaceBar()
        .overlay { if busy { ProgressView() } }
        .sheet(item: $keySheet) { k in ApiKeySheet(machine: machine, variable: k) { await onChange() } }
        .sheet(item: $signIn) { a in OAuthSignInSheet(machine: machine, provider: a) { await onChange() } }
        .confirmationDialog("Remove \(entry.name)?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Task { await removeAll() } }
        } message: { Text("Bots using its models will need another model.") }
        .alert("Switch model?", isPresented: Binding(get: { confirmModel != nil }, set: { if !$0 { confirmModel = nil } })) {
            Button("Keep current", role: .cancel) {}
            Button("Switch anyway") { if let c = confirmModel { Task { await makeDefault(c.model, confirmed: true) } } }
        } message: { Text(confirmModel?.message ?? "") }
        .task { current = (try? await machine.modelCatalog())?.currentModel ?? "" }
    }

    private func makeDefault(_ m: String, confirmed: Bool = false) async {
        do {
            if let msg = try await machine.setDefaultModel(provider: entry.slug, model: m, confirmed: confirmed) {
                confirmModel = (msg, m); return
            }
            current = m
            Haptics.success()
        } catch { self.error = error.localizedDescription }
    }

    private func removeKey(_ k: ApiKeyVar) async {
        do { try await machine.deleteKey(k.key); await onChange(); dismiss() } catch { self.error = error.localizedDescription }
    }

    private func signOut(_ a: OAuthProviderInfo, mode: String?) async {
        do { try await machine.signOutOAuth(a.id, mode: mode); await onChange(); dismiss() } catch { self.error = error.localizedDescription }
    }

    private func removeAll() async {
        busy = true
        defer { busy = false }
        do {
            try await machine.disconnectProvider(slug: entry.slug)
            Haptics.success()
            await onChange()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

// MARK: - Add a provider

struct AddProviderView: View {
    let machine: Machine
    let oauth: [OAuthProviderInfo]
    let keys: [ApiKeyVar]
    let onChange: () async -> Void
    @State private var query = ""
    @State private var keySheet: ApiKeyVar?
    @State private var signIn: OAuthProviderInfo?

    /// One row per provider that takes an API key (its primary secret).
    private var keyProviders: [ApiKeyVar] {
        var seen = Set<String>()
        return keys.filter { $0.isSecret && seen.insert($0.provider).inserted }
            .filter { query.isEmpty || $0.providerLabel.localizedCaseInsensitiveContains(query) || $0.key.localizedCaseInsensitiveContains(query) }
    }
    private var accounts: [OAuthProviderInfo] {
        oauth.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            Section {
                NavigationLink { CustomEndpointForm(machine: machine, existing: nil, onChange: onChange) } label: {
                    Label { VStack(alignment: .leading) {
                        Text("Custom endpoint")
                        Text("OpenAI, Anthropic or Codex-compatible server, LM Studio, Ollama, vLLM…")
                            .font(.caption).foregroundStyle(Theme.textTertiary)
                    } } icon: { Image(systemName: ProviderMethod.custom.icon) }
                }
                NavigationLink { LocalModelsView(machine: machine) } label: {
                    Label { VStack(alignment: .leading) {
                        Text("Local models")
                        Text("Download and run open models on \(machine.label)").font(.caption).foregroundStyle(Theme.textTertiary)
                    } } icon: { Image(systemName: ProviderMethod.local.icon) }
                }
            }

            if !accounts.isEmpty {
                Section {
                    ForEach(accounts) { a in
                        Button { signIn = a } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(a.name).foregroundStyle(Theme.textPrimary)
                                    Text(a.loggedIn ? (a.account ?? "Signed in") : (a.subtitle ?? (a.flow == "external" ? "Signs in on the machine" : "Sign in with your account")))
                                        .font(.caption).foregroundStyle(Theme.textTertiary).lineLimit(1)
                                }
                                Spacer()
                                if a.loggedIn { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success) }
                            }
                        }
                    }
                } header: { Text("Sign in with an account") }
            }

            Section {
                ForEach(keyProviders) { k in
                    Button { keySheet = k } label: {
                        HStack {
                            Text(k.providerLabel).foregroundStyle(Theme.textPrimary)
                            Spacer()
                            if k.isSet { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success) }
                            else { Text("Add key").font(.caption).foregroundStyle(Theme.textTertiary) }
                        }
                    }
                }
            } header: { Text("API key (\(keyProviders.count))") }
        }
        .listRowBackground(Theme.surface)
        .searchable(text: $query, prompt: "Search providers")
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Add a provider")
        .workspaceBar()
        .sheet(item: $keySheet) { k in ApiKeySheet(machine: machine, variable: k, onChange: onChange) }
        .sheet(item: $signIn) { a in OAuthSignInSheet(machine: machine, provider: a, onChange: onChange) }
    }
}

// MARK: - API key entry

struct ApiKeySheet: View {
    let machine: Machine
    let variable: ApiKeyVar
    let onChange: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var value = ""
    @State private var busy = false
    @State private var message: String?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(variable.isSecret ? "Paste your key" : "Value", text: $value)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: {
                    Text(variable.key)
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if !variable.description.isEmpty { Text(variable.description) }
                        if let u = variable.url.flatMap(URL.init(string:)) {
                            Button("Get a \(variable.providerLabel) key") { openURL(u) }.font(.footnote)
                        }
                        Text("Hermes checks the key with \(variable.providerLabel) before saving it on \(machine.label).")
                    }
                }
                if let message {
                    Text(message).font(.footnote).foregroundStyle(failed ? Theme.danger : Theme.textSecondary)
                }
            }
            .listRowBackground(Theme.surface)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(variable.providerLabel)
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await save() } } label: {
                        if busy { ProgressView() } else { Text("Save").fontWeight(.semibold) }
                    }
                    .disabled(value.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                }
            }
        }
        .tint(Theme.textPrimary)
        .presentationDetents([.medium, .large])
        .presentationBackground(Theme.background)
    }

    private func save() async {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true; failed = false; message = "Checking…"
        defer { busy = false }
        let check = await machine.validateKey(variable.key, value: v)
        guard check.ok else { failed = true; message = check.message.isEmpty ? "That key was rejected." : check.message; return }
        do {
            try await machine.saveKey(variable.key, value: v)
            Haptics.success()
            await onChange()
            dismiss()
        } catch { failed = true; message = error.localizedDescription }
    }
}

// MARK: - Account sign-in

struct OAuthSignInSheet: View {
    let machine: Machine
    let provider: OAuthProviderInfo
    let onChange: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var start: OAuthStart?
    @State private var session: String?
    @State private var code = ""
    @State private var status = "Starting…"
    @State private var error: String?
    @State private var done = false

    var body: some View {
        NavigationStack {
            Form {
                if provider.flow == "external" {
                    Section {
                        Text("\(provider.name) signs in through its own command-line tool. On \(machine.label), run:")
                        Text(provider.cliCommand).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                        Button("Copy command") { UIPasteboard.general.string = provider.cliCommand; Haptics.tap() }
                    } footer: { Text("Then come back and pull down on Providers to refresh.") }
                } else if let start {
                    switch start {
                    case .deviceCode(_, let userCode, let verifyURL, _):
                        Section {
                            Text("1. Open the sign-in page").font(.subheadline)
                            Button { openURL(verifyURL) } label: { Label(verifyURL.host() ?? "Open", systemImage: "safari") }
                            Text("2. Enter this code").font(.subheadline)
                            HStack {
                                Text(userCode).font(.system(.title2, design: .monospaced).weight(.bold)).textSelection(.enabled)
                                Spacer()
                                Button("Copy") { UIPasteboard.general.string = userCode; Haptics.tap() }.buttonStyle(.bordered)
                            }
                        } footer: { Text(status) }
                    case .browser(_, let authURL):
                        Section {
                            Button { openURL(authURL) } label: { Label("Open \(provider.name) sign-in", systemImage: "safari") }
                            TextField("Paste the code shown after signing in", text: $code)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button("Finish sign-in") { Task { await submit() } }.disabled(code.isEmpty)
                        } footer: { Text("Some providers finish on their own once you approve; others show a code to paste here. \(status)") }
                    }
                } else {
                    Section { HStack { ProgressView(); Text(status) } }
                }
                if done { Label("Signed in", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.success) }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .listRowBackground(Theme.surface)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(provider.name)
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(done ? "Done" : "Cancel") {
                        if !done, let session { Task { await machine.cancelOAuth(session: session) } }
                        dismiss()
                    }
                }
            }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
        .task { await begin() }
    }

    private func begin() async {
        guard provider.flow != "external" else { return }
        do {
            let s = try await machine.startOAuth(provider.id)
            start = s
            switch s {
            case .deviceCode(let sid, _, let u, _): session = sid; status = "Waiting for you to approve…"; openURL(u)
            case .browser(let sid, let u): session = sid; status = ""; openURL(u)
            }
            await poll()
        } catch { self.error = error.localizedDescription }
    }

    private func poll() async {
        guard let session else { return }
        while !Task.isCancelled && !done {
            guard let r = try? await machine.pollOAuth(provider.id, session: session) else {
                try? await Task.sleep(for: .seconds(3)); continue
            }
            switch r.status {
            case "approved":
                done = true
                status = r.model.map { "Signed in. Default model: \($0)" } ?? "Signed in."
                Haptics.success()
                await onChange()
                return
            case "pending":
                try? await Task.sleep(for: .seconds(1))
            default:
                error = r.message ?? "Sign-in \(r.status)."
                return
            }
        }
    }

    private func submit() async {
        guard let session else { return }
        do {
            let r = try await machine.submitOAuthCode(provider.id, session: session,
                                                      code: code.trimmingCharacters(in: .whitespacesAndNewlines))
            if r.ok { done = true; Haptics.success(); await onChange() }
            else { error = r.message ?? "That code didn't work." }
        } catch { self.error = error.localizedDescription }
    }
}

// MARK: - Custom endpoint

struct CustomEndpointForm: View {
    let machine: Machine
    let existing: CustomEndpointInfo?
    let onChange: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var baseURL = ""
    @State private var apiKey = ""
    @State private var apiMode = ""
    @State private var models: [String] = []
    @State private var model = ""
    @State private var makeDefault = true
    @State private var checking = false
    @State private var saving = false
    @State private var message: String?
    @State private var failed = false
    @State private var confirmDelete = false

    private let modes = [("", "Auto-detect"), ("chat_completions", "OpenAI chat completions"),
                         ("anthropic_messages", "Anthropic messages"), ("codex_responses", "OpenAI responses (Codex)")]

    var body: some View {
        Form {
            Section {
                TextField("Name (e.g. Home Ollama)", text: $name)
                TextField("Base URL (http://host:11434/v1)", text: $baseURL)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField(existing?.hasKey == true ? "API key (leave empty to keep)" : "API key (if needed)", text: $apiKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Picker("API type", selection: $apiMode) {
                    ForEach(modes, id: \.0) { Text($0.1).tag($0.0) }
                }
            } footer: { Text("Works with LM Studio, Ollama, vLLM, llama.cpp, LiteLLM, OpenRouter-style gateways and other compatible servers.") }

            Section {
                Button { Task { await check() } } label: {
                    HStack { Text(models.isEmpty ? "Check and load models" : "Reload models"); Spacer(); if checking { ProgressView() } }
                }
                .disabled(baseURL.isEmpty || checking)
                if !models.isEmpty {
                    Picker("Model", selection: $model) { ForEach(models, id: \.self) { Text($0).tag($0) } }
                } else {
                    TextField("Model id (if the server doesn't list models)", text: $model)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Toggle("Make it the default model", isOn: $makeDefault).tint(Theme.success)
            }
            if let message { Text(message).font(.footnote).foregroundStyle(failed ? Theme.danger : Theme.textSecondary) }
            if existing != nil {
                Section { Button("Remove endpoint", role: .destructive) { confirmDelete = true } }
            }
        }
        .listRowBackground(Theme.surface)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(existing == nil ? "Custom endpoint" : existing!.name)
        .workspaceBar()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await save() } } label: {
                    if saving { ProgressView() } else { Text("Save").fontWeight(.semibold) }
                }
                .disabled(name.isEmpty || baseURL.isEmpty || model.isEmpty || saving)
            }
        }
        .confirmationDialog("Remove this endpoint?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Task { await remove() } }
        }
        .onAppear {
            guard let e = existing, name.isEmpty else { return }
            name = e.name; baseURL = e.baseURL; apiMode = e.apiMode; models = e.models; model = e.model
            makeDefault = e.isCurrent
        }
    }

    private func check() async {
        checking = true; failed = false; message = nil
        defer { checking = false }
        do {
            let r = try await machine.validateEndpoint(baseURL: baseURL, apiKey: apiKey, apiMode: apiMode)
            failed = !r.ok
            message = r.message.isEmpty ? (r.ok ? "Connected — \(r.models.count) models." : "Couldn't reach it.") : r.message
            if r.ok {
                baseURL = r.baseURL
                models = r.models
                if !models.contains(model) { model = models.first ?? model }
            }
        } catch { failed = true; message = error.localizedDescription }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            try await machine.saveEndpoint(id: existing?.id, name: name, baseURL: baseURL, apiKey: apiKey,
                                           apiMode: apiMode, model: model, models: models, makeDefault: makeDefault)
            Haptics.success()
            await onChange()
            dismiss()
        } catch { failed = true; message = error.localizedDescription }
    }

    private func remove() async {
        guard let e = existing else { return }
        do { try await machine.deleteEndpoint(e.id); await onChange(); dismiss() }
        catch { failed = true; message = error.localizedDescription }
    }
}

// MARK: - Local models

struct LocalModelsView: View {
    let machine: Machine
    @State private var status: LocalStatus?
    @State private var catalog: [LocalModelRow] = []
    @State private var job: LocalJob?
    @State private var error: String?
    @State private var query = ""
    @State private var confirmDelete: String?

    private var filtered: [LocalModelRow] {
        query.isEmpty ? catalog : catalog.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            if let job {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(job.label.isEmpty ? "Working…" : job.label).font(.subheadline)
                        if let p = job.percent { ProgressView(value: Double(p), total: 100) } else { ProgressView() }
                        if let e = job.error { Text(e).font(.caption).foregroundStyle(Theme.danger) }
                    }
                } header: { Text("In progress") }
            }

            Section {
                if let s = status {
                    LabeledContent("Engine", value: s.runtimeInstalled ? (s.serverRunning ? "Running" : "Installed") : "Not installed")
                    if let a = s.activeModel { LabeledContent("Default", value: a) }
                    ForEach(s.downloaded, id: \.id) { m in
                        Button { Task { await activate(m.id) } } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(m.id).foregroundStyle(Theme.textPrimary).lineLimit(1)
                                    Text(m.size).font(.caption).foregroundStyle(Theme.textTertiary)
                                }
                                Spacer()
                                if s.activeModel == m.id { Image(systemName: "checkmark").foregroundStyle(Theme.textPrimary) }
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) { confirmDelete = m.id } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
                    if s.downloaded.isEmpty {
                        Button { Task { await run(nil, quickstart: true) } } label: {
                            Label("Set up the recommended model", systemImage: "sparkles")
                        }
                        .disabled(job != nil)
                    }
                } else { ProgressView() }
            } header: { Text("On \(machine.label)") } footer: {
                Text("Tap a downloaded model to make it the default. Swipe left to delete it.")
            }

            Section {
                ForEach(filtered) { m in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(m.name).foregroundStyle(Theme.textPrimary)
                                if m.recommended {
                                    Text("Recommended").font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Theme.surfaceRaised, in: Capsule()).foregroundStyle(Theme.textSecondary)
                                }
                            }
                            Text([m.sizeLabel, m.fitSummary].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(m.fits ? Theme.textTertiary : Theme.danger)
                        }
                        Spacer()
                        if m.downloaded {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
                        } else {
                            Button("Get") { Task { await run(m.id, quickstart: false) } }
                                .buttonStyle(.bordered).disabled(job != nil || !m.fits)
                        }
                    }
                }
            } header: { Text("Available") }
            if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
        }
        .listRowBackground(Theme.surface)
        .searchable(text: $query, prompt: "Search models")
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Local models")
        .workspaceBar()
        .refreshable { await load() }
        .task { await load() }
        .confirmationDialog("Delete this model from \(machine.label)?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) { if let id = confirmDelete { Task { await delete(id) } } }
        }
    }

    private func load() async {
        do {
            async let s = machine.localStatus()
            async let c = machine.localCatalog()
            let (st, cat) = try await (s, c)
            status = st; catalog = cat
            error = nil
        } catch { self.error = "Local models aren't available on \(machine.label): \(error.localizedDescription)" }
    }

    private func run(_ id: String?, quickstart: Bool) async {
        do {
            guard let jid = try await machine.startLocal(download: id, quickstart: quickstart) else { await load(); return }
            job = LocalJob(id: jid, status: "running", label: "Starting…", percent: nil, error: nil)
            while let j = job, !j.finished {
                try? await Task.sleep(for: .seconds(2))
                if let next = try? await machine.localJob(jid) { job = next }
            }
            if job?.error == nil { job = nil; Haptics.success() }
            await load()
        } catch { self.error = error.localizedDescription }
    }

    private func activate(_ id: String) async {
        do { try await machine.activateLocal(id); Haptics.success(); try? await Task.sleep(for: .seconds(1)); await load() }
        catch { self.error = error.localizedDescription }
    }

    private func delete(_ id: String) async {
        do { try await machine.deleteLocal(id); await load() } catch { self.error = error.localizedDescription }
    }
}
