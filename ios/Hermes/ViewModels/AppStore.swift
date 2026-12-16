import Foundation
import SwiftUI
import Observation

@MainActor
@Observable
final class AppStore {
    var machines: [Machine] = []
    var chat: BotChat?          // the open Bot Chat or side chat
    var group: GroupChat?       // the open group chat

    // Context staged for the next NEW side chat (Events -> "chat about this").
    // Consumed once by BotChatView when that chat first appears.
    private(set) var pendingChatSeed: String?
    private(set) var pendingChatTitle: String?

    init() {
        machines = ServerSettings.machines.map(Machine.init(saved:))
        machines.forEach(wire)
    }

    private func wire(_ m: Machine) {
        m.onEvent = { [weak self] machine, event in self?.route(event, from: machine) }
        m.onServerRequest = { [weak self] machine, req in self?.route(req, from: machine) }
        m.onConnected = { [weak self] machine in
            guard let self else { return }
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
        m.deleteCache()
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

    func openBotChat(_ bot: Bot, sessionID: String? = nil, side: Bool = false) {
        guard let m = machine(bot.machineID) else { return }
        if let c = chat, c.bot.id == bot.id, c.isSideChat == side, c.requestedSessionID == sessionID {
            if !c.isStreaming { Task { await c.attach() } }   // returning to it: pick up anything new
            return
        }
        let c = BotChat(machine: m, bot: bot, sideSessionID: side ? sessionID : nil, isSideChat: side)
        chat = c
        Task { await c.attach() }
    }

    /// Stage context for the next new side chat (Events handoff); see consumeChatSeed.
    func stageChatSeed(text: String, title: String?) {
        pendingChatSeed = text
        pendingChatTitle = title
    }

    /// One-shot for the Events handoff: the seed lands in the new chat's composer draft.
    func consumeChatSeed() -> (text: String, title: String?)? {
        guard let text = pendingChatSeed else { return nil }
        defer { pendingChatSeed = nil; pendingChatTitle = nil }
        return (text, pendingChatTitle)
    }

    func openGroup(machineID: UUID, roomID: String, name: String) {
        guard let m = machine(machineID) else { return }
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
        if event.type == "groups.changed", let g = group, g.machine === m {
            let ids = (event.payload["room_ids"]?.array ?? []).compactMap(\.string)
            if ids.isEmpty || ids.contains(g.roomID) { Task { await g.poll() } }
        }
        guard let chat, chat.machine === m, let sid = event.sessionID, chat.owns(sessionID: sid) else { return }
        chat.handle(event)
    }

    private func route(_ req: GatewayClient.ServerRequest, from m: Machine) {
        // Approval, clarify and the masked prompts (secret, sudo, vault login / code / unlock) have native
        // cards. Anything else (desktop-only bridges) gets an explicit "can't answer" so the agent isn't
        // left waiting. A refusal counts as a decline, so requests for a
        // chat that isn't on screen stay open for Desktop / the Webapp to answer.
        guard req.method == "approval" || req.method == "clarify" || SecureRequest.methods.contains(req.method) else {
            m.gateway.refuse(req.id, method: req.method)
            return
        }
        guard let chat, chat.machine === m, let sid = req.params["session_id"]?.string, chat.owns(sessionID: sid) else { return }
        chat.handle(req)
    }
}
