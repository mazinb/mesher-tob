import SwiftUI

/// "Vault" on a machine's page. Opens only after Face ID / Touch ID / passcode, and locks again as soon as
/// the app leaves the foreground.
struct VaultGate: View {
    let machine: Machine
    @Environment(\.scenePhase) private var scenePhase
    @State private var unlocked = false
    @State private var trying = false

    var body: some View {
        Group {
            if unlocked {
                VaultView(machine: machine)
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "lock.shield.fill").font(.system(size: 44)).foregroundStyle(Theme.textSecondary)
                    Text("Vault locked").font(.title3.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                    Text("Set a device passcode, then use \(DeviceAuth.biometryName) to see and manage the logins, cards and addresses saved on \(machine.label).")
                        .font(.footnote).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    pill(trying ? "Checking…" : "Unlock", style: .primary) { Task { await unlock() } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.background)
            }
        }
        .navigationTitle("Vault")
        .workspaceBar()
        .task { if !unlocked { await unlock() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { unlocked = false } }
    }

    private func unlock() async {
        guard !trying else { return }
        trying = true
        unlocked = await DeviceAuth.authenticate("Open the vault on \(machine.label)")
        trying = false
    }
}

struct VaultView: View {
    let machine: Machine
    @State private var botName: String = ""
    @State private var items: [VaultItem] = []
    @State private var sources: [VaultSource] = []
    @State private var loading = true
    @State private var error: String?
    @State private var adding: VaultKind?
    @State private var unlocking: VaultSource?
    @State private var removing: VaultItem?
    @State private var query = ""

    private var bot: Bot? { machine.bots.first { $0.name == botName } ?? machine.bots.first }

    var body: some View {
        List {
            if machine.bots.count > 1 {
                Section {
                    Picker("Bot", selection: $botName) {
                        ForEach(machine.bots) { b in Text(b.displayName).tag(b.name) }
                    }
                } footer: {
                    Text("Each bot has its own vault. A bot can only fill what's saved in its vault.")
                }
                .listRowBackground(Theme.surface)
            }

            ForEach(VaultKind.allCases) { kind in
                let rows = filtered(kind)
                Section {
                    if rows.isEmpty {
                        Text(query.isEmpty ? "None saved." : "No matches.").font(.footnote).foregroundStyle(Theme.textTertiary)
                    }
                    ForEach(rows) { item in
                        VaultRow(item: item, kind: kind)
                            .swipeActions {
                                if item.isLocal {
                                    Button(role: .destructive) { removing = item } label: { Label("Delete", systemImage: "trash") }
                                }
                            }
                    }
                    Button { adding = kind } label: { Label("Add \(kind.singular.lowercased())", systemImage: "plus") }
                } header: {
                    Text(kind.title)
                }
                .listRowBackground(Theme.surface)
            }

            if sources.contains(where: { $0.name != "local" }) {
                Section {
                    ForEach(sources.filter { $0.name != "local" }) { s in
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle(isOn: Binding(get: { s.enabled }, set: { on in Task { await setSource(s, on) } })) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.displayName)
                                    Text(!s.installed ? "Not installed on \(machine.label)"
                                         : !s.enabled ? "Off" : s.unlocked ? "Unlocked for this session" : "Locked")
                                        .font(.caption).foregroundStyle(Theme.textTertiary)
                                }
                            }
                            .tint(Theme.success)
                            .disabled(!s.installed)
                            if s.enabled && s.installed {
                                Button(s.unlocked ? "Lock now" : "Unlock…") {
                                    if s.unlocked { Task { await lock(s) } } else { unlocking = s }
                                }
                                .font(.footnote.weight(.medium))
                            }
                        }
                    }
                } header: {
                    Text("Password managers")
                } footer: {
                    Text("Unlocked managers add their logins to the list above until the session ends. The master password is never stored.")
                }
                .listRowBackground(Theme.surface)
            }

            if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
        }
        .searchable(text: $query, prompt: "Search the vault")
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .overlay { if loading && items.isEmpty { ProgressView() } }
        .refreshable { await load() }
        .task(id: botName) { await load() }
        .onAppear { if botName.isEmpty { botName = (machine.bots.first { $0.isDefault } ?? machine.bots.first)?.name ?? "" } }
        .sheet(item: $adding) { kind in
            if let bot { VaultAddSheet(machine: machine, bot: bot, kind: kind) { await load() } }
        }
        .sheet(item: $unlocking) { s in
            if let bot { VaultUnlockSheet(machine: machine, bot: bot, source: s) { await load() } }
        }
        .confirmationDialog("Delete “\(removing?.label ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) { if let r = removing { Task { await remove(r) } } }
        } message: { Text("It's removed from \(bot?.displayName ?? "this bot")'s vault on \(machine.label).") }
    }

    private func filtered(_ kind: VaultKind) -> [VaultItem] {
        items.filter { $0.kind == kind.rawValue }.filter {
            query.isEmpty || $0.label.localizedCaseInsensitiveContains(query)
                || ($0.origin ?? "").localizedCaseInsensitiveContains(query)
                || ($0.identifier ?? "").localizedCaseInsensitiveContains(query)
        }
        .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    private func load() async {
        guard let bot else { loading = false; return }
        loading = true
        defer { loading = false }
        do {
            async let i = machine.vaultItems(bot: bot)
            async let s = machine.vaultSources(bot: bot)
            let (newItems, newSources) = try await (i, s)
            items = newItems
            sources = newSources
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func remove(_ item: VaultItem) async {
        guard let bot else { return }
        do { try await machine.vaultRemove(item, bot: bot); Haptics.success(); await load() }
        catch { self.error = error.localizedDescription }
    }

    private func setSource(_ s: VaultSource, _ on: Bool) async {
        guard let bot else { return }
        do { try await machine.vaultSetSource(s.name, enabled: on, bot: bot); await load() }
        catch { self.error = error.localizedDescription }
    }

    private func lock(_ s: VaultSource) async {
        guard let bot else { return }
        do { try await machine.vaultLock(s.name, bot: bot); await load() }
        catch { self.error = error.localizedDescription }
    }
}

private struct VaultRow: View {
    let item: VaultItem
    let kind: VaultKind

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: kind.icon).foregroundStyle(Theme.textSecondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.label).foregroundStyle(Theme.textPrimary).lineLimit(1)
                let sub = [item.identifier, item.origin.flatMap { URL(string: $0)?.host() ?? $0 }]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if !sub.isEmpty { Text(sub).font(.caption).foregroundStyle(Theme.textTertiary).lineLimit(1) }
            }
            Spacer()
            if item.hasOTP { Image(systemName: "timer").font(.caption).foregroundStyle(Theme.textTertiary) }
            if !item.isLocal {
                Text(item.backend.capitalized).font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Theme.surfaceRaised, in: Capsule()).foregroundStyle(Theme.textSecondary)
            }
        }
    }
}

/// Adds a login, card or address. Fields use the phone's AutoFill, so saved passwords and cards can fill
/// them. The secret goes to the machine in `vault.add` and isn't kept here.
private struct VaultAddSheet: View {
    let machine: Machine
    let bot: Bot
    let kind: VaultKind
    let onDone: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var f: [String: String] = [:]
    @State private var idType = "email"
    @State private var saving = false
    @State private var error: String?

    private func b(_ k: String) -> Binding<String> { Binding(get: { f[k] ?? "" }, set: { f[k] = $0 }) }
    private func v(_ k: String) -> String { (f[k] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(kind == .payment ? "Label (e.g. Personal Visa)" : kind == .address ? "Label (e.g. Home)" : "Label (e.g. GitHub)", text: b("label"))
                } footer: { Text("What the bot and you see in lists. Don't put secrets here.") }

                switch kind {
                case .login:
                    Section {
                        TextField("Website (https://github.com)", text: b("origin"))
                            .keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Picker("Sign in with", selection: $idType) {
                            Text("Email").tag("email"); Text("Username").tag("username"); Text("Phone").tag("phone")
                        }
                        TextField(idType == "phone" ? "Phone number" : idType == "email" ? "Email" : "Username", text: b("identifier"))
                            .textContentType(idType == "phone" ? .telephoneNumber : .username)
                            .keyboardType(idType == "phone" ? .phonePad : idType == "email" ? .emailAddress : .default)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Password", text: b("password")).textContentType(.password)
                        SecureField("Authenticator key (optional)", text: b("otp_secret"))
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    } footer: { Text("Hermes only fills this login on exactly this site. An authenticator key lets it generate 2FA codes itself.") }
                case .payment:
                    Section {
                        TextField("Card number", text: b("card_number")).textContentType(.creditCardNumber).keyboardType(.numberPad)
                        TextField("Name on card", text: b("cardholder_name")).textContentType(.creditCardName)
                        HStack {
                            TextField("MM", text: b("exp_month")).textContentType(.creditCardExpirationMonth).keyboardType(.numberPad)
                            Text("/").foregroundStyle(Theme.textTertiary)
                            TextField("YYYY", text: b("exp_year")).textContentType(.creditCardExpirationYear).keyboardType(.numberPad)
                        }
                        SecureField("CVC", text: b("cvc")).textContentType(.creditCardSecurityCode).keyboardType(.numberPad)
                        TextField("Billing postcode (optional)", text: b("billing_postal_code")).textContentType(.postalCode)
                    } footer: { Text("Saved cards appear above the keyboard. Hermes asks you to confirm with \(DeviceAuth.biometryName) every time it fills a card.") }
                    Section {
                        TextField("Only on this site (optional)", text: b("origin"))
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                case .address:
                    Section {
                        TextField("Address line 1", text: b("address_line1")).textContentType(.streetAddressLine1)
                        TextField("Address line 2 (optional)", text: b("address_line2")).textContentType(.streetAddressLine2)
                        TextField("City", text: b("city")).textContentType(.addressCity)
                        TextField("State / province (optional)", text: b("state")).textContentType(.addressState)
                        TextField("Postcode", text: b("postal_code")).textContentType(.postalCode)
                        TextField("Country", text: b("country")).textContentType(.countryName)
                    }
                }
                Section {
                    Label("Saved to \(bot.displayName)'s vault on \(machine.label). The model never sees it, and it isn't kept on this phone.",
                          systemImage: "lock.shield").font(.footnote).foregroundStyle(Theme.textSecondary)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .listRowBackground(Theme.surface)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("Add \(kind.singular.lowercased())")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { f = [:]; dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await save() } } label: { saving ? AnyView(ProgressView()) : AnyView(Text("Save").fontWeight(.semibold)) }
                        .disabled(!valid || saving)
                }
            }
            .overlay { if scenePhase != .active { Theme.background.ignoresSafeArea() } }
        }
        .tint(Theme.textPrimary)
        .privacySensitive()
        .presentationBackground(Theme.background)
    }

    private var valid: Bool {
        guard !v("label").isEmpty else { return false }
        switch kind {
        case .login: return !v("origin").isEmpty && !v("identifier").isEmpty && !(f["password"] ?? "").isEmpty
        case .payment: return v("card_number").filter(\.isNumber).count >= 12 && !v("exp_month").isEmpty && !v("exp_year").isEmpty && !v("cvc").isEmpty
        case .address: return !v("address_line1").isEmpty && !v("city").isEmpty && !v("postal_code").isEmpty && !v("country").isEmpty
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        var secret: [String: String] = [:]
        var origin = v("origin")
        if !origin.isEmpty && !origin.contains("://") { origin = "https://" + origin }
        switch kind {
        case .login:
            secret = ["identifier_type": idType, "identifier": v("identifier"), "password": f["password"] ?? ""]
            if !v("otp_secret").isEmpty { secret["otp_secret"] = v("otp_secret") }
        case .payment:
            for k in ["cardholder_name", "exp_month", "exp_year", "cvc", "billing_postal_code"] where !v(k).isEmpty { secret[k] = v(k) }
            secret["card_number"] = v("card_number").filter(\.isNumber)
            if secret["exp_year"]?.count == 2 { secret["exp_year"] = "20" + (secret["exp_year"] ?? "") }
        case .address:
            for k in ["address_line1", "address_line2", "city", "state", "postal_code", "country"] where !v(k).isEmpty { secret[k] = v(k) }
        }
        do {
            try await machine.vaultAdd(kind: kind, label: v("label"), origin: origin.isEmpty ? nil : origin, secret: secret, bot: bot)
            f = [:]
            Haptics.success()
            await onDone()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private struct VaultUnlockSheet: View {
    let machine: Machine
    let bot: Bot
    let source: VaultSource
    let onDone: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Master password", text: $password).textContentType(.password)
                } footer: {
                    Text("Used by \(source.displayName) on \(machine.label) to unlock for this session. It isn't stored on the machine or this phone.")
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .listRowBackground(Theme.surface)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("Unlock \(source.displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { password = ""; dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Unlock") {
                        Task {
                            busy = true
                            defer { busy = false }
                            do {
                                try await machine.vaultUnlock(source.name, password: password, bot: bot)
                                password = ""
                                await onDone()
                                dismiss()
                            } catch { self.error = error.localizedDescription }
                        }
                    }
                    .disabled(password.isEmpty || busy)
                }
            }
        }
        .tint(Theme.textPrimary)
        .privacySensitive()
        .presentationDetents([.medium])
        .presentationBackground(Theme.background)
    }
}
