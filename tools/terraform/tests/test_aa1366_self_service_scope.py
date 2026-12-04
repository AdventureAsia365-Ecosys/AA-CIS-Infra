"""AA-1366 (root ADR 0006d): offline guards for the self-service scope of the WORKFORCE staff clients.

Only cis-admin and booking-staff may hand out aws.cognito.signin.user.admin, which their Security page asks for on a
step-up sign-in (change password, enrol / replace / remove an authenticator app with the person's own token). Every
other WORKFORCE client and every EXTERNAL client stays on openid email profile, and the CIS task role keeps its explicit
Deny on the admin equivalents.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1366_self_service_scope.py
"""
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
IDENTITY = (AA365 / "identity.tf").read_text(encoding="utf-8")
IDENTITY_IAM = (AA365 / "identity_iam.tf").read_text(encoding="utf-8")
SCOPE = "aws.cognito.signin.user.admin"


def _resource(text: str, kind: str, name: str) -> str:
    m = re.search(rf'^resource "{kind}" "{name}" \{{', text, re.M)
    assert m, f"{kind}.{name} not found"
    body = text[m.end():]
    end = re.search(r"^\}", body, re.M)
    return body[: end.start()]


def _code(text: str) -> str:
    return "\n".join(line.split("#", 1)[0] for line in text.splitlines())


def _workforce_clients() -> dict[str, str]:
    start = IDENTITY.index("id_workforce_clients = {")
    block = IDENTITY[start : IDENTITY.index("\n  }\n", start)]
    return {m.group(1): m.group(2) for m in re.finditer(r'"([a-z0-9-]+)" = \{(.*?)\n    \}', block, re.S)}


def test_every_workforce_client_states_self_service():
    clients = _workforce_clients()
    assert {"cis-admin", "booking-staff", "breakglass", "crm-staff", "academy-web"} <= set(clients)
    for name, body in clients.items():
        assert re.search(r"self_service = (true|false)", body), name


def test_only_the_two_staff_apps_hold_self_service():
    on = {name for name, body in _workforce_clients().items() if "self_service = true" in body}
    assert on == {"cis-admin", "booking-staff"}


def test_workforce_scope_follows_the_flag_and_is_guarded():
    client = _code(_resource(IDENTITY, "aws_cognito_user_pool_client", "workforce"))
    line = next(x for x in client.splitlines() if "allowed_oauth_scopes" in x)
    assert "each.value.self_service ?" in line
    assert line.count(SCOPE) == 1
    assert ': ["openid", "email", "profile"]' in line
    assert 'contains(["cis-admin", "booking-staff"], each.key)' in client


def test_external_clients_never_get_the_scope():
    external = _code(_resource(IDENTITY, "aws_cognito_user_pool_client", "external"))
    assert SCOPE not in external
    assert 'allowed_oauth_scopes                 = ["openid", "email", "profile"]' in external


def test_cis_task_role_keeps_the_takeover_deny():
    """AdminSetUserPassword stays denied on both pools. AA-1373 (root ADR 0006e): AdminSetUserMFAPreference is allowed on
    WORKFORCE for the Staff page's Reset sign-in and stays denied on EXTERNAL (test_aa1373_staff_sign_in_reset.py)."""
    code = _code(IDENTITY_IAM)
    assert 'sid    = "DenyStaffTakeoverActions"' in code
    for action in ("AdminSetUserPassword", "AdminSetUserMFAPreference"):
        assert f'"cognito-idp:{action}"' in code, action


def test_password_rules_read_is_a_managed_workforce_only_describe():
    """S304 follow-up: the CIS API reads the WORKFORCE pool's password rules (DescribeUserPool) for the Security page.
    One action, the WORKFORCE pool only, in a customer managed policy (AA-1374: never the inline budget), attached to
    the CIS task role; nothing else of the pool can be read or written through it."""
    code = _code(IDENTITY_IAM)
    doc = re.search(r'data "aws_iam_policy_document" "cis_workforce_pool_read" \{(.*?)\n\}', code, re.S)
    assert doc, "policy document not found"
    body = doc.group(1)
    assert body.count("statement {") == 1
    assert 'actions   = ["cognito-idp:DescribeUserPool"]' in body
    assert "resources = [aws_cognito_user_pool.workforce.arn]" in body
    assert 'effect    = "Allow"' in body and "external" not in body and "partner" not in body
    assert code.count('"cognito-idp:DescribeUserPool"') == 1, "granted in one place only"
    assert 'resource "aws_iam_role_policy" "cis_ecs_task_workforce_pool_read"' not in code, "never inline"
    pol = _resource(IDENTITY_IAM, "aws_iam_policy", "cis_ecs_task_workforce_pool_read")
    assert 'name        = "aa-cis-${var.environment}-ecs-workforce-pool-read"' in pol
    assert "Local MFA apply only." in pol and re.search(r'Component\s*=\s*"security"', pol)
    att = _resource(IDENTITY_IAM, "aws_iam_role_policy_attachment", "cis_ecs_task_workforce_pool_read")
    assert "role       = module.ecs.task_role_name" in att
    assert "policy_arn = aws_iam_policy.cis_ecs_task_workforce_pool_read.arn" in att
    # The client secret read stays out of every CIS grant.
    assert "DescribeUserPoolClient" not in code
