# Muse A2A quiz — flows-learning S8

Questions for the **muse** agent, plus the machine-readable shape of the reply.
The lead relays muse's answers; the engine consumes only the `priors.json`
file described at the bottom. Everything else here is context for the answers.

## The quiz

**1. Attention-worthiness heuristics.** When you decide a thread/sender/topic
deserves Mazin's eyes *right now*, what signs weigh most? (e.g. deadline
proximity, sender history, thread velocity, explicit asks vs FYI.) Name the
concrete entities — senders, domains, topics — you would up-weight, each with
a confidence in `[0,1]`.

**2. Proactivity bar.** The engine's feed only shows the top-5 and the bots
act only on patterns that earned trust. How proactive should the engine be on
Mazin's behalf, and what does an action need to prove before it runs without
asking? (One paragraph, plus any entities you would pre-trust.)

**3. Suppression rules.** What should the engine *never* surface or ping
about? Digests, newsletters, receipts, calendar noise — name the patterns and
the entities you would down-weight or suppress outright.

**4. Prompt shape.** The engine compiles a task prompt (role + learned
entity scores + recent signals) that drives its hourly scoring. What would
you add or reshape so a second engine could reuse your judgment? Entities,
weights, and any standing instructions — concrete, not philosophy.

## Reply format: `priors.json`

Drop the machine-readable part of the reply at:

```
~/.hermes/cache/muse-a2a/priors.json
```

Schema (engine contract; unknown fields are ignored, bad weights are skipped):

```json
{
  "generated": "2026-12-19T09:00:00+00:00",
  "source": "muse",
  "entities": {
    "invoices@vendor.example": {"weight": 0.8, "note": "always actioned"},
    "news@digest.example":     {"weight": 0.2, "note": "batch reading only"}
  }
}
```

- `entities` maps an entity (sender email, flow id, topic key — exactly the
  string the engine will see in its data) to a weight in `[0,1]`:
  `1.0` = always worth attention, `0.0` = suppress-worthy. Optional `note`
  is the one-line why, for the humans.
- Weights are clamped to `[0,1]`; at most the top 8 by weight are compiled
  into the task prompt's `## Priors` block.
- Engine behavior: mail candidates from a priorized sender score up to
  `+0.10 x weight` higher in the feed ranker; the prompt block versioned with
  the rest of `state/task_prompt.*.md`. A missing or corrupt file is a
  silent no-op — the engine never blocks on muse.
- Re-quiz: rerun this quiz when the muse agent's heuristics materially change
  (a major muse-a2a update); `generated` in priors.json dates the answers so
  staleness is visible.
