"""Tests for suggestions.py -- inbox-derived flow suggestions (flows-polish S6)."""
import json
import os

import pytest

import suggestions


BOT26 = [
    {"source": "bot26", "from": "Mazin <mazin.biviji1@gmail.com>",
     "subject": "Fwd: Statement of Account for Folio No. 901123456",
     "date": "2026-12-18T02:00:00Z"},
    # same underlying mail forwarded again -> must dedupe to one example set entry
    {"source": "bot26", "from": "Mazin <mazin.biviji1@gmail.com>",
     "subject": "Re: Fwd: Statement of Account for Folio No. 901123456",
     "date": "2026-12-18T03:00:00Z"},
]
MAIN = [
    {"source": "main", "from": "no-reply@netbill.example",
     "subject": "Your December electricity bill is ready", "date": "..."},
]
NEUTRAL = {"source": "bot26", "from": "news@letters.example",
           "subject": "Weekly digest", "date": "..."}


def _ids(doc):
    return [s["id"] for s in doc["suggestions"]]


def test_groups_real_mail_into_categories_and_dedupes():
    doc = suggestions.build(items=BOT26 + MAIN + [NEUTRAL], flows_path=None)
    assert "finance" in _ids(doc)
    fin = next(s for s in doc["suggestions"] if s["id"] == "finance")
    # two forwards of one mail -> one counted example
    assert fin["count"] == 1
    assert fin["sources"] == {"bot26": 1}
    # subject normalized: no Fwd:/Re: prefixes leak into examples
    assert fin["examples"][0]["subject"].startswith("Statement of Account")
    assert "bills" in _ids(doc)  # electricity bill from main snapshot
    assert doc["sources"] == {"bot26": 3, "main": 1}


def test_forwarded_sbi_counts_as_finance_from_headers_only():
    doc = suggestions.build(items=BOT26, flows_path=None)
    fin = next(s for s in doc["suggestions"] if s["id"] == "finance")
    assert "folio" in fin["examples"][0]["subject"].lower()


def test_known_flows_marked_tracked_not_re_suggested(tmp_path):
    flows = tmp_path / "flows.json"
    flows.write_text(json.dumps({"flows": [{"id": "sbi-statement"},
                                           {"id": "v2-probe"}]}))
    doc = suggestions.build(items=BOT26, flows_path=str(flows))
    fin = next(s for s in doc["suggestions"] if s["id"] == "finance")
    assert fin["trackedFlows"] == ["sbi-statement"]
    assert doc["tracked"] == ["sbi-statement", "v2-probe"]


def test_empty_inbox_still_offers_something_else():
    doc = suggestions.build(items=[], flows_path=None)
    assert doc["suggestions"] == []
    assert doc["somethingElse"]["prompt"].startswith("I want to track something")


def test_prompt_is_a_ready_to_send_chat_instruction():
    doc = suggestions.build(items=BOT26, flows_path=None)
    fin = next(s for s in doc["suggestions"] if s["id"] == "finance")
    assert fin["prompt"].startswith("Create a flow that tracks")
    assert "Fwd:" not in fin["prompt"]


def test_no_bodies_or_secrets_in_output():
    doc = suggestions.build(items=BOT26 + MAIN, flows_path=None)

    def keys(node):
        if isinstance(node, dict):
            for k, v in node.items():
                yield k
                yield from keys(v)
        elif isinstance(node, list):
            for v in node:
                yield from keys(v)
    allowed = {"generated", "sources", "bot26", "main", "tracked",
               "suggestions", "somethingElse", "id", "title", "icon",
               "count", "examples", "trackedFlows", "prompt", "sender",
               "subject", "sources2"}
    assert set(keys(doc)) <= allowed
    # no attachment contents / body text: every string is short header data
    def strings(node):
        if isinstance(node, dict):
            for v in node.values():
                yield from strings(v)
        elif isinstance(node, list):
            for v in node:
                yield from strings(v)
        elif isinstance(node, str):
            yield v if False else node
    long = [s for s in strings(doc["suggestions"]) if len(s) > 200]
    assert long == []


def test_build_and_write(tmp_path, monkeypatch):
    monkeypatch.setattr(suggestions.paths, "CONSOLE_DIR", str(tmp_path))
    monkeypatch.setattr(suggestions, "collect_bot26", lambda limit=30: BOT26)
    monkeypatch.setattr(suggestions, "collect_main_snapshot", lambda: [])
    doc = suggestions.build_and_write()
    out = tmp_path / "suggestions.json"
    data = json.loads(out.read_text())
    assert data["suggestions"] == doc["suggestions"]
    assert not list(tmp_path.glob("*.tmp"))
