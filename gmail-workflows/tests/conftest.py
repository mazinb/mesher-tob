#!/usr/bin/env python3
"""Shared pytest fixtures for the gmail-workflows suite.

One autouse bit of isolation: every test gets its own Hermes-vault dir
(GMAIL_WF_VAULT_DIR under the tmp tree), so vault reads/writes never touch
the real ~/.hermes vault and tests stay hermetic. Tests that want a
specific vault override the env var themselves.
"""
import pytest


@pytest.fixture(autouse=True)
def isolated_vault(tmp_path_factory, monkeypatch):
    vault = tmp_path_factory.mktemp("vault-home") / "vault"
    monkeypatch.setenv("GMAIL_WF_VAULT_DIR", str(vault))
    return vault
