#!/usr/bin/env python3
"""Tests for rules_email.py -- rule-by-email authoring (gmail-flows-v4 S2/S3).

No network, no repo state: companion.list_inbox/read_one and
rules_email.send_reply are monkeypatched with fakes; pending/seen/flows and
the secret store live in tmp_path only, and runlog.log is a spy.
"""
import json
import os

import pytest

import companion
import engine
import runlog
import rules_email


SENDER = "Mazin Biviji <mazin.biviji1@gmail.com>"
SENDER_CASED = "Mazin.Biviji1@GMail.com"

RULE_BODY = """
# define a flow

name: SBI Statement
match subject: statement, stmt
match from: sbi.co.in

DO: require attachment
Unlock with secret sb2026
save to results/sbi
notify: SBI statement arrived
bot ledger-bot
"""


def rule_mail(mid, body, subject="rule: new flow", sender=SENDER):
    return {"id": mid, "from": sender, "subject": subject,
            "date": "2026-12-18T00:00:00Z", "body": body}


def approve_mail(mid, slug, sender=SENDER, subject=None, body=""):
    return {"id": mid, "from": sender,
            "subject": subject if subject is not None else "approve %s" % slug,
            "date": "2026-12-18T00:00:00Z", "body": body}


@pytest.fixture
def env(tmp_path, monkeypatch):
    """Isolated pending/seen/flows/secrets paths + captured replies/log."""
    files = {
        "pending": str(tmp_path / "rules_pending.json"),
        "seen": str(tmp_path / "rules_seen.json"),
        "flows": str(tmp_path / "flows.json"),
        "secrets": str(tmp_path / "secrets.json"),
        "runlog": str(tmp_path / "runs.jsonl"),
    }
    with open(files["flows"], "w") as f:
        json.dump({"version": 3, "flows": []}, f)
    replies = []
    logs = []

    def fake_reply(msg_id, markdown):
        replies.append((str(msg_id), markdown))
        return {"ok": True}

    def fake_log(workflow, ids, actions, outcome, detail=None, path=None):
        logs.append({"workflow": workflow, "ids": ids, "actions": actions,
                     "outcome": outcome})
        return {"run": 1}

    monkeypatch.setattr(rules_email, "send_reply", fake_reply)
    monkeypatch.setattr(runlog, "log", fake_log)
    return dict(files, replies=replies, logs=logs)


def write_secrets(env, names):
    with open(env["secrets"], "w") as f:
        json.dump({"secrets": {n: {} for n in names}}, f)


def _poll(env, monkeypatch, messages, **kw):
    by_id = {m["id"]: m for m in messages}

    def fake_inbox(limit=25):
        return [{"id": m["id"]} for m in messages[:limit]]

    def fake_read(msg_id):
        return dict(by_id[str(msg_id)])

    monkeypatch.setattr(companion, "list_inbox", fake_inbox)
    monkeypatch.setattr(companion, "read_one", fake_read)
    kw.setdefault("secrets_path", env["secrets"])
    kw.setdefault("log_path", env["runlog"])
    return rules_email.poll(pending_path=env["pending"],
                            seen_path=env["seen"],
                            flows_path=env["flows"], **kw)


# ------------------------------------------------------------------- parse

def test_parse_full_all_step_types():
    flow = rules_email.parse_rule(rule_mail("1", RULE_BODY))
    assert flow["id"] == "sbi-statement"
    assert flow["name"] == "SBI Statement"
    assert flow["match"] == {"subject": ["statement", "stmt"],
                             "from": ["sbi.co.in"],
                             "participant": []}  # normalized
    assert [s["type"] for s in flow["steps"]] == \
        ["attachment", "unlock", "save", "notify", "bot"]
    assert flow["steps"][0]["require"] is True
    assert flow["steps"][1]["secret"] == "sb2026"
    assert flow["steps"][2]["dir"] == "results/sbi"
    assert flow["steps"][3]["text"] == "SBI statement arrived"
    assert flow["steps"][4]["agent"] == "ledger-bot"


def test_parse_defaults_and_mixed_case():
    body = "NAME: quick note\nmatch subject: note\nnotify hi there"
    flow = rules_email.parse_rule(rule_mail("2", body))
    assert flow["id"] == "quick-note"
    assert flow["watch_mailbox"] == "active"
    assert flow["reply_mailbox"] == "agent"
    assert flow["match"] == {"subject": ["note"], "from": [],
                             "participant": []}  # normalized
    assert flow["steps"] == [{"type": "notify", "text": "hi there"}]


def test_parse_attachment_optional_and_colon_rules():
    body = ("name: att opt\nmatch from: a@b\n"
            "attachment optional\nnotify: a: b: c")
    flow = rules_email.parse_rule(rule_mail("3", body))
    assert flow["steps"][0] == {"type": "attachment", "require": False}
    assert flow["steps"][1]["text"] == "a: b: c"


def test_parse_unknown_key_value_lines_ignored():
    body = ("name: noise\nmatch subject: x\nfoo: bar\n"
            "priority: high\nattachment")
    flow = rules_email.parse_rule(rule_mail("4", body))
    assert [s["type"] for s in flow["steps"]] == ["attachment"]


def test_parse_error_no_name():
    with pytest.raises(rules_email.RuleParseError) as e:
        rules_email.parse_rule(rule_mail("5", "match subject: x\nattachment"))
    assert "name" in str(e.value)


def test_parse_error_no_match_and_no_steps():
    with pytest.raises(rules_email.RuleParseError) as e:
        rules_email.parse_rule(rule_mail("6", "name: x\nattachment"))
    assert "match" in str(e.value)
    with pytest.raises(rules_email.RuleParseError) as e2:
        rules_email.parse_rule(rule_mail("7", "name: y\nmatch subject: x\n"
                                         "from: someone\n"))
    assert "step" in str(e2.value).lower()


def test_parse_error_bad_step_has_line_number():
    body = "name: x\nmatch subject: t\nnotify ok\nwhat is this even"
    with pytest.raises(rules_email.RuleParseError) as e:
        rules_email.parse_rule(rule_mail("8", body))
    assert "line 4" in str(e.value)


def test_parse_unlock_without_attachment_via_validator():
    body = "name: u\nmatch subject: u\nunlock secret s\nsave to out"
    with pytest.raises(rules_email.RuleParseError) as e:
        rules_email.parse_rule(rule_mail("9", body))
    assert "attachment" in str(e.value)


# ---------------------------------------------------------------- approval

def test_extract_approval_variants():
    assert rules_email.extract_approval(
        approve_mail("a", "sbi-statement")) == "sbi-statement"
    assert rules_email.extract_approval(
        approve_mail("b", "", subject="Approve: SBI-Statement!")) == \
        "sbi-statement"
    assert rules_email.extract_approval(
        approve_mail("c", "x", subject="Re: question",
                     body="pls ignore\nAPPROVE the sbi-stmt now")) == \
        "sbi-stmt"
    # approve alone -> None; body line wins only if subject isn't approve-ish
    assert rules_email.extract_approval(
        approve_mail("d", "", subject="approve", body="approve zzz")) is None
    assert rules_email.extract_approval(
        approve_mail("e", "", subject="plain", body="zzz\nok done")) is None


# -------------------------------------------------------------------- poll

def test_poll_rule_mail_proposal_and_seen(env, monkeypatch):
    recs = _poll(env, monkeypatch,
                 [rule_mail("m1", RULE_BODY),
                  rule_mail("m2", "no name here", subject="random subj")])
    by_id = {r["id"]: r for r in recs}
    assert by_id["m1"]["action"] == "proposed"
    assert by_id["m2"]["action"] == "skip"

    pending = rules_email.load_pending(env["pending"])["pending"]
    assert "sbi-statement" in pending
    assert pending["sbi-statement"]["from"] == SENDER
    assert pending["sbi-statement"]["msg_id"] == "m1"
    assert pending["sbi-statement"]["proposed_at"]

    replies = dict(env["replies"])
    assert "Reply \"approve sbi-statement\" to arm this flow." in \
        replies["m1"]
    seen = rules_email.load_seen(env["seen"])["seen"]
    assert "m1" in seen
    assert "m2" not in seen  # skipped mail: no state


def test_poll_full_cycle_propose_then_arm(env, monkeypatch):
    _poll(env, monkeypatch, [rule_mail("m1", RULE_BODY)])
    recs = _poll(env, monkeypatch,
                 [approve_mail("m2", "sbi-statement")])
    assert recs == [{"id": "m2", "from": SENDER,
                     "subject": "approve sbi-statement",
                     "action": "armed", "flow": "sbi-statement"}]

    flows = engine.load_flows(env["flows"])  # merged file re-validates
    assert [f["id"] for f in flows] == ["sbi-statement"]
    with open(env["flows"]) as f:
        raw = json.load(f)
    assert raw["flows"][0]["name"] == "SBI Statement"
    assert rules_email.load_pending(env["pending"])["pending"] == {}
    replies = dict(env["replies"])
    assert replies["m2"].startswith("armed flow sbi-statement")
    assert "m2" in rules_email.load_seen(env["seen"])["seen"]


def test_poll_approval_body_line_and_case_insensitive_sender(env, monkeypatch):
    _poll(env, monkeypatch, [rule_mail("m1", RULE_BODY,
                                       sender=SENDER_CASED)])
    recs = _poll(env, monkeypatch,
                 [approve_mail("m2", "", sender="Me <MAZIN.BIVIJI1@gmail.com>",
                               subject="Re: rule",
                               body="sure thing\napprove sbi-statement")])
    assert recs[0]["action"] == "armed"


def test_poll_wrong_sender_and_unknown_slug_ignored(env, monkeypatch):
    _poll(env, monkeypatch, [rule_mail("m1", RULE_BODY)])
    # mazin.biviji1@ matches the allowlist on any domain, but the approval
    # must come from the SAME address that proposed the rule
    recs = _poll(env, monkeypatch,
                 [approve_mail("m2", "sbi-statement",
                               sender="M <mazin.biviji1@elsewhere.org>"),
                  approve_mail("m3", "no-such-flow")])
    by_id = {r["id"]: r for r in recs}
    assert by_id["m2"]["action"] == "ignored"
    assert "sender" in by_id["m2"]["why"]
    assert by_id["m3"]["action"] == "ignored"
    assert by_id["m3"]["why"] == "unknown slug"
    # ignored approvals are seen: no reply loop
    seen = rules_email.load_seen(env["seen"])["seen"]
    assert {"m2", "m3"} <= set(seen)
    assert [r[0] for r in env["replies"]] == ["m1"]  # only the proposal reply


def test_poll_rejection_reply_on_bad_rule(env, monkeypatch):
    recs = _poll(env, monkeypatch,
                 [rule_mail("m1", "name only no match", subject="rule: bad")])
    assert recs[0]["action"] == "rejected"
    assert rules_email.load_pending(env["pending"])["pending"] == {}
    md = dict(env["replies"])["m1"]
    assert "Could not parse" in md and "grammar" in md
    assert "m1" in rules_email.load_seen(env["seen"])["seen"]


def test_poll_dry_run_touches_nothing(env, monkeypatch):
    _poll(env, monkeypatch,
          [rule_mail("m1", RULE_BODY),
           approve_mail("m2", "sbi-statement")], dry_run=True)
    assert not os.path.exists(env["pending"])
    assert not os.path.exists(env["seen"])
    with open(env["flows"]) as f:
        assert json.load(f)["flows"] == []
    assert env["replies"] == []
    # and a real poll afterwards still does the full cycle
    recs = _poll(env, monkeypatch, [rule_mail("m1", RULE_BODY)])
    assert recs[0]["action"] == "proposed"


def test_poll_idempotent_second_pass(env, monkeypatch):
    _poll(env, monkeypatch, [rule_mail("m1", RULE_BODY)])
    _poll(env, monkeypatch, [approve_mail("m2", "sbi-statement")])
    n_replies = len(env["replies"])
    recs = _poll(env, monkeypatch,
                 [rule_mail("m1", RULE_BODY),
                  approve_mail("m2", "sbi-statement")])
    assert recs == []
    assert len(env["replies"]) == n_replies  # no duplicate replies
    with open(env["flows"]) as f:
        assert len(json.load(f)["flows"]) == 1  # not armed twice


# ------------------------------------------------- S3 security guards

def test_sender_address_parses_name_angle_and_bare():
    assert rules_email.sender_address("Mazin B <Mazin.Biviji1@Gmail.com>") \
        == "mazin.biviji1@gmail.com"
    assert rules_email.sender_address("plain@gmail.com") == "plain@gmail.com"
    assert rules_email.sender_address("Mazin.Biviji1@Gmail.com") \
        == "mazin.biviji1@gmail.com"
    assert rules_email.sender_address("") == ""
    assert rules_email.sender_address(None) == ""


def test_allowlist_and_self_match():
    assert rules_email.allowlisted("mazin.biviji1@gmail.com")
    assert rules_email.allowlisted("M <MAZIN.BIVIJI1@Googlemail.com>")
    assert not rules_email.allowlisted("someone@example.com")
    assert rules_email.from_self("bot26 <MazinBot26@gmail.com>")
    assert not rules_email.from_self("mazin.biviji1@gmail.com")


def test_poll_bot_self_mail_ignored_no_reply(env, monkeypatch):
    # the bot's own proposals/replies must never be re-ingested (loop guard)
    recs = _poll(env, monkeypatch,
                 [rule_mail("m1", RULE_BODY, sender="bot <mazinbot26@gmail.com>")])
    assert recs[0]["action"] == "ignored-self"
    assert env["replies"] == []
    assert "m1" in rules_email.load_seen(env["seen"])["seen"]


def test_poll_non_allowlisted_rule_and_approve_ignored_no_reply(env, monkeypatch):
    recs = _poll(env, monkeypatch,
                 [rule_mail("m1", RULE_BODY, sender="Stranger <s@x.y>"),
                  approve_mail("m2", "whatever", sender="s@x.y")])
    by_id = {r["id"]: r for r in recs}
    assert by_id["m1"]["action"] == "ignored-sender"
    assert by_id["m2"]["action"] == "ignored-sender"
    assert env["replies"] == []  # never reply to untrusted senders
    seen = rules_email.load_seen(env["seen"])["seen"]  # logged + seen-marked
    assert {"m1", "m2"} <= set(seen)
    assert env["logs"] and env["logs"][0]["workflow"] == "rules-email"


def test_extract_approval_ignores_quoted_and_forwarded_noise():
    msg = {"subject": "Re: rule",
           "body": "approve sb-stmt\n"
                   "> approve quoted-fake\n"
                   "On Mon, Dec 17, 2026 at 3:33 PM bot26 <m@x> wrote:\n"
                   "> approve in-quote\n"
                   "-----Original Message-----\n"
                   "approve another-fake\n"}
    assert rules_email.extract_approval(msg) == "sb-stmt"
    # subject wins when it carries the approve word
    msg2 = {"subject": "Approve sb-stmt", "body": "approve wrong-one"}
    assert rules_email.extract_approval(msg2) == "sb-stmt"
    # approve with no slug and no body line -> None
    assert rules_email.extract_approval({"subject": "hello",
                                         "body": "nothing here"}) is None


def test_parse_save_dir_confined_under_results(env):
    flow = rules_email.parse_rule(rule_mail("m", """
name: Save Paths
match subject: s

require attachment
save to results/keep
notify: x
"""))
    assert flow["steps"][1]["dir"] == "results/keep"
    flow2 = rules_email.parse_rule(rule_mail("m", """
name: Save Paths2
match subject: s

require attachment
save to rept
notify: x
"""))
    assert flow2["steps"][1]["dir"] == "results/rept"
    for bad in ("/tmp/x", "a/../b"):
        with pytest.raises(rules_email.RuleParseError):
            rules_email.parse_rule(rule_mail("m", body="""
name: Bad
match subject: s

require attachment
save to %s
notify: x
""" % bad))


def test_proposal_flags_missing_secrets_but_still_arms(env, monkeypatch):
    _poll(env, monkeypatch, [rule_mail("m1", RULE_BODY)])
    md = env["replies"][0][1]
    assert "not in the engine store" in md  # sb2026 absent from empty store
    assert "sb2026" in md
    recs = _poll(env, monkeypatch, [approve_mail("m2", "sbi-statement")])
    assert recs[0]["action"] == "armed"  # arm proceeds, proposal said so
    # now with the secret present: no note
    write_secrets(env, ["sb2026", "other"])
    _poll2 = _poll(env, monkeypatch, [rule_mail("m3", RULE_BODY)])
    md3 = [r for r in env["replies"] if r[0] == "m3"][0][1]
    assert "not in the engine store" not in md3


# ------------------------------------------------------------------- state

def test_default_save_seen_targets_seen_file(tmp_path, monkeypatch):
    # regression (S6 E2E): save_seen used save_pending's PENDING_FILE
    # fallback, so path=None seen-writes landed in the pending file --
    # clobbering pending entries and never persisting seen ids, and every
    # poll re-proposed the same rule mail.
    pend = tmp_path / "rules_pending.json"
    seen = tmp_path / "rules_seen.json"
    monkeypatch.setattr(rules_email, "PENDING_FILE", str(pend))
    monkeypatch.setattr(rules_email, "SEEN_FILE", str(seen))
    rules_email.save_pending({"pending": {"s": {"flow": {}}}})
    rules_email.save_seen({"seen": {"m1": "2026-12-18T00:00:00+00:00"}})
    assert json.loads(seen.read_text()) == \
        {"seen": {"m1": "2026-12-18T00:00:00+00:00"}}
    # the pending doc is untouched by the seen-save
    assert json.loads(pend.read_text()) == {"pending": {"s": {"flow": {}}}}


def test_poll_twice_dedupe_and_pending_survives(env, monkeypatch):
    mails = [rule_mail("m1", RULE_BODY)]
    _poll(env, monkeypatch, mails)
    _poll(env, monkeypatch, mails)  # same inbox: second pass is a no-op
    assert len(env["replies"]) == 1  # exactly one proposal reply
    doc = json.load(open(env["pending"]))
    assert "sbi-statement" in doc["pending"]  # pending entry not clobbered
    assert json.load(open(env["seen"]))["seen"]["m1"]
