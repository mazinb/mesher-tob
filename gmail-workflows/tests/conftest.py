#!/usr/bin/env python3
"""Shared pytest fixtures for the gmail-workflows suite.

Isolates GMAIL_WF_DATA_DIR, GMAIL_WF_ACTIONS_DIR, and GMAIL_WF_VAULT_DIR to
temporary directories so running pytest on head NEVER writes to the live
~/.hermes/gmail-workflows-data or ~/.hermes/vault directories.
"""
import os
import shutil
import sys
import tempfile

import pytest

_SESSION_TMP = None


def pytest_configure(config):
    global _SESSION_TMP
    _SESSION_TMP = tempfile.mkdtemp(prefix="gmail-wf-pytest-")
    data_dir = os.path.join(_SESSION_TMP, "data")
    actions_dir = os.path.join(_SESSION_TMP, "actions")
    vault_dir = os.path.join(_SESSION_TMP, "vault")
    for sub in ("console", "console/requests", "console/traces", "state", "results", "snapshots"):
        os.makedirs(os.path.join(data_dir, sub), exist_ok=True)
    os.makedirs(actions_dir, exist_ok=True)
    os.makedirs(vault_dir, exist_ok=True)
    os.environ["GMAIL_WF_DATA_DIR"] = data_dir
    os.environ["GMAIL_WF_ACTIONS_DIR"] = actions_dir
    os.environ["GMAIL_WF_VAULT_DIR"] = vault_dir


def pytest_unconfigure(config):
    global _SESSION_TMP
    if _SESSION_TMP and os.path.isdir(_SESSION_TMP):
        shutil.rmtree(_SESSION_TMP, ignore_errors=True)
        _SESSION_TMP = None


def _rebind_module_paths(monkeypatch, data_dir):
    state_dir = os.path.join(data_dir, "state")
    results_dir = os.path.join(data_dir, "results")
    console_dir = os.path.join(data_dir, "console")
    snapshots_dir = os.path.join(data_dir, "snapshots")
    flows_file = os.path.join(data_dir, "flows.json")
    rebinds = {
        "paths": {"DATA_DIR": data_dir, "STATE_DIR": state_dir, "RESULTS_DIR": results_dir,
                  "CONSOLE_DIR": console_dir, "SNAPSHOTS_DIR": snapshots_dir, "FLOWS_FILE": flows_file},
        "console": {"CONSOLE_DIR": console_dir, "SNAPSHOT_FILE": os.path.join(console_dir, "flows.json"),
                    "MAILBOXES_FILE": os.path.join(console_dir, "mailboxes.json"),
                    "TRACES_DIR": os.path.join(console_dir, "traces"),
                    "STORAGE_FILE": os.path.join(console_dir, "storage.json"),
                    "REQUESTS_DIR": os.path.join(console_dir, "requests"),
                    "DONE_DIR": os.path.join(console_dir, "requests", "done"),
                    "CHANGES_DIR": os.path.join(console_dir, "changes")},
        "engine": {"DATA_DIR": data_dir, "STATE_DIR": state_dir, "RESULTS_DIR": results_dir,
                   "ENGINE_STATE": os.path.join(state_dir, "engine.json")},
        "runlog": {"LOG_FILE": os.path.join(state_dir, "runs.jsonl"),
                   "HTML_FILE": os.path.join(results_dir, "runs.html")},
        "author": {"DATA_DIR": data_dir, "DEFAULT_FLOWS": flows_file},
        "attach": {"DATA_DIR": data_dir, "STATE_DIR": state_dir, "RESULTS_DIR": results_dir},
        "capture": {"STATE_DIR": state_dir},
        "companion": {"DATA_DIR": data_dir, "STATE_DIR": state_dir},
        "meeting": {"STATE_DIR": state_dir},
        "people": {"STATE_DIR": state_dir},
        "recorder": {"SECRETS_DIR": state_dir, "SEEN_FILE": os.path.join(state_dir, "recorder_seen.json")},
        "router": {"DATA_DIR": data_dir, "STATE_DIR": state_dir},
        "rules_email": {"STATE_DIR": state_dir},
        "settings": {"SETTINGS_FILE": os.path.join(state_dir, "settings.json")},
        "trigger": {"DEFAULT_FLOWS": flows_file, "STATE_DIR": state_dir,
                    "ENGINE_STATE": os.path.join(state_dir, "engine.json")},
    }
    for mod_name, attrs in rebinds.items():
        mod = sys.modules.get(mod_name)
        if mod is None:
            continue
        for k, v in attrs.items():
            if hasattr(mod, k):
                monkeypatch.setattr(mod, k, v)


@pytest.fixture(autouse=True)
def isolated_workspace(tmp_path_factory, monkeypatch):
    root = tmp_path_factory.mktemp("wf-test")
    data = root / "data"
    actions = root / "actions"
    vault = root / "vault"
    for sub in ("console", "console/requests", "console/traces", "state", "results", "snapshots"):
        (data / sub).mkdir(parents=True, exist_ok=True)
    actions.mkdir(parents=True, exist_ok=True)
    vault.mkdir(parents=True, exist_ok=True)
    monkeypatch.setenv("GMAIL_WF_DATA_DIR", str(data))
    monkeypatch.setenv("GMAIL_WF_ACTIONS_DIR", str(actions))
    monkeypatch.setenv("GMAIL_WF_VAULT_DIR", str(vault))
    _rebind_module_paths(monkeypatch, str(data))
    return data
