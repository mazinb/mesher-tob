import SwiftUI
import UIKit

// MARK: - Shared account UI pieces (one style for every connection)

/// Status line under an account name: coloured dot + text.
struct AccountStatusLabel: View {
    let text: String
    let color: Color
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
        }
    }
}

/// One row per connection in Settings → Accounts. Same layout for every account.
struct AccountRow: View {
    let icon: String
    let title: String
    let status: String
    let statusColor: Color
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 34, height: 34)
                .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).foregroundStyle(Theme.textPrimary)
                AccountStatusLabel(text: status, color: statusColor)
            }
        }
        .padding(.vertical, 2)
    }
}

/// The single primary action on an account page: filled, full width.
struct PrimaryActionButton: View {
    let title: String
    var icon: String? = nil
    var busy = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().tint(Theme.onPrimary) }
                else if let icon { Image(systemName: icon) }
                Text(title).fontWeight(.semibold)
            }
            .foregroundStyle(Theme.onPrimary)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(Theme.textPrimary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

/// Secondary action: outlined, full width.
struct SecondaryActionButton: View {
    let title: String
    var icon: String? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let icon { Image(systemName: icon) }
                Text(title).fontWeight(.medium)
            }
            .foregroundStyle(Theme.textPrimary)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.strokeStrong))
        }
        .buttonStyle(.plain)
    }
}

/// Destructive action: red text, full width, always last on the page.
struct DestructiveActionButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(role: .destructive, action: action) {
            Text(title).fontWeight(.medium).foregroundStyle(Theme.danger)
                .frame(maxWidth: .infinity).frame(height: 48)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Settings → Accounts → Recon

struct ReconAccountView: View {
    @State private var recon = ReconConnection.shared
    @State private var base = EventsSettings.baseURL.absoluteString
    @State private var testResult: String?
    @State private var testing = false
    @State private var confirmDisconnect = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "tray.full")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 64, height: 64)
                        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    Text("Recon").font(.title3.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                    AccountStatusLabel(text: statusText, color: recon.connected ? Theme.success : Theme.textTertiary)
                    Text("Your recon mailbox and recorded meetings, shown on the Events tab.")
                        .font(.footnote).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            Section {
                if recon.connected {
                    SecondaryActionButton(title: "Manage workflows & mailboxes", icon: "safari") {
                        openURL(URL(string: "https://recon.getzoro.com/")!)
                    }
                } else {
                    PrimaryActionButton(title: "Connect recon", icon: "person.crop.circle.badge.checkmark", busy: recon.connecting) {
                        Task { await recon.connect() }
                    }
                    Text("Opens recon.getzoro.com. Sign in with Google, tap Connect, and you're done.")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }
                if let e = recon.lastError { Text(e).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .listRowBackground(recon.connected ? Theme.surface : Color.clear)
            .listRowSeparator(.hidden)

            Section("Advanced") {
                TextField("Events service", text: $base)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .onSubmit(saveBase)
                if recon.connected {
                    Button(testing ? "Testing…" : "Test connection") { saveBase(); Task { await test() } }
                        .disabled(testing)
                }
                if let testResult { Text(testResult).font(.footnote).foregroundStyle(Theme.textSecondary) }
            }

            if recon.connected {
                Section {
                    DestructiveActionButton(title: "Disconnect recon") { confirmDisconnect = true }
                }
                .listRowBackground(Theme.surface)
            }
        }
        .listRowBackground(Theme.surface)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Recon")
        .navigationBarTitleDisplayMode(.inline)
        .tint(Theme.textPrimary)
        .onAppear { recon.refresh() }
        .confirmationDialog("Disconnect recon?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { recon.disconnect() }
        } message: {
            Text("The Events tab stops showing your emails and meetings. You can also revoke this app's key on recon under App keys.")
        }
    }

    private var statusText: String {
        guard recon.connected else { return "Not connected" }
        if let e = recon.email, !e.isEmpty { return "Connected as \(e)" }
        return "Connected"
    }

    private func saveBase() {
        let t = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if let u = URL(string: t), u.scheme != nil { EventsSettings.baseURL = u } else { base = EventsSettings.baseURL.absoluteString }
    }

    private func test() async {
        testing = true
        defer { testing = false }
        do { _ = try await EventsClient().test(); testResult = "Connected." }
        catch { testResult = error.localizedDescription }
    }
}
