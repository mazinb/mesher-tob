import Foundation
import SwiftUI
import Observation

/// One Hermes machine (gateway + Webapp) with its own sign-in, socket,
/// bots and group chats. Machines fail and reconnect independently.
struct SideChatInfo: Identifiable, Hashable { let id: String; let title: String; let preview: String; let date: Date }
struct SkillInfo: Identifiable, Hashable { var id: String { name }; let name: String; let description: String; var enabled: Bool }
struct ChatListItem: Identifiable, Hashable {
    var id: String { bot.id + "/" + sessionID }
    let sessionID: String
    let title: String
    let preview: String
    let date: Date
    let bot: Bot
}
struct PetInfo: Identifiable, Hashable { var id: String { slug }; let slug: String; let name: String; let installed: Bool }

@MainActor
@Observable
final class Machine: Identifiable {
    enum Status: Equatable { case signedOut, connecting, connected, failed(String) }

    let id: UUID
    var label: String
    var url: URL
    private(set) var tokens: AuthTokens?
    /// The live connection state. The UI reads `shownStatus` instead.
    var status: Status = .signedOut { didSet { updateShownStatus() } }
    /// What the UI shows. A drop that reconnects within `statusGrace` never reaches it, so a blink of
    /// the socket (Wi-Fi handover, the app waking, a gateway restart) doesn't flash yellow or red.
    private(set) var shownStatus: Status = .signedOut
    /// Whether the UI should treat the machine as online (green dot, rows listed, no banner).
    var isShownConnected: Bool { shownStatus == .connected }
    @ObservationIgnored private var shownStatusTask: Task<Void, Never>?
    static let statusGrace: Duration = .seconds(6)

    let gateway = GatewayClient()
    var bots: [Bot] = []
    var rooms: [Room] = []
    var alerts: MachineAlerts
    var attention: [AttentionItem] = []
    var attentionError: String?
    var attentionErrorID: UUID?
    var sending: Set<UUID> = []
    var checkingApprovals = false
    var favorites: Set<String> = []
    var hiddenBots: Set<String> = []
    /// Last good chat list per bot name. Kept through reconnects and failed fetches, so the
    /// Chats tab never empties just because the socket blinked.
    var chatCache: [String: [ChatListItem]] = [:]
    @ObservationIgnored private var profileRows: [JSONValue] = []
    var avatars: [String: UIImage] = [:]
    var isLoading = false

    /// Set by AppStore: forwards this machine's events to whatever chat is open.
    @ObservationIgnored var onEvent: ((Machine, GatewayClient.Event) -> Void)?
    @ObservationIgnored var onServerRequest: ((Machine, GatewayClient.ServerRequest) -> Void)?
    /// Fired after every successful (re)connect, so open chats re-subscribe.
    @ObservationIgnored var onConnected: ((Machine) -> Void)?

    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var avatarRequests: Set<String> = []
    @ObservationIgnored private let fileCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>(); c.totalCostLimit = 60 * 1024 * 1024; return c
    }()
    @ObservationIgnored private var reconnectDelay: Double = 2

    init(saved: SavedMachine) {
        id = saved.id
        let localID = UserDefaults.standard.string(forKey: "cache." + saved.id.uuidString)
            .flatMap { UUID(uuidString: $0) } ?? saved.id
        cacheID = localID
        alerts = MachineAlerts(localID)
        label = saved.label
        url = saved.url
        tokens = ServerSettings.permits(saved) ? ServerSettings.tokens(for: saved.id) : nil
        if tokens != nil { status = .connecting; shownStatus = .connecting }
        favorites = Set(UserDefaults.standard.stringArray(forKey: "pins." + cacheID.uuidString) ?? [])
        hiddenBots = Set(UserDefaults.standard.stringArray(forKey: "hidden." + cacheID.uuidString) ?? [])
        if isSignedIn { restoreCache() } else { deleteCache() }

        gateway.onEvent = { [weak self] e in
            guard let self else { return }
            if e.type == "groups.changed" { Task { await self.loadRooms() } }
            self.onEvent?(self, e)
        }
        gateway.onServerRequest = { [weak self] r in
            guard let self else { return }
            self.onServerRequest?(self, r)
        }
        gateway.onState = { [weak self] state in
            guard let self, case .closed(let reason) = state else { return }
            self.attention = []
            self.alerts.disconnected()
            guard self.status == .connected else { return }
            if reason == "auth" && !self.connecting { Task { await self.connect() } } else { self.scheduleReconnect() }
        }
    }

    var saved: SavedMachine { SavedMachine(id: id, label: label, url: url) }
    var isSignedIn: Bool { tokens != nil }
    var isConnected: Bool { status == .connected }

    // MARK: Sign-in

    func signIn() async throws {
        let t = try await NativeSignIn().signIn(baseURL: url)
        try await adopt(t)
    }

    func useAccessToken(_ token: String) async throws {
        try await adopt(AuthTokens(accessToken: token))
    }

    @ObservationIgnored private var connecting = false
    @ObservationIgnored private var sessionEpoch = 0
    @ObservationIgnored private var refreshTask: Task<AuthTokens?, Never>?

    private func invalidateSession() {
        sessionEpoch += 1
        refreshTask?.cancel()
        refreshTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func renewed(_ old: AuthTokens, epoch: Int) async -> AuthTokens? {
        guard sessionEpoch == epoch, let current = tokens else { return nil }
        if current != old { return current }
        guard old.refreshToken != nil else { return nil }
        if let refreshTask { return await refreshTask.value }
        let task = Task<AuthTokens?, Never> { [self] in
            defer { if sessionEpoch == epoch { refreshTask = nil } }
            guard let fresh = try? await NativeSignIn.refresh(baseURL: url, tokens: old),
                  sessionEpoch == epoch, tokens == old else { return nil }
            tokens = fresh
            ServerSettings.setTokens(fresh, for: id)
            return fresh
        }
        refreshTask = task
        return await task.value
    }

    private func adopt(_ t: AuthTokens) async throws {
        if isSignedIn { signOut() } else { invalidateSession() }
        let epoch = sessionEpoch
        connecting = true
        defer { if epoch == sessionEpoch { connecting = false } }
        tokens = t
        status = .connecting
        do {
            try await gateway.connect(baseURL: url, accessToken: t.accessToken)
        } catch {
            guard epoch == sessionEpoch else { throw CancellationError() }
            status = .failed(error.localizedDescription)
            throw error
        }
        guard epoch == sessionEpoch else { throw CancellationError() }
        ServerSettings.setTokens(t, for: id)
        ServerSettings.rememberConsent(saved)
        status = .connected
        reconnectDelay = 2
        await refresh()
        guard epoch == sessionEpoch, gateway.state == .ready else { throw CancellationError() }
        startPolling()
        onConnected?(self)
    }

    @ObservationIgnored var onSignOut: ((Machine) -> Void)?

    func signOut() {
        invalidateSession()
        connecting = false
        status = .signedOut
        pollTask?.cancel(); pollTask = nil
        gateway.disconnect(reason: "signed out")
        ServerSettings.setTokens(nil, for: id)
        tokens = nil
        onSignOut?(self)
        rooms = []; avatars = [:]; avatarRequests.removeAll()
        try? FileManager.default.removeItem(at: Self.avatarCacheDir)
        fileCache.removeAllObjects()
        deleteCache()
        attention = []; attentionError = nil
        favorites = []; hiddenBots = []; saveRoster()
        alerts.erase()
        cacheID = UUID()
        alerts = MachineAlerts(cacheID)
        UserDefaults.standard.set(cacheID.uuidString, forKey: "cache." + id.uuidString)
        status = .signedOut
    }

    // MARK: Connection

    func connect() async {
        guard !connecting else { return }
        guard var t = tokens else { status = .signedOut; return }
        let epoch = sessionEpoch
        connecting = true
        defer { if epoch == sessionEpoch { connecting = false } }
        reconnectTask?.cancel()
        reconnectTask = nil
        status = .connecting
        if t.isExpiringSoon { t = await renewed(t, epoch: epoch) ?? t }
        guard epoch == sessionEpoch else { return }
        // Dead-token preflight: the dashboard refuses a dead session token at
        // the /api/ws upgrade with HTTP 401, but URLSessionWebSocketTask
        // surfaces that as a generic transport error — so the socket failure
        // never reads as auth, and scheduleReconnect() retries a dead token
        // forever (the ~60s loop seen Dec 19-22). A cheap authenticated GET
        // tells us up front: 401 means the sign-in is gone — say so once and
        // stop retrying. Any other outcome (200, 404, network error) proceeds
        // to the socket exactly as before.
        if let (_, code) = try? await http(URLRequest(url: url.appendingPathComponent("api/auth/me"))),
           code == 401 {
            status = .failed("Sign-in expired. Sign in to \(label) again.")
            return
        }
        guard epoch == sessionEpoch else { return }
        do {
            do {
                try await gateway.connect(baseURL: url, accessToken: t.accessToken)
            } catch let e as GatewayClient.RPCError where e.isAuth {
                let next = await renewed(t, epoch: epoch)
                guard epoch == sessionEpoch else { return }
                guard let next else {
                    status = .failed("Sign-in expired. Sign in to \(label) again.")
                    return
                }
                try await gateway.connect(baseURL: url, accessToken: next.accessToken)
            }
        } catch {
            guard epoch == sessionEpoch else { return }
            status = .failed(error.localizedDescription)
            scheduleReconnect()
            return
        }
        guard epoch == sessionEpoch else { return }
        status = .connected
        reconnectDelay = 2
        await refresh()
        guard epoch == sessionEpoch, gateway.state == .ready else { return }
        startPolling()
        onConnected?(self)
    }

    func scheduleReconnect() {
        guard reconnectTask == nil, isSignedIn else { return }
        if status == .connected { status = .connecting }
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 60)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            if self.connecting { self.scheduleReconnect() } else { await self.connect() }
        }
    }

    private func updateShownStatus() {
        switch status {
        case .connected, .signedOut:
            // Good news and explicit sign-outs show at once.
            shownStatusTask?.cancel(); shownStatusTask = nil
            shownStatus = status
        case .connecting, .failed:
            guard shownStatus == .connected else { shownStatus = status; return }
            // Was online: hold the green dot for a moment and only show the drop if it lasts.
            guard shownStatusTask == nil else { return }
            shownStatusTask = Task { [weak self] in
                try? await Task.sleep(for: Self.statusGrace)
                guard let self, !Task.isCancelled else { return }
                self.shownStatusTask = nil
                self.shownStatus = self.status
            }
        }
    }

    func networkChanged() async {
        guard !connecting, isSignedIn else { return }
        let epoch = sessionEpoch
        if isConnected, (try? await gateway.request("ping", [:], timeout: 5)) != nil { return }
        if epoch == sessionEpoch { await connect() }
    }

    func wake() async {
        guard isSignedIn else { return }
        if gateway.state != .ready { reconnectDelay = 2; await connect() } else { await refresh() }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, self.isConnected else { continue }
                await self.loadBots()
            }
        }
    }

    func refresh() async {
        async let b: Void = loadBots()
        async let r: Void = loadRooms()
        _ = await (b, r)
    }

    // MARK: Roster

    func loadBots() async {
        let epoch = sessionEpoch
        guard gateway.state == .ready else { return }
        isLoading = bots.isEmpty
        defer { isLoading = false }
        guard let res = try? await gateway.request("profiles.list", ["include_sessions": true]) else { return }
        guard epoch == sessionEpoch, isSignedIn else { return }
        profileRows = res["profiles"]?.array ?? []
        saveCache()
        bots = (res["profiles"]?.array ?? []).compactMap { Bot(row: $0, machineID: id) }.sorted { a, b in
            if a.isDefault != b.isDefault { return a.isDefault }
            return (a.lastActive ?? .distantPast) > (b.lastActive ?? .distantPast)
        }
        for b in bots {
            // Seed the face from disk first: the pet stays put across a
            // relaunch and a dead gateway. loadAvatar still refreshes from
            // the gateway when it can; a failed fetch leaves the cached
            // face alone, and a forced refresh rewrites both.
            if avatars[b.name] == nil,
               let data = Self.cachedAvatarPNG(for: b.name),
               let img = UIImage(data: data) {
                avatars[b.name] = img
            }
            loadAvatar(b)
        }
    }

    func bot(named name: String) -> Bot? { bots.first { $0.name == name } }

    /// Where a resolved face (uploaded portrait or pet thumb) is kept on disk,
    /// so the face survives a relaunch and a dead gateway: the roster the watch
    /// gets, and the phone's own BotAvatar, read from here before any network
    /// round-trip. Same image the app already shows — only durable.
    static var avatarCacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("bot-avatars", isDirectory: true)
    }

    static func avatarFileName(_ name: String) -> String {
        // Bot names come from the server; keep them out of the path.
        let safe = name.map { ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "-" }
        return String(safe) + ".png"
    }

    static func cachedAvatarPNG(for name: String) -> Data? {
        try? Data(contentsOf: avatarCacheDir.appendingPathComponent(avatarFileName(name)))
    }

    private func cacheAvatar(_ img: UIImage, for name: String) {
        guard let data = img.pngData() else { return }
        try? FileManager.default.createDirectory(at: Self.avatarCacheDir, withIntermediateDirectories: true)
        try? data.write(to: Self.avatarCacheDir.appendingPathComponent(Self.avatarFileName(name)), options: .atomic)
    }

    private func dropCachedAvatar(for name: String) {
        try? FileManager.default.removeItem(at: Self.avatarCacheDir.appendingPathComponent(Self.avatarFileName(name)))
    }

    /// Uploaded / generated portrait first, then the bot's pet, else the blob face.
    func loadAvatar(_ bot: Bot, force: Bool = false) {
        let epoch = sessionEpoch
        guard force || !avatarRequests.contains(bot.name) else { return }
        avatarRequests.insert(bot.name)
        Task {
            // Release the in-flight guard when this attempt finishes so a
            // later trigger (re-sign-in, reconnect) can retry a failed fetch
            // instead of the face staying a blob forever.
            defer { avatarRequests.remove(bot.name) }
            if bot.hasAvatar,
               let res = try? await gateway.request("profiles.get_asset", ["name": bot.name, "asset": "avatar"]),
               res["found"]?.bool == true, let img = Self.image(fromDataURL: res["data"]?.string) {
                guard epoch == sessionEpoch, isSignedIn else { return }
                avatars[bot.name] = img
                cacheAvatar(img, for: bot.name)
                WatchRelayHub.shared.refreshGlance()
                return
            }
            if let info = try? await gateway.request("pet.info", ["profile": bot.name]),
               info["enabled"]?.bool == true, let slug = info["slug"]?.string, !slug.isEmpty,
               let thumb = try? await gateway.request("pet.thumb", ["slug": slug, "profile": bot.name]),
               let img = Self.image(fromDataURL: thumb["dataUri"]?.string) {
                guard epoch == sessionEpoch, isSignedIn else { return }
                avatars[bot.name] = img
                cacheAvatar(img, for: bot.name)
                WatchRelayHub.shared.refreshGlance()
                return
            }
            guard epoch == sessionEpoch, isSignedIn else { return }
            if force { avatars[bot.name] = nil; dropCachedAvatar(for: bot.name) }
        }
    }

    static func image(fromDataURL s: String?) -> UIImage? {
        guard let s, let comma = s.firstIndex(of: ",") else { return nil }
        return Data(base64Encoded: String(s[s.index(after: comma)...])).flatMap(UIImage.init(data:))
    }

    // MARK: Group chats

    func loadRooms() async {
        let epoch = sessionEpoch
        guard gateway.state == .ready,
              let res = try? await gateway.request("groups.list", ["limit": 50]) else { return }
        guard epoch == sessionEpoch, isSignedIn else { return }
        rooms = (res["rooms"]?.array ?? []).compactMap { Room(json: $0, machineID: id) }
    }

    func createRoom(name: String, members: [Bot]) async throws -> Room {
        let roster: [[String: Any]] = members.map {
            ["member_id": $0.name, "profile": $0.name, "handle": $0.name,
             "display_name": $0.displayName, "target": ["kind": "local", "profile": $0.name]]
        }
        let res = try await gateway.request("groups.create", [
            "room_id": UUID().uuidString.lowercased(), "name": name, "members": roster,
        ])
        guard let room = res["room"].flatMap({ Room(json: $0, machineID: id) }) else {
            throw GatewayClient.RPCError(code: -1, message: "Hermes didn't create the group")
        }
        await loadRooms()
        return room
    }

    // MARK: Side chats

    func sideChats(for bot: Bot) async throws -> [SideChatInfo] {
        let res = try await gateway.request("session.list", ["profile": bot.name, "limit": 200])
        return (res["sessions"]?.array ?? []).compactMap { s in
            guard let sid = s["id"]?.string, s["title"]?.string != BotChat.canonicalTitle else { return nil }
            let rid = s["resolved_id"]?.string ?? sid
            return SideChatInfo(id: rid, title: s["title"]?.string ?? "Untitled", preview: s["preview"]?.string ?? "",
                                date: Date(timeIntervalSince1970: s["started_at"]?.double ?? 0))
        }
    }

    /// Every bot's ordinary chats on this machine (Bot Chats excluded), newest first.
    /// A bot whose listing fails keeps its last good rows instead of vanishing.
    var cachedChats: [ChatListItem] {
        chatCache.values.flatMap { $0 }.sorted { $0.date > $1.date }
    }

    func refreshChats() async {
        let epoch = sessionEpoch
        guard gateway.state == .ready, !bots.isEmpty else { return }
        await withTaskGroup(of: (String, [ChatListItem]?).self) { group in
            for bot in bots {
                group.addTask { @MainActor in
                    guard let rows = try? await self.sideChats(for: bot) else { return (bot.name, nil) }
                    return (bot.name, rows.map {
                        ChatListItem(sessionID: $0.id, title: $0.title, preview: $0.preview, date: $0.date, bot: bot)
                    })
                }
            }
            for await (name, rows) in group {
                guard epoch == sessionEpoch, isSignedIn else { return }
                guard let rows else {
                    continue
                }
                // Merge, never shrink: chats the server didn't return this time (past its page,
                // hidden by another app…) stay until deletion or sign-out.
                let fresh = Set(rows.map(\.sessionID))
                chatCache[name] = (rows + (chatCache[name] ?? []).filter { !fresh.contains($0.sessionID) })
                    .sorted { $0.date > $1.date }
            }
        }
        saveCache()
    }

    /// The stored transcript as the Webapp reads it: `GET /api/sessions/{id}/messages`
    /// with `include_compacted=true`, so a long Bot Chat's earlier (compressed) history and
    /// every tool call and result come back, not just the live tail `session.resume` holds.
    /// Returns the rows (oldest first) and a cursor for the page before them, if any.
    func transcript(sessionID: String, bot: Bot, before cursor: String? = nil,
                    limit: Int = 200) async throws -> (rows: [JSONValue], earlier: String?) {
        var comps = URLComponents(url: url.appendingPathComponent("api/sessions/\(sessionID)/messages"),
                                  resolvingAgainstBaseURL: false)!
        var q: [URLQueryItem] = [
            .init(name: "profile", value: bot.name),
            .init(name: "limit", value: String(limit)),
            .init(name: "order", value: "latest"),
            .init(name: "include_compacted", value: "true"),
            .init(name: "inline_images", value: "false"),
            .init(name: "tool_preview_chars", value: "2048"),
        ]
        if let cursor { q.append(.init(name: "before_cursor", value: cursor)) }
        comps.queryItems = q
        let (data, code) = try await http(URLRequest(url: comps.url!))
        guard (200..<300).contains(code) else { throw httpError(data, code) }
        let j = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
        let more = j["pagination"]?["has_more"]?.bool ?? false
        return (j["messages"]?.array ?? [], more ? j["pagination"]?["next_cursor"]?.string : nil)
    }

    func deleteChat(_ item: ChatListItem) async throws {
        do {
            try await gateway.request("session.delete", ["session_id": item.sessionID, "profile": item.bot.name])
        } catch {
            // Already gone on the machine: just drop it from the list.
            guard error.localizedDescription.lowercased().contains("not found") else { throw error }
        }
        forgetChat(item)
    }

    /// Takes a chat off this phone's list (after deleting it, or if it no longer exists).
    func forgetChat(_ item: ChatListItem) {
        chatCache[item.bot.name]?.removeAll { $0.sessionID == item.sessionID }
        saveCache()
        ArtifactBook.forget(machineID: cacheID, key: ArtifactLogic.cacheKey(profile: item.bot.name, session: item.sessionID))
    }

    // MARK: On-device cache (bots + chat list), cleared on sign-out

    private struct CachedChat: Codable { let id: String; let title: String; let preview: String; let date: Date }
    private struct CacheFile: Codable { var profiles: [JSONValue]; var chats: [String: [CachedChat]] }

    // Build 10 used the machine ID. Rotate the storage key at account boundaries
    // so a late write from an old chat cannot be read by the next account.
    private(set) var cacheID: UUID

    private var cacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("machines", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(cacheID.uuidString).json")
    }

    private func restoreCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let file = try? JSONDecoder().decode(CacheFile.self, from: data) else { return }
        profileRows = file.profiles
        bots = file.profiles.compactMap { Bot(row: $0, machineID: id) }.map { var b = $0; b.isWorking = false; return b }
        for (name, rows) in file.chats {
            guard let bot = bots.first(where: { $0.name == name }) else { continue }
            chatCache[name] = rows.map { ChatListItem(sessionID: $0.id, title: $0.title, preview: $0.preview, date: $0.date, bot: bot) }
        }
    }

    private func saveCache() {
        guard isSignedIn else { return }
        let chats = chatCache.mapValues { $0.map { CachedChat(id: $0.sessionID, title: $0.title, preview: $0.preview, date: $0.date) } }
        guard let data = try? JSONEncoder().encode(CacheFile(profiles: profileRows, chats: chats)) else { return }
        var destination = cacheURL
        try? data.write(to: destination, options: [.atomic, .completeFileProtection])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? destination.setResourceValues(values)
    }

    func deleteCache() {
        try? FileManager.default.removeItem(at: cacheURL)
        ArtifactBook.forgetAll(machineID: cacheID)
        bots = []; chatCache = [:]; profileRows = []
    }

    // MARK: Routines

    func routines(for bot: Bot) async throws -> [Routine] {
        let res = try await gateway.request("cron.manage", ["action": "list", "include_disabled": true, "profile": bot.name])
        return (res["jobs"]?.array ?? []).compactMap(Routine.init(row:))
    }

    func setRoutine(_ r: Routine, enabled: Bool, bot: Bot) async throws {
        try await gateway.request("cron.manage", ["action": enabled ? "resume" : "pause", "name": r.id, "profile": bot.name])
    }

    func removeRoutine(_ r: Routine, bot: Bot) async throws {
        try await gateway.request("cron.manage", ["action": "remove", "name": r.id, "profile": bot.name])
    }

    func addRoutine(bot: Bot, name: String, schedule: String, prompt: String) async throws {
        try await gateway.request("cron.manage", ["action": "add", "name": name, "schedule": schedule,
                                                  "prompt": prompt, "profile": bot.name])
    }

    // MARK: Bot configuration (profiles.describe / profiles.configure)

    func describe(_ bot: Bot) async throws -> JSONValue {
        try await gateway.request("profiles.describe", ["name": bot.name, "profile": bot.name])
    }

    /// Returns a confirmation message when Hermes asks before switching to a costly model.
    @discardableResult
    func configure(_ bot: Bot, _ fields: [String: Any]) async throws -> String? {
        var params = fields
        params["name"] = bot.name
        let res = try await gateway.request("profiles.configure", params, timeout: 60)
        if res["confirm_required"]?.bool == true { return res["confirm_message"]?.string ?? "Switch to this model?" }
        await loadBots()
        return nil
    }

    /// Saves a bot's look into its profile's `ui_meta["hermes-bots"]`, the namespace the desktop reads, so
    /// the phone and the desktop show the same avatar. The server replaces the whole namespace, so this reads
    /// it fresh, merges, and writes with the revision it read; a concurrent edit makes it re-read and retry.
    func saveBotMeta(_ profile: String, _ patch: [String: Any?]) async throws {
        for _ in 0..<3 {
            let res = try await gateway.request("profiles.list", ["include_sessions": false], timeout: 60)
            guard let row = (res["profiles"]?.array ?? []).first(where: { $0["name"]?.string == profile }) else {
                throw GatewayClient.RPCError(code: -1, message: "That bot isn't on this machine any more.")
            }
            var base = (row["ui_meta"]?["hermes-bots"]?.object ?? [:]).mapValues { $0.foundation }
            for (k, v) in patch { base[k] = v }
            var params: [String: Any] = ["name": profile, "ui_meta": ["hermes-bots": base]]
            if let rev = row["ui_meta_revisions"]?.object {
                params["ui_meta_expected_revisions"] = ["hermes-bots": Int(rev["hermes-bots"]?.double ?? 0)]
            }
            let out = try await gateway.request("profiles.configure", params, timeout: 60)
            if out["applied"]?["ui_meta_conflicts"]?.object == nil {
                if out["applied"]?["ui_meta"]?.bool == false {
                    throw GatewayClient.RPCError(code: -1, message: "The machine didn't save the bot's look.")
                }
                await loadBots()
                return
            }
        }
        throw GatewayClient.RPCError(code: -1, message: "The bot was changed somewhere else at the same time. Try again.")
    }

    /// Picks a shape and colour, dropping any photo or pet so the face shows.
    func setLook(_ bot: Bot, shape: AvatarShape, color: String) async throws {
        // Only touch the photo or pet when one is actually showing: turning the pet off rewrites the
        // profile's config.yaml, which is more than a colour change needs.
        let showsPet = !bot.hasAvatar && avatars[bot.name] != nil
        try await saveBotMeta(bot.name, ["shape": shape.rawValue, "color": color, "custom": true])
        if bot.hasAvatar { try await setAvatar(bot, jpeg: nil) }
        if showsPet { try? await selectPet(nil, bot: bot) }
        avatars[bot.name] = nil
    }

    func modelOptions(for bot: Bot) async throws -> [ModelProvider] {
        let res = try await gateway.request("model.options", ["profile": bot.name], timeout: 60)
        return (res["providers"]?.array ?? []).compactMap(ModelProvider.init(json:)).filter { !$0.models.isEmpty }
    }

    func setAvatar(_ bot: Bot, jpeg: Data?) async throws {
        if let jpeg {
            try await gateway.request("profiles.set_asset", ["name": bot.name, "asset": "avatar",
                                                             "data": "data:image/jpeg;base64," + jpeg.base64EncodedString()])
        } else {
            try await gateway.request("profiles.set_asset", ["name": bot.name, "asset": "avatar", "clear": true])
        }
        await loadBots()
        loadAvatar(self.bot(named: bot.name) ?? bot, force: true)
    }

    func generatePortrait(prompt: String) async throws -> Data {
        let res = try await gateway.request("image.generate", ["prompt": prompt, "aspect_ratio": "1:1",
                                                               "max_bytes": 4_000_000], timeout: 180)
        guard res["success"]?.bool != false, let img = Self.image(fromDataURL: res["image_data"]?.string),
              let jpeg = img.jpegData(compressionQuality: 0.9) else {
            throw GatewayClient.RPCError(code: -1, message: res["error"]?.string ?? "Image generation isn't available on this machine.")
        }
        return jpeg
    }

    // MARK: Skills

    var planEpoch: Int { sessionEpoch }

    func pinnedPlans(profile: String) async throws -> [String] {
        guard isConnected, let bot = bots.first(where: { $0.name == profile }),
              bot.path.hasPrefix("/"), !bot.path.split(separator: "/").contains("..") else { return [] }
        let home = bot.path.hasSuffix("/") ? String(bot.path.dropLast()) : bot.path
        let index = home + "/plans/PINNED"
        let f = try await readText(path: index, profile: profile)
        guard !f.binary, !f.truncated, f.path == index else { return [] }
        let paths = PlanParser.pinned(f.text, home: home)
        guard !paths.isEmpty else { return [] }
        let profileInfo = try await describe(bot)
        let skills = profileInfo["skills"]?.array ?? []
        return skills.contains { $0["name"]?.string == "plan-mode" && $0["enabled"]?.bool == true } ? paths : []
    }

    func installedSkills(for bot: Bot) async throws -> [SkillInfo] {
        let d = try await describe(bot)
        return (d["skills"]?.array ?? []).compactMap { s in
            s["name"]?.string.map { SkillInfo(name: $0, description: "", enabled: s["enabled"]?.bool ?? true) }
        }
    }

    func searchSkillHub(_ q: String, bot: Bot) async throws -> [SkillInfo] {
        let res = try await gateway.request("skills.manage", ["action": "search", "query": q, "profile": bot.name], timeout: 60)
        return (res["results"]?.array ?? []).compactMap { r in
            r["name"]?.string.map { SkillInfo(name: $0, description: r["description"]?.string ?? "", enabled: false) }
        }
    }

    func installSkill(_ name: String, bot: Bot) async throws {
        try await gateway.request("skills.manage", ["action": "install", "query": name, "profile": bot.name], timeout: 180)
        _ = try? await gateway.request("skills.reload", ["profile": bot.name])
    }

    // MARK: Memory (MEMORY.md / USER.md in the profile home, via the Webapp's file API)

    func readMemory(_ file: String, bot: Bot) async throws -> String {
        var comps = URLComponents(url: url.appendingPathComponent("api/fs/read-text"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "path", value: memoryPath(file, bot)), .init(name: "profile", value: bot.name)]
        let (data, code) = try await http(URLRequest(url: comps.url!))
        if code == 404 { return "" }
        guard (200..<300).contains(code) else { throw httpError(data, code) }
        return (try? JSONDecoder().decode(JSONValue.self, from: data))?["text"]?.string ?? ""
    }

    func writeMemory(_ file: String, text: String, bot: Bot) async throws {
        var comps = URLComponents(url: url.appendingPathComponent("api/fs/write-text"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "profile", value: bot.name)]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["path": memoryPath(file, bot), "content": text])
        let (data, code) = try await http(req)
        guard (200..<300).contains(code) else { throw httpError(data, code) }
    }

    // MARK: Text files (markdown artifacts), via the same Webapp file API

    struct TextFile {
        let text: String
        let path: String
        /// Only the first 512 KB came back: saving it would cut the file, so editing is off.
        let truncated: Bool
        let binary: Bool
    }

    /// `GET /api/fs/read-text`: always fresh (no cache), so an artifact shows what's on disk now.
    func readText(path: String, profile: String) async throws -> TextFile {
        var comps = URLComponents(url: url.appendingPathComponent("api/fs/read-text"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "path", value: path), .init(name: "profile", value: profile)]
        guard let u = comps.url else { throw GatewayClient.RPCError(code: -1, message: "Bad file path") }
        let (data, code) = try await http(URLRequest(url: u))
        guard (200..<300).contains(code) else {
            if code == 404 { throw GatewayClient.RPCError(code: code, message: "The file isn't on the machine any more.") }
            if code == 413 { throw GatewayClient.RPCError(code: code, message: "The file is too big to open on the phone.") }
            throw httpError(data, code)
        }
        let j = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
        return TextFile(text: j["text"]?.string ?? "", path: j["path"]?.string ?? path,
                        truncated: j["truncated"]?.bool == true, binary: j["binary"]?.bool == true)
    }

    /// `POST /api/files/mkdir`: best-effort parent creation before a first write into a
    /// new subdirectory (write-text requires the parent to exist).
    func makeDirectory(path: String, profile: String) async {
        var comps = URLComponents(url: url.appendingPathComponent("api/files/mkdir"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "profile", value: profile)]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path])
        _ = try? await http(req)
    }

    /// `POST /api/fs/write-text`: replaces the file atomically (the Webapp's spot editor).
    func writeText(path: String, text: String, profile: String) async throws {
        var comps = URLComponents(url: url.appendingPathComponent("api/fs/write-text"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "profile", value: profile)]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["path": path, "content": text])
        let (data, code) = try await http(req)
        guard (200..<300).contains(code) else {
            if code == 413 { throw GatewayClient.RPCError(code: code, message: "That's too much text to save (8 MB max).") }
            throw httpError(data, code)
        }
        fileCache.removeObject(forKey: "\(profile)|\(path)" as NSString)
    }

    private func memoryPath(_ file: String, _ bot: Bot) -> String {
        (bot.path.isEmpty ? "~/.hermes" : bot.path) + "/memories/" + file
    }

    /// A file on this machine, as Hermes Desktop reads one for a chat (`GET /api/fs/read-data-url`,
    /// up to 16 MB). Kept in memory for the session so scrolling back doesn't fetch it again.
    func fileData(path: String, profile: String) async throws -> Data {
        let epoch = sessionEpoch
        let key = "\(profile)|\(path)" as NSString
        if let hit = fileCache.object(forKey: key) { return hit as Data }
        var comps = URLComponents(url: url.appendingPathComponent("api/fs/read-data-url"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "path", value: path), .init(name: "profile", value: profile)]
        guard let u = comps.url else { throw GatewayClient.RPCError(code: -1, message: "Bad file path") }
        let (body, code) = try await http(URLRequest(url: u))
        guard (200..<300).contains(code) else {
            if code == 404 { throw GatewayClient.RPCError(code: code, message: "The file isn't on the machine any more.") }
            if code == 413 { throw GatewayClient.RPCError(code: code, message: "The file is too big to open on the phone.") }
            throw httpError(body, code)
        }
        let j = (try? JSONDecoder().decode(JSONValue.self, from: body)) ?? .null
        let dataURL = j["dataUrl"]?.string ?? String(data: body, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\"\n ")) ?? ""
        guard let comma = dataURL.firstIndex(of: ","), let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])) else {
            throw GatewayClient.RPCError(code: -1, message: "The machine sent an unreadable file.")
        }
        guard epoch == sessionEpoch, isSignedIn else { throw CancellationError() }
        fileCache.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }

    func http(_ request: URLRequest) async throws -> (Data, Int) {
        let epoch = sessionEpoch
        guard var credential = tokens else { throw URLError(.userAuthenticationRequired) }
        if credential.isExpiringSoon {
            credential = await renewed(credential, epoch: epoch) ?? credential
        }
        func send(_ token: AuthTokens) async throws -> (Data, Int) {
            guard epoch == sessionEpoch else { throw CancellationError() }
            var req = request
            req.setValue("Bearer \(token.accessToken)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard epoch == sessionEpoch else { throw CancellationError() }
            return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let result = try await send(credential)
        guard result.1 == 401, let fresh = await renewed(credential, epoch: epoch),
              ["GET", "HEAD"].contains(request.httpMethod ?? "GET") else { return result }
        return try await send(fresh)
    }

    func httpError(_ data: Data, _ code: Int) -> Error {
        let j = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
        return GatewayClient.RPCError(code: code, message: j["detail"]?.string ?? "Hermes returned \(code)")
    }

    // MARK: Pets

    func petGallery(for bot: Bot) async throws -> (active: String, pets: [PetInfo]) {
        let res = try await gateway.request("pet.gallery", ["profile": bot.name], timeout: 60)
        let pets = (res["pets"]?.array ?? []).compactMap { p -> PetInfo? in
            guard let s = p["slug"]?.string else { return nil }
            return PetInfo(slug: s, name: p["displayName"]?.string ?? s, installed: p["installed"]?.bool ?? false)
        }
        return (res["active"]?.string ?? "", pets)
    }

    func petThumb(_ slug: String, bot: Bot) async -> UIImage? {
        guard let r = try? await gateway.request("pet.thumb", ["slug": slug, "profile": bot.name]) else { return nil }
        return Self.image(fromDataURL: r["dataUri"]?.string)
    }

    func selectPet(_ slug: String?, bot: Bot) async throws {
        if let slug {
            try await gateway.request("pet.select", ["slug": slug, "profile": bot.name], timeout: 120)
        } else {
            try await gateway.request("pet.disable", ["profile": bot.name])
        }
        loadAvatar(bot, force: true)
    }
}

// A presentation ID distinguishes successive requests even if an older gateway reuses IDs.
struct AttentionItem: Identifiable {
    let id = UUID()
    let sid: String
    let profile: String?
    let pid: String
    let rpc: JSONValue?
    let generation: Int?
    let deadline: Date
    let approval: PendingApproval?
    let question: PendingClarify?
}

extension Machine {
    var homeBots: [Bot] {
        let shown = bots.filter { !hiddenBots.contains($0.name) }
        return shown.filter { favorites.contains($0.name) } + shown.filter { !favorites.contains($0.name) }
    }

    func saveRoster() {
        UserDefaults.standard.set(Array(favorites), forKey: "pins." + cacheID.uuidString)
        UserDefaults.standard.set(Array(hiddenBots), forKey: "hidden." + cacheID.uuidString)
    }

    func track(_ kind: String, sid: String, profile: String?, data: JSONValue,
               generation: Int?, rpc: JSONValue? = nil) {
        guard isSignedIn, !sid.isEmpty else { return }
        let pid = data["prompt_id"]?.string ?? data["request_id"]?.string ?? rpc?.string ?? data["id"]?.string
        if kind == "request.cancel" || kind.hasSuffix(".cancelled") || kind.hasSuffix(".settled") {
            attention.removeAll { item in
                item.sid == sid && (profile == nil || item.profile == profile) &&
                (generation == nil || item.generation == nil || item.generation == generation) &&
                (pid != nil ? (item.pid == pid || item.rpc?.string == pid) : (kind == "approval.cancelled" && item.approval != nil))
            }
            return
        }
        guard kind == "approval" || kind == "clarify", let pid, !pid.isEmpty else { return }
        if let gen = generation, attention.contains(where: {
            $0.sid == sid && $0.profile == profile && ($0.generation ?? gen) > gen
        }) { return }
        let now = Date()
        attention.removeAll { $0.deadline <= now }
        if attention.contains(where: { $0.sid == sid && $0.pid == pid && $0.profile == profile && $0.generation == generation && $0.rpc == rpc }) { return }
        let raw = data["expires_at"] ?? data["deadline"] ?? data["expires_at_ms"]
        var deadline = now.addingTimeInterval(min(600, data["timeout_seconds"]?.double ?? 600))
        if let raw {
            if let t = raw.double { deadline = min(deadline, Date(timeIntervalSince1970: t > 1e11 ? t / 1000 : t)) }
            else if raw != .null {
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let value = raw.string ?? ""
                guard let date = iso.date(from: value) ?? ISO8601DateFormatter().date(from: value) else { return }
                deadline = min(deadline, date)
            }
        }
        guard deadline > now else { return }
        attention.removeAll { $0.sid == sid && $0.pid == pid && $0.profile == profile }
        alerts.record(kind == "approval" ? "approval" : "question", sid: sid, profile: profile, identity: pid)
        attention.append(AttentionItem(sid: sid, profile: profile, pid: pid, rpc: rpc, generation: generation, deadline: deadline,
            approval: kind == "approval" ? PendingApproval(promptID: pid, params: data, rpcID: rpc, generation: generation) : nil,
            question: kind == "clarify" ? PendingClarify(promptID: pid, params: data, rpcID: rpc, generation: generation) : nil))
    }

    func refreshApprovals() async {
        guard isConnected, !checkingApprovals else { return }
        checkingApprovals = true
        defer { checkingApprovals = false }
        let epoch = sessionEpoch
        let targets = bots.compactMap { b in (b.canonicalResolvedID ?? b.canonicalSessionID).map { (b.name, $0) } }
        for (profile, sid) in targets {
            guard isConnected, sessionEpoch == epoch, !Task.isCancelled else { return }
            let before = Set(attention.map(\.id))
            guard let result = try? await gateway.request("approval.pending", ["profile": profile, "session_id": sid], timeout: 5),
                  let rows = result["approvals"]?.array, sessionEpoch == epoch, isConnected else { continue }
            let live = Set(rows.compactMap { $0["request_id"]?.string })
            attention.removeAll { before.contains($0.id) && $0.profile == profile && $0.sid == sid && $0.approval != nil &&
                $0.rpc == nil && $0.generation == nil && !live.contains($0.pid) }
            for row in rows {
                guard let rid = row["request_id"]?.string,
                      !attention.contains(where: { $0.sid == sid && $0.pid == rid && ($0.profile == nil || $0.profile == profile) }) else { continue }
                track("approval", sid: sid, profile: profile, data: row, generation: row["execution_generation"]?.double.map { Int($0) })
            }
        }
    }

    func respond(_ item: AttentionItem, choice: String? = nil, answers: [String: String]? = nil) async {
        guard isConnected, attention.contains(where: { $0.id == item.id }), item.deadline > Date(),
              sending.insert(item.id).inserted else { return }
        defer { sending.remove(item.id) }
        let epoch = sessionEpoch
        attentionErrorID = item.id
        attentionError = nil
        if gateway.canonical && item.rpc == nil && item.generation == nil {
            attentionError = "Reopen this chat to load the current request. No decision was sent."
            return
        }
        if item.approval != nil && item.approval?.isPaymentFill != true && choice != "deny" {
            guard await DeviceAuth.authenticate("Confirm this approval") else {
                if epoch == sessionEpoch && attentionErrorID == item.id { attentionError = "Authentication required." }
                return
            }
        }
        guard epoch == sessionEpoch, isConnected, attention.contains(where: { $0.id == item.id }),
              item.deadline > Date() else { return }
        do {
            if let rpc = item.rpc {
                if let choice { gateway.respond(to: rpc, result: ["choice": choice]) }
                else { gateway.respond(to: rpc, result: ["answers": answers ?? [:], "outcome": "submitted"]) }
            } else {
                // The authority routes profile before checking the exact prompt fields.
                var params: [String: Any] = ["session_id": item.sid, "prompt_id": item.pid]
                if !gateway.canonical { params["request_id"] = item.pid }
                if let profile = item.profile { params["profile"] = profile }
                if let gen = item.generation { params["execution_generation"] = gen }
                if let choice { params["choice"] = choice } else { params["answer"] = answers?.values.first ?? "" }
                let res = try await gateway.request(choice == nil ? "clarify.respond" : "approval.respond", params)
                guard epoch == sessionEpoch else { return }
                if res["resolved"]?.bool == false && attentionErrorID == item.id {
                    attentionError = "This request is no longer pending."
                }
            }
            attention.removeAll { $0.id == item.id }
        } catch {
            guard epoch == sessionEpoch, attentionErrorID == item.id else { return }
            let rpc = error as? GatewayClient.RPCError
            if rpc?.isAuth == true {
                attentionError = "Hermes requires sign-in. Reconnect this device and review the request."
            } else if let rpc, rpc.code != -2 && rpc.code != -3 {
                let reason = rpc.message.lowercased()
                if reason.contains("invalid_params") || rpc.code == -32602 {
                    attentionError = "Hermes rejected the response format (\(rpc.code)). Check gateway compatibility."
                } else {
                    attentionError = "Hermes rejected the response (\(rpc.code)). Reopen the chat to check what’s pending."
                }
            } else {
                attentionError = "Delivery unconfirmed. Check the chat and task status before responding again."
            }
        }
    }
}
