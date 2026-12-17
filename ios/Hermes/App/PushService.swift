import Foundation
import SwiftUI
import UIKit
import UserNotifications

/// Native push for plan alerts (a step that needs you, a plan that finished), the same way the Health
/// app does it: ask for permission, register with APNs, and hand the device token to the server, which
/// sends straight to APNs. Here the "server" is each Hermes machine: the token goes into
/// <default home>/plans/devices.json (plain file API, no new endpoint), and plan.py notify pushes to it
/// instead of pinging Telegram. Tapping an alert opens the chat that runs the plan, with the step showing.
@MainActor
@Observable
final class PushService: NSObject, UNUserNotificationCenterDelegate {
    static let shared = PushService()

    nonisolated static let approveCategory = "PLAN_APPROVE"
    nonisolated static let approveAction = "PLAN_APPROVE_NOW"

    /// iOS's answer: notDetermined until we ask, then authorized / denied (provisional counts as on).
    private(set) var status: UNAuthorizationStatus = .notDetermined
    /// The in-app switch (Settings ▸ Notifications). Off = this phone is marked off on every machine,
    /// and plan alerts go back to Telegram.
    private(set) var enabled: Bool = UserDefaults.standard.object(forKey: "push.enabled") as? Bool ?? true
    private(set) var token: String? = UserDefaults.standard.string(forKey: "push.token")
    private(set) var lastError: String?
    /// Where a tapped alert wants to go; RootView navigates, the chat highlights the step.
    var pendingFocus: PlanFocus?

    var isOn: Bool { enabled && (status == .authorized || status == .provisional || status == .ephemeral) }

    /// Release (TestFlight / App Store) builds talk to production APNs; debug builds to the sandbox.
    static var apnsEnvironment: String {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }

    // MARK: Lifecycle

    func bootstrap() {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        let approve = UNNotificationAction(identifier: Self.approveAction, title: "Approve",
                                           options: [.authenticationRequired, .foreground])
        c.setNotificationCategories([UNNotificationCategory(identifier: Self.approveCategory, actions: [approve],
                                                            intentIdentifiers: [], options: [])])
        Task { await refresh() }
    }

    /// Re-read the permission (it can change in iOS Settings while we're in the background).
    func refresh() async {
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        if isOn { UIApplication.shared.registerForRemoteNotifications() }
    }

    /// The Settings switch. Turning it on asks iOS the first time; when iOS says no, the switch stays off
    /// and Settings shows the way to iOS Settings instead.
    func setEnabled(_ on: Bool) async {
        enabled = on
        UserDefaults.standard.set(on, forKey: "push.enabled")
        if on {
            if status == .notDetermined { await requestPermission() } else { await refresh() }
        }
        await uploadAll(force: true)
    }

    /// The native "Allow notifications?" sheet.
    @discardableResult
    func requestPermission() async -> Bool {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])) ?? false
        await refresh()
        return granted
    }

    /// First plan pinned in a chat: the moment alerts start to matter, so ask then (once).
    func askIfUndetermined() {
        guard enabled, status == .notDetermined, !UserDefaults.standard.bool(forKey: "push.askedOnPlan") else { return }
        UserDefaults.standard.set(true, forKey: "push.askedOnPlan")
        Task { await requestPermission() }
    }

    static func openSystemSettings() {
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) ?? URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    // MARK: Token

    func didRegister(_ deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        lastError = nil
        let changed = hex != token
        token = hex
        UserDefaults.standard.set(hex, forKey: "push.token")
        Task { await uploadAll(force: changed) }
    }

    func didFail(_ error: Error) {
        lastError = error.localizedDescription
        Log.chat("push register failed: \(error.localizedDescription)")
    }

    /// Record this phone on every connected machine (once per machine per token/state, unless forced).
    func uploadAll(force: Bool = false) async {
        guard let token else { return }
        for m in AppStore.shared.machines where m.isConnected {
            let key = "push.uploaded.\(m.id.uuidString)"
            let stamp = "\(token)|\(isOn)|\(Self.apnsEnvironment)"
            if !force, UserDefaults.standard.string(forKey: key) == stamp { continue }
            do {
                try await register(on: m, token: token)
                UserDefaults.standard.set(stamp, forKey: key)
            } catch {
                Log.chat("push upload \(m.label) failed: \(error.localizedDescription)")
            }
        }
    }

    /// Read-merge-write <home>/plans/devices.json: one entry per token, ours replaced.
    private func register(on m: Machine, token: String) async throws {
        guard let bot = m.bots.first(where: \.isDefault) ?? m.bots.first else { return }
        let path = (bot.path.isEmpty ? "~/.hermes" : bot.path) + "/plans/devices.json"
        var list: [[String: Any]] = []
        if let f = try? await m.readText(path: path, profile: bot.name), !f.binary,
           let obj = try? JSONSerialization.jsonObject(with: Data(f.text.utf8)) as? [String: Any],
           let ds = obj["devices"] as? [[String: Any]] {
            list = ds.filter { ($0["token"] as? String) != token }
        }
        let iso = ISO8601DateFormatter().string(from: Date())
        list.append(["token": token,
                     "bundle": Bundle.main.bundleIdentifier ?? "",
                     "env": Self.apnsEnvironment,
                     "machine": m.id.uuidString,
                     "name": UIDevice.current.name,
                     "enabled": isOn,
                     "updated": iso])
        let data = try JSONSerialization.data(withJSONObject: ["devices": list], options: [.prettyPrinted, .sortedKeys])
        try await m.writeText(path: path, text: String(decoding: data, as: UTF8.self) + "\n", profile: bot.name)
    }

    // MARK: UNUserNotificationCenterDelegate

    // Completion-handler forms on purpose: UIKit asserts when the async forms finish off the main thread
    // (crashed on tapping an alert in testing).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        DispatchQueue.main.async { completionHandler([.banner, .list, .sound]) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let focus = PlanFocus(userInfo: response.notification.request.content.userInfo,
                              approve: response.actionIdentifier == Self.approveAction)
        DispatchQueue.main.async {
            MainActor.assumeIsolated { if let focus { PushService.shared.pendingFocus = focus } }
            completionHandler()
        }
    }
}

/// Where a plan alert points: the machine, the chat (profile + session), the plan and the step.
struct PlanFocus: Equatable {
    let id = UUID()
    var machineID: UUID?
    var profile: String
    var session: String
    var plan: String
    var path: String
    var step: String
    /// Tapped the "Approve" action: approve the step once the plan is on screen.
    var approve: Bool

    init?(userInfo: [AnyHashable: Any], approve: Bool) {
        guard let h = userInfo["hermes"] as? [String: Any], let plan = h["plan"] as? String, !plan.isEmpty else { return nil }
        machineID = (h["machine"] as? String).flatMap(UUID.init(uuidString:))
        profile = h["profile"] as? String ?? ""
        session = h["session"] as? String ?? ""
        self.plan = plan
        path = h["path"] as? String ?? ""
        step = h["step"] as? String ?? ""
        self.approve = approve && !step.isEmpty
    }

    /// The chat to open: the plan's own side chat when it was started in one, else the bot's Bot Chat.
    @MainActor func route(in store: AppStore) -> ChatRoute? {
        let machine = machineID.flatMap { store.machine($0) } ?? store.machines.first(where: \.isConnected) ?? store.machines.first
        guard let machine else { return nil }
        guard let bot = machine.bot(named: profile) ?? machine.bots.first(where: \.isDefault) ?? machine.bots.first else { return nil }
        if session.isEmpty || session == bot.canonicalSessionID || session == bot.canonicalResolvedID { return .bot(bot) }
        return .side(bot, sessionID: session, title: "Chat")
    }

    /// The pinned path this focus means in a chat's panel (same file, or same <slug>.md).
    func matches(_ artifactPath: String) -> Bool {
        artifactPath == path || (artifactPath as NSString).lastPathComponent == plan + ".md"
    }
}

/// UIKit hooks SwiftUI doesn't have: the APNs token callbacks.
final class PushAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        MainActor.assumeIsolated { PushService.shared.bootstrap() }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { PushService.shared.didRegister(deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        MainActor.assumeIsolated { PushService.shared.didFail(error) }
    }
}

/// Settings ▸ Notifications: the switch, plus the way back when iOS has notifications turned off.
struct NotificationsSection: View {
    @State private var push = PushService.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Section {
            Toggle("Plan alerts", isOn: Binding(
                get: { push.isOn },
                set: { on in Task { await push.setEnabled(on) } }))
                .tint(Theme.success)
                .disabled(push.status == .denied)
            if push.status == .denied {
                Text("Notifications are off for this app in iOS Settings.")
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
                Button("Open iOS Settings") { PushService.openSystemSettings() }
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text(footer)
        }
        .task { await push.refresh() }
        .onChange(of: scenePhase) { _, p in if p == .active { Task { await push.refresh() } } }
    }

    private var footer: String {
        if push.isOn, push.token == nil, let e = push.lastError { return "Couldn't register for alerts: \(e)" }
        return "A push when a plan needs your approval or is stuck, and when it finishes. Tap it to jump to the chat running the plan. Off: alerts go to Telegram."
    }
}
