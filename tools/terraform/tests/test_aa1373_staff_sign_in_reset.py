"""AA-1373 (root ADR 0006e): offline guards for the CIS Staff page's "Reset sign-in" grant.

The CIS task role may call AdminSetUserMFAPreference on the WORKFORCE pool only (an owner turns off another person's
authenticator app); no statement grants it on the EXTERNAL pool, AdminSetUserPassword and the other takeover actions stay
denied on both pools, and every WORKFORCE AdminSetUserMFAPreference pages.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1373_staff_sign_in_reset.py
"""
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
IAM = (AA365 / "identity_iam.tf").read_text(encoding="utf-8")
ALERTS = (AA365 / "identity_alerts.tf").read_text(encoding="utf-8")
SEVERITY = (AA365 / "alert_severity.tf").read_text(encoding="utf-8")
MFA = '"cognito-idp:AdminSetUserMFAPreference"'


def _code(text: str) -> str:
    return "\n".join(line.split("#", 1)[0] for line in text.splitlines())


def _statement(sid: str) -> str:
    m = re.search(rf'sid\s*=\s*"{sid}"(.*?)\n  \}}', _code(IAM), re.S)
    assert m, f"{sid} not found"
    return m.group(1)


def _resource(text: str, kind: str, name: str) -> str:
    m = re.search(rf'^resource "{kind}" "{name}" \{{', text, re.M)
    assert m, f"{kind}.{name} not found"
    body = text[m.end():]
    return body[: re.search(r"^\}", body, re.M).start()]


def test_mfa_preference_is_allowed_on_workforce_only():
    # S303: in the WORKFORCE directory statement (the role's inline policies are near the IAM size limit)
    allow = _statement("WorkforceDirectoryWrite")
    assert 'effect = "Allow"' in allow and MFA in allow
    assert "resources = [aws_cognito_user_pool.workforce.arn]" in allow
    assert "external" not in allow
    # exactly one statement of this file names it, and it is that WORKFORCE Allow
    assert _code(IAM).count(MFA) == 1


def test_no_statement_grants_the_mfa_preference_on_external():
    for m in re.finditer(r'statement \{(.*?)\n  \}', _code(IAM), re.S):
        body = m.group(1)
        if MFA in body:
            assert "external" not in body


def test_the_takeover_deny_keeps_every_other_action_on_both_pools():
    deny = _statement("DenyStaffTakeoverActions")
    for action in ("AdminSetUserPassword", "AdminUpdateUserAttributes", "AdminLinkProviderForUser",
                   "AdminInitiateAuth", "AdminRespondToAuthChallenge", "AdminDeleteUser"):
        assert f'"cognito-idp:{action}"' in deny, action
    assert MFA not in deny   # an explicit Deny on WORKFORCE would override the Allow
    assert "aws_cognito_user_pool.workforce.arn" in deny and "aws_cognito_user_pool.external.arn" in deny
    assert "AdminSetUserPassword" not in _statement("WorkforceDirectoryWrite")


def test_every_workforce_mfa_preference_call_pages():
    rule = _resource(ALERTS, "aws_cloudwatch_event_rule", "identity_workforce_mfa_preference")
    assert 'eventName         = ["AdminSetUserMFAPreference"]' in rule
    assert "userPoolId = [aws_cognito_user_pool.workforce.id]" in rule
    assert "errorCode" not in rule   # denied attempts page too
    assert "local.alert_tags.page_locked" in rule and "local.runbook_suffix.incident" in rule
    assert 'name        = "${local.id_prefix}-workforce-mfa-preference"' in rule
    target = _resource(ALERTS, "aws_cloudwatch_event_target", "identity_workforce_mfa_preference")
    assert "arn       = aws_sns_topic.alerts.arn" in target
    start = SEVERITY.index("page_event_targets = merge(")
    assert "identity_workforce_mfa_preference " in SEVERITY[start : SEVERITY.index("\n  )\n", start)]
