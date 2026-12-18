import SwiftUI

/// A Bot Mode group chat: several bots in one room. Your messages go to the
/// room; bots reply in turn (address one with @name, or @all).
struct GroupChatView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let machineID: UUID
    let roomID: String
    let name: String
    @FocusState private var focused: Bool
    @State private var confirmLeave = false

    private var group: GroupChat? { store.group?.roomID == roomID ? store.group : nil }
    private var machine: Machine? { store.machine(machineID) }

    var body: some View {
        VStack(spacing: 0) {
            if let group {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            if group.messages.isEmpty && !group.isLoading {
                                emptyState(group)
                            }
                            ForEach(group.messages) { m in
                                GroupMessageRow(message: m, bot: m.authorProfile.flatMap { machine?.bot(named: $0) })
                                    .id(m.id)
                            }
                            if !group.working.isEmpty {
                                HStack(spacing: 8) {
                                    TypingIndicator()
                                    Text(group.working.map { machine?.bot(named: $0)?.displayName ?? $0 }.joined(separator: ", ") + " thinking…")
                                        .font(.caption).foregroundStyle(Theme.textSecondary)
                                }
                            }
                            Color.clear.frame(height: 1).id("bottom")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .frame(maxWidth: Theme.maxContentWidth)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .defaultScrollAnchor(.bottom)
                    .onChange(of: group.messages.count) { _, _ in
                        withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }
                .frame(maxHeight: .infinity)

                VStack(spacing: 8) {
                    if let e = group.error {
                        BannerView(text: e, actionTitle: "Dismiss") { group.error = nil }.padding(.horizontal, -12)
                    }
                    GroupComposer(group: group, focused: $focused)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .frame(maxWidth: Theme.maxContentWidth)
            } else {
                Spacer()
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .workspaceBar()
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(group?.name ?? name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                    Text(subtitle).font(.caption2).foregroundStyle(Theme.textTertiary)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Section("Members") {
                        ForEach(group?.members ?? [], id: \.self) { p in
                            Text(machine?.bot(named: p)?.displayName ?? p)
                        }
                    }
                    Button(role: .destructive) { confirmLeave = true } label: {
                        Label("Disband group", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").foregroundStyle(Theme.textPrimary)
                }
            }
        }
        .confirmationDialog("Disband this group?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Disband", role: .destructive) {
                Task { try? await group?.leave(); dismiss() }
            }
        } message: {
            Text("Its history stays on \(machine?.label ?? "the machine"), but no one can post in it again.")
        }
        .onAppear { store.openGroup(machineID: machineID, roomID: roomID, name: name) }
    }

    private var subtitle: String {
        guard let group else { return "" }
        if group.members.isEmpty && group.isOffline { return "Connecting…" }
        let n = group.members.count
        return "\(n) bot\(n == 1 ? "" : "s")"
    }

    private func emptyState(_ group: GroupChat) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: -10) {
                ForEach(group.members.prefix(5), id: \.self) { p in
                    if let b = machine?.bot(named: p) {
                        BotAvatar(bot: b, size: 48).overlay(Circle().stroke(Theme.background, lineWidth: 3))
                    }
                }
            }
            Text(group.name).font(.title2.weight(.semibold)).foregroundStyle(Theme.textPrimary)
            Text("Ask a question and the bots will discuss it. Use @name to ask one of them, or @all for everyone.")
                .font(.subheadline).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
        .padding(.horizontal, 24)
    }
}

private struct GroupMessageRow: View {
    let message: RoomMessage
    let bot: Bot?

    var body: some View {
        if message.isUser {
            HStack {
                Spacer(minLength: 48)
                Text(message.text)
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16).padding(.vertical, 11)
                    .background(Theme.userBubble, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        } else {
            HStack(alignment: .top, spacing: 10) {
                if let bot { BotAvatar(bot: bot, size: 30) } else { BlobFace(color: Theme.surfaceRaised, size: 30).frame(width: 30, height: 30).clipShape(Circle()) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(bot?.displayName ?? message.authorName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(bot?.accent ?? Theme.textSecondary)
                    MarkdownText(text: message.text)
                }
            }
        }
    }
}

private struct GroupComposer: View {
    @Bindable var group: GroupChat
    @FocusState.Binding var focused: Bool

    /// The word being typed when it starts with "@" (no space yet), else nil.
    private var mentionQuery: String? {
        let text = group.draft
        guard let last = text.split(separator: " ", omittingEmptySubsequences: false).last,
              last.hasPrefix("@"), !last.contains("\n") else { return nil }
        return String(last.dropFirst()).lowercased()
    }

    private struct Suggestion: Identifiable { let id: String; let title: String; let bot: Bot? }

    private var suggestions: [Suggestion] {
        guard let q = mentionQuery else { return [] }
        var out: [Suggestion] = group.members.compactMap { handle in
            let bot = group.machine?.bot(named: handle)
            let title = bot?.displayName ?? handle
            guard q.isEmpty || handle.lowercased().hasPrefix(q) || title.lowercased().hasPrefix(q)
                    || title.lowercased().contains(" " + q) else { return nil }
            return Suggestion(id: handle, title: title, bot: bot)
        }
        if q.isEmpty || "all".hasPrefix(q) || "everyone".hasPrefix(q) {
            out.append(Suggestion(id: "all", title: "Everyone", bot: nil))
        }
        // Already typed exactly: nothing left to suggest.
        if out.count == 1, out[0].id == q { return [] }
        return out
    }

    private func pick(_ s: Suggestion) {
        var words = group.draft.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        if !words.isEmpty { words.removeLast() }
        words.append("@" + s.id)
        group.draft = words.joined(separator: " ") + " "
        Haptics.tap()
    }

    var body: some View {
        VStack(spacing: 8) {
            if !suggestions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(suggestions) { s in
                        Button { pick(s) } label: {
                            HStack(spacing: 10) {
                                if let b = s.bot { BotAvatar(bot: b, size: 28) }
                                else {
                                    Image(systemName: "person.3.fill").font(.system(size: 12))
                                        .foregroundStyle(Theme.textSecondary)
                                        .frame(width: 28, height: 28).background(Theme.surfaceRaised, in: Circle())
                                }
                                Text(s.title).foregroundStyle(Theme.textPrimary)
                                Text("@" + s.id).font(.caption).foregroundStyle(Theme.textTertiary)
                                Spacer()
                            }
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.stroke))
                .transition(.opacity)
            }
            composer
        }
        .animation(.easeOut(duration: 0.15), value: suggestions.map(\.id))
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message the group", text: $group.draft, axis: .vertical)
                .lineLimit(1...6)
                .foregroundStyle(Theme.textPrimary)
                .tint(Theme.textPrimary)
                .focused($focused)
                .padding(.vertical, 8)
                .padding(.leading, 6)
            if group.isWorking {
                Button { Task { await group.stop() } } label: {
                    Image(systemName: "stop.fill").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.onPrimary)
                        .frame(width: 36, height: 36).background(Theme.textPrimary, in: Circle())
                }
                .accessibilityLabel("Stop the discussion")
            }
            Button { Task { await group.send() } } label: {
                let ready = !group.draft.trimmingCharacters(in: .whitespaces).isEmpty
                Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold))
                    .foregroundStyle(ready ? Theme.onPrimary : Theme.textTertiary)
                    .frame(width: 36, height: 36)
                    .background(ready ? Theme.textPrimary : Theme.surfaceRaised, in: Circle())
            }
            .accessibilityLabel("Send")
        }
        .padding(10)
        .floatingSurface(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }
}

/// Ordinary chats with a bot, beside its one canonical Bot Chat.
struct SideChatsSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openChatRoute) private var openRoute
    let bot: Bot
    @State private var chats: [SideChatInfo] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Button {
                    dismiss()
                    openRoute(.side(bot, sessionID: nil, title: "New chat"))
                } label: {
                    Label("New chat with \(bot.displayName)", systemImage: "square.and.pencil")
                }
                .listRowBackground(Theme.surface)

                Section {
                    if loading && chats.isEmpty { ProgressView() }
                    if !loading && chats.isEmpty {
                        Text("No other chats yet. The Bot Chat is the main one; side chats keep separate topics apart.")
                            .font(.footnote).foregroundStyle(Theme.textSecondary)
                    }
                    ForEach(chats) { c in
                        Button {
                            dismiss()
                            openRoute(.side(bot, sessionID: c.id, title: c.title))
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(c.title).foregroundStyle(Theme.textPrimary).lineLimit(1)
                                    Spacer()
                                    Text(c.date, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                                        .font(.caption).foregroundStyle(Theme.textTertiary)
                                }
                                if !c.preview.isEmpty {
                                    Text(c.preview).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(2)
                                }
                            }
                        }
                    }
                } header: { Text("Chats") }
                .listRowBackground(Theme.surface)
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(bot.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
        .tint(Theme.textPrimary)
        .presentationDetents([.medium, .large])
        .presentationBackground(Theme.background)
        .task {
            defer { loading = false }
            do { chats = try await store.machine(bot.machineID)?.sideChats(for: bot) ?? [] }
            catch { self.error = error.localizedDescription }
        }
    }
}

/// Chat and bot default changes have separate scopes. Both honor price warnings.
struct ModelPickerSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let bot: Bot
    var chat: BotChat? = nil
    @State private var saving = false
    @State private var providers: [ModelProvider] = []
    @State private var query = ""
    @State private var loading = true
    @State private var error: String?
    @State private var confirm: (message: String, model: String, provider: String)?

    private var machine: Machine? { store.machine(bot.machineID) }

    var body: some View {
        NavigationStack {
            List {
                if loading { HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(Color.clear) }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
                if let chat {
                    Section {
                        Text("Only this conversation · " + chat.modelLabel)
                        Button("Use bot default") { Task { await pick("", provider: "") } }
                    }
                } else { Text("Changes the default model for this bot.") }
                ForEach(providers) { p in
                    let models = p.models.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
                    if !models.isEmpty {
                        Section {
                            ForEach(models, id: \.self) { m in
                                Button { Task { await pick(m, provider: p.slug) } } label: {
                                    HStack {
                                        Text(m).foregroundStyle(p.authenticated ? Theme.textPrimary : Theme.textTertiary)
                                        Spacer()
                                        if chat == nil && bot.model == m && (bot.provider == nil || bot.provider == p.slug) {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                                .disabled(!p.authenticated)
                            }
                        } header: {
                            Text(p.authenticated ? p.name : "\(p.name) · not connected")
                        }
                        .listRowBackground(Theme.surface)
                    }
                }
            }
            .searchable(text: $query, prompt: "Search models")
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(chat == nil ? "Model for \(bot.displayName)" : "Chat model")
            .disabled(saving)
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .alert("Switch model?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
                Button("Keep current", role: .cancel) { confirm = nil }
                Button("Switch anyway") {
                    if let c = confirm { Task { await pick(c.model, provider: c.provider, confirmed: true) } }
                }
            } message: { Text(confirm?.message ?? "") }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
        .task {
            defer { loading = false }
            do { providers = try await machine?.modelOptions(for: bot) ?? [] }
            catch { self.error = error.localizedDescription }
        }
    }

    private func pick(_ model: String, provider: String, confirmed: Bool = false) async {
        guard let machine, !saving else { return }
        saving = true
        defer { saving = false }
        do {
            let warning: String?
            if let chat {
                warning = try await chat.switchModel(model, provider: provider, confirmed: confirmed)
            } else {
                var fields: [String: Any] = ["model": model, "provider": provider]
                if confirmed { fields["confirm_expensive_model"] = true }
                warning = try await machine.configure(bot, fields)
            }
            if let msg = warning {
                confirm = (msg, model, provider)
                return
            }
            Haptics.success()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Navigation from sheets

private struct OpenChatRouteKey: EnvironmentKey {
    static let defaultValue: (ChatRoute) -> Void = { _ in }
}

extension EnvironmentValues {
    var openChatRoute: (ChatRoute) -> Void {
        get { self[OpenChatRouteKey.self] }
        set { self[OpenChatRouteKey.self] = newValue }
    }
}
