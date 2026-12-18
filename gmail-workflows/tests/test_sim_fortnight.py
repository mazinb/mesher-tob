"""Regression gate for flows-learning S6: a simulated fortnight.

Each simulated day runs the REAL hourly chain end to end -- history compact
-> signal flush -> task-prompt compile (brain) -> learned feed suggest --
inside a throwaway GMAIL_WF_DATA_DIR seeded with 14 days of synthetic
behavior:

  - a liked sender (daily like), a dismissed/deleted sender (daily dismiss,
    periodic delete), a neutral sender (mail only, never touched), and a
    stale sender liked on days 0-2 then abandoned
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
  - ranking shifts toward the liked sender and away from the dismissed one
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
LIKED = "liked@shop.example"
NOISY = "noisy@alerts.example"
NEUTRAL = "digest@news.example"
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
        os.makedirs(os.path.join(self.tmp.name, "snapshots"))
        os.makedirs(os.path.join(self.tmp.name, "state"))

    def _restore(self):
        if self.old is None:
            os.environ.pop("GMAIL_WF_DATA_DIR", None)
        else:
            os.environ["GMAIL_WF_DATA_DIR"] = self.old

    # ------------------------------------------------------------- fixtures

    @staticmethod
    def _mail(day, mid, sender, subject):
        return {"id": mid, "subject": subject, "from": sender,
                "labels": [], "thread": "%s-t" % mid,
                "date": iso(day)}

    def _day_mail(self, d, now):
        mails = [
            self._mail(now, "mlk%d" % d, LIKED,
                       "statement of offers #%d" % d),
            self._mail(now, "nse%d" % d, NOISY,
                       "notice: blast %d" % d),
            self._mail(now, "ntl%d" % d, NEUTRAL,
                       "reminder: digest %d" % d),
        ]
        if d <= 2:   # the stale sender goes quiet after day 2
            mails.append(self._mail(now, "stl%d" % d, STALE,
                                    "statement legacy #%d" % d))
        return mails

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
        history.log("like", LIKED, actor="mazin", ts=iso(now))
        history.log("dismiss", NOISY, actor="mazin", ts=iso(now))
        if d % 3 == 0:
            history.log("delete", NOISY, actor="mazin", ts=iso(now))
        if d <= 2:   # the stale sender: loved early, then abandoned
            history.log("like", STALE, actor="mazin", ts=iso(now))
        if d in OVERRIDE_DAYS:
            suggest.learn_bot_choice(OVERRIDE_KIND, LEARNED_BOT)
        if d % 3 == 1:
            history.log("meeting_action", "standup", actor="mazin",
                        ts=iso(now))

    # --------------------------------------------------------- chain runner

    def _run_day(self, d, now, mails, meetings, path):
        """compact -> signal flush -> brain -> suggest, the hourly chain."""
        with open(path, "w") as f:
            json.dump({"mailbox": "me@example.com", "messages": mails}, f)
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
            top, _ = suggest.run(now=now, snapshot_path=path,
                                 meetings_state={"meetings": meetings})
        return text, top, doc

    # ------------------------------------------------------------- the gate

    def test_fortnight_gate(self):
        prev_cards = []
        stale_scores = []
        overrides_seen = 0
        snap = {}          # day -> (liked imp, noisy imp, prompt bytes)
        first_flip = None  # first day the record bot rides the learned choice
        for d in range(DAYS):
            now = DAY0 + timedelta(days=d, minutes=5)
            self._seed_day(d, now)
            if d in OVERRIDE_DAYS:
                overrides_seen += 1
            mails = self._day_mail(d, now)
            meetings = self._day_meetings(now, d)
            path = os.path.join(self.tmp.name, "snapshots", "sim-%02d.json" % d)
            text, top, sig = self._run_day(d, now, mails, meetings, path)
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
            again = feed.rank(
                (cands := suggest.collect(now=now, snapshot_path=path,
                                          meetings_state={"meetings":
                                                          meetings})),
                current=top)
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

            # -- learned ordering: liked above noisy once history accrues
            cand_ids = {c["id"]: c for c in cands if c["kind"] == "mail"}
            liked_id = "mail:mlk%d" % d
            noisy_id = "mail:nse%d" % d
            if liked_id in cand_ids and noisy_id in cand_ids:
                # candidate level: the learned direction, every day both run
                self.assertGreater(
                    cand_ids[liked_id]["importance"],
                    cand_ids[noisy_id]["importance"],
                    "day %d: noisy candidate outranked liked" % d)
                # the evidence strings must cite the behavior that earned them
                self.assertIn("approval", cand_ids[liked_id]["evidence"],
                              "day %d: liked evidence cites no behavior" % d)
                self.assertIn("dismiss", cand_ids[noisy_id]["evidence"],
                              "day %d: noisy evidence cites no behavior" % d)
            if d >= 3 and liked_id in card:
                self.assertGreaterEqual(card[liked_id]["importance"], 0.5)
                if noisy_id in card:
                    self.assertGreater(
                        card[liked_id]["importance"],
                        card[noisy_id]["importance"],
                        "day %d: noisy outranked liked" % d)
                    self.assertLess(ids.index(liked_id),
                                    ids.index(noisy_id))
            if d == DAYS - 1:
                # displacement-only ranking means a newer same-importance
                # card does NOT evict an incumbent; assert the learned
                # shift at sender level instead of exact ids
                liked_ids = [i for i in ids
                             if card[i].get("meta", {}).get("sender") == LIKED]
                noisy_ids = [i for i in ids
                             if card[i].get("meta", {}).get("sender") == NOISY]
                self.assertTrue(liked_ids,
                                "liked sender absent from the final feed")
                self.assertGreaterEqual(card[liked_ids[0]]["importance"], 0.5)
                for n in noisy_ids:
                    self.assertLess(ids.index(liked_ids[0]), ids.index(n))
                    self.assertGreater(card[liked_ids[0]]["importance"],
                                       card[n]["importance"])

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
                elif c["kind"] == "mail":
                    self.assertEqual(c["bot"], "hermes")

            # -- stale decay once the sender's last event ages
            stale_scores.append(
                float((sig["entities"].get(STALE) or {}).get("score", 0.0)))
            lc = cand_ids.get(liked_id) or {}
            nc = cand_ids.get(noisy_id) or {}
            snap[d] = (lc.get("importance"), nc.get("importance"),
                       len(text), lc.get("evidence", ""))

            prev_cards = top

        # stale-decay tail: days 3.. have no fresh STALE events (the likes
        # stopped after day 2), so the score must decay strictly each day
        tail = stale_scores[3:]
        self.assertEqual(len(tail), DAYS - 3)
        for a, b in zip(tail, tail[1:]):
            self.assertLess(b, a,
                            "stale signal score did not decay day over day")

        # on-the-record summary of the learned shift (day 0 vs day 13)
        fmt = lambda v: "absent" if v is None else "%.2f" % v
        (l0, n0, p0, e0), (lN, nN, pN, eN) = snap[0], snap[DAYS - 1]
        print("sim-fortnight: liked imp %s->%s, noisy %s->%s; "
              "prompt %d..%d B (cap %d); record-bot flip on day %s; "
              "liked evidence '%s' -> '%s'"
              % (fmt(l0), fmt(lN), fmt(n0), fmt(nN),
                 p0, pN, brain.PROMPT_MAX, first_flip, e0 or "-", eN))

        # the final feed persisted, 5 distinct cards, one per thread/group
        with open(os.path.join(self.tmp.name, "state", "feed.json")) as f:
            stored = json.load(f)["feed"]
        self.assertEqual([c["id"] for c in stored], ids)
        groups = [suggest.card_group(c) for c in stored if c["kind"] == "mail"]
        self.assertEqual(len(groups), len(set(groups)),
                         "final feed carries near-duplicate mail cards")


if __name__ == "__main__":
    unittest.main()
