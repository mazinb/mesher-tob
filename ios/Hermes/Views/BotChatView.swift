import SwiftUI

/// A chat with one bot, Grok-style: its canonical Bot Chat by default, or an
/// ordinary side chat. Full-bleed transcript, floating composer, the bot's face
/// in the title; Routines, side chats and the bot editor live in the menu.
struct BotChatView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let bot: Bot
    var sideSessionID: String? = nil
    var isSideChat = false
    var initialTitle: String? = nil

    @FocusState private var composerFocused: Bool
    @State private var showRoutines = false
    @State private var showEditor = false
    @State private var showSideChats = false
    @State private var showModels = false
    @State private var showNewGroup = false
    @State private var voice = Voice.shared

    private var chat: BotChat? {
        guard let c = store.chat, c.bot.id == bot.id, c.isSideChat == isSideChat,
              c.requestedSessionID == sideSessionID else { return nil }
        return c
    }

    var body: some View {
        VStack(spacing: 0) {
            if let chat {
                // Pinned artifacts (hidden until the agent writes a markdown / HTML file in this chat).
                ArtifactPanel(book: chat.artifacts, source: chat.machine.map { MediaSource(machine: $0, profile: chat.bot.name, cwd: chat.workspaceDir) },
                              merged: mergedBar,
                              leading: {
                                  Button { dismiss() } label: {
                                      Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold))
                                          .foregroundStyle(Theme.textPrimary)
                                          .frame(width: 36, height: 36)
                                          .background(Theme.surfaceRaised, in: Circle())
                                  }
                                  .accessibilityLabel("Back")
                              },
                              trailing: { optionsMenu })
                    .animation(.snappy, value: chat.artifacts.isEmpty)
                ZStack {
                    if chat.messages.isEmpty && !chat.isLoading {
                        BotEmptyState(bot: currentBot, isSideChat: isSideChat) { prompt in
                            chat.draft = prompt
                            composerFocused = true
                        }
                        .transition(.opacity)
                    } else {
                        MessageList(chat: chat)
                    }
                    if chat.isLoading { ProgressView().tint(Theme.textSecondary) }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { composerFocused = false }

                bottomStack(chat)
            } else {
                Spacer()
            }
        }
        .background(Theme.background.ignoresSafeArea())
        // Links open in this chat's browser, the one Hermes can see and drive.
        .environment(\.openURL, OpenURLAction { url in
            guard BrowserLogic.isWeb(url), let chat else { return .systemAction }
            chat.browser.open(url)
            return .handled
        })
        .environment(\.openBrowser, { url in chat?.browser.open(url) })
        .sheet(isPresented: Binding(get: { chat?.browser.showing ?? false }, set: { chat?.browser.showing = $0 })) {
            if let browser = chat?.browser {
                // Half height while Hermes drives it, so the chat stays visible and usable above.
                BrowserView(initialURL: nil, agent: browser)
                    .presentationDetents([.medium, .large], selection: Binding(get: { browser.detent }, set: { browser.detent = $0 }))
                    .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                    .presentationDragIndicator(.visible)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.background, for: .navigationBar)
        // Expanded artifacts: the chat bar and the artifact tab row become one line, drawn by the panel.
        .toolbar(mergedBar ? .hidden : .visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button { showEditor = true } label: {
                    HStack(spacing: 8) {
                        BotAvatar(bot: currentBot, size: 28)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(isSideChat ? (chat?.title ?? initialTitle ?? "New chat") : currentBot.displayName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            Text(subtitle)
                                .font(.caption2)
                                .foregroundStyle(Theme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            ToolbarItem(placement: .topBarTrailing) { optionsMenu }
        }
        .sheet(item: Binding(get: { chat?.secureRequest }, set: { newValue in
            // Swiped away without an answer: tell Hermes it was declined rather than leaving it waiting.
            if newValue == nil, chat?.secureRequest != nil { chat?.answerSecure(nil) }
        })) { req in
            SecureEntrySheet(request: req, bot: currentBot, machine: store.machine(bot.machineID)) { value in
                chat?.answerSecure(value)
            }
        }
        .sheet(isPresented: $showRoutines) { RoutinesView(bot: currentBot) }
        .sheet(isPresented: $showEditor) { BotEditorView(bot: currentBot) }
        .sheet(isPresented: $showSideChats) { SideChatsSheet(bot: currentBot) }
        .sheet(isPresented: $showNewGroup) { NewGroupSheet(preselected: currentBot) }
        .sheet(isPresented: $showModels) {
            if let chat { ModelPickerSheet(bot: currentBot) { label in chat.modelLabel = label } }
        }
        .onAppear { store.openBotChat(bot, sessionID: sideSessionID, side: isSideChat) }
        .onDisappear {
            if voice.conversationMode { voice.conversationMode = false; voice.stopListening(); voice.stopSpeaking() }
        }
    }

    /// Expanded artifacts take over the top line, chat bar included.
    private var mergedBar: Bool {
        guard let chat else { return false }
        return !chat.artifacts.isEmpty && chat.artifacts.expanded
    }

    private var optionsMenu: some View {
        Menu {
            Button { showRoutines = true } label: { Label("Routines", systemImage: "clock.arrow.circlepath") }
            Button { showSideChats = true } label: { Label("Chats with \(currentBot.displayName)", systemImage: "bubble.left.and.bubble.right") }
            Button { showNewGroup = true } label: { Label("Start a group", systemImage: "person.3") }
            Button { chat?.browser.open(nil) } label: { Label("Open browser", systemImage: "safari") }
            Divider()
            Toggle(isOn: $voice.readAloud) { Label("Read replies aloud", systemImage: "speaker.wave.2") }
            Button { showEditor = true } label: { Label("Edit bot", systemImage: "slider.horizontal.3") }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
        }
        .accessibilityLabel("Chat options")
    }

    private var currentBot: Bot { store.bot(bot) }

    private var subtitle: String {
        if voice.conversationMode { return voice.isSpeaking ? "speaking…" : voice.isListening ? "listening…" : "voice" }
        if chat?.isStreaming == true { return "typing…" }
        let machine = store.machines.count > 1 ? (store.machine(bot.machineID)?.label ?? "") : ""
        return [chat?.modelLabel ?? "", machine].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder
    private func bottomStack(_ chat: BotChat) -> some View {
        VStack(spacing: 10) {
            if let banner = chat.bannerError {
                BannerView(text: banner, actionTitle: "Dismiss") { chat.bannerError = nil }
                    .padding(.horizontal, -12)
            }
            if let err = voice.error {
                BannerView(text: err, actionTitle: "OK") { voice.error = nil }
                    .padding(.horizontal, -12)
            }
            if let a = chat.pendingApproval {
                Group {
                    if a.isPaymentFill {
                        PaymentConfirmCard(approval: a) { choice in Task { await chat.answerApproval(choice) } }
                    } else {
                        ApprovalCard(approval: a) { choice in Task { await chat.answerApproval(choice) } }
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let ask = chat.browser.ask {
                BrowserAskCard(ask: ask, onAllow: { chat.browser.allow() }, onDismiss: { chat.browser.dismissAsk() })
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let c = chat.pendingClarify {
                ClarifyCard(clarify: c) { answers in Task { await chat.answerClarify(answers) } }
                    .id(c.id)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let r = chat.clarifyReceipt, chat.pendingClarify == nil {
                ClarifyReceiptCard(receipt: r)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let status = chat.statusLine {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini).tint(Theme.textSecondary)
                    Text(status).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 8)
            }
            if voice.conversationMode {
                VoiceConversationBar(voice: voice) { Task { await chat.toggleConversation() } }
            } else {
                Composer(chat: chat, focused: $composerFocused, onModelTap: { showModels = true })
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: Theme.maxContentWidth)
        .animation(.snappy, value: chat.pendingApproval)
        .animation(.snappy, value: chat.pendingClarify)
        .animation(.snappy, value: chat.browser.ask)
        .animation(.snappy, value: chat.clarifyReceipt)
        .animation(.snappy, value: chat.statusLine)
        .animation(.snappy, value: voice.conversationMode)
    }
}

/// Replaces the composer during a hands-free voice conversation.
private struct VoiceConversationBar: View {
    let voice: Voice
    let onEnd: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            TimelineView(.animation) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                HStack(spacing: 4) {
                    ForEach(0..<5) { i in
                        Capsule()
                            .fill(Theme.textPrimary)
                            .frame(width: 4, height: voice.isListening || voice.isSpeaking
                                   ? 8 + 18 * abs(sin(t * 6 + Double(i) * 0.9)) : 6)
                    }
                }
                .frame(width: 44, height: 32)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(voice.isSpeaking ? "Speaking" : voice.isListening ? "Listening" : "Thinking")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(voice.isListening && !voice.transcript.isEmpty ? voice.transcript : "Pause to send. Tap end to stop.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(action: onEnd) {
                Text("End").font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).frame(height: 36)
                    .background(Theme.danger, in: Capsule())
                    .foregroundStyle(.white)
            }
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(Theme.stroke))
    }
}

private struct BotEmptyState: View {
    let bot: Bot
    var isSideChat = false
    let onPick: (String) -> Void

    private struct Suggestion: Identifiable {
        var id: String { title }
        let icon: String, title: String, prompt: String
    }

    private let suggestions: [Suggestion] = [
        .init(icon: "sparkles", title: "What can you do?", prompt: "What can you help me with?"),
        .init(icon: "clock.arrow.circlepath", title: "Make a routine", prompt: "Every weekday at 8am, "),
        .init(icon: "magnifyingglass", title: "Research", prompt: "Research the latest on "),
        .init(icon: "brain", title: "Remember", prompt: "Remember that "),
    ]

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            BotAvatar(bot: bot, size: 84)
            VStack(spacing: 6) {
                Text(isSideChat ? "New chat with \(bot.displayName)" : bot.displayName)
                    .font(.system(size: 26, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Theme.textPrimary)
                if !bot.title.isEmpty || !bot.description.isEmpty {
                    Text(bot.title.isEmpty ? bot.description : bot.title)
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 32)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(suggestions) { s in
                        Button { Haptics.tap(); onPick(s.prompt) } label: {
                            Label(s.title, systemImage: s.icon)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.textPrimary)
                                .padding(.horizontal, 14)
                                .frame(height: 38)
                                .overlay(Capsule().stroke(Theme.strokeStrong))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
            Spacer()
            Spacer()
        }
    }
}

private struct MessageList: View {
    let chat: BotChat
    @State private var pinnedToBottom = true
    @State private var followTask: Task<Void, Never>?

    private var followSignature: String {
        guard let m = chat.messages.last else { return "" }
        return "\(m.id)|\(m.text.count)|\(m.reasoning.count)|\(m.tools.count)|\(m.tools.filter(\.done).count)|\(m.isStreaming)"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // A plain VStack, not a LazyVStack: lazily estimated row heights keep correcting
                // themselves while a reply streams, which made the bottom-pinned view jump up and down.
                VStack(alignment: .leading, spacing: 26) {
                    if chat.earlierCursor != nil {
                        Button { Task { await chat.loadEarlier() } } label: {
                            HStack(spacing: 6) {
                                if chat.loadingEarlier { ProgressView().controlSize(.mini) }
                                Text("Load earlier messages")
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(chat.messages) { m in
                        MessageRow(message: m, isLast: m.id == chat.messages.last?.id,
                                   clarify: ClarifyContext(pending: chat.pendingClarify != nil,
                                                           reply: { t in Task { await chat.send(t) } })) {
                            Task { await chat.regenerateLast() }
                        }
                        .id(m.id)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 16)
                .frame(maxWidth: Theme.maxContentWidth)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChangeCompat { pinned in pinnedToBottom = pinned }
            // Anything that makes the last reply taller: text, tool steps, thinking, the typing dots.
            .onChange(of: followSignature) { _, _ in
                guard pinnedToBottom else { return }
                followTask?.cancel()
                // Coalesce bursts of stream updates into one jump per frame, without animation.
                followTask = Task { @MainActor in
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: chat.messages.last?.id) { _, _ in
                pinnedToBottom = true
                withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .refreshable { await chat.attach() }
            .environment(\.mediaSource, chat.machine.map { MediaSource(machine: $0, profile: chat.bot.name, cwd: chat.workspaceDir) })
            .environment(\.collapseThinking, chat.typingMidTurn)
            .environment(\.artifactBook, chat.artifacts)
        }
    }
}

struct ScrollSpot: Equatable {
    var offset: CGFloat
    var atBottom: Bool
}

extension View {
    /// Tracks whether the user is near the bottom (iOS 18+); on iOS 17 we
    /// always follow the stream.
    @ViewBuilder
    func onScrollGeometryChangeCompat(_ action: @escaping (Bool) -> Void) -> some View {
        if #available(iOS 18.0, *) {
            // Follow the stream while near the bottom. Stop only when the user scrolls UP: content
            // growing under a pinned view (a new tool step) must not count as leaving the bottom.
            self.onScrollGeometryChange(for: ScrollSpot.self) { geo in
                ScrollSpot(offset: geo.contentOffset.y,
                           atBottom: geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 80)
            } action: { old, new in
                if new.atBottom { action(true) }
                else if new.offset < old.offset - 4 { action(false) }
            }
        } else {
            self
        }
    }
}
