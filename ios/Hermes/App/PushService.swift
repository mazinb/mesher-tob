import Foundation
import SwiftUI
import UIKit
import UserNotifications

/// Direct APNs push for plan alerts (needs-approval, blocked, finished):
/// registers via PushDelegate/PushRouter (Alerts.swift) and writes the phone's device token into
/// <default home>/plans/devices.json on each connected machine via /api/fs/write-text so plan.py notify
/// pushes straight to APNs without needing a separate relay server.
@MainActor
@Observable
final class PushService {
    static let shared = PushService()

    nonisolated static let approveCategory = "PLAN_APPROVE"
    nonisolated static let approveAction = "PLAN_APPROVE_NOW"

    private(set) var status: UNAuthorizationStatus = .notDetermined
    private(set) var enabled: Bool = UserDefaults.standard.object(forKey: "push.enabled") as? Bool ?? true
    private(set) var token: String? = UserDefaults.standard.string(forKey: "push.token")
    private(set) var lastError: String?
    var pendingFocus: PlanFocus?
    var pendingPrompt: ChatPromptFocus?

    var isOn: Bool { enabled && (status == .authorized || status == .provisional || status == .ephemeral) }

    static var apnsEnvironment: String {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }

    func refresh() async {
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        if isOn { UIApplication.shared.registerForRemoteNotifications() }
    }

    func setEnabled(_ on: Bool) async {
        enabled = on
        UserDefaults.standard.set(on, forKey: "push.enabled")
        if on {
            if status == .notDetermined { await requestPermission() } else { await refresh() }
        }
        await uploadAll(force: true)
    }

    @discardableResult
    func requestPermission() async -> Bool {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])) ?? false
        await refresh()
        return granted
    }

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
    }

    func uploadAll(force: Bool = false) async {
        if let token {
            for m in AppStore.shared.machines where m.isConnected {
                let key = "push.uploaded.\(m.id.uuidString)"
                let stamp = "\(token)|\(isOn)|\(Self.apnsEnvironment)"
                if !force, UserDefaults.standard.string(forKey: key) == stamp { continue }
                do {
                    try await register(on: m, token: token)
                    UserDefaults.standard.set(stamp, forKey: key)
                } catch {
                    _ = error
                }
            }
        }
        await uploadWatchToken()
    }

    private func register(on m: Machine, token: String, bundle: String? = nil, name: String? = nil) async throws {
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
                     "bundle": bundle ?? Bundle.main.bundleIdentifier ?? "",
                     "env": Self.apnsEnvironment,
                     "machine": m.id.uuidString,
                     "name": name ?? UIDevice.current.name,
                     "enabled": isOn,
                     "updated": iso])
        let data = try JSONSerialization.data(withJSONObject: ["devices": list], options: [.prettyPrinted, .sortedKeys])
        try await m.writeText(path: path, text: String(decoding: data, as: UTF8.self) + "\n", profile: bot.name)
    }

    // MARK: watch push token (companion relay, watch-companion S5)

    /// The watch target's bundle id — the APNs topic for direct watch delivery.
    static let watchBundle = "com.getzoro.localagent.watchkitapp"

    private(set) var watchToken: String? = UserDefaults.standard.string(forKey: "push.watchToken")

    /// WatchRelayHub hands the watch's APNs token here; it lands in the same
    /// devices.json the engine's push_notify reads, as its own topic entry.
    func relayWatchToken(_ hex: String) {
        let changed = hex != watchToken
        watchToken = hex
        UserDefaults.standard.set(hex, forKey: "push.watchToken")
        guard changed else { return }
        Task { await uploadWatchToken() }
    }

    private func uploadWatchToken() async {
        guard let watchToken, isOn else { return }
        for m in AppStore.shared.machines where m.isConnected {
            let key = "push.watchUploaded.\(m.id.uuidString)"
            let stamp = "\(watchToken)|\(isOn)|\(Self.apnsEnvironment)"
            if UserDefaults.standard.string(forKey: key) == stamp { continue }
            do {
                try await register(on: m, token: watchToken, bundle: Self.watchBundle, name: "Watch")
                UserDefaults.standard.set(stamp, forKey: key)
            } catch {
                _ = error
            }
        }
    }
}

struct PlanFocus: Equatable {
    let id = UUID()
    var machineID: UUID?
    var profile: String
    var session: String
    var plan: String
    var path: String
    var step: String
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

    @MainActor func route(in store: AppStore) -> ChatRoute? {
        let machine = machineID.flatMap { store.machine($0) } ?? store.machines.first(where: \.isConnected) ?? store.machines.first
        guard let machine else { return nil }
        guard let bot = machine.bot(named: profile) ?? machine.bots.first(where: \.isDefault) ?? machine.bots.first else { return nil }
        if session.isEmpty || session == bot.canonicalSessionID || session == bot.canonicalResolvedID { return .bot(bot) }
        return .side(bot, sessionID: session, title: "Chat")
    }

    func matches(_ artifactPath: String) -> Bool {
        artifactPath == path || (artifactPath as NSString).lastPathComponent == plan + ".md"
    }
}


struct ChatPromptFocus: Equatable {
    let id = UUID()
    var machineID: UUID?
    var profile: String
    var title: String
    var prompt: String
    var autoSend: Bool
    var captureID: String

    init?(userInfo: [AnyHashable: Any]) {
        guard let h = userInfo["hermes"] as? [String: Any],
              (h["kind"] as? String) == "chat_prompt",
              let prompt = h["prompt"] as? String, !prompt.isEmpty else { return nil }
        machineID = (h["machine"] as? String).flatMap(UUID.init(uuidString:))
        profile = h["profile"] as? String ?? ""
        title = h["title"] as? String ?? ""
        self.prompt = prompt
        autoSend = (h["auto_send"] as? Bool) ?? true
        captureID = h["capture_id"] as? String ?? ""
    }

    @MainActor func targetBot(in store: AppStore) -> Bot? {
        let machine = machineID.flatMap { store.machine($0) }
            ?? store.machines.first(where: \.isConnected)
            ?? store.machines.first
        guard let machine else { return nil }
        return machine.bot(named: profile)
            ?? machine.bots.first(where: \.isDefault)
            ?? machine.bots.first
    }
}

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
                Button("Open iOS Settings") { PushService.openSystemSettings() }
            }
        } header: {
            Text("Notifications")
        } footer: {
            if push.isOn, push.token == nil, let e = push.lastError { Text("Couldn't register: \(e)") }
        }
        .task { await push.refresh() }
        .onChange(of: scenePhase) { _, p in if p == .active { Task { await push.refresh() } } }
    }
}
