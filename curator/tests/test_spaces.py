"""Tests for spaces.py -- console tool-request executor (idea cards).

Run: ~/.venvs/webapps/bin/python -m unittest discover -s tests  (from curator/)
"""
import json
import os
import tempfile
import unittest

import actions
import console
import engine
import runlog
import spaces
import tasks_ingest

FLOW_A = {
    "id": "flow-a", "name": "Flow A", "watch_mailbox": "active",
    "reply_mailbox": "agent", "match": {"subject": ["alpha"]},
    "steps": [{"type": "notify", "text": "a"}],
}


class SpaceToolTest(unittest.TestCase):
    """Hermetic env: data dir, actions dir, unit dir, brain + systemctl stubs."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = {k: os.environ.get(k) for k in
                    ("GMAIL_WF_DATA_DIR", "GMAIL_WF_ACTIONS_DIR",
                     "HERMES_CHAT_BRAIN_URL", "HERMES_CHAT_BRAIN_MODEL")}
        os.environ["GMAIL_WF_DATA_DIR"] = self.tmp.name
        os.environ["GMAIL_WF_ACTIONS_DIR"] = os.path.join(self.tmp.name,
                                                          "actions")
        self.addCleanup(self._restore)
        self.unit_dir = os.path.join(self.tmp.name, "systemd-user")
        self.old_unit_dir = spaces.UNIT_DIR
        spaces.UNIT_DIR = self.unit_dir
        self.addCleanup(setattr, spaces, "UNIT_DIR", self.old_unit_dir)
        self.brain_calls = []

        def fake_brain(title, brief, page_brief):
            self.brain_calls.append((title, brief, page_brief))
            return "<html><body><h1>%s</h1></body></html>" % title

        self.old_brain = spaces._brain_html
        spaces._brain_html = fake_brain
        self.addCleanup(setattr, spaces, "_brain_html", self.old_brain)
        self.systemctl = []

        def fake_systemctl(*args):
            self.systemctl.append(args)

        self.old_systemctl = spaces._systemctl
        spaces._systemctl = fake_systemctl
        self.addCleanup(setattr, spaces, "_systemctl", self.old_systemctl)
        self.old_runlog = runlog.log
        runlog.log = lambda *a, **k: {"run": 1}
        self.addCleanup(setattr, runlog, "log", self.old_runlog)

    def _restore(self):
        for key, old in self.old.items():
            if old is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = old

    # ---- space_create --------------------------------------------------------

    def test_space_create_writes_meta_page_and_ledger(self):
        ok, detail = spaces.run_tool({
            "action": "tool", "tool": "space_create", "id": "1-space_create",
            "args": {"name": "Launch Radar", "brief": "track the launch",
                     "artifact": "web", "artifact_brief": "a dashboard",
                     "cadence": "none"}})
        self.assertTrue(ok, detail)
        sdir = os.path.join(self.tmp.name, "spaces", "launch-radar")
        meta = json.load(open(os.path.join(sdir, "meta.json")))
        for key in ("req_id", "name", "brief", "slug", "created", "cadence",
                    "artifact", "digest"):
            self.assertIn(key, meta)
        self.assertEqual(meta["req_id"], "1-space_create")
        self.assertEqual(meta["cadence"], "none")
        page = open(os.path.join(sdir, "page.html")).read()
        self.assertIn("Launch Radar", page)
        self.assertEqual(self.brain_calls, [("Launch Radar", "track the launch",
                                             "a dashboard")])
        ledger = open(spaces.ledger_path()).read().strip().splitlines()
        rec = json.loads(ledger[0])
        self.assertEqual(rec["id"], "1-space_create")
        self.assertEqual(rec["tool"], "space_create")

    def test_space_create_brain_down_falls_back_to_template(self):
        spaces._brain_html = lambda *a: (_ for _ in ()).throw(OSError("down"))
        ok, detail = spaces.run_tool(
            {"action": "tool", "tool": "space_create", "id": "x",
             "args": {"name": "Resilient", "brief": "b", "artifact": "web"}})
        self.assertTrue(ok, detail)
        self.assertIn("template", detail)
        page = open(os.path.join(self.tmp.name, "spaces", "resilient",
                                 "page.html")).read()
        self.assertIn("<html", page)
        self.assertIn("Resilient", page)
        self.assertIn("Offline template render.", page)

    def test_space_create_daily_installs_systemd_pair(self):
        ok, detail = spaces.run_tool(
            {"action": "tool", "tool": "space_create", "id": "d1",
             "args": {"name": "Morning Pulse", "cadence": "daily"}})
        self.assertTrue(ok, detail)
        self.assertIn("installed", detail)
        svc = open(os.path.join(self.unit_dir,
                                "space-digest-morning-pulse.service")).read()
        tim = open(os.path.join(self.unit_dir,
                                "space-digest-morning-pulse.timer")).read()
        self.assertIn("spaces.py digest morning-pulse", svc)
        self.assertIn("OnCalendar=daily", tim)
        self.assertIn("Persistent=true", tim)
        self.assertIn(("daemon-reload",), self.systemctl)
        self.assertIn(("enable", "--now", "space-digest-morning-pulse.timer"),
                      self.systemctl)

    def test_space_create_systemctl_failure_noted_not_fatal(self):
        def boom(*args):
            raise OSError("no systemd user session")

        spaces._systemctl = boom
        ok, detail = spaces.run_tool(
            {"action": "tool", "tool": "space_create", "id": "d2",
             "args": {"name": "Boxed", "cadence": "daily"}})
        self.assertTrue(ok, detail)
        self.assertIn("NOT installed", detail)
        self.assertIn("systemctl", detail)

    # ---- idempotency ---------------------------------------------------------

    def test_duplicate_request_id_is_ok_noop(self):
        req = {"action": "tool", "tool": "space_create", "id": "dup",
               "args": {"name": "Once"}}
        ok1, _ = spaces.run_tool(dict(req))
        ok2, detail2 = spaces.run_tool(dict(req))
        self.assertTrue(ok1 and ok2, detail2)
        self.assertIn("no-op", detail2)
        root = os.path.join(self.tmp.name, "spaces")
        self.assertEqual(os.listdir(root), ["once"])
        ids = [json.loads(l)["id"] for l in
               open(spaces.ledger_path()) if l.strip()]
        self.assertEqual(ids, ["dup"])

    def test_space_scan_finds_req_id_without_ledger(self):
        sdir = os.path.join(self.tmp.name, "spaces", "earlier")
        os.makedirs(sdir)
        json.dump({"req_id": "old-1", "slug": "earlier"},
                  open(os.path.join(sdir, "meta.json"), "w"))
        ok, detail = spaces.run_tool(
            {"action": "tool", "tool": "space_create", "id": "old-1",
             "args": {"name": "Earlier Two"}})
        self.assertTrue(ok, detail)
        self.assertIn("already exists", detail)
        self.assertIn("earlier", detail)

    def test_unknown_tool_and_missing_id_fail_clean(self):
        ok, detail = spaces.run_tool({"action": "tool", "tool": "nope",
                                      "id": "i1"})
        self.assertFalse(ok)
        self.assertIn("unknown tool", detail)
        ok, detail = spaces.run_tool({"action": "tool", "tool": "space_create"})
        self.assertFalse(ok)
        self.assertIn("missing request id", detail)

    def test_missing_name_fails_clean(self):
        ok, detail = spaces.run_tool(
            {"action": "tool", "tool": "space_create", "id": "i2",
             "args": {}})
        self.assertFalse(ok)
        self.assertIn("name is required", detail)

    # ---- schedule_task -------------------------------------------------------

    def test_schedule_task_maps_to_task_ingest(self):
        ok, detail = spaces.run_tool(
            {"action": "tool", "tool": "schedule_task", "id": "t1",
             "args": {"title": "file the expense report",
                      "source": "muse", "detail": "receipts in draft",
                      "schedule": "weekly"}})
        self.assertTrue(ok, detail)
        self.assertIn("task task:file-the-expense-report", detail)
        self.assertNotIn("default:", detail)
        pend = json.load(open(os.path.join(
            self.tmp.name, "state", "tasks_pending.json")))
        task = pend["pending"]["task:file-the-expense-report"]
        self.assertEqual(task["routine"], "weekly")
        self.assertEqual(task["source"], "muse")

    def test_schedule_task_records_defaults_in_detail(self):
        ok, detail = spaces.run_tool(
            {"action": "tool", "tool": "schedule_task", "id": "t2",
             "args": {"title": "water the plants"}})
        self.assertTrue(ok, detail)
        self.assertIn("default: source 'hermes'", detail)
        self.assertIn("default: no schedule given", detail)

    def test_schedule_task_without_title_fails(self):
        ok, detail = spaces.run_tool(
            {"action": "tool", "tool": "schedule_task", "id": "t3",
             "args": {"schedule": "daily"}})
        self.assertFalse(ok)
        self.assertIn("title is required", detail)

    # ---- watch_sender --------------------------------------------------------

    def _flows_file(self):
        path = os.path.join(self.tmp.name, "flows.json")
        with open(path, "w") as f:
            json.dump({"version": 3, "flows": [dict(FLOW_A)]}, f)
        return path

    def test_watch_sender_arms_minimal_flow(self):
        path = self._flows_file()
        ok, detail = spaces.run_tool(
            {"action": "tool", "tool": "watch_sender", "id": "w1",
             "args": {"name": "Bank mails",
                      "sender": "alerts@hdfcbank.net"}},
            flows_path=path)
        self.assertTrue(ok, detail)
        flows = {f["id"]: f for f in engine.load_flows(path)}
        fl = flows["watch-bank-mails"]
        self.assertEqual(fl["match"]["from"], ["alerts@hdfcbank.net"])
        self.assertEqual(fl["steps"][0]["type"], "notify")
        # idempotent: same slug again is an ok already-armed
        ok2, detail2 = spaces.run_tool(
            {"action": "tool", "tool": "watch_sender", "id": "w2",
             "args": {"name": "Bank mails", "sender": "other@x"}},
            flows_path=path)
        self.assertTrue(ok2, detail2)
        self.assertIn("already armed", detail2)

    def test_watch_sender_without_sender_fails(self):
        ok, detail = spaces.run_tool(
            {"action": "tool", "tool": "watch_sender", "id": "w3",
             "args": {"name": "x"}}, flows_path=self._flows_file())
        self.assertFalse(ok)
        self.assertIn("sender", detail)

    # ---- create_bot ----------------------------------------------------------

    def test_create_bot_writes_action_md_never_fakes_runtime(self):
        ok, detail = spaces.run_tool(
            {"action": "tool", "tool": "create_bot", "id": "b1",
             "args": {"name": "Research Scout",
                      "brief": "Scan arxiv daily for diffusion papers"}})
        self.assertTrue(ok, detail)
        self.assertIn("created as console action research-scout", detail)
        self.assertIn("bot runtime pairing pending", detail)
        path = os.path.join(self.tmp.name, "actions", "research-scout.md")
        text = open(path).read()
        self.assertTrue(text.startswith(actions.MARKER))
        doc = actions.parse(path)
        self.assertEqual(doc["meta"]["agent"], "hermes")
        self.assertEqual(doc["meta"]["status"], "idle")
        self.assertIn("diffusion", "\n".join(doc["sections"]["Prompt"]))
        # idempotent
        ok2, detail2 = spaces.run_tool(
            {"action": "tool", "tool": "create_bot", "id": "b2",
             "args": {"name": "Research Scout", "brief": "x"}})
        self.assertTrue(ok2, detail2)
        self.assertIn("already exists", detail2)

    # ---- console wiring ------------------------------------------------------

    def test_console_apply_request_routes_tool(self):
        ok, detail = console.apply_request(
            {"action": "tool", "tool": "space_create", "id": "c1",
             "args": {"name": "Via Console"}})
        self.assertTrue(ok, detail)
        self.assertTrue(os.path.exists(os.path.join(
            self.tmp.name, "spaces", "via-console", "meta.json")))

    def test_console_apply_dry_run_accepts_tool(self):
        req_dir = os.path.join(self.tmp.name, "console", "requests")
        os.makedirs(req_dir, exist_ok=True)
        old = console.REQUESTS_DIR
        console.REQUESTS_DIR = req_dir
        self.addCleanup(setattr, console, "REQUESTS_DIR", old)
        with open(os.path.join(req_dir, "9.json"), "w") as f:
            json.dump({"action": "tool", "tool": "space_create", "id": "z",
                       "args": {"name": "Dry"}}, f)
        recs = console.apply(dry_run=True)
        self.assertEqual(recs[0]["ok"], True)
        self.assertIn("valid", recs[0]["detail"])

    # ---- digest + list -------------------------------------------------------

    def test_digest_rerenders_in_place_and_stamps_meta(self):
        spaces.run_tool({"action": "tool", "tool": "space_create",
                         "id": "dg", "args": {"name": "Digest Me",
                                              "artifact": "web"}})
        page = os.path.join(self.tmp.name, "spaces", "digest-me", "page.html")
        before = open(page).read()
        spaces._brain_html = lambda t, b, p: "<html><body>v2</body></html>"
        ok, detail = spaces.regenerate_digest("digest-me")
        self.assertTrue(ok, detail)
        after = open(page).read()
        self.assertNotEqual(before, after)
        self.assertIn("v2", after)
        meta = json.load(open(os.path.join(self.tmp.name, "spaces",
                                           "digest-me", "meta.json")))
        self.assertGreaterEqual(meta["digest"], meta["created"])

    def test_digest_unknown_space_fails_clean(self):
        ok, detail = spaces.regenerate_digest("ghost")
        self.assertFalse(ok)
        self.assertIn("no space", detail)

    def test_list_spaces_returns_meta_dicts(self):
        spaces.run_tool({"action": "tool", "tool": "space_create",
                         "id": "l1", "args": {"name": "Listed"}})
        rows = spaces.list_spaces()
        self.assertEqual([r["slug"] for r in rows], ["listed"])
        self.assertEqual(rows[0]["req_id"], "l1")


if __name__ == "__main__":
    unittest.main()
