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

    var messages: [ChatMessage] = []
    var isLoading = false
    var isStreaming = false
    var statusLine: String?
    var bannerError: String?
    var pendingApproval: PendingApproval?
    var pendingClarify: PendingClarify?
    /// The answer the user just gave to a clarify card, shown until the turn moves on.
    var clarifyReceipt: ClarifyReceipt?
    /// Server requests we already answered, so a resume snapshot taken before the gateway settled
    /// them can't bring the card back.
    @ObservationIgnored private var answeredRequests: Set<String> = []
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
    /// Set while CarPlay drives this chat: messages carry the car note, browser control is off, and
    /// CarPlay speaks the reply (onReplyComplete gets the reply text and any error).
    @ObservationIgnored var carMode = false
    @ObservationIgnored var onReplyComplete: ((String, String?) -> Void)?

    var draft = ""
    /// Bumped on every send, so a dictation result that arrives late can't refill the box.
    @ObservationIgnored private var dictationToken = 0
    var attachments: [PendingAttachment] = []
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

    init(machine: Machine, bot: Bot, sideSessionID: String? = nil, isSideChat: Bool = false) {
        self.machine = machine
        self.bot = bot
        self.isSideChat = isSideChat
        requestedSessionID = sideSessionID
        id = bot.id + (sideSessionID ?? (isSideChat ? "#new" : ""))
        storedID = sideSessionID
        title = isSideChat ? "New chat" : bot.displayName
        modelLabel = bot.model ?? "Default model"
        browser = BrowserAgent(chatID: id)
        browser.onResult = { [weak self] text in Task { await self?.submitHidden(text) } }
    }

    private var gateway: GatewayClient? { machine?.gateway }
    private var canonical: Bool { gateway?.canonical ?? false }

    func owns(sessionID: String) -> Bool { sessionID == runtimeID || sessionID == storedID }

    /// Mid-reply sends are allowed: they're queued (see `queuedMessages`).
    var canSend: Bool {
        !isLoading &&
            (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    // MARK: Attach / create

    /// The stored id whose transcript this chat shows (Bot Chat registry row, or the side chat).
    private var transcriptID: String? {
        if isSideChat { return storedID }
        let target = machine?.bot(named: bot.name) ?? bot
        return target.canonicalSessionID ?? target.canonicalResolvedID ?? storedID
    }

    /// Subscribe this socket to the chat (`session.resume`, so live events reach us and the
    /// runtime id is known), then paint the full stored transcript the way the Webapp does.
    /// Safe to call repeatedly: on open, on reconnect, after every turn.
    func attach() async {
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
            Log.chat("attach \(bot.name) resume=\(resumeID) runtime=\(runtimeID ?? "-") stored=\(storedID ?? "-") running=\(isStreaming)")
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
            Log.chat("attach \(bot.name) FAILED: \(error.localizedDescription)")
            bannerError = error.localizedDescription
        }
    }

    /// Re-read the stored transcript (full trace, compacted history included).
    func reloadTranscript() async {
        guard let machine, let sid = transcriptID else { return }
        do {
            let page = try await machine.transcript(sessionID: sid, bot: bot)
            let fresh = ChatMessage.fromTranscript(page.rows)
            Log.chat("transcript \(sid): \(page.rows.count) rows -> \(fresh.count) messages")
            // Never swap a visible conversation for an empty or shorter page mid-flight.
            if !fresh.isEmpty, fresh.count >= messages.filter({ !$0.isStreaming }).count || !isStreaming {
                let live = isStreaming ? messages.last.flatMap { $0.isStreaming ? $0 : nil } : nil
                messages = fresh + (live.map { [$0] } ?? [])
                syncArtifacts(live: false)
            }
            earlierCursor = page.earlier
        } catch {
            Log.chat("transcript \(sid) FAILED: \(error.localizedDescription)")
            // Older gateways without the REST transcript: fall back to the resume snapshot.
            guard let gateway, let rid = runtimeID ?? storedID else { return }
            var params: [String: Any] = ["session_id": rid, "profile": bot.name, "source": "gui"]
            if !canonical { params["inline_images"] = false }
            if let snap = try? await gateway.request("session.resume", params) {
                adopt(snapshot: snap)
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
        if let machine, let key = transcriptID ?? runtimeID { artifacts.bind(machineID: machine.id, key: key) }
        let fetch = artifacts.ingest(tools ?? messages.flatMap(\.tools), cwd: workspaceDir, live: live, older: older)
        if !live { syncPinnedPlans() }
        guard live, !fetch.isEmpty, let machine else { return }
        let profile = bot.name
        Task { [weak self] in
            for path in fetch {
                guard let f = try? await machine.readText(path: path, profile: profile), !f.binary else { continue }
                self?.artifacts.recordRead(path, text: f.text, truncated: f.truncated)
            }
        }
    }

    @ObservationIgnored private var plansCheckedAt: Date?

    /// Plans Hermes pinned on the machine (<profile home>/plans/PINNED, one path per line). A cron tick
    /// writes them, not this chat, so the tool-call scan never sees them; they're pinned here instead.
    private func syncPinnedPlans() {
        guard let machine, artifacts.key != nil else { return }
        let focusing = PushService.shared.pendingFocus != nil
        if !focusing, let t = plansCheckedAt, Date().timeIntervalSince(t) < 20 { return }
        plansCheckedAt = Date()
        let profile = bot.name
        let index = (bot.path.isEmpty ? "~/.hermes" : bot.path) + "/plans/PINNED"
        Task { [weak self] in
            guard let f = try? await machine.readText(path: index, profile: profile), !f.binary else { return }
            let paths = f.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") && $0.lowercased().hasSuffix(".md") }
            for p in paths {
                guard let self else { return }
                let added = self.artifacts.pin(p)
                let have = self.artifacts.artifacts.first(where: { $0.path == p })?.current != nil
                if added || !have, let t = try? await machine.readText(path: p, profile: profile), !t.binary {
                    self.artifacts.recordRead(p, text: t.text, truncated: t.truncated)
                }
            }
            if !paths.isEmpty { PushService.shared.askIfUndetermined() }   // first plan pinned: alerts matter now
            self?.consumePushFocus()
        }
    }

    /// A tapped plan alert landed on this chat: re-read PINNED now (skip the 20 s throttle) and open it.
    func applyPushFocus() {
        guard PushService.shared.pendingFocus != nil else { return }
        if !consumePushFocus() { plansCheckedAt = nil; syncPinnedPlans() }
    }

    /// Open the alert's plan in the panel with its step highlighted (and approved, for the Approve action).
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
        // Prompts still waiting from before we attached
        for p in snap["prompts"]?.array ?? [] {
            let pid = p["prompt_id"]?.string ?? UUID().uuidString
            let gen = p["execution_generation"]?.double.map { Int($0) }
            if p["kind"]?.string == "clarify" {
                pendingClarify = PendingClarify(promptID: pid, params: p, rpcID: nil, generation: gen)
            } else {
                pendingApproval = PendingApproval(promptID: pid, params: p, rpcID: nil, generation: gen)
            }
        }
        // Server→client requests (approval, clarify) still unanswered. The gateway doesn't resend the
        // request frame to a client that reconnects: it lists them here, and the client has to show
        // them again. Without this the agent sits parked on the question until its timeout.
        for r in snap["open_requests"]?.array ?? [] {
            guard let method = r["method"]?.string, method == "clarify" || method == "approval",
                  let id = r["id"] else { continue }
            let rid = id.string ?? UUID().uuidString
            let params = r["params"] ?? .null
            if method == "clarify" {
                guard pendingClarify?.id != rid, !answeredRequests.contains(rid) else { continue }
                clarifyReceipt = nil
                pendingClarify = PendingClarify(promptID: rid, params: params, rpcID: id, generation: nil)
            } else {
                let aid = params["request_id"]?.string ?? rid
                guard pendingApproval?.id != aid, !answeredRequests.contains(rid) else { continue }
                pendingApproval = PendingApproval(promptID: aid, params: params, rpcID: id, generation: nil)
            }
        }
    }

    // MARK: Sending

    func send(_ override: String? = nil) async {
        let text = (override ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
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
        if let c = pendingClarify {
            // A parked question owns the turn: the agent is blocked on it, so a message queued behind
            // it would only go out after the question times out. Typing is a custom answer to a
            // single question; anything else (several questions, a file) skips it first.
            if c.questions.count == 1, files.isEmpty, !text.isEmpty {
                await answerClarify([c.questions[0].qid: text])
                return
            }
            await answerClarify([:])
        }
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
            let addsProtocol = !browserProtocolSent && !carMode
            if addsProtocol { promptText += BrowserProtocol.preamble }
            if carMode { promptText += CarProtocol.note }
            var params: [String: Any] = ["session_id": sid, "text": promptText,
                                         "profile": bot.name]
            if canonical {
                params["submission_id"] = UUID().uuidString.lowercased()
                if !attached.isEmpty { params["attachments"] = attached }
            }
            if fromQueue { params["queued"] = true }
            Log.chat("submit -> runtime=\(sid) stored=\(storedID ?? "-") canonical=\(canonical) queued=\(fromQueue)")
            let res = try await gateway.request("prompt.submit", params)
            if let g = res["execution_generation"]?.double { generation = Int(g) }
            if addsProtocol { browserProtocolSent = true }
            Log.chat("submit ok: \(Log.brief(res))")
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
        if pendingClarify != nil {
            // The bot is parked on a question, so a steered message wouldn't be picked up until it
            // times out. One question: the queued text is its answer. Otherwise leave it queued.
            guard pendingClarify?.questions.count == 1, q.attachments.isEmpty else {
                bannerError = "Answer the question first. This message stays queued."
                return
            }
            removeQueued(id)
            // Answer directly: send() would also clear whatever is typed in the composer.
            if let qid = pendingClarify?.questions.first?.qid { await answerClarify([qid: q.text]) }
            return
        }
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
        if event.type != "message.delta" && event.type != "reasoning.delta" {
            Log.chat("event \(event.type) sid=\(event.sessionID ?? "-") turn=\(event.payload["turn_id"]?.string ?? "-") msgs=\(messages.count)")
        }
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
            finishTurn()
            Haptics.success()
            speakReplyIfNeeded()
            onReplyComplete?(reply, p["error"]?.string)
            // Repaint from the stored transcript: the authoritative trace, including turns and
            // messages sent from the Webapp, Desktop or the CLI while this screen was open.
            Task {
                await reloadTranscript()
                // The reply ended with a browser block: run it (your queued messages win).
                if let browserActions, queuedMessages.isEmpty { browser.handle(browserActions) }
                drainQueueIfIdle()
                await machine?.loadBots()
            }
        case "session.title":
            if isSideChat, let t = p["title"]?.string, !t.isEmpty { title = t }
        case "error":
            bannerError = p["message"]?.string ?? "Hermes hit an error."
            if isStreaming { fail(bannerError ?? "") }
        case "approval.request":
            let pid = p["prompt_id"]?.string ?? p["request_id"]?.string ?? UUID().uuidString
            pendingApproval = PendingApproval(promptID: pid, params: p, rpcID: nil,
                                              generation: event.generation ?? generation)
            Haptics.warning()
        case "clarify.request":
            let pid = p["prompt_id"]?.string ?? UUID().uuidString
            clarifyReceipt = nil
            pendingClarify = PendingClarify(promptID: pid, params: p, rpcID: nil,
                                            generation: event.generation ?? generation)
            Haptics.warning()
        case "approval.cancelled":
            pendingApproval = nil
        case "request.cancel":
            let rid = p["id"]?.string
            if pendingApproval?.id == rid { pendingApproval = nil }
            if pendingClarify?.id == rid { pendingClarify = nil }
        default:
            if event.type.hasSuffix(".settled"), let pid = p["prompt_id"]?.string {
                if pendingApproval?.id == pid { pendingApproval = nil }
                if pendingClarify?.id == pid { pendingClarify = nil }
            }
        }
    }

    /// Legacy wire: approval / clarify arrive as server→client requests.
    func handle(_ req: GatewayClient.ServerRequest) {
        if let secure = SecureRequest(method: req.method, params: req.params, rpcID: req.id) {
            // A newer prompt replaces an older one; the older one gets an explicit "skipped".
            if let old = secureRequest { gateway?.respond(to: old.rpcID, result: ["value": ""]) }
            secureRequest = secure
            Haptics.warning()
            return
        }
        let rid = req.id.string ?? UUID().uuidString
        if req.method == "approval" {
            pendingApproval = PendingApproval(promptID: req.params["request_id"]?.string ?? rid,
                                              params: req.params, rpcID: req.id, generation: nil)
        } else {
            clarifyReceipt = nil
            pendingClarify = PendingClarify(promptID: rid, params: req.params, rpcID: req.id, generation: nil)
        }
        Haptics.warning()
    }

    /// Answers the open masked prompt. `nil` / empty means the user declined. The value goes out in the
    /// JSON-RPC response only: it's never stored, logged or added to the transcript.
    func answerSecure(_ value: String?) {
        guard let req = secureRequest else { return }
        secureRequest = nil
        gateway?.respond(to: req.rpcID, result: ["value": value ?? ""])
        Log.chat("answered a masked prompt (\(value?.isEmpty == false ? "sent" : "declined"))")
    }

    func answerApproval(_ choice: String) async {
        guard let a = pendingApproval, let gateway, let sid = runtimeID else { return }
        pendingApproval = nil
        if let rpc = a.rpcID {
            gateway.respond(to: rpc, result: ["choice": choice])
            return
        }
        do {
            try await gateway.request("approval.respond", [
                "session_id": sid, "profile": bot.name, "prompt_id": a.id,
                "execution_generation": a.generation ?? generation ?? 0, "choice": choice,
            ])
        } catch { bannerError = error.localizedDescription }
    }

    func answerClarify(_ answers: [String: String]) async {
        guard let c = pendingClarify, let gateway, let sid = runtimeID else { return }
        pendingClarify = nil
        answeredRequests.insert(c.id)
        // An empty set is "skip": nothing to show back.
        clarifyReceipt = answers.isEmpty ? nil : ClarifyReceipt(questions: c.questions, answers: answers)
        if let rpc = c.rpcID {
            gateway.respond(to: rpc, result: ["answers": answers, "outcome": "submitted"])
            return
        }
        do {
            try await gateway.request("clarify.respond", [
                "session_id": sid, "profile": bot.name, "prompt_id": c.id,
                "execution_generation": c.generation ?? generation ?? 0,
                "answer": answers.values.first ?? "",
            ])
        } catch { bannerError = error.localizedDescription }
    }

    // MARK: Voice

    /// Dictate into the composer (tap mic again to stop).
    func toggleDictation() async {
        let v = Voice.shared
        if v.isListening { v.stopListening(); return }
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
            v.conversationMode = false
            v.stopListening()
            v.stopSpeaking()
            return
        }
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
        clarifyReceipt = nil
        isStreaming = false
        statusLine = nil
        mutateLast { $0.isStreaming = false }
    }

    private func fail(_ message: String) {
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
