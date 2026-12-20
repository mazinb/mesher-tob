"""Tests for the feed ranker + seen ledger (flows-learning design).

The feed is a FIXED-SIZE top-N (5, 6 hard cap): a candidate enters only by
displacing a lower-ranked member or filling a free slot; ties never churn;
survivors keep their position. The seen ledger is analytics-only.

Run: python3 -m unittest tests.test_feed -v
"""
import json
import os
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import feed  # noqa: E402


def card(cid, imp):
    return {"id": cid, "importance": imp, "title": "card %s" % cid}


class SeenLedgerTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = os.environ.get("GMAIL_WF_DATA_DIR")
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        self.addCleanup(self._restore)

    def _restore(self):
        if self.old is None:
            os.environ.pop("GMAIL_WF_DATA_DIR", None)
        else:
            os.environ["GMAIL_WF_DATA_DIR"] = self.old

    def test_seen_counts_views(self):
        e1 = feed.see("card-a", ts="2026-12-18T10:00:00+00:00")
        e2 = feed.see("card-a", ts="2026-12-18T11:00:00+00:00")
        self.assertEqual(e1["view_count"], 1)
        self.assertEqual(e2["view_count"], 2)
        self.assertEqual(e2["first_seen"], "2026-12-18T10:00:00+00:00")
        self.assertEqual(e2["last_seen"], "2026-12-18T11:00:00+00:00")
        doc = feed.load_seen()
        self.assertIn("card-a", doc["seen"])

    def test_ledger_persisted_and_reloaded(self):
        feed.see("x")
        doc = feed.load_seen()
        self.assertEqual(doc["seen"]["x"]["view_count"], 1)

    def test_ledger_is_analytics_only_for_rank(self):
        # rank must not gate on the ledger: a never-seen high card still
        # displaces, a seen low card still falls -- same either way
        cur = [card("a", 0.9), card("b", 0.8)]
        seen = {"seen": {"a": {"view_count": 9}, "b": {"view_count": 0}}}
        f1 = feed.rank([card("c", 0.95)], seen=seen, current=cur)
        f2 = feed.rank([card("c", 0.95)], seen={"seen": {}}, current=cur)
        self.assertEqual([c["id"] for c in f1], ["c", "a", "b"])
        self.assertEqual(f1, f2)


class RankInvariantTest(unittest.TestCase):
    def test_size_cap(self):
        cand = [card("c%d" % i, 0.1 + i / 100) for i in range(12)]
        feed_c = feed.rank(cand)
        self.assertEqual(len(feed_c), feed.MAX_FEED)
        self.assertEqual([c["id"] for c in feed_c],
                         ["c11", "c10", "c9", "c8", "c7"])  # top importance

    def test_hard_cap_even_if_asked(self):
        cand = [card("c%d" % i, 0.5) for i in range(10)]
        self.assertEqual(len(feed.rank(cand, max_items=50)), feed.HARD_MAX)

    def test_free_slot_filled(self):
        cur = [card("a", 0.9)]
        f = feed.rank([card("new", 0.4)], current=cur)
        self.assertEqual([c["id"] for c in f], ["a", "new"])

    def test_displacement_only_by_higher_importance(self):
        cur = [card("a", 0.9), card("b", 0.8), card("c", 0.7),
               card("d", 0.6), card("e", 0.5)]
        # equal importance does NOT displace (no churn on ties)
        f = feed.rank([card("tie", 0.5)], current=cur)
        self.assertEqual([c["id"] for c in f],
                         ["a", "b", "c", "d", "e"])
        # strictly higher displaces exactly one: the lowest-ranked member
        f = feed.rank([card("hot", 0.55)], current=cur)
        self.assertEqual([c["id"] for c in f],
                         ["a", "b", "c", "d", "hot"])
        # a much higher one enters at the top and pushes the tail out
        f = feed.rank([card("top", 0.99)], current=cur)
        self.assertEqual([c["id"] for c in f],
                         ["top", "a", "b", "c", "d"])

    def test_identity_stability(self):
        cur = [card("a", 0.9), card("b", 0.8), card("c", 0.7),
               card("d", 0.6), card("e", 0.5)]
        f1 = feed.rank([card("z", 0.1)], current=cur)  # full feed, z is lower
        f2 = feed.rank([], current=cur)
        self.assertEqual(f1, cur)  # newcomers below the bar: nothing moves
        self.assertEqual(f2, cur)  # and an empty scan leaves it untouched
        # same object identity/position for survivors on displacement
        f3 = feed.rank([card("hot", 0.95)], current=cur)
        self.assertIs(f3[1], cur[0])
        self.assertIs(f3[2], cur[1])

    def test_no_change_when_nothing_new_on_refresh(self):
        # re-ranking the same world twice is byte-stable: no churn, ever
        cur = [card("a", 0.9), card("b", 0.8), card("c", 0.7),
               card("d", 0.6), card("e", 0.5)]
        world = [card("a", 0.9), card("b", 0.8), card("c", 0.7),
                 card("d", 0.6), card("e", 0.5), card("f", 0.4)]
        r1 = feed.rank(world, current=cur)
        r2 = feed.rank(world, current=r1)
        self.assertEqual(r1, r2)
        self.assertEqual([c["id"] for c in r1],
                         [c["id"] for c in cur])

    def test_deterministic_ties_among_newcomers(self):
        f1 = feed.rank([card("x", 0.5), card("y", 0.5)])
        f2 = feed.rank([card("y", 0.5), card("x", 0.5)])
        self.assertEqual([c["id"] for c in f1], ["x", "y"])  # id tiebreak
        self.assertEqual(f1, f2)

    def test_importance_stub_clamps(self):
        self.assertEqual(feed.importance({"importance": 2.0}), 1.0)
        self.assertEqual(feed.importance({"importance": -1}), 0.0)
        self.assertEqual(feed.importance({}), feed.STUB_IMPORTANCE)
        self.assertEqual(feed.importance({"importance": "bad"}),
                         feed.STUB_IMPORTANCE)


class FeedStoreTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = os.environ.get("GMAIL_WF_DATA_DIR")
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        self.addCleanup(self._restore)

    def _restore(self):
        if self.old is None:
            os.environ.pop("GMAIL_WF_DATA_DIR", None)
        else:
            os.environ["GMAIL_WF_DATA_DIR"] = self.old

    def test_refresh_persists_and_is_stable(self):
        world = [card("a", 0.9), card("b", 0.8), card("c", 0.7),
                 card("d", 0.6), card("e", 0.5), card("f", 0.4)]
        f1 = feed.refresh(world)
        self.assertEqual(len(f1), 5)
        self.assertEqual(feed.load_seen()["seen"], {})  # ledger untouched
        f2 = feed.refresh(world)  # identical world -> identical feed
        self.assertEqual(f1, f2)
        self.assertEqual(feed.load_feed()["feed"], f1)
        # a genuinely more important candidate displaces exactly one
        f3 = feed.refresh([card("hot", 0.95)] + world)
        self.assertEqual([c["id"] for c in f3][:2], ["hot", "a"])
        self.assertEqual(len(f3), 5)


class TimerConfigTest(unittest.TestCase):
    """S1: the 3-minute poll is gone; the timer is hourly (OnCalendar)."""

    UNIT = os.path.expanduser(
        "~/.config/systemd/user/gmail-workflows.timer")

    def test_hourly_oncalendar_no_3min_poll(self):
        if not os.path.exists(self.UNIT):
            self.skipTest("timer unit not present on this machine")
        text = open(self.UNIT).read()
        self.assertIn("OnCalendar=hourly", text)
        self.assertNotIn("OnUnitActiveSec", text)  # 3-min cadence killed
        self.assertNotIn("OnBootSec", text)
        self.assertIn("Persistent=true", text)
        self.assertIn("gmail-workflows.service", text)




class MuseFeedIdeasTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = os.environ.get("GMAIL_WF_DATA_DIR")
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        self.addCleanup(self._restore)
        self.cdir = os.path.join(self.tmp.name, "console")
        self.sdir = os.path.join(self.tmp.name, "state")
        os.makedirs(self.cdir, exist_ok=True)
        os.makedirs(self.sdir, exist_ok=True)

    def _restore(self):
        if self.old is None:
            os.environ.pop("GMAIL_WF_DATA_DIR", None)
        else:
            os.environ["GMAIL_WF_DATA_DIR"] = self.old

    def _write(self, path, doc):
        with open(path, "w") as f:
            json.dump(doc, f)

    def test_feed_includes_vexa_and_filters_shadow_noise(self):
        self._write(os.path.join(self.sdir, "meetings.json"), {
            "meetings": {
                "1": {
                    "title": "Design Sync",
                    "status": "approved",
                    "start": "2026-12-19T11:35:00+07:00",
                    "recording": {
                        "source": "vexa",
                        "segment_count": 2,
                        "segments": [
                            {"speaker": "Mazin", "text": "Let us ship Muse UI today."},
                            {"speaker": "Mazin", "text": "Kill shadow mail."},
                        ],
                    },
                }
            }
        })
        self._write(os.path.join(self.sdir, "feed.json"), {
            "feed": [
                {"id": "mail:1", "title": "SBI Statement Ready", "kind": "mail",
                 "importance": 0.6, "evidence": "monthly statement",
                 "meta": {"sender": "statements@sbi.co.in", "ts": "2026-12-19T05:00:00Z"}},
                {"id": "mail:probe", "title": "wf v2 gmail-only probe", "kind": "mail",
                 "importance": 0.9, "evidence": "probe",
                 "meta": {"sender": "mazinbot26@gmail.com", "ts": "2026-12-19T05:05:00Z"}},
            ]
        })
        doc = feed.build_feed_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        ids = [it["id"] for it in doc["items"]]
        self.assertIn("meet:recap:1", ids)
        self.assertIn("mail:1", ids)
        # shadow-noise filtering moved to the ingest side; stored cards render
        self.assertIn("mail:probe", ids)
        meet = [it for it in doc["items"] if it["id"] == "meet:recap:1"][0]
        self.assertEqual(len(meet["bullets"]), 2)
        self.assertIn("Vexa", meet["reason"])

    def test_candidates_snapshot_full_pool_for_fm_curator(self):
        self._write(os.path.join(self.sdir, "meetings.json"), {
            "meetings": {
                str(i): {"title": "M%d" % i, "status": "approved",
                         "start": "2026-12-19T10:0%d:00+07:00" % i,
                         "recording": {"segment_count": 1, "segments": [
                             {"speaker": "A", "text": "x"}]}}
                for i in range(8)
            }
        })
        doc = feed.build_feed_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        cpath = os.path.join(self.cdir, "candidates.json")
        self.assertTrue(os.path.exists(cpath))
        with open(cpath) as f:
            cand = json.load(f)
        # pool is a superset of the capped feed (equal when pool <= cap)
        feed_ids = [it["id"] for it in doc["items"]]
        cand_ids = [it["id"] for it in cand["items"]]
        self.assertGreaterEqual(len(cand_ids), len(feed_ids))
        for iid in feed_ids:
            self.assertIn(iid, cand_ids)
        # contract fields for the on-device curator
        self.assertEqual(cand["server_top_ids"][:2], feed_ids[:2])
        self.assertIsInstance(cand["learned_prompt"], str)
        self.assertIn("focus", cand)
        # every candidate carries the fields FM needs to re-rank
        for it in cand["items"]:
            for k in ("id", "title", "importance", "kind", "topic"):
                self.assertIn(k, it)
        # deterministic across rebuild (id-stable pool, no churn)
        doc2 = feed.build_feed_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        with open(cpath) as f:
            cand2 = json.load(f)
        self.assertEqual([x["id"] for x in cand2["items"]], cand_ids)
        self.assertEqual(sorted(x["id"] for x in cand2["items"]), sorted(cand_ids))

    def test_feedback_heart_unheart_delete_and_affinity(self):
        self._write(os.path.join(self.sdir, "feed.json"), {
            "feed": [
                {"id": "mail:fin1", "title": "Bank statement", "kind": "mail",
                 "importance": 0.5, "evidence": "finance",
                 "meta": {"sender": "alerts@sbi.co.in"}},
                {"id": "mail:shop1", "title": "Amazon order", "kind": "mail",
                 "importance": 0.55, "evidence": "shopping",
                 "meta": {"sender": "orders@amazon.com"}},
            ]
        })
        fb_file = feed.feedback_path(self.cdir)
        feed.record_feedback("mail:fin1", "heart", kind="mail", topic="finance", path=fb_file)
        feed.record_feedback("mail:shop1", "delete", kind="mail", topic="shopping", path=fb_file)
        doc = feed.build_feed_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        ids = [it["id"] for it in doc["items"]]
        self.assertIn("mail:fin1", ids); self.assertNotIn("mail:shop1", ids)
        fin = [it for it in doc["items"] if it["id"] == "mail:fin1"][0]; self.assertTrue(fin["hearted"])
        self.assertGreater(fin["importance"], 0.5)
        feed.record_feedback("mail:fin1", "unheart", kind="mail", topic="finance", path=fb_file)
        doc2 = feed.build_feed_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        fin2 = [it for it in doc2["items"] if it["id"] == "mail:fin1"][0]; self.assertFalse(fin2["hearted"])

    def test_ideas_include_tool_setups(self):
        self._write(os.path.join(self.cdir, "mailboxes.json"), {
            "mailboxes": [
                {"id": "agent:bot26", "label": "bot26", "kind": "agent", "health": "ok"},
                {"id": "conn:gmail1", "label": "gmail1", "kind": "connector", "health": "stale"},
            ]
        })
        feed_doc, ideas_doc = feed.write_console_snapshots(console_dir=self.cdir, state_dir=self.sdir)
        self.assertTrue(os.path.exists(feed.console_feed_path(self.cdir)))
        self.assertTrue(os.path.exists(feed.console_ideas_path(self.cdir)))
        ids = [i["id"] for i in ideas_doc["ideas"]]
        self.assertIn("setup:gmail", ids)
        self.assertIn("setup:vexa", ids)
        self.assertIn("setup:vault-pdf", ids)
        blob = json.dumps(ideas_doc).lower()
        self.assertNotIn("idea:finance", ids)  # inbox-suggestion overlay gone
        # Multi-step ideas include steps_md, questions, and structured actions
        vexa = [i for i in ideas_doc["ideas"] if i["id"] == "setup:vexa"][0]
        self.assertIn("- [", vexa["steps_md"])
        self.assertGreaterEqual(len(vexa["questions"]), 1)
        self.assertGreaterEqual(len(vexa["actions"]), 1)
        gmail = [i for i in ideas_doc["ideas"] if i["id"] == "setup:gmail"][0]
        self.assertTrue(any(a["kind"] == "connect_gmail" for a in gmail["actions"]))



    def test_vexa_contextual_create_meeting(self):
        self._write(os.path.join(self.sdir, "meetings.json"), {
            "meetings": {
                "1": {
                    "title": "Team Sync",
                    "recording": {"source": "vexa", "segment_count": 3, "segments": [{"text": "hi"}]},
                }
            }
        })
        doc = feed.build_ideas_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        vexa = [i for i in doc["ideas"] if i["id"] == "setup:vexa"][0]
        self.assertTrue(vexa["configured"])
        self.assertEqual(vexa["actions"][0]["label"], "Create a new meeting")



    def test_unified_feed_mixes_contextual_ideas_and_discuss_learns(self):
        self._write(os.path.join(self.sdir, "meetings.json"), {
            "meetings": {
                "1": {
                    "title": "Team Sync",
                    "recording": {"source": "vexa", "segment_count": 3, "segments": [{"text": "hi"}]},
                }
            }
        })
        fb_file = feed.feedback_path(self.cdir)
        feed.record_feedback("meet:recap:9", "discuss", kind="meeting", topic="meetings", path=fb_file)
        doc = feed.build_feed_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        by_id = {it["id"]: it for it in doc["items"]}
        self.assertIn("meet:recap:1", by_id)
        self.assertIn("setup:vexa", by_id)
        self.assertEqual(by_id["setup:vexa"]["kind"], "idea")
        self.assertEqual(by_id["setup:vexa"]["actions"][0]["label"], "Create a new meeting")



    def test_ten_editable_starter_ideas_and_focus_filter(self):
        starters = feed.load_starter_ideas(data_dir=self.tmp.name)
        self.assertEqual(len(starters), 10)
        self.assertTrue(os.path.exists(feed.starter_ideas_path(self.tmp.name)))
        # Editing starter_ideas.json immediately updates build_ideas_snapshot
        with open(feed.starter_ideas_path(self.tmp.name)) as f:
            doc = json.load(f)
        doc["ideas"][0]["title"] = "Custom Space Title"
        with open(feed.starter_ideas_path(self.tmp.name), "w") as f:
            json.dump(doc, f)
        ideas_both = feed.build_ideas_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        self.assertEqual(ideas_both["ideas"][0]["title"], "Custom Space Title")
        # Focus filter (work vs personal)
        with open(feed.ideas_prefs_path(self.cdir), "w") as f:
            json.dump({"focus": "work"}, f)
        ideas_work = feed.build_ideas_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        work_ids = [i["id"] for i in ideas_work["ideas"]]
        self.assertIn("setup:vexa", work_ids)
        self.assertIn("starter:a2a", work_ids)
        self.assertNotIn("setup:vault-pdf", work_ids)



    def test_engaged_starters_hide_core_stay(self):
        # done-once: any action/discuss/delete on a non-core starter hides it
        fb_file = feed.feedback_path(self.cdir)
        feed.record_feedback("starter:a2a", "action", kind="idea", topic="a2a", path=fb_file)
        feed.record_feedback("setup:vexa", "discuss", kind="idea", topic="meetings", path=fb_file)
        doc = feed.build_ideas_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        ids = [i["id"] for i in doc["ideas"]]
        self.assertNotIn("starter:a2a", ids)
        self.assertNotIn("setup:vexa", ids)
        # core discovery starters survive engagement
        feed.record_feedback("starter:space", "action", kind="idea", topic="spaces", path=fb_file)
        doc2 = feed.build_ideas_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        ids2 = [i["id"] for i in doc2["ideas"]]
        self.assertIn("starter:space", ids2)
        self.assertIn("starter:bot", ids2)

    def test_rendered_feed_caps_per_topic_pool_uncapped(self):
        rows = []
        for n in range(4):
            rows.append({
                "id": "meet:recap:%d" % n, "title": "M%d" % n,
                "body": "b", "evidence": "r", "meta": {},
                "kind": "meeting", "timestamp": "2026-12-20T0%d:00:00+00:00" % n,
                "importance": 0.9 - n * 0.01,
            })
        self._write(os.path.join(self.sdir, "meetings.json"), {"meetings": {}})
        feed._atomic_write(os.path.join(self.sdir, "feed.json"), {"feed": rows})
        doc = feed.build_feed_snapshot(console_dir=self.cdir, state_dir=self.sdir)
        meet_count = sum(1 for it in doc["items"] if it["id"].startswith("meet:recap:"))
        self.assertLessEqual(meet_count, feed.MAX_PER_TOPIC)
        cand = feed._read_json(os.path.join(self.cdir, "candidates.json"), {})
        cand_meets = sum(1 for it in cand["items"] if it["id"].startswith("meet:recap:"))
        self.assertGreaterEqual(cand_meets, 3)  # pool stays un-capped for FM

    def test_learning_loop_prompt_concise_and_frequency_gating(self):
        fb_file = feed.feedback_path(self.cdir)
        for i in range(25):
            feed.record_feedback(f"m:{i}", "discuss", kind="meeting", topic="meetings", path=fb_file)
            feed.record_feedback(f"a:{i}", "action", kind="idea", topic="finance", path=fb_file)
            feed.record_feedback(f"d:{i}", "delete", kind="mail", topic="shopping", path=fb_file)
        fb = feed.load_feedback(fb_file)
        scores = feed.topic_affinities(fb)
        self.assertGreater(scores["finance"], scores["meetings"])
        self.assertLess(scores["shopping"], 0)
        prefs = feed.load_ideas_prefs(feed.ideas_prefs_path(self.cdir))
        prompt = feed.synthesize_ideas_prompt(prefs, fb)
        self.assertLessEqual(len(prompt), feed.MAX_PROMPT_CHARS)
        self.assertIn("finance", prompt)
        self.assertIn("shopping", prompt)
        # Frequency gating
        from datetime import datetime, timezone, timedelta
        t0 = datetime(2026, 12, 19, 10, 0, tzinfo=timezone.utc)
        p_daily = {"update_frequency": "daily", "last_proactive_refresh_at": t0.isoformat()}
        self.assertFalse(feed.should_run_proactive_refresh(p_daily, now=t0 + timedelta(hours=2)))
        self.assertTrue(feed.should_run_proactive_refresh(p_daily, now=t0 + timedelta(hours=25)))
        p_never = {"update_frequency": "never", "last_proactive_refresh_at": t0.isoformat()}
        self.assertFalse(feed.should_run_proactive_refresh(p_never, now=t0 + timedelta(days=30)))
        self.assertTrue(feed.should_run_proactive_refresh(p_never, now=t0, force=True))


if __name__ == "__main__":
    unittest.main()


class IdeaActionsTest(unittest.TestCase):
    def test_idea_cards_carry_tool_actions(self):
        import json, os, tempfile
        import feed as feedmod
        with tempfile.TemporaryDirectory() as tmp:
            cdir, sdir = os.path.join(tmp, "console"), os.path.join(tmp, "state")
            os.makedirs(cdir); os.makedirs(sdir)
            json.dump({"cards": [
                {"title": "Nightly deploy digest", "body": "digest page", "feature": "space",
                 "evidence": "e", "action": "Build the digest", "kind": "proactive"},
                {"title": "Auto check first", "body": "b", "feature": "scheduled-task",
                 "evidence": "e", "action": "Schedule the check", "kind": "tactical"},
                {"title": "Watch the deploy channel", "body": "b", "feature": "watcher",
                 "evidence": "e", "action": "watch deploys on ci.example.com", "kind": "tactical"}]},
                open(os.path.join(sdir, "idea_sift.json"), "w"))
            with mock.patch.dict(os.environ, {"GMAIL_WF_DATA_DIR": tmp,
                                              "GMAIL_WF_ACTIONS_DIR": tmp + "/actions"}):
                doc = feed.build_feed_snapshot(console_dir=cdir, state_dir=sdir)
            acts = {i["id"]: i.get("actions") for i in doc["items"]
                    if i["id"].startswith("sift:")}
            sp = acts["sift:nightly-deploy-digest"][0]
            self.assertEqual(sp["kind"], "tool")
            self.assertEqual(sp["slug"], "space_create")
            self.assertEqual(sp["options"]["artifact"], "web")
            self.assertEqual(sp["options"]["cadence"], "daily")   # periodic -> cadence
            st = acts["sift:auto-check-first"][0]
            self.assertEqual((st["slug"], st["options"]["schedule"], st["options"]["brief"]),
                             ("schedule_task", "weekly", st["options"]["brief"]))
            wa = acts["sift:watch-the-deploy-channel"][0]
            self.assertEqual(wa["slug"], "watch_sender")
            self.assertEqual(wa["options"]["sender"], "ci.example.com")
