import Foundation
import AVFoundation
import WatchConnectivity

// Watch-side state + phone link. The relay contract lives in Hermes/Networking/WatchRelayMessages.swift
// (shared, both targets); transport policy per docs/watch-companion-architecture.md §1–§2:
// everything goes over WatchConnectivity, the watch holds no gateway credentials.

@MainActor
final class WatchStore: NSObject, ObservableObject {
    @Published var recording = false
    @Published var clipSeconds: TimeInterval = 0
    @Published var clipReady = false          // recorded, awaiting relay to the phone
    @Published var transcript = ""            // box transcript of the last clip (S4 fills this)
    @Published var reply = ""                 // last agent reply
    @Published var waitingForReply = false
    @Published var pendingTasks: [WatchGlanceSnapshot.Task] = [] // quick captures not yet on the phone
    @Published var glance = WatchGlanceSnapshot()
    @Published var linkState = "not activated"

    let link = WatchLink()

    override init() {
        super.init()
        link.store = self
        seedGlance()
        link.activate()
    }

    /// S3 renders seeded rows so every surface is visible on the simulator; the S4
    /// relay replaces them via apply(glance:) the first time the phone publishes.
    private func seedGlance() {
        glance = WatchGlanceSnapshot(
            tasks: [
                .init(id: "t1", title: "Reply to builder quote", done: false),
                .init(id: "t2", title: "Renew passport photo slot", done: false),
                .init(id: "t3", title: "Water the citrus", done: true),
            ],
            plans: [
                .init(
                    id: "hermes-watch-companion",
                    title: "Hermes watch companion",
                    state: "active",
                    steps: [
                        .init(id: "S1", title: "Design", status: "done"),
                        .init(id: "S2", title: "XcodeGen target", status: "done"),
                        .init(id: "S3", title: "Watch UI v1", status: "running"),
                        .init(id: "S4", title: "Voice end to end", status: "todo"),
                    ]),
            ])
    }

    // MARK: push-to-talk

    private var recorder: AVAudioRecorder?
    private var clipURL: URL?
    private var clipStarted: Date?

    func startRecording() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default)
        try? session.setActive(true)
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("clip-\(Int(Date().timeIntervalSince1970)).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
        ]
        guard let rec = try? AVAudioRecorder(url: url, settings: settings) else { return }
        guard rec.record() else { return }
        recorder = rec
        clipURL = url
        clipStarted = Date()
        clipReady = false
        clipSeconds = 0
        transcript = ""
        reply = ""
        waitingForReply = false
        recording = true
    }

    func stopRecording() {
        recorder?.stop()
        recorder = nil
        recording = false
        if let started = clipStarted {
            clipSeconds = Date().timeIntervalSince(started)
            clipReady = clipSeconds >= 0.5
        }
        // S4: a usable clip relays to the phone, which transcribes it on the box and
        // answers via apply(reply:transcript:). Until the reply lands the panel shows
        // the waiting state; the phone's error path also arrives as an agentReply.
        if clipReady, let url = clipURL {
            waitingForReply = true
            link.sendClip(url)
        }
    }

    func discardClip() {
        if let url = clipURL { try? FileManager.default.removeItem(at: url) }
        clipURL = nil
        clipReady = false
        clipSeconds = 0
    }

    // MARK: inbound relay

    func apply(glance snapshot: WatchGlanceSnapshot) {
        glance = snapshot
    }

    func apply(reply text: String, transcript t: String?) {
        if let t { transcript = t }
        reply = text
        waitingForReply = false
        clipReady = false
    }

    // MARK: quick task capture (S4 relays; until then it queues on the watch)

    func addTask(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let task = WatchGlanceSnapshot.Task(id: UUID().uuidString, title: trimmed, done: false)
        pendingTasks.insert(task, at: 0)
        link.sendTask(title: trimmed)
    }

    /// Optimistic local toggle; the relay call below is the S4 seam (queued until
    /// the phone side listens).
    func toggleTask(_ id: String) {
        if let i = pendingTasks.firstIndex(where: { $0.id == id }) {
            pendingTasks[i].done.toggle()
        } else if let i = glance.tasks.firstIndex(where: { $0.id == id }) {
            glance.tasks[i].done.toggle()
        }
        link.sendTaskToggle(taskID: id)
    }

    /// Panel line: live placeholder while waiting, prompt before the first clip.
    var transcriptLine: String {
        if waitingForReply { return transcript.isEmpty ? "…" : transcript }
        return transcript.isEmpty ? "Hold the mic and talk." : transcript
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

    var phoneReachable: Bool { session?.isReachable ?? false }

    func sendTask(title: String) {
        let msg = WatchRelayMessage(kind: .taskCreate, text: title)
        guard let data = try? JSONEncoder().encode(msg) else { return }
        // sendMessage needs reachability; queue a dataMessage anyway so it flushes when the
        // phone appears (WCSession delivers queued data messages on activation).
        session?.sendMessageData(data, replyHandler: nil, errorHandler: nil)
    }

    func sendTaskToggle(taskID: String) {
        let msg = WatchRelayMessage(kind: .taskToggle, text: taskID)
        guard let data = try? JSONEncoder().encode(msg) else { return }
        session?.sendMessageData(data, replyHandler: nil, errorHandler: nil)
    }

    func sendClip(_ url: URL) {
        // transferFile queues server-side: no reachability needed, it flushes when
        // the phone appears (didFinish below drops the local copy once relayed).
        session?.transferFile(url, metadata: ["kind": WatchRelayKind.voiceClip.rawValue])
    }

    // WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        let state = error.map { "error: \($0.localizedDescription)" } ?? activationState.label
        Task { @MainActor in store?.linkState = state }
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
