"""tools/identity/iam_user_mfa_check.py (AA-1111 SA-85): IAM users with a console password and no MFA device.

Every IAM call goes to a real botocore client wrapped in a Stubber (conftest.make_client), so an unexpected call fails
the test instead of reaching AWS. Checks: the verdict per user, NoSuchEntity = no console password, any other error is
exit 2 with one line and no traceback, the account guard, masked names by default, no key id / ARN / account ID in the
output, and that only read calls are made.
"""

from __future__ import annotations

import json
import re
from datetime import datetime, timezone

import pytest
from botocore.stub import Stubber

import iam_user_mfa_check as chk
from conftest import make_client

ACCOUNT = "111122223333"
NOW = datetime(2026, 12, 3, tzinfo=timezone.utc)
READ_CALLS = {"list_users", "get_login_profile", "list_mfa_devices", "list_access_keys", "get_account_summary"}


def _user(name: str) -> dict:
    return {"UserName": name, "UserId": "AIDA" + "X" * 16, "Arn": f"arn:aws:iam::{ACCOUNT}:user/{name}",
            "Path": "/", "CreateDate": NOW}


def _key(status: str, n: int) -> dict:
    return {"UserName": "u", "AccessKeyId": f"AKIA{n:016d}", "Status": status, "CreateDate": NOW}


def _mfa(name: str) -> dict:
    return {"UserName": name, "SerialNumber": f"arn:aws:iam::{ACCOUNT}:mfa/{name}", "EnableDate": NOW}


@pytest.fixture
def iam():
    client = make_client("iam")
    stub = Stubber(client)
    stub.activate()
    yield client, stub
    stub.deactivate()


def _summary(stub: Stubber, mfa: int = 1, keys: int = 0) -> None:
    stub.add_response("get_account_summary", {"SummaryMap": {"AccountMFAEnabled": mfa, "AccountAccessKeysPresent": keys,
                                                             "Users": 3}})


def _script(stub: Stubber, users: dict[str, tuple[object, int, list[str]]], root: tuple[int, int] | None = (1, 0)) -> None:
    """users: name -> (login profile: True / False / an error code, MFA devices, access key statuses); root: (root MFA,
    root access keys) from GetAccountSummary, or None for no summary call."""
    stub.add_response("list_users", {"Users": [_user(n) for n in users], "IsTruncated": False})
    for name in sorted(users):
        login, mfa, keys = users[name]
        if login is True:
            stub.add_response("get_login_profile", {"LoginProfile": {"UserName": name, "CreateDate": NOW}},
                              {"UserName": name})
        else:
            code = "NoSuchEntity" if login is False else str(login)
            stub.add_client_error("get_login_profile", service_error_code=code, http_status_code=404,
                                  expected_params={"UserName": name})
            if login not in (False,):
                return
        stub.add_response("list_mfa_devices", {"MFADevices": [_mfa(name)] * mfa, "IsTruncated": False},
                          {"UserName": name})
        stub.add_response("list_access_keys",
                          {"AccessKeyMetadata": [_key(s, i) for i, s in enumerate(keys)], "IsTruncated": False},
                          {"UserName": name})
    if root is not None:
        _summary(stub, *root)


def test_console_password_without_mfa_is_flagged_and_exit_1(iam, capsys):
    client, stub = iam
    _script(stub, {"alice": (True, 0, ["Active"]), "bob": (True, 1, []), "ci-bot": (False, 0, ["Active", "Inactive"])})
    rc = chk.main(["--json", "--expect-account", ACCOUNT], iam=client, account=ACCOUNT)
    stub.assert_no_pending_responses()
    assert rc == 1
    out = json.loads(capsys.readouterr().out)
    by_label = {r["user"]: r for r in out["users"]}
    assert by_label[chk.mask("alice")] == {"user": chk.mask("alice"), "console_password": True, "mfa_devices": 0,
                                           "active_access_keys": 1, "verdict": "FLAG"}
    assert by_label[chk.mask("bob")]["verdict"] == "ok"
    ci = by_label[chk.mask("ci-bot")]
    assert ci["console_password"] is False and ci["active_access_keys"] == 1 and ci["verdict"] == "ok"
    assert out["flagged"] == 1
    assert out["root"] == {"root_mfa": True, "root_access_keys": False}


def test_no_flag_is_exit_0_and_the_table_counts(iam, capsys):
    client, stub = iam
    _script(stub, {"bob": (True, 2, []), "deploy": (False, 0, ["Active"])})
    assert chk.main(["--expect-account", ACCOUNT], iam=client, account=ACCOUNT) == 0
    out = capsys.readouterr().out
    assert out.startswith("| User | Console password | MFA devices | Active access keys | Verdict |")
    assert "2 IAM user(s), 0 with a console password and no MFA device." in out
    assert "Root user: ok no root access keys; ok root MFA on." in out


def test_names_are_masked_and_no_identifier_is_printed(iam, capsys):
    client, stub = iam
    _script(stub, {"alice.realname": (True, 0, ["Active"])})
    chk.main(["--expect-account", ACCOUNT], iam=client, account=ACCOUNT)
    out = capsys.readouterr().out
    assert "alice" not in out
    assert re.search(r"user-[0-9a-f]{6}", out)
    assert not re.search(r"(?<![0-9])\d{12}(?![0-9])", out), "no account ID"
    assert "arn:" not in out and "AKIA" not in out


def test_show_names_prints_the_real_name(iam, capsys):
    client, stub = iam
    _script(stub, {"alice": (True, 1, [])})
    chk.main(["--show-names", "--expect-account", ACCOUNT], iam=client, account=ACCOUNT)
    assert "| alice | yes | 1 | 0 | ok |" in capsys.readouterr().out


def test_mask_is_stable_and_distinct():
    assert chk.mask("alice") == chk.mask("alice") != chk.mask("bob")


def test_another_account_is_refused_before_any_iam_call(iam, capsys):
    client, stub = iam
    assert chk.main(["--expect-account", ACCOUNT], iam=client, account="444455556666") == 2
    stub.assert_no_pending_responses()
    err = capsys.readouterr().err
    assert "refused" in err and "444455556666" not in err


def test_an_empty_expect_account_turns_the_guard_off(iam):
    client, stub = iam
    _script(stub, {})
    assert chk.main(["--expect-account", ""], iam=client, account="444455556666") == 0


def test_any_other_login_profile_error_is_exit_2_one_line(iam, capsys):
    client, stub = iam
    _script(stub, {"alice": ("AccessDenied", 0, [])})
    assert chk.main(["--expect-account", ACCOUNT], iam=client, account=ACCOUNT) == 2
    err = capsys.readouterr().err.strip()
    assert err == "error: ClientError: AccessDenied"


def test_only_read_calls_are_made():
    src = open(chk.__file__, encoding="utf-8").read()
    calls = set(re.findall(r"iam\.(?:get_paginator\(\")?([a-z_]+)", src))
    assert calls <= READ_CALLS | {"get_paginator"}, calls - READ_CALLS
    assert "generate_credential_report" not in src


def test_root_access_keys_are_a_flag_and_exit_1(iam, capsys):
    client, stub = iam
    _script(stub, {"bob": (True, 1, [])}, root=(1, 1))
    assert chk.main(["--expect-account", ACCOUNT], iam=client, account=ACCOUNT) == 1
    stub.assert_no_pending_responses()
    assert "Root user: FLAG root access keys present" in capsys.readouterr().out


def test_root_mfa_off_is_review_not_a_flag(iam, capsys):
    client, stub = iam
    _script(stub, {}, root=(0, 0))
    assert chk.main(["--expect-account", ACCOUNT], iam=client, account=ACCOUNT) == 0
    out = capsys.readouterr().out
    assert "review root MFA off (expected only under centralized root access)" in out
