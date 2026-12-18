"""fetch_attachments must handle every MCP content block shape.

Regression: bot26 message 1-13 (forwarded SBI statement PDF) made
get_attachment return an embedded *resource* block
{"type": "resource", "resource": {"uri", "mimeType", "blob"}} with no
"text" key, which crashed with KeyError: text.
"""
import base64
import json

import pytest

import companion

PDF_B64 = base64.b64encode(b"%PDF-1.4 fake").decode()
MANIFEST = [{"index": 0, "name": "stmt.pdf", "size": 13}]


def _resp(result):
    return {"jsonrpc": "2.0", "id": 5, "result": result}


SHAPES = {
    "resource_blob": _resp({"content": [{
        "type": "resource",
        "resource": {"uri": "attachment://1-13/0/stmt.pdf",
                     "mimeType": "application/pdf", "blob": PDF_B64}}]}),
    "resource_text_json": _resp({"content": [{
        "type": "resource",
        "resource": {"uri": "attachment://x", "mimeType": "application/json",
                     "text": json.dumps({"b64": PDF_B64})}}]}),
    "text_json": _resp({"content": [{
        "type": "text", "text": json.dumps({"content_b64": PDF_B64})}]}),
    "text_nested": _resp({"content": [{
        "type": "text", "text": json.dumps({"content": {"b64": PDF_B64}})}]}),
    "image_data": _resp({"content": [{
        "type": "image", "mimeType": "application/pdf", "data": PDF_B64}]}),
    "blob_field": _resp({"content": [{"type": "blob", "blob": PDF_B64}]}),
    "structured": _resp({"content": [{"type": "text", "text": "see structured"}],
                         "structuredContent": {"b64": PDF_B64}}),
    "leading_non_data_block": _resp({"content": [
        {"type": "text", "text": "attachment follows"},
        {"type": "resource", "resource": {"blob": PDF_B64}}]}),
}


@pytest.mark.parametrize("name", sorted(SHAPES))
def test_fetch_attachments_shapes(monkeypatch, name):
    monkeypatch.setattr(companion, "_rpc", lambda *a, **k: SHAPES[name])
    got = companion.fetch_attachments("1-13", MANIFEST)
    assert got == [{"name": "stmt.pdf", "b64": PDF_B64}], name


def test_fetch_attachments_no_content(monkeypatch):
    monkeypatch.setattr(companion, "_rpc", lambda *a, **k: _resp(
        {"content": [{"type": "resource", "resource": {"uri": "attachment://x"}}]}))
    assert companion.fetch_attachments("1-13", MANIFEST) == [
        {"name": "stmt.pdf", "error": "no content"}]


def test_fetch_attachments_empty_manifest():
    assert companion.fetch_attachments("1-13", []) == []


def test_fetch_attachments_mcp_error(monkeypatch):
    monkeypatch.setattr(companion, "_rpc", lambda *a, **k: {
        "jsonrpc": "2.0", "id": 5, "error": {"code": -1, "message": "nope"}})
    with pytest.raises(RuntimeError):
        companion.fetch_attachments("1-13", MANIFEST)
