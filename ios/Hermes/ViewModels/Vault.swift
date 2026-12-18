import Foundation
import LocalAuthentication

// The Hermes credential vault (`agent/vault_store.py`, `tui_gateway/methods_vault.py`): encrypted on the
// machine and model-blind. Each bot (profile) has its own. Listings carry metadata only: passwords, card
// numbers and CVCs never come back to the phone. Secrets go one way, inside `vault.add`.

struct VaultItem: Identifiable, Hashable {
    let id: String
    let kind: String            // login | payment | address
    let label: String
    let origin: String?
    let identifier: String?
    let backend: String         // "local" (Hermes vault) or a password manager
    let hasOTP: Bool
    let created: Date?

    var isLocal: Bool { backend == "local" }
}

struct VaultSource: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let displayName: String
    let enabled: Bool
    let needsUnlock: Bool
    let unlocked: Bool
    let installed: Bool
}

enum VaultKind: String, CaseIterable, Identifiable {
    case login, payment, address
    var id: String { rawValue }
    var title: String {
        switch self {
        case .login: return "Logins"
        case .payment: return "Cards"
        case .address: return "Addresses"
        }
    }
    var singular: String {
        switch self {
        case .login: return "Login"
        case .payment: return "Card"
        case .address: return "Address"
        }
    }
    var icon: String {
        switch self {
        case .login: return "key.fill"
        case .payment: return "creditcard.fill"
        case .address: return "house.fill"
        }
    }
}

extension Machine {
    func vaultItems(bot: Bot) async throws -> [VaultItem] {
        let res = try await gateway.request("vault.list", ["profile": bot.name])
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return (res["items"]?.array ?? []).compactMap { i in
            guard let id = i["id"]?.string else { return nil }
            let created = i["created_at"]?.string
            return VaultItem(id: id, kind: i["kind"]?.string ?? "login", label: i["label"]?.string ?? "Item",
                             origin: i["origin"]?.string, identifier: i["identifier"]?.string,
                             backend: i["backend"]?.string ?? "local", hasOTP: i["has_otp"]?.bool ?? false,
                             created: created.flatMap { iso.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) })
        }
    }

    func vaultSources(bot: Bot) async throws -> [VaultSource] {
        let res = try await gateway.request("vault.sources", ["profile": bot.name])
        return (res["sources"]?.array ?? []).compactMap { s in
            guard let n = s["name"]?.string else { return nil }
            return VaultSource(name: n, displayName: s["display_name"]?.string ?? n, enabled: s["enabled"]?.bool ?? false,
                               needsUnlock: s["needs_unlock"]?.bool ?? false, unlocked: s["unlocked"]?.bool ?? false,
                               installed: s["installed"]?.bool ?? false)
        }
    }

    func vaultSetSource(_ name: String, enabled: Bool, bot: Bot) async throws {
        try await gateway.request("vault.source.set", ["name": name, "enabled": enabled, "profile": bot.name])
    }

    func vaultUnlock(_ name: String, password: String, bot: Bot) async throws {
        try await gateway.request("vault.unlock", ["name": name, "password": password, "profile": bot.name], timeout: 60)
    }

    func vaultLock(_ name: String, bot: Bot) async throws {
        try await gateway.request("vault.lock", ["name": name, "profile": bot.name])
    }

    /// Saves an item. `secret` goes straight into the encrypted store; the reply is just its id.
    func vaultAdd(kind: VaultKind, label: String, origin: String?, secret: [String: String], bot: Bot) async throws {
        var params: [String: Any] = ["kind": kind.rawValue, "label": label, "secret": secret, "profile": bot.name]
        if let origin, !origin.isEmpty { params["origin"] = origin }
        try await gateway.request("vault.add", params)
    }

    func vaultRemove(_ item: VaultItem, bot: Bot) async throws {
        try await gateway.request("vault.remove", ["id": item.id, "profile": bot.name])
    }
}

/// Face ID / Touch ID, falling back to the device passcode.
enum DeviceAuth {
    static func authenticate(_ reason: String) async -> Bool {
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "Use Passcode"
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            return false
        }
        return (try? await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }

    static var biometryName: String {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "your passcode"
        }
    }
}
