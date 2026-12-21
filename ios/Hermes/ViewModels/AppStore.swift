import Foundation
import SwiftUI
import UIKit
import Observation
import Network

@MainActor
@Observable
final class AppStore {
    /// One store for the phone UI and the CarPlay scene.
    static let shared = AppStore()

    var machines: [Machine] = []
    var chat: BotChat?          // the open Bot Chat or side chat
    var group: GroupChat?       // the open group chat

    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var sawNetwork = false

    @ObservationIgnored private var waitingForUnlock = false

    /// Screenshot harness (DEBUG): `simctl launch ... -DebugTokenB64 <b64 AuthTokens JSON>
    /// -DebugMachineID <uuid>` seeds sign-in credentials for the named machine, so headless
    /// simulator runs can reach signed-in screens without the interactive PKCE sheet.
    #if DEBUG
    private func seedDebugCredentials() {
        guard let b64 = UserDefaults.standard.string(forKey: "DebugTokenB64") else {
            NSLog("SEED: no DebugTokenB64"); return
        }
        guard let data = Data(base64Encoded: b64) else { NSLog("SEED: bad b64"); return }
        guard let tokens = try? JSONDecoder().decode(AuthTokens.self, from: data) else {
            NSLog("SEED: decode failed"); return
        }
        let id = UserDefaults.standard.string(forKey: "DebugMachineID").flatMap { UUID(uuidString: $0) }
            ?? ServerSettings.machines.first?.id
        guard let id else { NSLog("SEED: no machine id"); return }
        ServerSettings.setTokens(tokens, for: id)
        NSLog("SEED: wrote tokens for %@", id.uuidString)
        // Headless runs cannot tap the HTTP-plain consent sheet: grant it for the seeded machine.
        if let m = ServerSettings.machines.first(where: { $0.id == id }) {
            ServerSettings.rememberConsent(m)
            NSLog("SEED: consent url=%@ permits=%d tokens=%d", m.url.absoluteString,
                  ServerSettings.permits(m) ? 1 : 0, ServerSettings.tokens(for: id) != nil ? 1 : 0)
        }
    }
    #else
    private func seedDebugCredentials() {}
    #endif

    func restoreAfterUnlock() {
        guard waitingForUnlock, UIApplication.shared.isProtectedDataAvailable else { return }
        waitingForUnlock = false
        machines = ServerSettings.machines.map(Machine.init(saved:))
        machines.forEach(wire)
        Task { await connectAll() }
    }

    init() {
        seedDebugCredentials()
        WatchRelayHub.shared.activate() // watch voice pipeline (S4): phone-side WCSession receiver
        // A push can start the process while WhenUnlocked keychain items are unavailable.
        waitingForUnlock = !UIApplication.shared.isProtectedDataAvailable
        if !waitingForUnlock {
            machines = ServerSettings.machines.map(Machine.init(saved:))
            machines.forEach(wire)
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                defer { self.sawNetwork = true }
                guard self.sawNetwork, reachable, UIApplication.shared.applicationState == .active else { return }
                for machine in self.machines where machine.isSignedIn {
                    Task { await machine.networkChanged() }
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "hermes.connectivity"))
    }

    private func wire(_ m: Machine) {
        m.onSignOut = { [weak self] machine in
            guard let self else { return }
            if self.chat?.machine === machine {
                self.chat?.browser.enabled = false
                self.chat = nil
            }
            if self.group?.machine === machine { self.group?.close(); self.group = nil }
        }
        m.onEvent = { [weak self] machine, event in self?.route(event, from: machine) }
        m.onServerRequest = { [weak self] machine, req in self?.route(req, from: machine) }
        m.onConnected = { [weak self] machine in
            guard let self else { return }
            Task { await machine.catchUp() }
            // Watch direct leg: refresh the credentials the watch dials the
            // gateway with (no-op for the watch until its link is up; the
            // envelope queues exactly like a reply).
            WatchRelayHub.shared.pushGatewayCredentials()
            if let c = self.chat, c.machine === machine { Task { await c.attach() } }
            if let g = self.group, g.machine === machine { Task { await g.poll() } }
        }
    }

    var hasMachines: Bool { !machines.isEmpty }
    var anySignedIn: Bool { machines.contains { $0.isSignedIn } }
    func machine(_ id: UUID) -> Machine? { machines.first { $0.id == id } }
    func bot(_ ref: Bot) -> Bot { machine(ref.machineID)?.bot(named: ref.name) ?? ref }
    var allBots: [Bot] { machines.flatMap(\.bots) }

    // MARK: Machines

    func connectAll() async {
        await withTaskGroup(of: Void.self) { group in
            for m in machines where m.isSignedIn { group.addTask { await m.connect() } }
        }
    }

    func wakeAll() async {
        await withTaskGroup(of: Void.self) { group in
            for m in machines { group.addTask { await m.wake() } }
        }
        for m in machines where m.isConnected { Task { await m.catchUp() } }
        if let c = chat, !c.isStreaming { await c.attach() }
        if let g = group { await g.poll() }
    }

    /// Adds a machine and signs in to it (browser sheet, or a pasted access token).
    func addMachine(url: URL, label: String, token: String? = nil) async throws {
        if let existing = machines.first(where: { $0.url == url }) {
            if let token { try await existing.useAccessToken(token) } else { try await existing.signIn() }
            return
        }
        let m = Machine(saved: SavedMachine(id: UUID(), label: label.isEmpty ? ServerSettings.defaultLabel(for: url) : label, url: url))
        wire(m)
        if let token { try await m.useAccessToken(token) } else { try await m.signIn() }
        machines.append(m)
        persist()
    }

    func remove(_ m: Machine) {
        m.signOut()
        if chat?.machine === m { chat = nil }
        if group?.machine === m { group = nil }
        machines.removeAll { $0 === m }
        persist()
    }

    func rename(_ m: Machine, to label: String) {
        m.label = label
        persist()
    }

    func persist() { ServerSettings.machines = machines.map(\.saved) }

    // MARK: Opening chats

    func openBotChat(_ bot: Bot, sessionID: String? = nil, side: Bool = false, fresh: Bool = false) {
        guard let m = machine(bot.machineID), m.isSignedIn else { return }
        // `fresh` forces a brand-new session even if this bot's side chat is
        // already open (handoffs must never continue an old thread).
        if !fresh, let c = chat, c.bot.id == bot.id, c.isSideChat == side, c.requestedSessionID == sessionID {
            if !c.isStreaming { Task { await c.attach() } }   // returning to it: pick up anything new
            return
        }
        let c = BotChat(machine: m, bot: bot, sideSessionID: side ? sessionID : nil, isSideChat: side)
        chat = c
        Task { await c.attach() }
    }

    func openGroup(machineID: UUID, roomID: String, name: String) {
        guard let m = machine(machineID), m.isSignedIn else { return }
        if group?.roomID == roomID { return }
        group?.close()
        let g = GroupChat(machine: m, roomID: roomID, name: name)
        group = g
        Task { await g.load() }
    }

    func closeChats() {
        group?.close()
        chat = nil
        group = nil
        Task { for m in machines where m.isConnected { await m.refresh() } }
    }

    // MARK: Event routing

    private func route(_ event: GatewayClient.Event, from m: Machine) {
        WatchRelayHub.shared.absorb(event) // watch voice pipeline (S4): reply/error fan-out
        if let sid = event.sessionID ?? event.payload["session_id"]?.string {
            let profile = event.profile ?? (chat?.machine === m && chat?.owns(sessionID: sid) == true ? chat?.bot.name : nil)
                ?? m.bots.first { $0.canonicalResolvedID == sid || $0.canonicalSessionID == sid }?.name
            if ["message.start", "message.complete", "error"].contains(event.type) {
                let interrupted = event.payload["status"]?.string == "interrupted"
                let failed = event.type == "error" || event.payload["error"]?.string?.isEmpty == false
                let status = event.type == "message.start" ? "running" : interrupted ? "stopped" : failed ? "failed" : "complete"
                if (status == "failed" || status == "stopped"), let profile, let bot = m.bot(named:profile) {
                    m.alerts.pulse.interrupted(status,sid:sid,bot:bot)
                }
                m.alerts.record(status, sid: sid, profile: profile, identity: event.payload["turn_id"]?.string ?? event.generation.map { String($0) })
            }
            if let generation = event.generation {
                m.attention.removeAll { item in
                    item.sid == sid && (profile == nil || item.profile == profile) &&
                    item.generation.map { $0 < generation } == true
                }
            }
            let kind = event.type == "approval.request" ? "approval" : event.type == "clarify.request" ? "clarify" : event.type
            if kind == "approval" || kind == "clarify" || kind == "request.cancel" || kind.hasSuffix(".settled") || kind.hasSuffix(".cancelled") {
                m.track(kind, sid: sid, profile: profile, data: event.payload, generation: event.generation)
            }
        }
        if event.type == "groups.changed", let g = group, g.machine === m {
            let ids = (event.payload["room_ids"]?.array ?? []).compactMap(\.string)
            if ids.isEmpty || ids.contains(g.roomID) { Task { await g.poll() } }
        }
        guard let chat, chat.machine === m, let sid = event.sessionID, chat.owns(sessionID: sid) else { return }
        if let profile = event.profile, chat.bot.name != profile { return }
        chat.handle(event)
    }

    private func route(_ req: GatewayClient.ServerRequest, from m: Machine) {
        if req.method == "approval" || req.method == "clarify" {
            guard let sid = req.params["session_id"]?.string else { return }
            let profile = req.params["profile"]?.string ?? (chat?.machine === m && chat?.owns(sessionID: sid) == true ? chat?.bot.name : nil)
            m.track(req.method, sid: sid, profile: profile, data: req.params, generation: nil, rpc: req.id)
            return
        }
        guard SecureRequest.methods.contains(req.method) else {
            m.gateway.refuse(req.id, method: req.method)
            return
        }
        guard let chat, chat.machine === m, let sid = req.params["session_id"]?.string, chat.owns(sessionID: sid) else { return }
        if let profile = req.params["profile"]?.string, chat.bot.name != profile { return }
        chat.handle(req)
    }
}
