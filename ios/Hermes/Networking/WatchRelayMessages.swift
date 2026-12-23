import Foundation

// MARK: - Watch⇄phone relay contract (compiled into BOTH the iOS app and the watch app)
//
// WatchConnectivity envelopes can never drift: both sides type-check the same Codable shapes.
// Transport, retry and reachability policy live in each side's WCSession delegate — only the wire
// shapes live here. Design of record: docs/watch-companion-architecture.md §1–§2.

/// What a relay message carries. Audio itself rides as a WCSession `file`; these describe it.
enum WatchRelayKind: String, Codable {
    /// watch → phone: user voice captured on the watch, awaiting transcription + agent reply.
    case voiceClip
    /// watch → phone: a typed turn (slash command from the Commands screen),
    /// submitted as-is — no audio, no transcription. The phone runs the same
    /// session.create + prompt.submit pair as a transcribed voice turn.
    case textTurn
    /// watch → phone: quick task capture from the watch UI.
    case taskCreate
    /// watch → phone: glance task toggle (text: "<taskID>"; glance ids are globally unique).
    case taskToggle
    /// phone → watch: final transcript plus the agent's reply for the live transcript view.
    case agentReply
    /// phone → watch: the whisper transcript alone, sent the moment it exists so
    /// the watch can show what was understood before the reply arrives.
    case transcript
    /// phone → watch: glance snapshot (today's tasks, pinned-plan checklist) via applicationContext.
    case glance
    /// watch → phone: the watch's APNs token (direct watch delivery; the phone files it
    /// in the engine's plans/devices.json next to its own token).
    case pushToken
    /// phone → watch: bootstrap for the watch's DIRECT gateway leg — `text` is the
    /// access token, `host` the gateway base URL. Re-sent on activation/reachability
    /// so a rotated token refreshes the watch with no UI there.
    case gatewayAuth
    /// watch → phone: ask the phone to (re)push the direct-leg gateway credentials
    /// (the watch has none, or its token proved stale). The phone answers with a
    /// `.gatewayAuth` envelope carrying the current token.
    case requestGatewayAuth
    /// watch → phone: diagnostic breadcrumb for a voice turn (short status
    /// line in `text`; the phone logs it). The watch log is unreadable from
    /// the Mac, so the watch mirrors its send progress to the phone log this way.
    case diagnostic
}

/// Envelope for `sendMessage` / `sendMessageData` / application-context payloads.
struct WatchRelayMessage: Codable, Equatable {
    var id: UUID
    var kind: WatchRelayKind
    var text: String?
    var transcript: String? = nil // agentReply: the box transcript the reply answers
    /// watch → phone: the bot the watch picked (profile name); the phone routes
    /// the turn's chat there. nil = phone's default bot.
    var target: String? = nil
    /// phone → watch (gatewayAuth): gateway base URL the watch dials directly.
    var host: String? = nil
    var createdAt: Date

    init(kind: WatchRelayKind, text: String? = nil, target: String? = nil) {
        self.id = UUID()
        self.kind = kind
        self.text = text
        self.target = target
        self.createdAt = Date()
    }
}

/// Glance payload published in `updateApplicationContext`. Versioned so the watch can discard
/// stale snapshots it cannot decode; the watch renders the last known snapshot stale-but-present.
struct WatchGlanceSnapshot: Codable, Equatable {
    static let currentVersion = 2

    var version: Int
    var generatedAt: Date
    var tasks: [Task]
    var plans: [Plan]
    /// The roster the watch's bot picker cycles (watch-companion bot picker).
    var bots: [WatchBot]
    /// Direct-leg bootstrap, carried on the glance because applicationContext is
    /// the one phone->watch channel proven to arrive. The watch absorbs these
    /// into its direct-leg credentials whenever a snapshot lands.
    var gatewayHost: String? = nil
    var gatewayToken: String? = nil

    init(tasks: [Task] = [], plans: [Plan] = [], bots: [WatchBot] = [], gatewayHost: String? = nil, gatewayToken: String? = nil) {
        self.version = Self.currentVersion
        self.generatedAt = Date()
        self.tasks = tasks
        self.plans = plans
        self.bots = bots
        self.gatewayHost = gatewayHost
        self.gatewayToken = gatewayToken
    }

    struct Task: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        var done: Bool
    }

    struct Plan: Codable, Equatable, Identifiable {
        var id: String            // plan slug
        var title: String
        var state: String         // hermes-plan state: active | paused | blocked | done
        var steps: [Step]

        struct Step: Codable, Equatable, Identifiable {
            var id: String        // S1, S2, …
            var title: String
            var status: String    // PlanStepStatus raw value (todo/running/done/…)
        }
    }
}

/// One bot the watch may talk to. `avatar` is a small PNG the PHONE rendered from
/// the bot's look (the same face `BotAvatar` draws) — kept ≤32KB so a full roster
/// still fits a WCSession application context; nil → the watch draws its own mark.
struct WatchBot: Codable, Equatable, Identifiable {
    var name: String          // profile name, as `session.create` expects
    var displayName: String
    var avatar: Data?

    var id: String { name }
}
