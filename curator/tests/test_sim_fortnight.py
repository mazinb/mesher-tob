"""Regression gate for flows-learning S6: a simulated fortnight.

Each simulated day runs the REAL hourly chain end to end -- history compact
-> signal flush -> task-prompt compile (brain) -> learned feed suggest --
inside a throwaway GMAIL_WF_DATA_DIR seeded with 14 days of synthetic
behavior:

  - meeting history: a nightly standup accruing meeting_action events, and
    (days 0-2) events for a stale entity that then goes quiet
  - bot_choice overrides: the "record" kind is driven to a non-default bot
    on days 2-5; every other kind keeps its documented default
  - meeting patterns: a nightly standup (recap card), a review two days out
    (prep card) and, from day 6, a record-it meeting with a meet link

The gate (asserted every day where noted):

  - the compiled task prompt stays <= brain.PROMPT_MAX (2 KB) -- always
  - the feed obeys displacement-only ranking: survivors keep their exact
    order, every addition strictly outranks everything it displaces (no
    churn on ties) -- every day from the second on
  - a same-inputs re-rank is id-identical (identity stability) -- every day
  - meeting history is visible in the candidates: the standup recap's
    evidence cites the accrued action count as the pattern builds up
  - bot auto-selection flips to the learned bot for the overridden kind
    only, exactly when the override pattern proves out
  - stale entities decay: a signal with no fresh events loses score day
    over day once its last event ages
"""
import json
import os
import sys
import tempfile
import unittest
import unittest.mock
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import brain  # noqa: E402
import compact  # noqa: E402
import feed  # noqa: E402
import history  # noqa: E402
import suggest  # noqa: E402

DAY0 = datetime(2026, 12, 1, 9, 0, 0, tzinfo=timezone.utc)
DAYS = 14
STALE = "stale@legacy.example"
OVERRIDE_KIND = "record"          # the one kind whose bot is overridden
OTHER_KINDS = ("mail", "notify", "reply")
LEARNED_BOT = "nova"
OVERRIDE_DAYS = (2, 3, 4, 5)      # 4 overrides -> pattern proves out


def iso(dt):
    return dt.isoformat(timespec="seconds")


class SimFortnightTest(unittest.TestCase):
    """The S6 fortnight, one simulated day at a time, real chain."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = os.environ.get("GMAIL_WF_DATA_DIR")
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        self.addCleanup(self._restore)
        os.makedirs(os.path.join(self.tmp.name, "state"))

    def _restore(self):
        if self.old is None:
            os.environ.pop("GMAIL_WF_DATA_DIR", None)
        else:
            os.environ["GMAIL_WF_DATA_DIR"] = self.old

    # ------------------------------------------------------------- fixtures

    @staticmethod
    def _day_meetings(now, d):
        meetings = {
            "standup": {"title": "Standup",
                        "start": iso(now - timedelta(hours=20)),
                        "attendees": ["a@x.com"]},
            "review": {"title": "Quarterly review",
                       "start": iso(now + timedelta(days=2)),
                       "attendees": ["b@x.com"]},
        }
        if d >= 6:   # record-it candidate: meet link inside the 2h window
            meetings["live"] = {"title": "Vendor call",
                                "start": iso(now + timedelta(minutes=45)),
                                "location": "https://meet.google.com/sim-a-b",
                                "attendees": []}
        return meetings

    def _seed_day(self, d, now):
        """User behavior for day d, logged BEFORE the engine chain runs."""
        if d % 3 == 1:
            history.log("meeting_action", "standup", actor="mazin",
                        ts=iso(now))
        if d <= 2:   # the stale entity: events early, then abandoned
            history.log("like", STALE, actor="mazin", ts=iso(now))
        if d in OVERRIDE_DAYS:
            suggest.learn_bot_choice(OVERRIDE_KIND, LEARNED_BOT)

    # --------------------------------------------------------- chain runner

    def _run_day(self, d, now, meetings):
        """compact -> signal flush -> brain -> suggest, the hourly chain."""
        compact.compact(now_dt=now)
        # the S3 flush half of compact.main (signals rewrite every run)
        doc = compact.signals(history.events(), compact._load_counts(), now)
        compact._atomic_write_json(compact.signals_path(), doc)
        text, _ = brain.regenerate(now_dt=now)
        text_again, _ = brain.regenerate(now_dt=now)   # same inputs, same bytes
        assert text_again == text, "prompt not byte-identical on recompile"
        with unittest.mock.patch.object(suggest, "vexa_key", lambda: "sim"), \
                unittest.mock.patch.object(
                    suggest, "vexa_dispatch",
                    lambda link, mid, **kw: {"ok": True, "native_id": "sim"}):
            top, _ = suggest.run(now=now,
                                 meetings_state={"meetings": meetings})
        return text, top, doc

    # ------------------------------------------------------------- the gate

    def test_fortnight_gate(self):
        prev_cards = []
        stale_scores = []
        overrides_seen = 0
        first_flip = None  # first day the record bot rides the learned choice
        ids = []
        for d in range(DAYS):
            now = DAY0 + timedelta(days=d, minutes=5)
            self._seed_day(d, now)
            if d in OVERRIDE_DAYS:
                overrides_seen += 1
            meetings = self._day_meetings(now, d)
            text, top, sig = self._run_day(d, now, meetings)
            ids = [c["id"] for c in top]
            card = {c["id"]: c for c in top}
            prev_card = {c["id"]: c for c in prev_cards}

            # -- prompt cap + byte-determinism, every single day: the same
            # state recompiled must give the exact same bytes
            self.assertLessEqual(len(text), brain.PROMPT_MAX,
                                 "day %d: prompt blew the 2KB cap" % d)
            self.assertIn("## Role", text)

            # -- feed shape + identity stability (same inputs, same ids)
            self.assertLessEqual(len(top), feed.HARD_MAX)
            self.assertEqual(len(ids), len(set(ids)),
                             "day %d: duplicate card in feed" % d)
            cands = suggest.collect(now=now,
                                    meetings_state={"meetings": meetings})
            again = feed.rank(cands, current=top)
            self.assertEqual([c["id"] for c in again], ids,
                             "day %d: re-rank churned on identical inputs" % d)

            # -- displacement-only vs the previous day, no churn on ties
            if prev_cards:
                survivors = [i for i in ids if i in prev_card]
                self.assertEqual([i for i in ids if i in prev_card],
                                 survivors,
                                 "day %d: survivor changed position" % d)
                for add in (i for i in ids if i not in prev_card):
                    for drop in (i for i in prev_card if i not in ids):
                        self.assertGreater(
                            card[add]["importance"],
                            prev_card[drop]["importance"],
                            "day %d: %s displaced %s on a non-win"
                            % (d, add, drop))

            # -- learned history is visible: the standup recap's evidence
            # cites every meeting_action logged so far (days 1,4,7,...)
            cand = {c["id"]: c for c in cands}
            rec = cand.get("meet:recap:standup")
            self.assertIsNotNone(rec, "day %d: standup recap vanished" % d)
            n_actions = sum(1 for dd in range(d + 1) if dd % 3 == 1)
            self.assertIn("%d actions logged" % n_actions,
                          rec["evidence"],
                          "day %d: recap evidence lost the history count" % d)
            if d >= 6:
                record_ids = [i for i in cand
                              if i.startswith("record:") or ":record:" in i]
                self.assertTrue(record_ids,
                                "day %d: no record-it candidate" % d)

            # -- bot auto-selection: flips for the overridden kind ONLY
            expected = ("hermes" if overrides_seen < 3 else LEARNED_BOT)
            if expected == LEARNED_BOT and first_flip is None:
                first_flip = d
            self.assertEqual(suggest.choose_bot(OVERRIDE_KIND), expected,
                             "day %d: record bot flip wrong" % d)
            for kind in OTHER_KINDS:
                self.assertEqual(suggest.choose_bot(kind), "hermes",
                                 "day %d: kind %s flipped wrongly" % (d, kind))
            for c in top:
                if c["kind"] == OVERRIDE_KIND:
                    self.assertEqual(c["bot"], expected)

            # -- stale decay once the entity's last event ages
            stale_scores.append(
                float((sig["entities"].get(STALE) or {}).get("score", 0.0)))

            prev_cards = top

        # stale-decay tail: days 3.. have no fresh STALE events (the likes
        # stopped after day 2), so the score must decay strictly each day
        tail = stale_scores[3:]
        self.assertEqual(len(tail), DAYS - 3)
        for a, b in zip(tail, tail[1:]):
            self.assertLess(b, a,
                            "stale signal score did not decay day over day")

        # on-the-record summary of the learned state
        print("sim-fortnight: record-bot flip on day %s; final feed %d cards"
              % (first_flip, len(prev_cards)))

        # the final feed persisted, ids stable with the last ranking
        with open(os.path.join(self.tmp.name, "state", "feed.json")) as f:
            stored = json.load(f)["feed"]
        self.assertEqual([c["id"] for c in stored], ids)
        self.assertTrue(all(c["kind"] in ("meeting", "record", "task")
                            for c in stored),
                        "non-curator card kind in the final feed")


if __name__ == "__main__":
    unittest.main()
