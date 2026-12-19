# Design: Hermes chats as an Ideas source (plan ideas-from-chats, S1)

Status: design accepted for implementation (S2-S5). Nothing here is wired yet.

## Problem

The Ideas/Feed pipeline already mines Gmail (learned feed items), meetings/Vexa
recordings, capability setups and starter ideas. Conversations with Hermes
(telegram / local / tui) are a third first-class source of intent: asks Mazin
made that were never completed, commitments Hermes made, threads that stalled.
Today they vanish into the session store.

## Source scope (what we read, what we exclude)

Store: the **root state.db** (`~/.hermes/state.db`), tables `sessions` and
`messages` (+ `messages_fts`), read-only. Open with a URI readonly connection
(`file:...?mode=ro`) so the miner can never contend with the live gateway; WAL
readers are safe.

User-facing chats only:

```
source IN ('telegram','local','tui')
OR (source = 'api_server' AND chat_type = 'dm')
```

Verified against the live db (2026-12-20): that predicate selects the
`agent:main` sessions whose `user_id`/`session_key` identify real
conversations (`8675509877` telegram, `uid:1000` local/tui). Excluded:

- `cron` (1518 sessions), `subagent` (144), `oneshot`, blank-source rows —
  agent-internal work, not Mazin's voice.
- `a2a` dm sessions (peer agents: muse, gorkbot, cursor) — agent-to-agent
  traffic; revisit as a source later if peer asks prove useful.
- `bot_room`, `webhook` — agent rooms / machine hooks, no user intent.
- Every other Hermes profile's conversations: they live in that profile's own
  `state.db` (`~/.hermes/profiles/<name>/state.db`), which the miner never
  opens. Reading only the root db excludes other profiles' bot sessions by
  construction; no per-profile allowlist needed.

Content filter: `messages.role IN ('user','assistant')` and
`active = 1` (skip compacted-away and tool rows). Lookback window: sessions
with `started_at` in the last 21 days, capped at the 200 most recent
user-facing sessions per scan to bound cost.

## What counts as an idea

Three card classes, each tied to one user message (the anchor):

1. `ask` - un-actioned request. A user message with request shape
   (imperative or question heuristic: starts with a verb, or contains
   `?`/"can you"/"please"/"set up"/"add"/"fix"...) where nothing after it in
   the session confirms completion (no later assistant turn containing
   done-markers such as "done", "shipped", "pushed", "created" plus a tool
   success) and the session has been idle >= 48h.
2. `commitment` - Hermes said it would and didn't finish. Assistant message
   with commitment phrasing ("I'll", "I will", "let me", "I can set up")
   followed by no completion marker for that thread and idle >= 48h.
3. `stalled` - pending on Mazin. Last exchange is an assistant question, no
   user reply, idle >= 3 days. These are "should-dos" bounced back to him.

A card is surfaced once per anchor message; the seen-ledger suppresses
re-surfacing (below).

## Card shape (minimal, privacy-safe)

Same item dict the feed already renders, `kind: "chat"`:

- `id`: `chat:<session_id>:<message_id>` - stable, dedupes naturally against
  the existing feedback deleted-list.
- `title`: <= 60 chars, clipped from the anchor user message, first line only.
- `body`: one line <= 140 chars describing the open loop ("You asked Hermes to
  X on Dec 14 - no completion since.").
- `reason`: short, class-specific ("Un-actioned ask from your chat",
  "Hermes committed to this and never closed it", "Waiting on your reply").
- `topic`: `chats` (single topic so the existing affinity learning and the FM
  curator treat chats as one tunable axis).
- `importance`: base 0.55 (ask) / 0.5 (commitment) / 0.45 (stalled) + the
  usual affinity delta, hard ceiling 0.8 so chat cards never outrank a
  recorded meeting (0.86).
- `discuss_prompt`: "Continue our chat from <date>: '<title>'. Pick up where
  we left off and finish it." - the app's Discuss action already opens a chat
  with a prompt; the prompt text carries the context so no new deep-link
  plumbing is needed for v1.

## Privacy rules

- **Box-only mining.** The scan runs locally in the hourly gmail-workflows
  cycle; message bodies never leave the machine. The optional GLM pass calls
  the local brain endpoint on localhost (see pipeline); no external calls.
- **Minimal card text.** Cards carry clipped title + one-line body only -
  never raw transcripts, never attachments, never secret-store values
  (`state/secrets.json` contents are not read; if a clipped line looks like a
  credential - contains `=` pairs or `key`/`token` words - it is skipped in
  favor of the next sentence).
- **Per-source toggle.** `ideas_prefs.gain show_chats` (default on), handled
  exactly like `show_starters` / `show_updates` in `feed.py`: the feed build
  drops `kind == "chat"` items when off.
- **Deleted-list.** Chat card ids go into the existing
  `console/feed_feedback.json` deleted set via the normal delete action; the
  feed build already filters deleted ids, and the miner also reads the
  deleted set to mark those anchors permanently dismissed (no re-surfacing
  after a delete, even if the heuristic still fires).
- Read-only db access; the miner writes only its own files under the
  gmail-workflows data dir.

## Pipeline shape

New module `chat_ideas.py` next to `feed.py`:

```
chat_ideas.py scan   # heuristic pass -> data/state/chat_candidates.json
chat_ideas.py refine # optional box-GLM pass rewriting top-K card text
```

1. **Heuristic scan** (always runs): regex/marker pass over the window
   defined above -> candidate cards + `seen` ledger
   (`chat_candidates.json` holds `{generated, candidates:[...], seen:{id:ts}}`).
   Deterministic, no model dependency, testable with fixture sessions.
2. **GLM refine** (best-effort): top-K candidates by heuristic score are
   rewritten by the local brain (HTTP POST to the localhost endpoint, short
   timeout, plain urllib) into a cleaner title/body + class confirmation.
   Any failure falls back to the heuristic text; the hourly cycle must never
   block or fail on the brain being down (brain-guardrails: the miner only
   ever *calls* :8888, never manages it).
3. **Wire-in (S3)**: `run_once.sh` gains a `chat ideas scan+refine` step
   immediately before the `muse feed + ideas snapshot` step;
   `feed.py` gains a loader for `chat_candidates.json` merged into the
   snapshot pool with the cap `MAX_CHAT_CARDS = 5` per snapshot, the
   `show_chats` pref filter, deleted/seen suppression, and the importance
   ceiling. `synthesize_ideas_prompt` may mention chat follow-ups when the
   affinities for topic `chats` are positive (same mechanism as existing
   topics).
4. **Curator telemetry (S4)**: the curator-watch profile exists but has no
   cron; wire the monitor so FM events for `kind:"chat"` cards land in
   `curator_events.jsonl` like every other card, giving the on-device
   re-ranker feedback for the `chats` axis.
5. **UX (S5)**: no app changes required for v1 (cards render via the
   existing item schema); TestFlight build + Mazin's confirm/flag pass.

## Non-goals (v1)

- No two-way write to the session store; the miner is read-only.
- No a2a/peer sessions, no other profiles' dbs, no backfill beyond 21 days.
- No per-chat-type affinity split (one `chats` topic).
