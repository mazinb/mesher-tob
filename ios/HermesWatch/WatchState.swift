import SwiftUI

/// Watch-side UI state. S3 renders from this directly (seeded sample rows) so every
/// surface is visible on the simulator; S4 replaces the seed with the live
/// WatchConnectivity relay (WatchRelayMessage / WatchGlanceSnapshot from the phone).
/// The shape intentionally mirrors the shared relay models so the swap is mechanical.
@Observable
final class WatchState {
    var isRecording = false
    var recordingSeconds = 0
    /// Live transcript placeholder while the clip is in flight; authoritative text
    /// arrives from box transcription via the phone (S4).
    var transcript: String?
    var reply: String?
    /// True between handing the clip to the phone and the agent reply coming back.
    var pendingReply = false

    var tasks: [WatchGlanceSnapshot.Task] = []
    var plans: [WatchGlanceSnapshot.Plan] = []

    init(seeded: Bool = true) {
        guard seeded else { return }
        tasks = [
            .init(id: "t1", title: "Reply to builder quote", done: false),
            .init(id: "t2", title: "Renew passport photo slot", done: false),
            .init(id: "t3", title: "Water the citrus", done: true),
        ]
        plans = [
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
        ]
        // Seeded so the full talk flow is visible before the S4 relay goes live.
        transcript = "Hey Hermes, what's on today?"
        reply = "3 open tasks, 1 plan running (watch UI). Next: dentist 14:30."
        pendingReply = true
    }

    var transcriptLine: String {
        if pendingReply { return transcript ?? "…" }
        return transcript ?? "Hold the mic and talk."
    }
}
