"""Tests for tools/terraform/plan_guard.py (AA-846). Run from the repo root:

    python3 -m pytest -p no:cacheprovider -q tools/terraform/tests

Offline: synthetic plan JSON fixtures (tests/fixtures/), no Terraform, no AWS. The last tests read
.github/workflows/terraform-apply.yml and check that the guard stays wired in front of the apply.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys

import pytest
import yaml

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))

import plan_guard as pg  # noqa: E402

FIXTURES = os.path.join(HERE, "fixtures")
SCRIPT = os.path.join(HERE, "..", "plan_guard.py")
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
APPLY_WORKFLOW = os.path.join(REPO_ROOT, ".github", "workflows", "terraform-apply.yml")


def _fixture(name: str) -> str:
    return os.path.join(FIXTURES, name)


def _load(name: str) -> dict:
    with open(_fixture(name), encoding="utf-8") as fh:
        return json.load(fh)


def _run(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, "-B", SCRIPT, *args], capture_output=True, text=True, check=False
    )


def _plan(*changes: tuple[str, str, list[str]], importing: bool = False) -> dict:
    rcs = []
    for address, rtype, actions in changes:
        change = {"actions": actions}
        if importing:
            change["importing"] = {"id": "placeholder"}
        rcs.append({"address": address, "mode": "managed", "type": rtype, "change": change})
    return {"format_version": "1.2", "planned_values": {}, "resource_changes": rcs}


# --- find_guarded_changes -------------------------------------------------------------------------


def test_noop_fixture_has_no_guarded_change():
    assert pg.find_guarded_changes(_load("plan_noop.json")) == []


def test_clean_fixture_with_other_changes_passes():
    # Updates/replaces on other types (incl. aws_secretsmanager_secret, not the version) are fine.
    assert pg.find_guarded_changes(_load("plan_clean.json")) == []


def test_guarded_fixture_lists_each_guarded_change():
    found = pg.find_guarded_changes(_load("plan_guarded.json"))
    assert [(c.address, c.type, c.action) for c in found] == [
        ("aws_secretsmanager_secret_version.rotated", "aws_secretsmanager_secret_version", "update"),
        ("random_password.regenerated", "random_password", "delete,create"),
        ("module.rds.aws_db_instance.replica", "aws_db_instance", "update"),
    ]


@pytest.mark.parametrize(
    "actions",
    [["create"], ["update"], ["delete"], ["delete", "create"], ["create", "delete"], ["forget"]],
)
@pytest.mark.parametrize("rtype", sorted(pg.GUARDED_TYPES))
def test_every_non_safe_action_on_a_guarded_type_is_found(rtype, actions):
    found = pg.find_guarded_changes(_plan((f"module.x.{rtype}.y", rtype, actions)))
    assert len(found) == 1 and found[0].action == ",".join(actions)


@pytest.mark.parametrize("actions", [["no-op"], ["read"]])
def test_noop_and_read_are_safe(actions):
    assert pg.find_guarded_changes(_plan(("aws_db_instance.main", "aws_db_instance", actions))) == []


def test_import_of_a_guarded_type_is_found_even_as_noop():
    found = pg.find_guarded_changes(
        _plan(("random_password.p", "random_password", ["no-op"]), importing=True)
    )
    assert [c.action for c in found] == ["import"]


def test_plan_without_resource_changes_is_clean():
    assert pg.find_guarded_changes({"format_version": "1.2", "planned_values": {}}) == []


@pytest.mark.parametrize(
    "bad",
    [
        [],
        {"resource_changes": []},  # no format_version
        {"format_version": "1.0", "values": {}},  # a state, not a plan
        {"format_version": "1.2", "planned_values": {}, "resource_changes": {}},
        {"format_version": "1.2", "planned_values": {}, "resource_changes": [
            {"address": "aws_db_instance.main", "type": "aws_db_instance", "change": {}}
        ]},
    ],
)
def test_malformed_plan_is_an_input_error(bad):
    with pytest.raises(pg.InputError):
        pg.find_guarded_changes(bad)


# --- Object Lock rule (AA-932) ---------------------------------------------------------------------

LOCK = "aws_s3_bucket_object_lock_configuration"


def _lock_plan(actions, mode=None, before_mode=None, importing=False, rtype=LOCK, before=None):
    change = {"actions": actions}
    if mode is not None:
        change["after"] = {"rule": [{"default_retention": [{"mode": mode, "days": 365, "years": None}]}]}
    if before_mode is not None:
        change["before"] = {"rule": [{"default_retention": [{"mode": before_mode, "days": 365}]}]}
    if before is not None:
        change["before"] = before
    if importing:
        change["importing"] = {"id": "placeholder"}
    return {"format_version": "1.2", "planned_values": {}, "resource_changes": [
        {"address": f'{rtype}.crm_audit["audit-c"]', "mode": "managed", "type": rtype, "change": change}]}


def test_governance_lock_create_passes():
    assert pg.find_guarded_changes(_lock_plan(["create"], mode="GOVERNANCE")) == []


def test_compliance_lock_create_is_refused():
    found = pg.find_guarded_changes(_lock_plan(["create"], mode="COMPLIANCE"))
    assert [(c.type, c.action) for c in found] == [(LOCK, "create (COMPLIANCE)")]


@pytest.mark.parametrize("actions", [["update"], ["delete"], ["delete", "create"], ["create", "delete"], ["forget"]])
def test_any_change_to_an_existing_lock_is_refused(actions):
    found = pg.find_guarded_changes(_lock_plan(actions, mode="GOVERNANCE", before_mode="GOVERNANCE"))
    assert len(found) == 1 and found[0].action.startswith(",".join(actions))


def test_replace_into_compliance_is_labelled():
    found = pg.find_guarded_changes(_lock_plan(["delete", "create"], mode="COMPLIANCE", before_mode="GOVERNANCE"))
    assert found[0].action == "delete,create (COMPLIANCE)"


def test_lock_import_is_refused_and_noop_passes():
    assert [c.action for c in pg.find_guarded_changes(_lock_plan(["no-op"], importing=True))] == ["import"]
    assert pg.find_guarded_changes(_lock_plan(["no-op"], mode="GOVERNANCE", before_mode="GOVERNANCE")) == []


@pytest.mark.parametrize("actions", [["delete"], ["delete", "create"], ["create", "delete"]])
def test_deleting_an_object_lock_bucket_is_refused(actions):
    plan = _lock_plan(actions, rtype="aws_s3_bucket", before={"object_lock_enabled": True})
    found = pg.find_guarded_changes(plan)
    assert len(found) == 1 and found[0].action.endswith("(Object Lock bucket)")


def test_other_bucket_changes_pass():
    assert pg.find_guarded_changes(_lock_plan(["delete"], rtype="aws_s3_bucket",
                                              before={"object_lock_enabled": False})) == []
    assert pg.find_guarded_changes(_lock_plan(["update"], rtype="aws_s3_bucket",
                                              before={"object_lock_enabled": True})) == []
    assert pg.find_guarded_changes(_lock_plan(["create"], rtype="aws_s3_bucket")) == []


def test_cli_compliance_lock_is_refused_and_names_the_mode(tmp_path):
    p = tmp_path / "plan.json"
    p.write_text(json.dumps(_lock_plan(["create"], mode="COMPLIANCE")), encoding="utf-8")
    res = _run(str(p))
    assert res.returncode == 1
    assert "create (COMPLIANCE)" in res.stderr


def test_terraform_never_puts_dev_in_compliance():
    # Static guard on the source (design v3 §3.6: Dev governance only): only audit-c can switch, behind a
    # variable that defaults to false and a precondition that refuses it on Dev; audit-g is GOVERNANCE.
    tf = open(os.path.join(REPO_ROOT, "modules", "environment", "crm_storage.tf"), encoding="utf-8").read()  # AA-1004 slice 2
    var = tf.split('variable "crm_audit_compliance_enabled"', 1)[1].split("\n}", 1)[0]
    assert "default     = false" in var
    assert tf.count('"COMPLIANCE"') == 1
    assert 'mode = var.crm_audit_compliance_enabled ? "COMPLIANCE" : "GOVERNANCE", days = 365' in tf
    assert 'audit-g = { mode = "GOVERNANCE", days = null, years = 7 }' in tf
    assert 'each.value.mode == "GOVERNANCE" || (each.key == "audit-c" && var.environment != "dev")' in tf


# --- destroy-guarded types (AA-1004: organization, accounts, SCPs, trail, Identity Center) -----------------------


@pytest.mark.parametrize(
    "actions", [["delete"], ["delete", "create"], ["create", "delete"], ["forget"]],
)
@pytest.mark.parametrize("rtype", sorted(pg.DESTROY_GUARDED_TYPES))
def test_removing_a_destroy_guarded_type_is_refused(rtype, actions):
    found = pg.find_guarded_changes(_plan((f"{rtype}.x", rtype, actions)))
    assert len(found) == 1 and found[0].action.startswith(",".join(actions))
    if "delete" in actions and "create" in actions:
        assert found[0].action.endswith("(replace)")


@pytest.mark.parametrize("actions", [["create"], ["update"], ["no-op"], ["read"]])
@pytest.mark.parametrize("rtype", sorted(pg.DESTROY_GUARDED_TYPES))
def test_create_update_of_a_destroy_guarded_type_passes(rtype, actions):
    assert pg.find_guarded_changes(_plan((f"{rtype}.x", rtype, actions))) == []


def test_import_of_an_invited_account_passes():
    # README §6 apply 3: an invited account is imported; that is ordinary work, not a removal.
    plan = _plan(('aws_organizations_account.member["ai"]', "aws_organizations_account", ["no-op"]), importing=True)
    assert pg.find_guarded_changes(plan) == []


def test_destroy_guard_covers_the_high_risk_types_of_the_management_root():
    for rtype in ("aws_organizations_organization", "aws_organizations_account", "aws_organizations_policy",
                  "aws_organizations_policy_attachment", "aws_organizations_organizational_unit", "aws_cloudtrail",
                  "aws_ssoadmin_permission_set", "aws_ssoadmin_account_assignment", "aws_identitystore_user",
                  "aws_identitystore_group", "aws_identitystore_group_membership",
                  "aws_iam_organizations_features"):
        assert rtype in pg.DESTROY_GUARDED_TYPES, rtype
    assert not pg.DESTROY_GUARDED_TYPES & pg.GUARDED_TYPES


def test_every_destroy_guarded_type_exists_in_the_management_root():
    # Each listed type that this repo uses must be spelled as in the code (a typo would silently guard nothing).
    text = ""
    for root in ("management", "aa365"):
        d = os.path.join(REPO_ROOT, "accounts", root)
        for name in os.listdir(d):
            if name.endswith(".tf"):
                text += open(os.path.join(d, name), encoding="utf-8").read()
    used = set(re.findall(r'^resource "([a-z0-9_]+)"', text, re.M))
    for rtype in ("aws_organizations_organization", "aws_organizations_organizational_unit",
                  "aws_organizations_account", "aws_organizations_policy", "aws_organizations_policy_attachment",
                  "aws_iam_organizations_features", "aws_cloudtrail", "aws_ssoadmin_permission_set",
                  "aws_ssoadmin_account_assignment", "aws_ssoadmin_managed_policy_attachment",
                  "aws_identitystore_user", "aws_identitystore_group", "aws_identitystore_group_membership"):
        assert rtype in used, rtype


def test_cli_refuses_an_scp_detach_and_names_it(tmp_path):
    p = tmp_path / "plan.json"
    p.write_text(json.dumps(_plan(('aws_organizations_policy_attachment.scp["a:nonprod"]',
                                   "aws_organizations_policy_attachment", ["delete"]))), encoding="utf-8")
    res = _run(str(p))
    assert res.returncode == 1
    assert "aws_organizations_policy_attachment" in res.stderr and "REFUSED" in res.stderr


def _org_update(before: dict, after: dict, after_unknown: dict | None = None) -> dict:
    change = {"actions": ["update"], "before": before, "after": after, "after_unknown": after_unknown or {}}
    return {"format_version": "1.2", "planned_values": {}, "resource_changes": [
        {"address": "aws_organizations_organization.this", "type": "aws_organizations_organization",
         "change": change}]}


ORG_BEFORE = {"enabled_policy_types": ["SERVICE_CONTROL_POLICY"],
              "aws_service_access_principals": ["cloudtrail.amazonaws.com", "sso.amazonaws.com"]}


@pytest.mark.parametrize("after", [
    {"enabled_policy_types": [], "aws_service_access_principals": ORG_BEFORE["aws_service_access_principals"]},
    {"enabled_policy_types": ["SERVICE_CONTROL_POLICY"], "aws_service_access_principals": ["cloudtrail.amazonaws.com"]},
])
def test_organization_update_that_shrinks_is_refused(after):
    found = pg.find_guarded_changes(_org_update(ORG_BEFORE, after))
    assert len(found) == 1 and found[0].action.startswith("update (")


def test_organization_update_with_unknown_list_is_refused():
    found = pg.find_guarded_changes(_org_update(ORG_BEFORE, {"enabled_policy_types": ["SERVICE_CONTROL_POLICY"]},
                                                {"aws_service_access_principals": True}))
    assert [c.action for c in found] == ["update (aws_service_access_principals unknown)"]


def test_organization_update_that_only_adds_passes():
    after = {"enabled_policy_types": ["SERVICE_CONTROL_POLICY", "TAG_POLICY"],
             "aws_service_access_principals": ORG_BEFORE["aws_service_access_principals"] + ["account.amazonaws.com"]}
    assert pg.find_guarded_changes(_org_update(ORG_BEFORE, after)) == []


def _bucket_policy(actions, bucket):
    change = {"actions": actions, "before": {"bucket": bucket, "policy": "{}"}, "after": None}
    return {"format_version": "1.2", "planned_values": {}, "resource_changes": [
        {"address": "aws_s3_bucket_policy.x", "type": "aws_s3_bucket_policy", "change": change}]}


@pytest.mark.parametrize("bucket", ["aa-org-cloudtrail-111122223333", "aa-cis-dev-cloudtrail-logs-111122223333"])
@pytest.mark.parametrize("actions", [["delete"], ["delete", "create"], ["create", "delete"], ["forget"]])
def test_removing_a_trail_bucket_policy_is_refused(bucket, actions):
    found = pg.find_guarded_changes(_bucket_policy(actions, bucket))
    assert len(found) == 1 and found[0].type == "aws_s3_bucket_policy"


def test_other_bucket_policies_and_trail_policy_updates_pass():
    assert pg.find_guarded_changes(_bucket_policy(["delete"], "aa-cis-bronze-111122223333")) == []
    assert pg.find_guarded_changes(_bucket_policy(["update"], "aa-org-cloudtrail-111122223333")) == []


def test_identitystore_keys_are_redacted_in_the_report(tmp_path):
    p = tmp_path / "plan.json"
    p.write_text(json.dumps(_plan(('aws_identitystore_user.this["jane"]', "aws_identitystore_user", ["delete"]))),
                 encoding="utf-8")
    res = _run(str(p))
    assert res.returncode == 1
    assert "jane" not in res.stderr and "aws_identitystore_user.this[{key}]" in res.stderr
    assert pg.redact_address('aws_organizations_account.member["ai"]') == 'aws_organizations_account.member["ai"]'


# --- CLI ------------------------------------------------------------------------------------------


def test_cli_guarded_fixture_exits_non_zero_and_names_addresses():
    res = _run(_fixture("plan_guarded.json"))
    assert res.returncode == 1
    assert "REFUSED" in res.stderr
    assert "module.rds.aws_db_instance.replica" in res.stderr


@pytest.mark.parametrize("name", ["plan_clean.json", "plan_noop.json"])
def test_cli_clean_fixtures_exit_zero(name):
    res = _run(_fixture(name))
    assert res.returncode == 0, res.stderr
    assert "OK" in res.stdout


def test_cli_allow_reason_lets_guarded_changes_through_and_records_reason(tmp_path):
    summary = tmp_path / "summary.md"
    res = _run(_fixture("plan_guarded.json"), "--allow-reason=rotate the DB master password",
               "--summary", str(summary))
    assert res.returncode == 0
    text = summary.read_text(encoding="utf-8")
    assert "ALLOWED" in text and "rotate the DB master password" in text
    assert "random_password.regenerated" in text


def test_cli_blank_allow_reason_still_refuses():
    assert _run(_fixture("plan_guarded.json"), "--allow-reason=   ").returncode == 1


def test_cli_reason_starting_with_dash_is_accepted():
    assert _run(_fixture("plan_guarded.json"), "--allow-reason=-- planned rotation").returncode == 0


@pytest.mark.parametrize("content", ["", "[command]/usr/bin/terraform-bin show -json tfplan\n{}", "{"])
def test_cli_bad_json_fails_closed(tmp_path, content):
    p = tmp_path / "plan.json"
    p.write_text(content, encoding="utf-8")
    res = _run(str(p))
    assert res.returncode == 2
    assert "fail closed" in res.stderr


def test_cli_missing_file_fails_closed(tmp_path):
    assert _run(str(tmp_path / "nope.json")).returncode == 2


def test_report_never_contains_attribute_values(tmp_path):
    plan = _plan(("aws_secretsmanager_secret_version.s", "aws_secretsmanager_secret_version", ["update"]))
    plan["resource_changes"][0]["change"].update(
        {"before": {"secret_string": "OLD-SENTINEL"}, "after": {"secret_string": "NEW-SENTINEL"}}
    )
    p = tmp_path / "plan.json"
    p.write_text(json.dumps(plan), encoding="utf-8")
    res = _run(str(p))
    assert res.returncode == 1
    assert "SENTINEL" not in res.stdout + res.stderr


# --- workflow wiring ------------------------------------------------------------------------------


def _apply_steps() -> list[dict]:
    with open(APPLY_WORKFLOW, encoding="utf-8") as fh:
        wf = yaml.safe_load(fh)
    return wf["jobs"]["terraform-apply"]["steps"]


def _step(steps: list[dict], name: str) -> tuple[int, dict]:
    for i, step in enumerate(steps):
        if step.get("name") == name:
            return i, step
    raise AssertionError(f"step {name!r} missing from terraform-apply.yml")


def test_workflow_runs_the_guard_before_the_apply():
    steps = _apply_steps()
    gi, guard = _step(steps, "Plan guard")
    ai, apply = _step(steps, "Terraform Apply")
    assert gi < ai
    assert "tools/terraform/plan_guard.py" in guard["run"]
    # The apply must not run in self-test mode, nor with a failure/always() override that would
    # bypass a refused guard.
    assert "GUARD_SELFTEST != 'true'" in apply["if"]
    for word in ("always()", "failure()", "continue-on-error"):
        assert word not in str(apply.get("if", "")) and word not in apply
    assert "continue-on-error" not in guard


def test_workflow_selftest_feeds_the_guarded_fixture_and_skips_aws():
    steps = _apply_steps()
    _, select = _step(steps, "Select self-test plan")
    assert "tools/terraform/tests/fixtures/plan_guarded.json" in select["run"]
    for name in ("Configure AWS credentials (OIDC)", "Terraform Init", "Terraform Plan"):
        _, step = _step(steps, name)
        assert "GUARD_SELFTEST != 'true'" in step["if"], name


def test_workflow_dispatch_inputs_exist():
    with open(APPLY_WORKFLOW, encoding="utf-8") as fh:
        wf = yaml.safe_load(fh)
    on = wf.get("on", wf.get(True))  # PyYAML reads the bare key `on` as True
    inputs = on["workflow_dispatch"]["inputs"]
    assert inputs["allow_guarded"]["default"] is False
    assert inputs["guard_selftest"]["default"] is False
    assert "allow_reason" in inputs


# --- plan rules from lessons (AA-1425 slice C) -------------------------------------------------------------------
# Placeholder ARNs only (no account id): the guard compares them, it never prints them.

TG_OLD = "arn:aws:elasticloadbalancing:region:ACCOUNT:targetgroup/old-tg/placeholder"
TG_NEW = "arn:aws:elasticloadbalancing:region:ACCOUNT:targetgroup/new-tg/placeholder"
ACL = "arn:aws:wafv2:us-east-1:ACCOUNT:global/webacl/edge/placeholder"


def _rc(address: str, rtype: str, actions: list[str], before: dict | None = None, after: dict | None = None) -> dict:
    return {"address": address, "mode": "managed", "type": rtype,
            "change": {"actions": actions, "before": before, "after": after}}


def _plan_of(*rcs: dict) -> dict:
    return {"format_version": "1.2", "planned_values": {}, "resource_changes": list(rcs)}


@pytest.mark.parametrize("actions", [["create"], ["delete", "create"], ["create", "delete"]])
def test_kms_key_create_is_refused_with_the_local_apply_hint(actions):
    found = pg.find_guarded_changes(_plan_of(_rc("aws_kms_key.crm", "aws_kms_key", actions)))
    assert len(found) == 1 and found[0].type == "aws_kms_key"
    assert "local MFA apply -target=" in found[0].hint


@pytest.mark.parametrize("rtype,actions", [("aws_kms_alias", ["update"]), ("aws_kms_alias", ["create"]),
                                           ("aws_kms_key", ["update"]), ("aws_kms_key", ["no-op"])])
def test_kms_alias_changes_and_key_updates_pass(rtype, actions):
    assert pg.find_guarded_changes(_plan_of(_rc(f"{rtype}.crm", rtype, actions))) == []


def test_account_moving_ou_is_refused():
    rc = _rc('aws_organizations_account.member["nonprod"]', "aws_organizations_account", ["update"],
             before={"parent_id": "ou-placeholder-nonprod", "tags": {}},
             after={"parent_id": "ou-placeholder-transitional", "tags": {}})
    found = pg.find_guarded_changes(_plan_of(rc))
    assert [(c.type, c.action) for c in found] == [("aws_organizations_account", "update (parent_id changes)")]
    assert "tfvars" in found[0].hint


def test_account_tag_only_update_passes():
    rc = _rc('aws_organizations_account.member["nonprod"]', "aws_organizations_account", ["update"],
             before={"parent_id": "ou-placeholder-nonprod", "tags": {"a": "1"}},
             after={"parent_id": "ou-placeholder-nonprod", "tags": {"a": "2"}})
    assert pg.find_guarded_changes(_plan_of(rc)) == []


@pytest.mark.parametrize("path", ["login/ANY", "v1/items/*", "a/b/ANY"])
@pytest.mark.parametrize("actions", [["create"], ["update"], ["delete", "create"]])
def test_method_settings_with_any_or_star_is_refused(path, actions):
    rc = _rc('module.api.aws_api_gateway_method_settings.login["x"]', "aws_api_gateway_method_settings", actions,
             after={"method_path": path})
    found = pg.find_guarded_changes(_plan_of(rc))
    assert len(found) == 1 and "UpdateStage" in found[0].hint
    assert found[0].action.endswith(f"(method {path.rsplit('/', 1)[1]})")


@pytest.mark.parametrize("path", ["login/GET", "login/POST", "*/*", None])
def test_method_settings_with_one_method_or_whole_stage_passes(path):
    rc = _rc("aws_api_gateway_method_settings.s", "aws_api_gateway_method_settings", ["create"],
             after={"method_path": path} if path else {})
    assert pg.find_guarded_changes(_plan_of(rc)) == []


def _rule(forward_before: str, after_action: dict) -> dict:
    return _rc("aws_lb_listener_rule.legacy", "aws_lb_listener_rule", ["update"],
               before={"action": [{"type": "forward", "target_group_arn": forward_before, "forward": []}]},
               after={"action": [after_action]})


FIXED = {"type": "fixed-response", "target_group_arn": None, "fixed_response": [{"status_code": "410"}]}


@pytest.mark.parametrize("tg_actions", [["delete"], ["delete", "create"]])
def test_rule_update_away_from_a_target_group_deleted_in_the_same_plan_is_refused(tg_actions):
    plan = _plan_of(_rule(TG_OLD, FIXED),
                    _rc("aws_lb_target_group.legacy", "aws_lb_target_group", tg_actions, before={"arn": TG_OLD}))
    found = pg.find_guarded_changes(plan)
    assert [c.address for c in found] == ["aws_lb_listener_rule.legacy"]
    assert "apply -target=<the listener rule> first" in found[0].hint


def test_rule_update_alone_or_with_a_create_before_destroy_target_group_passes():
    assert pg.find_guarded_changes(_plan_of(_rule(TG_OLD, FIXED))) == []
    cbd = _rc("aws_lb_target_group.legacy", "aws_lb_target_group", ["create", "delete"], before={"arn": TG_OLD})
    assert pg.find_guarded_changes(_plan_of(_rule(TG_OLD, FIXED), cbd)) == []
    # Another target group deleted: the rule does not forward to it.
    other = _rc("aws_lb_target_group.other", "aws_lb_target_group", ["delete"], before={"arn": TG_NEW})
    assert pg.find_guarded_changes(_plan_of(_rule(TG_OLD, FIXED), other)) == []


def test_rule_forward_block_arns_count_and_a_kept_target_group_passes():
    before_fwd = {"type": "forward", "forward": [{"target_group": [{"arn": TG_OLD}, {"arn": TG_NEW}]}]}
    rule = _rc("aws_lb_listener_rule.w", "aws_lb_listener_rule", ["update"],
               before={"action": [before_fwd]}, after={"action": [{"type": "forward", "target_group_arn": TG_NEW}]})
    tg = _rc("aws_lb_target_group.old", "aws_lb_target_group", ["delete"], before={"arn": TG_OLD})
    assert len(pg.find_guarded_changes(_plan_of(rule, tg))) == 1
    kept = _rc("aws_lb_listener_rule.w", "aws_lb_listener_rule", ["update"],
               before={"action": [before_fwd]}, after={"action": [before_fwd]})
    assert pg.find_guarded_changes(_plan_of(kept, tg)) == []


def test_detaching_and_deleting_a_web_acl_in_one_plan_is_refused():
    plan = _plan_of(
        _rc("aws_cloudfront_distribution.web", "aws_cloudfront_distribution", ["update"],
            before={"web_acl_id": ACL}, after={"web_acl_id": ""}),
        _rc("aws_wafv2_web_acl.edge", "aws_wafv2_web_acl", ["delete"], before={"arn": ACL}),
    )
    found = pg.find_guarded_changes(plan)
    assert [c.address for c in found] == ["aws_cloudfront_distribution.web"]
    assert "wait until it is Deployed" in found[0].hint


def test_detaching_a_web_acl_alone_passes():
    plan = _plan_of(_rc("aws_cloudfront_distribution.web", "aws_cloudfront_distribution", ["update"],
                        before={"web_acl_id": ACL}, after={"web_acl_id": ""}))
    assert pg.find_guarded_changes(plan) == []


def test_cli_rule_refusal_prints_the_hint_and_no_arn(tmp_path):
    plan = _plan_of(_rule(TG_OLD, FIXED),
                    _rc("aws_lb_target_group.legacy", "aws_lb_target_group", ["delete"], before={"arn": TG_OLD}))
    p = tmp_path / "plan.json"
    p.write_text(json.dumps(plan), encoding="utf-8")
    res = _run(str(p))
    assert res.returncode == 1 and "REFUSED" in res.stderr
    assert "apply -target=<the listener rule> first" in res.stderr
    assert "placeholder" not in res.stderr
