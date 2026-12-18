#!/usr/bin/env python3
"""Engine settings (gmail-flows): state/settings.json in the data dir.

Human/app-editable JSON object; unknown keys are preserved on read. Only
non-secret tunables live here -- secret values stay in the vault /
secrets.json stores. Missing file or key -> documented default; a corrupt
file degrades to defaults instead of breaking a cycle.

Keys:
  resume_scan_seconds  min interval between pending-capture resume scans
                       (the sweep that applies newly saved pdf passwords to
                       waiting needs-password mail). Default 3600 (1h). A
                       secrets-store mtime change still triggers an immediate
                       scan inside the interval.
"""
import json
import os

import paths

SETTINGS_FILE = os.path.join(paths.STATE_DIR, "settings.json")

RESUME_SCAN_SECONDS = "resume_scan_seconds"
DEFAULTS = {RESUME_SCAN_SECONDS: 3600}


def load(path=None):
    """Settings dict = defaults merged with the on-disk object (if sane)."""
    doc = dict(DEFAULTS)
    try:
        with open(path or SETTINGS_FILE) as f:
            data = json.load(f)
    except (OSError, ValueError):
        data = None
    if isinstance(data, dict):
        for key, value in data.items():
            if isinstance(value, (int, float, str, bool)) or value is None:
                doc[key] = value
    return doc


def get(key, default=None, path=None):
    """One setting: file value else packaged default else ``default``."""
    doc = load(path)
    if key in doc and doc[key] is not None:
        return doc[key]
    return DEFAULTS.get(key, default)


def resume_scan_seconds(path=None):
    """Clamped resume-scan interval; junk values fall back to 3600."""
    value = get(RESUME_SCAN_SECONDS, path=path)
    try:
        value = float(value)
    except (TypeError, ValueError):
        return 3600.0
    if value <= 0:
        return 3600.0
    return value


def set_value(key, value, path=None):
    """Upsert one key, preserving unknown siblings; atomic 0600 write."""
    path = path or SETTINGS_FILE
    try:
        with open(path) as f:
            doc = json.load(f)
        if not isinstance(doc, dict):
            doc = {}
    except (OSError, ValueError):
        doc = {}
    doc[key] = value
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    tmp = "%s.tmp" % path
    with open(tmp, "w") as f:
        json.dump(doc, f, indent=1, sort_keys=True)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
    return doc
