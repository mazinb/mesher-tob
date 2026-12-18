import Foundation
import SwiftUI
import Observation

/// One bot's canonical "Bot Chat" (Bot Mode keeps exactly one per bot,
/// titled "Bot Chat" and hidden from the ordinary session list).
@MainActor
@Observable
final class BotChat: Identifiable {
    static let canonicalTitle = "Bot Chat"

    let bot: Bot
    let isSideChat: Bool
    let requestedSessionID: String?
    nonisolated let id: String
    @ObservationIgnored private(set) weak var machine: Machine?
    var title: String

    private(set) var runtimeID: String?
    var storedID: String?
    private var generation: Int?
    /// A model pick made before this chat had a session: the gateway only accepts a model change
    /// as a mutation of a live session, so the choice waits here (also saved in defaults, so it
    /// survives the app) and is applied right when the session is created.
    struct PendingModelPick: Codable, Equatable { var model: String; var provider: String }
    @ObservationIgnored private(set) var pendingModel: PendingModelPick?
    /// Confirmation token the gateway handed back with the last "may cost more" ask.
    @ObservationIgnored private var modelConfirmToken: String?

    var messages: [ChatMessage] = []
    var isLoading = false
    var isStreaming = false
    var statusLine: String?
    var bannerError: String?
    var attentionItem: AttentionItem? {
        machine?.attention.first { owns(sessionID: $0.sid) && ($0.profile == nil || $0.profile == bot.name) && $0.deadline > Date() }
    }
    var secureRequest: SecureRequest?
    var modelLabel: String
    /// The chat's working folder on the machine (relative file paths in tool calls start here).
    var workspaceDir: String?
    /// Markdown files and HTML mini-apps the agent wrote in this chat (the pinned panel), saved on the phone.
    let artifacts = ArtifactBook()
    /// This chat's in-app browser, which Hermes can drive while "Let Hermes control" is on.
    let browser: BrowserAgent
    /// The browser protocol note rides on the first message this screen sends.
    @ObservationIgnored private var browserProtocolSent = false
    /// Set while CarPlay drives this chat: messages carry the car note, browser control is off.
    @ObservationIgnored var carMode = false
    @ObservationIgnored var onReplyComplete: ((String, String?) -> Void)?

    var draft = ""
    /// Bumped on every send, so a dictation result that arrives late can't refill the box.
    @ObservationIgnored private var dictationToken = 0
    var attachments: [PendingAttachment] = []
    /// Structured handoff context (flow editor): rendered as a card above the
    /// composer; its JSON rides with the next sent message, then it clears.
    var flowContext: FlowContextCard?
    /// Messages sent while a reply is streaming. They wait here (oldest first) and go out one at a
    /// time when the current reply ends, or right away after "Send now" interrupts it. Kept on the
    /// phone, like Hermes Desktop's composer queue.
    var queuedMessages: [QueuedMessage] = []
    /// True while you're typing during a reply: collapses expanded thinking so typing stays smooth.
    var typingMidTurn = false
    var earlierCursor: String?
    var loadingEarlier = false

    // Stream de-duplication: the gateway re-sends frames on reconnect/resume (replay).
    // A frame of a turn we already finished, or a chunk at an offset we already applied, is dropped.
    @ObservationIgnored private var finishedTurns: Set<String> = []
    @ObservationIgnored private var currentTurn: String?
    @ObservationIgnored private var appliedOffsets: [String: Int] = [:]

    private let cacheID: UUID

    init(machine: Machine, bot: Bot, sideSessionID: String? = nil, isSideChat: Bool = false) {
        cacheID = machine.cacheID
        self.machine = machine
        self.bot = bot
        self.isSideChat = isSideChat
        requestedSessionID = sideSessionID
        id = bot.id + (sideSessionID ?? (isSideChat ? "#new" : ""))
        storedID = sideSessionID
        title = isSideChat ? "New chat" : bot.displayName
        modelLabel = bot.model ?? "Default model"
        if let data = UserDefaults.standard.data(forKey: Self.pendingKey(machine: machine.cacheID, chat: id)),
           let pick = try? JSONDecoder().decode(PendingModelPick.self, from: data) {
            pendingModel = pick
            if !pick.model.isEmpty { modelLabel = pick.model }
        }
        browser = BrowserAgent(chatID: id)
        browser.onResult = { [weak self] text in Task { await self?.submitHidden(text) } }
    }

    private var gateway: GatewayClient? { machine?.gateway }
    private var canonical: Bool { gateway?.canonical ?? false }

    func owns(sessionID: String) -> Bool { sessionID == runtimeID || sessionID == storedID }

    /// Mid-reply sends are allowed: they're queued (see `queuedMessages`).
    var canSend: Bool {
        !isLoading &&
            (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
             || !attachments.isEmpty || flowContext != nil)
    }

    // MARK: Attach / create

    /// The stored id whose transcript this chat shows (Bot Chat registry row, or the side chat).
    private var transcriptID: String? {
        if isSideChat { return storedID }
        let target = machine?.bot(named: bot.name) ?? bot
        return target.canonicalSessionID ?? target.canonicalResolvedID ?? storedID
    }

    @ObservationIgnored private var attaching = false
    @ObservationIgnored private var attachPending = false
    @ObservationIgnored private var transcriptRevision = 0

    /// Subscribe this socket to the chat (`session.resume`, so live events reach us and the
    /// runtime id is known), then paint the full stored transcript the way the Webapp does.
    /// Safe to call repeatedly: on open, on reconnect, after every turn.
    func attach() async {
        if attaching { attachPending = true; return }
        attaching = true
        defer { attaching = false }
        repeat {
            attachPending = false
            await attachOnce()
        } while attachPending && !Task.isCancelled
        // A pick staged while the chat had no session applies as soon as one exists.
        if runtimeID != nil { await applyQueuedModel() }
    }

    private func attachOnce() async {
        guard let gateway, gateway.state == .ready else { return }   // Machine.onConnected retries
        let target = machine?.bot(named: bot.name) ?? bot
        let resumeID: String
        if isSideChat {
            guard let s = storedID else { return }        // a new side chat starts on the first message
            resumeID = s
        } else {
            guard let s = target.canonicalResolvedID ?? target.canonicalSessionID ?? storedID else { return }
            resumeID = s
        }
        isLoading = messages.isEmpty
        defer { isLoading = false }
        var params: [String: Any] = ["session_id": resumeID, "profile": bot.name, "source": "gui", "omit_messages": true]
        if !canonical { params["inline_images"] = false }
        do {
            let wasStreaming = isStreaming
            let snap = try await gateway.request("session.resume", params)
            adopt(snapshot: snap, keepMessages: true)
            // Always paint the stored history, even when a turn is in flight (the in-flight
            // turn isn't stored yet, so it's re-added below as a live placeholder).
            if !wasStreaming || !isStreaming { await reloadTranscript() }
            if isStreaming, messages.last?.role != .assistant || messages.last?.isStreaming == false {
                var m = ChatMessage(role: .assistant, text: ""); m.isStreaming = true
                messages.append(m)
            }
            // The reply may have ended while we were disconnected.
            drainQueueIfIdle()
        } catch {
            bannerError = error.localizedDescription
        }
    }

    /// Re-read the stored transcript (full trace, compacted history included).
    func reloadTranscript() async {
        guard let machine, let sid = transcriptID else { return }
        transcriptRevision += 1
        let revision = transcriptRevision
        do {
            let page = try await machine.transcript(sessionID: sid, bot: bot)
            guard sid == transcriptID, revision == transcriptRevision else { return }
            let fresh = ChatMessage.fromTranscript(page.rows)
            // Preserve loaded history even when idle or after scrolling back.
            guard fresh.count >= messages.filter({ !$0.isStreaming }).count else { return }
            if !fresh.isEmpty {
                let live = isStreaming ? messages.last.flatMap { $0.isStreaming ? $0 : nil } : nil
                messages = fresh + (live.map { [$0] } ?? [])
                syncArtifacts(live: false)
            }
            earlierCursor = page.earlier
        } catch {
            // Older gateways without the REST transcript: fall back to the resume snapshot.
            guard let gateway, let rid = runtimeID ?? storedID else { return }
            var params: [String: Any] = ["session_id": rid, "profile": bot.name, "source": "gui"]
            if !canonical { params["inline_images"] = false }
            if let snap = try? await gateway.request("session.resume", params) {
                guard sid == transcriptID, revision == transcriptRevision else { return }
                adopt(snapshot: snap, keepMessages: !messages.isEmpty)
            }
        }
    }

    /// Older history above what's loaded ("Load earlier" at the top of the transcript).
    func loadEarlier() async {
        guard let machine, let sid = transcriptID, let cursor = earlierCursor, !loadingEarlier else { return }
        loadingEarlier = true
        defer { loadingEarlier = false }
        guard let page = try? await machine.transcript(sessionID: sid, bot: bot, before: cursor) else { return }
        let older = ChatMessage.fromTranscript(page.rows)
        messages = older + messages
        earlierCursor = page.earlier
        syncArtifacts(older.flatMap(\.tools), live: false, older: true)
    }

    func switchModel(_ model: String, provider: String, confirmed: Bool) async throws -> String? {
        guard let gateway, machine?.cacheID == cacheID, !isStreaming, !attaching else {
            throw GatewayClient.RPCError(code: -1, message: "Wait for the conversation to finish loading or replying.")
        }
        let reset = model.isEmpty
        guard reset || [model, provider].allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.contains(where: \.isWhitespace) }) else {
            throw GatewayClient.RPCError(code: -1, message: "Unsupported model or provider name.")
        }
        var sid = runtimeID
        if sid == nil {
            // Nothing to fence yet: adopt the chat's session if one exists, otherwise stage the
            // pick — a model change is a session mutation, so it applies when the session exists.
            await attach()
            guard machine?.cacheID == cacheID else { throw CancellationError() }
            sid = runtimeID
            if sid == nil {
                pendingModel = PendingModelPick(model: model, provider: provider)
                storePendingModel()
                modelLabel = reset ? (machine?.bot(named: bot.name)?.model ?? "Default model") : model
                return nil
            }
        }
        return try await mutateSessionModel(sid: sid!, model: model, provider: provider,
                                            confirm: confirmed ? modelConfirmToken : nil, reset: reset)
    }

    /// The owner's model pick: the revision-fenced `session.mutate` (the legacy `config.set`
    /// model write is refused by the gateway).
    private func mutateSessionModel(sid: String, model: String, provider: String, confirm: String?, reset: Bool) async throws -> String? {
        guard let gateway, machine?.cacheID == cacheID else { throw CancellationError() }
        // A turn or another surface may have moved the row since attach: read the counters fresh.
        let snap = try await gateway.request("session.resume", [
            "session_id": sid, "profile": bot.name, "source": "gui", "omit_messages": true
        ])
        guard let rev = snap["revision"]?.double, let gen = snap["execution_generation"]?.double else {
            throw GatewayClient.RPCError(code: -1, message: "Gateway did not confirm the session state. Refresh this chat.")
        }
        var payload: [String: Any] = reset ? ["model": "reset"] : ["model": model, "provider": provider]
        if let confirm { payload["confirm"] = confirm }
        let result = try await gateway.request("session.mutate", [
            "session_id": sid,
            "request_id": UUID().uuidString.lowercased(),
            "expected_revision": Int(rev),
            "expected_generation": Int(gen),
            "operation": "model",
            "payload": payload
        ])
        if result["status"]?.string == "confirmation_required" {
            modelConfirmToken = result["confirm"]?.string
            return result["confirm_message"]?.string ?? "This model may cost more."
        }
        modelConfirmToken = nil
        if reset {
            modelLabel = machine?.bot(named: bot.name)?.model ?? "Default model"
        } else if let applied = result["model"]?.string, !applied.isEmpty {
            modelLabel = applied
        }
        return nil
    }

    /// Applies a pick staged while the chat had no session; runs right after the session is created.
    /// On failure the pick stays staged and the label keeps the gateway's truth on the next adopt.
    private func applyQueuedModel() async {
        guard let pick = pendingModel, let sid = runtimeID, !isStreaming else { return }
        guard (try? await mutateSessionModel(sid: sid, model: pick.model, provider: pick.provider,
                                             confirm: nil, reset: pick.model.isEmpty)) != nil else { return }
        if modelConfirmToken == nil {
            pendingModel = nil
            storePendingModel()
        }
    }

    private static func pendingKey(machine: UUID, chat: String) -> String { "pendingModel.\(machine.uuidString).\(chat)" }

    private func storePendingModel() {
        let key = Self.pendingKey(machine: cacheID, chat: id)
        if let pick = pendingModel, let data = try? JSONEncoder().encode(pick) {
            UserDefaults.standard.set(data, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func ensureSession() async throws -> String {
        if let runtimeID { return runtimeID }
        guard let gateway else { throw GatewayClient.RPCError(code: -2, message: "Not connected") }

        if isSideChat, storedID != nil {
            // An existing chat: continue it, never start a new one.
            await attach()
            if let runtimeID { return runtimeID }
            throw GatewayClient.RPCError(code: -1, message: "Couldn't reopen this chat. Pull down to retry.")
        }

        if !isSideChat {
            // ADOPT BEFORE MINT (as the Webapp does): a Bot Chat may already exist even if this
            // view opened before the roster loaded. Never create a second "Bot Chat".
            await machine?.loadBots()
            let target = machine?.bot(named: bot.name) ?? bot
            if target.canonicalResolvedID ?? target.canonicalSessionID != nil {
                await attach()
                if let runtimeID { return runtimeID }
                throw GatewayClient.RPCError(code: -1, message: "Couldn't open \(bot.displayName)'s Bot Chat. Pull to retry.")
            }
        }

        var params: [String: Any] = [
            "profile": bot.name,
            "follow_profile_config": true,   // always run on the bot's current model/config
        ]
        if !isSideChat {
            params["title"] = Self.canonicalTitle
            params["hidden"] = true          // Bot Mode sessions live in the roster, not the session list
        }
        if canonical {
            params["request_id"] = UUID().uuidString.lowercased()
            params["source"] = "gui"
        }
        let snap = try await gateway.request("session.create", params)
        adopt(snapshot: snap, keepMessages: true)
        guard let rid = runtimeID else { throw GatewayClient.RPCError(code: -1, message: "Hermes didn't open a chat") }
        // The session exists now: any model pick staged while it didn't applies immediately.
        await applyQueuedModel()
        if !canonical && !isSideChat {
            // Materialise the row with its canonical title now (the legacy path
            // otherwise persists it on the first prompt and the auto-titler can race it).
            _ = try? await gateway.request("session.title",
                                           ["session_id": rid, "title": Self.canonicalTitle, "profile": bot.name])
        }
        return rid
    }

    /// Feeds finished file-tool calls to the artifact panel. Live calls whose content the args don't
    /// carry (V4A patches) are read from the machine right away, so that version is kept.
    private func syncArtifacts(_ tools: [ToolActivity]? = nil, live: Bool, older: Bool = false) {
        guard machine?.cacheID == cacheID else { return }
        if let key = transcriptID ?? runtimeID { artifacts.bind(machineID: cacheID, key: ArtifactLogic.cacheKey(profile: bot.name, session: key)) }
        let fetch = artifacts.ingest(tools ?? messages.flatMap(\.tools), cwd: workspaceDir, live: live, older: older)
        if !older, !isSideChat, let key = transcriptID ?? runtimeID { syncPlans(key) }
        guard live, !fetch.isEmpty, let machine else { return }
        let profile = bot.name
        Task { [weak self] in
            for path in fetch {
                guard let f = try? await machine.readText(path: path, profile: profile), !f.binary else { continue }
                self?.artifacts.recordRead(path, text: f.text, truncated: f.truncated)
            }
        }
    }

    @ObservationIgnored private var lastPlanCheck: Date?
    private func syncPlans(_ session: String) {
        guard let m = machine, m.isConnected, m.cacheID == cacheID else { return }
        let focusing = PushService.shared.pendingFocus != nil
        if !focusing, let t = lastPlanCheck, Date().timeIntervalSince(t) < 30 { return }
        lastPlanCheck = Date()
        let epoch = m.planEpoch
        Task { [weak self] in
            guard let self else { return }
            let paths = (try? await m.pinnedPlans(profile: bot.name)) ?? []
            guard (transcriptID ?? runtimeID) == session, m.cacheID == cacheID, epoch == m.planEpoch else { return }
            artifacts.controlledPlans = Set(paths)
            for path in paths where !artifacts.isDirty(path) {
                guard m.cacheID == cacheID, epoch == m.planEpoch, m.isConnected else { return }
                guard let f = try? await m.readText(path: path, profile: bot.name),
                      m.isConnected, m.cacheID == cacheID, epoch == m.planEpoch,
                      (transcriptID ?? runtimeID) == session, f.path == path, !f.binary, !f.truncated,
                      !artifacts.isDirty(path), PlanParser.parse(f.text) != nil else { continue }
                artifacts.pin(path)
                artifacts.recordRead(path, text: f.text, truncated: false)
            }
            if !paths.isEmpty { PushService.shared.askIfUndetermined() }
            consumePushFocus()
        }
    }

    func applyPushFocus() {
        guard PushService.shared.pendingFocus != nil else { return }
        if !consumePushFocus(), let key = transcriptID ?? runtimeID { lastPlanCheck = nil; syncPlans(key) }
    }

    @discardableResult
    private func consumePushFocus() -> Bool {
        guard let f = PushService.shared.pendingFocus, f.machineID == nil || f.machineID == machine?.id,
              let art = artifacts.artifacts.first(where: { f.matches($0.path) }) else { return false }
        PushService.shared.pendingFocus = nil
        artifacts.focusStep = f.step.isEmpty ? nil : f.step
        artifacts.approveStep = f.approve ? f.step : nil
        artifacts.select(art.path, expand: true)
        return true
    }

    private func adopt(snapshot snap: JSONValue, keepMessages: Bool = false) {
        runtimeID = snap["session_id"]?.string ?? runtimeID
        storedID = snap["stored_session_id"]?.string ?? snap["info"]?["stored_session_id"]?.string ?? storedID
        if let g = snap["execution_generation"]?.double { generation = Int(g) }
        if let m = snap["info"]?["model"]?.string, !m.isEmpty { modelLabel = m }
        if let c = snap["info"]?["cwd"]?.string, !c.isEmpty { workspaceDir = c }
        if isSideChat, let t = snap["info"]?["title"]?.string ?? snap["title"]?.string, !t.isEmpty { title = t }
        if !keepMessages, let raw = snap["messages"]?.array {
            messages = ChatMessage.fromTranscript(raw)
            syncArtifacts(live: false)
        }
        if let running = snap["running"]?.bool ?? snap["status"]?.string.map({ $0 == "running" }) {
            // The snapshot is authoritative: a reply that ended while we were disconnected
            // (missed message.complete) must not leave the chat stuck "streaming".
            isStreaming = running
        }
        if isStreaming {
            if messages.last?.role != .assistant || messages.last?.isStreaming == false {
                var m = ChatMessage(role: .assistant, text: ""); m.isStreaming = true
                messages.append(m)
            }
        }
        if let sid = runtimeID, let prompts = snap["prompts"]?.array, let machine, machine.cacheID == cacheID {
            machine.attention.removeAll { $0.sid == sid && $0.rpc == nil && $0.generation != nil && ($0.profile == nil || $0.profile == bot.name) }
            for p in prompts {
                guard let kind = p["kind"]?.string, kind == "clarify" || kind == "approval" else { continue }
                machine.track(kind, sid: sid, profile: bot.name, data: p, generation: p["execution_generation"]?.double.map { Int($0) } ?? generation)
            }
        }
    }

    // MARK: Sending

    @ObservationIgnored private var spaceRequest: (id:String, signature:String, prompt:String, session:String?)?
    func generateSpace(_ space:PulseSpace, web:Bool) async {
        guard isSideChat, messages.isEmpty, storedID == nil, !isStreaming,
              let m = machine, m.cacheID == cacheID, m.isConnected,
              m.alerts.pulse.profiles[bot.name]?.spaces.contains(where:{ $0.id == space.id && $0.summary == space.summary }) == true else {
            bannerError = "Couldn’t start the update. Reopen the space and try again."
            return
        }
        let prompt = space.oneTimePrompt(web:web)
        spaceRequest = (space.id,digest(space.summary),prompt,nil)
        await submit(text:prompt,files:[])
    }

    private func clearSpaceRequest() {
        defer { spaceRequest = nil }
        guard let request = spaceRequest, let m = machine, m.cacheID == cacheID,
              var profile = m.alerts.pulse.profiles[bot.name],
              let j = profile.spaces.firstIndex(where:{ $0.id == request.id && $0.pendingSession == request.session && request.session != nil }) else { return }
        profile.spaces[j].pendingSession = nil
        m.alerts.pulse.put(bot.name,profile)
    }

    private func saveSpaceReply(_ reply:String) {
        guard let request = spaceRequest, let m = machine, m.isSignedIn, m.cacheID == cacheID,
              messages.last(where:{ $0.role == .user })?.text == request.prompt,
              !reply.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              var profile = m.alerts.pulse.profiles[bot.name],
              let index = profile.spaces.firstIndex(where:{ $0.id == request.id && digest($0.summary) == request.signature && $0.pendingSession == request.session && request.session != nil }) else { return }
        profile.spaces[index].pendingSession = nil
        profile.spaces[index].generated = String(reply.prefix(32000))
        profile.spaces[index].generatedFor = request.signature
        profile.spaces[index].generatedAfter = profile.last
        m.alerts.pulse.put(bot.name,profile)
    }

    func send(_ override: String? = nil) async {
        var text = (override ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        // Handoff context (flow editor) travels with the message body as JSON -
        // the visible prefill stays a single human line plus the card.
        if let ctx = flowContext {
            text += "\n\n\(ctx.payloadLabel):\n\(ctx.jsonPayload)"
            flowContext = nil
        }
        guard !text.isEmpty || !attachments.isEmpty, gateway != nil else { return }
        let files = attachments
        draft = ""
        dictationToken += 1
        browser.userTookOver()
        if Voice.shared.isListening && !Voice.shared.conversationMode { Voice.shared.stopListening() }
        // The keyboard can write its pending autocorrection back into the field just after
        // it's cleared, bringing the sent text back. Clear it again once that has happened.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            let left = self.draft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty, text.hasSuffix(left) || left == text { self.draft = "" }
        }
        attachments = []
        if isStreaming {
            // Mid-reply: queue it. It goes out when this reply ends, or now via "Send now".
            queuedMessages.append(QueuedMessage(text: text, attachments: files))
            Haptics.tap()
            return
        }
        await submit(text: text, files: files)
    }

    /// Sends one message. `fromQueue` marks a queued message going out after the reply ended: the
    /// gateway then holds it if the turn is still winding down, instead of treating it as a correction.
    private func submit(text: String, files: [PendingAttachment], fromQueue: Bool = false) async {
        guard let gateway else {
            // Claimed by drainQueueIfIdle but no connection: put it back and release the claim.
            if fromQueue, let q = submittingQueued {
                submittingQueued = nil
                queuedBubblesAdded = false
                queuedMessages.insert(q, at: 0)
                isStreaming = false
            }
            return
        }
        bannerError = nil
        Haptics.tap()

        var userMsg = ChatMessage(role: .user, text: text)
        userMsg.attachments = files.map(\.filename)
        messages.append(userMsg)
        var placeholder = ChatMessage(role: .assistant, text: "")
        placeholder.isStreaming = true
        messages.append(placeholder)
        isStreaming = true
        if fromQueue {
            submittingQueued = QueuedMessage(text: text, attachments: files)
            queuedBubblesAdded = true
        }

        do {
            let sid = try await ensureSession()
            if let request = spaceRequest, let m = machine, m.cacheID == cacheID,
               var profile = m.alerts.pulse.profiles[bot.name],
               let j = profile.spaces.firstIndex(where:{ $0.id == request.id && digest($0.summary) == request.signature }) {
                let session = storedID ?? sid
                spaceRequest?.session = session
                profile.spaces[j].pendingSession = session
                m.alerts.pulse.put(bot.name,profile)
            }

            var attached: [[String: String]] = []
            var fileRefs: [String] = []
            for f in files {
                statusLine = "Uploading \(f.filename)…"
                if f.isImage {
                    let res = try await gateway.request("image.attach_bytes", [
                        "session_id": sid, "profile": bot.name,
                        "content_base64": f.data.base64EncodedString(), "filename": f.filename,
                    ], timeout: 180)
                    if let path = res["path"]?.string { attached.append(["path": path, "mime": f.mime]) }
                } else {
                    let res = try await gateway.request("file.attach", [
                        "session_id": sid, "profile": bot.name, "name": f.filename,
                        "data_url": "data:\(f.mime);base64," + f.data.base64EncodedString(),
                    ], timeout: 180)
                    guard let ref = res["ref_text"]?.string, !ref.isEmpty else {
                        throw GatewayClient.RPCError(code: -1, message: res["message"]?.string ?? "Couldn't attach \(f.filename)")
                    }
                    fileRefs.append(ref)
                }
            }
            statusLine = nil

            // Files ride in the prompt as `@file:` references, ahead of what you typed.
            let body = [fileRefs.joined(separator: "\n"), text].filter { !$0.isEmpty }.joined(separator: "\n\n")
            var promptText = body.isEmpty ? "What do you see in this image?" : body
            let addsProtocol = browser.enabled && !browserProtocolSent && !carMode
            if addsProtocol { promptText += BrowserProtocol.preamble }
            if carMode { promptText += CarProtocol.note }
            var params: [String: Any] = ["session_id": sid, "text": promptText,
                                         "profile": bot.name]
            if canonical {
                params["submission_id"] = UUID().uuidString.lowercased()
                if !attached.isEmpty { params["attachments"] = attached }
            }
            if fromQueue { params["queued"] = true }
            let res = try await gateway.request("prompt.submit", params)
            if let g = res["execution_generation"]?.double { generation = Int(g) }
            if addsProtocol { browserProtocolSent = true }
            submittingQueued = nil
            queuedBubblesAdded = false
        } catch {
            fail(error.localizedDescription)
        }
    }

    /// Browser results go back as a hidden message (kept out of the transcript), starting Hermes's next step.
    private func submitHidden(_ text: String) async {
        guard let gateway, !isStreaming, queuedMessages.isEmpty else { return }
        var placeholder = ChatMessage(role: .assistant, text: "")
        placeholder.isStreaming = true
        messages.append(placeholder)
        isStreaming = true
        do {
            let sid = try await ensureSession()
            var params: [String: Any] = ["session_id": sid, "text": text, "profile": bot.name, "display_kind": "hidden"]
            if canonical { params["submission_id"] = UUID().uuidString.lowercased() }
            let res = try await gateway.request("prompt.submit", params)
            if let g = res["execution_generation"]?.double { generation = Int(g) }
        } catch {
            fail(error.localizedDescription)
        }
    }

    func stop() async {
        browser.userTookOver()
        guard let sid = runtimeID, let gateway else { return }
        Haptics.soft()
        statusLine = "Stopping…"
        var params: [String: Any] = ["session_id": sid, "profile": bot.name]
        if canonical {
            guard let g = generation else { statusLine = nil; return }
            params["execution_generation"] = g
            params["hold_queue"] = true
        }
        do { try await gateway.request("session.interrupt", params) }
        catch { bannerError = error.localizedDescription; statusLine = nil }
    }

    /// "Send now": interrupt the current reply; the queued messages go out as soon as it stops.
    func sendQueuedNow() async {
        guard !queuedMessages.isEmpty else { return }
        guard gateway?.state == .ready else {
            // Nothing can go out offline: say so instead of a button that silently does nothing.
            bannerError = "Not connected. Your queued messages will send when \(machine?.label ?? "Hermes") is back."
            return
        }
        if isStreaming { await stop() } else { drainQueueIfIdle() }
    }

    /// True while a queued message is being submitted (claimed by drainQueueIfIdle).
    @ObservationIgnored private var queueSubmitting = false
    /// The queued message currently being submitted, so a failed submit can put it back.
    @ObservationIgnored private var submittingQueued: QueuedMessage?
    /// Whether that queued message's optimistic user + reply bubbles are in `messages`.
    @ObservationIgnored private var queuedBubblesAdded = false

    func removeQueued(_ id: QueuedMessage.ID) {
        queuedMessages.removeAll { $0.id == id }
    }

    /// Steer: slip a queued message into the reply that's running now, picked up at the bot's next
    /// step without stopping it (Hermes's `session.steer`). Text only. If the reply has already
    /// ended, it's sent as a normal message; if steering isn't possible, it stays queued.
    func steerQueued(_ id: QueuedMessage.ID) async {
        guard let q = queuedMessages.first(where: { $0.id == id }) else { return }
        guard q.attachments.isEmpty else {
            bannerError = "Photos and files can't be steered in. This one will send when the reply ends."
            return
        }
        guard isStreaming, let sid = runtimeID, let gateway, gateway.state == .ready else {
            if !isStreaming { removeQueued(id); await submit(text: q.text, files: []) }
            else { bannerError = "Not connected. It stays queued until \(machine?.label ?? "Hermes") is back." }
            return
        }
        removeQueued(id)
        Haptics.tap()
        do {
            // The session service only steers the run it names: the reply on screen, not a later one.
            var params: [String: Any] = ["session_id": sid, "text": q.text, "profile": bot.name]
            if let generation { params["execution_generation"] = generation }
            let res = try await gateway.request("session.steer", params)
            if res["status"]?.string == "rejected" {
                // The reply finished (or the bot couldn't take it mid-step): send it as a normal message.
                if isStreaming { queuedMessages.insert(q, at: 0) } else { await submit(text: q.text, files: []) }
            } else {
                var m = ChatMessage(role: .user, text: q.text)
                m.steered = true
                // Shown just above the live reply, where the bot picks it up.
                if let i = messages.lastIndex(where: { $0.role == .assistant && $0.isStreaming }) { messages.insert(m, at: i) }
                else { messages.append(m) }
            }
        } catch {
            queuedMessages.insert(q, at: 0)
            bannerError = (error as? GatewayClient.RPCError)?.code == 4010
                ? "\(bot.displayName) can't be steered mid-reply. It stays queued." : error.localizedDescription
        }
    }

    /// Sends the oldest queued message once nothing is streaming. The next one waits for that reply.
    private func drainQueueIfIdle() {
        // isLoading is only set while the first attach paints an empty chat; don't wait for it.
        guard !isStreaming, !queueSubmitting, !queuedMessages.isEmpty, !browser.running else { return }
        guard gateway?.state == .ready else { return }   // stays queued until we reconnect
        // Claim the turn now: the submit below starts in a new task, and a second drain
        // (turn end + reconnect) must not send the next queued message in the meantime.
        isStreaming = true
        queueSubmitting = true
        submittingQueued = queuedMessages.first
        let next = queuedMessages.removeFirst()
        Task {
            await submit(text: next.text, files: next.attachments, fromQueue: true)
            queueSubmitting = false
        }
    }

    func regenerateLast() async {
        guard !isStreaming, let lastUser = messages.last(where: { $0.role == .user }) else { return }
        await send(lastUser.text)
    }

    // MARK: Events

    func handle(_ event: GatewayClient.Event) {
        if let g = event.generation { generation = max(generation ?? g, g) }
        let p = event.payload
        switch event.type {
        case "message.start":
            if let tid = p["turn_id"]?.string {
                if finishedTurns.contains(tid) { return }      // replay of a finished turn
                currentTurn = tid
            }
            isStreaming = true
            if messages.last?.role != .assistant || messages.last?.isStreaming == false {
                var m = ChatMessage(role: .assistant, text: ""); m.isStreaming = true
                messages.append(m)
            }
        case "message.delta":
            if let tid = p["turn_id"]?.string, finishedTurns.contains(tid) { return }
            guard var t = p["text"]?.string, !t.isEmpty else { return }
            if let tid = p["turn_id"]?.string, let off = p["offset"]?.double {
                let key = "\(tid)#\(Int(p["segment"]?.double ?? 0))"
                let applied = appliedOffsets[key] ?? 0
                let len = t.utf16.count
                if Int(off) + len <= applied { return }                 // already have all of it
                if Int(off) < applied {                                 // overlap: keep only the new tail
                    let skip = applied - Int(off)
                    t = String(decoding: Array(t.utf16).dropFirst(skip), as: UTF16.self)
                }
                appliedOffsets[key] = Int(off) + len
            }
            mutateLast { m in
                if let s = m.thinkingStartedAt, m.thinkingDuration == nil { m.thinkingDuration = Date().timeIntervalSince(s) }
                m.text += t
            }
            statusLine = nil
        case "message.interim":
            guard p["already_streamed"]?.bool != true, let t = p["text"]?.string, !t.isEmpty else { return }
            mutateLast { m in m.text += (m.text.isEmpty ? "" : "\n\n") + t }
        case "reasoning.delta", "thinking.delta", "reasoning.available":
            let t = p["text"]?.string ?? ""
            mutateLast { m in
                if m.thinkingStartedAt == nil { m.thinkingStartedAt = Date() }
                m.reasoning += t
            }
        case "tool.start":
            let name = p["name"]?.string ?? "tool"
            guard name != "clarify" else { return }
            mutateLast { m in
                if let s = m.thinkingStartedAt, m.thinkingDuration == nil { m.thinkingDuration = Date().timeIntervalSince(s) }
                // `args` is the full call (the gateway sends it since the desktop shows it while the tool runs).
                m.tools.append(ToolActivity(id: p["tool_id"]?.string ?? UUID().uuidString, name: name,
                                            preview: p["preview"]?.string ?? p["context"]?.string ?? "", done: false,
                                            args: p["args"].map { ChatMessage.jsonString($0) } ?? ""))
            }
            statusLine = "Using \(Self.friendlyToolName(name))…"
        case "tool.complete":
            let tid = p["tool_id"]?.string
            mutateLast { m in
                if let i = m.tools.lastIndex(where: { $0.id == tid || (!$0.done && $0.name == p["name"]?.string) }) {
                    m.tools[i].done = true
                    if m.tools[i].preview.isEmpty, let s = p["summary"]?.string { m.tools[i].preview = s }
                    // The result says whether a write failed (artifacts skip failed calls).
                    if let r = p["result"] { m.tools[i].result = r.string ?? ChatMessage.jsonString(r) }
                    if m.tools[i].args.isEmpty, let a = p["args"] { m.tools[i].args = ChatMessage.jsonString(a) }
                }
            }
            statusLine = nil
            syncArtifacts(live: true)
        case "status.update":
            let kind = p["kind"]?.string ?? ""
            if ["status", "compacting", "lifecycle", "process"].contains(kind), let t = p["text"]?.string, !t.isEmpty {
                statusLine = t
            }
        case "message.complete":
            if let tid = currentTurn {
                if finishedTurns.contains(tid) { return }
                finishedTurns.insert(tid)
                currentTurn = nil
            } else if !isStreaming {
                return                                           // stray replayed completion
            }
            let finalText: String = p["text"]?.string ?? (p["text"] ?? .null).messageText
            mutateLast { m in
                if m.text.isEmpty && !finalText.isEmpty && p["response_reused"]?.bool != true { m.text = finalText }
                if m.reasoning.isEmpty, let r = p["reasoning"]?.string { m.reasoning = r }
                if let err = p["error"]?.string, !err.isEmpty { m.errorText = err }
                else if p["status"]?.string == "interrupted" && m.text.isEmpty && m.tools.isEmpty { m.errorText = "Stopped." }
                m.tools = m.tools.map { var t = $0; t.done = true; return t }
                m.isStreaming = false
            }
            let reply = messages.last(where: { $0.role == .assistant })?.text ?? finalText
            let browserActions = carMode || p["status"]?.string == "interrupted" || p["error"]?.string?.isEmpty == false
                ? nil : BrowserProtocol.actions(in: reply)
            onReplyComplete?(reply, p["error"]?.string)
            if p["status"]?.string != "interrupted", p["error"]?.string?.isEmpty != false, p["response_reused"]?.bool != true {
                saveSpaceReply(reply)
            }
            clearSpaceRequest()
            finishTurn()
            Haptics.success()
            speakReplyIfNeeded()
            // Repaint from the stored transcript: the authoritative trace, including turns and
            // messages sent from the Webapp, Desktop or the CLI while this screen was open.
            Task {
                await reloadTranscript()
                // The reply ended with a browser block: run it (your queued messages win).
                if let browserActions, queuedMessages.isEmpty, !isStreaming { browser.handle(browserActions) }
                drainQueueIfIdle()
                await machine?.loadBots()
            }
        case "session.title":
            if isSideChat, let t = p["title"]?.string, !t.isEmpty { title = t }
        case "error":
            bannerError = p["message"]?.string ?? "Hermes hit an error."
            if isStreaming { fail(bannerError ?? "") }
        case "approval.request", "clarify.request": Haptics.warning()
        default: break
        }
    }

    func handle(_ req: GatewayClient.ServerRequest) {
        if let secure = SecureRequest(method: req.method, params: req.params, rpcID: req.id) {
            // A newer prompt replaces an older one; the older one gets an explicit "skipped".
            if let old = secureRequest { gateway?.respond(to: old.rpcID, result: ["value": ""]) }
            secureRequest = secure
            Haptics.warning()
            return
        }
    }

    /// Answers the open masked prompt. `nil` / empty means the user declined. The value goes out in the
    /// JSON-RPC response only: it's never stored, logged or added to the transcript.
    func answerSecure(_ value: String?) {
        guard let req = secureRequest else { return }
        secureRequest = nil
        gateway?.respond(to: req.rpcID, result: ["value": value ?? ""])
    }

    // MARK: Voice

    /// Dictate into the composer (tap mic again to stop).
    func toggleDictation() async {
        let v = Voice.shared
        if v.isListening || v.isStarting { v.stopListening(); return }
        let base = draft.isEmpty ? "" : draft + " "
        let token = dictationToken
        await v.startListening(autoStopAfterPause: false,
                               partial: { [weak self] t in
                                   guard let self, self.dictationToken == token else { return }
                                   self.draft = base + t
                               },
                               finished: { _ in })
    }

    /// Hands-free: listen, send after a pause, speak the reply, listen again.
    func toggleConversation() async {
        let v = Voice.shared
        if v.conversationMode {
            v.cancelListening()
            v.stopSpeaking()
            return
        }
        guard !isStreaming else { return }
        if v.isListening || v.isStarting { v.cancelListening() }
        v.conversationMode = true
        await listenAndSend()
    }

    private func listenAndSend() async {
        let v = Voice.shared
        guard v.conversationMode, !isStreaming else { return }
        let token = dictationToken
        await v.startListening(autoStopAfterPause: true,
                               partial: { [weak self] t in
                                   guard let self, self.dictationToken == token else { return }
                                   self.draft = t
                               },
                               finished: { [weak self] text in
                                   guard let self else { return }
                                   if text.isEmpty { v.conversationMode = false; return }
                                   Task { await self.send(text) }
                               })
    }

    private func speakReplyIfNeeded() {
        let v = Voice.shared
        guard !carMode, v.conversationMode || v.readAloud, let reply = messages.last(where: { $0.role == .assistant })?.text else { return }
        v.speak(reply) { [weak self] in
            guard v.conversationMode else { return }
            Task { await self?.listenAndSend() }
        }
    }

    // MARK: Helpers

    private func finishTurn() {
        isStreaming = false
        statusLine = nil
        mutateLast { $0.isStreaming = false }
        if let m = machine, m.cacheID == cacheID, let sid = transcriptID {
            m.alerts.pulse.ingest(m,bot,sid,messages)
        }
    }

    private func fail(_ message: String) {
        clearSpaceRequest()
        mutateLast { m in
            m.isStreaming = false
            m.errorText = message
        }
        isStreaming = false
        statusLine = nil
        Haptics.warning()
        onReplyComplete?("", message)
        if let q = submittingQueued {
            // A queued message that couldn't be sent goes back to the front of the queue
            // instead of being lost, and its optimistic bubbles are removed. It waits for
            // "Send now" or the next reply to end, so a failing connection isn't retried in a loop.
            submittingQueued = nil
            queuedMessages.insert(q, at: 0)
            if queuedBubblesAdded, let i = messages.lastIndex(where: { $0.role == .user }) { messages.removeSubrange(i...) }
            queuedBubblesAdded = false
        } else {
            // The reply ended with an error: still send what was queued after it.
            drainQueueIfIdle()
        }
    }

    private func mutateLast(_ f: (inout ChatMessage) -> Void) {
        guard let i = messages.lastIndex(where: { $0.role == .assistant }) else { return }
        f(&messages[i])
    }

    nonisolated static func friendlyToolName(_ raw: String) -> String {
        let map = ["terminal": "terminal", "web_search": "web search", "web_extract": "web reader",
                   "read_file": "file reader", "write_file": "file writer", "patch": "editor",
                   "search_files": "file search", "browser_navigate": "browser", "memory": "memory",
                   "skill_view": "skills", "delegate_task": "sub-agent", "execute_code": "code runner",
                   "vision_analyze": "vision", "todo": "to-do list", "cronjob": "routines"]
        return map[raw] ?? raw.replacingOccurrences(of: "_", with: " ")
    }
}

/// A message typed while a reply was streaming, waiting to be sent.
struct QueuedMessage: Identifiable, Hashable {
    let id = UUID()
    let text: String
    let attachments: [PendingAttachment]

    var preview: String {
        if !text.isEmpty { return text }
        return attachments.map(\.filename).joined(separator: ", ")
    }
}
