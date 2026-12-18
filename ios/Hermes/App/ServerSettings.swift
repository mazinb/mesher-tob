import Foundation
import Security

/// A Hermes machine the app knows about: one gateway / Webapp.
struct SavedMachine: Codable, Identifiable, Hashable {
    let id: UUID
    var label: String
    var url: URL
}

/// Saved machines (UserDefaults) and each one's sign-in tokens (Keychain).
enum ServerSettings {
    static var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    }
    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    }
    private static let machinesKey = "hermes.machines.v1"
    private static let service = "app.hermes.ios"

    static var machines: [SavedMachine] {
        get {
            if let d = UserDefaults.standard.data(forKey: machinesKey),
               let list = try? JSONDecoder().decode([SavedMachine].self, from: d) {
                return list
            }
            return migrateSingleServer()
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: machinesKey)
        }
    }

    static func permits(_ machine: SavedMachine) -> Bool {
        if machine.url.scheme?.lowercased() == "https" { return true }
        return machine.url.scheme?.lowercased() == "http" &&
            UserDefaults.standard.string(forKey: "httpConsent." + machine.id.uuidString) == machine.url.absoluteString
    }

    static func rememberConsent(_ machine: SavedMachine) {
        if machine.url.scheme?.lowercased() == "http" {
            UserDefaults.standard.set(machine.url.absoluteString, forKey: "httpConsent." + machine.id.uuidString)
        }
    }

    static func tokens(for id: UUID) -> AuthTokens? {
        guard let d = keychainData("tokens-\(id.uuidString)") else { return nil }
        let tokens = try? JSONDecoder().decode(AuthTokens.self, from: d)
        if tokens != nil { setKeychainData("tokens-\(id.uuidString)", d) }
        return tokens
    }

    static func setTokens(_ t: AuthTokens?, for id: UUID) {
        if t == nil { UserDefaults.standard.removeObject(forKey: "httpConsent." + id.uuidString) }
        setKeychainData("tokens-\(id.uuidString)", t.flatMap { try? JSONEncoder().encode($0) })
    }

    /// Version 2 kept one server under `hermes.webappURL` + Keychain `tokens`.
    private static func migrateSingleServer() -> [SavedMachine] {
        guard let s = UserDefaults.standard.string(forKey: "hermes.webappURL"), let url = URL(string: s) else { return [] }
        let m = SavedMachine(id: UUID(), label: defaultLabel(for: url), url: url)
        if let d = keychainData("tokens") {
            setKeychainData("tokens-\(m.id.uuidString)", d)
            setKeychainData("tokens", nil)
        }
        UserDefaults.standard.removeObject(forKey: "hermes.webappURL")
        machines = [m]
        return [m]
    }

    static func defaultLabel(for url: URL) -> String {
        guard let host = url.host() else { return "Hermes" }
        if host.hasSuffix(".ts.net") { return host.split(separator: ".").first.map { String($0).capitalized } ?? host }
        return host
    }

    /// Accepts "192.168.1.5:9120", "mac.tailnet.ts.net", or a full URL.
    /// A bare host defaults to the Webapp's port, 9120; a Tailscale name to HTTPS.
    static func normalize(_ input: String) -> URL? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let hadScheme = s.contains("://")
        if !hadScheme { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard var comps = URLComponents(string: s), let host = comps.host, !host.isEmpty else { return nil }
        guard let scheme = comps.scheme?.lowercased(), ["http", "https"].contains(scheme),
              comps.user == nil, comps.password == nil, comps.query == nil, comps.fragment == nil else { return nil }
        comps.scheme = scheme
        if !hadScheme && !host.lowercased().hasSuffix(".ts.net") && comps.port == nil { comps.port = 9120 }
        return comps.url
    }

    static func relayKey(_ id: String) -> String? {
        keychainData("relay." + id).flatMap { String(data: $0, encoding: .utf8) }
    }
    static func saveRelayKey(_ id: String, value: String?) {
        setKeychainData("relay." + id, value?.data(using: .utf8))
    }

    private static func keychainData(_ account: String) -> Data? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    private static func setKeychainData(_ account: String, _ data: Data?) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        guard let data else { SecItemDelete(base as CFDictionary); return }
        let changes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        guard SecItemUpdate(base as CFDictionary, changes as CFDictionary) == errSecItemNotFound else { return }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}
