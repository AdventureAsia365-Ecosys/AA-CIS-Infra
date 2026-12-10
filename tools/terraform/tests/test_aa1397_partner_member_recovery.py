"""AA-1397 (root ADR 0006b amendment A2): offline guards for agency member account recovery on the partner pool.

1. Account recovery is by verified e-mail only (managed login shows "Forgot your password?"), while MFA stays
   required with TOTP only: the e-mailed code resets the password, never the authenticator. Email MFA stays off
   (Cognito refuses email MFA when verified_email is the only recovery mechanism, and an e-mail code must never be a
   second factor here).
2. The CRM API task role may call AdminDeleteSoftwareToken on the partner pool only, in its own statement (Cognito
   refuses to turn TOTP off with AdminSetUserMFAPreference while the pool requires MFA; deleting the software token
   makes the next sign-in answer MFA_SETUP); it still has no password, attribute, e-mail or MFA-preference write, and
   nothing on another pool.
3. The partner admin-bypass alert pages on every AdminDeleteSoftwareToken and AdminSetUserMFAPreference, the CRM
   API's included (the CRM task-role exception covers AdminCreateUser and AdminDeleteUser only), and its text names
   the audit row to look for.
4. Every forgot-password event (managed login v2, classic hosted UI, API) is copied into a 365-day log group: the
   audit trail of a reset the CRM never sees (managed login only). No pool filter (Cognito documents no pool id on
   managed-login events), so the other pools must keep admin_only recovery for the log to stay partner-only.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1397_partner_member_recovery.py
"""
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
PARTNER = (AA365 / "identity_partner.tf").read_text(encoding="utf-8")
WORKFLOW = (ROOT / ".github" / "workflows" / "tf-plan-guard-test.yml").read_text(encoding="utf-8")


def _resource(kind: str, name: str) -> str:
    m = re.search(rf'^resource "{kind}" "{name}" \{{', PARTNER, re.M)
    assert m, f"{kind}.{name} not found"
    body = PARTNER[m.end():]
    end = re.search(r"^\}", body, re.M)
    return "\n".join(line.split("#", 1)[0] for line in body[: end.start()].splitlines())


def test_recovery_is_verified_email_only_and_mfa_stays_required_totp_only():
    pool = _resource("aws_cognito_user_pool", "partner")
    recovery = re.search(r"account_recovery_setting\s*\{(.*?)\n  \}", pool, re.S)
    assert recovery, "account_recovery_setting not found"
    assert re.findall(r'name\s*=\s*"([a-z_]+)"', recovery.group(1)) == ["verified_email"]
    assert re.search(r'mfa_configuration\s*=\s*"ON"', pool)
    assert re.search(r"software_token_mfa_configuration\s*\{\s*enabled\s*=\s*true", pool)
    assert "email_mfa_configuration" not in pool
    assert "sms_configuration" not in pool
    assert 'auto_verified_attributes = ["email"]' in pool
    assert "allow_admin_create_user_only = true" in pool


def _statements() -> list[dict[str, object]]:
    body = _resource("aws_iam_role_policy", "crm_ecs_task_partner_pool")
    out = []
    for block in re.findall(r"Sid\s*=.*?Resource\s*=\s*[^\n]+", body, re.S):
        sid = re.search(r'Sid\s*=\s*"([^"]+)"', block).group(1)
        actions = json.loads(re.search(r"Action\s*=\s*(\[[^\]]*\])", block).group(1))
        resource = re.search(r"Resource\s*=\s*([^\n]+)", block).group(1).strip()
        effect = re.search(r'Effect\s*=\s*"([^"]+)"', block).group(1)
        out.append({"sid": sid, "actions": actions, "resource": resource, "effect": effect})
    return out


def test_the_crm_role_gets_the_software_token_delete_on_the_partner_pool_only():
    statements = {s["sid"]: s for s in _statements()}
    assert set(statements) == {"PartnerPoolInvitationAllowList", "PartnerPoolAuthenticatorReset"}
    reset = statements["PartnerPoolAuthenticatorReset"]
    assert reset == {
        "sid": "PartnerPoolAuthenticatorReset",
        "actions": ["cognito-idp:AdminDeleteSoftwareToken"],
        "resource": "aws_cognito_user_pool.partner.arn",
        "effect": "Allow",
    }
    every = [a for s in statements.values() for a in s["actions"]]  # type: ignore[union-attr]
    for forbidden in ("Password", "Attribute", "MFAPreference", "InitiateAuth", "RespondToAuthChallenge", "LinkProvider", "*"):
        assert not any(forbidden in a for a in every), forbidden


def test_every_authenticator_call_still_pages_and_names_the_audit_row():
    rule = _resource("aws_cloudwatch_event_rule", "identity_partner_admin_bypass")
    always = json.loads(re.search(r"\{ eventName = (\[[^\]]*\]) \}", rule).group(1))
    assert {"AdminSetUserMFAPreference", "AdminDeleteSoftwareToken"} <= set(always)
    exception = re.search(r'eventName = (\[[^\]]*\])\s*\n\s*userIdentity', rule)
    assert exception
    assert not {"AdminSetUserMFAPreference", "AdminDeleteSoftwareToken"} & set(json.loads(exception.group(1)))
    target = PARTNER[PARTNER.index('resource "aws_cloudwatch_event_target" "identity_partner_admin_bypass"'):]
    assert "member_mfa_reset" in target.split("\n}\n", 1)[0]


def test_this_workflow_runs_when_the_file_changes():
    assert WORKFLOW.count('"accounts/aa365/identity_partner.tf"') >= 2


IDENTITY = (AA365 / "identity.tf").read_text(encoding="utf-8")
M2M = (AA365 / "identity_m2m.tf").read_text(encoding="utf-8")
RETENTION = json.loads((ROOT / "tools" / "terraform" / "backup_retention_stores.json").read_text(encoding="utf-8"))


def test_every_forgot_password_event_lands_in_a_365_day_audit_log():
    rule = _resource("aws_cloudwatch_event_rule", "identity_partner_password_reset")
    assert 'state       = "ENABLED_WITH_ALL_CLOUDTRAIL_MANAGEMENT_EVENTS"' in rule
    assert '"AWS API Call via CloudTrail", "AWS Service Event via CloudTrail"' in rule
    names = set(re.findall(r'"([A-Za-z]+(?:_POST)?)"', rule.split("eventName", 1)[1].split("]", 1)[0]))
    assert {"ForgotPassword", "ConfirmForgotPassword", "forgotPassword_POST"} <= names
    assert "userPoolId" not in rule  # managed-login events carry no documented pool id: a filter would match nothing
    target = _resource("aws_cloudwatch_event_target", "identity_partner_password_reset")
    assert "arn       = aws_cloudwatch_log_group.identity_partner_password_reset.arn" in target
    assert "depends_on = [aws_cloudwatch_log_resource_policy.identity_partner_password_reset]" in target
    assert "sns" not in target  # an audit trail, not a page
    group = _resource("aws_cloudwatch_log_group", "identity_partner_password_reset")
    assert re.search(r"retention_in_days\s*=\s*365", group)
    assert 'idpartner_reset_log_group = "/aws/events/${local.id_prefix}-partner-password-reset"' in PARTNER
    exempt = {e["store"]: e for e in RETENTION["exempt"]}
    assert exempt["/aws/events/aa-identity-dev-partner-password-reset"]["days"] == 365


def test_the_log_policy_admits_only_this_rule():
    m = re.search(r'^data "aws_iam_policy_document" "identity_partner_password_reset_logs" \{', PARTNER, re.M)
    assert m
    body = PARTNER[m.end():PARTNER.index("\n}\n", m.end())]
    assert '["logs:CreateLogStream", "logs:PutLogEvents"]' in body
    assert "values   = [aws_cloudwatch_event_rule.identity_partner_password_reset.arn]" in body
    assert "identity_partner_password_reset.arn}:*" in body


def test_only_the_partner_pool_offers_self_service_recovery():
    for text in (IDENTITY, M2M):
        for block in re.findall(r"account_recovery_setting\s*\{(.*?)\n  \}", text, re.S):
            assert re.findall(r'name\s*=\s*"([a-z_]+)"', block) == ["admin_only"]
