import Foundation

// P2 of docs/apple-intelligence-curation-plan.md: on-device Foundation Models
// curator for the Ideas feed. The server (gmail-workflows, P1) emits
// console/candidates.json = raw un-capped pool + learned prompt context; this
// file re-ranks it with the on-device model and enforces the feed invariants
// (max 6 cards, known ids only, no duplicates, id-stable fallback to the
// server order). Every failure path returns nil/empty so FeedView falls back
// to today's exact feed.json rendering.
//
// The structs/enums below the marker are pure Foundation logic with no
// SwiftUI/FoundationModels dependency: tests/swift_checks.sh sed-extracts them
// verbatim, so keep every closing brace at column 0 and no top-level braces
// inside string literals.

// MARK: - Candidate pool contract (server P1: console/candidates.json)

struct CuratorCandidate: Decodable, Equatable {
    let id: String
    let title: String
    let body: String
    let importance: Double
    let kind: String
    let topic: String
    let audience: String
    let timestamp: String
}

extension CuratorCandidate {
    enum CodingKeys: String, CodingKey {
        case id, title, body, importance, kind, topic, audience, timestamp
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        body = (try? c.decode(String.self, forKey: .body)) ?? ""
        importance = (try? c.decode(Double.self, forKey: .importance)) ?? 0.5
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "feed"
        topic = (try? c.decode(String.self, forKey: .topic)) ?? ""
        audience = (try? c.decode(String.self, forKey: .audience)) ?? "both"
        timestamp = (try? c.decode(String.self, forKey: .timestamp)) ?? ""
    }
}

struct CandidatePool: Decodable, Equatable {
    let generated: String
    let learnedPrompt: String
    let focus: String
    let serverTopIDs: [String]
    let items: [CuratorCandidate]

    static let empty = CandidatePool(generated: "", learnedPrompt: "", focus: "both", serverTopIDs: [], items: [])
}

extension CandidatePool {
    enum CodingKeys: String, CodingKey {
        case generated
        case learnedPrompt = "learned_prompt"
        case focus
        case serverTopIDs = "server_top_ids"
        case items
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generated = (try? c.decode(String.self, forKey: .generated)) ?? ""
        learnedPrompt = (try? c.decode(String.self, forKey: .learnedPrompt)) ?? ""
        focus = (try? c.decode(String.self, forKey: .focus)) ?? "both"
        serverTopIDs = (try? c.decode([String].self, forKey: .serverTopIDs)) ?? []
        items = (try? c.decode([CuratorCandidate].self, forKey: .items)) ?? []
    }
}

// MARK: - One model pick + the sanitized result

/// A single model proposal: candidate id plus optional rewritten headline and
/// one-clause evidence for why it ranked.
struct CuratorPick: Equatable {
    var id: String
    var title: String
    var evidence: String
}

/// The invariant-checked result the feed renders.
struct CuratedOrder: Equatable {
    var ids: [String]
    var titles: [String: String]
    var evidence: [String: String]
}

/// Outcome of one curate attempt: the sanitized order when the model pass
/// completed, plus what actually ran (telemetry) and why it failed otherwise.
struct CuratorAttempt {
    var order: CuratedOrder? = nil
    /// True only when the completed pass ran on PrivateCloudComputeLanguageModel.
    var usedPCC: Bool = false
    /// Why a tier-selected PCC pass did not run (CuratorPCCFallback raw value);
    /// nil when PCC was not selected or the PCC pass completed.
    var pccFallback: String? = nil
    var error: String? = nil
}

// MARK: - Pure policy constants + shapers

enum CuratorPolicy {
    static let maxCards = 6
    static let maxPoolSent = 40
    static let maxTitleWords = 12
    static let maxEvidenceCharacters = 140
    static let maxBodySnippetCharacters = 160
    static let maxLearnedPromptCharacters = 600
    /// On-device FM context is ~4-8K tokens (Apple); PCC raises it to 32K.
    /// ~24K characters keeps the on-device prompt comfortably inside 4K tokens.
    static let onDeviceContextCharacters = 24_000

    /// Rewritten headline: collapsed whitespace, at most `maxTitleWords` words.
    static func clampTitle(_ raw: String) -> String? {
        let words = raw.split(whereSeparator: { $0.isWhitespace }).prefix(maxTitleWords)
        let joined = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    static func clampEvidence(_ raw: String) -> String? {
        let flat = raw.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !flat.isEmpty else { return nil }
        if flat.count <= maxEvidenceCharacters { return flat }
        return String(flat.prefix(maxEvidenceCharacters - 1)) + "…"
    }

    /// The pool slice actually sent to the model: strongest `cap` by importance,
    /// stable on ties (server order preserved) so prompts are deterministic.
    static func poolForPrompt(_ items: [CuratorCandidate], cap: Int = maxPoolSent) -> [CuratorCandidate] {
        let indexed = items.enumerated().sorted { a, b in
            a.element.importance != b.element.importance
                ? a.element.importance > b.element.importance
                : a.offset < b.offset
        }
        return indexed.prefix(cap).map { $0.element }
    }

    /// Rough prompt size used to pick the model tier (see `CuratorTier.bestTier`).
    static func estimatedPromptCharacters(items: [CuratorCandidate], instructions: String) -> Int {
        let perItem = items.reduce(0) { acc, item in
            acc + item.id.count + item.title.count
                + min(item.body.count, maxBodySnippetCharacters)
                + item.kind.count + item.topic.count + 24
        }
        return instructions.count + perItem + 128
    }
}

// MARK: - Feed invariants (the hard rules enforced on any FM output)

enum CuratorInvariants {
    /// FM picks -> safe ordering. Unknown ids relaxed-matched then dropped,
    /// duplicates collapsed, capped at `CuratorPolicy.maxCards`, rewrites
    /// clamped. Garbage in
    /// (nothing valid) falls back to the server-ranked order, so the feed is
    /// never empty or scrambled just because the model misbehaved.
    static func resolve(picks: [CuratorPick]?, pool: CandidatePool) -> CuratedOrder {
        let validIDs = Set(pool.items.map { $0.id })
        var seen = Set<String>()
        var ids: [String] = []
        var titles: [String: String] = [:]
        var evidence: [String: String] = [:]

        for pick in picks ?? [] {
            guard let id = relaxedID(pick.id, validIDs: validIDs),
                  !seen.contains(id) else { continue }
            seen.insert(id)
            ids.append(id)
            if let title = CuratorPolicy.clampTitle(pick.title) { titles[id] = title }
            if let why = CuratorPolicy.clampEvidence(pick.evidence) { evidence[id] = why }
            if ids.count == CuratorPolicy.maxCards { break }
        }
        if ids.isEmpty {
            ids = fallbackOrder(pool).prefix(CuratorPolicy.maxCards).map { $0 }
        }
        return CuratedOrder(ids: ids, titles: titles, evidence: evidence)
    }

    /// Server-ranked id order, sanitized; ultimate fallback is importance order.
    static func fallbackOrder(_ pool: CandidatePool) -> [String] {
        let validIDs = Set(pool.items.map { $0.id })
        var seen = Set<String>()
        var ids: [String] = []
        for id in pool.serverTopIDs where validIDs.contains(id) && !seen.contains(id) {
            seen.insert(id)
            ids.append(id)
        }
        if ids.isEmpty {
            ids = CuratorPolicy.poolForPrompt(pool.items, cap: CuratorPolicy.maxCards).map { $0.id }
        }
        return ids
    }

    /// Exact (trimmed) pool id for a model-supplied id; else the unique pool
    /// id with the same relaxed key (lowercased, letters and numbers only),
    /// so a near-miss like "C3" or "c-3!" still resolves instead of the pick
    /// being silently dropped. Nil when nothing or several pool ids match.
    static func relaxedID(_ raw: String, validIDs: Set<String>) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if validIDs.contains(trimmed) { return trimmed }
        let key = relaxedKey(trimmed)
        guard !key.isEmpty else { return nil }
        let matches = validIDs.filter { relaxedKey($0) == key }
        return matches.count == 1 ? matches.first : nil
    }

    static func relaxedKey(_ id: String) -> String {
        String(id.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}

/// Why a tier-selected Private Cloud Compute pass did not run (telemetry
/// `pcc_fallback`). Raw values are the telemetry contract: stable snake_case,
/// append-only -- never rename an existing value.
enum CuratorPCCFallback: String {
    /// Built with the Xcode 26 SDK, whose FoundationModels predates
    /// `PrivateCloudComputeLanguageModel`; the pass ran on-device instead.
    case sdkUnavailable = "sdk_unavailable"
    /// Device below iOS 27 at runtime; PCC is a 27+ symbol.
    case iosPre27 = "ios_pre27"
    /// PCC session was built but `respond` threw; `err` carries the detail.
    case runtimeError = "runtime_error"
}

/// Precise failure codes for one failed FM pass (telemetry `err`). Decode
/// faults -- the intermittent on-device failure mode -- get a structured,
/// greppable code; everything else keeps a length-capped description. Pure
/// Foundation: the smoke compiles this on every push.
enum CuratorRecovery {
    /// One failed pass. Deliberately never the bare localizedDescription.
    static func failureCode(_ error: Error) -> String {
        if error is CancellationError { return "fm_cancelled" }
        if let decode = error as? DecodingError {
            return "fm_decode:\(decodingKind(decode)):\(decodeContext(decode))"
        }
        return "fm_error:\(truncate(error.localizedDescription))"
    }

    /// Reason recorded once the single retry has failed too.
    static func retryExhausted(_ code: String) -> String {
        "fm_retry_failed:\(truncate(code, cap: 100))"
    }

    static func decodingKind(_ e: DecodingError) -> String {
        switch e {
        case .dataCorrupted: return "dataCorrupted"
        case .keyNotFound: return "keyNotFound"
        case .typeMismatch: return "typeMismatch"
        case .valueNotFound: return "valueNotFound"
        default: return "decode"
        }
    }

    static func decodeContext(_ e: DecodingError) -> String {
        switch e {
        case .dataCorrupted(let c): return c.debugDescription
        case .keyNotFound(_, let c): return c.debugDescription
        case .typeMismatch(_, let c): return c.debugDescription
        case .valueNotFound(_, let c): return c.debugDescription
        default: return ""
        }
    }

    /// One-line and length-capped; `err` is a single JSONL field.
    static func truncate(_ raw: String, cap: Int = 60) -> String {
        let flat = raw.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count <= cap ? flat : String(flat.prefix(cap))
    }
}

// MARK: - Model tier ladder (on-device -> Private Cloud Compute)

enum CuratorTier: String {
    case onDevice
    case privateCloudCompute

    /// PCC only when the request would not comfortably fit the on-device
    /// context window; the curator stays on-device otherwise.
    static func bestTier(inputCharacterCount: Int,
                         onDeviceBudget: Int = CuratorPolicy.onDeviceContextCharacters) -> CuratorTier {
        inputCharacterCount <= onDeviceBudget ? .onDevice : .privateCloudCompute
    }
}

// MARK: - Execution telemetry (pure schema; file I/O wrappers live below)

/// One feed-render decision, per the curator telemetry contract. Exactly one
/// event per FeedView render decision; `err` omitted from the JSON when nil.
struct CuratorTelemetryEvent: Codable, Equatable {
    var ts: String
    var mode: String
    var ok: Bool
    var itemsIn: Int
    var itemsOut: Int
    var ms: Int
    var fmAvailable: Bool
    var toggle: Bool
    var err: String?
    /// Why the PCC tier fell back on-device (CuratorPCCFallback raw value).
    /// Optional + appended key: events without it (pre-PCC telemetry) still
    /// decode, and it is omitted from the JSON when nil, like `err`.
    var pccFallback: String?

    enum CodingKeys: String, CodingKey {
        case ts, mode, ok
        case itemsIn = "items_in"
        case itemsOut = "items_out"
        case ms
        case fmAvailable = "fm_available"
        case toggle, err
        case pccFallback = "pcc_fallback"
    }

    init(ts: String, mode: String, ok: Bool, itemsIn: Int, itemsOut: Int,
         ms: Int, fmAvailable: Bool, toggle: Bool, err: String? = nil,
         pccFallback: String? = nil) {
        self.ts = ts
        self.mode = mode
        self.ok = ok
        self.itemsIn = itemsIn
        self.itemsOut = itemsOut
        self.ms = ms
        self.fmAvailable = fmAvailable
        self.toggle = toggle
        self.err = err
        self.pccFallback = pccFallback
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = (try? c.decode(String.self, forKey: .ts)) ?? ""
        mode = (try? c.decode(String.self, forKey: .mode)) ?? "fallback"
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        itemsIn = (try? c.decode(Int.self, forKey: .itemsIn)) ?? 0
        itemsOut = (try? c.decode(Int.self, forKey: .itemsOut)) ?? 0
        ms = (try? c.decode(Int.self, forKey: .ms)) ?? 0
        fmAvailable = (try? c.decode(Bool.self, forKey: .fmAvailable)) ?? false
        toggle = (try? c.decode(Bool.self, forKey: .toggle)) ?? false
        err = try? c.decodeIfPresent(String.self, forKey: .err)
        pccFallback = try? c.decodeIfPresent(String.self, forKey: .pccFallback)
    }

    /// One JSON line, keys stable (sorted); nil for malformed values never
    /// happens in practice but callers treat it as best-effort.
    func jsonLine() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

enum CuratorTelemetry {
    static let maxLines = 500
    static let localFileName = "CuratorEvents.jsonl"

    /// Ring trim: keep the newest `cap` lines, order preserved.
    static func trimmed(_ lines: [String], cap: Int = maxLines) -> [String] {
        guard cap > 0 else { return [] }
        return lines.count <= cap ? lines : Array(lines.suffix(cap))
    }

    static func parseLines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    static func parseTimestamp(_ raw: String) -> Date? {
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = frac.date(from: raw) { return date }
        return ISO8601DateFormatter().date(from: raw)
    }

    /// Human label for the Settings footnote.
    static func modeLabel(_ mode: String) -> String {
        switch mode {
        case "fm": return "on-device"
        case "pcc": return "cloud"
        case "fallback": return "server"
        case "offline_cache": return "offline cache"
        case "legacy": return "legacy"
        default: return mode
        }
    }

    static func ageLabel(_ event: CuratorTelemetryEvent, now: Date = Date()) -> String {
        guard let ts = parseTimestamp(event.ts) else { return "" }
        let secs = max(0, now.timeIntervalSince(ts))
        if secs < 10 { return String(format: "%.1fs ago", secs) }
        if secs < 60 { return "\(Int(secs))s ago" }
        if secs < 3600 { return "\(Int(secs / 60))m ago" }
        if secs < 86400 { return "\(Int(secs / 3600))h ago" }
        return "\(Int(secs / 86400))d ago"
    }
}

// MARK: - Offline cache (P3-lite: last good candidates.json)

enum CandidateCache {
    static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cached-candidates.json")
    }

    static func store(_ text: String) {
        let url = fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        guard let data = text.data(using: .utf8) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func load() -> String? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

extension CuratorTelemetry {
    /// Local ring file, next to CandidateCache in app support.
    static var localFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(localFileName)
    }

    /// Best-effort local append; never throws, caps the file at `maxLines`.
    static func appendLocal(_ line: String) {
        let url = localFileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        var lines = (try? String(contentsOf: url, encoding: .utf8)).map(parseLines) ?? []
        lines = trimmed(lines + [line])
        guard let data = lines.joined(separator: "\n").appending("\n").data(using: .utf8) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Most recent local event, for the Settings footnote.
    static func lastLocalEvent() -> CuratorTelemetryEvent? {
        guard let text = try? String(contentsOf: localFileURL, encoding: .utf8),
              let last = parseLines(text).last,
              let data = last.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CuratorTelemetryEvent.self, from: data)
    }
}

// MARK: - Background inference (BGProcessingTask) contract

/// FNV-1a over the UTF-8 bytes: stable fingerprint of a candidates pool, so a
/// background-computed order is only consumed while the pool is unchanged.
func curatorPoolFingerprint(_ text: String) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0100_0000_01b3 }
    return hash
}

/// Order artifact the background curator pass persists; the foreground renderer
/// consumes it verbatim when `poolFingerprint` matches the pool it just loaded.
struct CuratorBackgroundOrder: Codable, Equatable {
    let poolFingerprint: UInt64
    let ids: [String]
    let titles: [String: String]
    let evidence: [String: String]
    let created: Date

    init(order: CuratedOrder, poolText: String, created: Date = Date()) {
        self.poolFingerprint = curatorPoolFingerprint(poolText)
        self.ids = order.ids
        self.titles = order.titles
        self.evidence = order.evidence
        self.created = created
    }

    var curatedOrder: CuratedOrder { CuratedOrder(ids: ids, titles: titles, evidence: evidence) }

    static func fingerprint(of poolText: String) -> UInt64 { curatorPoolFingerprint(poolText) }
}

/// Disk home of the background pass result, next to `CandidateCache`.
enum CuratorBackgroundCache {
    static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("curated-order.json")
    }

    static func store(_ order: CuratorBackgroundOrder) {
        let url = fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(order) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func load() -> CuratorBackgroundOrder? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(CuratorBackgroundOrder.self, from: data)
    }

    /// The cached order when it matches `poolFingerprint`, else nil (stale).
    static func matching(_ poolFingerprint: UInt64) -> CuratorBackgroundOrder? {
        guard let cached = load(), cached.poolFingerprint == poolFingerprint else { return nil }
        return cached
    }
}

#if canImport(BackgroundTasks)
import BackgroundTasks

/// OS-scheduled background inference: `BGProcessingTask` + the on-device
/// session (`CuratorService` tier ladder), the pattern Apple documents for
/// Foundation Models work when the app is not running. Results land in
/// `CuratorBackgroundCache`; the next foreground render consumes them without
/// waiting on a live FM pass.
enum CuratorBackgroundJob {
    static let taskIdentifier = "com.getzoro.localagent.curation"
    /// Re-run at most every four hours while the device is idle.
    static let cadence: TimeInterval = 4 * 3600

    /// Register the launch handler; call once before app finish launching.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let processing = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            run(task: processing)
        }
    }

    static func schedule(cadence: TimeInterval = CuratorBackgroundJob.cadence) {
        let request = BGProcessingTaskRequest(identifier: taskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: cadence)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Entry point from the registered handler; always reschedules.
    static func run(task: BGProcessingTask) {
        let expired = BackgroundExpiredFlag()
        task.expirationHandler = { expired.set() }
        Task {
            let ok = await perform(expired: expired)
            task.setTaskCompleted(success: ok)
        }
    }

    /// The curation pass itself. Best effort: any failure just reschedules.
    static func perform(expired: BackgroundExpiredFlag? = nil) async -> Bool {
        defer { schedule() }
        guard !(expired?.isSet ?? false),
              CuratorService.onDeviceAvailable,
              let poolText = CandidateCache.load(),
              let snapshot = CuratorService.decodeSnapshot(poolText) else { return false }
        let start = Date()
        let attempt = await CuratorService.curate(snapshot: snapshot)
        guard let order = attempt.order else { return false }
        CuratorBackgroundCache.store(CuratorBackgroundOrder(order: order, poolText: poolText))
        let event = CuratorTelemetryEvent(
            ts: ISO8601DateFormatter().string(from: Date()),
            mode: attempt.usedPCC ? "pcc_bg" : "fm_bg", ok: true,
            itemsIn: snapshot.pool.items.count, itemsOut: order.ids.count,
            ms: Int(Date().timeIntervalSince(start) * 1000),
            fmAvailable: CuratorService.onDeviceAvailable,
            toggle: UserDefaults.standard.bool(forKey: CuratorService.settingsKey),
            err: nil, pccFallback: attempt.pccFallback)
        if let line = event.jsonLine() { CuratorTelemetry.appendLocal(line) }
        return true
    }
}

/// Thread-safe one-shot expiration flag shared between the expiration handler
/// and the async pass.
final class BackgroundExpiredFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
#endif


#if canImport(FoundationModels)
import FoundationModels
// MARK: - Foundation Models types (iOS 26+; compiled only when the SDK has them)

@available(iOS 26.0, *)
@Generable
struct CuratorFMFeed {
    @Guide(description: "The 6 strongest candidate ids, best first. Copy ids exactly from the list.")
    var picks: [CuratorFMPick]
}

@available(iOS 26.0, *)
@Generable
struct CuratorFMPick {
    @Guide(description: "Candidate id, copied character-for-character from the list.")
    var id: String
    @Guide(description: "Rewritten headline of at most 12 words, or empty to keep the original.")
    var title: String
    @Guide(description: "One short clause grounded in the item saying why it matters, or empty.")
    var evidence: String
}

extension CuratorTier {
    /// Session factory per tier. NOTE(entitlement): Private Cloud Compute
    /// requires the `com.apple.developer.private-cloud-compute` entitlement
    /// (managed entitlement; present in ios/Hermes/Hermes.entitlements). The
    /// App ID registration + provisioning side is manual -- see
    /// docs/pcc-manual-mac-steps.md. A device missing the entitlement fails
    /// at `respond` and is recorded as `pcc_fallback: runtime_error`.
    @available(iOS 26.0, *)
    static func makeSession(tier: CuratorTier, instructions: String) -> LanguageModelSession? {
        switch tier {
        case .onDevice:
            return LanguageModelSession(instructions: instructions)
        case .privateCloudCompute:
            return pccSession(instructions: instructions)
        }
    }

#if compiler(>=6.4)
    /// Xcode 27+ / iOS 27 SDK: the dedicated PCC language model exists.
    @available(iOS 26.0, *)
    private static func pccSession(instructions: String) -> LanguageModelSession? {
        guard #available(iOS 27.0, *) else { return nil }
        let pcc = PrivateCloudComputeLanguageModel()
        return LanguageModelSession(model: pcc, instructions: instructions)
    }
#else
    /// Xcode 26 SDK predates the `PrivateCloudComputeLanguageModel` symbol;
    /// tier selection still routes through here and lands on-device.
    @available(iOS 26.0, *)
    private static func pccSession(instructions: String) -> LanguageModelSession? {
        _ = instructions
        return nil
    }
#endif
}

#endif

// MARK: - The service (plain Foundation surface; FM internals gated below)

enum CuratorService {
    /// Settings toggle key ("Apple Intelligence curation", default on).
    static let settingsKey = "appleIntelligenceCuration"

    struct CandidatesSnapshot {
        let pool: CandidatePool
        /// Full cards decoded from the same document, for rendering.
        let cards: [MuseFeedItem]
    }

    static func decodeSnapshot(_ text: String) -> CandidatesSnapshot? {
        guard let data = text.data(using: .utf8),
              let pool = try? JSONDecoder().decode(CandidatePool.self, from: data),
              !pool.items.isEmpty else { return nil }
        struct CardsDoc: Decodable { let items: [MuseFeedItem] }
        let cards = (try? JSONDecoder().decode(CardsDoc.self, from: data).items) ?? []
        return CandidatesSnapshot(pool: pool, cards: cards)
    }

    /// True only when the on-device Apple Foundation Model is usable right now
    /// (iOS 26+ and `SystemLanguageModel.availability == .available`; covers
    /// deviceNotEligible / appleIntelligenceNotEnabled / modelStillReady states).
    static var onDeviceAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    /// `order == nil` on any availability gap or model error: the caller then
    /// renders today's exact feed.json result instead.
    static func curate(snapshot: CandidatesSnapshot) async -> CuratorAttempt {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return await fmCurate(snapshot: snapshot)
        }
        #endif
        return CuratorAttempt(error: "fm_unavailable")
    }

    /// Maps a sanitized order back onto full cards, applying clamped rewrites.
    static func render(_ order: CuratedOrder, cards: [MuseFeedItem]) -> [MuseFeedItem] {
        let byID = Dictionary(cards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return order.ids.compactMap { id in
            guard let base = byID[id] else { return nil }
            return MuseFeedItem(
                id: base.id,
                icon: base.icon,
                title: order.titles[id] ?? base.title,
                body: base.body,
                bullets: base.bullets,
                reason: order.evidence[id] ?? base.reason,
                timestamp: base.timestamp,
                kind: base.kind,
                topic: base.topic,
                audience: base.audience,
                hearted: base.hearted,
                discussPrompt: base.discussPrompt,
                configured: base.configured,
                statusLabel: base.statusLabel,
                stepsMarkdown: base.stepsMarkdown,
                questions: base.questions,
                actions: base.actions,
                pickerMode: base.pickerMode,
                authorBot: base.authorBot
            )
        }
    }

    // MARK: FM session

#if canImport(FoundationModels)
    @available(iOS 26.0, *)
    private static func fmCurate(snapshot: CandidatesSnapshot) async -> CuratorAttempt {
        let poolSlice = CuratorPolicy.poolForPrompt(snapshot.pool.items)
        guard !poolSlice.isEmpty else { return CuratorAttempt(error: "empty_pool") }
        let instructions = Self.instructions(for: snapshot.pool)
        let prompt = Self.prompt(items: poolSlice)
        // One retry on a failed pass: on-device decode faults ("Failed to
        // deserialize a Generable type from model output") are intermittent,
        // so an identical second attempt regularly succeeds. Cancelled passes
        // are not retried -- the caller is going away.
        var lastCode: String? = nil
        var pccFallback: String? = nil
        for _ in 1...2 {
            var usedPCC = false
            pccFallback = nil
            do {
            let tier = CuratorTier.bestTier(
                inputCharacterCount: CuratorPolicy.estimatedPromptCharacters(items: poolSlice,
                                                                             instructions: instructions))
            let session: LanguageModelSession
            switch tier {
            case .onDevice:
                session = LanguageModelSession(instructions: instructions)
            case .privateCloudCompute:
                if #available(iOS 27.0, *) {
                    if let pccSession = CuratorTier.makeSession(tier: .privateCloudCompute,
                                                                instructions: instructions) {
                        session = pccSession
                        usedPCC = true
                    } else {
                        // iOS 27 runtime, but the binary was built with an SDK
                        // whose FoundationModels lacks the PCC symbol.
                        session = LanguageModelSession(instructions: instructions)
                        pccFallback = CuratorPCCFallback.sdkUnavailable.rawValue
                    }
                } else {
                    // PCC tier selected, device below iOS 27: on-device pass.
                    session = LanguageModelSession(instructions: instructions)
                    pccFallback = CuratorPCCFallback.iosPre27.rawValue
                }
            }
            let response = try await session.respond(to: prompt, generating: CuratorFMFeed.self)
            let picks = response.content.picks.map {
                CuratorPick(id: $0.id, title: $0.title, evidence: $0.evidence)
            }
            return CuratorAttempt(order: CuratorInvariants.resolve(picks: picks, pool: snapshot.pool),
                                  usedPCC: usedPCC, pccFallback: pccFallback)
            } catch {
                // Availability races, entitlement gaps, rate limits, malformed
                // runs… recorded as a precise reason code, never a bare
                // localizedDescription, and never silently ok=true.
                let code = CuratorRecovery.failureCode(error)
                if usedPCC {
                    // The failed pass was the PCC one; keep the detail in
                    // `err` and mark the tier in `pcc_fallback` so on-device
                    // fallbacks are never mistaken for a completed PCC pass.
                    pccFallback = CuratorPCCFallback.runtimeError.rawValue
                }
                if error is CancellationError {
                    return CuratorAttempt(order: nil, usedPCC: false, pccFallback: pccFallback,
                                          error: code)
                }
                lastCode = code
            }
        }
        // Both passes failed: a distinct, greppable reason separating decode
        // faults from every other failure mode.
        return CuratorAttempt(order: nil, usedPCC: false, pccFallback: pccFallback,
                              error: CuratorRecovery.retryExhausted(lastCode ?? "fm_error:unknown"))
    }
#endif

    private static func instructions(for pool: CandidatePool) -> String {
        var text = """
        You rank entries for the Ideas screen of the user's personal assistant. \
        Choose the candidates that most deserve the user's attention right now. \
        Return the \(CuratorPolicy.maxCards) strongest candidate ids, most important first. \
        Copy each id exactly; never invent ids. Keep titles at most \
        \(CuratorPolicy.maxTitleWords) words and ground every evidence clause in the entry itself.
        """
        let learned = pool.learnedPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !learned.isEmpty {
            let clipped = learned.count > CuratorPolicy.maxLearnedPromptCharacters
                ? String(learned.prefix(CuratorPolicy.maxLearnedPromptCharacters))
                : learned
            text += "\nLearned preferences for this user: \(clipped)"
        }
        let focus = pool.focus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if focus == "work" || focus == "personal" {
            text += "\nFavor \(focus == "work" ? "work" : "personal") items."
        }
        return text
    }

    private static func prompt(items: [CuratorCandidate]) -> String {
        var lines = ["Candidates (id | importance | kind/topic | title | body):"]
        for item in items {
            let body = item.body.replacingOccurrences(of: "\n", with: " ")
            let clipped = body.count > CuratorPolicy.maxBodySnippetCharacters
                ? String(body.prefix(CuratorPolicy.maxBodySnippetCharacters))
                : body
            let topic = item.topic.isEmpty ? item.kind : item.topic
            lines.append("\(item.id) | \(String(format: "%.2f", item.importance)) | \(item.kind)/\(topic) | \(item.title) | \(clipped)")
        }
        return lines.joined(separator: "\n")
    }
}
