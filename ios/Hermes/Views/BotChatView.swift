import SwiftUI

/// A chat with one bot, Grok-style: its canonical Bot Chat by default, or an
/// ordinary side chat. Full-bleed transcript, floating composer, the bot's face
/// in the title; Routines, side chats and the bot editor live in the menu.
struct BotChatView: View {
    @Environment(AppStore.self) private var store
    let bot: Bot
    var sideSessionID: String? = nil
    var isSideChat = false
    var initialTitle: String? = nil

    @FocusState private var composerFocused: Bool
    @State private var pulseRequest: HubRequest?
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
                ArtifactPanel(book: chat.artifacts, source: chat.machine.map { MediaSource(machine: $0, profile: chat.bot.name, cwd: chat.workspaceDir) })
                    .animation(.snappy, value: chat.artifacts.isEmpty)
                    // Collapsed notes bar: sit below the floating avatar + pill instead of under it.
                    .padding(.top, !chat.artifacts.isEmpty && !chat.artifacts.expanded ? collapsedNotesOffset : 0)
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
        // Anchored to the very top of the chat (the nav bar band between < and …), so an open
        // pinned-notes pane never pushes the avatar down to the seam above the transcript.
        .overlay(alignment: .top) {
            if chat != nil {
                ZStack(alignment: .top) {
                    if notesPaneVisible {
                        ChatCompactBadge(bot: currentBot, activity: badgeActivity)
                            .offset(y: (navBarHeight - 32) / 2 - navBarHeight)
                    } else {
                        // Light fade at the very top edge; sides stay transparent.
                        ChatTopScrim()
                        ChatFloatingBadge(bot: currentBot, activity: badgeActivity)
                            .offset(y: 2 - navBarHeight)
                    }
                }
                .allowsHitTesting(false)
                .transition(.opacity)
                .animation(.snappy, value: notesPaneVisible)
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
        // Transparent bar so messages can glide underneath the floating avatar.
        .toolbarBackground(.hidden, for: .navigationBar)
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { topInset = geo.safeAreaInsets.top }
                    .onChange(of: geo.safeAreaInsets.top) { _, v in topInset = v }
            }
        }
        // The transcript ignores the top safe area, so its padding is measured from the screen top.
        .environment(\.chatTopClearance, notesPaneVisible ? 0 : topInset + badgeClearance)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if isSideChat {
                        Section(chat?.title ?? initialTitle ?? "New chat") {
                            if !subtitle.isEmpty { Text(subtitle) }
                        }
                    } else if !subtitle.isEmpty {
                        Section(subtitle) { }
                    }
                    Button { pulseRequest = HubRequest(.threads, bot:bot) } label: { Label("Follow-ups",systemImage:"rectangle.stack") }
                    Button { showRoutines = true } label: { Label("Routines", systemImage: "clock.arrow.circlepath") }
                    Button { showSideChats = true } label: { Label("Chats with \(currentBot.displayName)", systemImage: "bubble.left.and.bubble.right") }
                    Button { showNewGroup = true } label: { Label("Start a group", systemImage: "person.3") }
                    Toggle("Let Hermes control", isOn: Binding(get: { chat?.browser.enabled ?? false },
                                                               set: { chat?.browser.enabled = $0 }))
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
        }
        .sheet(item: Binding(get: { chat?.secureRequest }, set: { newValue in
            // Swiped away without an answer: tell Hermes it was declined rather than leaving it waiting.
            if newValue == nil, chat?.secureRequest != nil { chat?.answerSecure(nil) }
        })) { req in
            SecureEntrySheet(request: req, bot: currentBot, machine: store.machine(bot.machineID)) { value in
                chat?.answerSecure(value)
            }
        }
        .sheet(item:$pulseRequest) { request in
            if let chat, let machine = chat.machine { PulseView(chat:chat,m:machine,request:request) }
        }
        .sheet(isPresented: $showRoutines) { RoutinesView(bot: currentBot) }
        .sheet(isPresented: $showEditor) { BotEditorView(bot: currentBot) }
        .sheet(isPresented: $showSideChats) { SideChatsSheet(bot: currentBot) }
        .sheet(isPresented: $showNewGroup) { NewGroupSheet(preselected: currentBot) }
        .sheet(isPresented: $showModels) {
            if let chat { ModelPickerSheet(bot: currentBot, chat: chat) }
        }
        .onAppear { store.openBotChat(bot, sessionID: sideSessionID, side: isSideChat) }
        .onDisappear {
            voice.cancelListening()
            voice.stopSpeaking()
        }
    }

    @State private var topInset: CGFloat = 0

    /// Inline navigation bar height (the bar itself is transparent here).
    private var navBarHeight: CGFloat { 44 }

    /// Space at the top of the transcript, measured from the top of the content area (just under
    /// the bar), so the first message starts below the floating pill.
    private var badgeClearance: CGFloat {
        // Badge: 4pt below the bar's top, avatar 50 + 3 gap + 25pt pill, then a little breathing room.
        2 - navBarHeight + 50 + 3 + 25 + 12
    }

    /// How far the collapsed notes bar moves down so the floating pill ends above it.
    private var collapsedNotesOffset: CGFloat { 2 - navBarHeight + 50 + 3 + 25 + 6 }

    /// Pinned notes / plans pane expanded at the top of the chat.
    private var notesPaneVisible: Bool {
        guard let chat, chat.machine != nil else { return false }
        return !chat.artifacts.isEmpty && chat.artifacts.expanded
    }

    private var badgeActivity: ChatBadgeActivity {
        guard let chat, chat.isStreaming else { return .idle }
        if let last = chat.messages.last, last.role == .assistant, last.isStreaming,
           !last.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           chat.statusLine == nil {
            return .typing
        }
        return .thinking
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
            if let m = chat.machine, let item = chat.attentionItem {
                AttentionCard(machine: m, item: item).id(item.id)
                if m.attentionErrorID == item.id, let error = m.attentionError {
                    Text(error).font(.footnote).foregroundStyle(Theme.danger)
                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let ask = chat.browser.ask {
                BrowserAskCard(ask: ask, onAllow: { chat.browser.allow() }, onDismiss: { chat.browser.dismissAsk() })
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
        .animation(.snappy, value: chat.attentionItem?.id)
        .animation(.snappy, value: chat.browser.ask)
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
                Text(voice.isSpeaking ? "Speaking" : voice.isListening ? "Listening" : voice.isStarting ? "Starting microphone…" : "Thinking")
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
    @Environment(\.chatTopClearance) private var topClearance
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
            Color.clear.frame(height: max(0, topClearance))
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

/// Extra top padding so the transcript starts below the floating avatar badge.
private struct ChatTopClearanceKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var chatTopClearance: CGFloat {
        get { self[ChatTopClearanceKey.self] }
        set { self[ChatTopClearanceKey.self] = newValue }
    }
}

enum ChatBadgeActivity: Equatable { case idle, thinking, typing }

/// The bot's big avatar with a rounded name pill tucked under it. Idle shows the bot's name;
/// while the bot works the pill switches to a softer grey "Thinking…" / "Typing…" with a gentle pulse.
struct ChatFloatingBadge: View {
    let bot: Bot
    let activity: ChatBadgeActivity

    private let avatarSize: CGFloat = 50

    private var label: String {
        switch activity {
        case .idle: bot.displayName
        case .thinking: "Thinking…"
        case .typing: "Typing…"
        }
    }

    var body: some View {
        VStack(spacing: 3) {
            BotAvatar(bot: bot, size: avatarSize)
                .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
            // Hugs the label, at least as wide as the avatar, capped so it never crowds < and …;
            // a long name scales down inside the cap instead of stretching the pill.
            CapWidth(maxW: avatarSize * 3.2) {
            TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: activity == .idle)) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                let pulse = activity == .idle ? 1.0 : 0.62 + 0.38 * (0.5 + 0.5 * cos(t * 2.4))
                Text(label)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(activity == .idle ? Theme.textPrimary : Theme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .contentTransition(.opacity)
                    .opacity(pulse)
                    .padding(.horizontal, 11)
                    .frame(height: 25)
                    // Keep the pill in proportion with the icon: at least as wide as the avatar,
                    // and never so wide that it crowds the < and … buttons.
                    .frame(minWidth: avatarSize + 8)
                    .floatingSurface(Capsule())
            }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: activity)
        .animation(.easeInOut(duration: 0.25), value: label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(activity == .idle ? bot.displayName : "\(bot.displayName), \(label)")
    }
}

/// Light, short fade at the very top edge of the screen. Mostly transparent, so scrolling text on
/// the left and right sides (and beside the avatar) stays clearly visible; it only softens text as
/// it reaches the status bar. A small soft halo behind the avatar and pill keeps them legible.
private struct ChatTopScrim: View {
    var body: some View {
        GeometryReader { geo in
            let top = geo.safeAreaInsets.top
            ZStack(alignment: .top) {
                LinearGradient(stops: [
                    .init(color: Theme.background.opacity(0.85), location: 0),
                    .init(color: Theme.background.opacity(0.35), location: 0.55),
                    .init(color: Theme.background.opacity(0), location: 1),
                ], startPoint: .top, endPoint: .bottom)
                .frame(height: max(top - 8, 40))
                .frame(maxWidth: .infinity)
                // Halo centred on the badge (avatar 50 + pill), fading out well before the sides.
                RadialGradient(stops: [
                    .init(color: Theme.background.opacity(0.8), location: 0),
                    .init(color: Theme.background.opacity(0.55), location: 0.55),
                    .init(color: Theme.background.opacity(0), location: 1),
                ], center: .center, startRadius: 0, endRadius: 70)
                .frame(width: 150, height: 130)
                .offset(y: 4 - 44 + 40 - 65)
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .offset(y: -top)
        }
        .allowsHitTesting(false)
    }
}

/// Compact form used while the pinned notes pane is expanded: a small avatar and the name
/// (or grey Thinking… / Typing…) in one slim pill that fits inside the nav bar between < and …,
/// so it never overlaps the notes pane.
struct ChatCompactBadge: View {
    let bot: Bot
    let activity: ChatBadgeActivity

    private var label: String {
        switch activity {
        case .idle: bot.displayName
        case .thinking: "Thinking…"
        case .typing: "Typing…"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            BotAvatar(bot: bot, size: 22)
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(activity == .idle ? Theme.textPrimary : Theme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.opacity)
        }
        .padding(.leading, 5)
        .padding(.trailing, 11)
        .frame(height: 32)
        .frame(minWidth: 64)
        .frame(maxWidth: 190)
        .floatingSurface(Capsule())
        .animation(.easeInOut(duration: 0.25), value: label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(activity == .idle ? bot.displayName : "\(bot.displayName), \(label)")
    }
}

private struct MessageList: View {
    let chat: BotChat
    @Environment(\.chatTopClearance) private var topClearance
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
                        MessageRow(message: m, isLast: m.id == chat.messages.last?.id) {
                            Task { await chat.regenerateLast() }
                        }
                        .id(m.id)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 18)
                .padding(.top, 8 + topClearance)
                .padding(.bottom, 16)
                .frame(maxWidth: Theme.maxContentWidth)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            // Let messages slide up underneath the transparent bar and the floating avatar.
            .ignoresSafeArea(.container, edges: .top)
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

/// Sizes its child to the child's ideal width, but never wider than maxW; the child is
/// then proposed that width, so a single-line Text scales down (minimumScaleFactor) to fit.
struct CapWidth: Layout {
    var maxW: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let v = subviews.first else { return .zero }
        let ideal = v.sizeThatFits(.unspecified)
        let w = min(ideal.width, maxW)
        let fitted = v.sizeThatFits(ProposedViewSize(width: w, height: nil))
        return CGSize(width: w, height: fitted.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let v = subviews.first else { return }
        v.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
