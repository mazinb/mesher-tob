#!/bin/sh
# curator: one idea-curation cycle.
#
#   1. recorder poll        - vexa meeting bots + live transcript ingest
#   2. agent task ingest    - tasks queued by agents/app (consumed once)
#   3. history compact      - learning-loop decay
#   4. task prompt compile  - brain prompt (<=2KB, 5 versions kept)
#   5. learned feed suggest - rank meeting/vexa/task candidates into the feed
#   6. chat ideas           - scan + refine open loops from Hermes chats
#   7. feed snapshot        - console feed/ideas/candidates snapshots
#   8. console apply        - apply app requests, refresh console snapshot
#
# Everything is idempotent: the recorder seen-file and the engine's
# per-(flow,entity) state make a re-run a no-op for already-handled work.
# --dry-run writes nothing. A flock keeps the timer from overlapping.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
PYTHON="${GMAIL_WF_PYTHON:-python3}"
DRY="${1:-}"
[ "${DRY}" = "--dry-run" ] || [ -z "${DRY}" ] || { echo "usage: run_once.sh [--dry-run]"; exit 2; }

# single-flight lock; a skipped cycle is fine, the next tick catches up
exec 9>"/tmp/curator.lock"
flock -n 9 || { echo "run_once: previous cycle still running, skipping"; exit 0; }

step() { echo "== run_once: $1"; }

step "recorder poll (meeting bots + live transcript)"
"${PYTHON}" "${HERE}/recorder.py" poll ${DRY} || echo "warn: recorder poll failed"

step "agent task ingest (learn S8)"
"${PYTHON}" "${HERE}/tasks_ingest.py" process ${DRY} || echo "warn: task ingest failed"

if [ -z "$DRY" ]; then
    step "history compact (learn S2)"
    "${PYTHON}" "${HERE}/compact.py" || echo "warn: history compact failed"

    step "task prompt compile (learn S4)"
    "${PYTHON}" "${HERE}/brain.py" || echo "warn: task prompt compile failed"

    step "learned feed suggest (learn S5)"
    "${PYTHON}" "${HERE}/suggest.py" || echo "warn: feed suggest failed"

    step "chat ideas scan+refine (ideas-from-chats S3)"
    "${PYTHON}" "${HERE}/chat_ideas.py" scan || echo "warn: chat ideas scan failed"
    "${PYTHON}" "${HERE}/chat_ideas.py" refine || echo "warn: chat ideas refine failed"

    step "idea sift compose (ideas-total-sift S1)"
    "${PYTHON}" "${HERE}/idea_sift.py" run || echo "warn: idea sift failed"

    step "muse feed + ideas snapshot"
    "${PYTHON}" "${HERE}/feed.py" refresh --respect-frequency || echo "warn: muse feed snapshot failed"

    step "history stats -> runlog (learn S2, counts only)"
    "${PYTHON}" "${HERE}/history.py" stats-log || echo "warn: history stats failed"
fi

step "console apply + refresh"
"${PYTHON}" "${HERE}/console.py" apply ${DRY}

echo "== run_once: done"
