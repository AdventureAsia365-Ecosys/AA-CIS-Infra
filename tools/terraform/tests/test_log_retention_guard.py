"""Tests of tools/terraform/log_retention_guard.py (S301): no CloudWatch log group is ever "Never expire".

Small Terraform folders are written to tmp_path (invented names, never applied); the fixture
fixtures/log_retention_bad/ is the red case for the command line. The last tests run the guard over this repo (it must
be clean) and check that it stays wired into the required "Terraform Plan (dev)" check before any credential.
Offline: no AWS (the live mode runs on a fake runner), no Terraform.
Run: python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_log_retention_guard.py
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import textwrap

import pytest
import yaml

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
import log_retention_guard as g  # noqa: E402

SCRIPT = os.path.join(HERE, "..", "log_retention_guard.py")
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
BAD_FIXTURE = os.path.join(HERE, "fixtures", "log_retention_bad")
PLAN_WF = os.path.join(REPO_ROOT, ".github", "workflows", "terraform-plan.yml")


def _repo(tmp_path, files: dict, allow: list | None = None):
    for rel, text in files.items():
        path = tmp_path / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(textwrap.dedent(text), encoding="utf-8")
    allow_path = tmp_path / "allow.json"
    allow_path.write_text(json.dumps({"lambdas": allow or []}), encoding="utf-8")
    return str(tmp_path), str(allow_path)


def _check(tmp_path, files: dict, allow: list | None = None):
    root, allow_path = _repo(tmp_path, files, allow)
    violations, _counts = g.static_violations(root, allowlist=allow_path)
    return violations


def _kinds(violations) -> list:
    return sorted(v.kind for v in violations)


def _group(name: str, retention: str | None, path: str = "/aws/demo/x") -> str:
    line = f"\n  retention_in_days = {retention}" if retention is not None else ""
    return f'resource "aws_cloudwatch_log_group" "{name}" {{\n  name = "{path}"{line}\n}}\n'


# --- retention_in_days -------------------------------------------------------------------------------------------------

def test_missing_retention_fails(tmp_path):
    v = _check(tmp_path, {"accounts/demo/main.tf": _group("a", None)})
    assert _kinds(v) == ["missing"] and "aws_cloudwatch_log_group.a" in v[0].where


@pytest.mark.parametrize("value,kind", [("0", "value"), ("13", "value"), ("30", None), ("365", None),
                                        ("30 # app logs", None), ("3653", None)])
def test_literal_retention(tmp_path, value, kind):
    v = _check(tmp_path, {"accounts/demo/main.tf": _group("a", value)})
    assert _kinds(v) == ([kind] if kind else [])


def test_retention_in_a_nested_block_does_not_count(tmp_path):
    body = 'resource "aws_cloudwatch_log_group" "a" {\n  name = "x"\n  tags = { retention_in_days = "30" }\n}\n'
    assert _kinds(_check(tmp_path, {"accounts/demo/main.tf": body})) == ["missing"]


@pytest.mark.parametrize("default,kind", [("30", None), ("0", "value"), ("null", "unresolved"), (None, "unresolved"),
                                          ('"30"', "unresolved")])
def test_var_default(tmp_path, default, kind):
    var = 'variable "days" {\n  type = number\n' + (f"  default = {default}\n" if default else "") + "}\n"
    v = _check(tmp_path, {"modules/m/main.tf": _group("a", "var.days"), "modules/m/variables.tf": var})
    assert _kinds(v) == ([kind] if kind else [])


def test_local_retention(tmp_path):
    files = {"accounts/demo/main.tf": "locals {\n  days = 30\n}\n" + _group("a", "local.days")}
    assert _check(tmp_path, files) == []
    files = {"accounts/demo/main.tf": "locals {\n  days = var.x > 1 ? 30 : 0\n}\n" + _group("a", "local.days")}
    assert _kinds(_check(tmp_path, files)) == ["unresolved"]


def test_expression_retention_is_unresolved(tmp_path):
    v = _check(tmp_path, {"accounts/demo/main.tf": _group("a", 'var.env == "dev" ? 30 : 365')})
    assert _kinds(v) == ["unresolved"]
    assert "literal or a var with a non-zero default" in v[0].detail


@pytest.mark.parametrize("passed,extra,kind", [
    (None, "", None),  # the module default (30) applies
    ("30", "", None),
    ("0", "", "value"),
    ("var.days", 'variable "days" {\n  default = 365\n}\n', None),
    ("var.days", 'variable "days" {\n  type = number\n}\n', "unresolved"),
    ("local.days", "locals {\n  days = 7\n}\n", None),
    ("max(1, 2)", "", "unresolved"),
])
def test_module_callers_are_checked(tmp_path, passed, extra, kind):
    call = 'module "logs" {\n  source = "../../modules/m"\n' + (f"  days = {passed}\n" if passed else "") + "}\n"
    files = {
        "modules/m/main.tf": _group("a", "var.days"),
        "modules/m/variables.tf": 'variable "days" {\n  default = 30\n}\n',
        "accounts/demo/main.tf": call + extra,
    }
    v = _check(tmp_path, files)
    assert _kinds(v) == ([kind] if kind else [])
    if kind:
        assert v[0].where.startswith("accounts/demo/main.tf:module.logs")


# --- Lambda log groups -------------------------------------------------------------------------------------------------

def _fn(name: str, fn_expr: str, extra: str = "") -> str:
    return f'resource "aws_lambda_function" "{name}" {{\n  function_name = {fn_expr}\n  role = "r"\n{extra}}}\n'


def test_lambda_without_log_group_fails(tmp_path):
    v = _check(tmp_path, {"accounts/demo/main.tf": _fn("f", '"demo-fn"')})
    assert _kinds(v) == ["lambda"] and "/aws/lambda/demo-fn" in v[0].detail


@pytest.mark.parametrize("group_name,fn_expr", [
    ("/aws/lambda/demo-fn", '"demo-fn"'),
    ("/aws/lambda/${local.fn}", "local.fn"),
    ("/aws/lambda/demo-fn", "local.fn"),  # local resolved on the Lambda side
    ("/aws/lambda/${local.prefix}-fn", '"${local.prefix}-fn"'),
    ("/aws/lambda/demo-fn", '"${local.prefix}-fn"'),  # local inside the template resolved
    ("/aws/lambda/${local.prefix}-${each.key}", '"${local.prefix}-${each.key}"'),
])
def test_lambda_matched_by_name(tmp_path, group_name, fn_expr):
    locals_ = 'locals {\n  prefix = "demo"\n  fn     = "${local.prefix}-fn"\n}\n'
    files = {"accounts/demo/main.tf": locals_ + _group("lg", "30", group_name) + _fn("f", fn_expr)}
    assert _check(tmp_path, files) == []


def test_lambda_with_other_name_fails(tmp_path):
    files = {"accounts/demo/main.tf": _group("lg", "30", "/aws/lambda/demo-other") + _fn("f", '"demo-fn"')}
    assert _kinds(_check(tmp_path, files)) == ["lambda"]


def test_lambda_in_another_folder_is_not_covered(tmp_path):
    files = {"accounts/demo/main.tf": _group("lg", "30", "/aws/lambda/demo-fn"),
             "modules/m/main.tf": _fn("f", '"demo-fn"')}
    assert _kinds(_check(tmp_path, files)) == ["lambda"]


def test_logging_config_pointing_at_a_group(tmp_path):
    extra = "  logging_config {\n    log_format = \"JSON\"\n    log_group  = aws_cloudwatch_log_group.lg.name\n  }\n"
    files = {"accounts/demo/main.tf": _group("lg", "30", "/custom/demo") + _fn("f", '"demo-fn"', extra)}
    assert _check(tmp_path, files) == []


# --- allowlist ---------------------------------------------------------------------------------------------------------

CROSS = {"accounts/demo/main.tf": _group("lg", "30", "/aws/lambda/${each.value}"),
         "modules/m/main.tf": _fn("f", '"demo-fn"')}
REASON = "the root creates the group from the module output"


def test_allowlist_covers_a_cross_folder_lambda(tmp_path):
    allow = [{"lambda": "modules/m:aws_lambda_function.f", "covered_by": "accounts/demo:aws_cloudwatch_log_group.lg",
              "reason": REASON}]
    assert _check(tmp_path, CROSS, allow) == []


@pytest.mark.parametrize("entry,needle", [
    ({"lambda": "modules/m:aws_lambda_function.gone", "covered_by": "accounts/demo:aws_cloudwatch_log_group.lg",
      "reason": REASON}, "stale entry"),
    ({"lambda": "modules/m:aws_lambda_function.f", "covered_by": "accounts/demo:aws_cloudwatch_log_group.nope",
      "reason": REASON}, "is not an aws_cloudwatch_log_group"),
    ({"lambda": "modules/m:aws_lambda_function.f", "covered_by": "accounts/demo:aws_cloudwatch_log_group.lg",
      "reason": "short"}, "at least 20"),
])
def test_allowlist_entries_are_checked(tmp_path, entry, needle):
    v = _check(tmp_path, CROSS, [entry])
    assert "allowlist" in _kinds(v) and any(needle in x.detail for x in v), v


def test_allowlist_entry_not_needed_fails(tmp_path):
    files = {"accounts/demo/main.tf": _group("lg", "30", "/aws/lambda/demo-fn") + _fn("f", '"demo-fn"')}
    allow = [{"lambda": "accounts/demo:aws_lambda_function.f", "covered_by": "accounts/demo:aws_cloudwatch_log_group.lg",
              "reason": REASON}]
    v = _check(tmp_path, files, allow)
    assert _kinds(v) == ["allowlist"] and "remove the entry" in v[0].detail


def test_covering_group_retention_is_still_checked(tmp_path):
    files = dict(CROSS, **{"accounts/demo/main.tf": _group("lg", None, "/aws/lambda/${each.value}")})
    allow = [{"lambda": "modules/m:aws_lambda_function.f", "covered_by": "accounts/demo:aws_cloudwatch_log_group.lg",
              "reason": REASON}]
    assert _kinds(_check(tmp_path, files, allow)) == ["missing"]


def test_bad_allowlist_json_fails_closed(tmp_path):
    root, allow = _repo(tmp_path, {"accounts/demo/main.tf": _group("a", "30")})
    with open(allow, "w", encoding="utf-8") as fh:
        fh.write("{not json")
    assert g.main(["--repo-root", root, "--allowlist", allow]) == 2


# --- live (read-only, fake runner) -------------------------------------------------------------------------------------

def _runner(groups_by_region: dict, calls: list):
    def run(args):
        calls.append(args)
        return groups_by_region[args[args.index("--region") + 1]]
    return run


def test_live_flags_groups_without_retention(capsys):
    calls = []
    data = {"us-west-1": [{"name": "/aws/lambda/a", "days": 30}, {"name": "/aws/lambda/b", "days": None}],
            "us-east-1": []}
    assert g.main(["--live", "--region", "us-west-1", "--region", "us-east-1"], runner=_runner(data, calls)) == 1
    err = capsys.readouterr().err
    assert "us-west-1:/aws/lambda/b" in err and "/aws/lambda/a`" not in err
    assert all(c[:2] == ["logs", "describe-log-groups"] for c in calls) and len(calls) == 2


def test_live_clean(capsys):
    data = {"us-west-1": [{"name": "/aws/rds/x", "days": 365}]}
    assert g.main(["--live", "--region", "us-west-1"], runner=_runner(data, [])) == 0
    assert "every live log group has a retention" in capsys.readouterr().out


def test_live_default_regions_come_from_the_roots():
    regions = g.repo_regions(REPO_ROOT)
    assert "us-west-1" in regions and "us-east-1" in regions


# --- this repo ---------------------------------------------------------------------------------------------------------

def test_cli_refuses_the_bad_fixture():
    res = subprocess.run([sys.executable, "-B", SCRIPT, "--repo-root", BAD_FIXTURE], capture_output=True, text=True)
    assert res.returncode == 1, res.stdout + res.stderr
    assert "aws_cloudwatch_log_group.no_retention` (missing)" in res.stderr
    assert "aws_lambda_function.uncovered` (lambda)" in res.stderr
    assert "aws_lambda_function.covered`" not in res.stderr
    assert "FAILED: 2 problem(s)" in res.stderr  # the fixture has no allowlist file: none applies


def test_repo_is_clean():
    res = subprocess.run([sys.executable, "-B", SCRIPT], capture_output=True, text=True, cwd=REPO_ROOT)
    assert res.returncode == 0, res.stdout + res.stderr
    violations, counts = g.static_violations(REPO_ROOT)
    assert violations == [] and counts["log_groups"] > 0 and counts["lambdas"] > 0


def test_wired_into_the_required_plan_check_before_credentials():
    with open(PLAN_WF, encoding="utf-8") as fh:
        wf = yaml.safe_load(fh)
    job = wf["jobs"]["terraform-plan"]
    assert job["name"] == "Terraform Plan (dev)"  # the ruleset's required check
    names = [s.get("name", "") for s in job["steps"]]
    step = job["steps"][names.index("Log group retention guard (static)")]
    assert "tools/terraform/log_retention_guard.py" in step["run"] and "--live" not in step["run"]
    assert "continue-on-error" not in step and "if" not in step
    assert names.index("Log group retention guard (static)") < names.index("Configure AWS credentials (OIDC)")
