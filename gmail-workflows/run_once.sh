#!/bin/sh
# gmail-workflows: one full cycle (plan: gmail-flows-v4 S3).
#
#   1. bot26 companion poll   - ingest new mail into the local mirror (log)
#   2. rules_email poll       - rule:/approve authoring, allowlist-enforced
#   3. router poll            - route every other bot26 mail into flows
#   4. capture poll           - manual runs + ask/offer capture loop (S9)
#   5. bot dispatch           - deliver queued agent messages
#   6. recorder poll          - meeting bots + live transcript (meeting-recorder S2)
#   7. console apply          - apply app requests, refresh console snapshot
#
# Everything is idempotent: companion seen-file, rules seen-file, router
# seen-file and the engine's per-(flow,message) run state make a re-run a
# no-op for already-handled mail. --dry-run writes nothing and sends nothing.
# A flock keeps the timer from overlapping a still-running cycle.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
PYTHON="${GMAIL_WF_PYTHON:-python3}"
DRY="${1:-}"
[ "${DRY}" = "--dry-run" ] || [ -z "${DRY}" ] || { echo "usage: run_once.sh [--dry-run]"; exit 2; }

# single-flight lock; a skipped cycle is fine, the next tick catches up
exec 9>"/tmp/gmail-workflows.lock"
flock -n 9 || { echo "run_once: previous cycle still running, skipping"; exit 0; }

step() { echo "== run_once: $1"; }

step "companion poll (mirror + log)"
"${PYTHON}" "${HERE}/companion.py" poll ${DRY}

step "rules_email poll (allowlist guards)"
"${PYTHON}" "${HERE}/rules_email.py" poll ${DRY}

step "router poll (flows)"
"${PYTHON}" "${HERE}/router.py" poll ${DRY}

step "capture poll (manual runs + rule offers)"
"${PYTHON}" "${HERE}/capture.py" poll ${DRY}

step "bot dispatch (queued agent messages)"
"${PYTHON}" "${HERE}/bot.py" run ${DRY}

step "recorder poll (meeting bots + live transcript, meeting-recorder S2)"
"${PYTHON}" "${HERE}/recorder.py" poll ${DRY} || echo "warn: recorder poll failed"

step "mailbox accounts refresh (Settings -> Mailboxes)"
if [ -z "$DRY" ]; then
    "$PYTHON" "$HERE/mailbox_accounts.py" || echo "warn: mailbox accounts refresh failed"
fi

step "console apply + refresh"
"${PYTHON}" "${HERE}/console.py" apply ${DRY}

step "agent task ingest (learn S8)"
"${PYTHON}" "${HERE}/tasks_ingest.py" process ${DRY} || echo "warn: task ingest failed"

step "inbox suggestions (flows-polish S6)"
"${PYTHON}" "${HERE}/suggestions.py" || echo "warn: suggestions step failed"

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

    step "muse feed + ideas snapshot"
    "${PYTHON}" "${HERE}/feed.py" refresh --respect-frequency || echo "warn: muse feed snapshot failed"

    step "history stats -> runlog (learn S2, counts only)"
    "${PYTHON}" "${HERE}/history.py" stats-log || echo "warn: history stats failed"
fi

echo "== run_once: done"
