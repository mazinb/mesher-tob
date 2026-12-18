import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appLockEnabled") private var lockEnabled = false
    @State private var lockRequest = UUID()
    @State private var checkingLock = false
    @State private var lockFailed = false
    @State private var briefing: HubRequest?
    @State private var showAdd = false
    @State private var voice = Voice.shared
    @State private var confirmClearBrowser = false
    @State private var browserCleared = false
    @State private var recon = ReconConnection.shared
    @AppStorage("flowsEnabled") private var flowsEnabled = true
    @AppStorage("appearance") private var appearance: AppearanceMode = .system

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        HermesMark(size: 44)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Your Hermes machines").font(.headline)
                            Text("Each machine is a Hermes gateway serving the Webapp. Their bots all appear on the home screen.")
                                .font(.footnote).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .padding(.vertical, 6)
                }

                Section("Machines") {
                    ForEach(store.machines) { m in
                        NavigationLink { MachineDetailView(machine: m) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "desktopcomputer").foregroundStyle(Theme.textSecondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(m.label)
                                    Text(m.url.absoluteString).font(.caption).foregroundStyle(Theme.textTertiary).lineLimit(1)
                                }
                                Spacer()
                                Text("\(m.bots.count) bots").font(.caption).foregroundStyle(Theme.textTertiary)
                                MachineStatusDot(status: m.shownStatus)
                            }
                        }
                    }
                    Button { showAdd = true } label: { Label("Add a machine", systemImage: "plus") }
                }

                Section("Mailboxes") {
                    // The mailbox the agent sends from; reachable whenever a machine is.
                    AccountRow(icon: "paperplane.fill", title: "Agent mailbox",
                               status: store.machines.contains(where: \.isShownConnected) ? "Connected" : "Not connected",
                               statusColor: store.machines.contains(where: \.isShownConnected) ? Theme.success : Theme.textTertiary)
                    // The user's own mailbox the agent watches on their behalf.
                    AccountRow(icon: "envelope", title: "Linked Gmail",
                               status: recon.connected ? "Connected" : "Not connected",
                               statusColor: recon.connected ? Theme.success : Theme.textTertiary)
                }

                Section {
                    Toggle("Flows", isOn: $flowsEnabled)
                        .tint(Theme.success)
                } header: {
                    Text("Workflows")
                } footer: {
                    Text("The Flows tab shows the mail automations the agent runs on this machine - rules, approvals, and editing flows in chat.")
                }

                Section("Daily briefing") {
                    ForEach(store.machines.filter(\.isSignedIn)) { m in
                        if let bot = m.pulseDefault ?? m.bots.first {
                            Button { briefing = HubRequest(.pulse,bot:bot) } label: {
                                HStack {
                                    Text(m.label)
                                    Spacer()
                                    Text(m.alerts.pulse.profiles[bot.name]?.time ?? "07:30")
                                    Image(systemName:"chevron.right")
                                }
                            }
                        }
                    }
                }.sheet(item:$briefing) { request in
                    PulseHub(request:request) { _,_ in }
                }
                Section("Appearance") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(AppearanceMode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Theme.surface)
                }

                Section("Privacy") {
                    Toggle("Lock app", isOn: Binding(get: { lockEnabled }, set: { value in
                        let request = lockRequest
                        checkingLock = true
                        Task {
                            let ok = await DeviceAuth.authenticate(value ? "Enable app lock" : "Disable app lock")
                            guard request == lockRequest else { return }
                            checkingLock = false
                            lockFailed = !ok
                            if ok { lockEnabled = value }
                        }
                    })).disabled(checkingLock)
                        .onDisappear { lockRequest = UUID(); checkingLock = false }
                    Text("Require device authentication when opening the app or returning from the background.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if lockFailed { Text("Check your device passcode settings and try again.").foregroundStyle(.red) }
                }
                Section("Voice") {
                    Toggle("Read replies aloud", isOn: $voice.readAloud).tint(Theme.success)
                    Text("Tap the waveform in any chat for a hands-free conversation. Dictation and speech run on this phone.")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }

                Section("Browser") {
                    Button(browserCleared ? "Browsing data cleared" : "Clear browsing data", role: .destructive) { confirmClearBrowser = true }
                        .disabled(browserCleared)
                    Text("Links from chats and artifacts open in the in-app browser. Its cookies and logins stay on this phone until you clear them.")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }
                .confirmationDialog("Clear browsing data?", isPresented: $confirmClearBrowser, titleVisibility: .visible) {
                    Button("Clear cookies, logins and site data", role: .destructive) {
                        Task { await BrowserStore.clear(); browserCleared = true }
                    }
                }

                Section("About") {
                    LabeledContent("App", value: "Hermes for iOS \(ServerSettings.appVersion) (\(ServerSettings.buildNumber))")
                    Link("Hermes Agent by Nous Research", destination: URL(string: "https://github.com/NousResearch/hermes-agent")!)
                    Link("Bot Mode guide", destination: URL(string: "https://github.com/NousResearch/hermes-agent/blob/main/website/docs/user-guide/bot-mode.md")!)
                }
            }
            .listRowBackground(Theme.surface)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.fontWeight(.semibold) }
            }
            .sheet(isPresented: $showAdd) { AddMachineSheet() }
        }
        .tint(Theme.textPrimary)
        .onAppear { if !store.hasMachines { showAdd = true } }
    }
}

struct AddMachineSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var allowHTTP = false
    @State private var urlText = ""
    @State private var label = ""
    @State private var token = ""
    @State private var useToken = false
    @State private var showGuide = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://machine.tailnet.ts.net", text: $urlText)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if let endpoint = ServerSettings.normalize(urlText) {
                        Text("Connecting to " + endpoint.absoluteString).font(.caption)
                        Text("HTTPS tunnels normally use port 443. For a direct Webapp connection, check port 9120.").font(.footnote)
                    }
                    TextField("Name (e.g. Mac Studio, VPS)", text: $label)
                    if useToken { SecureField("Access token", text: $token) }
                } header: {
                    Text("Webapp address")
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Use HTTPS or Tailscale. Bare addresses use HTTPS. For an unencrypted LAN server, enter its full http:// address and port.")
                        Button { showGuide = true } label: {
                            Label("How do I get the address and sign-in?", systemImage: "questionmark.circle")
                                .font(.footnote.weight(.semibold))
                        }
                        .foregroundStyle(Theme.textPrimary)
                        Button(useToken ? "Sign in with a browser instead" : "Advanced: use an access token") {
                            withAnimation { useToken.toggle() }
                        }
                        .font(.footnote).foregroundStyle(Theme.textTertiary)
                    }
                }
                Section {
                    if ServerSettings.normalize(urlText)?.scheme == "http" {
                        Toggle("Allow unencrypted HTTP. Others on the network could read my token and control this machine.", isOn: $allowHTTP)
                    }
                    Button { Task { await add() } } label: {
                        HStack {
                            Text(useToken ? "Connect" : "Sign in").fontWeight(.semibold)
                            Spacer()
                            if busy { ProgressView() } else { Image(systemName: useToken ? "key" : "arrow.up.forward.app") }
                        }
                    }
                    .disabled((ServerSettings.normalize(urlText)?.scheme == "http" && !allowHTTP) || busy || urlText.isEmpty || (useToken && token.isEmpty))
                } footer: {
                    if !useToken { Text("A browser sheet opens: sign in with your Nous account, or the username and password set with `hermes dashboard password`.") }
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .listRowBackground(Theme.surface)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .onChange(of: urlText) { allowHTTP = false }
            .navigationTitle("Add a machine")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } } }
            .navigationDestination(isPresented: $showGuide) { SetupGuideView() }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
    }

    private func add() async {
        guard let url = ServerSettings.normalize(urlText) else { error = "That doesn't look like a valid address."; return }
        guard url.scheme != "http" || allowHTTP else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            try await store.addMachine(url: url, label: label.trimmingCharacters(in: .whitespaces),
                                       token: useToken ? token.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
            Haptics.success()
            dismiss()
        } catch SignInError.cancelled {
        } catch {
            self.error = error.localizedDescription
            Haptics.warning()
        }
    }
}

struct MachineDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let machine: Machine
    @State private var label = ""
    @State private var token = ""
    @State private var busy = false
    @State private var error: String?
    @State private var confirmSignOut = false
    @State private var confirmRemove = false
    @State private var acceptHTTP = false

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $label).onSubmit { store.rename(machine, to: label) }
                LabeledContent("Address", value: machine.url.absoluteString)
                ConnectionCheck(machine: machine)
                if machine.isSignedIn {
                    NavigationLink("Notifications and tasks") { AlertSettings(machine: machine) }
                }
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        MachineStatusDot(status: machine.shownStatus)
                        Text(statusText).foregroundStyle(Theme.textSecondary)
                    }
                }
                if let p = machine.tokens?.provider, !p.isEmpty {
                    LabeledContent("Signed in with", value: p == "nous" ? "Nous account" : p.capitalized)
                }
                LabeledContent("Bots", value: "\(machine.bots.count)")
                LabeledContent("Group chats", value: "\(machine.rooms.count)")
            }
            if machine.isSignedIn {
                MachineModelsSection(machine: machine)
                Section {
                    NavigationLink { VaultGate(machine: machine) } label: {
                        Label("Vault", systemImage: "lock.shield")
                    }
                } footer: {
                    Text("Logins, cards and addresses your bots can fill without the model seeing them. Opens with \(DeviceAuth.biometryName).")
                }
            }
            if !ServerSettings.permits(machine.saved) {
                Toggle("Allow unencrypted HTTP to this machine. Others on the network could read my token and control it.", isOn: $acceptHTTP)
            }
            Section {
                Button {
                    Task {
                        busy = true; defer { busy = false }
                        do { try await machine.signIn(); error = nil } catch SignInError.cancelled {} catch { self.error = error.localizedDescription }
                    }
                } label: { HStack { Text(machine.isSignedIn ? "Sign in again" : "Sign in"); Spacer(); if busy { ProgressView() } } }
                SecureField("Or paste an access token", text: $token)
                if !token.isEmpty {
                    Button("Connect with token") {
                        Task { do { try await machine.useAccessToken(token); token = "" } catch { self.error = error.localizedDescription } }
                    }
                }
                if machine.isSignedIn {
                    Button("Reconnect") { Task { await machine.connect() } }
                    Button("Sign out", role: .destructive) { confirmSignOut = true }
                        .confirmationDialog("Sign out of this machine?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                            Button("Sign out", role: .destructive) { token = ""; machine.signOut() }
                        } message: {
                            Text("This clears local bot details, chat previews and cached artifacts. Files and chats on the machine stay intact.")
                        }
                }
            }
            .disabled(!ServerSettings.permits(machine.saved) && !acceptHTTP)
            Section {
                Button("Remove this machine", role: .destructive) { confirmRemove = true }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
        }
        .listRowBackground(Theme.surface)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(machine.label)
        .workspaceBar()
        .onAppear { label = machine.label }
        .onDisappear { if label != machine.label && !label.isEmpty { store.rename(machine, to: label) } }
        .confirmationDialog("Remove \(machine.label)?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { store.remove(machine); dismiss() }
        } message: {
            Text("Its bots disappear from this phone. Nothing is deleted on the machine.")
        }
    }

    private var statusText: String {
        switch machine.shownStatus {
        case .signedOut: return "Signed out"
        case .connecting: return "Connecting…"
        case .connected: return machine.gateway.canonical ? "Connected" : "Connected (older gateway)"
        case .failed(let m): return m
        }
    }
}


// MARK: - Setup guide

/// How to turn on web access on a Hermes machine and sign in from the phone: from Hermes Desktop,
/// from a terminal (SSH, no screen), or by asking Hermes in chat. The same text is on the setup page
/// of the support site.
struct SetupGuideView: View {
    enum Way: String, CaseIterable, Identifiable {
        case desktop = "Desktop app", terminal = "Terminal", chat = "Ask Hermes"
        var id: String { rawValue }
    }
    @State private var way: Way = .desktop

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Your phone talks to the Hermes web app on your computer or server. Turn it on there, then come back with its address.")
                    .font(.subheadline).foregroundStyle(Theme.textSecondary)
                Picker("How", selection: $way) {
                    ForEach(Way.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                switch way {
                case .desktop: desktop
                case .terminal: terminal
                case .chat: chat
                }

                VStack(alignment: .leading, spacing: 8) {
                    warning("exclamationmark.shield", "Whoever signs in can run commands on that machine. Only connect machines you own.")
                    warning("lock", "Use an https address (Tailscale) if you'll enter passwords or cards. Plain http isn't encrypted on the network.")
                }
                .padding(.top, 4)
            }
            .padding(20)
        }
        .background(Theme.background)
        .navigationTitle("Connect a machine")
        .navigationBarTitleDisplayMode(.inline)
        .workspaceBar()
    }

    private var desktop: some View {
        VStack(alignment: .leading, spacing: 16) {
            step(1, "Turn on web access", "In Hermes Desktop on that computer: **Settings → Gateways → Web access → Start**. Sign in to your Nous account under **Providers** first. The first start can take a few minutes.")
            step(2, "Pick how your phone reaches it", "**This network**: Hermes shows an address like `https://machine.tailnet.ts.net`. Your phone must be on the same Wi-Fi, and it isn't encrypted.\n\n**My own URL**: an https address you run, such as Tailscale Serve or a tunnel, pointing at `http://127.0.0.1:9120`. Works anywhere and is encrypted.")
            step(3, "Sign in from here", "Enter the address on the previous screen and tap **Sign in**. Use your **Nous account**: the one Hermes Desktop uses.")
        }
    }

    private var terminal: some View {
        VStack(alignment: .leading, spacing: 16) {
            step(1, "Set a sign-in password", "Run this yourself. It asks for a username (default `admin`) and a hidden password; you'll type them on the phone.")
            command("hermes dashboard password")
            step(2, "Same Wi-Fi (quick, not encrypted)", "Serve the web app on your network, then find the machine's address (Linux, then Mac):")
            command("hermes webapp --host 0.0.0.0 --no-open")
            command("hostname -I")
            command("ipconfig getifaddr en0")
            Text("Your address is `http://<that address>:9120`.").font(.footnote).foregroundStyle(Theme.textSecondary)
            step(3, "Or anywhere, encrypted (recommended)", "Install Tailscale on the machine and the phone, then run these. `tailscale serve status` shows your `https://….ts.net` address: use it in the third command and in the app.")
            command("tailscale serve --bg 9120")
            command("tailscale serve status")
            command("hermes config set webapp.public_url https://NAME.TAILNET.ts.net")
            command("hermes webapp --no-open")
            step(4, "Check it", "It should say **Serving at …**. If it doesn't after a settings change, restart the gateway.")
            command("hermes webapp --status")
            command("hermes gateway restart")
            step(5, "Sign in from here", "Enter the address, tap **Sign in**, and use the username and password from step 1.")
        }
    }

    private var chat: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("If you talk to Hermes over Telegram, Discord or similar, it can do the setup for you. First set the password yourself over SSH, never in chat:")
                .font(.subheadline).foregroundStyle(Theme.textSecondary)
            command("hermes dashboard password")
            step(1, "Same Wi-Fi", "Send this to Hermes:")
            command("Set up web access so I can use the Hermes mobile app. Run `hermes webapp --host 0.0.0.0 --no-open`, then `hermes webapp --status`, and tell me this machine's LAN address with port 9120. Don't set a password: I'll run `hermes dashboard password` myself.", isPrompt: true)
            step(2, "Anywhere, with Tailscale", "Or send this one:")
            command("Set up web access for the Hermes mobile app over Tailscale. Run `tailscale serve --bg 9120` and `tailscale serve status`, set webapp.public_url to the https address it shows with `hermes config set`, then run `hermes webapp --no-open` and `hermes webapp --status`, and tell me the https address. Don't set a password: I'll do that myself.", isPrompt: true)
            Text("Anything you type to Hermes goes through the AI model and stays in the chat, which is why the password step is yours.")
                .font(.footnote).foregroundStyle(Theme.textTertiary)
        }
    }

    private func step(_ n: Int, _ title: String, _ body: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)").font(.footnote.weight(.bold)).foregroundStyle(Theme.onPrimary)
                .frame(width: 22, height: 22).background(Theme.textPrimary, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                Text(.init(body)).font(.subheadline).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func command(_ text: String, isPrompt: Bool = false) -> some View {
        CopyBlock(text: text, isPrompt: isPrompt)
    }

    private func warning(_ icon: String, _ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: icon) }
            .font(.footnote).foregroundStyle(Theme.textSecondary)
    }
}

/// A command or prompt with a copy button.
private struct CopyBlock: View {
    let text: String
    let isPrompt: Bool
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(text)
                .font(isPrompt ? .footnote : .system(.footnote, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                UIPasteboard.general.string = text
                Haptics.tap()
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.footnote)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.textSecondary)
            .accessibilityLabel(copied ? "Copied" : "Copy")
        }
        .padding(12)
        .background(Theme.codeBackground, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.stroke))
    }
}

private struct ConnectionCheck: View {
    let machine: Machine
    @State private var report = ""
    @State private var testing = false

    var body: some View {
        Button(testing ? "Checking…" : "Test connection") {
            testing = true
            report = ""
            Task {
                defer { testing = false }
                let target = machine.url
                var lines = ["Port " + String(target.port ?? (target.scheme == "https" ? 443 : 80))]
                do {
                    var request = URLRequest(url: target, timeoutInterval: 8)
                    request.httpMethod = "HEAD"
                    let session = URLSession(configuration: .ephemeral)
                    defer { session.invalidateAndCancel() }
                    let (_, response) = try await session.data(for: request)
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    lines.append((target.scheme == "https" ? "HTTPS" : "Unencrypted HTTP") + " reached · HTTP " + String(code))
                } catch let e as URLError {
                    switch e.code {
                    case .cannotFindHost, .dnsLookupFailed: lines.append("Host not found. Check DNS or your VPN.")
                    case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot:
                        lines.append("TLS failed. Check the hostname and certificate.")
                    default: lines.append("Webapp unreachable. Check network, tunnel and port.")
                    }
                } catch { lines.append("Webapp check failed.") }
                if machine.isConnected {
                    do {
                        _ = try await machine.gateway.request("profiles.list", ["include_sessions": false], timeout: 8)
                        lines.append(machine.gateway.canonical ? "Authenticated · session authority" : "Authenticated · legacy gateway")
                    } catch { lines.append("Gateway check failed. Reconnect or sign in again.") }
                    var probe = URLRequest(url: target.appendingPathComponent("api/plugins/hermes-mobile-app-connector/pair"), timeoutInterval: 8)
                    probe.httpMethod = "GET"
                    if let (data, code) = try? await machine.http(probe), code == 200,
                       (try? JSONSerialization.jsonObject(with: data)) is [String: Any] {
                        lines.append("Mobile connector responds. Push delivery has not been tested.")
                    } else { lines.append("Mobile connector unavailable or access denied.") }
                } else { lines.append(machine.isSignedIn ? "Gateway offline. Reconnect to verify your login." : "Sign in to check the gateway.") }
                report = lines.joined(separator: "\n")
            }
        }.disabled(testing || !ServerSettings.permits(machine.saved))
        if !report.isEmpty { Text(report).font(.footnote).textSelection(.enabled) }
    }
}
