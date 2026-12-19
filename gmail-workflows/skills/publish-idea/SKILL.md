---
name: publish-idea
description: "Publish a concise Idea card to Mazin's Ideas page in the Hermes app (add, list, remove)."
version: 1.0.0
author: Mazin Biviji
license: MIT
platforms: [linux]
metadata:
  hermes:
    tags: [ideas, feed, bots, suggestions]
    related_skills: [gmail-workflows, bot-fleet-ops]
---

# Publish an Idea

Any bot can put a high-signal suggestion on Mazin's **Ideas** page, the same way
bots hand work to each other through shared files and small scripts: write the
idea with the CLI below and the Ideas snapshot refreshes immediately.

## When to publish
- You found something actionable for Mazin that deserves a card: a follow-up, a
  workflow worth setting up, a decision to make.
- Do **not** publish routine status, duplicates, or anything about the shadow
  bot mailbox.

## Before publishing
Read `~/.hermes/gmail-workflows-data/console/ideas_prefs.json`:
- `focus` (`both` | `work` | `personal`): set `--audience` to match; a card
  outside the current focus stays hidden until the focus changes.
- `page_prompt`: follow it for what Mazin wants to see right now.

Keep it concise: title <= 80 chars, summary <= 200 chars, why <= 240 chars.

## Commands
```bash
FEED=~/projects/mesher-tob/gmail-workflows/feed.py

# publish (or update the same idea: same bot + title, or same --id)
python3 "$FEED" add-idea --bot <your-bot-name> \
  --title "Follow up on Monday's sync" \
  --summary "3 action items from the Vexa transcript are unassigned." \
  --audience work \
  --why "Meeting recorded today; action items not yet tracked." \
  --steps "Assign owners|Set due dates" \
  --action-label "Draft follow-ups" \
  --action-prompt "Draft follow-up messages for Monday's sync action items:"

# or pass the same fields as JSON on stdin
echo '{"title":"...","summary":"...","bot":"<your-bot-name>","audience":"both"}' | python3 "$FEED" add-idea

python3 "$FEED" list-ideas          # bot-published ideas
python3 "$FEED" remove-idea <id>    # withdraw one
```

Optional: `--icon` (emoji), `--id` (stable id for updates),
`--questions-json` (same shape as starter idea questions).

The card shows "From <your-bot-name>", and Discuss / its action opens a chat
with the bot that published it. If Mazin deletes the card, it stays hidden.
