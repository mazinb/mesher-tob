# Meeting recorder (gmail-workflows)

Calendar meetings -> Vexa gateway bots -> transcripts filed back into the
meeting record (`state/meetings.json`, `recording` key) + runlog. Engine step
`record`, scheduler poll and live transcript leg: see the `recorder.py`
docstring (meeting-recorder S2). Secrets, markers and idempotence rules are
documented there too.

## Template + adopt (meeting-recorder S3)

`templates/meeting-recorder.json` is the canonical flow for the proven
pipeline: **record** (vexa bot joins at the scheduled start, live transcript
while it is on the call, transcript filed after) then **notify** (the
follow-up handoff - summary + action items drafted from the filed
transcript). It validates against the engine flow schema (`engine.py check`).

One meeting, two commands:

```sh
# the editable offer - exact card the app's feed renders, steps included
python3 gmail-workflows/recorder.py offer --meeting <id>

# confirmed adoption - idempotent per meeting
python3 gmail-workflows/recorder.py adopt --meeting <id>
```

- `offer` prints the "Record & follow up" card: title, evidence, importance,
  bot, and `meta.steps` - the pipeline steps the adoption will run, one line
  each. `--json` emits the card dict (the same shape `suggest.py` ranks into
  the feed for meetings starting <2 h out, so chat and app agree).
- `adopt` instantiates the template into the live flow set bound to the
  meeting: flow id `meeting-recorder-<meeting id>`, the `record` step pins
  `meeting_id`, the match keys on the meeting title's words. It also arms the
  scheduler immediately (`state/recorder_seen.json`), so the bot join is live
  without waiting for a matching mail.
- **Idempotent:** a re-adopt replaces the same flow (`author.arm` with
  replace) and rewrites the same armed marker - it updates, never duplicates.
- **Editable before confirm:** every offer line can be dropped/kept per step:
  `adopt --skip notify` (drop steps), `--keep record` (keep only these),
  `--subject t1,t2` (override the match tokens). The offer printout shows the
  exact confirm/edit one-liners.
- `adopt --dry-run` prints the would-merge flow and writes nothing.

Saying "record <meeting>" in chat lands on the same offer: run the `offer`
one-liner above, edit if wanted, then confirm with the `adopt` one-liner.
