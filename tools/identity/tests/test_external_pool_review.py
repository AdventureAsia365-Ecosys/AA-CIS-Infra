"""Tests for tools/identity/external_pool_review.py (AA-1275): the read-only review of the EXTERNAL pool before and
after self sign-up is closed. botocore Stubber, no AWS; invented addresses only. Every call the tool makes is stubbed,
so a write (or any call not listed) fails the test."""

from __future__ import annotations

import datetime as dt
import json

import pytest
from botocore.stub import Stubber

import external_pool_review as er
from conftest import POOL, make_client
from workforce_bootstrap import Output

WHEN = dt.datetime(2026, 10, 3, 8, 0, tzinfo=dt.timezone.utc)


class Capture:
    def __init__(self) -> None:
        self.lines: list[str] = []

    def __call__(self, s: str) -> None:
        self.lines.append(s)

    def text(self) -> str:
        return "\n".join(self.lines)


@pytest.fixture
def out():
    cap = Capture()
    return Output(out=cap, err=cap), cap


@pytest.fixture
def idp():
    client = make_client("cognito-idp")
    stub = Stubber(client)
    stub.activate()
    yield client, stub
    stub.assert_no_pending_responses()
    stub.deactivate()


def _user(username: str, email: str, status: str = "CONFIRMED", enabled: bool = True) -> dict:
    return {"Username": username, "Enabled": enabled, "UserStatus": status, "UserCreateDate": WHEN,
            "Attributes": [{"Name": "email", "Value": email}]}


USERS = [
    _user("1a2b3c4d-0000-4000-8000-000000000001", f"zz-traveller@{er.E2E_MAIL_DOMAIN}"),
    _user("1a2b3c4d-0000-4000-8000-000000000002", f"zz-traveller-2@{er.E2E_MAIL_DOMAIN}", "UNCONFIRMED"),
    _user("1a2b3c4d-0000-4000-8000-000000000003", "someone.invented@gmail.com", enabled=False),
    _user("1a2b3c4d-0000-4000-8000-000000000004", "zz-crm@example.org", "FORCE_CHANGE_PASSWORD"),
    _user("Google_1234567890123", "zz-fed@adventure.asia", "EXTERNAL_PROVIDER"),
]


def _stub_pool(stub, *, admin_only: bool, clients: list[str], users: list[dict] = USERS) -> None:
    stub.add_response("list_user_pools", {"UserPools": [{"Id": "us-west-1_OTHER", "Name": "aa-workforce-dev"}],
                                          "NextToken": "p2"}, {"MaxResults": 60})
    stub.add_response("list_user_pools", {"UserPools": [{"Id": POOL, "Name": "aa-external-dev"}]},
                      {"MaxResults": 60, "NextToken": "p2"})
    stub.add_response("describe_user_pool", {"UserPool": {
        "Id": POOL, "Name": "aa-external-dev", "MfaConfiguration": "OFF", "DeletionProtection": "ACTIVE",
        "EstimatedNumberOfUsers": len(users), "LambdaConfig": {"PreSignUp": "arn:aws:lambda:us-west-1:1:function:x"},
        "AdminCreateUserConfig": {"AllowAdminCreateUserOnly": admin_only}}}, {"UserPoolId": POOL})
    stub.add_response("list_user_pool_clients", {"UserPoolClients": [
        {"ClientId": f"client{i:021d}", "UserPoolId": POOL, "ClientName": n} for i, n in enumerate(clients)]},
        {"UserPoolId": POOL, "MaxResults": 60})
    stub.add_response("list_users", {"Users": users[:3], "PaginationToken": "u2"},
                      {"UserPoolId": POOL, "AttributesToGet": ["email"]})
    stub.add_response("list_users", {"Users": users[3:]},
                      {"UserPoolId": POOL, "AttributesToGet": ["email"], "PaginationToken": "u2"})
    stub.add_response("list_identity_providers", {"Providers": []}, {"UserPoolId": POOL, "MaxResults": 60})


def test_email_classes():
    assert er.email_class(f"a@{er.E2E_MAIL_DOMAIN}") == "e2e_mailbox"
    assert er.email_class("A@Adventure.Asia") == "staff_domain"
    assert er.email_class("a@lumiguides.it.com") == "platform_domain"
    assert er.email_class("a@GMAIL.com") == "public_webmail"
    assert er.email_class("a@example.org") == "other"
    assert er.email_class("") == "none"


def test_verdict():
    assert er.verdict(True, []) == "closed"
    assert er.verdict(True, ["aa-external-dev-tripplanner"]) == "admin_only"
    assert er.verdict(False, []) == "open"


def test_dry_run_before_the_apply_reports_open_and_counts_only(idp, out):
    client, stub = idp
    o, cap = out
    _stub_pool(stub, admin_only=False, clients=["aa-external-dev-booking-customer", "aa-external-dev-tripplanner"])
    assert er.main(["--json"], out=o, idp=client) == 0
    report = json.loads(cap.lines[-1])
    assert report["sign_up"] == "open"
    assert report["pool"]["allow_admin_create_user_only"] is False
    assert report["clients"] == ["aa-external-dev-booking-customer", "aa-external-dev-tripplanner"]
    users = report["users"]
    assert users["total"] == 5
    assert users["by_status"] == {"CONFIRMED": 2, "EXTERNAL_PROVIDER": 1, "FORCE_CHANGE_PASSWORD": 1, "UNCONFIRMED": 1}
    assert users["by_enabled"] == {"false": 1, "true": 4}
    assert users["by_email_class"] == {"e2e_mailbox": 2, "other": 1, "public_webmail": 1, "staff_domain": 1}
    assert users["by_creation_path"] == {"admin_created_never_signed_in": 1, "confirmed_self_or_admin": 2,
                                         "federated": 1, "self_sign_up_unconfirmed": 1}
    assert users["by_created_month"] == {"2026-10": 5}


def test_nothing_personal_is_printed(idp, out):
    client, stub = idp
    o, cap = out
    _stub_pool(stub, admin_only=False, clients=["aa-external-dev-tripplanner"])
    assert er.main([], out=o, idp=client) == 0
    text = cap.text()
    assert "sign-up: open" in text
    for user in USERS:
        assert user["Username"] not in text
        assert user["Attributes"][0]["Value"] not in text
        assert user["Attributes"][0]["Value"].split("@")[0] not in text


def test_expect_closed_after_the_apply(idp, out):
    client, stub = idp
    o, cap = out
    _stub_pool(stub, admin_only=True, clients=[])
    assert er.main(["--expect-closed"], out=o, idp=client) == 0
    assert "sign-up: closed" in cap.text()
    assert "app clients (0): -" in cap.text()


def test_expect_closed_fails_while_a_client_is_left(idp, out):
    client, stub = idp
    o, cap = out
    _stub_pool(stub, admin_only=True, clients=["aa-external-dev-tripplanner"])
    assert er.main(["--expect-closed"], out=o, idp=client) == 1
    assert "NOT CLOSED: sign-up is admin_only" in cap.text()


def test_a_missing_pool_is_an_error_without_further_calls(idp, out):
    client, stub = idp
    o, cap = out
    stub.add_response("list_user_pools", {"UserPools": []}, {"MaxResults": 60})
    assert er.main([], out=o, idp=client) == 1
    assert "no user pool named aa-external-dev" in cap.text()


def test_the_tool_only_reads():
    """Every Cognito call in the module is a Describe / List: no Admin*, Delete*, Update*, SignUp."""
    import inspect
    import re

    calls = set(re.findall(r"idp\.([a-z_]+)\(", inspect.getsource(er)))
    assert calls == {"list_user_pools", "describe_user_pool", "list_user_pool_clients", "list_identity_providers",
                     "list_users"}
