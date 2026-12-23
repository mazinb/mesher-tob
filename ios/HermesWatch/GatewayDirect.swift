import Foundation
import os

// The DIRECT watch→box leg: primary carrier of a watch turn, with the phone
// WCSession relay (`WatchLink.sendClip`) as the automatic fallback.
//
// Bootstrap with no watch-side account UI: the phone pushes this app's own
// gateway base URL + access token across the relay (`gatewayAuth` envelopes,
// refreshed on every activation/reachability/machine connect — `token` rotates
// are picked up with no user action). Credentials live in UserDefaults here.
//
// One turn, direct: open the gateway socket (`GatewayClient`, shared source —
// the exact RPCs the phone relay issues), whisper the clip on the box (:8150,
// same endpoint the phone's relay uses), `session.create` + `prompt.submit`, and
// the reply comes back over the same socket as a `message.complete` event.
//
// Failure law: if the socket can't reach `ready` within the connect budget, or
// direct fails `failureLimit` times in a row, the turn falls back to the phone
// relay silently — a broken direct path must never block the relay. The stored
// enable flag stays ON; the stand-down is session-scoped so a healthy later
// session tries direct again. The user only ever sees the ordinary status words.

@MainActor
final class GatewayDirect: ObservableObject {
    static let enabledKey = "watch.directEnabled" // master switch, default ON
    static let hostKey = "watch.directHost"
    static let tokenKey = "watch.directToken"
    /// Consecutive failures before direct stands down for this session.
    static let failureLimit = 3
    /// The public gateway host. The phone pairs to the box on Wi-Fi and pushes
    /// that LAN address across the relay - useless to the watch on cellular, and
    /// the box whisper port is unreachable through it anyway. Whenever the
    /// pushed host is private, the direct leg uses the public host instead.
    static let publicHost = "https://hermes.getzoro.com"
    /// Public whisper route: the box whisper server (:8150) has no tunnel
    /// route, so forcing port 8150 onto the public host fails. The tunnel
    /// exposes it as whisper.getzoro.com, fronted by an authenticating proxy
    /// that checks the gateway session token - same token as the socket.
    static let whisperHost = "https://whisper.getzoro.com"

    /// Seconds the socket gets to reach `ready` before the turn falls back.
    /// The watch's first WebSocket handshake is slow (cold, over the phone's
    /// link) and 6s never covered it — every turn gave up before the socket
    /// was ready. 15s still keeps the worst case to the relay fallback
    /// inside the 60s watchdog (15 connect + 15 whisper + 10 session.create
    /// = 40s). A connect still cooking when the budget expires keeps running
    /// in the background and may warm the socket for the NEXT turn.
    static let connectBudget: Double = 15
    /// How long to hold the socket for the agent's reply once the turn is
    /// submitted (the phone relay's watch side waits indefinitely; direct is
    /// bounded so a lost socket becomes a clean fallback/err, not a hang).
    static let replyTimeout: Double = 300

    static let log = Logger(subsystem: "com.getzoro.localagent", category: "watch.direct")

    /// Mirror of the watch-side hop log, sent to the phone as a `.diagnostic`
    /// envelope so the phone log shows the direct leg's progress even though
    /// the watch log itself is unreadable from the Mac. Wired by WatchStore.
    var onDiagnostic: (@MainActor (String) -> Void)?

    private func diag(_ text: String) { onDiagnostic?(text) }

    private let client = GatewayClient()
    private var connecting: Task<Void, Never>?
    private var replyWaiter: (sid: String, cont: CheckedContinuation<String, Error>)?
    private var replyTimeoutTask: Task<Void, Never>?
    private var consecutiveFailures = 0
    /// Session-scoped stand-down; cleared by the next fully-successful turn.
    private var disabledThisSession = false

    enum Outcome {
        case replied
        /// Never reached the gateway — the clip can be re-sent via the phone relay.
        case failedBeforeSubmit
        /// The turn IS on the gateway; a relay duplicate would double-post.
        case lostAfterSubmit
    }

    var isEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    var hasCredentials: Bool {
        host != nil && token != nil
    }

    /// True when the next turn should attempt the direct leg.
    var canTry: Bool {
        isEnabled && !disabledThisSession && hasCredentials
    }

    private var host: String? { UserDefaults.standard.string(forKey: Self.hostKey) }
    private var token: String? { UserDefaults.standard.string(forKey: Self.tokenKey) }

    /// The host the direct leg actually dials: the public gateway whenever the
    /// phone-pushed host is private (LAN / .local / loopback), the pushed host
    /// otherwise.
    private var effectiveHost: String? {
        guard let host else { return nil }
        guard let h = URL(string: host)?.host else { return host }
        if h == "localhost" || h.hasSuffix(".local") || Self.isPrivateIP(h) { return Self.publicHost }
        return host
    }

    private static func isPrivateIP(_ h: String) -> Bool {
        let parts = h.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 127 { return true }
        return false
    }

    init() {
        client.onEvent = { [weak self] event in
            Task { @MainActor in self?.absorb(event: event) }
        }
        client.onState = { [weak self] state in
            Task { @MainActor in
                guard let self, case .closed = state, let w = self.replyWaiter else { return }
                Self.log.info("direct socket closed mid-turn; reply wait ends")
                self.replyWaiter = nil
                self.replyTimeoutTask?.cancel()
                w.cont.resume(throwing: GatewayClient.RPCError(code: -2, message: "direct socket closed"))
            }
        }
    }

    /// Phone-pushed bootstrap / token refresh (relay kind `.gatewayAuth`).
    func absorb(host: String, token: String) {
        let changed = host != self.host || token != self.token
        UserDefaults.standard.set(host, forKey: Self.hostKey)
        UserDefaults.standard.set(token, forKey: Self.tokenKey)
        if changed {
            Self.log.info("direct leg: credentials stored/refreshed")
        }
        // Warm the socket in the background now, so a turn doesn't pay the
        // cold handshake cost — the first connect from the watch's network
        // is slow, and the turn's connect budget alone can't cover it.
        // startConnect no-ops when already ready or already connecting.
        if let host = effectiveHost, let url = URL(string: host) {
            startConnect(url: url, token: token)
        }
    }

    // MARK: one watch turn, direct

    func submit(clip: URL, bot: String?,
                onTranscript: @escaping (String) -> Void,
                onReply: @escaping (String, String?) -> Void) async -> Outcome {
        guard let host = effectiveHost, let token, let url = URL(string: host) else { return .failedBeforeSubmit }
        var submitted = false
        do {
            diag("direct: attempt start")
            try await awaitReady(url: url, token: token)
            Self.log.info("hop watch→box: direct socket ready")
            diag("direct: socket ready")

            let heard = try await Self.transcribe(clip, token: token)
            diag("direct: transcribed \(heard.count) chars")
            // Silence/noise transcribes as bare punctuation (".", "…") — not a turn.
            guard Self.hasWords(heard) else {
                finishTurn(success: true)
                onReply("Couldn't hear anything in that clip.", nil)
                return .replied
            }
            // Same early-preview the phone relay pushes: show what was heard now.
            onTranscript(heard)

            let reply = try await submitTextToGateway(heard, bot: bot, submitted: &submitted)
            finishTurn(success: true)
            client.disconnect(reason: "turn complete")
            onReply(reply.isEmpty ? "(empty reply)" : reply, heard)
            Self.log.info("hop box→watch: reply delivered over the direct socket")
            return .replied
        } catch {
            diag("direct: failed \(submitted ? "after" : "before") submit: \(error.localizedDescription)")
            note(error, submitted: submitted)
            return submitted ? .lostAfterSubmit : .failedBeforeSubmit
        }
    }

    /// A typed turn (slash command from the Commands screen): the same
    /// session.create + prompt.submit + reply-wait as a voice turn, with no
    /// audio leg — the text goes to the gateway verbatim, so "/status" is
    /// handled by the gateway's slash-command dispatch, not the brain.
    func submitText(_ text: String, bot: String?,
                    onTranscript: @escaping (String) -> Void,
                    onReply: @escaping (String, String?) -> Void) async -> Outcome {
        guard let host = effectiveHost, let token, let url = URL(string: host) else { return .failedBeforeSubmit }
        var submitted = false
        do {
            diag("direct: text attempt start")
            try await awaitReady(url: url, token: token)
            Self.log.info("hop watch→box: direct socket ready")
            diag("direct: socket ready")
            onTranscript(text)
            let reply = try await submitTextToGateway(text, bot: bot, submitted: &submitted)
            finishTurn(success: true)
            client.disconnect(reason: "turn complete")
            onReply(reply.isEmpty ? "(empty reply)" : reply, text)
            Self.log.info("hop box→watch: reply delivered over the direct socket")
            return .replied
        } catch {
            diag("direct: text failed \(submitted ? "after" : "before") submit: \(error.localizedDescription)")
            note(error, submitted: submitted)
            return submitted ? .lostAfterSubmit : .failedBeforeSubmit
        }
    }

    /// Shared tail of both turn kinds: open the chat, submit the text, wait
    /// for the reply. Sets `submitted` once prompt.submit lands, so the
    /// caller knows a later failure must NOT be re-sent via the phone relay.
    /// Assumes the socket is already ready.
    private func submitTextToGateway(_ text: String, bot: String?,
                                     submitted: inout Bool) async throws -> String {
        // The watch's pick comes from the phone-relayed roster, so it is a
        // real profile; the bare name is what `session.create` expects.
        let profile = bot ?? "hermes"
        var create: [String: Any] = ["profile": profile, "follow_profile_config": true]
        if client.canonical {
            create["request_id"] = UUID().uuidString.lowercased()
            // "gui" is the session source the gateway's wire contract knows —
            // "watch" is not in its set and answered 4001 invalid_params,
            // killing every direct-turn before the reply half existed.
            create["source"] = "gui"
        }
        // Fast-fail: the direct leg must fall back to the phone relay well
        // inside the watch's 60s turn watchdog. Build 56's 120s RPC
        // timeouts let a dead direct leg hold the turn until the user gave
        // up, and the relay never got the clip in time.
        guard let sid = try await client.request("session.create", create, timeout: 10)["session_id"]?.string else {
            throw GatewayClient.RPCError(code: -1, message: "gateway didn't open a chat for the watch turn")
        }
        diag("direct: session.create ok")
        var submitParams: [String: Any] = ["session_id": sid, "text": text, "profile": profile]
        if client.canonical { submitParams["submission_id"] = UUID().uuidString.lowercased() }
        _ = try await client.request("prompt.submit", submitParams, timeout: 10)
        submitted = true
        diag("direct: prompt.submit ok")
        Self.log.info("hop watch→box: turn submitted (session \(sid, privacy: .public), text \(text.prefix(60), privacy: .public))")
        return try await awaitReply(sid: sid)
    }

    private func awaitReady(url: URL, token: String) async throws {
        if client.state == .ready { return }
        startConnect(url: url, token: token)
        let deadline = Date().addingTimeInterval(Self.connectBudget)
        while Date() < deadline {
            if client.state == .ready { return }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        if client.state == .ready { return }
        throw GatewayClient.RPCError(code: -1, message: "direct socket not ready within \(Int(Self.connectBudget))s (state: \(String(describing: client.state)))")
    }

    /// One connect attempt at a time; a budget-expired attempt keeps cooking in
    /// the background and clears itself when done (landing warm for next turn).
    private func startConnect(url: URL, token: String) {
        guard connecting == nil, client.state != .ready else { return }
        let client = self.client
        connecting = Task { [weak self] in
            do {
                try await client.connect(baseURL: url, accessToken: token)
            } catch {
                // Surface the real failure (auth? network? timeout?) instead of
                // swallowing it — the next turn's diag shows why the socket
                // never became ready, instead of only "not ready within Ns".
                self?.diag("direct: connect failed: \(error.localizedDescription)")
            }
            self?.connecting = nil
        }
    }

    private func awaitReply(sid: String) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            replyWaiter = (sid, cont)
            replyTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.replyTimeout * 1_000_000_000))
                guard let self, let w = self.replyWaiter, w.sid == sid else { return }
                Self.log.error("direct reply timed out")
                self.replyWaiter = nil
                w.cont.resume(throwing: GatewayClient.RPCError(code: -3, message: "reply timed out"))
            }
        }
    }

    private func absorb(event: GatewayClient.Event) {
        guard let w = replyWaiter, w.sid == event.sessionID else { return }
        switch event.type {
        case "message.complete":
            replyWaiter = nil
            replyTimeoutTask?.cancel()
            w.cont.resume(returning: event.payload["text"]?.string ?? "")
        case "error":
            replyWaiter = nil
            replyTimeoutTask?.cancel()
            w.cont.resume(throwing: GatewayClient.RPCError(code: -1, message: "gateway error event"))
        default:
            break
        }
    }

    private func finishTurn(success: Bool) {
        replyWaiter = nil
        replyTimeoutTask?.cancel()
        if success {
            consecutiveFailures = 0
            disabledThisSession = false
        }
    }

    private func note(_ error: Error, submitted: Bool) {
        finishTurn(success: false)
        // A stale token poisons every later turn: drop it so the next turn
        // re-requests fresh credentials from the phone (relayClip asks when it
        // has none) instead of retrying the same dead token until the
        // session-scoped stand-down latches.
        let msg = String(describing: error).lowercased()
        if (error as? GatewayClient.RPCError)?.isAuth == true || msg.contains("401") || msg.contains("unauthor") {
            UserDefaults.standard.removeObject(forKey: Self.hostKey)
            UserDefaults.standard.removeObject(forKey: Self.tokenKey)
            Self.log.warning("direct leg: auth failed; dropped stored credentials so the next turn re-requests them")
        }
        consecutiveFailures += 1
        Self.log.error("direct leg attempt failed (\(self.consecutiveFailures)/\(Self.failureLimit), \(submitted ? "after submit" : "before submit")): \(String(describing: error), privacy: .public)")
        if consecutiveFailures >= Self.failureLimit, !disabledThisSession {
            disabledThisSession = true
            Self.log.warning("direct leg disabled for this session; turns ride the phone relay until it succeeds again")
        }
    }

    /// True when the text carries real speech: after trimming, at least one
    /// letter or digit. Whisper turns silence/noise into "" or bare
    /// punctuation (".", "…", "..."), which must never become a turn.
    static func hasWords(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    // MARK: box whisper (same contract the phone relay exercises)

    /// POST multipart to the box's whisper server via the public route; returns
    /// the `text` field. Same multipart shape and endpoint as
    /// `WatchRelayHub.transcribe` (phone side) — both post here with the
    /// gateway access token; the old phone-side LAN :8150 post is gone.
    static func transcribe(_ clip: URL, token: String) async throws -> String {
        guard let endpoint = URL(string: whisperHost + "/v1/audio/transcriptions") else {
            throw GatewayClient.RPCError(code: -1, message: "Bad whisper address")
        }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // Fast-fail: the box answers in seconds when healthy; a 30s stall
        // already eats half the watch's 60s turn watchdog before the relay
        // fallback can run.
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
}

private extension Data {
    mutating func append(_ string: String) {
        append(string.data(using: .utf8) ?? Data())
    }
}
