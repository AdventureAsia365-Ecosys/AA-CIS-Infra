#!/usr/bin/env python3
"""Read-only review of the EXTERNAL Cognito pool: is self sign-up closed, and who is in it (AA-1275).

The EXTERNAL pool (aa-external-<env>, accounts/aa365/identity.tf) once served travellers (TripPlanner sign-in, retired
by AA-TripPlanner-Web AA-1115) and the B2C customer app (retired by AA-1046); tenant people moved to the PARTNER pool
(AA-939). AA-1275 makes it admin-create only and removes its two traveller clients. This tool is the DRY RUN before
that apply and the read-back after it. It changes nothing: every call is a Describe / List.

Run by the orchestrating agent or the tech lead with the admin profile (aa365-sso by default, AA_AWS_PROFILE overrides
it). Not run by CI, not deployed. Standard library and boto3 only.

    PY=/home/nghiep/projects/AA-Ecosys/apps/AA-CIS-App/.venv/bin/python
    $PY tools/identity/external_pool_review.py                   # the review, text
    $PY tools/identity/external_pool_review.py --json            # the same as one JSON document on stdout
    $PY tools/identity/external_pool_review.py --expect-closed   # exit 1 unless sign-up is closed (after the apply)

What it prints, counts only:
  - the pool: AllowAdminCreateUserOnly (False = the public SignUp API is open at pool level), MFA, deletion protection,
    whether a pre sign-up trigger is set, Cognito's estimated user count
  - the app clients by NAME (a public client id is all SignUp needs; names are not personal) and the identity providers
  - the users (ListUsers, paginated; the only attribute read is email, kept in memory to sort it into a class):
      by status, by enabled, by creation path, by e-mail class, by creation month
    Creation path is read from the status, the only trace Cognito keeps: EXTERNAL_PROVIDER = federated sign-in;
    UNCONFIRMED = a self sign-up that never confirmed its code; FORCE_CHANGE_PASSWORD / RESET_REQUIRED = admin created,
    never signed in; CONFIRMED = signed in at least once (self sign-up or admin create, Cognito does not tell them apart).
    E-mail class: e2e_mailbox (the Dev E2E mailbox domain), staff_domain, platform_domain, public_webmail (gmail.com,
    outlook.com, ...), other. No address, username, sub or name is ever printed: each one read is registered with the
    output redactor, errors included.
  - a verdict: sign-up is "closed" when AllowAdminCreateUserOnly is true AND no client is left (no SignUp target),
    "admin_only" when the pool flag is true but clients remain, "open" otherwise.

Exit codes: 0 done (with --expect-closed: the verdict is closed), 1 --expect-closed and the verdict is not closed, or an
AWS error, 2 usage or wrong account.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import sys
from collections import Counter
from typing import Any

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from workforce_bootstrap import (  # noqa: E402 - same directory; shares the Dev facts and the redactor
    DEFAULT_ACCOUNT,
    DEFAULT_ENV,
    DEFAULT_PROFILE,
    DEFAULT_REGION,
    STAFF_EMAIL_DOMAIN,
    Output,
    ToolError,
)

E2E_MAIL_DOMAIN = "e2e-mail.lumiguides.it.com"
PLATFORM_DOMAIN = "lumiguides.it.com"
PUBLIC_WEBMAIL = frozenset({
    "gmail.com", "googlemail.com", "yahoo.com", "outlook.com", "hotmail.com", "live.com", "icloud.com", "me.com",
    "proton.me", "protonmail.com", "aol.com", "gmx.com", "yandex.com", "zoho.com",
})
CREATION_PATH = {
    "EXTERNAL_PROVIDER": "federated",
    "UNCONFIRMED": "self_sign_up_unconfirmed",
    "FORCE_CHANGE_PASSWORD": "admin_created_never_signed_in",
    "RESET_REQUIRED": "admin_created_never_signed_in",
    "CONFIRMED": "confirmed_self_or_admin",
}


class WrongAccount(ToolError):
    exit_code = 2


def email_class(email: str) -> str:
    domain = email.strip().lower().rpartition("@")[2]
    if not domain:
        return "none"
    if domain == E2E_MAIL_DOMAIN:
        return "e2e_mailbox"
    if domain == STAFF_EMAIL_DOMAIN:
        return "staff_domain"
    if domain == PLATFORM_DOMAIN or domain.endswith("." + PLATFORM_DOMAIN):
        return "platform_domain"
    if domain in PUBLIC_WEBMAIL:
        return "public_webmail"
    return "other"


def _email_of(user: dict[str, Any]) -> str:
    for attr in user.get("Attributes", []):
        if attr.get("Name") == "email":
            return str(attr.get("Value", ""))
    return ""


def _month(value: Any) -> str:
    if isinstance(value, dt.datetime):
        return value.strftime("%Y-%m")
    return "unknown"


def find_pool_id(idp: Any, name: str) -> str:
    token: str | None = None
    while True:
        kwargs: dict[str, Any] = {"MaxResults": 60}
        if token:
            kwargs["NextToken"] = token
        page = idp.list_user_pools(**kwargs)
        for pool in page.get("UserPools", []):
            if pool.get("Name") == name:
                return str(pool["Id"])
        token = page.get("NextToken")
        if not token:
            raise ToolError(f"no user pool named {name}")


def _clients(idp: Any, pool_id: str) -> list[str]:
    names: list[str] = []
    token: str | None = None
    while True:
        kwargs: dict[str, Any] = {"UserPoolId": pool_id, "MaxResults": 60}
        if token:
            kwargs["NextToken"] = token
        page = idp.list_user_pool_clients(**kwargs)
        names.extend(str(c.get("ClientName", "")) for c in page.get("UserPoolClients", []))
        token = page.get("NextToken")
        if not token:
            return sorted(names)


def _providers(idp: Any, pool_id: str) -> list[str]:
    names: list[str] = []
    token: str | None = None
    while True:
        kwargs: dict[str, Any] = {"UserPoolId": pool_id, "MaxResults": 60}
        if token:
            kwargs["NextToken"] = token
        page = idp.list_identity_providers(**kwargs)
        names.extend(str(p.get("ProviderName", "")) for p in page.get("Providers", []))
        token = page.get("NextToken")
        if not token:
            return sorted(names)


def _users(idp: Any, pool_id: str, out: Output) -> list[dict[str, Any]]:
    users: list[dict[str, Any]] = []
    token: str | None = None
    while True:
        kwargs: dict[str, Any] = {"UserPoolId": pool_id, "AttributesToGet": ["email"]}
        if token:
            kwargs["PaginationToken"] = token
        page = idp.list_users(**kwargs)
        for user in page.get("Users", []):
            out.register(user.get("Username"), _email_of(user))
            users.append(user)
        token = page.get("PaginationToken")
        if not token:
            return users


def verdict(admin_only: bool, clients: list[str]) -> str:
    if admin_only and not clients:
        return "closed"
    if admin_only:
        return "admin_only"
    return "open"


def review(idp: Any, pool_id: str, out: Output) -> dict[str, Any]:
    pool = idp.describe_user_pool(UserPoolId=pool_id)["UserPool"]
    admin_only = bool((pool.get("AdminCreateUserConfig") or {}).get("AllowAdminCreateUserOnly"))
    clients = _clients(idp, pool_id)
    users = _users(idp, pool_id, out)
    return {
        "pool": {
            "name": pool.get("Name"),
            "allow_admin_create_user_only": admin_only,
            "mfa": pool.get("MfaConfiguration"),
            "deletion_protection": pool.get("DeletionProtection"),
            "pre_sign_up_trigger": bool((pool.get("LambdaConfig") or {}).get("PreSignUp")),
            "estimated_users": pool.get("EstimatedNumberOfUsers"),
        },
        "clients": clients,
        "identity_providers": _providers(idp, pool_id),
        "users": {
            "total": len(users),
            "by_status": dict(sorted(Counter(str(u.get("UserStatus")) for u in users).items())),
            "by_enabled": dict(sorted(Counter(str(bool(u.get("Enabled"))).lower() for u in users).items())),
            "by_creation_path": dict(sorted(Counter(
                CREATION_PATH.get(str(u.get("UserStatus")), "other") for u in users).items())),
            "by_email_class": dict(sorted(Counter(email_class(_email_of(u)) for u in users).items())),
            "by_created_month": dict(sorted(Counter(_month(u.get("UserCreateDate")) for u in users).items())),
        },
        "sign_up": verdict(admin_only, clients),
    }


def render(report: dict[str, Any], out: Output) -> None:
    pool = report["pool"]
    out.info(f"EXTERNAL pool {pool['name']} (read only, nothing changed)")
    out.info(f"  allow_admin_create_user_only: {str(pool['allow_admin_create_user_only']).lower()}   "
             f"mfa: {pool['mfa']}   deletion_protection: {pool['deletion_protection']}   "
             f"pre_sign_up_trigger: {str(pool['pre_sign_up_trigger']).lower()}   "
             f"estimated_users: {pool['estimated_users']}")
    out.info(f"  app clients ({len(report['clients'])}): {', '.join(report['clients']) or '-'}")
    out.info(f"  identity providers ({len(report['identity_providers'])}): "
             f"{', '.join(report['identity_providers']) or '-'}")
    users = report["users"]
    out.info(f"  users: {users['total']}")
    for key in ("by_status", "by_enabled", "by_creation_path", "by_email_class", "by_created_month"):
        out.info(f"    {key:<17} " + ", ".join(f"{k}={v}" for k, v in users[key].items()))
    out.info(f"  sign-up: {report['sign_up']}")


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="external_pool_review.py", description=__doc__.split("\n")[0])
    p.add_argument("--profile", default=DEFAULT_PROFILE, help="AWS profile ('' = default chain/env)")
    p.add_argument("--region", default=DEFAULT_REGION)
    p.add_argument("--expect-account", default=DEFAULT_ACCOUNT, help="refuse to run in any other account")
    p.add_argument("--pool-name", default=f"aa-external-{DEFAULT_ENV}")
    p.add_argument("--pool-id", default="", help="skip the lookup by name")
    p.add_argument("--json", action="store_true", help="one JSON document on stdout")
    p.add_argument("--expect-closed", action="store_true", help="exit 1 unless the verdict is closed")
    return p


def _idp(args: argparse.Namespace, out: Output) -> Any:
    import boto3  # imported here so the pure helpers and tests need no AWS setup

    import aws_session  # noqa: PLC0415 - AA-1425: no MFA prompt without a terminal
    session = aws_session.session(boto3, args.profile, args.region)
    account = session.client("sts").get_caller_identity()["Account"]
    if args.expect_account and account != args.expect_account:
        raise WrongAccount(f"refused: credentials are for account {account}, expected {args.expect_account}")
    out.warn(f"aws: region {args.region}, read only")
    return session.client("cognito-idp")


def main(argv: list[str] | None = None, out: Output | None = None, idp: Any = None) -> int:
    out = out or Output()
    args = build_parser().parse_args(argv)
    try:
        client = idp if idp is not None else _idp(args, out)
        pool_id = args.pool_id or find_pool_id(client, args.pool_name)
        report = review(client, pool_id, out)
        if args.json:
            out.info(json.dumps(report, indent=2, sort_keys=True))
        else:
            render(report, out)
        if args.expect_closed and report["sign_up"] != "closed":
            out.warn(f"NOT CLOSED: sign-up is {report['sign_up']}")
            return 1
        return 0
    except ToolError as exc:
        out.warn(f"ERROR {exc}")
        return exc.exit_code
    except Exception as exc:  # noqa: BLE001 - no traceback: locals could carry addresses
        out.warn(f"ERROR {type(exc).__name__}: {exc}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
