import Foundation
import AVFoundation
import WatchConnectivity
import WidgetKit
import os

// Watch-side state + phone link. The relay contract lives in Hermes/Networking/WatchRelayMessages.swift
// (shared, both targets); transport policy per docs/watch-companion-architecture.md §1–§2:
// everything goes over WatchConnectivity, the watch holds no gateway credentials.
//
// Recording law: one native AVAudioRecorder flow, driven by WatchStore. Every failure
// lands in `micIssue` and is rendered by the UI — the old build swallowed AVFoundation
// errors behind `try?`, so the mic icon flashed, captured nothing, and never said why.

@MainActor
final class WatchStore: NSObject, ObservableObject {
    static let selectedBotKey = "watch.selectedBot"

    @Published var recording = false
    @Published var seconds = 0                // live recording length, capped at 60
    @Published var waitingForReply = false
    @Published var transcript = ""            // box transcript of the last clip (S4 fills this)
    @Published var reply = ""                 // last agent reply
    @Published var history: [Turn] = []       // read-only chat log; newest first
    @Published var micIssue: String?          // nil = healthy; else why recording didn't happen
    @Published var linkState = "not activated"
    @Published var phoneReachable = false     // live link to the phone app, not just WCSession
    @Published var glance = WatchGlanceSnapshot()
    /// The bot picker's roster, relayed in the phone's snapshot; empty until it lands.
    @Published var bots: [WatchBot] = []
    /// The bot every new utterance addresses; survives launches.
    @Published var selectedBotName: String? = UserDefaults.standard.string(forKey: WatchStore.selectedBotKey) {
        didSet { UserDefaults.standard.set(selectedBotName, forKey: Self.selectedBotKey) }
    }

    struct Turn: Identifiable, Equatable {
        let id = UUID()
        let mine: Bool
        let text: String
        let at: Date
        var botName: String? = nil       // which bot answered, for the transcript byline
    }

    /// The bot the next utterance goes to: the pick while it's still on the roster,
    /// else the phone's first — never nil UI, the fallback is the Hermes mark.
    var selectedBot: WatchBot? {
        if let selectedBotName, let hit = bots.first(where: { $0.name == selectedBotName }) { return hit }
        return bots.first
    }

    /// Last good face per bot, so a snapshot that lost its avatars (dead
    /// gateway, over-budget strip) never turns the pet back into a blob.
    static func avatarCacheKey(_ name: String) -> String { "watch.avatar." + name }

    /// The face to draw for a bot: the roster's face, else the last face that
    /// arrived for it. A roster face always wins and refreshes the cache.
    func avatarData(for bot: WatchBot) -> Data? {
        bot.avatar ?? UserDefaults.standard.data(forKey: Self.avatarCacheKey(bot.name))
    }

    /// Bot picker: the name row pages the roster (`+1` next, `-1` previous,
    /// wrapping). No list, no keyboard; the pick persists via the UserDefaults
    /// didSet on `selectedBotName`.
    func stepBot(_ delta: Int) {
        guard bots.count > 1 else { return }
        let idx = bots.firstIndex(where: { $0.name == selectedBot?.name }) ?? 0
        selectedBotName = bots[(idx + delta + bots.count) % bots.count].name
    }

    /// One-word home status. Lowercase by design; `rec` the whole time the mic is
    /// live, `err` when the last attempt failed locally, `offline` whenever the
    /// phone link (session or reachability) is down. Why lives on the Transcript
    /// footer — the home screen stays one word.
    var statusWord: String {
        if recording { return "rec" }
        if waitingForReply { return "thinking" }
        if micIssue != nil { return "err" }
        if linkState != "activated" || !phoneReachable { return "offline" }
        return "ready"
    }

    let link = WatchLink()
    /// DIRECT watch→box leg (primary); `link`'s phone relay is the fallback.
    let direct = GatewayDirect()

    override init() {
        super.init()
        link.store = self
        link.activate()
        // Mirror the direct leg's progress to the phone log (the watch log is
        // unreadable from the Mac): every direct step sends a `.diagnostic`
        // envelope the phone logs on receipt.
        direct.onDiagnostic = { [weak self] text in
            self?.link.send(.diagnostic, text: text)
        }
    }

    // MARK: push-to-talk (single recorder flow; every surface calls toggleRecording)

    private var recorder: AVAudioRecorder?
    private var clipURL: URL?
    private var clipStarted: Date?
    private var ticker: Task<Void, Never>?
    /// Bounded wait for a turn's outcome (see armTurnWatchdog).
    private var turnWatchdog: Task<Void, Never>?

    func toggleRecording() {
        if recording { stopRecording() } else { startRecording() }
    }

    func startRecording() {
        guard !recording else { return }
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted:
            beginRecording()
        case .denied:
            // The permission prompt only ever appears via requestRecordPermission; a
            // denied grant must be visible, not a silently dead recorder.
            micIssue = "Microphone is off — allow it in watch Settings."
        case .undetermined:
            session.requestRecordPermission { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    if granted {
                        self.beginRecording()
                    } else {
                        self.micIssue = "Microphone is off — allow it in watch Settings."
                    }
                }
            }
        @unknown default:
            beginRecording()
        }
    }

    private func beginRecording() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default)
            try session.setActive(true)
            let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("clip-\(Int(Date().timeIntervalSince1970)).m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
            ]
            let rec = try AVAudioRecorder(url: url, settings: settings)
            guard rec.record() else {
                micIssue = "Couldn't start the microphone. Tap to retry."
                return
            }
            recorder = rec
            clipURL = url
            clipStarted = Date()
            micIssue = nil
            seconds = 0
            transcript = ""
            reply = ""
            userTurnShown = false // fresh utterance: the next transcript/reply pair owns the bubble
            waitingForReply = false
            recording = true
            runTicker()
            publishWidget()
        } catch {
            micIssue = "Mic error: \(error.localizedDescription)"
            publishWidget()
        }
    }

    /// One tick per second while recording; hard cap at 60 s so a forgotten session
    /// still relays instead of filling the watch's cache.
    private func runTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard self.recording else { break }
                self.seconds += 1
                if self.seconds >= 60 { self.stopRecording() }
            }
        }
    }

    func stopRecording() {
        guard recording else { return }
        ticker?.cancel()
        ticker = nil
        recorder?.stop()
        recorder = nil
        recording = false
        let elapsed = clipStarted.map { Date().timeIntervalSince($0) } ?? 0
        clipStarted = nil
        if elapsed >= 1.0, let url = clipURL {
            // A usable clip turns into a gateway reply: direct socket when it
            // can, the phone relay silently otherwise (relayClip below).
            waitingForReply = true
            armTurnWatchdog()
            // The one line that proves the send started: clip length, file
            // size (proves the file exists and is non-empty), and whether the
            // direct leg will be attempted. Mirrored to the phone log.
            let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? -1
            link.send(.diagnostic, text: "turn start: clip \(String(format: "%.1f", elapsed))s, \(bytes) bytes, direct canTry=\(direct.canTry)")
            relayClip(url)
        } else {
            // Under ~1 s there is nothing worth whispering on — say so instead of
            // relaying a blank clip (build 41's blank-capture symptom).
            micIssue = "Too short — tap, talk, tap again."
        }
        // clipURL stays put until the link's didFinish drops the relayed file.
        publishWidget()
    }

    /// Direct leg first, phone relay as the silent fallback — never both for
    /// the same clip (a post-submit direct failure is NOT re-relayed: the turn
    /// already exists on the gateway and a duplicate would double-post).
    private func relayClip(_ url: URL) {
        guard direct.canTry else {
            // No direct credentials (or direct stood down): ask the phone to
            // (re)push the gateway token for the NEXT turn, and relay this clip
            // via the phone now. The request rides the ordinary queued relay
            // (sendMessage when live, transferUserInfo otherwise).
            if !direct.hasCredentials {
                link.send(.requestGatewayAuth, text: "")
            }
            link.send(.diagnostic, text: "direct unavailable; relaying clip via phone")
            link.sendClip(url)
            return
        }
        GatewayDirect.log.info("direct leg: carrying the turn watch→box")
        link.send(.diagnostic, text: "direct attempt")
        Task {
            let outcome = await direct.submit(
                clip: url,
                bot: selectedBot?.name,
                onTranscript: { self.apply(transcript: $0) },
                onReply: { text, transcript in self.apply(reply: text, transcript: transcript) })
            switch outcome {
            case .replied:
                link.send(.diagnostic, text: "direct replied")
                try? FileManager.default.removeItem(at: url)
            case .failedBeforeSubmit:
                GatewayDirect.log.info("direct leg unavailable; falling back to the phone relay")
                link.send(.diagnostic, text: "direct failed before submit; falling back to phone relay")
                link.sendClip(url)
            case .lostAfterSubmit:
                GatewayDirect.log.info("direct leg lost the turn AFTER submit; surfacing err, no relay duplicate")
                link.send(.diagnostic, text: "direct lost after submit; no relay duplicate")
                noteClipDropped()
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: slash commands (Commands screen)

    /// One tap on the Commands screen: the command text goes to the gateway
    /// as a user turn, exactly like a transcribed voice turn — direct socket
    /// when it can, the phone relay (`.textTurn`, no transcription) otherwise.
    /// Guarded by `waitingForReply`: a second tap while a turn is in flight
    /// is ignored, never double-submitted.
    func sendCommand(_ command: String) {
        guard !waitingForReply, !recording else { return }
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        waitingForReply = true
        armTurnWatchdog()
        transcript = ""
        reply = ""
        userTurnShown = false
        link.send(.diagnostic, text: "command start: \(text)")
        if direct.canTry {
            GatewayDirect.log.info("direct leg: carrying the command watch→box")
            link.send(.diagnostic, text: "direct command attempt")
            Task {
                let outcome = await direct.submitText(
                    text,
                    bot: selectedBot?.name,
                    onTranscript: { self.apply(transcript: $0) },
                    onReply: { text, transcript in self.apply(reply: text, transcript: transcript) })
                switch outcome {
                case .replied:
                    link.send(.diagnostic, text: "direct command replied")
                case .failedBeforeSubmit:
                    GatewayDirect.log.info("direct leg unavailable; falling back to the phone relay")
                    link.send(.diagnostic, text: "direct command failed before submit; falling back to phone relay")
                    link.send(.textTurn, text: text)
                case .lostAfterSubmit:
                    GatewayDirect.log.info("direct leg lost the command AFTER submit; surfacing err, no relay duplicate")
                    link.send(.diagnostic, text: "direct command lost after submit; no relay duplicate")
                    noteClipDropped()
                }
            }
        } else {
            // No direct credentials (or direct stood down): ask the phone to
            // (re)push the gateway token for the NEXT turn, and relay this
            // command via the phone now.
            if !direct.hasCredentials {
                link.send(.requestGatewayAuth, text: "")
            }
            link.send(.diagnostic, text: "direct unavailable; relaying command via phone")
            link.send(.textTurn, text: text)
        }
    }

    // MARK: inbound relay

    func apply(glance snapshot: WatchGlanceSnapshot) {
        // The glance carries the direct-leg bootstrap on the one channel proven
        // to arrive; absorb it so the next turn can go direct even if the
        // gatewayAuth userInfo never landed.
        if let host = snapshot.gatewayHost, let token = snapshot.gatewayToken, !token.isEmpty {
            direct.absorb(host: host, token: token)
        }
        glance = snapshot
        // Bot-picker roster rides the snapshot; keep the pick while it's offered.
        bots = snapshot.bots
        for b in snapshot.bots {
            if let data = b.avatar {
                UserDefaults.standard.set(data, forKey: Self.avatarCacheKey(b.name))
            }
        }
        if let sel = selectedBotName, !snapshot.bots.contains(where: { $0.name == sel }) {
            selectedBotName = snapshot.bots.first?.name
        }
    }

    // MARK: outbound tasks (watch → phone; the phone writes the engine's curator store)

    /// Glance checkbox: optimistic flip now, the next phone snapshot reconciles.
    func toggleTask(_ id: String) {
        guard let i = glance.tasks.firstIndex(where: { $0.id == id }) else { return }
        glance.tasks[i].done.toggle()
        link.send(.taskToggle, text: id)
    }

    /// Quick-add from the glance; the phone relays it into the engine's task queue.
    func addTask(_ raw: String) {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        link.send(.taskCreate, text: String(title.prefix(120)))
    }

    /// The phone's whisper result, pushed the moment it exists (kind
    /// `.transcript`) — the user sees what was understood on the Transcript page
    /// before the reply lands, not only after.
    func apply(transcript t: String?) {
        guard let t, !t.isEmpty, !userTurnShown else { return }
        disarmTurnWatchdog()
        transcript = t
        userTurnShown = true
        history.insert(Turn(mine: true, text: t, at: Date()), at: 0)
        trimHistory()
    }

    /// True once this utterance's user turn is on the transcript — set by the
    /// early `.transcript` push or, when that never arrived, by the reply; reset
    /// when the next recording starts. Keeps the two paths from doubling the
    /// bubble.
    private var userTurnShown = false

    func apply(reply text: String, transcript t: String?) {
        disarmTurnWatchdog()
        if let t, !t.isEmpty {
            transcript = t
            if !userTurnShown {
                userTurnShown = true
                history.insert(Turn(mine: true, text: t, at: Date()), at: 0)
            }
        }
        if !text.isEmpty {
            reply = text
            history.insert(Turn(mine: false, text: text, at: Date(), botName: selectedBot?.displayName), at: 0)
        }
        waitingForReply = false
        trimHistory()
        publishWidget()
    }

    /// Bounded log: the watch is a glance surface, not the archive (the phone chat is).
    private func trimHistory() {
        if history.count > 40 { history.removeLast(history.count - 40) }
    }

    func noteLinkState(_ state: String) {
        linkState = state
        publishWidget()
    }

    /// Live-link truth from the reachability delegate: WCSession can be activated
    /// while the phone app itself is suspended — that difference is the whole
    /// `offline` word.
    func noteReachable(_ reachable: Bool) {
        phoneReachable = reachable
        if reachable { linkState = "activated" }
        publishWidget()
    }

    /// Bounded wait for a turn's outcome: a clip that produces no transcript
    /// or reply within the budget surfaces a plain error instead of leaving
    /// the watch on "thinking" forever. Cancelled by any transcript/reply.
    private func armTurnWatchdog() {
        turnWatchdog?.cancel()
        turnWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard let self, !Task.isCancelled else { return }
            await MainActor.run {
                guard self.waitingForReply, self.transcript.isEmpty, self.reply.isEmpty else { return }
                self.noteClipDropped()
            }
        }
    }

    private func disarmTurnWatchdog() {
        turnWatchdog?.cancel()
        turnWatchdog = nil
    }

    /// Every re-send budget spent, or the turn watchdog firing: say so instead
    /// of leaving a silent `thinking`.
    func noteClipDropped() {
        disarmTurnWatchdog()
        if !recording {
            micIssue = "Couldn't reach Hermes — try again."
        }
        waitingForReply = false
        publishWidget()
    }

    // MARK: complication feed

    /// The widget shows one word plus a short human line — never raw JSON, never
    /// a transcript dump.
    private func publishWidget() {
        let detail: String
        if let issue = micIssue {
            detail = issue
        } else if !reply.isEmpty {
            detail = reply
        } else {
            detail = "Tap Hermes to talk."
        }
        WatchWidgetSnapshot(
            status: statusWord,
            detail: String(detail.prefix(80)),
            updatedAt: Date()
        )
        .save()
        WidgetCenter.shared.reloadAllTimelines()
    }
}

// MARK: - WCSession plumbing (watch side)
//
// Delivery law: nothing the watch sends is fire-and-forget. Clips ride
// transferFile (system-queued) and are re-queued if the transfer errors; envelopes
// ride sendMessage when live, transferUserInfo otherwise; a finished transfer is
// confirmed back via didSendUserInfo/didFinish before the local copy is dropped.

final class WatchLink: NSObject, WCSessionDelegate {
    /// Hop logger: one line per leg so a "never delivered" report attributes the
    /// break (watch-send / phone-receive / gateway / deliver).
    static let log = Logger(subsystem: "com.getzoro.localagent", category: "watch.watchlink")
    weak var store: WatchStore?
    /// Bounded re-send budget per clip so a poison file can't loop forever.
    private var clipRetries: [URL: Int] = [:]
    private var clipMeta: [URL: [String: Any]] = [:]

    func activate() {
        guard WCSession.isSupported(), WCSession.default.activationState != .activated else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    @MainActor func sendClip(_ url: URL) {
        // transferFile queues server-side: no reachability needed, it flushes when
        // the phone appears (didFinish below drops the local copy once relayed).
        var meta: [String: Any] = ["kind": WatchRelayKind.voiceClip.rawValue]
        if let bot = store?.selectedBot?.name { meta["bot"] = bot } // the turn's addressee
        clipMeta[url] = meta
        let queued = session?.activationState == .activated
        let botName = store?.selectedBot?.name ?? "default"
        Self.log.info("hop watch→phone: clip queued for transfer (\(queued ? "session activated" : "session NOT activated yet", privacy: .public), bot \(botName, privacy: .public))")
        session?.transferFile(url, metadata: meta)
        // Mirror to the phone log: if this line arrives but no file delegate
        // fires, the transfer itself is the break; if it never arrives, the
        // send was never attempted.
        send(.diagnostic, text: "clip queued for transfer (session \(queued ? "activated" : "NOT activated"))")
    }

    /// Watch→phone envelope (task create/toggle). sendMessage when the phone is in
    /// range, transferUserInfo queue otherwise — the same reachability policy as the
    /// clip path; the phone's WatchRelayHub decodes both (message AND userInfo).
    @MainActor func send(_ kind: WatchRelayKind, text: String) {
        let msg = WatchRelayMessage(kind: kind, text: text, target: store?.selectedBot?.name)
        guard let data = try? JSONEncoder().encode(msg),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let session, session.activationState == .activated, session.isReachable {
            session.sendMessage(dict, replyHandler: nil, errorHandler: nil)
        } else {
            session?.transferUserInfo(dict)
        }
    }

    // WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        let state = error.map { "error: \($0.localizedDescription)" } ?? activationState.label
        Self.log.info("watch link activation: \(state, privacy: .public)")
        Task { @MainActor in store?.noteLinkState(state) }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        // Reachability, not activation, is what makes the home word `offline` honest:
        // the phone app suspended == no live path, even though WCSession is activated.
        Self.log.info("watch link reachability: \(session.isReachable, privacy: .public)")
        Task { @MainActor in store?.noteReachable(session.isReachable) }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: applicationContext, options: []),
              let snap = try? JSONDecoder().decode(WatchGlanceSnapshot.self, from: data) else { return }
        Task { @MainActor in store?.apply(glance: snap) }
    }

    /// Queued phone→watch replies land here whenever the live send missed; the
    /// watch UI consumes both paths identically.
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let msg = relayMessageLocal(from: userInfo) else { return }
        Self.log.info("hop phone→watch: \(msg.kind.rawValue, privacy: .public) via userInfo")
        Task { @MainActor in
            switch msg.kind {
            case .agentReply:
                store?.apply(reply: msg.text ?? "", transcript: msg.transcript)
            case .transcript:
                store?.apply(transcript: msg.transcript)
            case .gatewayAuth:
                if let host = msg.host, let token = msg.text { store?.direct.absorb(host: host, token: token) }
            default:
                break
            }
        }
    }

    /// WatchRelayHub is phone-target code; decode locally so the watch target
    /// (which doesn't compile that class) stays self-sufficient.
    private func relayMessageLocal(from dict: [String: Any]) -> WatchRelayMessage? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []) else { return nil }
        return try? JSONDecoder().decode(WatchRelayMessage.self, from: data)
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let msg = relayMessageLocal(from: message) else { return }
        Self.log.info("hop phone→watch: \(msg.kind.rawValue, privacy: .public) via message")
        Task { @MainActor in
            switch msg.kind {
            case .agentReply:
                store?.apply(reply: msg.text ?? "", transcript: msg.transcript)
            case .transcript:
                store?.apply(transcript: msg.transcript)
            case .gatewayAuth:
                if let host = msg.host, let token = msg.text { store?.direct.absorb(host: host, token: token) }
            default:
                break
            }
        }
    }

    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let url = fileTransfer.file.fileURL
        if let error {
            // The clip never made it: re-queue (bounded) instead of losing the turn.
            let tries = (clipRetries[url] ?? 0) + 1
            Self.log.error("hop watch→phone: transfer failed, retry \(tries, privacy: .public) (\(error.localizedDescription, privacy: .public))")
            Task { @MainActor in self.send(.diagnostic, text: "transfer failed (\(error.localizedDescription)), retry \(tries)") }
            guard tries <= 3 else {
                Self.log.error("hop watch→phone: retries exhausted, dropping clip")
                try? FileManager.default.removeItem(at: url)
                clipRetries[url] = nil
                Task { @MainActor in
                    self.send(.diagnostic, text: "transfer retries exhausted; clip dropped")
                    store?.noteClipDropped()
                }
                return
            }
            clipRetries[url] = tries
            session.transferFile(url, metadata: clipMeta[url] ?? ["kind": "voiceClip"])
            return
        }
        Self.log.info("hop watch→phone: transfer finished, local copy dropped")
        Task { @MainActor in self.send(.diagnostic, text: "transfer finished") }
        clipRetries[url] = nil
        clipMeta[url] = nil
        try? FileManager.default.removeItem(at: url) // clip relayed; drop local copy
    }
}

extension WCSessionActivationState {
    var label: String {
        switch self {
        case .activated: return "activated"
        case .notActivated: return "not activated"
        @unknown default: return "activating/unknown"
        }
    }
}
