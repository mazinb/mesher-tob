import Foundation

/// Tiny status payload the watch app publishes for its WidgetKit complication.
/// Compiled into BOTH the watch app (writer) and the widget extension (reader);
/// rides in the shared app-group defaults, falling back to standard defaults when
/// the group isn't available so a missing entitlement degrades to the placeholder,
/// never to a crash.
struct WatchWidgetSnapshot: Codable, Equatable {
    var status: String   // one word: rec / thinking / ready / offline
    var detail: String   // one short human line under the status
    var updatedAt: Date

    static let suiteName = "group.com.getzoro.localagent.watch"
    static let storeKey = "hermesWatchWidgetSnapshot"

    static var defaults: UserDefaults {
        UserDefaults(suiteName: suiteName) ?? .standard
    }

    /// Fallback entry the provider shows before the app ever published.
    static let placeholder = WatchWidgetSnapshot(
        status: "ready",
        detail: "Open Hermes on the watch.",
        updatedAt: Date()
    )

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        Self.defaults.set(data, forKey: Self.storeKey)
    }

    static func load() -> WatchWidgetSnapshot {
        guard let data = defaults.data(forKey: storeKey),
              let snap = try? JSONDecoder().decode(WatchWidgetSnapshot.self, from: data) else {
            return placeholder
        }
        return snap
    }
}
