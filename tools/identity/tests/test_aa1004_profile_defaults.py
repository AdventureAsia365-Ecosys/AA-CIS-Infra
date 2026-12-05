"""AA-1004 (S305): the identity tools default to the Identity Center profile aa365-sso, AA_AWS_PROFILE overrides it,
and the break-glass secret commands keep the MFA profile (the secret admits the MFA admin role only, by design)."""

from __future__ import annotations

import importlib

import pytest

TOOLS = (
    "client_secret_rotate",
    "crm_dev_identity",
    "staff_web_secret",
    "tripplanner_assertion_key",
    "tripplanner_web_secret",
    "workforce_bootstrap",
)


def _reload(name: str):
    return importlib.reload(importlib.import_module(name))


@pytest.fixture(autouse=True)
def restore_modules(monkeypatch):
    yield
    monkeypatch.delenv("AA_AWS_PROFILE", raising=False)
    for name in TOOLS:
        _reload(name)


@pytest.mark.parametrize("name", TOOLS)
def test_default_is_the_sso_profile(monkeypatch, name):
    monkeypatch.delenv("AA_AWS_PROFILE", raising=False)
    assert _reload(name).DEFAULT_PROFILE == "aa365-sso"


@pytest.mark.parametrize("name", TOOLS)
def test_aa_aws_profile_overrides_the_default(monkeypatch, name):
    monkeypatch.setenv("AA_AWS_PROFILE", " aa365-admin ")
    assert _reload(name).DEFAULT_PROFILE == "aa365-admin"


def test_blank_override_falls_back_to_sso(monkeypatch):
    monkeypatch.setenv("AA_AWS_PROFILE", "   ")
    assert _reload("workforce_bootstrap").DEFAULT_PROFILE == "aa365-sso"


def test_break_glass_commands_default_to_the_mfa_profile(monkeypatch):
    monkeypatch.delenv("AA_AWS_PROFILE", raising=False)
    wb = _reload("workforce_bootstrap")
    assert wb.default_profile_for("breakglass-init") == "aa365-admin"
    assert wb.default_profile_for("breakglass-verify") == "aa365-admin"
    # The probe reads no secret: it follows the daily profile.
    assert wb.default_profile_for("breakglass-otp-probe") == "aa365-sso"
    assert wb.default_profile_for("create-staff") == "aa365-sso"


def test_parser_leaves_profile_unset_so_main_picks_per_command(monkeypatch):
    monkeypatch.delenv("AA_AWS_PROFILE", raising=False)
    wb = _reload("workforce_bootstrap")
    args = wb.build_parser().parse_args(["breakglass-init"])
    assert args.profile is None
    args = wb.build_parser().parse_args(["--profile", "x-profile", "breakglass-init"])
    assert args.profile == "x-profile"


def test_printed_follow_up_names_the_profile_in_use(monkeypatch):
    monkeypatch.delenv("AA_AWS_PROFILE", raising=False)
    wb = _reload("workforce_bootstrap")
    err = wb.cleanup_failed_error("breakglass-init", ["disable"], "pool-x", "user-x", profile="aa365-admin")
    assert "--profile aa365-admin --region us-west-1" in str(err)
    err = wb.cleanup_failed_error("breakglass-otp-probe", ["disable"], "pool-x", "user-x")
    assert "--profile aa365-sso --region us-west-1" in str(err)
