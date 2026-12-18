import SwiftUI

/// The Chats tab: every ordinary conversation across all machines and bots,
/// newest first, like the Webapp's Chats list. Bot Chats live on the Bots tab.
struct ChatsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openChatRoute) private var openRoute
    let menu: () -> Void
    let capabilities: () -> Void
    let selectTab: (RootView.Tab) -> Void
    @State private var query = ""
    @State private var loading = false
    @State private var showNewChat = false
    @State private var error: String?
    @AppStorage("chats.groupByBot") private var groupByBot = false

    private var filtered: [ChatListItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let items = self.items
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.preview.localizedCaseInsensitiveContains(q)
                || $0.bot.displayName.localizedCaseInsensitiveContains(q)
        }
    }

    private struct ChatSection: Identifiable { var id: String { title }; let title: String; let items: [ChatListItem] }

    private var sections: [ChatSection] {
        let cal = Calendar.current
        var buckets: [String: [ChatListItem]] = [:]
        let order = ["Today", "Yesterday", "Previous 7 days", "Previous 30 days", "Older"]
        for i in filtered {
            let days = cal.dateComponents([.day], from: i.date, to: Date()).day ?? 0
            let key = cal.isDateInToday(i.date) ? "Today" : cal.isDateInYesterday(i.date) ? "Yesterday"
                : days < 7 ? "Previous 7 days" : days < 30 ? "Previous 30 days" : "Older"
            buckets[key, default: []].append(i)
        }
        return order.compactMap { k in buckets[k].map { ChatSection(title: k, items: $0) } }
    }

    var body: some View {
        List {
            if items.isEmpty && !loading {
                VStack(spacing: 12) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(Theme.textTertiary)
                    Text(store.anySignedIn ? "No chats yet" : "Add a Hermes machine to see your chats")
                        .font(.headline).foregroundStyle(Theme.textPrimary)
                    Text("Chats are separate conversations with any of your bots. Each bot's main Bot Chat stays on the Bots tab.")
                        .font(.footnote).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                    if store.anySignedIn { pill("New chat", style: .primary) { showNewChat = true } }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            if !items.isEmpty && filtered.isEmpty {
                ContentUnavailableView.search(text:query)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
            ForEach(sections) { section in
                Section {
                    ForEach(groupByBot ? section.items.sorted { $0.bot.displayName.localizedCaseInsensitiveCompare($1.bot.displayName) == .orderedAscending } : section.items) { item in
                        Button { openRoute(.side(item.bot, sessionID: item.sessionID, title: item.title)) } label: {
                            ChatListRow(item: item, showMachine: store.machines.count > 1,
                                        machineLabel: store.machine(item.bot.machineID)?.label)
                        }
                        .listRowBackground(Theme.background)
                        .listRowSeparator(.hidden)
                        .swipeActions {
                            Button(role: .destructive) { Task { await delete(item) } } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text(section.title).font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                }
            }

            if let error {
                Text(error).font(.footnote).foregroundStyle(Theme.danger).listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.background.ignoresSafeArea())
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge:.bottom,spacing:0) {
            HomeDock(query:$query, selected:.chats, placeholder:"Search chats", selectTab:selectTab, capabilities:capabilities)
        }
        .refreshable { await load() }
        .overlay { if loading && items.isEmpty { ProgressView().tint(Theme.textSecondary) } }
        .navigationTitle("Chats")
        .navigationBarTitleDisplayMode(.large)
        .workspaceBar()
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                MenuToggle(action:menu)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { showNewChat = true } label: { Label("New chat", systemImage: "square.and.pencil") }
                        .disabled(store.allBots.isEmpty)
                    Button { Task { await load() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    Picker("Order", selection: $groupByBot) {
                        Label("Newest first", systemImage: "clock").tag(false)
                        Label("By bot", systemImage: "person.2").tag(true)
                    }
                    .pickerStyle(.menu)
                } label: {
                    Image(systemName: "ellipsis").foregroundStyle(Theme.textPrimary)
                }
                .accessibilityLabel("Chats menu")
            }
        }
        .sheet(isPresented: $showNewChat) {
            NewChatPicker { bot in openRoute(.side(bot, sessionID: nil, title: "New chat")) }
        }
        .task { await load() }
        .onChange(of: store.allBots.count) { _, _ in Task { await load() } }
        .onChange(of: store.machines.filter(\.isConnected).count) { _, _ in Task { await load() } }
    }

    /// Every machine's last good list, so chats stay put while a machine reconnects.
    private var items: [ChatListItem] {
        store.machines.filter(\.isSignedIn).flatMap(\.cachedChats).sorted { $0.date > $1.date }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        await withTaskGroup(of: Void.self) { group in
            for m in store.machines where m.isConnected {
                group.addTask { @MainActor in await m.refreshChats() }
            }
        }
    }

    private func delete(_ item: ChatListItem) async {
        do {
            try await store.machine(item.bot.machineID)?.deleteChat(item)
            Haptics.tap()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct ChatListRow: View {
    let item: ChatListItem
    let showMachine: Bool
    let machineLabel: String?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            BotAvatar(bot: item.bot, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(item.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(item.date, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                        .font(.caption).foregroundStyle(Theme.textTertiary)
                }
                if !item.preview.isEmpty {
                    Text(item.preview).font(.subheadline).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }
                Text(showMachine ? "\(item.bot.displayName) · \(machineLabel ?? "")" : item.bot.displayName)
                    .font(.caption).foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

/// Pick which bot a new chat is with (skipped when there's only one).
private struct NewChatPicker: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let onPick: (Bot) -> Void

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.machines.filter(\.isShownConnected)) { m in
                    Section(store.machines.count > 1 ? m.label : "Chat with") {
                        ForEach(m.bots) { b in
                            Button {
                                dismiss()
                                onPick(b)
                            } label: {
                                HStack(spacing: 12) {
                                    BotAvatar(bot: b, size: 34)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(b.displayName).foregroundStyle(Theme.textPrimary)
                                        if !b.title.isEmpty {
                                            Text(b.title).font(.caption).foregroundStyle(Theme.textTertiary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("New chat")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } } }
        }
        .tint(Theme.textPrimary)
        .presentationDetents([.medium, .large])
        .presentationBackground(Theme.background)
        .onAppear {
            let bots = store.allBots
            if bots.count == 1, let only = bots.first {
                dismiss()
                onPick(only)
            }
        }
    }
}
