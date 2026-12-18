import SwiftUI
import UIKit
import UserNotifications
import CryptoKit
import Observation

func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

struct AlertEntry: Identifiable, Codable {
    let id: String
    let kind: String
    let thread: String
    let binding: String
    let ts: Int
    static let titles = ["approval":"Approval requested", "question":"Input requested", "complete":"Reply ready",
                         "failed":"Task failed", "update":"New activity", "running":"Running", "stopped":"Stopped"]
    var title: String { Self.titles[kind] ?? "Activity" }
    var payload: [String:String] { ["event":id, "kind":kind, "thread":thread, "binding":binding, "ts":String(ts)] }
    init(id: String, kind: String, thread: String, binding: String, ts: Int) {
        self.id = id; self.kind = kind; self.thread = thread; self.binding = binding; self.ts = ts
    }
    init?(_ data: [AnyHashable:Any]) {
        guard let id = data["event"] as? String, let kind = data["kind"] as? String,
              let binding = data["binding"] as? String, let thread = data["thread"] as? String,
              let stamp = data["ts"] as? String, let ts = Int(stamp), ts > 0,
              ts <= Int(Date().timeIntervalSince1970) + 300,
              Self.titles[kind] != nil, id.count <= 64, !id.isEmpty, id.allSatisfy(\.isHexDigit),
              thread.isEmpty || (thread.count == 64 && thread.allSatisfy(\.isHexDigit)) else { return nil }
        self.init(id:id, kind:kind, thread:thread, binding:binding, ts:ts)
    }
}

private struct AlertState: Codable {
    var enabled = false
    var kinds: Set<String> = ["approval","question","complete","failed","update"]
    var muted: Set<String> = []
    var history: [AlertEntry] = []
    var endpoint = ""
    var since = 0
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

@MainActor @Observable
final class MachineAlerts {
    let binding: String
    let pulse: PulseStore
    private var state: AlertState
    var status = ""
    var tasks: [String:AlertEntry] = [:]
    private var retired = false
    private var localIDs: Set<String> = []
    private var revision = 0
    private var syncing = false
    private var retry = false
    var enabled: Bool { state.enabled }
    var endpoint: String { state.endpoint }
    var history: [AlertEntry] { state.history }
    var connected: Bool { !endpoint.isEmpty }
    func allows(_ kind: String) -> Bool { state.kinds.contains(kind) }
    func audible(_ bot: Bot) -> Bool { !state.muted.contains(digest(bot.name)) }
    init(_ cache: UUID) {
        let key = digest(cache.uuidString)
        binding = key
        pulse = PulseStore(key)
        state = UserDefaults.standard.data(forKey:"alerts."+key).flatMap { try? JSONDecoder().decode(AlertState.self, from:$0) } ?? AlertState()
    }
    private func persist() {
        if !retired { UserDefaults.standard.set(try? JSONEncoder().encode(state), forKey:"alerts."+binding) }
    }
    func clear() {
        state.history = []
        state.since = Int(Date().timeIntervalSince1970) + 1
        persist()
        removeDelivered()
    }
    private func removeDelivered() {
        let key = binding
        Task {
            let center = UNUserNotificationCenter.current()
            let delivered = await center.deliveredNotifications()
            center.removeDeliveredNotifications(withIdentifiers: delivered.filter {
                $0.request.content.userInfo["binding"] as? String == key
            }.map { $0.request.identifier })
        }
    }
    func disconnected() {
        tasks = tasks.filter { $0.value.kind != "running" }
    }
    func erase() {
        pulse.erase()
        disconnect()
        retired = true
        removeDelivered()
        UserDefaults.standard.removeObject(forKey:"alerts."+binding)
        tasks = [:]; state = AlertState()
    }
    func disconnect() {
        revision += 1
        if connected, let key = ServerSettings.relayKey(binding) {
            let base = endpoint
            Task { _ = try? await Self.send(base, "remove", key, ["binding":binding]) }
        }
        ServerSettings.saveRelayKey(binding, value:nil)
        state.endpoint = ""
        status = "Local alerts only"
        persist()
    }
    func setEnabled(_ value: Bool, machine: Machine) async {
        if value {
            guard (try? await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound])) == true else {
                status = "Allow notifications in iOS Settings."; return
            }
            if retired { return }
            state.since = Int(Date().timeIntervalSince1970)
        } else { removeDelivered() }
        state.enabled = value
        changed(machine)
    }
    func change(_ kind: String, to value: Bool, machine: Machine) {
        if value { state.kinds.insert(kind) } else { state.kinds.remove(kind) }
        changed(machine)
    }
    func mute(_ bot: Bot, _ mute: Bool, machine: Machine) {
        if mute { state.muted.insert(digest(bot.name)) } else { state.muted.remove(digest(bot.name)) }
        changed(machine)
    }
    private func changed(_ machine: Machine) {
        pulse.reschedule(machine)
        revision += 1; persist()
        Task { await sync(machine) }
    }
    func configure(_ address: String, key: String, machine: Machine) {
        guard !retired, !connected, let url = URLComponents(string:address),
              url.scheme == "https", url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, key.range(of:"^[A-Za-z0-9_-]{32,256}$", options:.regularExpression) != nil else {
            status = "Use an HTTPS relay and a separate device key."; return
        }
        ServerSettings.saveRelayKey(binding, value:key)
        guard ServerSettings.relayKey(binding) == key else { status = "Could not save device key."; return }
        state.endpoint = address.trimmingCharacters(in:CharacterSet(charactersIn:"/"))
        state.since = Int(Date().timeIntervalSince1970)
        changed(machine)
    }
    private static func send(_ base: String, _ path: String, _ key: String, _ data: [String:Any]) async throws -> Data {
        guard let url = URL(string:base+"/"+path), url.scheme == "https" else { throw URLError(.badURL) }
        var request = URLRequest(url:url, timeoutInterval:8)
        request.httpMethod = "POST"
        request.setValue("Bearer "+key, forHTTPHeaderField:"Authorization")
        request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject:data)
        let session = URLSession(configuration:.ephemeral, delegate:NoRedirect(), delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        let (body,response) = try await session.data(for:request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return body
    }
    func sync(_ machine: Machine) async {
        guard !retired, connected, machine.isSignedIn, let key = ServerSettings.relayKey(binding) else { return }
        if syncing { retry = true; return }
        syncing = true
        defer {
            syncing = false
            if retry { retry = false; Task { await sync(machine) } }
        }
        let rev = revision
        do {
            if !enabled {
                _ = try await Self.send(endpoint,"remove",key,["binding":binding])
                status = "Alerts off"; return
            }
            guard let token = PushRouter.shared.token else {
                status = "Waiting for APNs registration"
                UIApplication.shared.registerForRemoteNotifications()
                return
            }
            let muted = machine.bots.filter { !audible($0) }.flatMap { bot in
                ([bot.canonicalSessionID, bot.canonicalResolvedID].compactMap { $0 } +
                 (machine.chatCache[bot.name] ?? []).map(\.sessionID)).map(digest)
            }
            let data = try await Self.send(endpoint,"sync",key,["binding":binding,"token":token,"os":"ios",
                "kinds":Array(state.kinds),"muted":muted,"since":state.since])
            guard !retired, rev == revision else { return }
            let rows = try JSONDecoder().decode([String:[[String:String]]].self, from:data)
            guard let events = rows["events"] else { throw URLError(.cannotParseResponse) }
            for row in events { if let e = AlertEntry(row) { receive(e) } }
            status = "Registered with relay"
        } catch { if rev == revision { status = "Relay sync failed. Check address and device key." } }
    }
    func record(_ kind: String, sid: String, profile: String?, identity: String?) {
        guard !retired else { return }
        let now = Int(Date().timeIntervalSince1970)
        let thread = digest(sid)
        let e = AlertEntry(id:digest(thread+kind+(identity ?? String(now))), kind:kind, thread:thread, binding:binding, ts:now)
        if ["running","failed","complete","stopped"].contains(kind) {
            tasks[thread] = e
            if tasks.count > 100, let oldest = tasks.min(by: { $0.value.ts < $1.value.ts }) { tasks.removeValue(forKey:oldest.key) }
        }
        if let profile, state.muted.contains(digest(profile)) { return }
        if connected && enabled && allows(kind) {
            // A connected relay sends its own copy. Keep the live task state immediately.
            if !history.contains(where: { $0.thread == thread && $0.kind == kind && abs($0.ts - now) < 8 }) {
                localIDs.insert(e.id)
                _ = receive(e)
                localIDs.formIntersection(history.map { $0.id })
            }
            return
        }
        guard receive(e), !connected, UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = "Mesher Tob"; content.body = e.title; content.userInfo = e.payload
        content.sound = .default
        content.categoryIdentifier = ["approval","question"].contains(kind) ? "REVIEW" : "ACTIVITY"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:e.id,content:content,trigger:nil), withCompletionHandler:nil)
    }
    @discardableResult func receive(_ e: AlertEntry) -> Bool {
        guard enabled, !retired, e.binding == binding, allows(e.kind), e.ts >= state.since,
              !history.contains(where: { $0.id == e.id }) else { return false }
        if !localIDs.contains(e.id), !e.thread.isEmpty {
            let liveIDs = localIDs
            state.history.removeAll { liveIDs.contains($0.id) && $0.kind == e.kind && $0.thread == e.thread && abs($0.ts-e.ts)<8 }
        }
        if !e.thread.isEmpty && ["failed","complete"].contains(e.kind) && (tasks[e.thread]?.ts ?? 0) <= e.ts {
            tasks[e.thread] = e
            if tasks.count > 100, let oldest = tasks.min(by: { $0.value.ts < $1.value.ts }) { tasks.removeValue(forKey:oldest.key) }
        }
        state.history = Array(([e] + history).sorted { $0.ts > $1.ts }.prefix(100))
        persist()
        return true
    }
}

extension Machine {
    func resolveAlert(_ thread: String) -> ChatRoute? {
        guard isSignedIn, !thread.isEmpty else { return nil }
        let matches = bots.filter { bot in
            [bot.canonicalSessionID,bot.canonicalResolvedID].compactMap { $0 }.contains { digest($0) == thread }
        }
        let side = cachedChats.filter { digest($0.sessionID) == thread }
        if matches.count == 1, side.allSatisfy({ $0.bot.name == matches[0].name }) { return .bot(matches[0]) }
        if matches.isEmpty, side.count == 1, let c = side.first, let bot = bot(named:c.bot.name) {
            return .side(bot,sessionID:c.sessionID,title:c.title)
        }
        return nil
    }
    func catchUp() async {
        guard isSignedIn else { return }
        async let relay: Void = alerts.sync(self)
        if isConnected {
            async let approvals: Void = refreshApprovals()
            await refreshChats()
            await approvals
            await alerts.pulse.refresh(self)
        }
        await relay
    }
}

@MainActor @Observable
final class PushRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = PushRouter()
    weak var store: AppStore?
    var token: String?
    var target: AlertEntry?
    func restore() {
        let review = UNNotificationAction(identifier:"REVIEW", title:"Review", options:[.authenticationRequired,.foreground])
        let approve = UNNotificationAction(identifier: PushService.approveAction, title: "Approve", options: [.authenticationRequired, .foreground])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier:"REVIEW", actions:[review], intentIdentifiers:[],options:[]),
            UNNotificationCategory(identifier: PushService.approveCategory, actions: [approve], intentIdentifiers: [], options: [])
        ])
        if PushService.shared.isOn || store?.machines.contains(where: { $0.isSignedIn && $0.alerts.connected && $0.alerts.enabled }) == true {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }
    func accept(_ e: AlertEntry) -> Machine? {
        guard let m = store?.machines.first(where: { $0.isSignedIn && $0.alerts.binding == e.binding && $0.alerts.enabled }) else { return nil }
        m.alerts.receive(e)
        return m
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let focus = PlanFocus(userInfo: info, approve: response.actionIdentifier == PushService.approveAction)
        let chatPrompt = ChatPromptFocus(userInfo: info)
        let event = AlertEntry(info)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let focus {
                    PushService.shared.pendingFocus = focus
                } else if let chatPrompt {
                    PushService.shared.pendingPrompt = chatPrompt
                } else if let event {
                    _ = self.accept(event); self.target = event
                }
            }
            completionHandler()
        }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let info = notification.request.content.userInfo
        let isPlan = PlanFocus(userInfo: info, approve: false) != nil
        let isChatPrompt = ChatPromptFocus(userInfo: info) != nil
        let event = AlertEntry(info)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if isPlan || isChatPrompt {
                    completionHandler([.banner, .list, .sound])
                } else if let event, let m = self.accept(event), m.alerts.allows(event.kind) {
                    completionHandler([.banner, .sound])
                } else {
                    completionHandler([])
                }
            }
        }
    }
}

@MainActor
final class PushDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushRouter.shared.token = deviceToken.map { String(format:"%02x",$0) }.joined()
        PushService.shared.didRegister(deviceToken)
        for m in PushRouter.shared.store?.machines ?? [] where m.alerts.connected {
            Task { await m.alerts.sync(m) }
        }
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushService.shared.didFail(error)
        for m in PushRouter.shared.store?.machines ?? [] where m.alerts.connected {
            m.alerts.status = "APNs registration failed. Check push entitlement and network."
        }
    }
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable:Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard let event = AlertEntry(userInfo), let m = PushRouter.shared.accept(event) else {
            completionHandler(.noData); return
        }
        Task { await m.alerts.sync(m); completionHandler(.newData) }
        Task { if m.isConnected { await m.refreshApprovals() } }
    }
}

struct AlertSettings: View {
    let machine: Machine
    @State private var url = ""
    @State private var key = ""
    var body: some View {
        let alerts = machine.alerts
        Form {
            Section {
                Toggle("Allow notifications", isOn:Binding(get:{ alerts.enabled }, set:{ value in
                    Task { await alerts.setEnabled(value, machine:machine) }
                }))
                ForEach(["approval","question","complete","failed","update"],id:\.self) { kind in
                    Toggle(AlertEntry.titles[kind] ?? kind, isOn:Binding(get:{ alerts.allows(kind) },
                        set:{ alerts.change(kind,to:$0,machine:machine) })).disabled(!alerts.enabled)
                }
            } footer: { Text("Generic alerts only. Open a request to review it before responding.") }
            Section("Bot alerts") {
                ForEach(machine.bots) { bot in
                    Toggle(bot.displayName, isOn:Binding(get:{ alerts.audible(bot) }, set:{ alerts.mute(bot,!$0,machine:machine) }))
                }
                Text("Mutes apply to known conversations. Unidentified alerts follow machine settings.").font(.footnote)
            }
            Section("Task status") {
                ForEach(machine.bots.filter(\.isWorking)) { bot in Text(bot.displayName + " · Running") }
                if alerts.tasks.isEmpty && !machine.bots.contains(where:\.isWorking) { Text("No recent tasks") }
                ForEach(alerts.tasks.values.sorted { $0.ts > $1.ts }.prefix(20)) { event in
                    row(event)
                }
            }
            Section("Notification history") {
                if alerts.history.isEmpty { Text("No notifications") }
                ForEach(alerts.history) { event in row(event) }
                Button("Clear history", role:.destructive) { alerts.clear() }
            }
            Section("Push relay") {
                if alerts.connected {
                    Text(alerts.endpoint)
                    Button("Sync now") { Task { await machine.catchUp() } }
                    Button("Disconnect relay",role:.destructive) { alerts.disconnect() }
                } else {
                    Text("Local alerts work while connected. Background delivery requires an approved relay and APNs setup.")
                    TextField("HTTPS relay URL",text:$url).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Relay device key",text:$key)
                    Button("Register device") { alerts.configure(url,key:key,machine:machine); key = "" }
                        .disabled(!alerts.enabled || key.isEmpty || url.isEmpty)
                }
                if !alerts.status.isEmpty { Text(alerts.status).font(.footnote) }
            }
        }.navigationTitle("Notifications and tasks").workspaceBar()
    }
    private func row(_ event: AlertEntry) -> some View {
        Button { PushRouter.shared.target = event } label: {
            VStack(alignment:.leading) {
                Text(event.title)
                if let route = machine.resolveAlert(event.thread) {
                    switch route {
                    case .bot(let b): Text(b.displayName).font(.caption)
                    case .side(let b,_,let title): Text(b.displayName + " · " + title).font(.caption)
                    default: EmptyView()
                    }
                }
                Text(Date(timeIntervalSince1970:Double(event.ts)),style:.relative).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
