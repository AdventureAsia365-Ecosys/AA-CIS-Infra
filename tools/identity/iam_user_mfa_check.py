#!/usr/bin/env python3
"""IAM users with a console password and no MFA device (AA-1111, S295 security audit finding SA-85).

The S295 audit could not read IAM (the subagent hook blocks `aws iam`), so "which IAM users can sign in to the console
without a second factor" stayed unchecked. This tool answers it for one account, read only:

    PY=/home/nghiep/projects/AA-Ecosys/apps/AA-CIS-App/.venv/bin/python
    $PY tools/identity/iam_user_mfa_check.py                         # acc2 (profile aa365-sso or AA_AWS_PROFILE), masked user names
    $PY tools/identity/iam_user_mfa_check.py --json                  # the same rows as one JSON document
    $PY tools/identity/iam_user_mfa_check.py --profile aa-mgmt --expect-account ''   # another account, no ID check
    $PY tools/identity/iam_user_mfa_check.py --show-names            # real user names (local terminal only)

Calls (all read only, no credential report is generated): sts GetCallerIdentity, iam ListUsers, and per user
GetLoginProfile (NoSuchEntity = no console password), ListMFADevices and ListAccessKeys (status only; key ids are never
printed), then GetAccountSummary for the root user (audit §6 item 2). The account is refused unless it is
``--expect-account`` (default: the acc2 ID the identity tools already use).

One row per user: a masked label (``user-<6 hex>`` of a SHA-256 of the name, stable between runs) unless
``--show-names``, ``console_login``, ``mfa_devices``, ``active_access_keys`` and the verdict:
  FLAG  console password and no MFA device: the SA-85 finding; fix it the same day (runbook
        docs/runbooks/iam-user-mfa.md: enrol a device or delete the login profile);
  ok    no console password, or a console password with at least one MFA device.
Active access keys are listed for the access review (SA-34, long-lived keys), not flagged here.

Root user line: ``root access keys present`` is a FLAG (delete them, runbook); ``root MFA off`` is printed as
``review``, not a flag: a member account under the organization's centralized root access has no root password, so it
has no root MFA either (expected); a standalone account with root MFA off is a finding for the runbook.

Output never holds an account ID, an ARN or an access key id, so a run's table can go into a public session log as is
(names masked). Exit codes: 0 no flag, 1 at least one FLAG (a user or root access keys), 2 usage, account or AWS
error.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
from dataclasses import asdict, dataclass
from typing import Any, Iterable

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from workforce_bootstrap import DEFAULT_ACCOUNT, DEFAULT_PROFILE, DEFAULT_REGION  # noqa: E402 - same directory

FLAG, OK = "FLAG", "ok"


class CheckError(Exception):
    """Usage, account or AWS error: exit code 2."""


@dataclass
class UserRow:
    user: str
    console_login: bool
    mfa_devices: int
    active_access_keys: int
    verdict: str


def mask(name: str) -> str:
    return "user-" + hashlib.sha256(name.encode("utf-8")).hexdigest()[:6]


def _error_code(exc: Exception) -> str:
    response = getattr(exc, "response", None) or {}
    return str(response.get("Error", {}).get("Code", ""))


def has_console_login(iam: Any, user_name: str) -> bool:
    try:
        iam.get_login_profile(UserName=user_name)
    except Exception as exc:  # botocore ClientError; NoSuchEntity = no console password
        if _error_code(exc) == "NoSuchEntity":
            return False
        raise
    return True


def user_names(iam: Any) -> Iterable[str]:
    for page in iam.get_paginator("list_users").paginate():
        for user in page.get("Users", []):
            yield user["UserName"]


def check_user(iam: Any, user_name: str, show_names: bool) -> UserRow:
    login = has_console_login(iam, user_name)
    mfa = len(iam.list_mfa_devices(UserName=user_name).get("MFADevices", []))
    keys = iam.list_access_keys(UserName=user_name).get("AccessKeyMetadata", [])
    active = sum(1 for k in keys if k.get("Status") == "Active")
    return UserRow(user=user_name if show_names else mask(user_name), console_login=login, mfa_devices=mfa,
                   active_access_keys=active, verdict=FLAG if login and mfa == 0 else OK)


def check(iam: Any, show_names: bool = False) -> list[UserRow]:
    return [check_user(iam, name, show_names) for name in sorted(user_names(iam))]


def root_summary(iam: Any) -> dict[str, bool]:
    """The root user from GetAccountSummary: MFA on, access keys present (both 0/1 in the summary map)."""
    summary = iam.get_account_summary().get("SummaryMap", {})
    return {"root_mfa": bool(summary.get("AccountMFAEnabled")),
            "root_access_keys": bool(summary.get("AccountAccessKeysPresent"))}


def root_line(root: dict[str, bool]) -> str:
    keys = "FLAG root access keys present" if root["root_access_keys"] else "ok no root access keys"
    mfa = "ok root MFA on" if root["root_mfa"] else "review root MFA off (expected only under centralized root access)"
    return f"Root user: {keys}; {mfa}."


def render(rows: list[UserRow], root: dict[str, bool]) -> str:
    lines = ["| User | Console password | MFA devices | Active access keys | Verdict |", "|---|---|---|---|---|"]
    for r in rows:
        lines.append(f"| {r.user} | {'yes' if r.console_login else 'no'} | {r.mfa_devices} | "
                     f"{r.active_access_keys} | {r.verdict} |")
    flagged = sum(1 for r in rows if r.verdict == FLAG)
    lines.append("")
    lines.append(f"{len(rows)} IAM user(s), {flagged} with a console password and no MFA device.")
    lines.append(root_line(root))
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="IAM users with a console password and no MFA device (read only).")
    p.add_argument("--profile", default=DEFAULT_PROFILE)
    p.add_argument("--region", default=DEFAULT_REGION)
    p.add_argument("--expect-account", default=DEFAULT_ACCOUNT,
                   help="refuse other accounts (default: acc2); '' turns the check off")
    p.add_argument("--show-names", action="store_true", help="print real user names (never paste into a public log)")
    p.add_argument("--json", action="store_true", help="one JSON document instead of the table")
    return p


def _session_clients(args: argparse.Namespace) -> tuple[Any, str]:
    import boto3  # imported here so the pure helpers and tests need no AWS setup

    import aws_session  # noqa: PLC0415 - AA-1425: no MFA prompt without a terminal
    session = aws_session.session(boto3, args.profile, args.region)
    account = session.client("sts").get_caller_identity()["Account"]
    return session.client("iam"), account


def main(argv: list[str] | None = None, iam: Any = None, account: str | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        if iam is None:
            iam, account = _session_clients(args)
        if args.expect_account and account != args.expect_account:
            raise CheckError("refused: the credentials are not for the expected account (--expect-account)")
        rows = check(iam, show_names=args.show_names)
        root = root_summary(iam)
    except CheckError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    except Exception as exc:  # AWS or credential error: one line, no traceback, no ARN
        print(f"error: {type(exc).__name__}: {_error_code(exc) or 'see the AWS CLI for details'}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps({"users": [asdict(r) for r in rows], "root": root,
                          "flagged": sum(1 for r in rows if r.verdict == FLAG)}, indent=2))
    else:
        print(render(rows, root))
    return 1 if root["root_access_keys"] or any(r.verdict == FLAG for r in rows) else 0


if __name__ == "__main__":
    sys.exit(main())
