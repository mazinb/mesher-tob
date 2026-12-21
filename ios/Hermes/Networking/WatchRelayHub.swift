import Foundation
import WatchConnectivity
import AVFAudio

/// Phone-side half of the watch voice pipeline (watch-companion S4). Receives the
/// voice clip the watch records, transcribes it ON THE BOX (whisper.cpp :8150 —
/// never on-device speech), sends the transcript through the machine's gateway as
/// a fresh chat turn, and relays the finished reply back to the watch.
///
/// Wire shapes live in WatchRelayMessages.swift (shared, both targets); this type
/// only moves bytes and drives the existing gateway RPCs (`session.create` +
/// `prompt.submit`, reply arrives as the `message.complete` event, fanned out from
/// `AppStore.route`). The whisper endpoint is derived from the machine's own
/// address — same box, known static port.
@MainActor
final class WatchRelayHub: NSObject, WCSessionDelegate {
    static let shared = WatchRelayHub()
    /// Where the box's whisper.cpp server listens (verified: POST /v1/audio/transcriptions, multipart `file`, JSON `{text}`).
    static let whisperPort = 8150
    /// UserDefaults key for the spoken-reply opt-in (Settings → Voice). Default ON:
    /// the watch screen is tiny, the phone speaker is the natural outbound channel.
    static let speakRepliesKey = "watch.speakReplies"

    private let synthesizer = AVSpeechSynthesizer()

    private var activated = false
    /// gateway session id → the watch turn awaiting its reply.
    private var pending: [String: PendingReply] = [:]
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
            deliver(reply.isEmpty ? "(empty reply)" : reply, transcript: p?.transcript)
        case "error":
            pending.removeValue(forKey: sid)
            deliver("Hermes hit an error on the box.", transcript: nil)
        default:
            break
        }
    }

    // MARK: clip → transcript → agent → watch

    private func handleClip(at url: URL) {
        guard let machine = AppStore.shared.machines.first(where: { $0.isConnected }) else {
            deliver("No connected Hermes machine — try again once the phone is online.", transcript: nil)
            return
        }
        Task {
            await run(machine: machine, clip: url)
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func run(machine: Machine, clip: URL) async {
        do {
            let transcript = try await Self.transcribe(clip, baseURL: machine.url)
            guard !transcript.isEmpty else {
                deliver("Couldn't hear anything in that clip.", transcript: nil)
                return
            }
            // Fresh dedicated chat per utterance (chat-is-the-editor law): same
            // session.create/prompt.submit pair BotChat uses, minimal params.
            var create: [String: Any] = ["profile": Self.profile(on: machine), "follow_profile_config": true]
            if machine.gateway.canonical {
                create["request_id"] = UUID().uuidString.lowercased()
                create["source"] = "gui"
            }
            guard let sid = try await machine.gateway.request("session.create", create)["session_id"]?.string else {
                throw GatewayClient.RPCError(code: -1, message: "Hermes didn't open a chat for the watch turn.")
            }
            pending[sid] = PendingReply(transcript: transcript)
            var submit: [String: Any] = ["session_id": sid, "text": transcript, "profile": Self.profile(on: machine)]
            if machine.gateway.canonical { submit["submission_id"] = UUID().uuidString.lowercased() }
            _ = try await machine.gateway.request("prompt.submit", submit)
        } catch {
            pending = [:]
            deliver("Watch relay failed: \(error.localizedDescription)", transcript: nil)
        }
    }

    /// The bot whose chat the watch talks to: first roster entry, else the sole profile.
    private static func profile(on machine: Machine) -> String {
        machine.bots.first?.name ?? "hermes"
    }

    private func deliver(_ reply: String, transcript: String?) {
        var msg = WatchRelayMessage(kind: .agentReply, text: reply)
        msg.transcript = transcript
        guard let data = try? JSONEncoder().encode(msg),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let session = WCSession.isSupported() ? WCSession.default : nil
        guard let session, session.activationState == .activated, session.isReachable else { return }
        session.sendMessage(dict, replyHandler: nil, errorHandler: nil)
        speak(reply)
    }

    // MARK: spoken replies (phone TTS relay)

    /// Reads the agent's reply aloud on the phone — the outbound half of the watch
    /// voice loop (watch mic in, phone speaker out). Opt out in Settings → Voice.
    private func speak(_ text: String) {
        guard UserDefaults.standard.object(forKey: Self.speakRepliesKey) as? Bool ?? true else { return }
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

    // MARK: whisper.cpp (on the box)

    /// POST multipart to the box's whisper server; returns the `text` field.
    static func transcribe(_ clip: URL, baseURL: URL) async throws -> String {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        comps.port = whisperPort
        guard let endpoint = comps.url else {
            throw GatewayClient.RPCError(code: -1, message: "Bad machine address")
        }
        var req = URLRequest(url: endpoint.appendingPathComponent("v1/audio/transcriptions"))
        req.httpMethod = "POST"
        req.timeoutInterval = 120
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
        guard activationState == .activated else { return }
        Task { @MainActor in self.refreshGlance() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate() // re-activate so the remaining watch hops over
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let kind = file.metadata?["kind"] as? String
        guard kind == WatchRelayKind.voiceClip.rawValue else { return }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("watch-clip-\(UUID().uuidString).m4a")
        try? FileManager.default.moveItem(at: file.fileURL, to: tmp)
        Task { @MainActor in self.handleClip(at: tmp) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        // Watch→phone envelope: task quick-capture/toggle and the watch's push token;
        // voice rides as a file (didReceive above).
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: []),
              let msg = try? JSONDecoder().decode(WatchRelayMessage.self, from: data) else { return }
        Task { @MainActor in self.handle(msg) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        Task { @MainActor in self.refreshGlance() }
    }

    /// One decoded watch→phone envelope.
    private func handle(_ msg: WatchRelayMessage) {
        switch msg.kind {
        case .taskCreate:
            Task { await createTask(msg.text ?? "") }
        case .taskToggle:
            Task { await toggleTask(msg.text ?? "") }
        case .pushToken:
            if let token = msg.text, !token.isEmpty { PushService.shared.relayWatchToken(token) }
        case .voiceClip, .agentReply, .glance:
            break // voice rides as a file; the others are phone→watch
        }
    }
}

// MARK: - Watch task relay + glance (watch-companion S5)

extension WatchRelayHub {
    /// The machine+bot every watch write rides: connected machine, default bot —
    /// the same resolution PushService uses for devices.json.
    private func relayTarget() -> (Machine, Bot)? {
        let machine = AppStore.shared.machines.first(where: \.isConnected) ?? AppStore.shared.machines.first
        guard let machine else { return nil }
        guard let bot = machine.bots.first(where: \.isDefault) ?? machine.bots.first else { return nil }
        return (machine, bot)
    }

    static func home(_ bot: Bot) -> String {
        bot.path.isEmpty ? "~/.hermes" : bot.path
    }

    // MARK: task create (engine contract: console/task-requests/*.json, drained by curator run_once)

    func createTask(_ raw: String) async {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let (machine, bot) = relayTarget() else { return }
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

    func toggleTask(_ id: String) async {
        let id = id.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty, let (machine, bot) = relayTarget() else { return }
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
            guard let self, let (machine, bot) = relayTarget() else { return }
            async let tasks = Self.glanceTasks(machine: machine, bot: bot)
            async let plans = Self.glancePlans(machine: machine, bot: bot)
            await self.publish(WatchGlanceSnapshot(tasks: await tasks, plans: await plans))
        }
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
    private func publish(_ snapshot: WatchGlanceSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot),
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
