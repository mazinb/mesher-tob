import Foundation
import WatchConnectivity
import AVFAudio
import SwiftUI
import os

/// Phone-side half of the watch voice pipeline (watch-companion S4). Receives the
/// voice clip the watch records, transcribes it via the PUBLIC whisper route
/// (whisper.getzoro.com, same endpoint the watch's direct leg uses — never
/// on-device speech), sends the transcript through the machine's gateway as
/// a fresh chat turn, and relays the finished reply back to the watch.
/// Typed turns (slash commands from the watch Commands screen) arrive as
/// `.textTurn` envelopes and take the same submit path with no transcription.
///
/// Wire shapes live in WatchRelayMessages.swift (shared, both targets); this type
/// only moves bytes and drives the existing gateway RPCs (`session.create` +
/// `prompt.submit`, reply arrives as the `message.complete` event, fanned out from
/// `AppStore.route`). The whisper route is public and token-authenticated, so it
/// works wherever the phone has internet — the old box-LAN :8150 post failed
/// whenever the phone was off the home LAN (relay -1001 timeouts).
///
/// Delivery law (build-43 postmortem): a watch turn must survive every transient
/// break in the chain. The gateway leg retries until the connection returns, and
/// watch-bound messages are queued and re-sent — never dropped because the watch
/// wasn't reachable at the moment the reply was ready.
@MainActor
final class WatchRelayHub: NSObject, WCSessionDelegate {
    static let shared = WatchRelayHub()
    /// Public whisper route (verified: POST /v1/audio/transcriptions, multipart
    /// `file`, Bearer gateway token, JSON `{text}`). Same route the watch's
    /// direct leg uses (`GatewayDirect.whisperHost`); the proxy on the box
    /// (:8151) validates the token against the dashboard session, then
    /// forwards to whisper.cpp :8150. The phone posts here, not to the box
    /// LAN :8150 directly — the phone is often off the home LAN, and the
    /// LAN post timed out (-1001) on every relay attempt.
    static let whisperHost = "https://whisper.getzoro.com"
    /// UserDefaults key for the spoken-reply opt-in (Settings → Voice). Default
    /// OFF (build-45 feedback): the reply is text on the watch screen; speech is
    /// an explicit opt-in, not the default channel.
    static let speakRepliesKey = "watch.speakReplies"

    /// Static so the nonisolated WCSessionDelegate entry points can hop-log before
    /// any MainActor hop — a "never delivered" report must show whether the phone
    /// got the file at all, even if the hop downstream dies.
    private static let log = Logger(subsystem: "com.getzoro.localagent", category: "watchrelay")
    private let synthesizer = AVSpeechSynthesizer()

    private var activated = false
    /// gateway session id → the watch turn awaiting its reply.
    private var pending: [String: PendingReply] = [:]
    /// Watch-bound envelopes that outran the watch link; flushed on
    /// activation/reachability so a reply written offline still lands.
    private var outbox: [[String: Any]] = []
    /// Last time background gateway traffic triggered a glance refresh (S5): the
    /// snapshot is rebuilt at most every five minutes from ordinary activity, and
    /// immediately on reachability, activation and watch task actions.
    private var lastGlanceRefresh = Date.distantPast

    struct PendingReply {
        let transcript: String
    }

    func activate() {
        guard !activated else { return }
        activated = true
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // MARK: gateway event fan-out (hooked from AppStore.route)

    func absorb(_ event: GatewayClient.Event) {
        // The glance mirrors engine state; ordinary traffic is the cheapest hint
        // that plans/tasks moved. Throttled — the paths below are the real hooks.
        if event.type == "message.complete" {
            refreshGlanceIfQuiet()
        }
        guard let sid = event.sessionID, pending[sid] != nil else { return }
        switch event.type {
        case "message.complete":
            let p = pending.removeValue(forKey: sid)
            let reply = event.payload["text"]?.string ?? ""
            // Closes the relay loop: this reply belongs to a watch utterance.
            Self.log.info("hop gateway→phone: reply resolved for watch turn (session \(sid, privacy: .public))")
            deliver(reply.isEmpty ? "(empty reply)" : reply, transcript: p?.transcript)
        case "error":
            pending.removeValue(forKey: sid)
            deliver("Hermes hit an error on the box.", transcript: nil)
        default:
            break
        }
    }

    // MARK: clip → transcript → agent → watch

    private func handleClip(at url: URL, bot: String?) {
        Self.log.info("hop watch→phone: clip received (\(Self.byteCount(url), privacy: .public) bytes, bot \(bot ?? "default", privacy: .public))")
        Task {
            await relayClip(bot: bot, clip: url)
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// A typed watch turn (slash command from the Commands screen): the text
    /// IS the turn — no audio, no whisper. Same relayClip as a voice turn,
    /// with the transcript preset so the whisper leg is skipped.
    private func handleTextTurn(text: String, bot: String?) {
        Self.log.info("hop watch→phone: text turn received (\(text.prefix(60), privacy: .public), bot \(bot ?? "default", privacy: .public))")
        Task {
            await relayClip(bot: bot, clip: nil, presetTranscript: text)
        }
    }

    /// The whole watch turn, made idempotent against drops: wait for a connected
    /// machine, whisper the clip, then open the chat. Every gateway/whisper failure
    /// retries — a mid-relay WebSocket drop ("network connection lost") must never
    /// kill the turn; the watch simply stays `thinking` until it lands.
    private func relayClip(bot: String?, clip: URL?, presetTranscript: String? = nil) async {
        var transcript: String? = presetTranscript
        for attempt in 0..<8 {
            guard let machine = AppStore.shared.machines.first(where: \.isConnected) else {
                Self.log.warning("relay attempt \(attempt): no connected machine yet")
                if attempt == 7 { break }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                continue
            }
            var sid: String?
            do {
                if transcript == nil, let clip {
                    guard let token = machine.tokens?.accessToken, !token.isEmpty else {
                        throw GatewayClient.RPCError(code: -1, message: "No gateway token for whisper.")
                    }
                    Self.log.info("hop phone→gateway: uploading clip for transcription (public whisper)")
                    let heard = try await Self.transcribe(clip, token: token)
                    Self.log.info("hop phone→gateway: transcribed via public whisper (\(heard.count, privacy: .public) chars)")
                    // Silence/noise transcribes as bare punctuation (".", "…") —
                    // reject it here, before the transcript preview reaches the
                    // watch or the turn reaches the gateway.
                    guard Self.hasWords(heard) else {
                        Self.log.info("hop phone→gateway: rejecting empty transcript (silence/noise), no turn submitted")
                        deliver("Couldn't hear anything in that clip.", transcript: nil)
                        return
                    }
                    transcript = heard
                    // Hop phone→watch: show the user what was understood now, the
                    // reply follows when the agent finishes.
                    deliverTranscript(heard)
                } else if let presetTranscript, attempt == 0 {
                    // Typed turn: show the command as the user turn now, the
                    // reply follows when the agent finishes.
                    deliverTranscript(presetTranscript)
                }
                guard let transcript, !transcript.isEmpty else {
                    deliver("Couldn't hear anything in that clip.", transcript: nil)
                    return
                }
                Self.log.info("hop phone: transcribed, submitting to gateway as \(Self.botProfile(named: bot, on: machine), privacy: .public)")
                // Fresh dedicated chat per utterance (chat-is-the-editor law): same
                // session.create/prompt.submit pair BotChat uses, minimal params.
                var create: [String: Any] = ["profile": Self.botProfile(named: bot, on: machine), "follow_profile_config": true]
                if machine.gateway.canonical {
                    create["request_id"] = UUID().uuidString.lowercased()
                    create["source"] = "gui"
                }
                sid = try await machine.gateway.request("session.create", create)["session_id"]?.string
                guard let sid else {
                    throw GatewayClient.RPCError(code: -1, message: "Hermes didn't open a chat for the watch turn.")
                }
                pending[sid] = PendingReply(transcript: transcript)
                var submit: [String: Any] = ["session_id": sid, "text": transcript, "profile": Self.botProfile(named: bot, on: machine)]
                if machine.gateway.canonical { submit["submission_id"] = UUID().uuidString.lowercased() }
                _ = try await machine.gateway.request("prompt.submit", submit)
                Self.log.info("hop phone→gateway: user turn persisted in session, prompt submitted (session \(sid, privacy: .public), transcript \(transcript.prefix(60), privacy: .public))")
                return
            } catch {
                // Drop this attempt's registration; the retry opens a fresh chat.
                if let sid { pending.removeValue(forKey: sid) }
                Self.log.error("relay attempt \(attempt) failed: \(String(describing: error), privacy: .public)")
                if attempt == 7 { break }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        // Exhausted: tell the watch in one human line — the transcript the watch
        // already recorded still lands, so nothing the user said is lost.
        // A dead sign-in is not a lost connection: say so plainly, because the
        // fix is re-signing in on the phone, not waiting and retrying.
        Self.log.error("relay giving up; queuing failure notice to watch")
        let machine = AppStore.shared.machines.first
        if let m = machine, case .failed(let msg) = m.status, msg.contains("Sign-in expired") {
            deliver("Sign-in expired on the phone — sign in again in the Hermes app, then try the watch.", transcript: transcript)
        } else {
            deliver("Hermes lost the connection — ask again in a moment.", transcript: transcript)
        }
    }

    /// The bot whose chat the watch talks to: the watch's pick when the roster has
    /// it, else the default/first profile.
    static func botProfile(named: String?, on machine: Machine) -> String {
        if let named, !named.isEmpty, machine.bots.contains(where: { $0.name == named }) {
            return named
        }
        return machine.bots.first(where: \.isDefault)?.name ?? machine.bots.first?.name ?? "hermes"
    }

    private nonisolated static func byteCount(_ url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
    }

    // MARK: direct-leg bootstrap (watch → gateway without this phone in the path)

    /// Hands the watch the credentials for its own gateway socket: the same base
    /// URL + access token this app signed in with. Idempotent; re-sent on every
    /// activation / reachability / machine connect so a rotated token refreshes
    /// the watch silently — the envelope rides the ordinary queued relay.
    func pushGatewayCredentials() {
        let machine = AppStore.shared.machines.first(where: \.isConnected) ?? AppStore.shared.machines.first
        guard let machine, let token = machine.tokens?.accessToken, !token.isEmpty else { return }
        var msg = WatchRelayMessage(kind: .gatewayAuth, text: token)
        msg.host = machine.url.absoluteString
        Self.log.info("hop phone→watch: gateway credentials for the direct leg (\(machine.label, privacy: .public))")
        guard let data = try? JSONEncoder().encode(msg),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        enqueue(dict)
    }

    // MARK: watch-bound delivery (queued; never dropped)

    private func deliver(_ reply: String, transcript: String?) {
        var msg = WatchRelayMessage(kind: .agentReply, text: reply)
        msg.transcript = transcript
        guard let data = try? JSONEncoder().encode(msg),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        enqueue(dict)
        speak(reply)
    }

    /// Early push of just the transcript (kind `.transcript`): the watch renders
    /// the user's own words while the agent is still thinking.
    private func deliverTranscript(_ heard: String) {
        Self.log.info("hop phone→watch: transcript preview (\(heard.prefix(60), privacy: .public))")
        var msg = WatchRelayMessage(kind: .transcript)
        msg.transcript = heard
        guard let data = try? JSONEncoder().encode(msg),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        enqueue(dict)
    }

    /// Live-send when the watch is reachable, hand to WCSession's queue when not,
    /// and keep anything that outran both for the next flush.
    private func enqueue(_ dict: [String: Any]) {
        let session = WCSession.isSupported() ? WCSession.default : nil
        guard let session, session.activationState == .activated else {
            outbox.append(dict)
            return
        }
        if session.isReachable {
            sendOrRequeue(dict, session: session)
        } else {
            session.transferUserInfo(dict) // system-queued, delivered on watch check-in
        }
    }

    private func flushOutbox() {
        let session = WCSession.isSupported() ? WCSession.default : nil
        guard let session, session.activationState == .activated else { return }
        if !outbox.isEmpty {
            let queuedCount = outbox.count
            Self.log.info("hop phone→watch: flushing \(queuedCount, privacy: .public) queued envelope(s)")
        }
        while let dict = outbox.first {
            outbox.removeFirst()
            if session.isReachable {
                sendOrRequeue(dict, session: session)
            } else {
                session.transferUserInfo(dict)
            }
        }
    }

    /// A rejected live send goes to the back of the queue, not the void; the next
    /// activation/reachability flush takes it.
    private func sendOrRequeue(_ dict: [String: Any], session: WCSession) {
        session.sendMessage(dict, replyHandler: nil, errorHandler: { [weak self] _ in
            Task { @MainActor in
                self?.outbox.append(dict)
            }
        })
    }

    // MARK: spoken replies (phone TTS relay)

    /// Reads the agent's reply aloud on the phone — the outbound half of the watch
    /// voice loop (watch mic in, phone speaker out). Opt out in Settings → Voice.
    private func speak(_ text: String) {
        guard UserDefaults.standard.object(forKey: Self.speakRepliesKey) as? Bool ?? false else { return }
        let clean = Self.spokenText(from: text)
        guard !clean.isEmpty else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true, options: [])
        let utterance = AVSpeechUtterance(string: clean)
        utterance.voice = AVSpeechSynthesisVoice(language: Locale.current.identifier)
            ?? AVSpeechSynthesisVoice(language: "en-US")
        synthesizer.speak(utterance)
    }

    /// Replies are rendered for the screen (markdown, lists); strip the markup so
    /// the voice doesn't read asterisks and backticks.
    static func spokenText(from text: String) -> String {
        var s = text
        for marker in ["**", "__", "`", "### ", "## ", "# "] {
            s = s.replacingOccurrences(of: marker, with: "")
        }
        s = s.replacingOccurrences(of: "- ", with: "")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when the text carries real speech: after trimming, at least one
    /// letter or digit. Whisper turns silence/noise into "" or bare
    /// punctuation (".", "…", "..."), which must never become a turn.
    static func hasWords(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    // MARK: whisper via the public route (whisper.getzoro.com)

    /// POST multipart to the public whisper route; returns the `text` field.
    /// Same contract as `GatewayDirect.transcribe` (watch side): the proxy
    /// checks the gateway access token, then forwards to whisper.cpp :8150.
    static func transcribe(_ clip: URL, token: String) async throws -> String {
        guard let endpoint = URL(string: whisperHost + "/v1/audio/transcriptions") else {
            throw GatewayClient.RPCError(code: -1, message: "Bad whisper address")
        }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // Fast-fail: the box answers in seconds when healthy; a long stall
        // eats the watch's 60s turn watchdog before the relay can finish.
        req.timeoutInterval = 15
        let boundary = "hermes.watch.\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func part(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        part("response_format", "json")
        let audioData = try Data(contentsOf: clip)
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"clip.m4a\"\r\n")
        body.append("Content-Type: audio/mp4\r\n\r\n")
        body.append(audioData)
        body.append("\r\n--\(boundary)--\r\n")
        req.httpBody = body

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw GatewayClient.RPCError(code: -1, message: "Whisper server answered \(String(data: data, encoding: .utf8) ?? "nothing")")
        }
        let obj = try JSONSerialization.jsonObject(with: data)
        return (obj as? [String: Any])?["text"] as? String ?? ""
    }

    // MARK: WCSessionDelegate (phone side)

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let detail: String
        if let error {
            detail = "phone link activation: \(activationState.rawValue) error \(error.localizedDescription)"
        } else {
            detail = "phone link activation: \(activationState.rawValue)"
        }
        Self.log.info("\(detail, privacy: .public)")
        guard activationState == .activated else {
            if error != nil {
                // A failed activation stays failed forever unless poked; one retry.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    WCSession.default.activate()
                }
            }
            return
        }
        Task { @MainActor in
            self.flushOutbox()
            self.pushGatewayCredentials()
            self.refreshGlance()
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate() // re-activate so the remaining watch hops over
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let kind = file.metadata?["kind"] as? String
        let bot = file.metadata?["bot"] as? String
        // Hop log fires BEFORE anything can fail: background redelivery of a
        // watch clip must be visible even if the move below throws.
        Self.log.info("hop watch→phone: file delegate fired (kind \(kind ?? "nil", privacy: .public), \(Self.byteCount(file.fileURL), privacy: .public) bytes)")
        guard kind == WatchRelayKind.voiceClip.rawValue else { return }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("watch-clip-\(UUID().uuidString).m4a")
        do {
            try FileManager.default.moveItem(at: file.fileURL, to: tmp)
        } catch {
            // The delegate's copy is reclaimed on return; a failed move means the
            // clip is gone — say so instead of handing handleClip a dead URL.
            Self.log.error("hop watch→phone: clip move failed (\(error.localizedDescription, privacy: .public))")
            return
        }
        Task { @MainActor in self.handleClip(at: tmp, bot: bot) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        // Watch→phone envelope: task quick-capture/toggle and the watch's push token;
        // voice rides as a file (didReceive above).
        guard let msg = Self.relayMessage(from: message) else { return }
        Task { @MainActor in self.handle(msg) }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        // The watch queues envelopes here whenever a live send wasn't possible;
        // same decode, same handling — a queued task toggle is still a task toggle.
        guard let msg = Self.relayMessage(from: userInfo) else { return }
        Task { @MainActor in self.handle(msg) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        Task { @MainActor in
            self.flushOutbox()
            self.pushGatewayCredentials()
            self.refreshGlance()
        }
    }

    nonisolated static func relayMessage(from dict: [String: Any]) -> WatchRelayMessage? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let msg = try? JSONDecoder().decode(WatchRelayMessage.self, from: data) else { return nil }
        return msg
    }

    /// One decoded watch→phone envelope.
    private func handle(_ msg: WatchRelayMessage) {
        switch msg.kind {
        case .taskCreate:
            Task { await createTask(msg.text ?? "", bot: msg.target) }
        case .taskToggle:
            Task { await toggleTask(msg.text ?? "", bot: msg.target) }
        case .textTurn:
            if let text = msg.text, !text.isEmpty {
                handleTextTurn(text: text, bot: msg.target)
            }
        case .pushToken:
            if let token = msg.text, !token.isEmpty { PushService.shared.relayWatchToken(token) }
        case .requestGatewayAuth:
            // The watch has no (or a stale) direct-leg token: push the current
            // gateway credentials so its next turn can go direct.
            pushGatewayCredentials()
        case .diagnostic:
            // Watch-side breadcrumb: the watch mirrors its send progress here
            // because its own log is unreadable from the Mac. Log it and drop it.
            Self.log.info("hop watch→phone: diag: \(msg.text ?? "", privacy: .public)")
        case .voiceClip, .agentReply, .glance, .transcript, .gatewayAuth:
            break // voice rides as a file; the others are phone→watch (gatewayAuth is consumed watch-side)
        }
    }
}

// MARK: - Watch task relay + glance (watch-companion S5)

extension WatchRelayHub {
    /// The machine+bot every watch write rides: connected machine; the watch's
    /// chosen bot when the roster has it, else the default.
    private func relayTarget(preferred: String?) -> (Machine, Bot)? {
        let machine = AppStore.shared.machines.first(where: \.isConnected) ?? AppStore.shared.machines.first
        guard let machine else { return nil }
        let preferredName = Self.botProfile(named: preferred, on: machine)
        let bot = machine.bots.first(where: { $0.name == preferredName }) ?? machine.bots.first
        guard let bot else { return nil }
        return (machine, bot)
    }

    static func home(_ bot: Bot) -> String {
        bot.path.isEmpty ? "~/.hermes" : bot.path
    }

    // MARK: task create (engine contract: console/task-requests/*.json, drained by curator run_once)

    func createTask(_ raw: String, bot: String? = nil) async {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let (machine, bot) = relayTarget(preferred: bot) else { return }
        let dir = Self.home(bot) + "/curator/console/task-requests"
        let req: [String: Any] = [
            "title": String(title.prefix(200)),
            "source": "watch",
            "ts": ISO8601DateFormatter().string(from: Date()),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: req, options: [.prettyPrinted, .sortedKeys]) else { return }
        let name = "watch-" + UUID().uuidString.lowercased().prefix(8) + ".json"
        await machine.makeDirectory(path: dir, profile: bot.name)
        try? await machine.writeText(path: dir + "/" + name, text: String(decoding: data, as: UTF8.self) + "\n", profile: bot.name)
    }

    // MARK: task toggle (mirror of the engine's own mark_fed transition, plus done)

    func toggleTask(_ id: String, bot: String? = nil) async {
        let id = id.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty, let (machine, bot) = relayTarget(preferred: bot) else { return }
        let home = Self.home(bot)
        async let pendingRaw = Self.readFile(machine: machine, path: home + "/curator/state/tasks_pending.json", profile: bot.name)
        async let ledgerRaw = Self.readFile(machine: machine, path: home + "/curator/state/tasks.json", profile: bot.name)
        guard let pending = await pendingRaw, let ledger = await ledgerRaw,
              let (newPending, newLedger) = Self.toggled(pending: pending, ledger: ledger, id: id) else { return }
        try? await machine.writeText(path: home + "/curator/state/tasks_pending.json", text: JSONSerializationPretty(newPending), profile: bot.name)
        try? await machine.writeText(path: home + "/curator/state/tasks.json", text: JSONSerializationPretty(newLedger), profile: bot.name)
        await refreshGlance()
    }

    /// Pure heart of the toggle, mirroring `tasks_ingest.mark_fed` + a done status:
    /// pending id → consumed into the ledger as done; ledger id → done⇄fed flip.
    static func toggled(pending: [String: Any], ledger: [String: Any], id: String)
        -> (pending: [String: Any], ledger: [String: Any])? {
        var pending = pending
        var ledger = ledger
        var tasks = (pending["pending"] as? [String: Any]) ?? [:]
        if var task = tasks[id] as? [String: Any] {
            tasks.removeValue(forKey: id)
            task["status"] = "done"
            var fed = (ledger["tasks"] as? [String: Any]) ?? [:]
            fed[id] = task
            ledger["tasks"] = fed
            pending["pending"] = tasks
            return (pending, ledger)
        }
        var fed = (ledger["tasks"] as? [String: Any]) ?? [:]
        guard var task = fed[id] as? [String: Any] else { return nil }
        let done = (task["status"] as? String) == "done"
        task["status"] = done ? "fed" : "done"
        fed[id] = task
        ledger["tasks"] = fed
        return (pending, ledger)
    }

    static func readFile(machine: Machine, path: String, profile: String) async -> [String: Any]? {
        guard let f = try? await machine.readText(path: path, profile: profile), !f.binary,
              let data = f.text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    // MARK: glance (phone → watch applicationContext)

    private func refreshGlanceIfQuiet() {
        guard Date().timeIntervalSince(lastGlanceRefresh) > 300 else { return }
        refreshGlance()
    }

    /// Rebuilds the snapshot from engine state and pushes it to the watch. Fire and
    /// forget; the watch renders the last known snapshot until this lands.
    func refreshGlance() {
        lastGlanceRefresh = Date()
        Task { [weak self] in
            guard let self, let (machine, bot) = relayTarget(preferred: nil) else { return }
            async let tasks = Self.glanceTasks(machine: machine, bot: bot)
            async let plans = Self.glancePlans(machine: machine, bot: bot)
            let roster = Self.watchBots(on: machine)
            // Piggyback the direct-leg credentials on the glance: applicationContext
            // is the one phone->watch channel proven to arrive, so the watch gets
            // a fresh token even if the gatewayAuth userInfo never lands.
            let snap = WatchGlanceSnapshot(
                tasks: await tasks, plans: await plans, bots: roster,
                gatewayHost: machine.url.absoluteString,
                gatewayToken: machine.tokens?.accessToken)
            await self.publish(snap)
        }
    }

    /// The watch's bot-picker roster: who it may talk to, each with its face.
    /// The avatar is rendered here (phone-side) so the watch never needs the
    /// avatar machinery — a small PNG or nil, never a lookup on the watch.
    static func watchBots(on machine: Machine) -> [WatchBot] {
        machine.bots.prefix(6).map { bot in
            WatchBot(
                name: bot.name,
                displayName: bot.displayName.isEmpty ? bot.name.capitalized : bot.displayName,
                avatar: avatarPNG(for: bot, on: machine))
        }
    }

    /// The bot's face, exactly as `BotAvatar` draws it, rasterized small. nil on
    /// any failure — the watch falls back to its own mark, never a blank.
    static func avatarPNG(for bot: Bot, on machine: Machine) -> Data? {
        let content: AnyView
        if let img = machine.avatars[bot.name] {
            content = AnyView(Image(uiImage: img)
                .resizable().interpolation(.medium).scaledToFill())
        } else {
            content = AnyView(BotFace(shape: bot.shape, color: bot.accentRGB, size: 96))
        }
        for scale in [2.0, 1.0] {
            let renderer = ImageRenderer(content: content
                .frame(width: 96, height: 96)
                .clipShape(Circle()))
            renderer.scale = scale
            renderer.proposedSize = ProposedViewSize(width: 96, height: 96)
            guard let data = renderer.uiImage?.pngData() else { continue }
            if data.count <= 32_000 { return data }
        }
        return nil
    }

    /// Watch checklist rows: queued tasks are open, ledger tasks are done once the
    /// user (watch toggle) marked them so — the engine's own task store, no app copy.
    static func glanceTasks(machine: Machine, bot: Bot) async -> [WatchGlanceSnapshot.Task] {
        let home = Self.home(bot)
        async let pending = Self.readFile(machine: machine, path: home + "/curator/state/tasks_pending.json", profile: bot.name)
        async let ledger = Self.readFile(machine: machine, path: home + "/curator/state/tasks.json", profile: bot.name)
        var rows: [(ts: String, id: String, title: String, done: Bool)] = []
        func row(_ id: String, _ task: [String: Any], done: Bool) {
            let title = (task["title"] as? String).map { String($0.prefix(80)) } ?? ""
            guard !title.isEmpty else { return }
            rows.append((task["ts"] as? String ?? "", id, title, done))
        }
        if let p = await pending?["pending"] as? [String: Any] {
            for (id, t) in p { if let t = t as? [String: Any] { row(id, t, done: false) } }
        }
        if let l = await ledger?["tasks"] as? [String: Any] {
            for (id, t) in l { if let t = t as? [String: Any] { row(id, t, done: (t["status"] as? String) == "done") } }
        }
        return rows.sorted { $0.ts > $1.ts }.prefix(12)
            .map { WatchGlanceSnapshot.Task(id: $0.id, title: $0.title, done: $0.done) }
    }

    /// Pinned plans, parsed with the app's own PlanParser — the same files the
    /// plan panel reads, capped to what a glance can hold.
    static func glancePlans(machine: Machine, bot: Bot) async -> [WatchGlanceSnapshot.Plan] {
        guard let paths = try? await machine.pinnedPlans(profile: bot.name) else { return [] }
        var plans: [WatchGlanceSnapshot.Plan] = []
        for path in paths.prefix(3) {
            guard let f = try? await machine.readText(path: path, profile: bot.name), !f.binary,
                  let doc = PlanParser.parse(f.text) else { continue }
            plans.append(WatchGlanceSnapshot.Plan(
                id: doc.slug.isEmpty ? path : doc.slug,
                title: String(doc.title.prefix(60)),
                state: doc.state.rawValue,
                steps: doc.steps.prefix(8).map {
                    .init(id: $0.id, title: String($0.title.prefix(60)), status: $0.status.rawValue)
                }))
        }
        return plans
    }

    /// The watch treats the whole application context as one `WatchGlanceSnapshot`.
    /// The context budget is ~64KB: if the roster's avatars push it over, they go
    /// first (the watch falls back to its mark) — identity always survives.
    private func publish(_ snapshot: WatchGlanceSnapshot) {
        var snapshot = snapshot
        var data = try? JSONEncoder().encode(snapshot)
        if (data?.count ?? .max) > 56_000 {
            snapshot.bots = snapshot.bots.map { WatchBot(name: $0.name, displayName: $0.displayName, avatar: nil) }
            data = try? JSONEncoder().encode(snapshot)
        }
        guard let data,
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let session = WCSession.isSupported() ? WCSession.default : nil
        guard let session, session.activationState == .activated, session.isPaired else { return }
        try? session.updateApplicationContext(dict)
    }
}

/// The engine writes these stores sorted+indented; match it so diffs stay clean.
private func JSONSerializationPretty(_ obj: [String: Any]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return "" }
    return String(decoding: data, as: UTF8.self) + "\n"
}

private extension Data {
    mutating func append(_ string: String) {
        append(string.data(using: .utf8) ?? Data())
    }
}
