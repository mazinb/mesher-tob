import SwiftUI
import WatchConnectivity
import UserNotifications
import WatchKit

@main
struct HermesWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchPush.self) private var pushDelegate

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

/// watchOS remote-notification registration (watch-companion S5). The DIRECT watch
/// delivery leg rides the same APNs machinery as the phone: the token comes back to
/// this delegate, rides the watch→phone relay as a `pushToken` message, and the
/// phone's PushService files it in the engine's plans/devices.json as its own topic
/// entry — no second push backend anywhere.
///
/// Graceful by design: on a build whose provisioning lacks the push entitlement the
/// failure delegate simply records it and the watch keeps working off mirrored
/// iPhone notifications plus the glance relay. The push-capable profile/capability
/// wiring itself lands with the TestFlight lane (S6) — simulator builds don't
/// exercise device tokens at all.
final class WatchPush: NSObject, WKApplicationDelegate, ObservableObject {
    static private(set) var lastError: String?
    static private(set) var hasToken = false

    override init() {
        super.init()
        Self.register()
    }

    /// Notification permission first — WatchKit gates remote registration on it —
    /// then the registration call itself.
    static func register() {
        Task {
            _ = try? await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            WKExtension.shared().registerForRemoteNotifications()
        }
    }

    func didRegisterForRemoteNotifications(withDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Self.hasToken = true
        Self.lastError = nil
        // The WCSession delegate is WatchStore's link; sending from here is fine —
        // only delegate callbacks are single-owner, outbound sends are not.
        let msg = WatchRelayMessage(kind: .pushToken, text: hex)
        guard WCSession.isSupported(),
              let data = try? JSONEncoder().encode(msg),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let session = WCSession.default
        if session.activationState == .activated, session.isReachable {
            session.sendMessage(dict, replyHandler: nil, errorHandler: nil)
        } else {
            session.transferUserInfo(dict)
        }
    }

    func didFailToRegisterForRemoteNotificationsWithError(_ error: Error) {
        Self.lastError = error.localizedDescription
    }
}
