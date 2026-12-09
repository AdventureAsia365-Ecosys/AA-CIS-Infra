"""Tests of tools/terraform/backup_retention_guard.py (AA-1265): no copy of tenant data outlives the erasure promise.

Small Terraform folders are written to tmp_path (invented names, never applied). The last tests run the guard over this
repo (it must be clean), hold the Terraform values this issue set, and check that the guard stays wired into the
required "Terraform Plan (dev)" check before any credential and into scripts/pre-push.sh.
Offline: no AWS (the live mode runs on a fake runner), no Terraform.
Run: python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1265_backup_retention_guard.py
"""
from __future__ import annotations

import json
import os
import re
import sys
import textwrap
from datetime import datetime, timezone

import pytest
import yaml

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
import backup_retention_guard as g  # noqa: E402

REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
PLAN_WF = os.path.join(REPO_ROOT, ".github", "workflows", "terraform-plan.yml")
PRE_PUSH = os.path.join(REPO_ROOT, "scripts", "pre-push.sh")
NOW = datetime(2026, 12, 4, 6, 0, tzinfo=timezone.utc)

REGISTRY = {
    "promise_days": 35,
    "ceiling_days": 30,
    "rds": {"folder": "modules/db", "resource": "main", "live_instance": "demo-db"},
    "snapshot_expiry": {"file": "accounts/demo/expiry.tf", "variables": ["retain_days", "max_age"],
                        "lambda": "expiry", "ceiling_env": "COPY_MAX_AGE_DAYS"},
    "db_migrate_workflow": ".github/workflows/db-migrate.yml",
    "buckets": [{"folder": "modules/store", "resource": "files", "live_prefix": "demo-files-"}],
    "log_groups": [{"folder": "modules/db", "resource": "pglog", "live_name": "/demo/db/postgresql"}],
    "exempt": [{"store": "/demo/exec", "kind": "log_group", "days": 365,
                "reason": "security record of privileged access, ids only"}],
}

DB = """
variable "log_days" {
  type    = number
  default = 365
}
resource "aws_db_instance" "main" {
  identifier              = "demo-db"
  backup_retention_period = %(backup)s
}
resource "aws_cloudwatch_log_group" "pglog" {
  name              = "/demo/db/postgresql"
  retention_in_days = var.log_days
}
"""
CALLER = """
module "db" {
  source   = "../../modules/db"
  %(arg)s
}
"""
EXPIRY = """
variable "retain_days" {
  type    = number
  default = %(retain)s
}
variable "max_age" {
  type    = number
  default = 30
}
resource "aws_lambda_function" "expiry" {
  function_name = "demo-expiry"
  environment {
    variables = {
      RETAIN_DAYS = tostring(var.retain_days)
      %(env)s
    }
  }
}
"""
STORE = """
variable "noncurrent_days" {
  type    = number
  default = 30
}
resource "aws_s3_bucket_lifecycle_configuration" "files" {
  bucket = "demo"
%(rules)s
}
"""
WHOLE_RULE = """
  rule {
    id     = "older"
    status = "%(status)s"
    filter {%(filter)s}
    noncurrent_version_expiration {
      noncurrent_days = %(days)s
    }
  }
"""
WORKFLOW = "        run: |\n          RETAIN_UNTIL=$(date -u -d '+%s days' +%%Y-%%m-%%d)\n"


def _repo(tmp_path, *, backup="14", arg='log_days = 30', retain="30",
          env='COPY_MAX_AGE_DAYS = tostring(var.max_age)', rules=None, wf_days="30", registry=None):
    rules = rules if rules is not None else WHOLE_RULE % {"status": "Enabled", "filter": "", "days": "var.noncurrent_days"}
    files = {
        "modules/db/main.tf": DB % {"backup": backup},
        "accounts/demo/main.tf": CALLER % {"arg": arg},
        "accounts/demo/expiry.tf": EXPIRY % {"retain": retain, "env": env},
        "modules/store/main.tf": STORE % {"rules": rules},
        ".github/workflows/db-migrate.yml": WORKFLOW % wf_days,
    }
    for rel, text in files.items():
        path = tmp_path / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(textwrap.dedent(text), encoding="utf-8")
    reg = tmp_path / "registry.json"
    reg.write_text(json.dumps(registry or REGISTRY), encoding="utf-8")
    return str(tmp_path), str(reg)


def _check(tmp_path, **kw):
    root, reg = _repo(tmp_path, **kw)
    violations, _ = g.static_violations(root, reg)
    return violations


def _kinds(violations):
    return sorted(v.kind for v in violations)


# --- static ------------------------------------------------------------------------------------------------------------

def test_clean_fixture_passes(tmp_path):
    assert _check(tmp_path) == []


@pytest.mark.parametrize("backup,bad", [("14", False), ("30", False), ("35", True)])
def test_rds_backup_retention(tmp_path, backup, bad):
    assert _kinds(_check(tmp_path, backup=backup)) == (["rds"] if bad else [])


@pytest.mark.parametrize("arg,bad", [("log_days = 30", False), ("log_days = 365", True), ("", True)])
def test_log_group_retention_follows_the_module_call(tmp_path, arg, bad):
    # The module default is 365; the caller must pass a value within the ceiling.
    v = _check(tmp_path, arg=arg)
    assert _kinds(v) == (["log"] if bad else [])


def test_snapshot_variable_above_ceiling(tmp_path):
    v = _check(tmp_path, retain="45")
    assert _kinds(v) == ["snapshot"] and "retain_days" in v[0].where


def test_lambda_without_ceiling_env(tmp_path):
    v = _check(tmp_path, env="")
    assert _kinds(v) == ["snapshot"] and "COPY_MAX_AGE_DAYS" in v[0].detail


@pytest.mark.parametrize("days,bad", [("30", False), ("28", False), ("180", True)])
def test_db_migrate_tag(tmp_path, days, bad):
    assert _kinds(_check(tmp_path, wf_days=days)) == (["db-migrate"] if bad else [])


def test_db_migrate_without_tag_line(tmp_path):
    root, reg = _repo(tmp_path)
    (tmp_path / ".github/workflows/db-migrate.yml").write_text("jobs: {}\n", encoding="utf-8")
    assert _kinds(g.static_violations(root, reg)[0]) == ["db-migrate"]


@pytest.mark.parametrize("rules,bad", [
    (WHOLE_RULE % {"status": "Enabled", "filter": "", "days": "7"}, False),
    (WHOLE_RULE % {"status": "Enabled", "filter": ' prefix = "" ', "days": "30"}, False),
    (WHOLE_RULE % {"status": "Enabled", "filter": "", "days": "90"}, True),
    (WHOLE_RULE % {"status": "Disabled", "filter": "", "days": "7"}, True),
    (WHOLE_RULE % {"status": "Enabled", "filter": ' prefix = "exports/" ', "days": "1"}, True),
    ("", True),
])
def test_bucket_older_versions(tmp_path, rules, bad):
    assert _kinds(_check(tmp_path, rules=rules)) == (["bucket"] if bad else [])


def test_bucket_shortest_overlapping_rule_wins(tmp_path):
    rules = (WHOLE_RULE % {"status": "Enabled", "filter": "", "days": "90"}
             + WHOLE_RULE % {"status": "Enabled", "filter": "", "days": "30"})
    assert _check(tmp_path, rules=rules) == []


def test_missing_store_is_a_registry_violation(tmp_path):
    reg = json.loads(json.dumps(REGISTRY))
    reg["buckets"].append({"folder": "modules/store", "resource": "gone", "live_prefix": "demo-gone-"})
    assert _kinds(_check(tmp_path, registry=reg)) == ["registry"]


ARCHIVE_EXEMPT = {"store": "demo-files-*/archive/", "kind": "s3_prefix", "folder": "modules/store", "resource": "files",
                  "prefix": "archive/", "days": None,
                  "reason": "retention archive of ledger rows, tenant-keyed archives in the erasure scan"}
ARCHIVE_RULE = """
  rule {
    id     = "archive-to-ia"
    status = "%(status)s"
    filter {
      prefix = "%(prefix)s"
    }
    transition {
      days          = 90
      storage_class = "STANDARD_IA"
    }
  }
"""


@pytest.mark.parametrize("status,prefix,bad", [
    ("Enabled", "archive/", False),
    ("Enabled", "retention-archive/", True),
    ("Disabled", "archive/", True),
])
def test_exempt_prefix_must_match_a_lifecycle_rule(tmp_path, status, prefix, bad):
    # AA-1265 review: the archive/ prefix keeps current objects without expiry; its exemption must stay tied to the
    # lifecycle rule it explains, so a renamed prefix is not exempt unseen.
    reg = json.loads(json.dumps(REGISTRY))
    reg["exempt"].append(ARCHIVE_EXEMPT)
    rules = (WHOLE_RULE % {"status": "Enabled", "filter": "", "days": "30"}
             + ARCHIVE_RULE % {"status": status, "prefix": prefix})
    v = _check(tmp_path, rules=rules, registry=reg)
    assert _kinds(v) == (["registry"] if bad else [])
    if bad:
        assert "stale" in v[0].detail and v[0].where == "exempt:demo-files-*/archive/"


def test_exempt_prefix_with_unknown_bucket(tmp_path):
    reg = json.loads(json.dumps(REGISTRY))
    reg["exempt"].append(dict(ARCHIVE_EXEMPT, resource="gone"))
    assert _kinds(_check(tmp_path, registry=reg)) == ["registry"]


def test_exempt_prefix_without_its_fields_fails_closed(tmp_path):
    reg = json.loads(json.dumps(REGISTRY))
    reg["exempt"].append({k: v for k, v in ARCHIVE_EXEMPT.items() if k != "prefix"})
    root, path = _repo(tmp_path, registry=reg)
    with pytest.raises(g.InputError):
        g.static_violations(root, path)


def test_repo_registry_exempts_the_archive_prefix():
    # DM-9.7: the bronze archive/ prefix is a stated exemption with its reason, checked against modules/s3.
    with open(g.DEFAULT_REGISTRY, encoding="utf-8") as fh:
        reg = json.load(fh)
    prefixes = [e for e in reg["exempt"] if e.get("kind") == "s3_prefix"]
    assert [(e["resource"], e["prefix"]) for e in prefixes] == [("bronze", "archive/")]
    assert "erasure" in prefixes[0]["reason"]


@pytest.mark.parametrize("change", [{"ceiling_days": 40}, {"promise_days": 0},
                                    {"exempt": [{"store": "x", "reason": "short"}]}])
def test_bad_registry_fails_closed(tmp_path, change):
    reg = dict(REGISTRY, **change)
    root, path = _repo(tmp_path, registry=reg)
    with pytest.raises(g.InputError):
        g.static_violations(root, path)
    assert g.main(["--repo-root", root, "--registry", path]) == 2


def test_cli_exit_codes(tmp_path, capsys):
    root, reg = _repo(tmp_path)
    assert g.main(["--repo-root", root, "--registry", reg]) == 0
    root2, reg2 = _repo(tmp_path / "bad", backup="35")
    assert g.main(["--repo-root", root2, "--registry", reg2]) == 1
    assert "above the 30-day backup ceiling" in capsys.readouterr().err


# --- AWS Backup plans (AA-1269) -----------------------------------------------------------------------------------------

PLAN = """
variable "copy_days" {
  type    = number
  default = %(copy_default)s
}
resource "aws_backup_plan" "weekly" {
  name = "demo-weekly"
  rule {
    rule_name         = "weekly-copy"
    target_vault_name = "demo-source"
    schedule          = "cron(0 5 ? * SUN *)"
%(rule_lifecycle)s
%(copy)s
  }
  lifecycle {
    precondition {
      condition     = true
      error_message = "demo"
    }
  }
}
"""
RULE_LIFECYCLE = """
    lifecycle {
      delete_after = %s
    }
"""
COPY = """
    copy_action {
      destination_vault_arn = "arn:demo:vault"
%s
    }
"""
COPY_LIFECYCLE = """
      lifecycle {
        delete_after = %s
      }
"""


def _plan_check(tmp_path, *, rule_days="1", copy_days="var.copy_days", copy_default="14", copy=True):
    root, reg = _repo(tmp_path)
    text = PLAN % {
        "copy_default": copy_default,
        "rule_lifecycle": RULE_LIFECYCLE % rule_days if rule_days is not None else "",
        "copy": (COPY % (COPY_LIFECYCLE % copy_days if copy_days is not None else "")) if copy else "",
    }
    path = tmp_path / "accounts" / "demo" / "backup.tf"
    path.write_text(textwrap.dedent(text), encoding="utf-8")
    return g.static_violations(root, reg)[0]


def test_backup_plan_within_ceiling_passes(tmp_path):
    assert _plan_check(tmp_path) == []


@pytest.mark.parametrize("kw,where_part", [
    ({"rule_days": "45"}, "rule weekly-copy"),
    ({"copy_default": "35"}, "copy_action #0"),
    ({"copy_days": "60"}, "copy_action #0"),
])
def test_backup_plan_window_above_ceiling(tmp_path, kw, where_part):
    v = _plan_check(tmp_path, **kw)
    assert _kinds(v) == ["backup-plan"]
    assert where_part in v[0].where and "above the 30-day backup ceiling" in v[0].detail


@pytest.mark.parametrize("kw,where_part", [
    ({"rule_days": None}, "rule weekly-copy"),
    ({"copy_days": None}, "copy_action #0"),
])
def test_backup_plan_without_lifecycle_keeps_forever(tmp_path, kw, where_part):
    # The copy's lifecycle must not count for the rule, nor the rule's for the copy.
    v = _plan_check(tmp_path, **kw)
    assert _kinds(v) == ["backup-plan"] and where_part in v[0].where and "forever" in v[0].detail


def test_backup_plan_rule_without_copy(tmp_path):
    assert _plan_check(tmp_path, copy=False) == []


def test_backup_plan_unresolvable_window_fails_closed(tmp_path):
    v = _plan_check(tmp_path, copy_days="local.nowhere")
    assert _kinds(v) == ["backup-plan"] and "must read a number" in v[0].detail


def test_repo_backup_plan_is_read():
    # AA-1269: the weekly cross-region RDS copy is the repo's AWS Backup plan; the guard must see both windows.
    mods = g.load_modules(REPO_ROOT)
    reg = g.load_registry(g.DEFAULT_REGISTRY)
    assert g.backup_plan_violations(mods, reg) == []
    text = open(os.path.join(REPO_ROOT, "accounts", "aa365", "rds_backup_dr.tf"), encoding="utf-8").read()
    assert len(re.findall(r"(?m)^\s*delete_after\s*=", text)) == 2


# --- live (fake runner) ------------------------------------------------------------------------------------------------

class FakeAws:
    def __init__(self, *, backup=14, snaps=None, versioning="Enabled", rules=None, log_days=30, plans=None):
        self.backup, self.snaps, self.versioning = backup, snaps or [], versioning
        self.rules = rules if rules is not None else [
            {"Status": "Enabled", "Filter": {}, "NoncurrentVersionExpiration": {"NoncurrentDays": 30}}]
        self.log_days, self.plans, self.calls = log_days, plans or [], []

    def __call__(self, args):
        self.calls.append(args)
        key = tuple(args[:2])
        if key == ("rds", "describe-db-instances"):
            return [{"id": "demo-db", "days": self.backup}]
        if key == ("rds", "describe-db-snapshots"):
            return self.snaps
        if key == ("s3api", "list-buckets"):
            return ["demo-files-000000000000", "other-bucket"]
        if key == ("s3api", "get-bucket-versioning"):
            return self.versioning
        if key == ("s3api", "get-bucket-lifecycle-configuration"):
            return self.rules
        if key == ("logs", "describe-log-groups"):
            return [{"name": "/demo/db/postgresql", "days": self.log_days}]
        if key == ("backup", "list-backup-plans"):
            return [{"id": p["id"], "name": p["name"]} for p in self.plans]
        if key == ("backup", "get-backup-plan"):
            return next(p["rules"] for p in self.plans if p["id"] == args[args.index("--backup-plan-id") + 1])
        raise AssertionError(f"unexpected call {args}")


def _snap(ident, created, tags=None):
    return {"id": ident, "created": created, "status": "available",
            "tags": [{"Key": k, "Value": v} for k, v in (tags or {}).items()]}


def _live(aws):
    return g.live_violations(aws, REGISTRY, "us-west-1", NOW)


def test_live_clean():
    v, counts, notes = _live(FakeAws(snaps=[_snap("db-migrate-1", "2026-11-20T10:00:00Z")]))
    assert v == [] and notes == [] and counts["snapshots"] == 1 and counts["buckets"] == 1


def test_live_old_snapshot_and_long_tag():
    aws = FakeAws(snaps=[_snap("db-migrate-old", "2026-10-28T11:35:00Z", {"aa:retain-until": "2027-04-26"}),
                         _snap("keep-hold", "2026-10-01T00:00:00Z")])
    v, _, notes = _live(aws)
    assert _kinds(v) == ["live-snapshot", "live-snapshot"]
    assert any("explicit hold" in x.detail for x in v)
    assert len(notes) == 1 and "beyond the ceiling" in notes[0]


def test_live_one_day_of_lag_is_allowed():
    v, _, _ = _live(FakeAws(snaps=[_snap("db-migrate-x", "2026-11-03T12:00:00Z")]))  # 30.75 days
    assert v == []


@pytest.mark.parametrize("aws,kind", [
    (FakeAws(backup=35), "live-rds"),
    (FakeAws(rules=[{"Status": "Enabled", "Filter": {"Prefix": "exports/"},
                     "NoncurrentVersionExpiration": {"NoncurrentDays": 1}}]), "live-bucket"),
    (FakeAws(rules=[{"Status": "Enabled", "Filter": {}, "NoncurrentVersionExpiration": {"NoncurrentDays": 90}}]),
     "live-bucket"),
    (FakeAws(log_days=365), "live-log"),
    (FakeAws(log_days=None), "live-log"),
    (FakeAws(plans=[{"id": "p1", "name": "daily", "rules": [{"rule": "r", "days": 90}]}]), "live-backup"),
    (FakeAws(plans=[{"id": "p1", "name": "dr", "rules": [{"rule": "r", "days": 1, "copies": [None]}]}]), "live-backup"),
    (FakeAws(plans=[{"id": "p1", "name": "dr", "rules": [{"rule": "r", "days": 1, "copies": [45]}]}]), "live-backup"),
])
def test_live_violations(aws, kind):
    v, _, _ = _live(aws)
    assert _kinds(v) == [kind]


def test_live_backup_plan_copy_within_ceiling():
    plans = [{"id": "p1", "name": "dr", "rules": [{"rule": "r", "days": 1, "copies": [14]}]}]
    v, counts, _ = _live(FakeAws(plans=plans))
    assert v == [] and counts["backup_plans"] == 1


def test_live_unversioned_bucket_needs_no_rule():
    v, _, _ = _live(FakeAws(versioning=None, rules=[]))
    assert v == []


def test_live_main_exit_code(tmp_path, capsys):
    reg = tmp_path / "r.json"
    reg.write_text(json.dumps(REGISTRY), encoding="utf-8")
    assert g.main(["--live", "--registry", str(reg)], runner=FakeAws(), now=NOW) == 0
    assert g.main(["--live", "--registry", str(reg)], runner=FakeAws(backup=35), now=NOW) == 1
    out = capsys.readouterr()
    assert "000000000000" not in out.out + out.err  # names by prefix only, never the account suffix


# --- this repo ---------------------------------------------------------------------------------------------------------

def test_repo_is_clean():
    violations, counts = g.static_violations()
    assert violations == [], "\n".join(f"{v.where}: {v.detail}" for v in violations)
    assert counts["ceiling"] <= counts["promise"]


def test_repo_values_set_by_aa1265():
    s3 = open(os.path.join(REPO_ROOT, "modules", "s3", "main.tf"), encoding="utf-8").read()
    assert s3.count('id     = "noncurrent-expire"') == 6
    rds = open(os.path.join(REPO_ROOT, "modules", "rds", "main.tf"), encoding="utf-8").read()
    assert re.search(r'name\s*=\s*"log_error_verbosity"\s*\n\s*value\s*=\s*"terse"', rds)
    main = open(os.path.join(REPO_ROOT, "accounts", "aa365", "main.tf"), encoding="utf-8").read()
    rds_call = main[main.index('module "rds"'):main.index('module "s3"')]
    assert re.search(r"(?m)^\s*log_retention_days\s*=\s*30\s*$", rds_call)


def test_registry_lists_every_versioned_cis_bucket():
    reg = g.load_registry(g.DEFAULT_REGISTRY)
    listed = {(b["folder"], b["resource"]) for b in reg["buckets"]}
    for name in ("bronze", "silver", "gold", "acp_bronze", "acp_silver", "acp_gold"):
        assert ("modules/s3", name) in listed


def test_wired_into_terraform_plan_before_credentials():
    wf = yaml.safe_load(open(PLAN_WF, encoding="utf-8"))
    steps = wf["jobs"]["terraform-plan"]["steps"]
    names = [s.get("name", "") for s in steps]
    guard = names.index("Backup retention guard (static)")
    creds = next(i for i, n in enumerate(names) if n.startswith("Configure AWS credentials"))
    assert guard < creds
    assert "tools/terraform/backup_retention_guard.py" in steps[guard]["run"]


def test_wired_into_pre_push():
    assert "tools/terraform/backup_retention_guard.py" in open(PRE_PUSH, encoding="utf-8").read()
