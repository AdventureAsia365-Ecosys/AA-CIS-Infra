"""AA-1399 (S311): offline guards for Cognito session management on the partner pool.

The S311 live test found that a browser holding the managed-login session cookie signed in again after an
authenticator reset, silently and with a FRESH auth_time, so the CRM's auth_time check could not tell it from a real
sign-in. The fix lives in identity_partner.tf:

1. Session tracking is ENABLED on the partner pool (the global sign-out of a reset then ends every SSO session too).
2. Every partner-pool client has an SSO session configuration, and partner-web reuses an SSO session for 0 minutes
   (every authorize asks for the password and the authenticator), after tracking is on (Cognito refuses it before).
3. The pool-config alert pages when anyone but Terraform changes either session configuration.
4. The apply role's Cloud Control grant is exactly the six Cloud Control verbs, in the region, with no PassRole.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1399_partner_sso_sessions.py
"""
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
PARTNER = (AA365 / "identity_partner.tf").read_text(encoding="utf-8")
SEC = (AA365 / "cicd_sec.tf").read_text(encoding="utf-8")


def _code(text: str) -> str:
    return "\n".join(line.split("#", 1)[0] for line in text.splitlines())


def _block(text: str, header: str) -> str:
    m = re.search(rf"^{re.escape(header)} \{{", text, re.M)
    assert m, f"{header} not found"
    body = text[m.end():]
    end = re.search(r"^\}", body, re.M)
    return _code(body[: end.start()])


def test_session_tracking_is_on_for_the_partner_pool():
    body = _block(PARTNER, 'resource "aws_cloudcontrolapi_resource" "partner_session_tracking"')
    assert 'type_name = "AWS::Cognito::UserPoolSessionConfigurationAttachment"' in body
    assert re.search(r"UserPoolId\s*=\s*aws_cognito_user_pool\.partner\.id", body)
    assert re.search(r'UserSessionTracking\s*=\s*"ENABLED"', body)
    assert re.search(r"MaxPerUser\s*=\s*local\.idpartner_token_sessions_per_user", body)
    cap = re.search(r"^\s*idpartner_token_sessions_per_user\s*=\s*(\d+)", _code(PARTNER), re.M)
    assert cap and 1 <= int(cap.group(1)) <= 100  # Cognito's accepted range


def test_every_partner_client_has_a_session_config_and_partner_web_never_reuses_sso():
    body = _block(PARTNER, 'resource "aws_cloudcontrolapi_resource" "partner_client_session"')
    assert "for_each  = aws_cognito_user_pool_client.partner" in body
    assert 'type_name = "AWS::Cognito::UserPoolClientSessionConfigurationAttachment"' in body
    assert re.search(r"ClientId\s*=\s*each\.value\.id", body)
    assert re.search(r"MaxValidityMinutes\s*=\s*local\.idpartner_clients\[each\.key\]\.sso_reuse_minutes", body)
    assert re.search(r"depends_on\s*=\s*\[aws_cloudcontrolapi_resource\.partner_session_tracking\]", body)
    clients = re.search(r"idpartner_clients = \{(.*?)\n  \}", _code(PARTNER), re.S)
    assert clients, "idpartner_clients not found"
    entries = re.findall(r'"([a-z-]+)"\s*=\s*\{([^}]*)\}', clients.group(1))
    assert entries, "no partner client"
    for key, fields in entries:
        reuse = re.search(r"sso_reuse_minutes\s*=\s*(\d+)", fields)
        assert reuse, f"{key}: no sso_reuse_minutes"
        if key == "partner-web":
            assert reuse.group(1) == "0", "partner-web must never answer silently from a managed-login session"


def test_a_session_configuration_change_by_anyone_but_terraform_pages():
    rule = _block(PARTNER, 'resource "aws_cloudwatch_event_rule" "identity_partner_pool_config"')
    events = json.loads(re.search(r"eventName = (\[[^\]]*\])", rule).group(1))
    assert {"SetUserPoolSessionConfiguration", "SetUserPoolClientSessionConfiguration"} <= set(events)
    assert "local.idpartner_tf_apply_role_arn" in rule


def test_the_cloud_control_grant_is_narrow():
    m = re.search(r'statement \{\s*sid = "CloudControlCognitoSessionConfig"(.*?)\n  \}\n', SEC, re.S)
    assert m, "CloudControlCognitoSessionConfig not found"
    body = _code(m.group(1))
    actions = re.findall(r'"([a-zA-Z0-9]+:[A-Za-z*]+)"', re.search(r"actions = \[(.*?)\]", body, re.S).group(1))
    assert sorted(actions) == sorted(
        [
            "cloudformation:CreateResource",
            "cloudformation:UpdateResource",
            "cloudformation:DeleteResource",
            "cloudformation:GetResource",
            "cloudformation:GetResourceRequestStatus",
            "cloudformation:ListResources",
        ]
    )
    assert "iam:PassRole" not in body
    assert '"aws:RequestedRegion"' in body and "var.aws_region" in body


def test_the_apply_role_may_read_type_schemas_only():
    m = re.search(r'statement \{\s*sid\s*= "CloudControlTypeSchemaRead"(.*?)\n  \}\n', SEC, re.S)
    assert m, "CloudControlTypeSchemaRead not found"
    body = m.group(1)
    actions = re.search(r"actions\s*= \[(.*?)\]", body, re.S).group(1)
    assert re.findall(r'"([a-zA-Z0-9]+:[A-Za-z*]+)"', actions) == ["cloudformation:DescribeType"]
    assert '"aws:RequestedRegion"' in body
