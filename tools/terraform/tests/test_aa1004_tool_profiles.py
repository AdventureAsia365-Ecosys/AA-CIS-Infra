"""AA-1004 (S305): the Infra operator tools default to the Identity Center profile aa365-sso (AA_AWS_PROFILE first), and
no tool keeps the MFA profile aa365-admin as its silent default outside the break-glass path.

Run: python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1004_tool_profiles.py
"""
from __future__ import annotations

import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ENV_DEFAULT = 'default=os.environ.get("AA_AWS_PROFILE", "").strip() or "aa365-sso"'


def _read(rel: str) -> str:
    return (ROOT / rel).read_text(encoding="utf-8")


def test_live_check_tools_default_to_the_sso_profile():
    for rel in ("tools/terraform/crm_kms_alarm_check.py", "tools/terraform/sec_alert_check.py"):
        text = _read(rel)
        assert f'ap.add_argument("--profile", {ENV_DEFAULT})' in text, rel
        assert "--profile aa365-admin" not in text, rel


def test_identity_tools_share_one_default_expression():
    for rel in ("client_secret_rotate.py", "crm_dev_identity.py", "staff_web_secret.py",
                "tripplanner_assertion_key.py", "tripplanner_web_secret.py", "workforce_bootstrap.py"):
        text = _read(f"tools/identity/{rel}")
        assert 'DEFAULT_PROFILE = os.environ.get("AA_AWS_PROFILE", "").strip() or "aa365-sso"' in text, rel
        assert not re.search(r'DEFAULT_PROFILE\s*=\s*"aa365-admin"', text), rel


def test_no_tool_prints_a_hard_coded_mfa_profile():
    # Printed follow-up commands name the profile the tool ran with, never a fixed aa365-admin.
    for path in sorted((ROOT / "tools").rglob("*.py")):
        if "tests" in path.parts or path.name.startswith("test_"):
            continue
        text = path.read_text(encoding="utf-8")
        assert "--profile aa365-admin" not in text, path.relative_to(ROOT)


def _gate_profile(env: dict[str, str]) -> str:
    # Evaluate only the PROFILE= line of the gate script in a clean shell (the script itself calls gh and aws).
    line = next(l for l in _read("tools/github/db_auto_apply_gate.sh").splitlines() if l.startswith("PROFILE="))
    out = subprocess.run(["bash", "-c", f'{line}; printf %s "$PROFILE"'], env={"PATH": "/usr/bin:/bin", **env},
                         capture_output=True, text=True, check=True)
    return out.stdout


def test_db_auto_apply_gate_profile_order():
    assert _gate_profile({}) == "aa365-sso"
    assert _gate_profile({"AA_AWS_PROFILE": "aa365-admin"}) == "aa365-admin"
    assert _gate_profile({"AA_AWS_PROFILE": "aa365-admin", "AWS_PROFILE_ADMIN": "x-profile"}) == "x-profile"


def test_db_auto_apply_gate_hint_names_the_profile_kind():
    text = _read("tools/github/db_auto_apply_gate.sh")
    assert "aws sso login --sso-session $session --no-browser" in text
    assert "$(renew_hint)" in text
    assert "MFA expired" not in text
