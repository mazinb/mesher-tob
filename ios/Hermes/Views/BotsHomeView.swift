import SwiftUI
import UniformTypeIdentifiers

/// The default screen: Bot Mode's roster across every connected machine.
/// Each machine is a section (like the Webapp's gateway-grouped Agents sidebar),
/// with its group chats on top and its bots below.
struct BotsHomeView: View {
    @Environment(AppStore.self) private var store
    @Binding var showSettings: Bool
    let menu: () -> Void
    let capabilities: () -> Void
    let openSpace: (HubRequest) -> Void
    let selectTab: (RootView.Tab) -> Void
    @State private var query = ""
    private var term: String { query.trimmingCharacters(in:.whitespacesAndNewlines) }
    @State private var showNewBot = false
    @State private var showInbox = false
    @State private var organize = false
    @State private var showNewGroup = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !term.isEmpty {
                    HomeResults(term:term,openSpace:openSpace)
                } else {
                    if !store.hasMachines {
                        BannerView(text:"Add your first Hermes machine to see its bots.",actionTitle:"Add") { showSettings = true }
                    }
                    ForEach(store.machines) { m in
                        MachineSection(machine:m,showSettings:$showSettings)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            .frame(maxWidth: Theme.maxContentWidth)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge:.bottom,spacing:0) {
            HomeDock(query:$query, selected:.bots, placeholder:"Search", selectTab:selectTab, capabilities:capabilities)
        }
        .refreshable { await store.wakeAll() }
        .background(Theme.background.ignoresSafeArea())
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { MenuToggle(action:menu) }
            ToolbarItem(placement:.topBarTrailing) {
                HStack {
                    let pending = store.machines.flatMap(\.attention).count
                    if pending > 0 {
                        Button { showInbox = true } label: { Label(String(pending),systemImage:"tray.fill").labelStyle(.titleAndIcon) }
                            .accessibilityLabel("Needs attention, \(pending)")
                    }
                    Menu {
                        if store.machines.contains(where:\.isShownConnected) {
                            Button { showNewBot = true } label: { Label("New bot",systemImage:"person.badge.plus") }
                            Button { showNewGroup = true } label: { Label("New group",systemImage:"person.3") }
                        }
                        Button { openSpace(HubRequest(.spaces)) } label: { Label("Create a space",systemImage:"plus.square") }
                        Button { organize = true } label: { Label("Organize bots",systemImage:"list.bullet") }
                    } label: {
                        Image(systemName:"plus").font(.title3).frame(width:44,height:44)
                    }.accessibilityLabel("Create or organize")
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .workspaceBar()
        .sheet(isPresented: $showInbox) { AttentionInbox() }
        .sheet(isPresented: $organize) { RosterSettings() }
        .task {
            while !Task.isCancelled {
                for machine in store.machines { machine.attention.removeAll { $0.deadline <= Date() } }
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .sheet(isPresented: $showNewBot) { NewBotSheet() }
        .sheet(isPresented: $showNewGroup) { NewGroupSheet() }
    }

}

/// Only the focused home search contributes a bounds anchor. Its dismiss action
/// changes focus without clearing the query or forwarding a tap to a result.
struct HomeSearchTarget {
    let bounds: Anchor<CGRect>
    let dismiss: () -> Void
}

struct HomeSearchPreference: PreferenceKey {
    static var defaultValue: HomeSearchTarget? { nil }

    static func reduce(value: inout HomeSearchTarget?, nextValue: () -> HomeSearchTarget?) {
        if let target = nextValue() { value = target }
    }
}

private struct OutsideSearchField: Shape {
    let field: CGRect

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)
        if field.intersects(rect) { path.addRect(field.intersection(rect)) }
        return path
    }
}

extension View {
    /// Apply above the navigation stack so toolbar buttons and the bottom dock
    /// also consume the first outside tap. Leave editing and Clear accessible.
    func dismissHomeSearchOnOutsideTap(enabled: Bool) -> some View {
        overlayPreferenceValue(HomeSearchPreference.self) { target in
            if enabled, let target {
                GeometryReader { proxy in
                    Color.clear
                        .contentShape(OutsideSearchField(field: proxy[target.bounds]), eoFill: true)
                        .onTapGesture { target.dismiss() }
                        .simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { _ in
                            target.dismiss()
                        })
                        .accessibilityHidden(true)
                }
                .transition(.identity)
            }
        }
    }
}

/// Shared bottom controls for the Bots and Chat lists. Safe-area insets keep rows
/// scrollable above the dock, while chat detail and Space pages retain their own UI.
struct HomeDock: View {
    @Binding var query: String
    let selected: RootView.Tab
    let placeholder: String
    let selectTab: (RootView.Tab) -> Void
    let capabilities: () -> Void
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName:"magnifyingglass").font(.title3)
                    .accessibilityHidden(true)
                TextField(placeholder,text:$query).focused($searching)
                    .accessibilityLabel(placeholder)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search).onSubmit { searching = false }
                if !query.isEmpty {
                    Button { query = ""; searching = false } label: {
                        Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary).frame(width:44,height:44)
                    }.accessibilityLabel("Clear search")
                }
            }
            .padding(.leading,18).padding(.trailing,8).frame(minHeight:50)
            .floatingSurface(Capsule())
            .anchorPreference(key: HomeSearchPreference.self, value: .bounds) { bounds in
                guard searching else { return nil }
                return HomeSearchTarget(bounds: bounds, dismiss: { searching = false })
            }

            HStack(spacing:12) {
                HomeTabs(selected:selected,selectTab:{ searching = false; selectTab($0) })
                CapabilitiesButton { searching = false; capabilities() }
            }
        }
        .frame(maxWidth:Theme.maxContentWidth)
        .padding(.horizontal,20).padding(.vertical,8)
        .frame(maxWidth:.infinity)
        .foregroundStyle(Theme.textPrimary)
    }
}

/// The home tab strip: Bots, Chats and -- when the Settings Workflows toggle
/// enables it -- Tasks. Shared by the Bots/Chats dock and the Tasks screen so
/// every root shows the same three-way switch with the same selection style.
struct HomeTabs: View {
    let selected: RootView.Tab
    let selectTab: (RootView.Tab) -> Void
    @AppStorage("flowsEnabled") private var flowsEnabled = true

    var body: some View {
        HStack(spacing:4) {
            tabButton(.bots, title:"Bots", icon:"person.2.fill")
            tabButton(.chats, title:"Chats", icon:"bubble.left.and.bubble.right.fill")
            if flowsEnabled {
                tabButton(.flows, title:"Tasks", icon:"checklist")
            }
        }
        .padding(4)
        .floatingSurface(Capsule())
    }

    private func tabButton(_ tab: RootView.Tab, title: String, icon: String) -> some View {
        let active = selected == tab
        return Button {
            selectTab(tab)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 19)).accessibilityHidden(true)
                Text(title).font(.caption.weight(active ? .semibold : .medium))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(active ? Theme.textPrimary : Theme.textSecondary)
            .background(active ? Theme.textPrimary.opacity(0.09) : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct HomeMatches: Identifiable {
    let machine: Machine
    let bots: [Bot]
    let groups: [Room]
    let chats: [ChatListItem]
    struct Match: Identifiable {
        let bot: Bot
        let space: PulseSpace
        var id: String { bot.id + "/" + space.id }
    }
    let spaces: [Match]
    let id: UUID
    @MainActor init?(_ m:Machine, _ term:String) {
        guard m.isSignedIn else { return nil }
        func matches(_ values:String...) -> Bool { values.contains { $0.localizedCaseInsensitiveContains(term) } }
        let visible = m.homeBots
        let ids = Set(visible.map(\.id))
        machine = m
        id = m.id
        bots = visible.filter { matches($0.displayName,$0.name,$0.title,$0.preview,$0.description) }
        groups = m.rooms.filter { matches($0.name) }
        chats = m.cachedChats.filter { ids.contains($0.bot.id) && matches($0.title,$0.preview) }
        spaces = visible.flatMap { bot -> [Match] in
            let list = m.alerts.pulse.profiles[bot.name]?.spaces ?? []
            return list.filter { $0.visible && matches($0.name,$0.interests) }.map { Match(bot:bot,space:$0) }
        }
        if bots.isEmpty && groups.isEmpty && spaces.isEmpty && chats.isEmpty { return nil }
    }
}

private struct HomeResults: View {
    @Environment(AppStore.self) private var store
    let term: String
    let openSpace: (HubRequest)->Void
    var body: some View {
        let results = store.machines.compactMap { HomeMatches($0,term) }
        if results.isEmpty { ContentUnavailableView.search(text:term) }
        ForEach(results) { result in
            let m = result.machine
            LazyVStack(alignment:.leading,spacing:6) {
                if store.machines.count > 1 { Text(m.label).font(.headline).padding(.horizontal,12) }
                ForEach(result.bots) { bot in
                    NavigationLink(value:ChatRoute.bot(bot)) { BotRow(bot:bot, isDefault:m.pulseDefault?.id == bot.id, favorite:m.favorites.contains(bot.name)) }
                }
                ForEach(result.groups) { room in
                    NavigationLink(value:ChatRoute.group(machineID:m.id,roomID:room.id,name:room.name)) {
                        GroupRow(room:room,machine:m)
                    }
                }
                ForEach(result.spaces) { entry in
                    Button { openSpace(HubRequest(.reader,bot:entry.bot,spaceID:entry.space.id)) } label: {
                        HStack {
                            Text(entry.space.symbol).font(.title)
                            VStack(alignment:.leading) {
                                Text(entry.space.name).font(.headline)
                                Text("Space · "+entry.bot.displayName).font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(12)
                    }
                }
                ForEach(result.chats) { item in
                    NavigationLink(value:ChatRoute.side(item.bot,sessionID:item.sessionID,title:item.title)) {
                        ChatListRow(item:item,showMachine:false,machineLabel:m.label).padding(12)
                    }
                }
            }.buttonStyle(.plain)
        }
    }
}

private struct MachineSection: View {
    @Environment(AppStore.self) private var store
    let machine: Machine
    @Binding var showSettings: Bool
    @AppStorage private var collapsed: Bool
    init(machine: Machine, showSettings: Binding<Bool>) {
        self.machine = machine
        _showSettings = showSettings
        _collapsed = AppStorage(wrappedValue: false, "collapsed-\(machine.id.uuidString)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if store.machines.count > 1 || !machine.isShownConnected {
                Button { withAnimation(.snappy) { collapsed.toggle() } } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "desktopcomputer").font(.caption)
                        Text(machine.label).font(.caption.weight(.semibold)).textCase(.uppercase).tracking(0.6)
                        MachineStatusDot(status: machine.shownStatus)
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.bold))
                            .rotationEffect(.degrees(collapsed ? -90 : 0))
                    }
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                }
                .buttonStyle(.plain)
            }

            if !collapsed || (store.machines.count == 1 && machine.isShownConnected) {
                switch machine.shownStatus {
                case .failed(let msg):
                    BannerView(text: msg, actionTitle: machine.isSignedIn ? "Retry" : "Sign in") {
                        if machine.isSignedIn { Task { await machine.connect() } } else { showSettings = true }
                    }
                case .signedOut:
                    BannerView(text: "Signed out of \(machine.label).", actionTitle: "Sign in") { showSettings = true }
                default:
                    EmptyView()
                }

                if !machine.rooms.isEmpty {
                    ForEach(machine.rooms) { room in
                        NavigationLink(value: ChatRoute.group(machineID: machine.id, roomID: room.id, name: room.name)) {
                            GroupRow(room: room, machine: machine)
                        }
                        .buttonStyle(PressableRowStyle())
                    }
                }

                if machine.isLoading && machine.bots.isEmpty {
                    ForEach(0..<2, id: \.self) { _ in BotRowSkeleton() }
                } else {
                    ForEach(machine.homeBots) { bot in
                        NavigationLink(value: ChatRoute.bot(bot)) {
                            BotRow(bot: bot, isDefault: machine.pulseDefault?.id == bot.id,
                                   favorite: machine.favorites.contains(bot.name))
                        }
                        .buttonStyle(PressableRowStyle())
                    }
                }
            }
        }
    }
}

struct MachineStatusDot: View {
    let status: Machine.Status
    var body: some View {
        Circle()
            .fill(status == .connected ? Theme.success : status == .connecting ? Color.yellow : Theme.danger)
            .frame(width: 7, height: 7)
    }
}

private struct GroupRow: View {
    let room: Room
    let machine: Machine

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                ForEach(Array(room.memberProfiles.prefix(3).enumerated()), id: \.offset) { i, p in
                    if let b = machine.bot(named: p) {
                        BotAvatar(bot: b, size: 30)
                            .overlay(Circle().stroke(Theme.background, lineWidth: 2))
                            .offset(x: CGFloat(i) * 9 - 9, y: i == 1 ? -8 : 6)
                    }
                }
            }
            .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(room.name).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    Spacer()
                    Text(room.updatedAt, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                        .font(.caption).foregroundStyle(Theme.textTertiary)
                }
                Text(room.memberProfiles.map { machine.bot(named: $0)?.displayName ?? $0 }.joined(separator: ", "))
                    .font(.subheadline).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

struct BotRow: View {
    let bot: Bot
    var isDefault = false
    var favorite = false

    var body: some View {
        HStack(spacing: 14) {
            BotAvatar(bot: bot, size: 52)
                .overlay(alignment: .topTrailing) {
                    if isDefault || favorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(isDefault ? Color.white : Color.black)
                            .frame(width: 18, height: 18)
                            .background(isDefault ? Color.orange : Color.yellow, in: Circle())
                            .overlay(Circle().stroke(Theme.background, lineWidth: 2))
                            .accessibilityLabel(isDefault ? (favorite ? "Default bot, favorite" : "Default bot") : "Favorite")
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if bot.isWorking {
                        Circle().fill(Theme.success).frame(width: 12, height: 12)
                            .overlay(Circle().stroke(Theme.background, lineWidth: 2.5))
                    }
                }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(bot.displayName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    if !bot.title.isEmpty {
                        Text(bot.title).font(.caption).foregroundStyle(Theme.textTertiary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let d = bot.lastActive {
                        Text(d, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                            .font(.caption).foregroundStyle(Theme.textTertiary)
                    }
                }
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        if !bot.preview.isEmpty { return bot.preview }
        if !bot.description.isEmpty { return bot.description }
        return "Say hello to \(bot.displayName)"
    }
}

struct BotRowSkeleton: View {
    var body: some View {
        HStack(spacing: 14) {
            Circle().fill(Theme.surface).frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 8) {
                Capsule().fill(Theme.surface).frame(width: 120, height: 12)
                Capsule().fill(Theme.surface).frame(width: 200, height: 10)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

struct PressableRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Theme.surface : Color.clear,
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// A bot's face: uploaded/AI portrait or its pet when it has one, otherwise
/// its shape and colour with eyes, the same face the desktop draws.
struct BotAvatar: View {
    @Environment(AppStore.self) private var store
    let bot: Bot
    var size: CGFloat = 40

    var body: some View {
        Group {
            if let img = store.machine(bot.machineID)?.avatars[bot.name] {
                Image(uiImage: img).resizable().interpolation(.medium).scaledToFill()
                    .frame(width: size, height: size).clipShape(Circle())
            } else {
                BotFace(shape: bot.shape, color: bot.accentRGB, size: size)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A plain round face, for someone with no bot record.
struct BlobFace: View {
    let color: Color
    let size: CGFloat
    var body: some View {
        ZStack {
            Circle().fill(color)
            HStack(spacing: size * 0.13) {
                Ellipse().fill(.black.opacity(0.85)).frame(width: size * 0.11, height: size * 0.115)
                Ellipse().fill(.black.opacity(0.85)).frame(width: size * 0.11, height: size * 0.115)
            }
            .offset(y: -size * 0.07)
        }
    }
}

/// The desktop's body outlines (`avatar.tsx::shapeNode`), drawn in its 40×40 box.
struct AvatarBodyShape: Shape {
    let kind: AvatarShape

    func path(in rect: CGRect) -> Path {
        var p = Path()
        switch kind {
        case .circle: p.addEllipse(in: CGRect(x: 2.5, y: 2.5, width: 35, height: 35))
        case .squircle: p.addRoundedRect(in: CGRect(x: 3, y: 3, width: 34, height: 34), cornerSize: CGSize(width: 11, height: 11))
        case .pill: p.addRoundedRect(in: CGRect(x: 2, y: 7, width: 36, height: 26), cornerSize: CGSize(width: 13, height: 13))
        case .triangle: p.addLines([CGPoint(x: 20, y: 5.5), CGPoint(x: 36, y: 33.5), CGPoint(x: 4, y: 33.5)]); p.closeSubpath()
        case .hexagon:
            p.addLines([CGPoint(x: 20, y: 3.5), CGPoint(x: 34.5, y: 11.75), CGPoint(x: 34.5, y: 28.25),
                        CGPoint(x: 20, y: 36.5), CGPoint(x: 5.5, y: 28.25), CGPoint(x: 5.5, y: 11.75)])
            p.closeSubpath()
        case .cloud:
            // The desktop's three-lobe cloud: each SVG arc is a half circle over its chord.
            p.addLines([CGPoint(x: 11, y: 32), CGPoint(x: 10, y: 17.1), CGPoint(x: 29, y: 12.5), CGPoint(x: 30, y: 32)])
            p.closeSubpath()
            for (a, b) in [((11.0, 32.0), (10.0, 17.1)), ((10.0, 17.1), (29.0, 12.5)), ((29.0, 12.5), (30.0, 32.0))] {
                let c = CGPoint(x: (a.0 + b.0) / 2, y: (a.1 + b.1) / 2)
                let r = hypot(b.0 - a.0, b.1 - a.1) / 2
                p.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            }
        case .drop:
            let k = 0.5523
            p.move(to: CGPoint(x: 20, y: 3))
            p.addCurve(to: CGPoint(x: 6, y: 27), control1: CGPoint(x: 20, y: 3), control2: CGPoint(x: 6, y: 20))
            p.addCurve(to: CGPoint(x: 20, y: 40.5), control1: CGPoint(x: 6, y: 27 + 13.5 * k), control2: CGPoint(x: 20 - 14 * k, y: 40.5))
            p.addCurve(to: CGPoint(x: 34, y: 27), control1: CGPoint(x: 20 + 14 * k, y: 40.5), control2: CGPoint(x: 34, y: 27 + 13.5 * k))
            p.addCurve(to: CGPoint(x: 20, y: 3), control1: CGPoint(x: 34, y: 20), control2: CGPoint(x: 20, y: 3))
            p.closeSubpath()
        }
        let k = min(rect.width, rect.height) / 40
        return p.applying(CGAffineTransform(scaleX: k, y: k).translatedBy(x: rect.minX / k, y: rect.minY / k))
    }
}

/// Shape + colour + the desktop's eyes.
struct BotFace: View {
    let shape: AvatarShape
    let color: AvatarRGB
    let size: CGFloat

    var body: some View {
        let k = size / 40
        let eye = color.isDark ? Color(red: 232 / 255, green: 220 / 255, blue: 195 / 255).opacity(0.95) : .black.opacity(0.85)
        let hl = color.isDark ? Color.black.opacity(0.6) : Color.white.opacity(0.85)
        let y: CGFloat = shape == .cloud ? 22 : 17.2
        ZStack(alignment: .topLeading) {
            AvatarBodyShape(kind: shape).fill(color.color)
            if shape == .triangle || shape == .hexagon {
                AvatarBodyShape(kind: shape).stroke(color.color, style: StrokeStyle(lineWidth: 3 * k, lineJoin: .round))
            }
            ForEach([15.4, 24.6] as [CGFloat], id: \.self) { x in
                Ellipse().fill(eye).frame(width: 4.4 * k, height: 4.6 * k).offset(x: (x - 2.2) * k, y: (y - 2.3) * k)
                Circle().fill(hl).frame(width: 1.3 * k, height: 1.3 * k).offset(x: (x - 1.25) * k, y: (y - 1.35) * k)
            }
        }
        .frame(width: size, height: size, alignment: .topLeading)
    }
}

/// Shape + colour for a bot's face, from the set the desktop offers, plus a shuffle.
/// Colours are stored the way the desktop writes them (`hsl(…)`), so picks look the same everywhere.
struct AvatarStylePicker: View {
    let shape: AvatarShape
    let color: String
    let onChange: (AvatarShape, String) -> Void

    var body: some View {
        let tint = AvatarRGB(color) ?? .primary
        VStack(alignment: .leading, spacing: 12) {
            Text("Shape").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary).textCase(.uppercase)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 7), spacing: 8) {
                ForEach(AvatarShape.allCases) { s in
                    Button { Haptics.tap(); onChange(s, color) } label: {
                        BotFace(shape: s, color: tint, size: 30)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(s == shape ? Theme.surfaceRaised : .clear, in: RoundedRectangle(cornerRadius: 11))
                            .overlay(RoundedRectangle(cornerRadius: 11).stroke(s == shape ? Theme.textPrimary : Theme.stroke, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(s.rawValue.capitalized)
                }
            }
            Text("Colour").font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary).textCase(.uppercase)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 10) {
                ForEach(AvatarRGB.swatches, id: \.self) { c in
                    Button { Haptics.tap(); onChange(shape, c) } label: {
                        Circle().fill((AvatarRGB(c) ?? .primary).color)
                            .frame(width: 28, height: 28)
                            .overlay(Circle().stroke(Theme.textPrimary, lineWidth: AvatarRGB(c) == AvatarRGB(color) ? 2 : 0).padding(-3))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Colour \(c)")
                }
            }
            Button {
                var next = AvatarShape.random()
                while next.0 == shape && next.1 == color { next = AvatarShape.random() }
                onChange(next.0, next.1)
            } label: {
                Label("Shuffle", systemImage: "dice").font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14).frame(height: 34)
                    .background(Theme.surfaceRaised, in: Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.textPrimary)
        }
    }
}

struct BannerView: View {
    let text: String
    var actionTitle: String? = nil
    var onAction: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.danger)
            Text(text).font(.footnote).foregroundStyle(Theme.textPrimary).lineLimit(3)
            Spacer()
            if let actionTitle {
                Button(actionTitle, action: onAction)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
            }
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.danger.opacity(0.4)))
        .padding(.horizontal, 12)
    }
}

/// Picks which connected machine a new bot or group lives on.
struct MachinePicker: View {
    @Environment(AppStore.self) private var store
    @Binding var selection: UUID?

    var body: some View {
        let connected = store.machines.filter(\.isConnected)
        if connected.count > 1 {
            Picker("Create on", selection: $selection) {
                ForEach(connected) { m in Text(m.label).tag(Optional(m.id)) }
            }
        }
    }
}

/// Bot Mode's "New bot": a new Hermes profile on the chosen machine.
/// SOUL, model, skills and memory can be changed in the bot editor afterwards.
private struct NewBotSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var description = ""
    @State private var soul = ""
    @State private var machineID: UUID?
    // Every new bot starts with a random face; the user can change it before creating.
    @State private var look = AvatarShape.random()
    @State private var busy = false
    @State private var error: String?

    private var slug: String {
        name.lowercased().replacingOccurrences(of: #"[^a-z0-9_-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 16) {
                        BotFace(shape: look.0, color: AvatarRGB(look.1) ?? .primary, size: 84)
                        AvatarStylePicker(shape: look.0, color: look.1) { look = ($0, $1) }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                } header: { Text("Look") }
                Section {
                    TextField("Name (e.g. researcher)", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("What is this bot for?", text: $description, axis: .vertical)
                        .lineLimit(2...4)
                    MachinePicker(selection: $machineID)
                } footer: {
                    Text("Creates a Hermes profile with its own memory, skills, routines and Bot Chat.")
                }
                Section("Personality (SOUL.md, optional)") {
                    TextField("You are a meticulous research analyst…", text: $soul, axis: .vertical)
                        .lineLimit(3...8)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .listRowBackground(Theme.surface)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("New bot")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await create() } } label: {
                        if busy { ProgressView() } else { Text("Create").fontWeight(.semibold) }
                    }
                    .disabled(slug.isEmpty || busy)
                }
            }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
        .onAppear { machineID = machineID ?? store.machines.first(where: \.isConnected)?.id }
    }

    private func create() async {
        guard let m = machineID.flatMap(store.machine) else { error = "Connect a machine first."; return }
        busy = true
        defer { busy = false }
        do {
            var params: [String: Any] = ["name": slug, "share_auth": true, "mirror_credentials": true]
            if !description.isEmpty { params["description"] = description }
            if !soul.isEmpty { params["soul"] = soul }
            let res = try await m.gateway.request("profiles.create", params, timeout: 180)
            // The bot exists now; a failed look write just leaves it on its default face.
            try? await m.saveBotMeta(res["name"]?.string ?? slug, ["shape": look.0.rawValue, "color": look.1, "custom": true])
            await m.loadBots()
            Haptics.success()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A group chat where several bots on one machine deliberate together.
struct NewGroupSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var preselected: Bot? = nil
    @State private var name = ""
    @State private var machineID: UUID?
    @State private var picked: Set<String> = []
    @State private var busy = false
    @State private var error: String?

    private var machine: Machine? { machineID.flatMap(store.machine) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Group name", text: $name)
                    MachinePicker(selection: $machineID)
                }
                Section {
                    ForEach(machine?.bots ?? []) { b in
                        Button {
                            if picked.contains(b.name) { picked.remove(b.name) } else { picked.insert(b.name) }
                        } label: {
                            HStack(spacing: 12) {
                                BotAvatar(bot: b, size: 34)
                                VStack(alignment: .leading) {
                                    Text(b.displayName).foregroundStyle(Theme.textPrimary)
                                    if !b.title.isEmpty { Text(b.title).font(.caption).foregroundStyle(Theme.textTertiary) }
                                }
                                Spacer()
                                Image(systemName: picked.contains(b.name) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(picked.contains(b.name) ? Theme.textPrimary : Theme.textTertiary)
                            }
                        }
                    }
                } header: {
                    Text("Members")
                } footer: {
                    Text("Pick two or more bots. Mention one with @name to ask it directly, or @all to ask everyone.")
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
            }
            .listRowBackground(Theme.surface)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("New group")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await create() } } label: {
                        if busy { ProgressView() } else { Text("Create").fontWeight(.semibold) }
                    }
                    .disabled(picked.count < 2 || name.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                }
            }
        }
        .tint(Theme.textPrimary)
        .presentationBackground(Theme.background)
        .onAppear {
            machineID = machineID ?? preselected?.machineID ?? store.machines.first(where: \.isConnected)?.id
            if let p = preselected { picked.insert(p.name) }
        }
        .onChange(of: machineID) { _, _ in if preselected == nil { picked = [] } }
    }

    private func create() async {
        guard let m = machine else { return }
        busy = true
        defer { busy = false }
        do {
            _ = try await m.createRoom(name: name.trimmingCharacters(in: .whitespaces),
                                       members: m.bots.filter { picked.contains($0.name) })
            Haptics.success()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct AttentionCard: View {
    let machine: Machine
    let item: AttentionItem

    var body: some View {
        Group {
            if let a = item.approval {
                if a.isPaymentFill {
                    PaymentConfirmCard(approval: a) { choice in Task { await machine.respond(item, choice: choice) } }
                } else {
                    ApprovalCard(approval: a) { choice in Task { await machine.respond(item, choice: choice) } }
                }
            } else if let q = item.question {
                ClarifyCard(clarify: q) { answers in Task { await machine.respond(item, answers: answers) } }
            }
        }
        .disabled(!machine.isConnected || machine.sending.contains(item.id))
        .task(id: item.id) {
            try? await Task.sleep(for: .seconds(max(0, item.deadline.timeIntervalSinceNow)))
            if !Task.isCancelled { machine.attention.removeAll { $0.id == item.id } }
        }
    }
}

struct AttentionInbox: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Live approvals and questions from connected machines. Open a chat to recover its pending questions.").font(.footnote).foregroundStyle(.secondary)
                    if store.machines.allSatisfy({ $0.attention.isEmpty }) {
                        ContentUnavailableView("No pending requests", systemImage: "tray")
                    }
                    ForEach(store.machines) { m in
                        if let error = m.attentionError { Text(error).foregroundStyle(Theme.danger) }
                        ForEach(m.attention) { item in
                            VStack(alignment: .leading) {
                                Text(m.label + " · " + (item.profile ?? "Session")).font(.headline)
                                Text(item.sid).font(.caption).foregroundStyle(.secondary)
                                AttentionCard(machine: m, item: item)
                            }
                        }
                    }
                }.padding()
            }
            .navigationTitle("Needs attention")
            .workspaceBar()
            .toolbar { Button("Done") { dismiss() } }
            .task { for m in store.machines { await m.refreshApprovals() } }
            .refreshable { for m in store.machines { await m.refreshApprovals() } }
        }
    }
}

private struct RosterSettings: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Text("Favorites appear first on each machine. Hiding a bot only changes the Bots tab on this device.").font(.footnote)
                ForEach(store.machines.filter(\.isSignedIn)) { m in
                    Section(m.label) {
                        ForEach(m.bots) { bot in
                            HStack {
                                Button {
                                    if m.favorites.contains(bot.name) { m.favorites.remove(bot.name) }
                                    else { m.favorites.insert(bot.name) }
                                    m.saveRoster()
                                } label: {
                                    Image(systemName: m.favorites.contains(bot.name) ? "star.fill" : "star")
                                }.buttonStyle(.borderless).accessibilityLabel("Toggle favorite for " + bot.displayName)
                                Toggle(bot.displayName, isOn: Binding(get: { !m.hiddenBots.contains(bot.name) }, set: { visible in
                                    if visible { m.hiddenBots.remove(bot.name) } else { m.hiddenBots.insert(bot.name) }
                                    m.saveRoster()
                                }))
                            }
                        }
                    }
                }
            }
            .navigationTitle("Organize bots")
            .workspaceBar()
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
