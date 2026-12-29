import SwiftUI
import UIKit
import UserNotifications
import Network

@main
struct HermesApp: App {
    @UIApplicationDelegateAdaptor(PushDelegate.self) private var pushes
    init() {
        UNUserNotificationCenter.current().delegate = PushRouter.shared
        // BGTaskScheduler handlers must exist before app finish launching.
        CuratorBackgroundJob.register()
        // Watch relay: activate the WCSession as early as the process starts,
        // not only when the SwiftUI view hierarchy builds AppStore. A watch
        // clip can wake this app in the background to deliver a file; if the
        // delegate isn't set by then, the transfer never lands and the watch
        // hangs on "thinking". Idempotent - AppStore.init also activates.
        WatchRelayHub.shared.activate()
    }

    /// Applies the appearance to every window, so open sheets (Settings) switch live too;
    /// `.preferredColorScheme` alone doesn't reach a sheet that is already showing.
    private func applyAppearance(_ mode: AppearanceMode) {
        let style: UIUserInterfaceStyle = mode == .dark ? .dark : mode == .light ? .light : .unspecified
        for scene in UIApplication.shared.connectedScenes {
            (scene as? UIWindowScene)?.windows.forEach { $0.overrideUserInterfaceStyle = style }
        }
    }

    // The ONE store (watch-relay law: no parallel state). WatchRelayHub, PushService
    // and CarPlay all read AppStore.shared — a second instance here connected its
    // machines while the hub stared at an ever-empty singleton, so watch clips
    // waited forever for a "connected machine" and never reached whisper/gateway.
    @State private var store = AppStore.shared
    @AppStorage("appearance") private var appearance: AppearanceMode = .system
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            LockGate()
                .environment(store)
                .preferredColorScheme(appearance.colorScheme)
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                    store.restoreAfterUnlock()
                    PushRouter.shared.restore()
                }
                .task {
                    store.restoreAfterUnlock()
                    PushRouter.shared.store = store
                    PushRouter.shared.restore()
                    await store.connectAll()
                }
                .onAppear { applyAppearance(appearance) }
                .onChange(of: appearance) { _, mode in applyAppearance(mode) }
                .onChange(of: scenePhase) { _, phase in
                    // Arm the idle-time FM pass every time we leave foreground.
                    if phase == .background { CuratorBackgroundJob.schedule() }
                }
        }
    }
}

private struct LockGate: View {
    @AppStorage("appLockEnabled") private var enabled = false
    @Environment(\.scenePhase) private var phase
    @State private var unlocked = false
    @State private var busy = false
    @State private var failed = false
    @State private var generation = 0

    var body: some View {
        Group {
            if enabled && !unlocked {
                VStack(spacing: 20) {
                    Image(systemName: "lock.fill").font(.largeTitle)
                    Text("App locked").font(.title2.bold())
                    Button("Unlock") {
                        let attempt = generation
                        busy = true
                        Task {
                            let ok = await DeviceAuth.authenticate("Unlock Mesher Tob")
                            guard attempt == generation else { return }
                            busy = false
                            failed = !ok
                            unlocked = ok
                        }
                    }.buttonStyle(.borderedProminent).disabled(busy)
                    if failed { Text("Check your device passcode settings and try again.").font(.footnote) }
                }.padding()
            } else {
                RootView()
            }
        }
        .onChange(of: phase) { _, next in
            if next == .background {
                generation += 1
                busy = false
                unlocked = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { note in
            guard enabled, let scene = note.object as? UIWindowScene else { return }
            // Cover presented sheets as well as the root during the app switcher snapshot.
            for window in scene.windows where window.isKeyWindow {
                let cover = PrivacyCover(frame: window.bounds)
                cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                cover.backgroundColor = .systemBackground
                window.addSubview(cover)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { note in
            guard let scene = note.object as? UIWindowScene else { return }
            for window in scene.windows {
                window.subviews.filter { $0 is PrivacyCover }.forEach { $0.removeFromSuperview() }
            }
        }
    }
}

private final class PrivacyCover: UIView {}

/// Each drawer destination retains its own conversation history.
struct RootView: View {
    enum Tab: Hashable { case bots, chats, feed, remote }

    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: Tab = RootView.startupTab
    @State private var botsPath: [ChatRoute] = []
    @State private var chatsPath: [ChatRoute] = []
    @State private var showSettings = RootView.startupSettings

    /// Screenshot harness: `simctl launch ... -StartScreen flows|settings|mailboxes`
    /// opens the app directly on that screen (DEBUG builds only).
    #if DEBUG
    private static let startupTab: Tab = {
        switch UserDefaults.standard.string(forKey: "StartScreen") {
        case "chats": return .chats
        case "bots": return .bots
        case "remote": return .remote
        default: return .feed
        }
    }()
    private static let startupSettings = UserDefaults.standard.string(forKey: "StartScreen") == "settings"
        || UserDefaults.standard.string(forKey: "StartScreen") == "mailboxes"
    #else
    private static let startupTab: Tab = .feed
    private static let startupSettings = false
    #endif
    @State private var drawer = false
    @State private var device: Machine?
    @State private var adding = false
    @State private var hub: HubRequest?
    private func menu() { withAnimation(.snappy) { drawer = true } }
    private func choose(_ choice: WorkspaceChoice) {
        withAnimation(.snappy) { drawer = false }
        switch choice {
        case .bots: hub = nil; tab = .bots
        case .chats: hub = nil; tab = .chats
        case .feed: hub = nil; tab = .feed
        case .remote: hub = nil; tab = .remote
        case .settings: showSettings = true
        case .add: adding = true
        case .machine(let m): device = m
        case .attention: notificationInbox = true
        case .capabilities: showCapabilities = true
        case .hub(let request): hub = request
        case .close: break
        }
    }
    @State private var showCapabilities = false
    @State private var router = PushRouter.shared
    @State private var push = PushService.shared
    @State private var notificationInbox = false

    private var routedTabs: some View {
        ZStack {
            tabs.opacity(hub == nil ? 1 : 0).allowsHitTesting(hub == nil).accessibilityHidden(hub != nil)
            if let request = hub {
                PulseHub(request:request) { bot, text in
                    hub = nil
                    tab = .bots
                    botsPath = [.bot(bot)]
                    store.openBotChat(bot)
                    if let c = store.chat, c.bot.id == bot.id {
                        c.draft += (c.draft.isEmpty ? "" : "\n") + text
                    }
                }
                .id(request.id)
                .environment(\.spaceNavigation, SpaceNavigation(menu:menu,close:{ hub = nil },select:{ bot,id in
                    guard hub?.id == request.id else { return }
                    hub?.bot = bot
                    hub?.spaceID = id
                }))
                .environment(\.openChatRoute, { route in
                    hub = nil
                    if tab == .bots { botsPath = [route] } else { chatsPath = [route] }
                })
            }
        }
            .tint(Theme.textPrimary)
            .accessibilityHidden(drawer)
            .overlay(alignment:.leading) {
                if drawer {
                    WorkspaceMenu(active:tab, current:hub, choose:choose)
                        .transition(.move(edge:.leading)).zIndex(2)
                } else if hub == nil && homeRoot {
                    Color.clear.frame(width:16).contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance:20).onEnded { value in
                            if value.translation.width > 45 && abs(value.translation.height) < value.translation.width { menu() }
                        })
                }
            }
            .dismissHomeSearchOnOutsideTap(enabled: hub == nil && !drawer && homeRoot)
            .sheet(isPresented:$adding) { AddMachineSheet() }
            .sheet(item:$device) { m in
                NavigationStack {
                    MachineDetailView(machine:m)
                        .toolbar { Button("Done") { device = nil } }
                }
            }
            .sheet(isPresented: $notificationInbox) { AttentionInbox() }
            .task(id: (router.target?.id ?? "") + String(store.machines.count)) {
                guard UIApplication.shared.isProtectedDataAvailable else { return }
                guard let target = router.target, let machine = store.machines.first(where: {
                    $0.isSignedIn && $0.alerts.binding == target.binding
                }) else { router.target = nil; return }
                var route = machine.resolveAlert(target.thread)
                if route == nil && !target.thread.isEmpty && machine.isConnected {
                    await machine.refreshChats()
                    route = machine.resolveAlert(target.thread)
                }
                guard machine.isSignedIn, machine.alerts.binding == target.binding else { return }
                guard !Task.isCancelled, router.target?.id == target.id else { return }
                router.target = nil
                drawer = false; device = nil; adding = false; hub = nil
                showSettings = false
                showCapabilities = false
                notificationInbox = false
                if let route {
                    tab = .chats
                    chatsPath = [route]
                } else { notificationInbox = true }
                Task { await machine.catchUp() }
            }
    }
    var body: some View {
        routedTabs
        
            .sheet(isPresented: $showCapabilities) { CapabilitiesSheet() }
            .sheet(isPresented: $showSettings) { SettingsView().modifier(LiveAppearance()) }
            .onAppear {
                #if DEBUG
                let hasStart = UserDefaults.standard.string(forKey: "StartScreen") != nil
                if UIApplication.shared.isProtectedDataAvailable && !store.anySignedIn && !hasStart { showSettings = true }
                #else
                if UIApplication.shared.isProtectedDataAvailable && !store.anySignedIn { showSettings = true }
                #endif
            }
            .onChange(of: store.machines.filter(\.isSignedIn).map(\.id)) { _, ids in
                func signedOut(_ route: ChatRoute) -> Bool {
                    switch route {
                    case .bot(let bot), .side(let bot, _, _): return !ids.contains(bot.machineID)
                    case .group(let id, _, _): return !ids.contains(id)
                    }
                }
                botsPath.removeAll(where: signedOut)
                chatsPath.removeAll(where: signedOut)
            }
            .onChange(of: botsPath) { old, new in pathChanged(old, new, visible: tab == .bots) }
            .onChange(of: chatsPath) { old, new in pathChanged(old, new, visible: tab == .chats) }
            .onChange(of: tab) { _, newTab in tabChanged(newTab) }
            .task(id: push.pendingFocus?.id) { await openPushFocus() }
            .task(id: push.pendingPrompt?.id) { await openPushPrompt() }
            .onReceive(NotificationCenter.default.publisher(for: .openHermesPrompt)) { note in
                guard let bot = note.userInfo?["bot"] as? Bot,
                      let prompt = note.userInfo?["prompt"] as? String else { return }
                let autoSend = (note.userInfo?["autoSend"] as? Bool) ?? false
                Task { await launchChatPrompt(bot: bot, prompt: prompt, autoSend: autoSend) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await store.wakeAll(); await PushService.shared.refresh() } }
                if phase == .background {
                    Voice.shared.cancelListening()
                    Voice.shared.stopSpeaking()
                    store.chat?.browser.enabled = false
                }
            }
    }

    @ViewBuilder private var tabs: some View {
        switch tab {
        case .feed: feedTab
        case .chats: chatsTab
        case .bots: botsTab
        case .remote: remoteTab
        }
    }

    private var homeRoot: Bool {
        switch tab {
        case .bots: return botsPath.isEmpty
        case .chats: return chatsPath.isEmpty
        case .feed, .remote: return true
        }
    }

    private var remoteTab: some View {
        NavigationStack {
            RemoteView(menu: menu, selectTab: selectHomeTab, capabilities: { showCapabilities = true })
        }
    }

    private var feedTab: some View {
        NavigationStack {
            FeedView(showSettings: $showSettings, menu: menu, selectTab: selectHomeTab, capabilities: { showCapabilities = true })
        }
        .environment(\.openChatRoute, { route in
            tab = .bots
            if botsPath != [route] { botsPath = [route] }
        })
    }


    private func openPushFocus() async {
        guard let focus = push.pendingFocus else { return }
        var route = focus.route(in: store)
        for _ in 0..<40 where route == nil || !(store.machines.contains { $0.isConnected }) {
            try? await Task.sleep(for: .milliseconds(500))
            guard push.pendingFocus?.id == focus.id else { return }
            route = focus.route(in: store)
        }
        guard let route else { return }
        drawer = false; device = nil; adding = false; hub = nil
        showSettings = false; showCapabilities = false; notificationInbox = false
        tab = .bots
        if botsPath != [route] { botsPath = [route] }
        reopen(route)
        try? await Task.sleep(for: .milliseconds(300))
        store.chat?.applyPushFocus()
    }

    private func openPushPrompt() async {
        guard let focus = push.pendingPrompt else { return }
        var bot = focus.targetBot(in: store)
        for _ in 0..<40 where bot == nil || !(store.machines.contains { $0.isConnected }) {
            try? await Task.sleep(for: .milliseconds(500))
            guard push.pendingPrompt?.id == focus.id else { return }
            bot = focus.targetBot(in: store)
        }
        guard let bot else { return }
        push.pendingPrompt = nil
        await launchChatPrompt(bot: bot, prompt: focus.prompt, autoSend: focus.autoSend)
    }

    private func launchChatPrompt(bot: Bot, prompt: String, autoSend: Bool) async {
        drawer = false; device = nil; adding = false; hub = nil
        showSettings = false; showCapabilities = false; notificationInbox = false
        tab = .bots
        let route: ChatRoute = .bot(bot)
        if botsPath != [route] { botsPath = [route] }
        store.openBotChat(bot)
        if autoSend {
            for _ in 0..<15 {
                if let c = store.chat, c.bot.id == bot.id, store.machine(bot.machineID)?.isConnected == true {
                    await c.send(prompt)
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        if let c = store.chat, c.bot.id == bot.id {
            c.draft = prompt
        }
    }

    private var botsTab: some View {
        NavigationStack(path: $botsPath) {
            BotsHomeView(showSettings:$showSettings, menu:menu, capabilities:{ showCapabilities = true }, openSpace:{ hub = $0 }, selectTab:selectHomeTab)
                .navigationDestination(for: ChatRoute.self, destination: destination)
        }
        .environment(\.openChatRoute, { route in botsPath.append(route) })
    }

    private var chatsTab: some View {
        NavigationStack(path: $chatsPath) {
            ChatsView(menu:menu, capabilities:{ showCapabilities = true }, selectTab:selectHomeTab)
                .navigationDestination(for: ChatRoute.self, destination: destination)
        }
        .environment(\.openChatRoute, { route in chatsPath.append(route) })
    }

    private func selectHomeTab(_ selected: Tab) {
        switch selected {
        case .bots: choose(.bots)
        case .chats: choose(.chats)
        case .feed: choose(.feed)
        case .remote: choose(.remote)
        }
    }

    /// Re-attach the chat on top of the tab you switch to (only one chat is live at a time).
    private func tabChanged(_ newTab: Tab) {
        guard newTab == .bots || newTab == .chats else { return }
        let top: ChatRoute? = (newTab == .bots ? botsPath : chatsPath).last
        reopen(top)
    }

    /// Chat screens open web links in the in-app browser.
    private func destination(_ route: ChatRoute) -> some View {
        Group {
            switch route {
            case .bot(let bot):
                BotChatView(bot: bot)
            case .side(let bot, let sid, let title):
                BotChatView(bot: bot, sideSessionID: sid, isSideChat: true, initialTitle: title)
            case .group(let mid, let rid, let name):
                GroupChatView(machineID: mid, roomID: rid, name: name)
            }
        }
        .inAppBrowser()
    }

    private func pathChanged(_ old: [ChatRoute], _ new: [ChatRoute], visible: Bool) {
        guard visible else { return }
        if new.isEmpty { store.closeChats(); return }
        // Popping back onto an earlier chat re-attaches it.
        if new.count < old.count { reopen(new.last) }
    }

    private func reopen(_ route: ChatRoute?) {
        switch route {
        case .bot(let b)?: store.openBotChat(b)
        case .side(let b, let sid, _)?: store.openBotChat(b, sessionID: sid, side: true)
        case .group(let mid, let rid, let name)?: store.openGroup(machineID: mid, roomID: rid, name: name)
        case nil: break
        }
    }
}

/// Keeps an open sheet (Settings) in step with the appearance setting. A sheet that is already showing
/// doesn't pick up a new color scheme from the window, so it's set on the sheet's own content.
private struct LiveAppearance: ViewModifier {
    @AppStorage("appearance") private var appearance: AppearanceMode = .system

    private var scheme: ColorScheme {
        if let s = appearance.colorScheme { return s }
        let system = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.traitCollection.userInterfaceStyle
        return system == .light ? .light : .dark
    }

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, scheme)
            .preferredColorScheme(scheme)
            .presentationBackground(Theme.background)
    }
}
