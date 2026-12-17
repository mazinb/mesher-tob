import SwiftUI
import UIKit

@main
struct HermesApp: App {
    /// Applies the appearance to every window, so open sheets (Settings) switch live too;
    /// `.preferredColorScheme` alone doesn't reach a sheet that is already showing.
    private func applyAppearance(_ mode: AppearanceMode) {
        let style: UIUserInterfaceStyle = mode == .dark ? .dark : mode == .light ? .light : .unspecified
        for scene in UIApplication.shared.connectedScenes {
            (scene as? UIWindowScene)?.windows.forEach { $0.overrideUserInterfaceStyle = style }
        }
    }

    @UIApplicationDelegateAdaptor(PushAppDelegate.self) private var pushDelegate
    @State private var store = AppStore.shared
    @AppStorage("appearance") private var appearance: AppearanceMode = .system

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                if let cs = UserDefaults.standard.string(forKey: "CosmeticShot"), cs.hasPrefix("chat") {
                    CosmeticChatShot()
                } else if let shot = UserDefaults.standard.string(forKey: "PlanShot") {
                    PlanShotHarness(path: shot)   // screenshot harness: -PlanShot <plan .md path>
                } else {
                    RootView()
                }
                #else
                RootView()
                #endif
            }
                .environment(store)
                .preferredColorScheme(appearance.colorScheme)
                .task { await store.connectAll() }
                .onAppear { applyAppearance(appearance) }
                .onChange(of: appearance) { _, mode in applyAppearance(mode) }
        }
    }
}

/// Three tabs: **Bots** (the default, Bot Mode across every machine),
/// **Chats** (every ordinary conversation, newest first) and **Events** (recon mail and
/// recorded meetings, with whether a workflow ran on each). Each tab keeps its
/// own navigation stack; Settings is on both tabs' top bars.
struct RootView: View {
    enum Tab: Hashable { case bots, chats, events }

    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: Tab = {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "EventsShot") != nil || UserDefaults.standard.string(forKey: "EventsTab") != nil {
            return .events // screenshot harness: start on Events
        }
        #endif
        return .bots
    }()
    @State private var botsPath: [ChatRoute] = []
    @State private var chatsPath: [ChatRoute] = []
    @State private var eventsPath = NavigationPath()
    @State private var showSettings = false
    @State private var showCapabilities = false
    @State private var push = PushService.shared

    var body: some View {
        tabs
            .tint(Theme.textPrimary)
            .toolbarBackground(Theme.background, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
            .overlay(alignment: .bottomLeading) { capabilitiesButton }
            .sheet(isPresented: $showCapabilities) { CapabilitiesSheet() }
            .sheet(isPresented: $showSettings) { SettingsView().modifier(LiveAppearance()) }
            .onAppear {
                #if DEBUG
                let shotMode = UserDefaults.standard.string(forKey: "EventsShot") != nil // screenshot harness: keep the UI clean
                #else
                let shotMode = false
                #endif
                if !store.anySignedIn && !EventsSettings.demoMode && !shotMode { showSettings = true }
                #if DEBUG
                switch UserDefaults.standard.string(forKey: "Shot") ?? "" {
                case "settings", "recon", "machine": showSettings = true
                case "chats": tab = .chats; showSettings = false
                case "bots": tab = .bots; showSettings = false
                case "events": tab = .events; showSettings = false
                default: break
                }
                #endif
                #if DEBUG
                if EventsSettings.demoMode {   // screenshots: open straight onto Events (optionally one event)
                    tab = .events
                    if let id = UserDefaults.standard.string(forKey: "EventsDemoOpen"),
                       let item = EventsDemo.page(nil).data.first(where: { $0.id == id }) { eventsPath.append(item) }
                }
                #endif
            }
            .onChange(of: botsPath) { old, new in pathChanged(old, new, visible: tab == .bots) }
            .onChange(of: chatsPath) { old, new in pathChanged(old, new, visible: tab == .chats) }
            .onChange(of: tab) { _, newTab in tabChanged(newTab) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await store.wakeAll(); await PushService.shared.refresh() } }
            }
            .task(id: push.pendingFocus?.id) { await openPushFocus() }
    }

    /// A tapped plan alert: go to the chat running the plan (Bots tab), where the chat itself opens the
    /// pinned plan and highlights the step. On a cold start the machine and its bots may still be
    /// loading, so wait for them (up to 20 s).
    private func openPushFocus() async {
        guard let focus = push.pendingFocus else { return }
        var route = focus.route(in: store)
        for _ in 0..<40 where route == nil || !(store.machines.contains { $0.isConnected }) {
            try? await Task.sleep(for: .milliseconds(500))
            guard push.pendingFocus?.id == focus.id else { return }
            route = focus.route(in: store)
        }
        guard let route else { return }
        showSettings = false
        showCapabilities = false
        tab = .bots
        if botsPath != [route] { botsPath = [route] }
        reopen(route)
        try? await Task.sleep(for: .milliseconds(300))
        store.chat?.applyPushFocus()
    }

    /// Grok-style grid+ button, floating level with the tab bar (left of the Bots / Chats pill) on the
    /// Bots home screen only.
    @ViewBuilder
    private var capabilitiesButton: some View {
        if tab == .bots, botsPath.isEmpty, store.machines.contains(where: \.isShownConnected) {
            GeometryReader { g in
                // The floating tab bar's centre sits about 51pt above the screen's bottom edge on
                // Face ID iPhones; on Home-button phones it sits just above the bottom.
                let bottomInset = g.safeAreaInsets.bottom
                let centreFromBottom: CGFloat = bottomInset > 0 ? 51 : 32
                CapabilitiesButton { showCapabilities = true }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.leading, 20)
                    .padding(.bottom, centreFromBottom - 28)
                    .ignoresSafeArea(edges: .bottom)
            }
            .ignoresSafeArea(.keyboard)
            .transition(.opacity)
        }
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            botsTab
            chatsTab
            eventsTab
        }
    }

    private var botsTab: some View {
        NavigationStack(path: $botsPath) {
            BotsHomeView(showSettings: $showSettings)
                .navigationDestination(for: ChatRoute.self, destination: destination)
        }
        .environment(\.openChatRoute, { route in botsPath.append(route) })
        .tabItem { Label("Bots", systemImage: "person.2.fill") }
        .tag(Tab.bots)
    }

    private var chatsTab: some View {
        NavigationStack(path: $chatsPath) {
            ChatsView(showSettings: $showSettings)
                .navigationDestination(for: ChatRoute.self, destination: destination)
        }
        .environment(\.openChatRoute, { route in chatsPath.append(route) })
        .tabItem { Label("Chats", systemImage: "bubble.left.and.bubble.right.fill") }
        .tag(Tab.chats)
    }

    private var eventsTab: some View {
        NavigationStack(path: $eventsPath) {
            EventsView(showSettings: $showSettings)
        }
        .tabItem { Label("Events", systemImage: "tray.full.fill") }
        .tag(Tab.events)
    }

    /// Re-attach the chat on top of the tab you switch to (only one chat is live at a time).
    private func tabChanged(_ newTab: Tab) {
        guard newTab != .events else { return }   // Events has no live chat to re-attach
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
