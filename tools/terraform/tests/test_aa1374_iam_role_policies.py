"""AA-1374 (S304): tests for tools/terraform/iam_role_policies.py and the CIS task role's managed policies.

1. Normalization: a policy becomes (effect, action, resource, condition) atoms; Sids, list order, action case and
   condition order do not matter; NotAction / NotResource lists stay whole.
2. plan-diff: an inline policy moved into a customer managed policy (ARN known only after apply, found through the
   configuration reference, also under a module and with count) reads as equal; a dropped resource, a widened action, a
   changed condition or a dropped Deny reads as different; an attachment that cannot be resolved is "not comparable".
3. size: the inline total and each customer managed policy against 90 % of their limits, the attached-policy quota,
   gated roles fail, report-only roles warn, a policy known only after apply is listed and not counted; the output
   carries no policy text and no account ID.
4. snapshot / compare with a fake `aws` runner (URL-encoded documents, AWS managed policies by ARN).
5. The repo: the four moved policies are customer managed and attached, none is inline any more, the CI step runs in
   the required plan job before the step that deletes the plan, and the CIS role names match the default gate.

Offline: synthetic plan JSON, no Terraform, no AWS. Run from the repo root:
    python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1374_iam_role_policies.py
"""
from __future__ import annotations

import copy
import json
import os
import re
import sys
import urllib.parse
from pathlib import Path

import pytest
import yaml

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))

import iam_role_policies as irp  # noqa: E402

ROOT = Path(HERE).resolve().parents[2]
PLAN_WF = ROOT / ".github" / "workflows" / "terraform-plan.yml"
ECS_MAIN = (ROOT / "modules" / "ecs" / "main.tf").read_text(encoding="utf-8")
ALERTS = (ROOT / "accounts" / "aa365" / "alert_recipients.tf").read_text(encoding="utf-8")
ACCOUNT = "111122223333"  # the AWS documentation example account
ROLE = "aa-cis-dev-ecs-task-role"
BUCKET = "arn:aws:s3:::example-bronze-bucket"

POLICY_A = {"Version": "2012-10-17", "Statement": [
    {"Sid": "ReadBronze", "Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject"], "Resource": f"{BUCKET}/*"},
    {"Sid": "DenyDocs", "Effect": "Deny", "Action": "s3:PutObject", "Resource": f"{BUCKET}/docs/*"},
    {"Sid": "Subscribe", "Effect": "Allow", "Action": "sns:Subscribe",
     "Resource": f"arn:aws:sns:us-west-1:{ACCOUNT}:example-alerts",
     "Condition": {"StringEquals": {"sns:Protocol": ["email"]}}},
]}
POLICY_B = {"Version": "2012-10-17", "Statement": [
    {"Effect": "Allow", "Action": "ce:GetCostAndUsage", "Resource": "*"},
]}
SSM = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"


def _j(doc) -> str:
    return json.dumps(doc)


# ── synthetic plans ────────────────────────────────────────────────────────────────────────────────────────────────


def _res(address, rtype, values, index=None):
    r = {"address": address, "mode": "managed", "type": rtype, "name": address.split(".")[-1].split("[")[0],
         "values": values}
    if index is not None:
        r["index"] = index
    return r


def _role():
    return _res("module.ecs.aws_iam_role.ecs_task", "aws_iam_role", {"name": ROLE})


def _ssm_attachment():
    return _res("module.ecs.aws_iam_role_policy_attachment.ecs_task_ssm", "aws_iam_role_policy_attachment",
                {"role": ROLE, "policy_arn": SSM})


def _plan(prior: list[dict], after: list[dict], config_resources: dict[str, list[dict]] | None = None) -> dict:
    def module_tree(resources):
        root = [r for r in resources if not r["address"].startswith("module.")]
        ecs = [r for r in resources if r["address"].startswith("module.ecs.")]
        return {"resources": root, "child_modules": [{"address": "module.ecs", "resources": ecs}]}

    cfg = config_resources or {}
    return {
        "format_version": "1.2",
        "prior_state": {"values": {"root_module": module_tree(prior)}},
        "planned_values": {"root_module": module_tree(after)},
        "configuration": {"root_module": {
            "resources": cfg.get("", []),
            "module_calls": {"ecs": {"module": {"resources": cfg.get("module.ecs", [])}}},
        }},
    }


def _attach_cfg(name, ref):
    return {"address": f"aws_iam_role_policy_attachment.{name}", "type": "aws_iam_role_policy_attachment",
            "name": name, "expressions": {"policy_arn": {"references": [ref + ".arn", ref]}}}


def _moved_plan(after_a=POLICY_A, after_b=POLICY_B):
    """Before: two inline policies. After: the same texts as two customer managed policies (one under count, one at
    the root), ARNs unknown at plan time."""
    prior = [
        _role(), _ssm_attachment(),
        _res("module.ecs.aws_iam_role_policy.ecs_task_policy", "aws_iam_role_policy",
             {"role": ROLE, "name": "aa-cis-dev-ecs-task-policy", "policy": _j(POLICY_A)}),
        _res("aws_iam_role_policy.cis_cost", "aws_iam_role_policy",
             {"role": ROLE, "name": "aa-cis-dev-cost", "policy": _j(POLICY_B)}),
    ]
    after = [
        _role(), _ssm_attachment(),
        _res("module.ecs.aws_iam_policy.ecs_task_policy[0]", "aws_iam_policy",
             {"name": "aa-cis-dev-ecs-task-policy", "policy": _j(after_a)}, index=0),
        _res("module.ecs.aws_iam_role_policy_attachment.ecs_task_policy[0]", "aws_iam_role_policy_attachment",
             {"role": ROLE}, index=0),
        _res("aws_iam_policy.cis_cost", "aws_iam_policy", {"name": "aa-cis-dev-cost", "policy": _j(after_b)}),
        _res("aws_iam_role_policy_attachment.cis_cost", "aws_iam_role_policy_attachment", {"role": ROLE}),
    ]
    cfg = {"module.ecs": [_attach_cfg("ecs_task_policy", "aws_iam_policy.ecs_task_policy[0]")],
           "": [_attach_cfg("cis_cost", "aws_iam_policy.cis_cost")]}
    return _plan(prior, after, cfg)


def _write(tmp_path, name, data) -> str:
    p = tmp_path / name
    p.write_text(json.dumps(data), encoding="utf-8")
    return str(p)


# ── 1. normalization ───────────────────────────────────────────────────────────────────────────────────────────────


def test_atoms_ignore_sid_order_and_action_case():
    a = irp.atoms(POLICY_A)
    shuffled = copy.deepcopy(POLICY_A)
    shuffled["Statement"].reverse()
    shuffled["Statement"][2]["Action"] = ["S3:PUTOBJECT", "s3:GetObject"]
    for st in shuffled["Statement"]:
        st.pop("Sid", None)
    assert irp.atoms(shuffled) == a
    assert len(a) == 4  # 2 actions x 1 resource + 1 deny + 1 subscribe


def test_atoms_split_actions_and_resources_into_pairs():
    merged = {"Version": "2012-10-17", "Statement": [
        {"Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject"], "Resource": [f"{BUCKET}/a/*", f"{BUCKET}/b/*"]}]}
    split = {"Version": "2012-10-17", "Statement": [
        {"Effect": "Allow", "Action": a, "Resource": r}
        for a in ("s3:GetObject", "s3:PutObject") for r in (f"{BUCKET}/a/*", f"{BUCKET}/b/*")]}
    assert irp.atoms(merged) == irp.atoms(split)


def test_condition_is_compared_whole_and_order_free():
    a = {"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Action": "ses:SendEmail", "Resource": "*",
         "Condition": {"StringEquals": {"ses:FromAddress": ["x@example.com"]}, "Bool": {"aws:SecureTransport": True}}}]}
    b = {"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Action": "ses:SendEmail", "Resource": "*",
         "Condition": {"Bool": {"AWS:SecureTransport": "true"}, "StringEquals": {"ses:FromAddress": "x@example.com"}}}]}
    assert irp.atoms(a) == irp.atoms(b)
    c = copy.deepcopy(a)
    del c["Statement"][0]["Condition"]["Bool"]
    assert irp.atoms(a) != irp.atoms(c)


def test_not_action_and_not_resource_stay_whole():
    doc = {"Version": "2012-10-17", "Statement": [
        {"Effect": "Deny", "NotAction": ["cognito-idp:ListUsers", "cognito-idp:AdminGetUser"], "Resource": "*"},
        {"Effect": "Deny", "Action": "s3:GetObject", "NotResource": [f"{BUCKET}/b/*", f"{BUCKET}/a/*"]}]}
    atoms = irp.atoms(doc)
    assert len(atoms) == 2
    narrower = copy.deepcopy(doc)
    narrower["Statement"][0]["NotAction"] = ["cognito-idp:ListUsers"]
    assert irp.atoms(narrower) != atoms


def test_bad_documents_are_refused():
    for bad in ("not json", {"Statement": [{"Action": "s3:GetObject", "Resource": "*"}]},
                {"Statement": [{"Effect": "Allow", "Resource": "*"}]}):
        with pytest.raises(irp.InputError):
            irp.atoms(bad)


def test_minified_size_ignores_white_space():
    pretty = json.dumps(POLICY_A, indent=4)
    assert irp.minified_size(pretty) == irp.minified_size(POLICY_A) == len(json.dumps(POLICY_A, separators=(",", ":")))


# ── 2. plan-diff ───────────────────────────────────────────────────────────────────────────────────────────────────


def test_a_move_from_inline_to_managed_is_equal(tmp_path, capsys):
    path = _write(tmp_path, "plan.json", _moved_plan())
    assert irp.main(["plan-diff", path, "--role", ROLE]) == 0
    assert "**equal**" in capsys.readouterr().out


def test_the_resolution_follows_config_references():
    plan = _moved_plan()
    _, after = irp._plan_sides(plan)
    rp = irp.from_values(after, ROLE, plan)
    assert not rp.unresolved and not rp.inline
    assert set(rp.managed) == {SSM, "module.ecs.aws_iam_policy.ecs_task_policy[0]", "aws_iam_policy.cis_cost"}
    assert rp.managed[SSM] is None


@pytest.mark.parametrize("change", ["drop_resource", "widen_action", "change_condition", "drop_deny"])
def test_a_changed_grant_is_different(tmp_path, capsys, change):
    doc = copy.deepcopy(POLICY_A)
    if change == "drop_resource":
        doc["Statement"][2]["Resource"] = f"arn:aws:sns:us-west-1:{ACCOUNT}:example-other"
    elif change == "widen_action":
        doc["Statement"][0]["Action"].append("s3:DeleteObject")
    elif change == "change_condition":
        doc["Statement"][2]["Condition"]["StringEquals"]["sns:Protocol"] = ["email", "https"]
    else:
        del doc["Statement"][1]
    path = _write(tmp_path, "plan.json", _moved_plan(after_a=doc))
    assert irp.main(["plan-diff", path, "--role", ROLE]) == 1
    out = capsys.readouterr().out
    assert "**different**" in out
    assert ACCOUNT not in out
    assert irp.main(["plan-diff", path, "--role", ROLE, "--report-only"]) == 0


def test_an_unresolved_attachment_is_not_comparable(tmp_path):
    plan = _moved_plan()
    plan["configuration"]["root_module"]["resources"] = []  # no reference for the root attachment
    path = _write(tmp_path, "plan.json", plan)
    assert irp.main(["plan-diff", path, "--role", ROLE]) == 2
    assert irp.main(["plan-diff", path, "--role", ROLE, "--report-only"]) == 0


def test_a_policy_text_unknown_at_plan_time_is_not_comparable(tmp_path):
    plan = _moved_plan()
    for r in plan["planned_values"]["root_module"]["resources"]:
        if r["type"] == "aws_iam_policy":
            del r["values"]["policy"]
    assert irp.main(["plan-diff", _write(tmp_path, "plan.json", plan), "--role", ROLE]) == 2


def test_known_policy_arns_resolve_without_configuration():
    arn = f"arn:aws:iam::{ACCOUNT}:policy/aa-cis-dev-ecs-task-data-access"
    resources = [
        _res("module.ecs.aws_iam_policy.ecs_task_data_access", "aws_iam_policy", {"arn": arn, "policy": _j(POLICY_B)}),
        _res("module.ecs.aws_iam_role_policy_attachment.ecs_task_data_access", "aws_iam_role_policy_attachment",
             {"role": ROLE, "policy_arn": arn}),
        _res("module.ecs.aws_iam_role_policy_attachment.other", "aws_iam_role_policy_attachment",
             {"role": "someone-else", "policy_arn": arn}),
    ]
    rp = irp.from_values(resources, ROLE)
    assert rp.managed == {arn: _j(POLICY_B)} and not rp.unresolved
    # a customer managed policy that is not in the plan cannot be read: unresolved, never silently skipped
    rp = irp.from_values(resources[1:2] + [], ROLE)
    assert rp.unresolved == ["module.ecs.aws_iam_role_policy_attachment.ecs_task_data_access"]


# ── 3. size ────────────────────────────────────────────────────────────────────────────────────────────────────────


def _big_doc(chars: int, prefix: str = "x") -> str:
    """An Allow policy whose minified size is exactly `chars`."""
    base = {"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Action": "s3:GetObject",
                                                    "Resource": f"{BUCKET}/"}]}
    pad = chars - irp.minified_size(base)
    assert pad >= 0
    base["Statement"][0]["Resource"] = f"{BUCKET}/{prefix * pad}"
    text = json.dumps(base)
    assert irp.minified_size(text) == chars
    return text


def _size_plan(inline_sizes, managed_sizes=(), role=ROLE, extra_aws=0, unknown_managed=False):
    after = [_res("module.ecs.aws_iam_role.r", "aws_iam_role", {"name": role})]
    for i, n in enumerate(inline_sizes):
        after.append(_res(f"module.ecs.aws_iam_role_policy.p{i}", "aws_iam_role_policy",
                          {"role": role, "name": f"inline-{i}", "policy": _big_doc(n)}))
    for i, n in enumerate(managed_sizes):
        arn = f"arn:aws:iam::{ACCOUNT}:policy/managed-{i}"
        after.append(_res(f"module.ecs.aws_iam_policy.m{i}", "aws_iam_policy", {"arn": arn, "policy": _big_doc(n)}))
        after.append(_res(f"module.ecs.aws_iam_role_policy_attachment.m{i}", "aws_iam_role_policy_attachment",
                          {"role": role, "policy_arn": arn}))
    for i in range(extra_aws):
        after.append(_res(f"module.ecs.aws_iam_role_policy_attachment.aws{i}", "aws_iam_role_policy_attachment",
                          {"role": role, "policy_arn": f"arn:aws:iam::aws:policy/Example{i}"}))
    cfg = {}
    if unknown_managed:
        after.append(_res("module.ecs.aws_iam_policy.new", "aws_iam_policy", {"name": "new"}))
        after.append(_res("module.ecs.aws_iam_role_policy_attachment.new", "aws_iam_role_policy_attachment",
                          {"role": role}))
        cfg = {"module.ecs": [_attach_cfg("new", "aws_iam_policy.new")]}
    return _plan([], after, cfg)


@pytest.mark.parametrize("inline_sizes,managed_sizes,expected", [
    ((3000, 2000), (2600, 5000), 0),          # 49 % inline, 81 % managed
    ((5000, 4216), (), 0),                    # exactly 90 % (9,216) is still fine
    ((5000, 4217), (), 1),                    # one character over 90 % of 10,240
    ((1000,), (5529,), 0),                    # 90 % of 6,144 = 5,529
    ((1000,), (5530,), 1),
])
def test_size_gate_at_ninety_percent(tmp_path, inline_sizes, managed_sizes, expected):
    path = _write(tmp_path, "plan.json", _size_plan(inline_sizes, managed_sizes))
    assert irp.main(["size", path]) == expected


def test_the_ratio_is_an_option(tmp_path):
    path = _write(tmp_path, "plan.json", _size_plan((5000, 4217)))
    assert irp.main(["size", path, "--max-ratio", "0.95"]) == 0
    assert irp.main(["size", path, "--max-ratio", "1.5"]) == 2


def test_attached_quota(tmp_path):
    assert irp.main(["size", _write(tmp_path, "a.json", _size_plan((200,), (200,) * 2, extra_aws=8))]) == 0
    assert irp.main(["size", _write(tmp_path, "b.json", _size_plan((200,), (200,) * 2, extra_aws=9))]) == 1


def test_report_only_roles_warn_and_pass(tmp_path, capsys):
    path = _write(tmp_path, "plan.json", _size_plan((9000, 1000), role="aa-booking-dev-ecs-task-role"))
    # no gated role in the plan at all is an error (a renamed role must not switch the guard off silently)
    assert irp.main(["size", path]) == 1
    plan = _size_plan((9000, 1000), role="aa-booking-dev-ecs-task-role")
    plan["planned_values"]["root_module"]["child_modules"][0]["resources"] += \
        _size_plan((200,))["planned_values"]["root_module"]["child_modules"][0]["resources"]
    capsys.readouterr()
    assert irp.main(["size", _write(tmp_path, "both.json", plan)]) == 0
    captured = capsys.readouterr()
    assert "::warning title=IAM role policy size::aa-booking-dev-ecs-task-role" in captured.err
    assert "| warning |" in captured.out


def test_known_after_apply_is_listed_not_counted(tmp_path, capsys):
    path = _write(tmp_path, "plan.json", _size_plan((1000,), unknown_managed=True))
    assert irp.main(["size", path]) == 0
    assert "known after apply" in capsys.readouterr().out


def test_size_output_has_no_policy_text_or_account(tmp_path, capsys):
    path = _write(tmp_path, "plan.json", _size_plan((5000, 4217), (5530,)))
    summary = tmp_path / "summary.md"
    assert irp.main(["size", path, "--summary", str(summary)]) == 1
    captured = capsys.readouterr()
    for text in (captured.out, captured.err, summary.read_text(encoding="utf-8")):
        assert ACCOUNT not in text
        assert "s3:GetObject" not in text and "example-bronze-bucket" not in text
    assert "managed-0" in captured.out and "FAIL" in captured.out


def test_size_of_a_snapshot(tmp_path):
    snap = {"role": ROLE, "inline": {"a": _big_doc(9300)}, "managed": {SSM: None}}
    assert irp.main(["size", _write(tmp_path, "s.json", snap)]) == 1
    snap["inline"]["a"] = _big_doc(9000)
    assert irp.main(["size", _write(tmp_path, "s.json", snap)]) == 0


# ── 4. snapshot / compare ──────────────────────────────────────────────────────────────────────────────────────────


class FakeAws:
    def __init__(self, inline: dict, managed: dict):
        self.inline, self.managed, self.calls = inline, managed, []

    def __call__(self, args):
        self.calls.append(args)
        op = args[1]
        val = dict(zip(args[2::2], args[3::2]))
        if op == "list-role-policies":
            return json.dumps({"PolicyNames": list(self.inline)})
        if op == "get-role-policy":
            return json.dumps({"PolicyDocument": urllib.parse.quote(self.inline[val["--policy-name"]])})
        if op == "list-attached-role-policies":
            return json.dumps({"AttachedPolicies": [{"PolicyArn": a} for a in self.managed]})
        if op == "get-policy":
            return json.dumps({"Policy": {"DefaultVersionId": "v3"}})
        if op == "get-policy-version":
            assert val["--version-id"] == "v3"
            return json.dumps({"PolicyVersion": {"Document": json.loads(self.managed[val["--policy-arn"]])}})
        raise AssertionError(args)


def test_snapshot_before_and_after_a_move_compare_equal(tmp_path, capsys):
    arn_a = f"arn:aws:iam::{ACCOUNT}:policy/aa-cis-dev-ecs-task-policy"
    before = FakeAws({"aa-cis-dev-ecs-task-policy": _j(POLICY_A), "cost": _j(POLICY_B)}, {SSM: None})
    after = FakeAws({"cost": _j(POLICY_B)}, {SSM: None, arn_a: _j(POLICY_A)})
    b, a = str(tmp_path / "b.json"), str(tmp_path / "a.json")
    assert irp.main(["snapshot", "--role", ROLE, "--out", b, "--profile", "p"], run=before) == 0
    assert irp.main(["snapshot", "--role", ROLE, "--out", a, "--profile", "p"], run=after) == 0
    assert all(c[0] == "iam" and c[1].startswith(("list-", "get-")) for c in before.calls + after.calls)  # read only
    assert all("--profile" in c and "--region" in c for c in before.calls)
    assert not any(c[1] in ("get-policy", "get-policy-version") and SSM in c for c in after.calls)
    assert irp.main(["compare", b, a]) == 0
    assert (tmp_path / "a.json").stat().st_mode & 0o077 == 0
    # and a dropped Deny is caught
    doc = copy.deepcopy(POLICY_A)
    del doc["Statement"][1]
    worse = FakeAws({"cost": _j(POLICY_B)}, {SSM: None, arn_a: _j(doc)})
    w = str(tmp_path / "w.json")
    assert irp.main(["snapshot", "--role", ROLE, "--out", w], run=worse) == 0
    capsys.readouterr()
    assert irp.main(["compare", b, w]) == 1
    out = capsys.readouterr().out
    assert "Removed:" in out and "Deny Action s3:putobject" in out and ACCOUNT not in out


def test_compare_refuses_two_roles(tmp_path):
    a = _write(tmp_path, "a.json", {"role": "r1", "inline": {}, "managed": {}})
    b = _write(tmp_path, "b.json", {"role": "r2", "inline": {}, "managed": {}})
    assert irp.main(["compare", a, b]) == 2


def test_compare_a_snapshot_with_a_plan(tmp_path):
    snap = _write(tmp_path, "s.json", {"role": ROLE, "inline": {"a": _j(POLICY_A), "b": _j(POLICY_B)},
                                       "managed": {SSM: None}})
    plan = _write(tmp_path, "p.json", _moved_plan())
    assert irp.main(["compare", snap, plan, "--role", ROLE]) == 0


# ── 5. the repo ────────────────────────────────────────────────────────────────────────────────────────────────────

MOVED = {
    ECS_MAIN: ("ecs_task_policy", "ecs_task_tripplanner_custom_domain", "ecs_task_infra_status_readonly"),
    ALERTS: ("cis_ecs_task_alert_recipients",),
}


def _block(text: str, kind: str, name: str) -> str:
    m = re.search(rf'^resource "{kind}" "{name}" \{{', text, re.M)
    assert m, f"{kind}.{name} not found"
    depth = 0
    for j in range(text.index("{", m.start()), len(text)):
        depth += {"{": 1, "}": -1}.get(text[j], 0)
        if depth == 0:
            return text[m.start(): j + 1]
    raise AssertionError("unbalanced")


def test_moved_policies_are_customer_managed_and_attached():
    for text, names in MOVED.items():
        for name in names:
            assert f'resource "aws_iam_role_policy" "{name}"' not in text, name
            pol = _block(text, "aws_iam_policy", name)
            assert re.search(r'Component\s*=\s*"security"', pol), name
            assert "Local MFA apply only." in pol, name
            att = _block(text, "aws_iam_role_policy_attachment", name)
            assert re.search(rf"policy_arn\s*=\s*aws_iam_policy\.{name}(\[0\])?\.arn", att), name
            assert re.search(r"role\s*=\s*(aws_iam_role\.ecs_task\.name|module\.ecs\.task_role_name)", att), name
            # a count on the policy is mirrored on its attachment
            has_count = re.compile(r"^\s*count\s*=", re.M)
            assert bool(has_count.search(pol)) == bool(has_count.search(att)), name


def test_inline_policy_names_are_kept_on_the_managed_policies():
    assert 'name        = "${local.name_prefix}-ecs-task-policy"' in ECS_MAIN
    assert 'name        = "${local.name_prefix}-ecs-task-tripplanner-custom-domain"' in ECS_MAIN
    assert 'name        = "${local.name_prefix}-ecs-task-infra-status-readonly"' in ECS_MAIN
    assert 'name        = "aa-cis-${var.environment}-ecs-alert-recipients"' in ALERTS


def test_default_gate_matches_the_cis_task_and_execution_roles():
    assert 'name_prefix = "${var.project}-${var.environment}"' in ECS_MAIN
    assert 'name                 = "${local.name_prefix}-ecs-task-role"' in ECS_MAIN
    assert 'name                 = "${local.name_prefix}-ecs-execution-role"' in ECS_MAIN
    gate = re.compile(irp.DEFAULT_GATE)
    for role in ("aa-cis-dev-ecs-task-role", "aa-cis-dev-ecs-execution-role", "aa-cis-prod-ecs-task-role"):
        assert gate.search(role), role
    for role in ("aa-booking-dev-ecs-task-role", "aa-cis-dev-other-role"):
        assert not gate.search(role), role
    assert re.search(irp.DEFAULT_REPORT, "aa-booking-dev-ecs-task-role")


def test_step_runs_in_the_required_plan_job_before_the_plan_is_deleted():
    wf = yaml.safe_load(PLAN_WF.read_text(encoding="utf-8"))
    job = next(j for j in wf["jobs"].values() if j.get("name") == "Terraform Plan (dev)")
    names = [s.get("name") for s in job["steps"]]
    i = names.index("IAM role policy size guard")
    assert names.index("Terraform Plan") < i < names.index("IAM policy validation")
    step = job["steps"][i]
    assert step.get("if") == "${{ !cancelled() }}"
    run = step["run"]
    assert "iam_role_policies.py\" size \"$J\"" in run and "--summary" in run
    assert "umask 077" in run and "trap 'rm -f \"$J\"' EXIT" in run
    assert "tfplan' EXIT" not in run, "this step must not delete the plan the next step reads"
