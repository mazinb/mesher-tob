#!/usr/bin/env python3
"""Task-prompt compiler for gmail-workflows (plan: flows-learning S4).

Regenerates the flow/brain context prompt -- "the task main prompt" -- every
hourly run, from three deterministic parts:

  1. BASE ROLE   the terse in-repo role text (what this engine is for)
  2. LEARNED     the compaction summary: top entities from the S3 signal
                 aggregates (state/signals.json), score-sorted, with the
                 like/dismiss/approve counts that earned the score
  3. RECENT      the top recent signals: highest-decayed-weight events of
                 the last RECENT_HOURS from history.jsonl

Hard rules:
  - the prompt is <= PROMPT_MAX chars (lowest-value LEARNED/RECENT lines are
    dropped until it fits; the role never truncates)
  - deterministic: same aggregates + events + now -> byte-identical prompt
  - versioned: state/task_prompt.md plus keep-5 history (task_prompt.1.md is
    the previous version ... .4.md the oldest); a byte-identical regenerate
    touches nothing, so versions only exist for real changes

The scoring half (S5 suggest) loads this prompt: entities named in LEARNED
get an importance bonus, so the feed learns what the learned context cares
about.

Usage:
  brain.py compile [--dry-run] [--json]
"""
import argparse
import json
import os
import re
import sys
from datetime import datetime, timedelta, timezone

import compact
import history
import paths

PROMPT_MAX = 2048            # hard cap, chars
MAX_LEARNED = 8              # entities named in LEARNED, before culling
MAX_RECENT = 6               # recent signal lines, before culling
RECENT_HOURS = 48
KEEP_VERSIONS = 5            # current + 4 rotated copies

BASE_ROLE = (
    "You run Mazin's mail/workflow engine: watch the connected inboxes and\n"
    "calendar, act on the patterns that earned trust, stay quiet otherwise.\n"
    "The LEARNED and RECENT sections below are the measured truth about what\n"
    "Mazin keeps liking and what he dismisses -- prefer entities with\n"
    "positive scores, demote the negative ones, never re-ask settled rules.\n"
)

PROMPT_NAME = "task_prompt.md"
_ENTITY_LINE = re.compile(r"^- (?P<entity>.+?) \| score=(?P<score>-?[\d.]+)")
MAX_PRIORS = 8              # muse prior entities compiled into the prompt

# S8 muse priors (A2A): the muse agent's answers to docs/muse-quiz.md land as
# JSON at ~/.hermes/cache/muse-a2a/priors.json (schema in that doc); the lead
# relays them. Absent/corrupt file == no priors, every path below is a no-op.
MUSE_PRIORS_ENV = "MUSE_A2A_PRIORS"
MUSE_PRIORS_DEFAULT = os.path.expanduser(
    "~/.hermes/cache/muse-a2a/priors.json")


def priors_path():
    """The muse priors JSON; env-overridable so tests stay hermetic."""
    env = os.environ.get(MUSE_PRIORS_ENV, "").strip()
    return env or MUSE_PRIORS_DEFAULT


def load_priors(path=None):
    """entity -> prior weight in [0,1]; {} when absent/corrupt/malformed."""
    try:
        with open(path or priors_path()) as f:
            doc = json.load(f)
    except (OSError, ValueError):
        return {}
    ents = doc.get("entities") if isinstance(doc, dict) else None
    if not isinstance(ents, dict):
        return {}
    out = {}
    for name, cell in ents.items():
        name = str(name).strip()
        if not name:
            continue
        w = cell.get("weight") if isinstance(cell, dict) else cell
        try:
            w = float(w)
        except (TypeError, ValueError):
            continue
        out[name] = max(0.0, min(1.0, w))
    return out


def prior_weight(entity, priors=None):
    """The muse prior for one entity, or None when unprioritized."""
    priors = load_priors() if priors is None else priors
    return priors.get(str(entity))


def prompt_path(version=0):
    """state/task_prompt.md (0) or the kept version .1-.4."""
    name = PROMPT_NAME if version == 0 else "task_prompt.%d.md" % version
    return paths.under("state", name)


def compile_prompt(signals_doc, events, now_dt):
    """Deterministic prompt text from S3 aggregates + raw recent events."""
    now = now_dt.astimezone(timezone.utc)

    entities = (signals_doc or {}).get("entities", {})
    top = sorted(entities.items(),
                 key=lambda kv: (-kv[1].get("score", 0.0), kv[0]))[:MAX_LEARNED]
    learned = []
    for entity, cell in top:
        bits = []
        for t, c in cell.get("types", {}).items():
            if c.get("n"):
                bits.append("%ss %d" % (t, c["n"]))
        learned.append("- %s | score=%s (%s)"
                       % (entity, cell.get("score", 0.0), ", ".join(bits) or "-"))

    cutoff = now - timedelta(hours=RECENT_HOURS)
    recent_events = []
    for e in events or []:
        try:
            dt = datetime.fromisoformat(str(e.get("ts", "")))
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
        except ValueError:
            continue
        if dt < cutoff:
            continue
        w = compact.decay_weight(e.get("ts"), now) * compact.polarity(e.get("type"))
        recent_events.append((w, e.get("ts", ""), str(e.get("type", "?")),
                              str(e.get("entity", ""))))
    recent_events.sort(key=lambda t: (-t[0], t[1], t[2], t[3]))
    recent = ["- %s %s %s (w=%.3f)" % (ts, etype, entity, w)
              for w, ts, etype, entity in recent_events[:MAX_RECENT]]

    body_role = BASE_ROLE.rstrip("\n")
    parts = ["# Task prompt", "", "## Role", body_role, "", "## Learned"]
    parts += learned or ["- (no learned entities yet)"]
    parts += ["", "## Recent signals"]
    parts += recent or ["- (no recent signals)"]
    # S8 muse priors: blended as a scoring block after the measured signals;
    # absent priors file leaves the prompt byte-identical to S4-S6 shape.
    priors = load_priors()
    if priors:
        parts += ["", "## Priors"]
        for name, w in sorted(priors.items(),
                              key=lambda kv: (-kv[1], kv[0]))[:MAX_PRIORS]:
            parts.append("- %s | prior=%.2f" % (name, w))
    text = "\n".join(parts)

    # hard cap: drop lowest-priority lines (last LEARNED, then last RECENT)
    # until it fits; the role and headers never truncate
    learned_i = parts.index("## Learned")
    recent_i = parts.index("## Recent signals")
    while len(text) > PROMPT_MAX:
        if len(parts) - 1 > recent_i + 1 and len(parts) - 1 > recent_i:
            dropped = False
            for idx in range(len(parts) - 1, recent_i, -1):
                if parts[idx].startswith("- ") and parts[idx] != \
                        "- (no recent signals)":
                    del parts[idx]
                    dropped = True
                    break
            if dropped:
                text = "\n".join(parts)
                continue
        dropped = False
        for idx in range(recent_i - 1, learned_i, -1):
            if parts[idx].startswith("- ") and parts[idx] != \
                    "- (no learned entities yet)":
                del parts[idx]
                dropped = True
                break
        if not dropped:
            break
        text = "\n".join(parts)
    return text[:PROMPT_MAX]


def _atomic_write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def save_prompt(text):
    """Persist the prompt; rotate keep-5 versions only on a real change.

    Returns the number of versions rotated (0 when byte-identical).
    """
    current = prompt_path()
    try:
        with open(current) as f:
            old = f.read()
    except (FileNotFoundError, ValueError, OSError):
        old = None
    if old == text:
        return 0
    if old is not None:
        for v in range(KEEP_VERSIONS - 1, 0, -1):
            src, dst = prompt_path(v), prompt_path(v + 1)
            if v + 1 >= KEEP_VERSIONS:
                continue
            if os.path.exists(src):
                os.replace(src, dst)
        os.replace(current, prompt_path(1))
    _atomic_write(current, text)
    return 1


def load_prompt(path=None):
    """The live compiled prompt; '' when none exists yet."""
    try:
        with open(path or prompt_path()) as f:
            return f.read()
    except (FileNotFoundError, ValueError, OSError):
        return ""


def prompt_entities(path=None):
    """entity -> learned score, parsed from the live prompt's LEARNED lines."""
    out = {}
    in_learned = False
    for line in load_prompt(path).splitlines():
        if line.strip() == "## Learned":
            in_learned = True
            continue
        if line.startswith("## "):
            in_learned = False
            continue
        m = _ENTITY_LINE.match(line)
        if m and in_learned:
            try:
                out[m.group("entity")] = float(m.group("score"))
            except ValueError:
                continue
    return out


def versions():
    """Existing prompt versions, newest first: [(version, path, mtime)]."""
    out = []
    for v in range(KEEP_VERSIONS):
        p = prompt_path(v)
        try:
            out.append((v, p, os.path.getmtime(p)))
        except OSError:
            continue
    return out


def _load_signals():
    """The live S3 signal doc; {} when missing/corrupt."""
    try:
        with open(compact.signals_path()) as f:
            doc = json.load(f)
        return doc if isinstance(doc, dict) else {}
    except (OSError, ValueError):
        return {}


def regenerate(now_dt=None, dry_run=False):
    """One hourly pass: compile from live state, persist unless dry-run.

    Returns (text, rotated_count)."""
    now_dt = now_dt or datetime.now(timezone.utc).astimezone(timezone.utc)
    text = compile_prompt(_load_signals(), history.events(), now_dt)
    rotated = 0 if dry_run else save_prompt(text)
    return text, rotated


def main():
    ap = argparse.ArgumentParser(description="task-prompt compiler (S4)")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    text, rotated = regenerate(dry_run=a.dry_run)
    if a.json:
        print(json.dumps({"chars": len(text), "rotated": rotated,
                          "entities": prompt_entities(
                              None if a.dry_run else prompt_path())}))
    else:
        sys.stdout.write(text)


if __name__ == "__main__":
    main()
