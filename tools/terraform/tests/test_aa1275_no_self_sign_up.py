"""AA-1275: offline guards that no Cognito pool of this root lets people sign themselves up.

The EXTERNAL pool was the last one with self sign-up (allow_admin_create_user_only = false, the pre sign-up trigger
deciding per traveller client). Its users are gone with the apps that served them: the TripPlanner traveller sign-in
(AA-TripPlanner-Web AA-1115, root ADR 0019 d11: travellers are guests) and the B2C customer app (AA-1046); tenant people
sign in on the PARTNER pool. So every pool is admin-create only, and EXTERNAL keeps no app client (a public client id is
all the SignUp and InitiateAuth APIs need). Bringing a self sign-up back is a decision of its own, not a quiet edit.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1275_no_self_sign_up.py
"""
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
IDENTITY = (AA365 / "identity.tf").read_text(encoding="utf-8")
VARIABLES = (AA365 / "identity_variables.tf").read_text(encoding="utf-8")


def _code(text: str) -> str:
    return "\n".join(line.split("#", 1)[0] for line in text.splitlines())


def _resources(kind: str) -> dict[str, str]:
    found: dict[str, str] = {}
    for path in sorted(AA365.glob("*.tf")):
        text = _code(path.read_text(encoding="utf-8"))
        for m in re.finditer(rf'^resource "{kind}" "([a-z0-9_]+)" \{{', text, re.M):
            body = text[m.end():]
            end = re.search(r"^\}", body, re.M)
            found[m.group(1)] = body[: end.start()]
    return found


def _local(name: str) -> str:
    m = re.search(rf"^  {name} += (.*)$", _code(IDENTITY), re.M)
    assert m, f"local.{name} not found"
    return m.group(1).strip()


def test_every_pool_is_admin_create_only():
    pools = _resources("aws_cognito_user_pool")
    assert {"workforce", "external", "partner", "m2m"} <= set(pools)
    for name, body in pools.items():
        block = re.search(r"admin_create_user_config \{(.*?)\n  \}", body, re.S)
        assert block, f"{name}: admin_create_user_config missing (the provider default allows self sign-up)"
        assert re.search(r"allow_admin_create_user_only = true\s*$", block.group(1).strip()), name


def test_external_pool_has_no_client_and_the_trigger_no_sign_up_client():
    assert _local("id_external_clients") == "{}"
    assert _local("id_traveller_client_names") == "[]"
    assert _local("id_portal_client_names") == "[]"


def test_retired_client_urls_are_gone():
    code = _code(VARIABLES)
    start = code.index('variable "identity_client_urls"')
    block = code[start : code.index('\nvariable "', start + 1)]
    for key in ("booking-customer", "tripplanner", "cis-portal"):
        assert f'"{key}" = {{' not in block, key
