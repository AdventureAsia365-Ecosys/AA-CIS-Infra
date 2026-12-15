"""Shared boto3 session setup of the identity tools (AA-1425, lesson S279).

A profile with `mfa_serial` makes boto3 ask for an MFA code on stdin when it assumes the role. Run in the background
(no terminal), that prompt waits for ever: crm_dev_identity.py hung for 7 hours until the MFA window closed (S279).
So when the resolved profile has mfa_serial and stdin is not a terminal, the tool stops at once (exit 2) and says how
to run it: export the credentials first and pass --profile "" (the default chain then reads them from the environment).

The daily Identity Center profile (aa365-sso) has no mfa_serial, so it passes; so does any profile with a terminal.
Stdlib only; boto3 is passed in by the caller so the helpers stay importable without it.
"""
from __future__ import annotations

import configparser
import os
import sys
from typing import Optional, TextIO

EXIT_PROMPT_NO_TTY = 2


def _config_path() -> str:
    return os.environ.get("AWS_CONFIG_FILE") or os.path.join(os.path.expanduser("~"), ".aws", "config")


def profile_would_prompt(profile: Optional[str], config_path: Optional[str] = None) -> bool:
    """True when the named profile (or `default` for an empty name with no AWS_PROFILE) sets mfa_serial."""
    name = profile or os.environ.get("AWS_PROFILE") or ""
    if not name and os.environ.get("AWS_ACCESS_KEY_ID"):
        return False  # exported credentials win over the default profile
    name = name or "default"
    parser = configparser.RawConfigParser()
    try:
        parser.read(config_path or _config_path(), encoding="utf-8")
    except (OSError, configparser.Error):
        return False
    section = "default" if name == "default" else f"profile {name}"
    return parser.has_section(section) and bool(parser.get(section, "mfa_serial", fallback="").strip())


def prompt_refusal(profile: Optional[str], stdin: Optional[TextIO] = None,
                config_path: Optional[str] = None) -> Optional[str]:
    """The refusal message when the profile would prompt for MFA without a terminal, else None."""
    stream = sys.stdin if stdin is None else stdin
    try:
        interactive = bool(stream) and stream.isatty()
    except (AttributeError, ValueError):
        interactive = False
    if interactive or not profile_would_prompt(profile, config_path):
        return None
    shown = profile or os.environ.get("AWS_PROFILE") or "default"
    return (f"profile {shown!r} asks for an MFA code and stdin is not a terminal (a background run would wait for "
            "ever): export credentials and pass --profile \"\" (aws configure export-credentials, docs/onboarding.md)")


def session(boto3, profile: Optional[str], region: Optional[str], stdin: Optional[TextIO] = None):
    """boto3.Session(profile, region), or exit 2 at once when the profile would block on an MFA prompt."""
    refusal = prompt_refusal(profile, stdin)
    if refusal:
        print(f"error: {refusal}", file=sys.stderr)
        raise SystemExit(EXIT_PROMPT_NO_TTY)
    return boto3.Session(profile_name=profile or None, region_name=region)
