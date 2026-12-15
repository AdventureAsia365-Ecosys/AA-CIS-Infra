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


# --- AA-1425 (lesson S279): an MFA profile never waits for a code on a stdin that is not a terminal --------------------

import io  # noqa: E402
import os  # noqa: E402
import subprocess  # noqa: E402
import sys  # noqa: E402

import aws_session  # noqa: E402

CONFIG = """[profile demo-mfa]
role_arn = arn:aws:iam::ACCOUNT:role/demo-admin
source_profile = demo-user
mfa_serial = arn:aws:iam::ACCOUNT:mfa/demo-user

[profile demo-sso]
sso_session = demo
sso_account_id = ACCOUNT
sso_role_name = DemoAdmin
"""


class _Tty(io.StringIO):
    def isatty(self):
        return True


@pytest.fixture()
def aws_config(tmp_path, monkeypatch):
    path = tmp_path / "config"
    path.write_text(CONFIG, encoding="utf-8")
    monkeypatch.setenv("AWS_CONFIG_FILE", str(path))
    monkeypatch.delenv("AWS_PROFILE", raising=False)
    monkeypatch.delenv("AWS_ACCESS_KEY_ID", raising=False)
    return path


def test_mfa_profile_without_a_terminal_is_refused(aws_config):
    msg = aws_session.prompt_refusal("demo-mfa", io.StringIO())
    assert msg and 'pass --profile ""' in msg


@pytest.mark.parametrize("profile,stdin", [("demo-sso", io.StringIO()), ("demo-mfa", _Tty()), ("", io.StringIO()),
                                           ("not-in-config", io.StringIO())])
def test_sso_profile_terminal_or_empty_profile_passes(aws_config, profile, stdin):
    assert aws_session.prompt_refusal(profile, stdin) is None


def test_session_exits_2_before_boto3_is_touched(aws_config, capsys):
    class NoBoto:
        def Session(self, **kw):  # noqa: N802 - boto3's name
            raise AssertionError("boto3 must not be reached")
    with pytest.raises(SystemExit) as exc:
        aws_session.session(NoBoto(), "demo-mfa", "us-west-1", io.StringIO())
    assert exc.value.code == 2
    assert "export credentials" in capsys.readouterr().err


def test_crm_dev_identity_with_an_mfa_profile_and_no_terminal_exits_at_once(aws_config):
    tool = os.path.join(os.path.dirname(aws_session.__file__), "crm_dev_identity.py")
    pytest.importorskip("boto3")
    env = {k: v for k, v in os.environ.items() if not k.startswith("AWS_")}
    env.update(AWS_CONFIG_FILE=str(aws_config), AWS_SHARED_CREDENTIALS_FILE=os.devnull,
               AWS_EC2_METADATA_DISABLED="true")
    proc = subprocess.run([sys.executable, "-B", tool, "--profile", "demo-mfa", "e2e-users"], stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, timeout=60, env=env)
    assert proc.returncode == 2, proc.stderr
    assert "MFA code" in proc.stderr


def test_every_identity_tool_opens_its_session_through_the_guard():
    here = os.path.dirname(aws_session.__file__)
    for name in sorted(os.listdir(here)):
        if not name.endswith(".py") or name == "aws_session.py":
            continue
        with open(os.path.join(here, name), encoding="utf-8") as fh:
            text = fh.read()
        assert "boto3.Session(" not in text, f"{name}: open the session with aws_session.session()"
