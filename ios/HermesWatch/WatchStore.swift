import Foundation
import AVFoundation
import WatchConnectivity
import WidgetKit

// Watch-side state + phone link. The relay contract lives in Hermes/Networking/WatchRelayMessages.swift
// (shared, both targets); transport policy per docs/watch-companion-architecture.md §1–§2:
// everything goes over WatchConnectivity, the watch holds no gateway credentials.
//
// Recording law: one native AVAudioRecorder flow, driven by WatchStore. Every failure
// lands in `micIssue` and is rendered by the UI — the old build swallowed AVFoundation
// errors behind `try?`, so the mic icon flashed, captured nothing, and never said why.

@MainActor
final class WatchStore: NSObject, ObservableObject {
    @Published var recording = false
    @Published var seconds = 0                // live recording length, capped at 60
    @Published var waitingForReply = false
    @Published var transcript = ""            // box transcript of the last clip (S4 fills this)
    @Published var reply = ""                 // last agent reply
    @Published var history: [Turn] = []       // read-only chat log; newest first
    @Published var micIssue: String?          // nil = healthy; else why recording didn't happen
    @Published var linkState = "not activated"
    @Published var glance = WatchGlanceSnapshot()

    struct Turn: Identifiable, Equatable {
        let id = UUID()
        let mine: Bool
        let text: String
        let at: Date
    }

    /// One-word home status. Lowercase by design; `rec` the whole time the mic is
    /// live, `err` when the last attempt failed (caption tells why).
    var statusWord: String {
        if recording { return "rec" }
        if waitingForReply { return "thinking" }
        if micIssue != nil { return "err" }
        if linkState != "activated" { return "offline" }
        return "ready"
    }

    let link = WatchLink()

    override init() {
        super.init()
        link.store = self
        link.activate()
    }

    // MARK: push-to-talk (single recorder flow; every surface calls toggleRecording)

    private var recorder: AVAudioRecorder?
    private var clipURL: URL?
    private var clipStarted: Date?
    private var ticker: Task<Void, Never>?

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
            // A usable clip relays to the phone, which transcribes it on the box and
            // answers via apply(reply:transcript:). The phone's error path also lands
            // here as an agentReply.
            waitingForReply = true
            link.sendClip(url)
        } else {
            // Under ~1 s there is nothing worth whispering on — say so instead of
            // relaying a blank clip (build 41's blank-capture symptom).
            micIssue = "Too short — tap, talk, tap again."
        }
        // clipURL stays put until the link's didFinish drops the relayed file.
        publishWidget()
    }

    // MARK: inbound relay

    func apply(glance snapshot: WatchGlanceSnapshot) {
        glance = snapshot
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

    func apply(reply text: String, transcript t: String?) {
        if let t, !t.isEmpty {
            transcript = t
            history.insert(Turn(mine: true, text: t, at: Date()), at: 0)
        }
        if !text.isEmpty {
            reply = text
            history.insert(Turn(mine: false, text: text, at: Date()), at: 0)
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

final class WatchLink: NSObject, WCSessionDelegate {
    weak var store: WatchStore?

    func activate() {
        guard WCSession.isSupported(), WCSession.default.activationState != .activated else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    func sendClip(_ url: URL) {
        // transferFile queues server-side: no reachability needed, it flushes when
        // the phone appears (didFinish below drops the local copy once relayed).
        session?.transferFile(url, metadata: ["kind": WatchRelayKind.voiceClip.rawValue])
    }

    /// Watch→phone envelope (task create/toggle). sendMessage when the phone is in
    /// range, transferUserInfo queue otherwise — the same reachability policy as the
    /// clip path; the phone's WatchRelayHub decodes both.
    func send(_ kind: WatchRelayKind, text: String) {
        let msg = WatchRelayMessage(kind: kind, text: text)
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
        Task { @MainActor in store?.noteLinkState(state) }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: applicationContext, options: []),
              let snap = try? JSONDecoder().decode(WatchGlanceSnapshot.self, from: data) else { return }
        Task { @MainActor in store?.apply(glance: snap) }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: []),
              let msg = try? JSONDecoder().decode(WatchRelayMessage.self, from: data) else { return }
        Task { @MainActor in
            switch msg.kind {
            case .agentReply:
                store?.apply(reply: msg.text ?? "", transcript: msg.transcript)
            default:
                break
            }
        }
    }

    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        try? FileManager.default.removeItem(at: fileTransfer.file.fileURL) // clip relayed; drop local copy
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
