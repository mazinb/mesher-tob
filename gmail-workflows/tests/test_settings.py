#!/usr/bin/env python3
"""Tests for settings.py -- engine tunables (gmail-flows, resume-scan interval)."""
import json

import pytest

import settings


def test_defaults_without_file(tmp_path):
    assert settings.load(str(tmp_path / "none.json"))["resume_scan_seconds"] == 3600
    assert settings.resume_scan_seconds(str(tmp_path / "none.json")) == 3600.0


def test_corrupt_file_falls_back_to_defaults(tmp_path):
    bad = tmp_path / "settings.json"
    bad.write_text("{not json")
    assert settings.resume_scan_seconds(str(bad)) == 3600.0


def test_set_then_get_round_trip_keeps_unknown_keys(tmp_path):
    path = str(tmp_path / "settings.json")
    settings.set_value("custom_key", "hello", path=path)
    settings.set_value("resume_scan_seconds", 90, path=path)
    doc = json.load(open(path))
    assert doc["custom_key"] == "hello" and doc["resume_scan_seconds"] == 90
    assert settings.get("resume_scan_seconds", path=path) == 90
    assert settings.get("missing", default=7, path=path) == 7


def test_resume_scan_seconds_clamps_junk(tmp_path):
    junk = tmp_path / "s.json"
    for value, expected in (("abc", 3600.0), (-5, 3600.0), (0, 3600.0),
                            ("90", 90.0), (1.5, 1.5)):
        junk.write_text(json.dumps({"resume_scan_seconds": value}))
        assert settings.resume_scan_seconds(str(junk)) == expected


def test_settings_file_is_0600(tmp_path):
    import os
    import stat
    path = str(tmp_path / "settings.json")
    settings.set_value("a", 1, path=path)
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600