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

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {}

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
        // Watch→phone envelope (task quick-capture and friends); voice rides as a file above.
    }
}

private extension Data {
    mutating func append(_ string: String) {
        append(string.data(using: .utf8) ?? Data())
    }
}
