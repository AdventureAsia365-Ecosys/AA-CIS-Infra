from __future__ import annotations

import json
import re
from pathlib import Path

import pytest

import workforce
from conftest import sign_up_event, token_event


def denied(fn, *args, **kwargs):
    with pytest.raises(Exception) as exc:
        fn(*args, **kwargs)
    assert str(exc.value) == "Not authorised for AA staff sign-in"


def admin_create(email="staff@adventure.asia"):
    return sign_up_event("PreSignUp_AdminCreateUser", user_name=email, attrs={"email": email})


# ------------------------------------------------------------------ pre sign-up: directory only
def test_admin_create_user_in_domain_is_allowed():
    event = admin_create()
    event["response"]["autoConfirmUser"] = True  # must be forced back off
    event["response"]["autoVerifyEmail"] = True
    out = workforce.pre_sign_up(event)
    assert out["response"] == {"autoConfirmUser": False, "autoVerifyEmail": False, "autoVerifyPhone": False}


def test_admin_create_user_email_is_case_insensitive():
    workforce.pre_sign_up(admin_create("Staff@Adventure.Asia"))


@pytest.mark.parametrize("email", [
    "x@gmail.com",
    "staff@adventure.asia.evil.com",
    "staff@evil-adventure.asia",
    'a"b@adventure.asia',
    "a\\b@adventure.asia",
    "",
    None,
])
def test_admin_create_outside_domain_or_malformed_is_denied(email):
    attrs = {} if email is None else {"email": email}
    event = sign_up_event("PreSignUp_AdminCreateUser", user_name="u", attrs=attrs)
    denied(workforce.pre_sign_up, event)


@pytest.mark.parametrize("user_name", ["Google_1234567890", "google_1", "Facebook_42", "SignInWithApple_7"])
def test_any_federated_first_sign_in_is_denied(user_name):
    # ADR 0006 (accepted S236): staff sign in with an email code only; no social IdP on WORKFORCE.
    event = sign_up_event("PreSignUp_ExternalProvider", user_name=user_name,
                          attrs={"email": "staff@adventure.asia", "email_verified": "true"})
    denied(workforce.pre_sign_up, event)


@pytest.mark.parametrize("source", ["PreSignUp_SignUp", "Something_Else", None])
def test_self_sign_up_and_unknown_sources_are_denied(source):
    event = sign_up_event(source, user_name="x@adventure.asia", attrs={"email": "x@adventure.asia"})
    denied(workforce.pre_sign_up, event)


def test_missing_domain_config_fails_closed(monkeypatch):
    monkeypatch.setenv("ALLOWED_EMAIL_DOMAIN", "")
    denied(workforce.pre_sign_up, admin_create())


def test_unexpected_event_shape_fails_closed():
    event = admin_create()
    event["request"] = "not-a-dict"
    denied(workforce.pre_sign_up, event)


# ------------------------------------------------------------------ pre token generation
STAFF = {"email": "staff@adventure.asia", "email_verified": "true"}


def test_token_keeps_only_staff_groups_and_adds_email():
    out = workforce.pre_token_generation(token_event(STAFF, ["cis-admin", "rogue", "booking-sales"]))
    details = out["response"]["claimsAndScopeOverrideDetails"]
    assert details["groupOverrideDetails"]["groupsToOverride"] == ["booking-sales", "cis-admin"]
    assert details["accessTokenGeneration"]["claimsToAddOrOverride"] == {"email": "staff@adventure.asia"}


@pytest.mark.parametrize("source", ["TokenGeneration_RefreshTokens", "TokenGeneration_Authentication"])
def test_token_rules_apply_on_refresh_too(source):
    denied(workforce.pre_token_generation, token_event(STAFF, ["rogue"], source=source))


@pytest.mark.parametrize("attrs,groups", [
    (STAFF, []),
    (STAFF, ["tenant-owner"]),
    ({"email": "x@gmail.com", "email_verified": "true"}, ["cis-admin"]),
    ({"email": "staff@adventure.asia", "email_verified": "false"}, ["cis-admin"]),
    ({"email_verified": "true"}, ["cis-admin"]),
])
def test_token_denied(attrs, groups):
    denied(workforce.pre_token_generation, token_event(attrs, groups))


def test_breakglass_token_logs_alarm_line(capsys):
    attrs = {"email": "admin@adventure.asia", "email_verified": "true"}
    workforce.pre_token_generation(token_event(attrs, ["cis-admin", "booking-admin"], client_id="bg"))
    lines = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert {"event": "breakglass_token_issued", "client_id": "bg",
            "trigger": "TokenGeneration_HostedAuth"} in lines


def test_custom_staff_groups_env(monkeypatch):
    monkeypatch.setenv("STAFF_GROUPS", "cis-admin")
    out = workforce.pre_token_generation(token_event(STAFF, ["cis-admin", "booking-sales"]))
    assert out["response"]["claimsAndScopeOverrideDetails"]["groupOverrideDetails"]["groupsToOverride"] == ["cis-admin"]


def test_booking_content_creator_group_kept_by_default():
    # S241 Q4/Q5 (AA-854): every Booking staff role (AA-Booking STAFF_ROLES) has a WORKFORCE group.
    out = workforce.pre_token_generation(token_event(STAFF, ["booking-content_creator", "rogue"]))
    details = out["response"]["claimsAndScopeOverrideDetails"]
    assert details["groupOverrideDetails"]["groupsToOverride"] == ["booking-content_creator"]


def test_default_staff_groups_match_terraform_groups():
    # Guard: the trigger's fallback list and the Terraform groups (identity.tf id_staff_groups) must
    # not drift; Terraform passes the same keys as STAFF_GROUPS, the default is only a fallback.
    tf = (Path(__file__).resolve().parents[2] / "identity.tf").read_text()
    block = re.search(r"id_staff_groups = \{(.*?)\n  \}", tf, re.S).group(1)
    tf_groups = set(re.findall(r'^\s*"([a-z_-]+)"\s*=', block, re.M))
    assert tf_groups == set(workforce.DEFAULT_STAFF_GROUPS.split(","))
    # finance: AA-1035; custom: AA-1155 (a custom role, which one is CIS directory data)
    booking_roles = {"admin", "sales", "contracting", "content_creator", "finance", "custom"}
    assert {g.removeprefix("booking-") for g in tf_groups if g.startswith("booking-")} == booking_roles


def test_r2_staff_groups_are_kept_and_ranked_in_the_cis_band():
    """AA-1035 R2 (root ADR 0019 d3): the six new CIS groups and booking-finance pass the trigger; the CIS groups sit in
    precedence 10-39 below Booking (40+), booking-finance at 75 (between content_creator 70 and the CRM 80)."""
    r2 = ["cis-content_lead", "cis-ai_ops", "cis-customer_success", "cis-finance", "cis-tenant_qa", "cis-support"]
    out = workforce.pre_token_generation(token_event(STAFF, r2 + ["booking-finance", "cis-viewer", "rogue"]))
    kept = out["response"]["claimsAndScopeOverrideDetails"]["groupOverrideDetails"]["groupsToOverride"]
    assert sorted(kept) == sorted(r2 + ["booking-finance"])
    tf = (Path(__file__).resolve().parents[2] / "identity.tf").read_text()
    block = re.search(r"id_staff_groups = \{(.*?)\n  \}", tf, re.S).group(1)
    prec = {g: int(p) for g, p in re.findall(r'^\s*"([a-z_-]+)"\s*=\s*\{\s*precedence\s*=\s*(\d+)', block, re.M)}
    assert all(10 <= prec[g] <= 39 for g in prec if g.startswith("cis-"))
    assert prec["booking-finance"] == 75 and len(set(prec.values())) == len(prec)


# ------------------------------------------------------------------ TEMPORARY E2E test address (AA-816)
E2E = "e2e@e2e-mail.lumiguides.it.com"
E2E_ATTRS = {"email": E2E, "email_verified": "true"}
BOOKING_E2E = "e2e-booking@e2e-mail.lumiguides.it.com"
BOOKING_E2E_ATTRS = {"email": BOOKING_E2E, "email_verified": "true"}


def test_e2e_constant_is_the_one_test_address():
    assert workforce.E2E_TEST_STAFF_EMAIL == E2E
    assert workforce.E2E_TEST_STAFF_GROUPS == ("cis-content",)


def test_e2e_allow_map_is_exactly_the_two_test_addresses():
    # Guard (AA-910): a new entry or a wider group set must be a reviewed change of this test too.
    assert dict(workforce.E2E_TEST_STAFF) == {
        E2E: ("cis-content",),
        BOOKING_E2E: ("booking-admin",),
    }
    # Every key is already normalised (the lookup is on the lower-cased address).
    assert all(k == k.strip().lower() for k in workforce.E2E_TEST_STAFF)


def test_e2e_allow_map_is_read_only():
    with pytest.raises(TypeError):
        workforce.E2E_TEST_STAFF["x@e2e-mail.lumiguides.it.com"] = ("cis-admin",)  # type: ignore[index]


@pytest.mark.parametrize("email", [E2E, "E2E@E2E-Mail.Lumiguides.IT.com"])
def test_e2e_test_address_may_be_admin_created(email):
    out = workforce.pre_sign_up(admin_create(email))
    assert out["response"] == {"autoConfirmUser": False, "autoVerifyEmail": False, "autoVerifyPhone": False}


@pytest.mark.parametrize("email", [
    "e2e2@e2e-mail.lumiguides.it.com",
    "x.e2e@e2e-mail.lumiguides.it.com",
    "e2e@lumiguides.it.com",
    "e2e@e2e-mail.lumiguides.it.com.evil.com",
    "e2e@x.e2e-mail.lumiguides.it.com",
])
def test_other_addresses_near_the_e2e_one_are_still_denied(email):
    denied(workforce.pre_sign_up, admin_create(email))
    denied(workforce.pre_token_generation, token_event({"email": email, "email_verified": "true"}, ["cis-content"]))


def test_e2e_self_sign_up_is_still_denied():
    event = sign_up_event("PreSignUp_SignUp", user_name=E2E, attrs={"email": E2E})
    denied(workforce.pre_sign_up, event)


def test_e2e_missing_domain_config_still_fails_closed(monkeypatch):
    monkeypatch.setenv("ALLOWED_EMAIL_DOMAIN", "")
    denied(workforce.pre_sign_up, admin_create(E2E))
    denied(workforce.pre_token_generation, token_event(E2E_ATTRS, ["cis-content"]))


@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_e2e_content_gets_a_token(source, capsys):
    out = workforce.pre_token_generation(token_event(E2E_ATTRS, ["cis-content", "rogue"], source=source))
    details = out["response"]["claimsAndScopeOverrideDetails"]
    assert details["groupOverrideDetails"]["groupsToOverride"] == ["cis-content"]
    assert details["accessTokenGeneration"]["claimsToAddOrOverride"] == {"email": E2E}
    lines = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert any(line["event"] == "workforce_e2e_test_token_issued" for line in lines)


@pytest.mark.parametrize("groups", [
    ["cis-admin"],
    ["cis-reviewer"],             # AA-1035: the retired alias group is no staff group any more (stripped -> none)
    ["cis-content", "cis-admin"],
    ["cis-content", "booking-sales"],
    ["booking-admin"],
    [],
    ["rogue"],
])
def test_e2e_with_any_other_staff_group_is_denied(groups):
    denied(workforce.pre_token_generation, token_event(E2E_ATTRS, groups))


def test_e2e_leftover_retired_group_is_stripped_not_kept(capsys):
    # AA-1035: cis-reviewer is no longer in STAFF_GROUPS, so a leftover membership is stripped like any non-staff group;
    # the token carries exactly cis-content.
    out = workforce.pre_token_generation(token_event(E2E_ATTRS, ["cis-content", "cis-reviewer"]))
    details = out["response"]["claimsAndScopeOverrideDetails"]
    assert details["groupOverrideDetails"]["groupsToOverride"] == ["cis-content"]


def test_e2e_unverified_email_is_denied():
    denied(workforce.pre_token_generation, token_event({"email": E2E, "email_verified": "false"}, ["cis-content"]))


def test_e2e_token_log_names_the_account(capsys):
    workforce.pre_token_generation(token_event(E2E_ATTRS, ["cis-content"], client_id="cis"))
    lines = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert {"event": "workforce_e2e_test_token_issued", "trigger": "TokenGeneration_HostedAuth",
            "client_id": "cis", "email": E2E} in lines


# ------------------------------------------------------------------ TEMPORARY Booking E2E test address (AA-910)
def test_booking_e2e_constant():
    assert workforce.E2E_BOOKING_TEST_STAFF_EMAIL == BOOKING_E2E
    assert workforce.E2E_BOOKING_TEST_STAFF_GROUPS == ("booking-admin",)


@pytest.mark.parametrize("email", [BOOKING_E2E, "E2E-Booking@E2E-Mail.Lumiguides.IT.com"])
def test_booking_e2e_address_may_be_admin_created(email, capsys):
    out = workforce.pre_sign_up(admin_create(email))
    assert out["response"] == {"autoConfirmUser": False, "autoVerifyEmail": False, "autoVerifyPhone": False}
    lines = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert {"event": "workforce_e2e_test_create_allowed", "email": BOOKING_E2E} in lines


@pytest.mark.parametrize("email", [
    "e2e-booking2@e2e-mail.lumiguides.it.com",
    "e2e-booking@lumiguides.it.com",
    "e2e-booking@e2e-mail.lumiguides.it.com.evil.com",
    "e2e-booking@x.e2e-mail.lumiguides.it.com",
    "e2e-bookings@e2e-mail.lumiguides.it.com",
    "booking@e2e-mail.lumiguides.it.com",
    "e2e-booking-admin@e2e-mail.lumiguides.it.com",
    "e2e-test-crm-atlas-owner@e2e-mail.lumiguides.it.com",  # CRM e2e users are EXTERNAL/partner-pool only
    "e2e-test-studio-viewer@e2e-mail.lumiguides.it.com",  # AA-979 studio invitees are partner-pool only
    # Non-ASCII look-alikes. U+212A KELVIN SIGN lower-cases to ASCII 'k' (the fold that would alias the entry);
    # zero-width space and fullwidth 'k' do not fold but must not match either.
    "e2e-boo\u212aing@e2e-mail.lumiguides.it.com",
    "E2E-BOO\u212aING@E2E-MAIL.LUMIGUIDES.IT.COM",
    "e2e-boo\u200bking@e2e-mail.lumiguides.it.com",
    "e2e-boo\uff4bing@e2e-mail.lumiguides.it.com",
])
def test_other_addresses_near_the_booking_e2e_one_are_still_denied(email, capsys):
    denied(workforce.pre_sign_up, admin_create(email))
    denied(workforce.pre_token_generation, token_event({"email": email, "email_verified": "true"}, ["booking-admin"]))
    events = {json.loads(line)["event"] for line in capsys.readouterr().out.splitlines()}
    assert "workforce_e2e_test_create_allowed" not in events
    assert "workforce_e2e_test_token_issued" not in events


def test_kelvin_sign_really_folds_to_the_booking_address():
    # Keeps the look-alike case above honest: without the ASCII-only lookup this address would match the map.
    kelvin = "e2e-boo\u212aing@e2e-mail.lumiguides.it.com"
    assert kelvin.lower() == BOOKING_E2E  # the fold happens, so the ASCII check must see the raw value
    assert workforce._e2e_groups(kelvin, kelvin.lower()) is None
    assert workforce._e2e_groups(None, BOOKING_E2E) is None
    assert workforce._e2e_groups(BOOKING_E2E, BOOKING_E2E) == ("booking-admin",)


def test_booking_e2e_denied_when_staff_groups_override_drops_booking_admin(monkeypatch, capsys):
    # A STAFF_GROUPS override without booking-admin strips the only group, so the token is refused (never issued
    # with an empty or different group set).
    monkeypatch.setenv("STAFF_GROUPS", "cis-admin,cis-content,booking-sales")
    denied(workforce.pre_token_generation, token_event(BOOKING_E2E_ATTRS, ["booking-admin"]))
    lines = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert any(line["event"] == "workforce_pre_token_denied" for line in lines)
    assert not any(line["event"] == "workforce_e2e_test_token_issued" for line in lines)


def test_booking_e2e_self_sign_up_is_still_denied():
    event = sign_up_event("PreSignUp_SignUp", user_name=BOOKING_E2E, attrs={"email": BOOKING_E2E})
    denied(workforce.pre_sign_up, event)


@pytest.mark.parametrize("user_name", ["Google_1", "Facebook_42"])
def test_booking_e2e_federated_sign_in_is_still_denied(user_name):
    event = sign_up_event("PreSignUp_ExternalProvider", user_name=user_name,
                          attrs={"email": BOOKING_E2E, "email_verified": "true"})
    denied(workforce.pre_sign_up, event)


def test_booking_e2e_missing_domain_config_still_fails_closed(monkeypatch):
    monkeypatch.setenv("ALLOWED_EMAIL_DOMAIN", "")
    denied(workforce.pre_sign_up, admin_create(BOOKING_E2E))
    denied(workforce.pre_token_generation, token_event(BOOKING_E2E_ATTRS, ["booking-admin"]))


@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_booking_e2e_admin_gets_a_token(source, capsys):
    out = workforce.pre_token_generation(
        token_event(BOOKING_E2E_ATTRS, ["booking-admin", "rogue"], source=source, client_id="booking-staff"))
    details = out["response"]["claimsAndScopeOverrideDetails"]
    assert details["groupOverrideDetails"]["groupsToOverride"] == ["booking-admin"]
    assert details["accessTokenGeneration"]["claimsToAddOrOverride"] == {"email": BOOKING_E2E}
    lines = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert {"event": "workforce_e2e_test_token_issued", "trigger": source,
            "client_id": "booking-staff", "email": BOOKING_E2E} in lines


@pytest.mark.parametrize("groups", [
    ["cis-content"],              # the CIS E2E account's set does not transfer
    ["cis-admin"],
    ["booking-admin", "cis-content"],
    ["booking-admin", "booking-sales"],
    ["booking-admin", "crm-platform-admin"],
    ["booking-sales"],
    ["booking-contracting"],
    ["booking-content_creator"],
    ["crm-platform-admin"],
    [],
    ["rogue"],
])
def test_booking_e2e_with_any_other_staff_group_is_denied(groups, capsys):
    denied(workforce.pre_token_generation, token_event(BOOKING_E2E_ATTRS, groups))
    lines = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert any(line["event"] == "workforce_pre_token_denied" for line in lines)
    assert not any(line["event"] == "workforce_e2e_test_token_issued" for line in lines)


def test_booking_e2e_unverified_email_is_denied():
    denied(workforce.pre_token_generation,
           token_event({"email": BOOKING_E2E, "email_verified": "false"}, ["booking-admin"]))


def test_cis_e2e_cannot_borrow_the_booking_group():
    # The map is per address: the CIS E2E account with booking-admin is still refused.
    denied(workforce.pre_token_generation, token_event(E2E_ATTRS, ["booking-admin"]))


def test_booking_e2e_address_is_a_mailbox_recipient():
    # Guard (AA-910): the SES receipt rule (e2e_mailbox.tf) must accept mail for every WORKFORCE E2E address, or
    # Cognito's sign-in code bounces and the E2E sign-in cannot finish.
    tf = (Path(__file__).resolve().parents[2] / "e2e_mailbox.tf").read_text()
    domain = re.search(r'e2e_mail_domain\s*=\s*"([^"$]+)\$\{var\.dns_zone_name\}"', tf).group(1)
    locals_ = dict(re.findall(r'^\s*(e2e_mail_\w*recipient)\s*=\s*"([^"@]+)@\$\{local\.e2e_mail_domain\}"', tf, re.M))
    rule = re.search(r"recipients\s*=\s*concat\(\[([^\]]*)\]", tf).group(1)
    in_rule = {locals_[name] for name in re.findall(r"local\.(e2e_mail_\w*recipient)\b", rule)}
    assert domain == "e2e-mail."
    assert {email.split("@", 1)[0] for email in workforce.E2E_TEST_STAFF} == in_rule
    assert all(email.endswith("@e2e-mail.lumiguides.it.com") for email in workforce.E2E_TEST_STAFF)


# ------------------------------------------------------------------ A10b: Dev-only CIS admin E2E address (AA-816, S252)
CIS_ADMIN_E2E = "e2e-cis-admin@e2e-mail.lumiguides.it.com"
CIS_ADMIN_E2E_ATTRS = {"email": CIS_ADMIN_E2E, "email_verified": "true"}
FLAG = "E2E_DEV_ONLY_STAFF_ENABLED"
CRM_STAFF_E2E = "e2e-crm-staff@e2e-mail.lumiguides.it.com"
CRM_STAFF_E2E_ATTRS = {"email": CRM_STAFF_E2E, "email_verified": "true"}
CIS_CS_E2E = "e2e-cis-cs@e2e-mail.lumiguides.it.com"
CIS_CS_E2E_ATTRS = {"email": CIS_CS_E2E, "email_verified": "true"}
BK_STAFF_E2E = "e2e-booking-staff@e2e-mail.lumiguides.it.com"
BK_MAKER_E2E = "e2e-booking-maker@e2e-mail.lumiguides.it.com"
BK_CHECKER_E2E = "e2e-booking-checker@e2e-mail.lumiguides.it.com"
BK_PRICING_CHECKER_E2E = "e2e-booking-pricing-checker@e2e-mail.lumiguides.it.com"
BK_WRITERS = {BK_STAFF_E2E: ("booking-sales",), BK_MAKER_E2E: ("booking-finance",),
              BK_CHECKER_E2E: ("booking-finance",), BK_PRICING_CHECKER_E2E: ("booking-contracting",)}
CIS_CS_PRICING_GROUPS = ["booking-contracting", "cis-customer_success"]
CIS_CONTENT_LEAD_E2E = "e2e-cis-content-lead@e2e-mail.lumiguides.it.com"
CIS_CONTENT_LEAD_E2E_ATTRS = {"email": CIS_CONTENT_LEAD_E2E, "email_verified": "true"}
CUSTOM_MAKER_E2E = "e2e-custom-maker@e2e-mail.lumiguides.it.com"
CUSTOM_MAKER_E2E_ATTRS = {"email": CUSTOM_MAKER_E2E, "email_verified": "true"}
CUSTOM_GROUPS = ["booking-custom", "cis-custom"]
# A10h (AA-1176, S288): the Dev-only E2E owner (an administrator like the tech lead, never the business owner).
OWNER_E2E = "e2e-owner@e2e-mail.lumiguides.it.com"
OWNER_E2E_ATTRS = {"email": OWNER_E2E, "email_verified": "true"}
OWNER_GROUPS = ["booking-admin", "cis-admin"]
# A10h-2 (AA-1467, S320): the E2E owner's one extra set, CRM platform admin on Dev.
OWNER_CRM_ADMIN_GROUPS = ["booking-admin", "cis-admin", "crm-platform-admin"]
# A10i (AA-1429, S315): the Dev-only CIS Content Team E2E identity (built-in content role).
TEAM_E2E = "e2e-cis-content@e2e-mail.lumiguides.it.com"
TEAM_E2E_ATTRS = {"email": TEAM_E2E, "email_verified": "true"}
# A10j (AA-1110, S326): the Dev-only E2E business owner (cis-admin, no Booking group, never the marker holder).
BUSINESS_OWNER_E2E = "e2e-business-owner@e2e-mail.lumiguides.it.com"
BUSINESS_OWNER_E2E_ATTRS = {"email": BUSINESS_OWNER_E2E, "email_verified": "true"}


@pytest.fixture
def dev_flag_on(monkeypatch):
    monkeypatch.setenv(FLAG, "true")


@pytest.fixture
def a10j_on(dev_flag_on, monkeypatch):
    monkeypatch.setenv(workforce.E2E_BUSINESS_OWNER_FLAG, "true")


def _events(capsys):
    return [json.loads(line) for line in capsys.readouterr().out.splitlines()]


def test_cis_admin_e2e_constants_and_dev_only_map():
    assert workforce.E2E_CIS_ADMIN_TEST_STAFF_EMAIL == CIS_ADMIN_E2E
    assert workforce.E2E_CIS_ADMIN_TEST_STAFF_GROUPS == ("cis-admin",)
    # Guard: the dev-only map is exactly the one address, and the always-on map did not gain it.
    assert dict(workforce.E2E_DEV_ONLY_TEST_STAFF) == {
        CIS_ADMIN_E2E: ("cis-admin",),
        CRM_STAFF_E2E: ("crm-ops", "crm-support"),
        CIS_CS_E2E: ("cis-customer_success",),
        BK_STAFF_E2E: ("booking-sales",),
        BK_MAKER_E2E: ("booking-finance",),
        BK_CHECKER_E2E: ("booking-finance",),
        BK_PRICING_CHECKER_E2E: ("booking-contracting",),
        CIS_CONTENT_LEAD_E2E: ("cis-content_lead",),
        CUSTOM_MAKER_E2E: ("cis-custom", "booking-custom"),
        OWNER_E2E: ("booking-admin", "cis-admin"),
        TEAM_E2E: ("cis-content",),
        BUSINESS_OWNER_E2E: ("cis-admin",),
    }
    assert CIS_ADMIN_E2E not in workforce.E2E_TEST_STAFF
    assert set(workforce.E2E_TEST_STAFF) == {E2E, BOOKING_E2E}
    assert workforce.DEV_ONLY_E2E_FLAG == FLAG and workforce.DEV_ONLY_E2E_ON == "true"


def test_dev_only_map_is_read_only():
    with pytest.raises(TypeError):
        workforce.E2E_DEV_ONLY_TEST_STAFF["x@e2e-mail.lumiguides.it.com"] = ("cis-admin",)  # type: ignore[index]
    with pytest.raises(TypeError):
        workforce.E2E_DEV_ONLY_TEST_STAFF[CIS_ADMIN_E2E] = ("cis-admin", "booking-admin")  # type: ignore[index]


@pytest.mark.parametrize("email", [CIS_ADMIN_E2E, "E2E-CIS-Admin@E2E-Mail.Lumiguides.IT.com"])
def test_cis_admin_e2e_may_be_admin_created_with_the_flag(email, dev_flag_on, capsys):
    out = workforce.pre_sign_up(admin_create(email))
    assert out["response"] == {"autoConfirmUser": False, "autoVerifyEmail": False, "autoVerifyPhone": False}
    assert {"event": "workforce_e2e_test_create_allowed", "email": CIS_ADMIN_E2E} in _events(capsys)


@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_cis_admin_e2e_gets_a_cis_admin_token_with_the_flag(source, dev_flag_on, capsys):
    out = workforce.pre_token_generation(
        token_event(CIS_ADMIN_E2E_ATTRS, ["cis-admin", "rogue"], source=source, client_id="cis"))
    details = out["response"]["claimsAndScopeOverrideDetails"]
    assert details["groupOverrideDetails"]["groupsToOverride"] == ["cis-admin"]
    assert details["accessTokenGeneration"]["claimsToAddOrOverride"] == {"email": CIS_ADMIN_E2E}
    assert {"event": "workforce_e2e_test_token_issued", "trigger": source, "client_id": "cis",
            "email": CIS_ADMIN_E2E} in _events(capsys)


@pytest.mark.parametrize("value", [None, "", "false", "True", "TRUE", " true", "true ", "1", "yes", "on"])
def test_cis_admin_e2e_is_denied_unless_the_flag_is_exactly_true(value, monkeypatch, capsys):
    if value is None:
        monkeypatch.delenv(FLAG, raising=False)
    else:
        monkeypatch.setenv(FLAG, value)
    assert workforce._dev_only_e2e_enabled() is False
    denied(workforce.pre_sign_up, admin_create(CIS_ADMIN_E2E))
    denied(workforce.pre_token_generation, token_event(CIS_ADMIN_E2E_ATTRS, ["cis-admin"]))
    events = {e["event"] for e in _events(capsys)}
    assert "workforce_e2e_test_create_allowed" not in events and "workforce_e2e_test_token_issued" not in events


def test_the_flag_is_read_per_call(monkeypatch):
    monkeypatch.setenv(FLAG, "true")
    assert workforce._e2e_groups(CIS_ADMIN_E2E, CIS_ADMIN_E2E) == ("cis-admin",)
    monkeypatch.setenv(FLAG, "false")
    assert workforce._e2e_groups(CIS_ADMIN_E2E, CIS_ADMIN_E2E) is None


def test_the_flag_does_not_change_the_always_on_entries(monkeypatch):
    for value in ("true", "false"):
        monkeypatch.setenv(FLAG, value)
        assert workforce._e2e_groups(E2E, E2E) == ("cis-content",)
        assert workforce._e2e_groups(BOOKING_E2E, BOOKING_E2E) == ("booking-admin",)


@pytest.mark.parametrize("groups", [
    ["cis-reviewer"],
    ["cis-content"],
    ["cis-admin", "cis-content"],
    ["cis-admin", "booking-admin"],
    ["cis-admin", "booking-sales"],
    ["cis-admin", "crm-platform-admin"],
    ["cis-admin", "crm-ops"],
    ["booking-admin"],
    ["crm-platform-admin"],
    [],
    ["rogue"],
])
def test_cis_admin_e2e_with_any_other_group_set_is_denied(groups, dev_flag_on, capsys):
    denied(workforce.pre_token_generation, token_event(CIS_ADMIN_E2E_ATTRS, groups))
    events = _events(capsys)
    assert any(e["event"] == "workforce_pre_token_denied" for e in events)
    assert not any(e["event"] == "workforce_e2e_test_token_issued" for e in events)


def test_cis_admin_e2e_denied_when_staff_groups_override_drops_cis_admin(dev_flag_on, monkeypatch):
    monkeypatch.setenv("STAFF_GROUPS", "cis-content,booking-admin")
    denied(workforce.pre_token_generation, token_event(CIS_ADMIN_E2E_ATTRS, ["cis-admin"]))


def test_cis_admin_e2e_unverified_email_is_denied(dev_flag_on):
    denied(workforce.pre_token_generation,
           token_event({"email": CIS_ADMIN_E2E, "email_verified": "false"}, ["cis-admin"]))
    denied(workforce.pre_token_generation, token_event({"email": CIS_ADMIN_E2E}, ["cis-admin"]))


@pytest.mark.parametrize("source", ["PreSignUp_SignUp", "PreSignUp_ExternalProvider", None])
def test_cis_admin_e2e_self_sign_up_and_federated_are_denied(source, dev_flag_on):
    user_name = "Google_1" if source == "PreSignUp_ExternalProvider" else CIS_ADMIN_E2E
    event = sign_up_event(source, user_name=user_name, attrs={"email": CIS_ADMIN_E2E, "email_verified": "true"})
    denied(workforce.pre_sign_up, event)


def test_cis_admin_e2e_missing_domain_config_still_fails_closed(dev_flag_on, monkeypatch):
    monkeypatch.setenv("ALLOWED_EMAIL_DOMAIN", "")
    denied(workforce.pre_sign_up, admin_create(CIS_ADMIN_E2E))
    denied(workforce.pre_token_generation, token_event(CIS_ADMIN_E2E_ATTRS, ["cis-admin"]))


@pytest.mark.parametrize("email", [
    "e2e-cis-admin2@e2e-mail.lumiguides.it.com",
    "e2e-cis-admin+x@e2e-mail.lumiguides.it.com",
    "e2e-admin@e2e-mail.lumiguides.it.com",
    "e2e-cis-admin@x.e2e-mail.lumiguides.it.com",
    "e2e-cis-admin@e2e-mail.lumiguides.it.com.evil.com",
    "e2e-cis-admin@lumiguides.it.com",
    "admin@e2e-mail.lumiguides.it.com",
    # Non-ASCII look-alikes: zero-width space, fullwidth 'a', Kelvin sign.
    "e2e-cis-admin@e2e-mail.lumiguides.it.com​",
    "e2e-cis-ａdmin@e2e-mail.lumiguides.it.com",
    "E2E-CIS-ADMIN@E2E-MAIL.LUMIGUIDES.IT.COM​",
    "e2e-cis-admin@e2e-mail.lumiguides.it.Kom",
])
def test_look_alikes_of_the_cis_admin_address_are_denied(email, dev_flag_on, capsys):
    denied(workforce.pre_sign_up, admin_create(email))
    denied(workforce.pre_token_generation, token_event({"email": email, "email_verified": "true"}, ["cis-admin"]))
    events = {e["event"] for e in _events(capsys)}
    assert "workforce_e2e_test_create_allowed" not in events and "workforce_e2e_test_token_issued" not in events


def test_a_non_ascii_raw_value_never_reaches_the_dev_only_map(dev_flag_on):
    # The address has no 'k', so no known fold aliases it today; the guard must still hold for the dev-only map: a raw
    # value with any non-ASCII character never matches, even when its normalised form is the exact address.
    assert workforce._e2e_groups(CIS_ADMIN_E2E, CIS_ADMIN_E2E) == ("cis-admin",)
    assert workforce._e2e_groups("\u212a" + CIS_ADMIN_E2E, CIS_ADMIN_E2E) is None
    assert workforce._e2e_groups(CIS_ADMIN_E2E + "\u200b", CIS_ADMIN_E2E) is None
    assert workforce._e2e_groups(None, CIS_ADMIN_E2E) is None


@pytest.mark.parametrize("attrs", [E2E_ATTRS, BOOKING_E2E_ATTRS])
def test_the_other_e2e_accounts_cannot_borrow_cis_admin(attrs, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(attrs, ["cis-admin"]))


def _mailbox_tf() -> str:
    """e2e_mailbox.tf without comment lines (comments name the prefixes too and must not satisfy a guard)."""
    text = (Path(__file__).resolve().parents[2] / "e2e_mailbox.tf").read_text()
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


_TOP_LEVEL = re.compile(r"^(resource|data|output|locals|variable) ", re.M)


def _resource_block(tf: str, kind: str, name: str) -> str:
    start = tf.index(f'resource "{kind}" "{name}" {{')
    nxt = _TOP_LEVEL.search(tf, start + 1)
    return tf[start:nxt.start() if nxt else len(tf)]


def _statement(tf: str, sid: str) -> str:
    """From the statement's sid to the next statement (plain or dynamic) or the end of the document."""
    start = tf.index(f'sid       = "{sid}"')
    stops = [i for i in (tf.find("statement {", start), tf.find('dynamic "statement"', start),
                         tf.find('resource "aws_s3_bucket_policy"', start)) if i != -1]
    return tf[start:min(stops)]


def test_cis_admin_e2e_address_has_its_own_rule_and_prefix():
    # Guard (A10b): the admin address is the only recipient of e2e-cognito-admin, never one of e2e-cognito, and that
    # rule writes to inbound-admin/ only; the rule exists on dev only.
    tf = _mailbox_tf()
    locals_ = dict(re.findall(r'^\s*(e2e_mail_\w+)\s*=\s*"([^"]*)"', tf, re.M))
    assert locals_["e2e_mail_admin_recipient"] == "e2e-cis-admin@${local.e2e_mail_domain}"
    assert workforce.E2E_CIS_ADMIN_TEST_STAFF_EMAIL.split("@", 1)[0] == "e2e-cis-admin"
    assert locals_["e2e_mail_admin_prefix"] == "inbound-admin/" and locals_["e2e_mail_prefix"] == "inbound/"
    assert locals_["e2e_mail_admin_rule"] == "e2e-cognito-admin"
    assert re.search(r'^\s*e2e_admin_enabled\s*=\s*var\.environment == "dev"$', tf, re.M)

    cognito = _resource_block(tf, "aws_ses_receipt_rule", "e2e_cognito")
    recipients = re.search(r"recipients\s*=\s*(.*)", cognito).group(1)
    assert "admin_recipient" not in recipients
    assert "object_key_prefix = local.e2e_mail_prefix" in cognito

    admin = _resource_block(tf, "aws_ses_receipt_rule", "e2e_cognito_admin")
    assert "count         = local.e2e_admin_enabled ? 1 : 0" in admin
    assert re.search(r"recipients\s*=\s*concat\(\[local\.e2e_mail_admin_recipient, local\.e2e_mail_crm_staff_recipient, "
                     r"local\.e2e_mail_cis_cs_recipient\], local\.e2e_mail_booking_writer_recipients, "
                     r"local\.e2e_mail_custom_role_recipients, \[local\.e2e_mail_owner_recipient, "
                     r"local\.e2e_mail_content_team_recipient, local\.e2e_mail_business_owner_recipient\]\)", admin)
    # A10e (AA-1087): the Booking writers share the admin rule and prefix, never e2e-cognito (CI-readable inbound/).
    writers = re.search(r"e2e_mail_booking_writer_recipients = \[(.*?)\]", tf, re.S).group(1)
    assert re.findall(r'"([^"]+)"', writers) == [f"{e.split('@', 1)[0]}@${{local.e2e_mail_domain}}" for e in BK_WRITERS]
    assert "booking_writer" not in recipients
    assert locals_["e2e_mail_crm_staff_recipient"] == "e2e-crm-staff@${local.e2e_mail_domain}"
    assert "crm_staff_recipient" not in recipients
    # A10d (AA-1035): the cs address shares the admin rule and prefix, never e2e-cognito (CI-readable inbound/).
    assert locals_["e2e_mail_cis_cs_recipient"] == "e2e-cis-cs@${local.e2e_mail_domain}"
    assert workforce.E2E_CIS_CS_TEST_STAFF_EMAIL.split("@", 1)[0] == "e2e-cis-cs"
    assert "cis_cs_recipient" not in recipients
    assert "object_key_prefix = local.e2e_mail_admin_prefix" in admin
    assert 'tls_policy    = "Require"' in admin and "scan_enabled  = true" in admin
    assert "after         = aws_ses_receipt_rule.crm_ingest.name" in admin


def test_reader_policy_never_covers_the_admin_prefix():
    # Guard (A10b): the CI reader role's identity policy names inbound/ only (by the local), never the bucket wildcard,
    # "inbound*" or the admin prefix.
    reader = _resource_block(_mailbox_tf(), "aws_iam_role_policy", "e2e_mail_reader")
    assert "e2e_mail_admin_prefix" not in reader and "inbound-admin" not in reader
    assert '"${local.e2e_mail_prefix}*"' in reader
    assert 'Resource = "${aws_s3_bucket.e2e_mail.arn}/${local.e2e_mail_prefix}*"' in reader
    assert not re.search(r'arn\}/\*"|inbound\*', reader)
    assert "inbound-admin/x".startswith("inbound/") is False   # what the prefix string match relies on


def test_bucket_policy_denies_the_admin_prefix_to_everyone_but_the_mfa_admin():
    tf = _mailbox_tf()
    deny = _statement(tf, "DenyAdminPrefixReadsExceptMfaAdmin")
    assert 'effect    = "Deny"' in deny and "actions   = local.e2e_mail_object_reads" in deny
    assert 'resources = ["${aws_s3_bucket.e2e_mail.arn}/${local.e2e_mail_admin_prefix}*"]' in deny
    assert 'identifiers = ["*"]' in deny
    # AA-1004 (S305): ArnNotLike so the Identity Center admin pattern (admin_role.tf) matches; nobody else.
    assert re.search(r'test\s*=\s*"ArnNotLike"\s*variable\s*=\s*"aws:PrincipalArn"\s*'
                     r'values\s*=\s*concat\(local\.id_admin_role_arns, \[local\.id_admin_sso_role_arn_pattern\]\)', deny)
    assert "e2e_mail_reader_arn" not in deny
    whole = _statement(tf, "DenyObjectReadsExceptReaderAndAdmin")
    assert re.search(r'test\s*=\s*"ArnNotLike"\s*variable\s*=\s*"aws:PrincipalArn"\s*'
                     r'values\s*=\s*concat\(\[local\.e2e_mail_reader_arn\], local\.id_admin_role_arns, '
                     r'\[local\.id_admin_sso_role_arn_pattern\]\)', whole)
    assert "StringNotEquals" not in deny and "StringNotEquals" not in whole
    # Unconditional: it is a plain statement, not inside the dev-only dynamic block.
    dyn = tf.index('dynamic "statement"')
    assert tf.index('sid       = "DenyAdminPrefixReadsExceptMfaAdmin"') > tf.index("content {", dyn)
    assert tf.rfind('dynamic "statement"', 0, tf.index('sid       = "DenyAdminPrefixReadsExceptMfaAdmin"')) == dyn
    block_end = tf.index("\n  }\n", tf.index("content {", dyn))
    assert tf.index('sid       = "DenyAdminPrefixReadsExceptMfaAdmin"') > block_end


def test_ses_put_statements_pair_rule_and_prefix():
    tf = _mailbox_tf()
    base = _statement(tf, "AllowSesPutFromE2eRule")
    assert 'resources = ["${aws_s3_bucket.e2e_mail.arn}/${local.e2e_mail_prefix}*"]' in base
    assert "values   = [local.e2e_mail_rule_arn]" in base and "admin" not in base
    admin = _statement(tf, "AllowSesPutFromE2eAdminRule")
    assert 'resources = ["${aws_s3_bucket.e2e_mail.arn}/${local.e2e_mail_admin_prefix}*"]' in admin
    assert "values   = [local.e2e_mail_admin_rule_arn]" in admin
    assert "for_each = local.e2e_admin_enabled ? [1] : []" in tf


def test_identity_tf_switches_the_flag_on_dev_only():
    tf = (Path(__file__).resolve().parents[2] / "identity.tf").read_text()
    env = re.search(r"id_workforce_env = \{(.*?)\n  \}", tf, re.S).group(1)
    assert re.search(r'E2E_DEV_ONLY_STAFF_ENABLED = var\.environment == "dev" \? "true" : "false"', env)
    fn = tf[tf.index('resource "aws_lambda_function" "identity_trigger"'):tf.index('resource "aws_lambda_alias"')]
    assert re.search(r'condition\s*=\s*var\.environment == "dev" \|\| '
                     r'lookup\(each\.value\.env, "E2E_DEV_ONLY_STAFF_ENABLED", "false"\) != "true"', fn)
    # The flag reaches the WORKFORCE triggers only.
    ext = re.search(r"id_external_env = \{(.*?)\n  \}", tf, re.S).group(1)
    assert "E2E_DEV_ONLY_STAFF_ENABLED" not in ext


# ------------------------------------------------------------------ A10c: Dev-only CRM staff E2E address (AA-1019, S262)
def test_crm_staff_e2e_constants():
    assert workforce.E2E_CRM_STAFF_TEST_STAFF_EMAIL == CRM_STAFF_E2E
    assert workforce.E2E_CRM_STAFF_TEST_STAFF_GROUPS == ("crm-ops", "crm-support")
    assert CRM_STAFF_E2E not in workforce.E2E_TEST_STAFF


@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_crm_staff_e2e_gets_exactly_ops_and_support_with_the_flag(source, dev_flag_on, capsys):
    assert workforce.pre_sign_up(admin_create(CRM_STAFF_E2E))["response"]["autoConfirmUser"] is False
    out = workforce.pre_token_generation(
        token_event(CRM_STAFF_E2E_ATTRS, ["crm-support", "crm-ops", "rogue"], source=source, client_id="crm"))
    details = out["response"]["claimsAndScopeOverrideDetails"]
    assert details["groupOverrideDetails"]["groupsToOverride"] == ["crm-ops", "crm-support"]
    assert details["accessTokenGeneration"]["claimsToAddOrOverride"] == {"email": CRM_STAFF_E2E}
    assert {"event": "workforce_e2e_test_token_issued", "trigger": source, "client_id": "crm",
            "email": CRM_STAFF_E2E} in _events(capsys)


@pytest.mark.parametrize("groups", [
    ["crm-ops"],
    ["crm-support"],
    ["crm-ops", "crm-support", "crm-platform-admin"],
    ["crm-ops", "crm-support", "cis-admin"],
    ["crm-ops", "crm-support", "booking-admin"],
    ["cis-admin"],
    [],
])
def test_crm_staff_e2e_with_any_other_group_set_is_denied(groups, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(CRM_STAFF_E2E_ATTRS, groups))


def test_crm_staff_e2e_is_denied_without_the_flag(monkeypatch):
    monkeypatch.setenv(FLAG, "false")
    denied(workforce.pre_sign_up, admin_create(CRM_STAFF_E2E))
    denied(workforce.pre_token_generation, token_event(CRM_STAFF_E2E_ATTRS, ["crm-ops", "crm-support"]))


@pytest.mark.parametrize("email", [
    "e2e-crm-staff2@e2e-mail.lumiguides.it.com",
    "e2e-crm-staff@e2e-mail.lumiguides.it.com.evil.com",
    "e2e-crm-staff@lumiguides.it.com",
    "e2e-crm-staff@e2e-mail.lumiguides.it.com\u200b",
])
def test_look_alikes_of_the_crm_staff_address_are_denied(email, dev_flag_on):
    denied(workforce.pre_sign_up, admin_create(email))
    denied(workforce.pre_token_generation, token_event({"email": email, "email_verified": "true"}, ["crm-ops", "crm-support"]))


@pytest.mark.parametrize("attrs", [E2E_ATTRS, BOOKING_E2E_ATTRS, CIS_ADMIN_E2E_ATTRS])
def test_the_other_e2e_accounts_cannot_borrow_the_crm_staff_groups(attrs, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(attrs, ["crm-ops", "crm-support"]))


# ------------------------------------------------------------------ A10d: Dev-only CIS customer_success E2E address (AA-1035, S270)
def test_cis_cs_e2e_constants():
    assert workforce.E2E_CIS_CS_TEST_STAFF_EMAIL == CIS_CS_E2E
    assert workforce.E2E_CIS_CS_TEST_STAFF_GROUPS == ("cis-customer_success",)
    assert CIS_CS_E2E not in workforce.E2E_TEST_STAFF
    # The group is a staff group the trigger keeps (identity.tf local.id_staff_groups mirrors the default).
    assert "cis-customer_success" in workforce.DEFAULT_STAFF_GROUPS.split(",")


@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_cis_cs_e2e_gets_exactly_customer_success_with_the_flag(source, dev_flag_on, capsys):
    assert workforce.pre_sign_up(admin_create(CIS_CS_E2E))["response"]["autoConfirmUser"] is False
    out = workforce.pre_token_generation(
        token_event(CIS_CS_E2E_ATTRS, ["cis-customer_success", "rogue"], source=source, client_id="cis"))
    details = out["response"]["claimsAndScopeOverrideDetails"]
    assert details["groupOverrideDetails"]["groupsToOverride"] == ["cis-customer_success"]
    assert details["accessTokenGeneration"]["claimsToAddOrOverride"] == {"email": CIS_CS_E2E}
    assert {"event": "workforce_e2e_test_token_issued", "trigger": source, "client_id": "cis",
            "email": CIS_CS_E2E} in _events(capsys)


@pytest.mark.parametrize("groups", [
    ["cis-admin"],
    ["cis-customer_success", "cis-admin"],
    ["cis-customer_success", "cis-content"],
    ["cis-customer_success", "cis-support"],
    ["cis-customer_success", "booking-admin"],
    ["cis-customer_success", "crm-ops"],
    ["cis-customer_success", "crm-platform-admin"],
    ["cis-content"],
    ["crm-ops", "crm-support"],
    [],
])
def test_cis_cs_e2e_with_any_other_group_set_is_denied(groups, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(CIS_CS_E2E_ATTRS, groups))


@pytest.mark.parametrize("flag", [None, "false", "TRUE", "True", " true", "true ", "1", "yes", ""])
def test_cis_cs_e2e_is_denied_unless_the_flag_is_exactly_true(flag, monkeypatch):
    if flag is None:
        monkeypatch.delenv(FLAG, raising=False)
    else:
        monkeypatch.setenv(FLAG, flag)
    denied(workforce.pre_sign_up, admin_create(CIS_CS_E2E))
    denied(workforce.pre_token_generation, token_event(CIS_CS_E2E_ATTRS, ["cis-customer_success"]))


@pytest.mark.parametrize("email", [
    "e2e-cis-cs2@e2e-mail.lumiguides.it.com",
    "e2e-cis-cs@e2e-mail.lumiguides.it.com.evil.com",
    "e2e-cis-cs@lumiguides.it.com",
    "e2e-cis-cs@e2e-mail.lumiguides.it.com\u200b",
    "e2e-cis-c\u0455@e2e-mail.lumiguides.it.com",
])
def test_look_alikes_of_the_cis_cs_address_are_denied(email, dev_flag_on):
    denied(workforce.pre_sign_up, admin_create(email))
    denied(workforce.pre_token_generation,
           token_event({"email": email, "email_verified": "true"}, ["cis-customer_success"]))


@pytest.mark.parametrize("attrs", [E2E_ATTRS, BOOKING_E2E_ATTRS, CIS_ADMIN_E2E_ATTRS, CRM_STAFF_E2E_ATTRS])
def test_the_other_e2e_accounts_cannot_borrow_the_cis_cs_group(attrs, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(attrs, ["cis-customer_success"]))


@pytest.mark.parametrize("groups", [["cis-admin"], ["crm-ops", "crm-support"], ["cis-content"], ["booking-admin"]])
def test_the_cis_cs_account_cannot_borrow_another_e2e_group_set(groups, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(CIS_CS_E2E_ATTRS, groups))


def test_every_e2e_address_maps_to_its_own_group_set():
    # No address borrows another address's groups: the tuples are pairwise distinct, except three pairs that share on
    # purpose: the A10e finance maker / checker (booking-finance; AA-Booking separates them by address), AA-1429 the
    # A10 CI sign-in account / the Dev-only A10i Content Team (cis-content; CIS separates them by address: A10i alone
    # is Dev only, read-only and holds the synthetic-tour allow-list) and AA-1110 the A10b CIS admin / the A10j E2E
    # business owner (cis-admin; both Dev only and read-only, each with its own write allow-list in CIS, by address).
    tuples = list(workforce.E2E_TEST_STAFF.values()) + list(workforce.E2E_DEV_ONLY_TEST_STAFF.values())
    assert len(tuples) == 14 and len(set(tuples)) == 11
    assert len({frozenset(t) for t in tuples}) == 11   # also distinct as sets (the trigger compares sorted groups)
    shared = [e for e, g in workforce.E2E_DEV_ONLY_TEST_STAFF.items() if g == ("booking-finance",)]
    assert sorted(shared) == sorted([BK_MAKER_E2E, BK_CHECKER_E2E])
    content = [e for e, g in {**workforce.E2E_TEST_STAFF, **workforce.E2E_DEV_ONLY_TEST_STAFF}.items()
               if g == ("cis-content",)]
    assert sorted(content) == sorted([E2E, TEAM_E2E])
    admins = [e for e, g in workforce.E2E_DEV_ONLY_TEST_STAFF.items() if g == ("cis-admin",)]
    assert sorted(admins) == sorted([CIS_ADMIN_E2E, BUSINESS_OWNER_E2E])
    assert not set(workforce.E2E_TEST_STAFF) & set(workforce.E2E_DEV_ONLY_TEST_STAFF)


# ------------------------------------------------------------------ A10e: Dev-only Booking write E2E addresses (AA-1087, S278)
def test_booking_writer_constants():
    assert workforce.E2E_BOOKING_STAFF_TEST_STAFF_EMAIL == BK_STAFF_E2E
    assert workforce.E2E_BOOKING_MAKER_TEST_STAFF_EMAIL == BK_MAKER_E2E
    assert workforce.E2E_BOOKING_CHECKER_TEST_STAFF_EMAIL == BK_CHECKER_E2E
    for email in BK_WRITERS:
        assert email not in workforce.E2E_TEST_STAFF   # Dev-only map only
    for groups in BK_WRITERS.values():
        assert set(groups) <= set(workforce.DEFAULT_STAFF_GROUPS.split(","))


@pytest.mark.parametrize("email", list(BK_WRITERS))
@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_booking_writer_gets_exactly_its_group_with_the_flag(email, source, dev_flag_on, capsys):
    assert workforce.pre_sign_up(admin_create(email))["response"]["autoConfirmUser"] is False
    (group,) = BK_WRITERS[email]
    out = workforce.pre_token_generation(token_event({"email": email, "email_verified": "true"}, [group, "rogue"],
                                                     source=source, client_id="booking"))
    details = out["response"]["claimsAndScopeOverrideDetails"]
    assert details["groupOverrideDetails"]["groupsToOverride"] == [group]
    assert details["accessTokenGeneration"]["claimsToAddOrOverride"] == {"email": email}
    assert {"event": "workforce_e2e_test_token_issued", "trigger": source, "client_id": "booking",
            "email": email} in _events(capsys)


@pytest.mark.parametrize("email", list(BK_WRITERS))
@pytest.mark.parametrize("groups", [
    ["booking-admin"],
    ["booking-sales", "booking-finance"],
    ["booking-contracting"],
    ["cis-admin"],
    ["crm-ops", "crm-support"],
    [],
])
def test_booking_writer_with_any_other_group_set_is_denied(email, groups, dev_flag_on):
    if groups == list(BK_WRITERS[email]):
        return
    denied(workforce.pre_token_generation, token_event({"email": email, "email_verified": "true"}, groups))


@pytest.mark.parametrize("email", [BK_STAFF_E2E, BK_MAKER_E2E])
def test_the_staff_and_finance_writers_cannot_swap_groups(email, dev_flag_on):
    other = ["booking-finance"] if email == BK_STAFF_E2E else ["booking-sales"]
    denied(workforce.pre_token_generation, token_event({"email": email, "email_verified": "true"}, other))


@pytest.mark.parametrize("email", list(BK_WRITERS))
@pytest.mark.parametrize("flag", [None, "false", "TRUE", " true", "1", ""])
def test_booking_writer_is_denied_unless_the_flag_is_exactly_true(email, flag, monkeypatch):
    if flag is None:
        monkeypatch.delenv(FLAG, raising=False)
    else:
        monkeypatch.setenv(FLAG, flag)
    denied(workforce.pre_sign_up, admin_create(email))
    denied(workforce.pre_token_generation,
           token_event({"email": email, "email_verified": "true"}, list(BK_WRITERS[email])))


@pytest.mark.parametrize("email", [
    "e2e-booking-staff2@e2e-mail.lumiguides.it.com",
    "e2e-booking-maker@e2e-mail.lumiguides.it.com.evil.com",
    "e2e-booking-checker@lumiguides.it.com",
    "e2e-booking-staff@e2e-mail.lumiguides.it.com\u200b",
    "e2e-booking-ma\u212aer@e2e-mail.lumiguides.it.com",
])
def test_look_alikes_of_the_booking_writer_addresses_are_denied(email, dev_flag_on):
    denied(workforce.pre_sign_up, admin_create(email))
    denied(workforce.pre_token_generation,
           token_event({"email": email, "email_verified": "true"}, ["booking-finance"]))


@pytest.mark.parametrize("attrs", [E2E_ATTRS, BOOKING_E2E_ATTRS, CIS_ADMIN_E2E_ATTRS, CRM_STAFF_E2E_ATTRS,
                                   CIS_CS_E2E_ATTRS])
@pytest.mark.parametrize("group", ["booking-sales", "booking-finance"])
def test_the_other_e2e_accounts_cannot_borrow_the_booking_writer_groups(attrs, group, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(attrs, [group]))


# ------------------------------------------------------------------ A10e-2: the pricing pair (AA-1091, S279)
def test_pricing_pair_constants():
    assert workforce.E2E_BOOKING_PRICING_CHECKER_TEST_STAFF_EMAIL == BK_PRICING_CHECKER_E2E
    assert workforce.E2E_BOOKING_PRICING_CHECKER_TEST_STAFF_GROUPS == ("booking-contracting",)
    assert workforce.E2E_CIS_CS_PRICING_TEST_STAFF_GROUPS == ("cis-customer_success", "booking-contracting")
    # Guard: the only extra group sets are the A10d account's Pricing team preset and the A10h-2 E2E owner set.
    assert dict(workforce.E2E_DEV_ONLY_EXTRA_GROUP_SETS) == {
        CIS_CS_E2E: (("cis-customer_success", "booking-contracting"),),
        OWNER_E2E: (("booking-admin", "cis-admin", "crm-platform-admin"),)}
    assert set(workforce.E2E_DEV_ONLY_EXTRA_GROUP_SETS) <= set(workforce.E2E_DEV_ONLY_TEST_STAFF)
    with pytest.raises(TypeError):
        workforce.E2E_DEV_ONLY_EXTRA_GROUP_SETS[CIS_CS_E2E] = (("cis-admin",),)  # type: ignore[index]
    assert "booking-contracting" in workforce.DEFAULT_STAFF_GROUPS.split(",")


@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_the_cs_account_with_the_pricing_preset_gets_both_groups_with_the_flag(source, dev_flag_on, capsys):
    out = workforce.pre_token_generation(token_event(
        CIS_CS_E2E_ATTRS, ["cis-customer_success", "booking-contracting", "rogue"], source=source, client_id="booking"))
    details = out["response"]["claimsAndScopeOverrideDetails"]
    assert details["groupOverrideDetails"]["groupsToOverride"] == CIS_CS_PRICING_GROUPS
    assert {"event": "workforce_e2e_test_token_issued", "trigger": source, "client_id": "booking",
            "email": CIS_CS_E2E} in _events(capsys)


def test_the_cs_account_alone_still_gets_its_a10d_token(dev_flag_on):
    out = workforce.pre_token_generation(token_event(CIS_CS_E2E_ATTRS, ["cis-customer_success"]))
    assert out["response"]["claimsAndScopeOverrideDetails"]["groupOverrideDetails"]["groupsToOverride"] == [
        "cis-customer_success"]


@pytest.mark.parametrize("groups", [
    ["booking-contracting"],
    ["cis-customer_success", "booking-contracting", "booking-sales"],
    ["cis-customer_success", "booking-contracting", "cis-admin"],
    ["cis-customer_success", "booking-contracting", "crm-ops"],
    ["cis-customer_success", "booking-sales"],
    ["cis-customer_success", "booking-finance"],
])
def test_the_cs_account_with_any_other_set_is_denied(groups, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(CIS_CS_E2E_ATTRS, groups))


@pytest.mark.parametrize("flag", [None, "false", "TRUE", " true", "1", ""])
def test_the_pricing_pair_is_denied_unless_the_flag_is_exactly_true(flag, monkeypatch):
    if flag is None:
        monkeypatch.delenv(FLAG, raising=False)
    else:
        monkeypatch.setenv(FLAG, flag)
    denied(workforce.pre_token_generation, token_event(CIS_CS_E2E_ATTRS, CIS_CS_PRICING_GROUPS))
    denied(workforce.pre_sign_up, admin_create(BK_PRICING_CHECKER_E2E))
    denied(workforce.pre_token_generation,
           token_event({"email": BK_PRICING_CHECKER_E2E, "email_verified": "true"}, ["booking-contracting"]))


@pytest.mark.parametrize("attrs", [E2E_ATTRS, BOOKING_E2E_ATTRS, CIS_ADMIN_E2E_ATTRS, CRM_STAFF_E2E_ATTRS,
                                   {"email": BK_MAKER_E2E, "email_verified": "true"},
                                   {"email": BK_PRICING_CHECKER_E2E, "email_verified": "true"}])
def test_no_other_account_borrows_the_pricing_preset_set(attrs, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(attrs, CIS_CS_PRICING_GROUPS))


def test_the_pricing_checker_is_a_recipient_of_the_admin_rule_only():
    tf = _mailbox_tf()
    writers = re.search(r"e2e_mail_booking_writer_recipients = \[(.*?)\]", tf, re.S).group(1)
    assert '"e2e-booking-pricing-checker@${local.e2e_mail_domain}"' in writers
    cognito = _resource_block(tf, "aws_ses_receipt_rule", "e2e_cognito")
    assert "pricing" not in cognito


# ------------------------------------------------------------------ AA-1155: custom-role groups, A10f and A10g (S286)
def test_custom_role_groups_are_kept_and_ranked():
    """root ADR 0006a A14: cis-custom and booking-custom pass the trigger like any staff group (they grant nothing alone;
    the apps read the role from the CIS directory). cis-custom sits in the CIS band, booking-custom after finance."""
    out = workforce.pre_token_generation(token_event(STAFF, ["cis-custom", "booking-custom", "custom", "rogue"]))
    kept = out["response"]["claimsAndScopeOverrideDetails"]["groupOverrideDetails"]["groupsToOverride"]
    assert kept == CUSTOM_GROUPS
    tf = (Path(__file__).resolve().parents[2] / "identity.tf").read_text()
    block = re.search(r"id_staff_groups = \{(.*?)\n  \}", tf, re.S).group(1)
    prec = {g: int(p) for g, p in re.findall(r'^\s*"([a-z_-]+)"\s*=\s*\{\s*precedence\s*=\s*(\d+)', block, re.M)}
    assert prec["cis-custom"] == 32 and prec["booking-custom"] == 77
    assert prec["booking-finance"] < prec["booking-custom"] < prec["crm-platform-admin"]


def test_a_custom_group_alone_still_needs_the_staff_domain():
    denied(workforce.pre_token_generation,
           token_event({"email": "someone@example.com", "email_verified": "true"}, ["booking-custom"]))


def test_a10f_a10g_constants():
    assert workforce.E2E_CIS_CONTENT_LEAD_TEST_STAFF_EMAIL == CIS_CONTENT_LEAD_E2E
    assert workforce.E2E_CIS_CONTENT_LEAD_TEST_STAFF_GROUPS == ("cis-content_lead",)
    assert workforce.E2E_CUSTOM_ROLE_MAKER_TEST_STAFF_EMAIL == CUSTOM_MAKER_E2E
    assert workforce.E2E_CUSTOM_ROLE_MAKER_TEST_STAFF_GROUPS == ("cis-custom", "booking-custom")
    for email in (CIS_CONTENT_LEAD_E2E, CUSTOM_MAKER_E2E):
        assert email not in workforce.E2E_TEST_STAFF   # Dev-only map only
        assert email not in workforce.E2E_DEV_ONLY_EXTRA_GROUP_SETS   # one exact set each
        assert set(workforce.E2E_DEV_ONLY_TEST_STAFF[email]) <= set(workforce.DEFAULT_STAFF_GROUPS.split(","))


@pytest.mark.parametrize("attrs,groups", [(CIS_CONTENT_LEAD_E2E_ATTRS, ["cis-content_lead"]),
                                          (CUSTOM_MAKER_E2E_ATTRS, CUSTOM_GROUPS)])
@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_a10f_a10g_get_exactly_their_groups_with_the_flag(attrs, groups, source, dev_flag_on, capsys):
    assert workforce.pre_sign_up(admin_create(attrs["email"]))["response"]["autoConfirmUser"] is False
    out = workforce.pre_token_generation(token_event(attrs, groups + ["rogue"], source=source, client_id="booking"))
    assert out["response"]["claimsAndScopeOverrideDetails"]["groupOverrideDetails"]["groupsToOverride"] == groups
    assert {"event": "workforce_e2e_test_token_issued", "trigger": source, "client_id": "booking",
            "email": attrs["email"]} in _events(capsys)


@pytest.mark.parametrize("attrs,groups", [
    (CIS_CONTENT_LEAD_E2E_ATTRS, ["cis-admin"]),
    (CIS_CONTENT_LEAD_E2E_ATTRS, ["cis-content_lead", "booking-custom"]),
    (CIS_CONTENT_LEAD_E2E_ATTRS, ["cis-content_lead", "cis-custom"]),
    (CIS_CONTENT_LEAD_E2E_ATTRS, ["cis-content"]),
    (CUSTOM_MAKER_E2E_ATTRS, ["booking-custom"]),
    (CUSTOM_MAKER_E2E_ATTRS, ["cis-custom"]),
    (CUSTOM_MAKER_E2E_ATTRS, ["booking-custom", "cis-custom", "booking-admin"]),
    (CUSTOM_MAKER_E2E_ATTRS, ["booking-custom", "cis-content_lead"]),
    (CUSTOM_MAKER_E2E_ATTRS, ["booking-contracting", "cis-custom"]),
])
def test_a10f_a10g_with_any_other_set_are_denied(attrs, groups, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(attrs, groups))


@pytest.mark.parametrize("flag", [None, "false", "TRUE", " true", "1", ""])
def test_a10f_a10g_are_denied_unless_the_flag_is_exactly_true(flag, monkeypatch):
    if flag is None:
        monkeypatch.delenv(FLAG, raising=False)
    else:
        monkeypatch.setenv(FLAG, flag)
    for attrs, groups in ((CIS_CONTENT_LEAD_E2E_ATTRS, ["cis-content_lead"]), (CUSTOM_MAKER_E2E_ATTRS, CUSTOM_GROUPS)):
        denied(workforce.pre_sign_up, admin_create(attrs["email"]))
        denied(workforce.pre_token_generation, token_event(attrs, groups))


@pytest.mark.parametrize("email", [
    "e2e-custom-maker@e2e-mail.lumiguides.it.co",
    "e2e-custom-maker2@e2e-mail.lumiguides.it.com",
    "e2e-cis-content-lead@e2e-mail.lumiguides.it.com.evil",
    "e2e-cis-content_lead@e2e-mail.lumiguides.it.com",
    "e2e-custom-ma\u212aer@e2e-mail.lumiguides.it.com",
])
def test_look_alikes_of_the_a10f_a10g_addresses_are_denied(email, dev_flag_on):
    denied(workforce.pre_sign_up, admin_create(email))
    denied(workforce.pre_token_generation, token_event({"email": email, "email_verified": "true"}, CUSTOM_GROUPS))


@pytest.mark.parametrize("attrs", [E2E_ATTRS, BOOKING_E2E_ATTRS, CIS_ADMIN_E2E_ATTRS, CRM_STAFF_E2E_ATTRS,
                                   CIS_CS_E2E_ATTRS, {"email": BK_MAKER_E2E, "email_verified": "true"},
                                   {"email": BK_PRICING_CHECKER_E2E, "email_verified": "true"}])
@pytest.mark.parametrize("groups", [CUSTOM_GROUPS, ["booking-custom"], ["cis-content_lead"]])
def test_no_other_account_borrows_the_a10f_a10g_sets(attrs, groups, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(attrs, groups))


def test_a10f_a10g_are_recipients_of_the_admin_rule_only():
    tf = _mailbox_tf()
    custom = re.search(r"e2e_mail_custom_role_recipients = \[(.*?)\]", tf, re.S).group(1)
    assert '"e2e-cis-content-lead@${local.e2e_mail_domain}"' in custom
    assert '"e2e-custom-maker@${local.e2e_mail_domain}"' in custom
    admin = _resource_block(tf, "aws_ses_receipt_rule", "e2e_cognito_admin")
    assert "local.e2e_mail_custom_role_recipients" in admin
    cognito = _resource_block(tf, "aws_ses_receipt_rule", "e2e_cognito")
    assert "custom" not in cognito and "content-lead" not in cognito


# ------------------------------------------------------------------ A10h (AA-1176): the Dev-only E2E owner
def test_a10h_constants_and_scope():
    assert workforce.E2E_OWNER_TEST_STAFF_EMAIL == OWNER_E2E
    assert workforce.E2E_OWNER_TEST_STAFF_GROUPS == ("booking-admin", "cis-admin")
    assert OWNER_E2E not in workforce.E2E_TEST_STAFF   # Dev-only map only
    assert set(workforce.E2E_OWNER_TEST_STAFF_GROUPS) <= set(workforce.DEFAULT_STAFF_GROUPS.split(","))
    # Its own set is the tech lead's set without the CRM platform group; A10h-2 (AA-1467, S320) is the one extra set
    # that adds crm-platform-admin, and nothing else.
    assert "crm-platform-admin" not in workforce.E2E_OWNER_TEST_STAFF_GROUPS
    assert workforce.E2E_OWNER_CRM_ADMIN_TEST_STAFF_GROUPS == ("booking-admin", "cis-admin", "crm-platform-admin")
    assert workforce.E2E_DEV_ONLY_EXTRA_GROUP_SETS[OWNER_E2E] == (workforce.E2E_OWNER_CRM_ADMIN_TEST_STAFF_GROUPS,)
    assert set(workforce.E2E_OWNER_CRM_ADMIN_TEST_STAFF_GROUPS) <= set(workforce.DEFAULT_STAFF_GROUPS.split(","))
    # No other E2E address holds an administrator group of two apps at once.
    others = [g for e, g in workforce.E2E_DEV_ONLY_TEST_STAFF.items() if e != OWNER_E2E]
    assert not any({"cis-admin", "booking-admin"} <= set(g) for g in others)
    # No other E2E address holds crm-platform-admin in its own set or in an extra set.
    other_sets = others + list(workforce.E2E_TEST_STAFF.values()) + [
        g for e, sets in workforce.E2E_DEV_ONLY_EXTRA_GROUP_SETS.items() if e != OWNER_E2E for g in sets]
    assert not any("crm-platform-admin" in g for g in other_sets)


@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_a10h_2_gets_the_crm_admin_set_with_the_flag(source, dev_flag_on, capsys):
    groups = ["crm-platform-admin", "cis-admin", "booking-admin"]
    out = workforce.pre_token_generation(token_event(OWNER_E2E_ATTRS, groups + ["rogue"], source=source,
                                                     client_id="crm"))
    assert (out["response"]["claimsAndScopeOverrideDetails"]["groupOverrideDetails"]["groupsToOverride"]
            == OWNER_CRM_ADMIN_GROUPS)
    assert {"event": "workforce_e2e_test_token_issued", "trigger": source, "client_id": "crm",
            "email": OWNER_E2E} in _events(capsys)


@pytest.mark.parametrize("flag", [None, "false", "True", " true", "1", ""])
def test_a10h_2_is_denied_unless_the_flag_is_exactly_true(flag, monkeypatch):
    if flag is None:
        monkeypatch.delenv(FLAG, raising=False)
    else:
        monkeypatch.setenv(FLAG, flag)
    denied(workforce.pre_token_generation, token_event(OWNER_E2E_ATTRS, OWNER_CRM_ADMIN_GROUPS))


@pytest.mark.parametrize("groups", [OWNER_GROUPS, ["cis-admin", "booking-admin"]])
@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_a10h_gets_exactly_its_groups_with_the_flag(groups, source, dev_flag_on, capsys):
    assert workforce.pre_sign_up(admin_create(OWNER_E2E))["response"]["autoConfirmUser"] is False
    out = workforce.pre_token_generation(token_event(OWNER_E2E_ATTRS, groups + ["rogue"], source=source,
                                                     client_id="cis"))
    assert out["response"]["claimsAndScopeOverrideDetails"]["groupOverrideDetails"]["groupsToOverride"] == OWNER_GROUPS
    assert out["response"]["claimsAndScopeOverrideDetails"]["accessTokenGeneration"] == {
        "claimsToAddOrOverride": {"email": OWNER_E2E}}
    assert {"event": "workforce_e2e_test_token_issued", "trigger": source, "client_id": "cis",
            "email": OWNER_E2E} in _events(capsys)


@pytest.mark.parametrize("groups", [
    ["cis-admin"],
    ["booking-admin"],
    ["booking-admin", "crm-platform-admin"],
    ["cis-admin", "crm-platform-admin"],
    ["booking-admin", "cis-admin", "crm-ops"],
    ["booking-admin", "cis-admin", "crm-support"],
    ["booking-admin", "cis-admin", "crm-platform-admin", "crm-ops"],
    ["booking-admin", "cis-admin", "crm-platform-admin", "cis-content"],
    ["booking-admin", "cis-admin", "cis-content"],
    ["booking-admin", "cis-admin", "booking-finance"],
    ["booking-admin", "cis-admin", "cis-custom"],
    ["booking-admin", "cis-content_lead"],
    ["booking-sales", "cis-admin"],
    ["crm-platform-admin"],
    [],
])
def test_a10h_with_any_other_set_is_denied(groups, dev_flag_on, capsys):
    denied(workforce.pre_token_generation, token_event(OWNER_E2E_ATTRS, groups))
    assert "workforce_e2e_test_token_issued" not in {e["event"] for e in _events(capsys)}


def test_a10h_is_denied_without_a_verified_email(dev_flag_on):
    denied(workforce.pre_token_generation, token_event({"email": OWNER_E2E, "email_verified": "false"}, OWNER_GROUPS))
    denied(workforce.pre_token_generation, token_event({"email": OWNER_E2E}, OWNER_GROUPS))


@pytest.mark.parametrize("flag", [None, "false", "True", "TRUE", " true", "true ", "1", ""])
def test_a10h_is_denied_unless_the_flag_is_exactly_true(flag, monkeypatch):
    if flag is None:
        monkeypatch.delenv(FLAG, raising=False)
    else:
        monkeypatch.setenv(FLAG, flag)
    denied(workforce.pre_sign_up, admin_create(OWNER_E2E))
    denied(workforce.pre_token_generation, token_event(OWNER_E2E_ATTRS, OWNER_GROUPS))


@pytest.mark.parametrize("email", [
    "e2e-owner2@e2e-mail.lumiguides.it.com",
    "e2e-owner+x@e2e-mail.lumiguides.it.com",
    "e2e-owners@e2e-mail.lumiguides.it.com",
    "owner@e2e-mail.lumiguides.it.com",
    "e2e-owner@x.e2e-mail.lumiguides.it.com",
    "e2e-owner@e2e-mail.lumiguides.it.com.",
    "e2e-owner@e2e-mail.lumiguides.it.com.evil.com",
    "e2e-owner@lumiguides.it.com",
    "e2e-owner@adventure.asia.e2e-mail.lumiguides.it.com",
    # Non-ASCII look-alikes: zero-width space, fullwidth 'o', Kelvin sign.
    "e2e-owner@e2e-mail.lumiguides.it.com\u200b",
    "e2e-\uff4fwner@e2e-mail.lumiguides.it.com",
    "e2e-owner@e2e-mail.lumiguides.it.\u212aom",
])
def test_look_alikes_of_the_a10h_address_are_denied(email, dev_flag_on, capsys):
    denied(workforce.pre_sign_up, admin_create(email))
    denied(workforce.pre_token_generation, token_event({"email": email, "email_verified": "true"}, OWNER_GROUPS))
    events = {e["event"] for e in _events(capsys)}
    assert "workforce_e2e_test_create_allowed" not in events and "workforce_e2e_test_token_issued" not in events


def test_a_non_ascii_raw_value_never_reaches_the_a10h_entry(dev_flag_on):
    assert workforce._e2e_groups(OWNER_E2E, OWNER_E2E) == ("booking-admin", "cis-admin")
    assert workforce._e2e_groups(OWNER_E2E.replace("o", "\u1d0f", 1), OWNER_E2E) is None
    assert workforce._e2e_groups(OWNER_E2E + "\u200b", OWNER_E2E) is None


@pytest.mark.parametrize("attrs", [E2E_ATTRS, BOOKING_E2E_ATTRS, CIS_ADMIN_E2E_ATTRS, CRM_STAFF_E2E_ATTRS,
                                   CIS_CS_E2E_ATTRS, CIS_CONTENT_LEAD_E2E_ATTRS, CUSTOM_MAKER_E2E_ATTRS,
                                   {"email": BK_STAFF_E2E, "email_verified": "true"},
                                   {"email": BK_PRICING_CHECKER_E2E, "email_verified": "true"}])
def test_no_other_e2e_account_borrows_the_a10h_set(attrs, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(attrs, OWNER_GROUPS))
    denied(workforce.pre_token_generation, token_event(attrs, OWNER_CRM_ADMIN_GROUPS))   # nor the A10h-2 set


def test_a10h_is_a_recipient_of_the_admin_rule_only():
    tf = _mailbox_tf()
    locals_ = dict(re.findall(r'^\s*(e2e_mail_\w+)\s*=\s*"([^"]*)"', tf, re.M))
    assert locals_["e2e_mail_owner_recipient"] == "e2e-owner@${local.e2e_mail_domain}"
    assert workforce.E2E_OWNER_TEST_STAFF_EMAIL.split("@", 1)[0] == "e2e-owner"
    admin = _resource_block(tf, "aws_ses_receipt_rule", "e2e_cognito_admin")
    assert "local.e2e_mail_owner_recipient" in admin
    assert "object_key_prefix = local.e2e_mail_admin_prefix" in admin
    cognito = _resource_block(tf, "aws_ses_receipt_rule", "e2e_cognito")
    assert "owner" not in cognito
    # No other rule of the file names it (crm ingest lives in crm_mail.tf; this file has exactly the two rules).
    assert tf.count("local.e2e_mail_owner_recipient") == 1


# ------------------------------------------------------------------ A10i (AA-1429): the Dev-only Content Team
def test_a10i_constants_and_scope():
    assert workforce.E2E_CIS_CONTENT_TEAM_TEST_STAFF_EMAIL == TEAM_E2E
    assert workforce.E2E_CIS_CONTENT_TEAM_TEST_STAFF_GROUPS == ("cis-content",)
    assert TEAM_E2E not in workforce.E2E_TEST_STAFF   # Dev-only map only
    assert TEAM_E2E not in workforce.E2E_DEV_ONLY_EXTRA_GROUP_SETS   # one exact set
    assert set(workforce.E2E_CIS_CONTENT_TEAM_TEST_STAFF_GROUPS) <= set(workforce.DEFAULT_STAFF_GROUPS.split(","))


@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_a10i_gets_exactly_cis_content_with_the_flag(source, dev_flag_on, capsys):
    assert workforce.pre_sign_up(admin_create(TEAM_E2E))["response"]["autoConfirmUser"] is False
    out = workforce.pre_token_generation(token_event(TEAM_E2E_ATTRS, ["cis-content", "rogue"], source=source,
                                                     client_id="cis"))
    assert out["response"]["claimsAndScopeOverrideDetails"]["groupOverrideDetails"]["groupsToOverride"] == [
        "cis-content"]
    assert {"event": "workforce_e2e_test_token_issued", "trigger": source, "client_id": "cis",
            "email": TEAM_E2E} in _events(capsys)


@pytest.mark.parametrize("groups", [
    ["cis-content_lead"], ["cis-admin"], ["cis-content", "cis-content_lead"], ["cis-content", "booking-admin"],
    ["cis-content", "cis-custom"], ["cis-content", "crm-ops"], ["cis-custom"], [],
])
def test_a10i_with_any_other_set_is_denied(groups, dev_flag_on):
    denied(workforce.pre_token_generation, token_event(TEAM_E2E_ATTRS, groups))


@pytest.mark.parametrize("flag", [None, "false", "TRUE", " true", "1", ""])
def test_a10i_is_denied_unless_the_flag_is_exactly_true(flag, monkeypatch):
    if flag is None:
        monkeypatch.delenv(FLAG, raising=False)
    else:
        monkeypatch.setenv(FLAG, flag)
    denied(workforce.pre_sign_up, admin_create(TEAM_E2E))
    denied(workforce.pre_token_generation, token_event(TEAM_E2E_ATTRS, ["cis-content"]))


@pytest.mark.parametrize("email", [
    "e2e-cis-content@e2e-mail.lumiguides.it.com.evil",
    "e2e-cis-content2@e2e-mail.lumiguides.it.com",
    "e2e-cis-contents@e2e-mail.lumiguides.it.com",
    "e2e-cis-\u212aontent@e2e-mail.lumiguides.it.com",
])
def test_look_alikes_of_the_a10i_address_are_denied(email, dev_flag_on):
    denied(workforce.pre_sign_up, admin_create(email))
    denied(workforce.pre_token_generation, token_event({"email": email, "email_verified": "true"}, ["cis-content"]))


def test_a_non_ascii_raw_value_never_reaches_the_a10i_entry(dev_flag_on):
    assert workforce._e2e_groups(TEAM_E2E, TEAM_E2E) == ("cis-content",)
    assert workforce._e2e_groups(TEAM_E2E.replace("o", "\u1d0f", 1), TEAM_E2E) is None


def test_a10i_is_a_recipient_of_the_admin_rule_only():
    tf = _mailbox_tf()
    locals_ = dict(re.findall(r'^\s*(e2e_mail_\w+)\s*=\s*"([^"]*)"', tf, re.M))
    assert locals_["e2e_mail_content_team_recipient"] == "e2e-cis-content@${local.e2e_mail_domain}"
    admin = _resource_block(tf, "aws_ses_receipt_rule", "e2e_cognito_admin")
    assert "local.e2e_mail_content_team_recipient" in admin
    cognito = _resource_block(tf, "aws_ses_receipt_rule", "e2e_cognito")
    assert "content_team" not in cognito
    assert tf.count("local.e2e_mail_content_team_recipient") == 1


# ------------------------------------------------------------------ A10j (AA-1110): the Dev-only E2E business owner
def test_a10j_constants_and_scope():
    assert workforce.E2E_BUSINESS_OWNER_TEST_STAFF_EMAIL == BUSINESS_OWNER_E2E
    assert workforce.E2E_BUSINESS_OWNER_TEST_STAFF_GROUPS == ("cis-admin",)
    assert BUSINESS_OWNER_E2E not in workforce.E2E_TEST_STAFF   # Dev-only map only
    assert BUSINESS_OWNER_E2E not in workforce.E2E_DEV_ONLY_EXTRA_GROUP_SETS   # one exact set
    assert set(workforce.E2E_BUSINESS_OWNER_TEST_STAFF_GROUPS) <= set(workforce.DEFAULT_STAFF_GROUPS.split(","))


@pytest.mark.parametrize("source", ["TokenGeneration_HostedAuth", "TokenGeneration_RefreshTokens"])
def test_a10j_gets_exactly_cis_admin_with_the_flag(source, a10j_on, capsys):
    assert workforce.pre_sign_up(admin_create(BUSINESS_OWNER_E2E))["response"]["autoConfirmUser"] is False
    out = workforce.pre_token_generation(token_event(BUSINESS_OWNER_E2E_ATTRS, ["cis-admin", "rogue"], source=source,
                                                     client_id="cis"))
    assert out["response"]["claimsAndScopeOverrideDetails"]["groupOverrideDetails"]["groupsToOverride"] == [
        "cis-admin"]
    assert {"event": "workforce_e2e_test_token_issued", "trigger": source, "client_id": "cis",
            "email": BUSINESS_OWNER_E2E} in _events(capsys)


@pytest.mark.parametrize("groups", [
    ["cis-content"], ["booking-admin"], ["cis-admin", "cis-content"], ["cis-admin", "booking-admin"],
    ["cis-admin", "cis-custom"], ["cis-admin", "crm-ops"], ["booking-admin", "cis-admin", "crm-platform-admin"], [],
])
def test_a10j_with_any_other_set_is_denied(groups, a10j_on):
    denied(workforce.pre_token_generation, token_event(BUSINESS_OWNER_E2E_ATTRS, groups))


@pytest.mark.parametrize("flag", [None, "false", "TRUE", " true", "1", ""])
@pytest.mark.parametrize("name", ["E2E_DEV_ONLY_STAFF_ENABLED", "E2E_BUSINESS_OWNER_ENABLED"])
def test_a10j_is_denied_unless_both_flags_are_exactly_true(name, flag, a10j_on, monkeypatch):
    if flag is None:
        monkeypatch.delenv(name)
    else:
        monkeypatch.setenv(name, flag)
    denied(workforce.pre_sign_up, admin_create(BUSINESS_OWNER_E2E))
    denied(workforce.pre_token_generation, token_event(BUSINESS_OWNER_E2E_ATTRS, ["cis-admin"]))


@pytest.mark.parametrize("email", [
    "e2e-business-owner@e2e-mail.lumiguides.it.com.evil",
    "e2e-business-owner2@e2e-mail.lumiguides.it.com",
    "e2e-business-owners@e2e-mail.lumiguides.it.com",
    "e2e-business-\u1d0fwner@e2e-mail.lumiguides.it.com",
])
def test_look_alikes_of_the_a10j_address_are_denied(email, a10j_on):
    denied(workforce.pre_sign_up, admin_create(email))
    denied(workforce.pre_token_generation, token_event({"email": email, "email_verified": "true"}, ["cis-admin"]))


def test_a_non_ascii_raw_value_never_reaches_the_a10j_entry(a10j_on):
    assert workforce._e2e_groups(BUSINESS_OWNER_E2E, BUSINESS_OWNER_E2E) == ("cis-admin",)
    assert workforce._e2e_groups(BUSINESS_OWNER_E2E.replace("o", "\u1d0f", 1), BUSINESS_OWNER_E2E) is None


def test_a10j_is_a_recipient_of_the_admin_rule_only():
    tf = _mailbox_tf()
    locals_ = dict(re.findall(r'^\s*(e2e_mail_\w+)\s*=\s*"([^"]*)"', tf, re.M))
    assert locals_["e2e_mail_business_owner_recipient"] == "e2e-business-owner@${local.e2e_mail_domain}"
    admin = _resource_block(tf, "aws_ses_receipt_rule", "e2e_cognito_admin")
    assert "local.e2e_mail_business_owner_recipient" in admin
    cognito = _resource_block(tf, "aws_ses_receipt_rule", "e2e_cognito")
    assert "business_owner" not in cognito
    assert tf.count("local.e2e_mail_business_owner_recipient") == 1


def test_the_a10j_switch_holds_that_address_only(dev_flag_on, monkeypatch):
    # Held: no user, no token. Every other Dev-only address is unaffected.
    monkeypatch.delenv(workforce.E2E_BUSINESS_OWNER_FLAG, raising=False)
    assert dict(workforce.E2E_HELD_TEST_STAFF) == {BUSINESS_OWNER_E2E: "E2E_BUSINESS_OWNER_ENABLED"}
    for email, groups in workforce.E2E_DEV_ONLY_TEST_STAFF.items():
        assert workforce._e2e_groups(email, email) == (None if email == BUSINESS_OWNER_E2E else groups)


def test_the_a10j_switch_is_off_by_default_and_dev_only_in_terraform():
    root = Path(__file__).resolve().parents[2]
    env = re.search(r"id_workforce_env = \{(.*?)\n  \}", (root / "identity.tf").read_text(), re.S).group(1)
    assert ('E2E_BUSINESS_OWNER_ENABLED = var.environment == "dev" && var.identity_e2e_business_owner_enabled '
            '? "true" : "false"') in env
    block = re.search(r'variable "identity_e2e_business_owner_enabled" \{(.*?)\n\}',
                      (root / "identity_variables.tf").read_text(), re.S).group(1)
    assert re.search(r"default\s*=\s*false", block)
