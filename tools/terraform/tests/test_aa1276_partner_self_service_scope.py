"""AA-1276 (root ADR 0006f): offline guards for the self-service scope of the partner pool's CRM web client.

The CRM web's Settings > Your password page lets an agency member change their own password with Cognito
ChangePassword, called by the web server with the access token of a step-up sign-in (prompt=login, auth_time checked)
that alone asks for aws.cognito.signin.user.admin. Only partner-web may hand the scope out; the CRM API task role gains
nothing (no admin password action on the partner pool), and the admin-call alert still covers AdminSetUserPassword.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1276_partner_self_service_scope.py
"""
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
PARTNER = (ROOT / "accounts" / "aa365" / "identity_partner.tf").read_text(encoding="utf-8")
SCOPE = "aws.cognito.signin.user.admin"


def _code(text: str) -> str:
    return "\n".join(line.split("#", 1)[0] for line in text.splitlines())


def _resource(text: str, kind: str, name: str) -> str:
    m = re.search(rf'^resource "{kind}" "{name}" \{{', text, re.M)
    assert m, f"{kind}.{name} not found"
    body = text[m.end():]
    end = re.search(r"^\}", body, re.M)
    return body[: end.start()]


def _clients() -> dict[str, str]:
    start = PARTNER.index("idpartner_clients = {")
    block = PARTNER[start : PARTNER.index("\n  }\n", start)]
    return {m.group(1): m.group(2) for m in re.finditer(r'"([a-z0-9-]+)" = \{(.*?)\}', block)}


def test_every_partner_client_states_self_service_and_only_partner_web_holds_it():
    clients = _clients()
    assert "partner-web" in clients
    for name, body in clients.items():
        assert re.search(r"self_service = (true|false)", body), name
    assert {n for n, b in clients.items() if "self_service = true" in b} == {"partner-web"}


def test_scope_follows_the_flag_and_is_guarded():
    client = _code(_resource(PARTNER, "aws_cognito_user_pool_client", "partner"))
    line = next(x for x in client.splitlines() if "allowed_oauth_scopes" in x)
    assert "each.value.self_service ?" in line
    assert line.count(SCOPE) == 1
    assert ': ["openid", "email", "profile"]' in line
    assert 'each.key == "partner-web"' in client
    # The client stays confidential, code flow only, with revocable rotating refresh tokens.
    for setting in ("generate_secret                      = true", 'allowed_oauth_flows                  = ["code"]',
                    "enable_token_revocation       = true", 'write_attributes = ["name"]'):
        assert setting in client, setting


def test_pool_keeps_mfa_required_and_recovery_by_verified_email_only():
    # AA-1397 (root ADR 0006b amendment A2): recovery moved from admin_only to verified_email; MFA stays required, so
    # the e-mailed code resets the password but never replaces the authenticator.
    pool = _code(_resource(PARTNER, "aws_cognito_user_pool", "partner"))
    assert re.search(r'mfa_configuration\s*=\s*"ON"', pool)
    assert "allow_admin_create_user_only = true" in pool
    recovery = re.search(r"account_recovery_setting\s*\{(.*?)\n  \}", pool, re.S)
    assert recovery, "account_recovery_setting not found"
    assert re.findall(r'name\s*=\s*"([a-z_]+)"', recovery.group(1)) == ["verified_email"]


def test_crm_api_gains_no_password_action_and_the_alert_still_watches_admin_password_calls():
    # Scoped to the CRM API task-role policy and the admin-bypass alert, so another policy in the file cannot make
    # this pass or fail by accident.
    task = _code(_resource(PARTNER, "aws_iam_role_policy", "crm_ecs_task_partner_pool"))
    actions = set(re.findall(r'"cognito-idp:([A-Za-z]+)"', task))
    # AA-1397 (root ADR 0006b amendment A2): + AdminDeleteSoftwareToken (authenticator reset); still no password or
    # MFA-preference call.
    assert actions == {"AdminCreateUser", "ListUsers", "AdminDisableUser", "AdminUserGlobalSignOut", "AdminDeleteUser",
                       "AdminDeleteSoftwareToken"}  # fmt: skip
    assert not any("Password" in a or "MFA" in a for a in actions)
    alert = _code(_resource(PARTNER, "aws_cloudwatch_event_rule", "identity_partner_admin_bypass"))
    for event in ("AdminSetUserPassword", "AdminResetUserPassword", "AdminSetUserMFAPreference"):
        assert f'"{event}"' in alert, event
