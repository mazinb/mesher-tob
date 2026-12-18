import SwiftUI

enum HubPage: String, Hashable { case spaces = "Create a space", pulse = "Daily briefing", detail = "Edit space", reader = "Space", threads = "Follow-ups" }
struct HubRequest: Identifiable {
    let id = UUID()
    var page: HubPage
    var bot: Bot?
    var spaceID: String?
    init(_ page: HubPage, bot: Bot? = nil, spaceID: String? = nil) {
        self.page = page; self.bot = bot; self.spaceID = spaceID
    }
}
extension Machine {
    var pulseDefault: Bot? {
        let marked = bots.filter(\.isDefault)
        if marked.count == 1 { return marked[0] }
        guard marked.isEmpty else { return nil }
        let canonical = bots.filter { $0.name == "default" }
        return canonical.count == 1 ? canonical[0] : nil
    }
}
enum WorkspaceChoice {
    case bots, chats, flows, attention, settings, capabilities, add, close
    case machine(Machine), hub(HubRequest)
}

struct MenuToggle: View {
    let action: () -> Void
    var body: some View {
        Button(action:action) { Image(systemName:"line.3.horizontal").font(.title3).frame(width:36,height:40) }
            .accessibilityLabel("Open menu")
    }
}

struct SpaceNavigation {
    let menu: () -> Void
    let close: () -> Void
    let select: (Bot,String) -> Void
}
private struct SpaceNavigationKey: EnvironmentKey {
    static let defaultValue: SpaceNavigation? = nil
}
extension EnvironmentValues {
    var spaceNavigation: SpaceNavigation? {
        get { self[SpaceNavigationKey.self] }
        set { self[SpaceNavigationKey.self] = newValue }
    }
}

struct WorkspaceMenu: View {
    @Environment(AppStore.self) private var store
    @AppStorage("flowsEnabled") private var flowsEnabled = true
    let active: RootView.Tab
    let current: HubRequest?
    let choose: (WorkspaceChoice) -> Void
    private func row(_ title:String,_ icon:String,_ choice:WorkspaceChoice,_ count:Int = 0, selected:Bool = false) -> some View {
        Button { choose(choice) } label: {
            HStack(spacing:16) {
                Image(systemName:icon).frame(width:24)
                Text(title)
                Spacer()
                if count > 0 { Text(String(count)).font(.subheadline.monospacedDigit()) }
            }.padding(13).contentShape(Rectangle())
                .foregroundStyle(Theme.textPrimary)
                .fontWeight(selected ? .semibold : .regular)
                .background(selected ? Theme.textPrimary.opacity(0.09) : Color.clear, in: Capsule())
                .accessibilityAddTraits(selected ? .isSelected : [])
        }.buttonStyle(.plain)
    }
    private var workspaceSpaceRows: some View {
        ForEach(store.machines.filter(\.isSignedIn)) { device in
            workspaceDeviceSpaces(device)
        }
    }
    private func workspaceDeviceSpaces(_ device: Machine) -> some View {
        ForEach(device.bots) { bot in
            workspaceBotSpaces(device, bot)
        }
    }
    @ViewBuilder private func workspaceBotSpaces(_ device: Machine, _ bot: Bot) -> some View {
        if let profile = device.alerts.pulse.profiles[bot.name] {
            ForEach(profile.spaces.filter { $0.visible }) { space in
                workspaceSpaceRow(device, bot, space)
            }
        }
    }
    private func workspaceSpaceRow(_ device: Machine, _ bot: Bot, _ space: PulseSpace) -> some View {
        let selected = current?.bot?.id == bot.id && current?.spaceID == space.id
        return Button { choose(selected ? .close : .hub(HubRequest(.reader,bot:bot,spaceID:space.id))) } label: {
            HStack(spacing:16) {
                Text(space.symbol).frame(width:24)
                VStack(alignment:.leading) {
                    Text(space.name).lineLimit(1)
                    if store.machines.count > 1 || bot.id != device.pulseDefault?.id {
                        Text(device.label+" · "+bot.displayName).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }.padding(13).contentShape(Rectangle())
                .fontWeight(selected ? .semibold : .regular)
                .background(selected ? Theme.textPrimary.opacity(0.09) : Color.clear, in: Capsule())
                .accessibilityAddTraits(selected ? .isSelected : [])
        }.buttonStyle(.plain)
    }
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment:.leading) {
                Color.black.opacity(0.30).ignoresSafeArea().onTapGesture { choose(.close) }
                VStack(alignment:.leading,spacing:8) {
                    HStack {
                        Text("Hermes").font(.title.bold())
                        Spacer()
                        Button { choose(.close) } label: { Image(systemName:"xmark").frame(width:44,height:44).floatingSurface(Circle()) }.accessibilityLabel("Close menu")
                    }.padding(.leading,14)
                    ScrollView {
                        VStack(alignment:.leading,spacing:3) {
                            row("Bots","person.2",.bots,selected:current == nil && active == .bots)
                            row("Chats","bubble.left.and.bubble.right",.chats,selected:current == nil && active == .chats)
                            if flowsEnabled {
                                row("Flows","checklist",.flows,selected:current == nil && active == .flows)
                            }
                            row("Needs attention","tray",.attention,store.machines.flatMap(\.attention).count)
                            row("Capabilities","square.grid.2x2",.capabilities)
                            Divider().padding(.vertical,10)
                            Text("SPACES").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.leading,14)
                            workspaceSpaceRows
                            row("Create a space","plus.square",.hub(HubRequest(.spaces)))
                            Divider().padding(.vertical,10)
                            Text("DEVICES").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.leading,14)
                            ForEach(store.machines) { m in
                                Button { choose(.machine(m)) } label: {
                                    HStack(spacing:12) {
                                        Image(systemName:"desktopcomputer")
                                        Text(m.label).lineLimit(1)
                                        Spacer()
                                        MachineStatusDot(status:m.shownStatus)
                                    }.padding(14).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                            row("Add device","plus",.add)
                        }
                    }
                    Divider()
                    row("Settings","gearshape",.settings)
                }.padding(14).frame(width:min(360,geo.size.width * 0.85))
                    .background {
                        Rectangle().fill(.regularMaterial)
                            .overlay(Theme.background.opacity(0.76))
                            .ignoresSafeArea()
                    }
                    .simultaneousGesture(DragGesture(minimumDistance:24).onEnded { d in
                        if d.translation.width < -65 && abs(d.translation.height) < 60 { choose(.close) }
                    })
            }
        }.accessibilityAction(.escape) { choose(.close) }
    }
}

struct PulseHub: View {
    @Environment(\.spaceNavigation) private var navigation
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let request: HubRequest
    let draft: (Bot,String)->Void
    @State private var selected: String?
    var body: some View {
        let machines = store.machines.filter(\.isSignedIn)
        let bots = machines.flatMap(\.bots)
        let preferred = selected ?? request.bot?.id ?? machines.compactMap(\.pulseDefault).first?.id ?? bots.first?.id
        if let bot = bots.first(where:{ $0.id == preferred }), let m = store.machine(bot.machineID) {
            HubProfile(m:m,bot:bot,request:request,select:{ selected = $0 },draft:{ draft(bot,$0) })
                .id(bot.id + m.alerts.binding)
        } else {
            NavigationStack {
                ContentUnavailableView("No bot available",systemImage:"desktopcomputer",description:Text("Connect a device and choose a bot to get started."))
                    .toolbar { Button("Done") { if let navigation { navigation.close() } else { dismiss() } } }
            }
        }
    }
}

// Retain a lightweight chat context for the editor without attaching a new live session.
private struct HubProfile: View {
    let m: Machine
    let request: HubRequest
    let select: (String)->Void
    let draft: (String)->Void
    @State private var context: BotChat?
    let bot: Bot
    init(m:Machine,bot:Bot,request:HubRequest,select:@escaping (String)->Void,draft:@escaping (String)->Void) {
        self.m = m; self.bot = bot; self.request = request; self.select = select; self.draft = draft
    }
    var body: some View {
        if let context {
            PulseView(chat:context,m:m,request:request,selectBot:select,openDraft:draft)
        } else {
            ProgressView().onAppear { context = BotChat(machine:m,bot:bot) }
        }
    }
}

enum SpaceIdeas {
    static let names = ["AI News","Biotech News","Travel","Technology","Mesher-Tob","Personal"]
    static func tags(_ name:String) -> [String] {
        switch name.lowercased() {
        case "ai news": return ["AI models","Research","Product releases"]
        case "biotech news": return ["Clinical trial news","Regulatory decisions","Company news"]
        case "travel": return ["Flights","Hotels","Visas","Restaurants"]
        case "technology": return ["AI agents","Hardware","Apple","Android"]
        case "mesher-tob": return ["Releases","Testing","Hermes"]
        case "personal": return ["Parcels","Renewals","Appointments"]
        default: return ["News","Research","Events","Reminders"]
        }
    }
    static func icon(_ name:String) -> String {
        switch name.lowercased() {
        case "ai news": return "brain"
        case "biotech news": return "newspaper"
        case "travel": return "airplane"
        case "technology": return "cpu"
        case "mesher-tob": return "chevron.left.forwardslash.chevron.right"
        case "personal": return "house"
        default: return "square.3.layers.3d"
        }
    }
}
