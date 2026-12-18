#!/usr/bin/env python3
"""Mailbox gate for gmail-workflows (plan: gmail-workflows-v2 S2).

Resolves each rule's optional ``mailbox`` field against the connected-account
list at gate time, and reports every connected account with the active one
marked. The account list is a snapshot JSON the operator (Hermes) refreshes
from connector status before each run -- this script never calls the
connector itself:

  {
   "connector": "gmail",
   "captured": "2026-12-18T00:xx+07:00",
   "accounts": [
     {"label": "gmail_stower-bito", "active": true, "address": "..."},
     {"label": "gmail_adays-doline", "active": false}
   ],
   "agent_mailbox": {"address": "mazinbot26@gmail.com",
                     "source": "mcp mail get_mailbox_info"}
  }

Resolution rules:
  - rule has no ``mailbox``  -> binds to the active account (default)
  - rule ``mailbox`` matches an account label or address (case-insensitive)
  - no match                 -> unresolved; gate exits 1 so the drift surfaces
Instead of a literal label (labels rotate on reauth) a rule may use the
alias ``active`` to always bind to whatever account is currently active.

Reply mailbox: a flow may also pin ``reply_mailbox`` -- the identity replies
are sent from. It resolves like watch_mailbox (label / address / ``active``)
plus the alias ``agent`` which binds to the snapshot's ``agent_mailbox``
(the send-only identity, e.g. the Hermes mail connector). The gate requires
watch_mailbox and validates reply_mailbox whenever present; an unresolvable
reply_mailbox fails the gate exactly like an unresolvable watch_mailbox.

Usage:
  mailboxes.py gate --accounts SNAPSHOT.json [--flows flows.json] [--json]
"""
import argparse
import json
import sys

DEFAULT_FLOWS = "flows.json"


def load_json(path):
    with open(path) as f:
        return json.load(f)


def active_account(accounts):
    actives = [a for a in accounts if a.get("active")]
    return actives[0] if len(actives) == 1 else None


def resolve_accounts(snapshot):
    """Return (lookup, active, problems). lookup keys are lower-cased
    labels/addresses/'active' alias -> account entry."""
    accounts = snapshot.get("accounts") or []
    lookup = {}
    for acc in accounts:
        for key in (acc.get("label"), acc.get("address")):
            if key:
                lookup.setdefault(str(key).lower(), acc)
    active = active_account(accounts)
    if active is not None:
        lookup.setdefault("active", active)
    problems = []
    if not accounts:
        problems.append("account snapshot lists no accounts")
    if len([a for a in accounts if a.get("active")]) != 1:
        problems.append("expected exactly 1 active account, saw %d"
                        % len([a for a in accounts if a.get("active")]))
    return lookup, active, problems


def resolve_flows(flows, lookup, active, agent_mailbox=None):
    """Return list of {flow, mailbox, reply, status, detail}. Both pins are
    required on v3 flows: watch_mailbox must resolve to a connected account,
    reply_mailbox to a connected account or the ``agent`` alias (the
    snapshot's agent_mailbox). Anything unresolved is a gate problem."""
    reply_lookup = dict(lookup)
    if agent_mailbox and agent_mailbox.get("address"):
        reply_lookup["agent"] = {
            "label": "agent", "address": agent_mailbox["address"],
        }
    out = []
    for flow in flows:
        name = flow.get("name") or "<unnamed>"
        res = {"flow": name, "mailbox": None, "reply": None,
               "status": "ok", "detail": ""}
        for key, alias_note in (("watch_mailbox", ""), ("reply_mailbox", " or 'agent'")):
            want = flow.get(key)
            field = "watch" if key == "watch_mailbox" else "reply"
            res[field] = want
            if not want:
                res["status"] = "unresolved"
                res["detail"] = "flow has no %s" % key
                break
            hit = reply_lookup.get(str(want).lower())
            if hit is None:
                res["status"] = "unresolved"
                res["detail"] = "%s not in connected account list%s" % (key, alias_note)
                break
            if key == "watch_mailbox":
                same = active is not None and hit is active
                res["detail"] = "%s%s" % (hit.get("label"),
                                          " (active)" if same else " (inactive)")
            else:
                res["detail"] = "%s reply via %s" % (res["detail"], hit["address"])
        else:
            if not res["detail"]:
                res["status"] = "unresolved"
        out.append(res)
    return out


def run_gate(snapshot, flows):
    lookup, active, problems = resolve_accounts(snapshot)
    resolved = resolve_flows(flows, lookup, active,
                             snapshot.get("agent_mailbox"))
    unresolved = [r for r in resolved if r["status"] == "unresolved"]
    return {
        "accounts": snapshot.get("accounts") or [],
        "active": (active or {}).get("label"),
        "agent_mailbox": snapshot.get("agent_mailbox"),
        "problems": problems,
        "flows": resolved,
        "ok": not problems and not unresolved,
    }


def print_report(rep):
    print("connected accounts:")
    for acc in rep["accounts"]:
        print("  %s %-24s %s" % (
            "*" if acc.get("active") else " ", acc.get("label") or "?",
            acc.get("address") or ""))
    print("  active: %s" % rep["active"])
    if rep.get("agent_mailbox"):
        print("  agent mailbox (sends only): %s (%s)"
              % (rep["agent_mailbox"].get("address"),
                 rep["agent_mailbox"].get("source", "-")))
    print("flow mailbox resolution (watch -> reply):")
    for r in rep["flows"]:
        print("  %-24s %-11s %s" % (r["flow"], r["status"], r["detail"]))
    for p in rep["problems"]:
        print("  problem: %s" % p)
    print("gate: %s" % ("OK" if rep["ok"] else "FAIL"))


def main():
    ap = argparse.ArgumentParser(description="gmail-workflows mailbox gate")
    ap.add_argument("cmd", choices=["gate"], nargs="?", default="gate")
    ap.add_argument("--accounts", required=True,
                    help="connected-accounts snapshot JSON (see module docstring)")
    ap.add_argument("--flows", default=DEFAULT_FLOWS,
                    help="flows JSON (v3 schema, see engine.py)")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()

    rep = run_gate(load_json(a.accounts),
                   load_json(a.flows).get("flows", []))
    if a.json:
        print(json.dumps(rep, indent=1))
    else:
        print_report(rep)
    return 0 if rep["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
