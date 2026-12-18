#!/usr/bin/env python3
"""Runtime data paths for gmail-workflows (plan: gmail-flows-v4 S3).

All mutable runtime data lives OUTSIDE the repo in one data dir: state/,
results/, snapshots/, console/ and flows.json. The dir is taken from
GMAIL_WF_DATA_DIR (env var) and defaults to ~/.hermes/gmail-workflows-data.

The repo holds code and tests only; secrets (state/secrets.*) live in the
data dir with mode 0600. Every module imports its paths from here so a
checkout anywhere (e.g. mesher-tob/gmail-workflows) finds the same data.
"""
import os

DEFAULT_DATA_DIR = os.path.join(os.path.expanduser("~"),
                                ".hermes", "gmail-workflows-data")


def data_dir():
    """The live data dir: $GMAIL_WF_DATA_DIR or the default home path."""
    env = os.environ.get("GMAIL_WF_DATA_DIR", "").strip()
    return env or DEFAULT_DATA_DIR


DATA_DIR = data_dir()
STATE_DIR = os.path.join(DATA_DIR, "state")
RESULTS_DIR = os.path.join(DATA_DIR, "results")
SNAPSHOTS_DIR = os.path.join(DATA_DIR, "snapshots")
CONSOLE_DIR = os.path.join(DATA_DIR, "console")
FLOWS_FILE = os.path.join(DATA_DIR, "flows.json")


def under(*parts):
    """Path under the live data dir, resolved at call time."""
    return os.path.join(data_dir(), *parts)

def actions_dir():
    """Dir of reusable prompt-style actions (<slug>.md); env-overridable for tests."""
    env = os.environ.get("GMAIL_WF_ACTIONS_DIR", "").strip()
    return env or os.path.join(os.path.expanduser("~"), ".hermes", "actions")
