# Apple Intelligence for Ideas Curation — Plan (no execution)

Status: **plan only**, 2026-12-19. Diagram: `docs/apple-intelligence-curation.html`.

## Current setup (verified in code)

**The loop today — zero LLM in curation:**

1. `systemd gmail-workflows.timer` fires `mesher-tob/gmail-workflows/run_once.sh` **hourly** (last run 22:00 +07).
2. Cycle: mail/meeting/vexa/task candidate pools → `suggest.py` → `feed.rank()`: top-5 (6 cap), strictly-higher displacement, byte-stable survivors.
3. Importance = stub 0.5 + rule bonuses (±0.10 prompt-entity, ±0.10 signal, +0.10·muse-prior-weight). Card prose = templates. `brain.py` compiles a learned task-prompt but nothing model-driven consumes it.
4. Snapshots written to `~/.hermes/gmail-workflows-data/console/{feed,ideas,suggestions}.json`.
5. iOS app (`FeedView`) reads those files **directly off the machine fs via relay** — no API layer; writes `feed_feedback.json` (heart/unheart/delete).
6. Feedback → signals/history → next cycle's bonuses (the "learning" is deterministic counters, muse priors via A2A are static JSON boosts).

**Weaknesses:** ranking is semantic-blind (string matches), prose is canned, app is a dumb renderer, and the app is useless when the box/relay is down.

## Apple Intelligence fit (researched)

Three tokenless tiers, one Swift API (`LanguageModel` protocol / `LanguageModelSession`):

1. **On-device FM** (~3B, iOS 26+): no key, no network, no cost; `@Generable` typed output maps 1:1 onto `MuseFeedItem`. Needs Apple Intelligence toggled on (device setting, not a credential).
2. **Private Cloud Compute** (`PrivateCloudComputeLanguageModel`, entitlement `com.apple.developer.private-cloud-compute`): bigger model, 32K context, reasoning levels. **No account, no auth, no API keys — zero user tokens.** Free under 2M first-time downloads / Small Business Program (we qualify). Prompts never stored; Apple daily usage limits apply. Same session API — fallback is a one-line model swap.
3. **Home server GLM** (existing): heavy agent work, unchanged.

Ladder: on-device for curation/re-rank → PCC for complex asks (deep reasoning, long-context chat drafts) → server for agent runs. iOS 26.4 adds token counting/context inspection for budgeting the ladder.

## Proposed architecture (after state)

- **Server unchanged** as candidate source + learning loop; new `console/candidates.json` = raw pool + signal/prior scores (superset of feed.json, which stays as server-ranked fallback).
- **On-device FM curator** in the app: takes candidates + compiled learned-context snippet → `@Generable RankedFeed` (ordered ids + rewritten ≤12-word titles/evidence) → app enforces the feed invariants (cap/displacement/id-stability) on the FM output → renders.
- **Offline fallback**: relay unreachable → curate from last cached candidates; chat composes local drafts into an outbox, syncs on reconnect. FM handles summarize/rank/extract only — heavy agent work still needs the box.
- **Learning closed loop**: FM accept/reorder events logged as history events on next sync, so server learning sees what on-device curation did.

## Phases

1. **P1 — contract** (server): emit `candidates.json` alongside feed.json; pure additive, tests only.
2. **P2 — FM curator** (iOS): `CuratorService` behind `#available(iOS 26)`; availability fallback = today's exact rendering. Feature-flag in Settings.
3. **P3 — offline mode**: cache candidates + FM fallback curation; outbox for chats.
4. **P4 — close the loop**: FM decision telemetry → history events.

## Risks / notes

- 3B model quality for ranking: mitigated — it re-ranks a pre-scored pool, never invents candidates; worst case ≈ status quo.
- Simulator has no Apple Intelligence → P2 needs a real device (TestFlight path already proven).
- App min target stays iOS <26-compatible; FM is strictly additive.
- TestFlight build 31+ ships P1+P2 behind the flag.
