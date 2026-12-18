import Combine
import Foundation
import SwiftUI

// MARK: - Meeting recorder (Vexa gateway client)

/// One live/ended recorder session, keyed by native meeting id
/// (e.g. `abc-defg-hij` for Google Meet).
struct RecorderSession: Equatable {
    enum Phase: String {
        case joining, live, ended, failed
    }

    var phase: Phase = .joining
    /// Live captions captured while the meeting runs (oldest first).
    var suggestions: [String] = []
    /// Fetched once after the bot ends; nil until it arrives.
    var transcript: [RecorderSegment]?
    var error: String?
}

/// One speaker-attributed line from a transcript / live segment.
struct RecorderSegment: Equatable {
    var speaker: String
    var text: String
    var start: Double?
}

/// Client for a self-hosted Vexa gateway (contract per the fork checkout):
/// every REST call carries `X-API-Key: <token>`;
/// - `GET /bots` -> `{meetings: [...], has_more: Bool}` (200 = paired)
/// - `POST /bots` `{platform, native_meeting_id, bot_name}` -> 201 meeting row
/// - `DELETE /bots/{platform}/{native_meeting_id}` -> stop the bot
/// - `GET /bots/status` -> `{running: [...], running_bots: [...], count: N}`
///   (running = non-terminal: requested/joining/awaiting_admission/active/stopping)
/// - `GET /transcripts/{platform}/{native_meeting_id}` -> `{segments: [{speaker, text, start, ...}], ...}`
/// - `ws /ws` (`x-api-key` header; the `?api_key=` query form is deprecated
///   upstream) with `{action: "subscribe", meetings: [{platform, native_id}]}`;
///   the server streams `transcription_segment` / `transcript` / `meeting.status`.
///   The socket is best effort: any failure falls back to polling silently.
@MainActor
final class RecorderStore: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var verifying = false
    @Published var urlDraft = ""
    @Published var keyDraft = ""
    @Published private(set) var sessions: [String: RecorderSession] = [:]
    /// One-line save/verify outcome shown under the connect fields.
    @Published private(set) var notice: String?

    static let urlKey = "vexa.url"
    static let keyKey = "vexa.key"
    static let botName = "Hermes Recorder"

    private var pollers: [String: Task<Void, Never>] = [:]
    private var sockets: [String: URLSessionWebSocketTask] = [:]
    private var transcriptDone: Set<String> = []

    // MARK: Credentials

    /// Load saved credentials into the draft fields; connected iff both exist.
    func restore() {
        if urlDraft.isEmpty { urlDraft = UserDefaults.standard.string(forKey: Self.urlKey) ?? "" }
        if keyDraft.isEmpty { keyDraft = UserDefaults.standard.string(forKey: Self.keyKey) ?? "" }
        connected = !apiKey.isEmpty && !baseURL.isEmpty
    }

    private var apiKey: String {
        (UserDefaults.standard.string(forKey: Self.keyKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Base URL without a trailing slash, ready for path appends.
    var baseURL: String {
        let raw = (UserDefaults.standard.string(forKey: Self.urlKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }

    /// Persist the drafted credentials, then probe `GET /bots` for 200.
    func saveAndVerify() async {
        UserDefaults.standard.set(urlDraft.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.urlKey)
        UserDefaults.standard.set(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.keyKey)
        await verify()
    }

    func disconnect() {
        UserDefaults.standard.removeObject(forKey: Self.urlKey)
        UserDefaults.standard.removeObject(forKey: Self.keyKey)
        urlDraft = ""
        keyDraft = ""
        connected = false
        notice = nil
    }

    /// `GET /bots` must answer 200 before the recorder counts as connected.
    func verify() async {
        verifying = true
        defer { verifying = false }
        guard !baseURL.isEmpty, !apiKey.isEmpty else {
            connected = false
            notice = "Gateway URL and API token are both required."
            return
        }
        do {
            let (_, status) = try await request("GET", "/bots")
            withAnimation {
                connected = (status == 200)
            }
            notice = connected ? "Recorder connected." : "Gateway answered \(status) — check the token."
        } catch {
            withAnimation { connected = false }
            notice = "Could not reach \(baseURL): \(error.localizedDescription)"
        }
    }

    // MARK: Meet links

    /// The Google Meet link + bare id hiding in a meeting's location, if any.
    static func meetLink(from location: String?) -> (url: String, id: String)? {
        guard let loc = location, !loc.isEmpty else { return nil }
        guard let range = loc.range(of: #"meet\.google\.com/([A-Za-z0-9\-]+)"#, options: .regularExpression) else {
            return nil
        }
        let url = String(loc[range])
        let id = url
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "meet.google.com/", with: "")
        guard !id.isEmpty else { return nil }
        return (url, id)
    }

    // MARK: Record / stop

    func isRecording(platform: String, nativeID: String) -> Bool {
        pollers[sessionKey(platform: platform, nativeID: nativeID)]?.isCancelled == false
    }

    func toggleRecord(platform: String, nativeID: String, title: String) {
        if isRecording(platform: platform, nativeID: nativeID) {
            stop(platform: platform, nativeID: nativeID)
        } else {
            start(platform: platform, nativeID: nativeID, title: title)
        }
    }

    /// Spawn a bot (`POST /bots`), then poll `GET /bots/status` every ~15 s and
    /// listen on the live socket while the meeting runs.
    func start(platform: String, nativeID: String, title: String) {
        let key = sessionKey(platform: platform, nativeID: nativeID)
        guard isRecording(platform: platform, nativeID: nativeID) == false else { return }
        guard connected, !baseURL.isEmpty else {
            notice = "Connect the recorder first."
            return
        }
        transcriptDone.remove(key)
        sessions[key] = RecorderSession()
        let body: [String: Any] = [
            "platform": platform,
            "native_meeting_id": nativeID,
            "bot_name": Self.botName,
        ]
        pollers[key] = Task { [weak self] in
            await self?.runSession(key: key, platform: platform, nativeID: nativeID, body: body)
        }
        connectSocket(platform: platform, nativeID: nativeID)
    }

    /// The whole life of one recording: spawn, poll, transcript, cleanup.
    private func runSession(key: String, platform: String, nativeID: String, body: [String: Any]) async {
        defer {
            pollers[key] = nil
            closeSocket(key)
        }
        do {
            let (data, status) = try await request("POST", "/bots", body: body)
            guard (200...299).contains(status) else {
                let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let detail = doc?["detail"] as? String ?? "gateway answered \(status)"
                fail(key, detail)
                return
            }
            note(key, nil)
        } catch {
            fail(key, error.localizedDescription)
            return
        }
        while !Task.isCancelled {
            let running = (try? await runningBots(platform: platform)) ?? []
            let mine = running.first {
                ($0["native_meeting_id"] as? String) == nativeID
                    || ($0["native_id"] as? String) == nativeID
            }
            if let raw = mine?["normalized_status"] as? String ?? mine?["status"] as? String {
                apply(raw, to: key)
            } else {
                // Gone from `running`: the bot ended (completed or failed).
                var s = sessions[key] ?? RecorderSession()
                if s.phase != .ended && s.phase != .failed { s.phase = .ended }
                sessions[key] = s
                await fetchTranscriptOnce(platform: platform, nativeID: nativeID, key: key)
                return
            }
            try? await Task.sleep(nanoseconds: 15_000_000_000)
        }
    }

    /// Ask the bot to leave (`DELETE /bots/{p}/{id}`); the poller observes the end.
    func stop(platform: String, nativeID: String) {
        Task { [weak self] in
            _ = try? await self?.request("DELETE", "/bots/\(platform)/\(nativeID)")
        }
    }

    private func runningBots(platform: String) async throws -> [[String: Any]] {
        let (data, _) = try await request("GET", "/bots/status?platform=\(platform)")
        guard let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        // `running` is the 0.12 name; `running_bots` the sealed 0.10 alias.
        return (doc["running"] as? [[String: Any]]) ?? (doc["running_bots"] as? [[String: Any]]) ?? []
    }

    private func apply(_ raw: String, to key: String) {
        var s = sessions[key] ?? RecorderSession()
        switch raw {
        case "active": s.phase = .live
        case "requested", "joining", "awaiting_admission":
            if s.phase == .joining { break }
            s.phase = .joining
        case "completed":
            if s.phase != .ended { s.phase = .ended }
        case "failed":
            if s.phase != .failed {
                s.phase = .failed
                s.error = "The recorder bot failed."
            }
        default: break  // stopping: the end arrives on a later poll
        }
        sessions[key] = s
    }

    // MARK: Transcript

    /// `GET /transcripts/{platform}/{id}` — at most once per session.
    func fetchTranscriptOnce(platform: String, nativeID: String, key: String? = nil) async {
        let key = key ?? sessionKey(platform: platform, nativeID: nativeID)
        guard !transcriptDone.contains(key) else { return }
        transcriptDone.insert(key)
        do {
            let (data, status) = try await request("GET", "/transcripts/\(platform)/\(nativeID)")
            guard status == 200 else {
                if status != 404 { note(key, "transcript request answered \(status)") }
                return  // 404: nothing was transcribed; stay quiet
            }
            guard let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let segments = ((doc["segments"] as? [[String: Any]]) ?? []).map { raw in
                RecorderSegment(speaker: raw["speaker"] as? String ?? "",
                                text: raw["text"] as? String ?? "",
                                start: raw["start"] as? Double)
            }
            var s = sessions[key] ?? RecorderSession()
            s.transcript = segments
            sessions[key] = s
        } catch {
            note(key, error.localizedDescription)
        }
    }

    // MARK: Live socket (best effort)

    /// `ws(s)://host/ws` with the key in the `x-api-key` header. Purely additive:
    /// a socket that will not come up just leaves polling in charge.
    private func connectSocket(platform: String, nativeID: String) {
        let key = sessionKey(platform: platform, nativeID: nativeID)
        closeSocket(key)
        guard let base = URL(string: baseURL) else { return }
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
        comps?.scheme = (base.scheme == "https") ? "wss" : "ws"
        comps?.path = "/ws"
        guard let url = comps?.url else { return }
        var req = URLRequest(url: url)
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        let task = URLSession.shared.webSocketTask(with: req)
        sockets[key] = task
        task.resume()
        let sub: [String: Any] = [
            "action": "subscribe",
            "meetings": [["platform": platform, "native_id": nativeID]],
        ]
        Task { [weak self] in
            guard let self,
                  let payload = try? JSONSerialization.data(withJSONObject: sub),
                  let text = String(data: payload, encoding: .utf8) else { return }
            try? await self.sockets[key]?.send(.string(text))
            await self.receiveLoop(key: key)
        }
    }

    /// Drain socket messages while the session lives; a dead socket is never
    /// retried harder than three quiet attempts, then polling carries on alone.
    private func receiveLoop(key: String) async {
        var strikes = 0
        while strikes < 3, !Task.isCancelled {
            let phase = sessions[key]?.phase ?? .joining
            if phase == .ended || phase == .failed { return }
            guard let task = sockets[key] else { return }
            do {
                let message = try await task.receive()
                strikes = 0
                if case .string(let text) = message { ingest(text, key: key) }
            } catch {
                strikes += 1
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// `transcription_segment` / `transcript.confirmed` feed the live rows;
    /// `meeting.status` nudges the phase between polls.
    private func ingest(_ text: String, key: String) {
        guard let doc = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = doc["type"] as? String else { return }
        switch type {
        case "transcription_segment":
            let line = segment(from: doc)
            if !line.text.isEmpty { appendSuggestion(line, key: key) }
        case "transcript":
            for raw in (doc["confirmed"] as? [[String: Any]]) ?? [] {
                let line = segment(from: raw)
                if !line.text.isEmpty { appendSuggestion(line, key: key) }
            }
        case "meeting.status":
            if let payload = doc["payload"] as? [String: Any], let st = payload["status"] as? String {
                apply(st, to: key)
            }
        default: break
        }
    }

    private func segment(from raw: [String: Any]) -> RecorderSegment {
        RecorderSegment(speaker: raw["speaker"] as? String ?? "",
                        text: (raw["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                        start: raw["start"] as? Double)
    }

    private func appendSuggestion(_ segment: RecorderSegment, key: String) {
        var s = sessions[key] ?? RecorderSession()
        s.suggestions.append(Self.render(segment))
        if s.suggestions.count > 40 { s.suggestions.removeFirst(s.suggestions.count - 40) }
        sessions[key] = s
    }

    /// `speaker: text`, with the `spk-` prefix the gateway uses stripped.
    static func render(_ segment: RecorderSegment) -> String {
        let speaker = segment.speaker.replacingOccurrences(of: "spk-", with: "")
            .trimmingCharacters(in: .whitespaces)
        return "\(speaker.isEmpty ? "Unknown" : speaker): \(segment.text)"
    }

    private func closeSocket(_ key: String) {
        sockets[key]?.cancel(with: .normalClosure, reason: nil)
        sockets[key] = nil
    }

    // MARK: Plumbing

    private func sessionKey(platform: String, nativeID: String) -> String {
        "\(platform)/\(nativeID)"
    }

    private func note(_ key: String, _ message: String?) {
        var s = sessions[key] ?? RecorderSession()
        s.error = message
        sessions[key] = s
    }

    private func fail(_ key: String, _ message: String) {
        var s = sessions[key] ?? RecorderSession()
        s.phase = .failed
        s.error = message
        sessions[key] = s
    }

    /// One gateway call with the `X-API-Key` header. Returns body + status.
    func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> (Data, Int) {
        guard let url = URL(string: baseURL + path) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }
}
