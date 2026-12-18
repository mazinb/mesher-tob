import SwiftUI

/// The masked box for a mid-task prompt. Values live only in this view's state until they're sent in the
/// JSON-RPC response, then the state is cleared. Nothing is stored on the phone.
struct SecureEntrySheet: View {
    let request: SecureRequest
    let bot: Bot
    let machine: Machine?
    let onAnswer: (String?) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var value = ""
    @State private var identifier = ""
    @State private var password = ""
    @State private var now = Date()
    @FocusState private var focused: Bool

    private var remaining: Int { max(0, Int(request.timeout - now.timeIntervalSince(request.receivedAt))) }

    /// Plain HTTP to anything other than this device: what's typed crosses the network unencrypted.
    private var unencrypted: Bool {
        guard let url = machine?.url, url.scheme == "http", let host = url.host() else { return false }
        return !["localhost", "127.0.0.1", "::1"].contains(host)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        BotAvatar(bot: bot, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(heading).font(.headline).foregroundStyle(Theme.textPrimary)
                            Text("\(bot.displayName) · \(machine?.label ?? "Hermes")")
                                .font(.caption).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .listRowBackground(Color.clear)
                    if !detail.isEmpty {
                        Text(detail).font(.footnote).foregroundStyle(Theme.textSecondary)
                    }
                }

                fields

                Section {
                    Label(storageNote, systemImage: storageIcon)
                        .font(.footnote).foregroundStyle(Theme.textSecondary)
                    if unencrypted {
                        Label("This machine is connected over plain HTTP, so what you type isn't encrypted on the network. Use an HTTPS address (e.g. Tailscale) for secrets.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(Theme.danger)
                    }
                    Text(remaining > 0 ? "Hermes waits \(remaining)s for an answer." : "This request has timed out.")
                        .font(.caption).foregroundStyle(Theme.textTertiary)
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Decline") { finish(nil) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { submit() } label: { Text(submitTitle).fontWeight(.semibold) }
                        .disabled(!canSubmit || remaining == 0)
                }
            }
            // Hide the contents in the app switcher and screen recordings.
            .overlay {
                if scenePhase != .active {
                    ZStack { Theme.background; Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(Theme.textTertiary) }
                        .ignoresSafeArea()
                }
            }
        }
        .tint(Theme.textPrimary)
        .privacySensitive()
        .interactiveDismissDisabled()
        .presentationDetents([.medium, .large])
        .presentationBackground(Theme.background)
        .task {
            // Counts down to Hermes's deadline, then clears whatever was typed.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                now = Date()
                if remaining == 0 { clear() }
            }
        }
        .onAppear { focused = true }
        .onDisappear { clear() }
    }

    // MARK: Per-kind content

    @ViewBuilder private var fields: some View {
        switch request.kind {
        case .saveLogin:
            Section {
                TextField("Email, phone or username", text: $identifier)
                    .textContentType(.username).keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focused)
                SecureField("Password", text: $password).textContentType(.password)
            } footer: {
                Text("Your saved passwords appear above the keyboard.")
            }
            .listRowBackground(Theme.surface)
        case .code:
            Section {
                TextField("Code", text: $value)
                    .textContentType(.oneTimeCode).keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.system(.title3, design: .monospaced))
                    .focused($focused)
            } footer: { Text("Codes from Messages and Mail are suggested above the keyboard.") }
            .listRowBackground(Theme.surface)
        default:
            Section {
                SecureField(placeholder, text: $value)
                    .textContentType(request.kindIsPassword ? .password : nil)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focused)
            }
            .listRowBackground(Theme.surface)
        }
    }

    private var heading: String {
        switch request.kind {
        case .secret(let v, _): return v.isEmpty ? "A skill needs a key" : "Enter \(v)"
        case .sudo: return "Computer password needed"
        case .saveLogin(_, let site): return "Save a login for \(site)"
        case .code(let site, _): return site.isEmpty ? "Enter the code" : "Code for \(site)"
        case .unlock(_, let name): return "Unlock \(name)"
        }
    }

    private var detail: String {
        switch request.kind {
        case .secret(_, let prompt): return prompt
        case .sudo(let cmd): return cmd.isEmpty ? "A terminal command needs administrator rights." : "To run: \(cmd)"
        case .saveLogin(let origin, _): return "Hermes will sign in at \(origin) and only ever fill this login on that site."
        case .code(_, let hint): return hint.isEmpty ? "Enter the one-time code the site sent you." : hint
        case .unlock(_, let name): return "Lets \(bot.displayName) use logins from \(name) for this session."
        }
    }

    private var placeholder: String {
        switch request.kind {
        case .sudo: return "Password for your computer"
        case .unlock: return "Master password"
        default: return "Value"
        }
    }

    private var storageNote: String {
        switch request.kind {
        case .secret: return "Saved in \(bot.displayName)'s settings on \(machine?.label ?? "the machine"). The model never sees it."
        case .sudo: return "Used for this one command. Not saved anywhere."
        case .saveLogin: return "Saved to \(bot.displayName)'s vault on \(machine?.label ?? "the machine"). The model never sees the password."
        case .code: return "Used once. Not saved."
        case .unlock: return "Kept on the machine for this session only. Not saved on this phone."
        }
    }

    private var storageIcon: String {
        switch request.kind {
        case .secret, .saveLogin: return "lock.shield"
        default: return "clock.arrow.circlepath"
        }
    }

    private var submitTitle: String {
        if case .saveLogin = request.kind { return "Save" }
        return "Send"
    }

    private var canSubmit: Bool {
        if case .saveLogin = request.kind { return !identifier.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty }
        return !value.isEmpty
    }

    private func submit() {
        guard canSubmit else { return }
        if case .saveLogin = request.kind {
            let payload: [String: String] = ["identifier": identifier.trimmingCharacters(in: .whitespacesAndNewlines), "password": password]
            let json = (try? JSONSerialization.data(withJSONObject: payload)).flatMap { String(data: $0, encoding: .utf8) }
            finish(json)
        } else {
            finish(value.trimmingCharacters(in: request.kindIsCode ? .whitespacesAndNewlines : .newlines))
        }
        Haptics.success()
    }

    private func finish(_ answer: String?) {
        onAnswer(answer)
        clear()
    }

    private func clear() {
        value = ""; identifier = ""; password = ""
    }
}

private extension SecureRequest {
    var kindIsPassword: Bool {
        switch kind {
        case .sudo, .unlock: return true
        default: return false
        }
    }
    var kindIsCode: Bool {
        if case .code = kind { return true }
        return false
    }
}

/// Hermes asking before it fills a saved card into a checkout page. Allowing needs Face ID / passcode.
struct PaymentConfirmCard: View {
    let approval: PendingApproval
    let onChoice: (String) -> Void
    @State private var authFailed = false

    var body: some View {
        let parts = approval.paymentParts
        VStack(alignment: .leading, spacing: 12) {
            Label("Confirm card payment", systemImage: "creditcard.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
            VStack(alignment: .leading, spacing: 6) {
                row("Card", parts.card)
                if !parts.site.isEmpty { row("Site", URL(string: parts.site)?.host() ?? parts.site) }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.codeBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text("Hermes will enter the saved card into this checkout page. The card number and CVC never enter the chat. Allow only if you mean to pay here.")
                .font(.footnote).foregroundStyle(Theme.textSecondary)
            if authFailed {
                Text("\(DeviceAuth.biometryName.capitalized) didn't succeed, so nothing was filled.")
                    .font(.caption).foregroundStyle(Theme.danger)
            }
            HStack {
                pill("Don't fill", style: .secondary) { onChoice("deny") }
                Spacer()
                pill("Allow with \(DeviceAuth.biometryName)", style: .primary) {
                    Task {
                        if await DeviceAuth.authenticate("Allow \(parts.card) to be filled on \(parts.site)") {
                            Haptics.success()
                            onChoice("once")
                        } else {
                            authFailed = true
                            Haptics.warning()
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Theme.strokeStrong))
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.caption).foregroundStyle(Theme.textTertiary).frame(width: 40, alignment: .leading)
            Text(v).font(.subheadline.weight(.medium)).foregroundStyle(Theme.textPrimary).lineLimit(1)
        }
    }
}
