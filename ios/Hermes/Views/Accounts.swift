import SwiftUI
import UIKit

// MARK: - Shared account UI pieces (one style for every connection)

/// Every status in the app: a small coloured dot. Tap it to expand the label; it collapses again on
/// the next tap or by itself after a few seconds. Use this everywhere a status is shown.
struct StatusDot: View {
    let label: String
    let color: Color
    var size: CGFloat = 9
    /// Start expanded (screenshot harness only).
    var startExpanded = false
    /// Which way the label opens: leftwards from a dot at the right edge, rightwards from a dot at the left.
    var opensLeft = true
    /// Push neighbouring content aside instead of floating over it (dots at the left of a text row).
    var inline = false
    @State private var expanded = false
    @State private var collapseTask: Task<Void, Never>?

    var body: some View {
        if inline { inlineBody } else { floatingBody }
    }

    private var inlineBody: some View {
        HStack(spacing: expanded ? 6 : 0) {
            Circle().fill(color).frame(width: size, height: size)
            if expanded {
                Text(label).font(.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1).fixedSize()
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            }
        }
        .padding(.horizontal, expanded ? 8 : 0)
        .frame(minWidth: size + 8, minHeight: 26)
        .background(expanded ? Theme.surfaceRaised : Color.clear, in: Capsule())
        .contentShape(Rectangle())
        .highPriorityGesture(TapGesture().onEnded { toggle() })
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle() }
        .animation(.snappy(duration: 0.25), value: expanded)
        .onAppear {
            #if DEBUG
            if startExpanded || UserDefaults.standard.bool(forKey: "DotExpand") { expanded = true }
            #endif
        }
    }

    private var floatingBody: some View {
        // The dot keeps its small footprint; the label floats out to the left over empty space,
        // so expanding never squeezes or truncates the row's title.
        Circle().fill(color).frame(width: size, height: size)
        .padding(.horizontal, 8)
        .frame(minWidth: 26, minHeight: 26)
        .overlay(alignment: opensLeft ? .trailing : .leading) {
            if expanded {
                HStack(spacing: 6) {
                    Circle().fill(color).frame(width: size, height: size)
                    Text(label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .padding(.horizontal, 9)
                .frame(minHeight: 26)
                .background(Theme.surfaceRaised, in: Capsule())
                .overlay(Capsule().stroke(Theme.stroke))
                .fixedSize()
                .transition(.opacity.combined(with: .scale(scale: 0.6, anchor: opensLeft ? .trailing : .leading)))
            }
        }
        .contentShape(Rectangle())
        // High priority so a dot inside a NavigationLink or a row button takes the tap itself.
        .highPriorityGesture(TapGesture().onEnded { toggle() })
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle() }
        .animation(.snappy(duration: 0.25), value: expanded)
        .onAppear {
            #if DEBUG
            if startExpanded || UserDefaults.standard.bool(forKey: "DotExpand") { expanded = true }
            #endif
        }
        .zIndex(expanded ? 1 : 0)
    }

    private func toggle() {
        Haptics.tap()
        expanded.toggle()
        collapseTask?.cancel()
        if expanded {
            collapseTask = Task {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { expanded = false }
            }
        }
    }
}

/// Status line under an account name: the status dot.
struct AccountStatusLabel: View {
    let text: String
    let color: Color
    var body: some View {
        StatusDot(label: text, color: color, size: 8)
            .padding(.leading, -8)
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
            Text(title).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            StatusDot(label: status, color: statusColor)
        }
        .padding(.vertical, 2)
    }
}

/// A plain "+" row used for "Add machine" / "Add mailbox".
struct AddRow: View {
    let title: String
    var busy = false
    /// Optional right-aligned note (e.g. "Coming soon" on a placeholder row).
    var trailing: String? = nil
    var body: some View {
        HStack(spacing: 12) {
            Group {
                if busy { ProgressView() }
                else { Image(systemName: "plus").font(.system(size: 16, weight: .medium)) }
            }
            .foregroundStyle(Theme.textPrimary)
            .frame(width: 34, height: 34)
            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            Text(title).foregroundStyle(Theme.textPrimary)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing).font(.caption).foregroundStyle(Theme.textTertiary)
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

// MARK: - Settings → Mailboxes → one mailbox

struct ReconAccountView: View {
    @State private var recon = ReconConnection.shared
    @State private var base = EventsSettings.baseURL.absoluteString
    @State private var testResult: String?
    @State private var testing = false
    @State private var confirmDisconnect = false
    @Environment(\.openURL) private var openURL
    @State private var showAdvanced = false

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "envelope")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 64, height: 64)
                        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    Text(title).font(.title3.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        .lineLimit(1).truncationMode(.middle)
                    AccountStatusLabel(text: statusText, color: recon.connected ? Theme.success : Theme.textTertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            Section {
                if recon.connected {
                    SecondaryActionButton(title: "Manage", icon: "safari") {
                        openURL(URL(string: "https://recon.getzoro.com/")!)
                    }
                } else {
                    PrimaryActionButton(title: "Connect", icon: "person.crop.circle.badge.checkmark", busy: recon.connecting) {
                        Task { await recon.connect() }
                    }
                }
                if let e = recon.lastError { Text(e).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .listRowBackground(recon.connected ? Theme.surface : Color.clear)
            .listRowSeparator(.hidden)

            Section {
              DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                TextField("Events service", text: $base)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .onSubmit(saveBase)
                if recon.connected {
                    Button(testing ? "Testing…" : "Test connection") { saveBase(); Task { await test() } }
                        .disabled(testing)
                }
                if let testResult { Text(testResult).font(.footnote).foregroundStyle(Theme.textSecondary) }
              }
              .tint(Theme.textSecondary)
            }

            if recon.connected {
                Section {
                    DestructiveActionButton(title: "Disconnect") { confirmDisconnect = true }
                }
                .listRowBackground(Theme.surface)
            }
        }
        .listRowBackground(Theme.surface)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Mailbox")
        .navigationBarTitleDisplayMode(.inline)
        .tint(Theme.textPrimary)
        .onAppear { recon.refresh() }
        .confirmationDialog("Disconnect this mailbox?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { recon.disconnect() }
        }
    }

    private var title: String {
        if let e = recon.email, !e.isEmpty, recon.connected { return e }
        return "Mailbox"
    }

    private var statusText: String {
        recon.connected ? "Connected" : "Not connected"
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
