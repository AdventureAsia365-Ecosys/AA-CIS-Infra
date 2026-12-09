#!/usr/bin/env python3
"""Backup retention guard (AA-1265): no copy of tenant data outlives the erasure promise.

Why: the DPA (root docs/legal/dpa.md clause 11.3) promises that erased data leaves every backup copy within
`promise_days`. A copy outlives it when a window is set longer than `ceiling_days`: an RDS manual snapshot kept by a
long `aa:retain-until` tag (snapshot 296 was tagged +180 days), automated backups above the ceiling, a versioned S3
bucket with no expiry for older versions (an erasure's delete only adds a delete marker), or a log group that may
hold row values kept for a year. The stores and both numbers live in tools/terraform/backup_retention_stores.json.

This guard only reads. It changes no live resource and no retention value.

Modes:

  static (default)  Reads the Terraform of this repo and .github/workflows/db-migrate.yml and fails on
                    - rds         `backup_retention_period` of the RDS instance above the ceiling;
                    - snapshot    a snapshot expiry variable whose default is above the ceiling, or the expiry Lambda
                                  without the ceiling variable in its environment;
                    - db-migrate  the pre-destructive snapshot tag `aa:retain-until` set further than the ceiling;
                    - bucket      a listed bucket whose lifecycle has no enabled whole-bucket rule expiring older
                                  versions within the ceiling;
                    - log         a listed log group whose retention (module default, or the value a module call
                                  passes) is above the ceiling;
                    - backup-plan every aws_backup_plan of any folder (no registry entry needed): each rule and each
                                  copy_action must carry lifecycle { delete_after } within the ceiling (AA-1269: the
                                  weekly cross-region RDS copy; a rule or copy without a lifecycle keeps its
                                  recovery points forever);
                    - registry    a store of the registry that the Terraform no longer has, or an exempt S3
                                  prefix (kind s3_prefix) that its bucket's lifecycle no longer filters on.
                    No AWS, no Terraform, stdlib only. CI: the required "Terraform Plan (dev)" check
                    (.github/workflows/terraform-plan.yml), before any credential, plus scripts/pre-push.sh.
                      python3 tools/terraform/backup_retention_guard.py [--summary $GITHUB_STEP_SUMMARY]

  --live            Read-only AWS CLI calls: the instance's automated backup retention, every manual snapshot of
                    it (age above the ceiling + 1 day of expiry-run lag fails; a hold by a keep- name or
                    aa:retain=keep is a failure too, because it breaks the promise until the tech lead lifts it),
                    the versioning and lifecycle of every listed bucket, the retention of every listed log group,
                    and every AWS Backup plan rule and its copy actions (DeleteAfterDays). Not run in CI; run it in an audit or after an
                    apply:
                      python3 tools/terraform/backup_retention_guard.py --live --profile aa365-sso --region us-west-1

Output: store names, resource addresses and numbers only (no account IDs, no ARNs). Exit 0 = clean, 1 = violations,
2 = bad input or AWS error (fail closed).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
from dataclasses import dataclass
from datetime import date, datetime, timezone
from typing import Iterable, Optional

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from iam_trust_inventory import _blocks, _sub_blocks  # noqa: E402
from log_retention_guard import (  # noqa: E402
    AwsRunner,
    InputError,
    Module,
    _attr,
    _calls_of,
    _resolve_in,
    cli_runner,
    load_modules,
)

REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
DEFAULT_REGISTRY = os.path.join(HERE, "backup_retention_stores.json")
RETAIN_UNTIL_RE = re.compile(r"""RETAIN_UNTIL=\$\(date -u -d '\+(\d+) days?'""")
# One day of lag: the expiry Lambda runs once a day, so a copy may be up to a day past its window before it goes.
LIVE_LAG_DAYS = 1


@dataclass(frozen=True)
class Violation:
    where: str
    kind: str  # rds | snapshot | db-migrate | bucket | log | backup-plan | registry | live-*
    detail: str


def load_registry(path: str) -> dict:
    try:
        with open(path, encoding="utf-8") as fh:
            reg = json.load(fh)
    except (OSError, json.JSONDecodeError) as exc:
        raise InputError(f"registry {path}: {exc}") from exc
    for key in ("promise_days", "ceiling_days"):
        if not isinstance(reg.get(key), int) or reg[key] < 1:
            raise InputError(f"registry: {key} must be a positive integer")
    if reg["ceiling_days"] > reg["promise_days"]:
        raise InputError("registry: ceiling_days must not exceed promise_days")
    for item in reg.get("exempt", []):
        if len(str(item.get("reason", ""))) < 20:
            raise InputError(f"registry: exempt store {item.get('store')!r} needs a reason of at least 20 characters")
    return reg


# --- static ------------------------------------------------------------------------------------------------------------

def _resource(mod: Module, kind: str, name: str) -> tuple[Optional[str], Optional[str]]:
    for f, text in mod.texts.items():
        for rname, body in _blocks(text, f'resource "{kind}"'):
            if rname == name:
                return f, body
    return None, None


def _effective_days(mods: dict, mod: Module, expr: str, what: str) -> list[tuple[str, Optional[int], Optional[str]]]:
    """(where, days, problem) for the module's own value and for every module call that passes a different var."""
    days, problem = _resolve_in(mod, expr, what)
    m = re.fullmatch(r"var\.([A-Za-z_][\w-]*)", expr.strip())
    out = []
    passed_by_all_calls = True
    calls = list(_calls_of(mods, mod)) if m else []
    for caller, f, name, body in calls:
        arg = _attr(body, m.group(1))
        if arg is None:
            passed_by_all_calls = False
            continue
        c_days, c_problem = _resolve_in(caller, arg, f"{what} passed as {m.group(1)}")
        out.append((f"{caller.rel}/{f}:module.{name}", c_days, c_problem))
    if not calls or not passed_by_all_calls:
        out.append((mod.rel, days, problem))
    return out


def _check_window(where: str, days: Optional[int], problem: Optional[str], kind: str, what: str,
                  ceiling: int) -> list[Violation]:
    if problem:
        return [Violation(where, kind, problem + " (the guard must read a number)")]
    if days is not None and days > ceiling:
        return [Violation(where, kind, f"{what} is {days} days, above the {ceiling}-day backup ceiling")]
    return []


def rds_violations(mods: dict, reg: dict) -> list[Violation]:
    spec, ceiling = reg["rds"], reg["ceiling_days"]
    mod = mods.get(spec["folder"])
    f, body = _resource(mod, "aws_db_instance", spec["resource"]) if mod else (None, None)
    if body is None:
        return [Violation(f"{spec['folder']}:aws_db_instance.{spec['resource']}", "registry", "not found")]
    where = f"{mod.rel}/{f}:aws_db_instance.{spec['resource']}"
    expr = _attr(body, "backup_retention_period")
    if expr is None:
        return [Violation(where, "rds", "no backup_retention_period")]
    out = []
    for w, days, problem in _effective_days(mods, mod, expr, "backup_retention_period"):
        out += _check_window(w if w != mod.rel else where, days, problem, "rds", "backup_retention_period", ceiling)
    return out


def snapshot_violations(repo_root: str, mods: dict, reg: dict) -> list[Violation]:
    spec, ceiling = reg["snapshot_expiry"], reg["ceiling_days"]
    folder, file = os.path.split(spec["file"])
    mod = mods.get(folder)
    if mod is None or file not in mod.texts:
        return [Violation(spec["file"], "registry", "not found")]
    out = []
    for var in spec["variables"]:
        out += _check_window(f"{spec['file']}:var.{var}", *_resolve_in(mod, f"var.{var}", f"var.{var}"), "snapshot",
                             f"default of var.{var}", ceiling)
    f, body = _resource(mod, "aws_lambda_function", spec["lambda"])
    if body is None:
        out.append(Violation(f"{spec['file']}:aws_lambda_function.{spec['lambda']}", "registry", "not found"))
    elif not any(re.search(r"(?m)^\s*" + re.escape(spec["ceiling_env"]) + r"\s*=", env)
                 for env in _sub_blocks(body, "environment")):
        out.append(Violation(f"{folder}/{f}:aws_lambda_function.{spec['lambda']}", "snapshot",
                             f"no {spec['ceiling_env']} in the environment: a long aa:retain-until tag would keep "
                             "a snapshot past the ceiling"))
    return out


def db_migrate_violations(repo_root: str, reg: dict) -> list[Violation]:
    rel, ceiling = reg["db_migrate_workflow"], reg["ceiling_days"]
    try:
        with open(os.path.join(repo_root, rel), encoding="utf-8") as fh:
            text = fh.read()
    except OSError as exc:
        raise InputError(f"{rel}: {exc}") from exc
    found = RETAIN_UNTIL_RE.findall(text)
    if not found:
        return [Violation(rel, "db-migrate", "no RETAIN_UNTIL=$(date -u -d '+N days' ...) for the pre-destructive "
                                             "snapshot tag")]
    return [Violation(rel, "db-migrate", f"aa:retain-until is set {n} days ahead, above the {ceiling}-day backup "
                                         "ceiling") for n in found if int(n) > ceiling]


def _whole_bucket(rule: str) -> bool:
    filters = list(_sub_blocks(rule, "filter"))
    if not filters:
        prefix = _attr(rule, "prefix")
        return prefix in (None, '""')
    inner = filters[0][1:-1].strip()
    return inner == "" or re.fullmatch(r'prefix\s*=\s*""', inner) is not None


def bucket_violations(mods: dict, reg: dict) -> list[Violation]:
    ceiling, out = reg["ceiling_days"], []
    for spec in reg.get("buckets", []):
        mod = mods.get(spec["folder"])
        f, body = _resource(mod, "aws_s3_bucket_lifecycle_configuration", spec["resource"]) if mod else (None, None)
        addr = f"{spec['folder']}:aws_s3_bucket_lifecycle_configuration.{spec['resource']}"
        if body is None:
            out.append(Violation(addr, "registry", "not found (every listed bucket needs a lifecycle configuration)"))
            continue
        where = f"{mod.rel}/{f}:aws_s3_bucket_lifecycle_configuration.{spec['resource']}"
        per_context: dict = {}  # module call (or the module itself) -> windows of its whole-bucket rules
        problems = []
        for rule in _sub_blocks(body, "rule"):
            if (_attr(rule, "status") or "").strip('"') != "Enabled" or not _whole_bucket(rule):
                continue
            for nve in _sub_blocks(rule, "noncurrent_version_expiration"):
                expr = _attr(nve, "noncurrent_days")
                if expr is None:
                    continue
                for w, days, problem in _effective_days(mods, mod, expr, "noncurrent_days"):
                    if problem:
                        problems.append(Violation(where, "bucket", problem))
                    elif days is not None:
                        per_context.setdefault(w, []).append(days)
        # S3 applies the shortest of overlapping expirations; the worst module call decides.
        best = max((min(v) for v in per_context.values()), default=None)
        if problems:
            out += problems
        elif best is None:
            out.append(Violation(where, "bucket", "no enabled whole-bucket rule with noncurrent_version_expiration: "
                                                  "older versions of erased files stay forever"))
        elif best > ceiling:
            out.append(Violation(where, "bucket", f"older versions expire after {best} days, above the {ceiling}-day "
                                                  "backup ceiling"))
    return out


def log_violations(mods: dict, reg: dict) -> list[Violation]:
    ceiling, out = reg["ceiling_days"], []
    for spec in reg.get("log_groups", []):
        mod = mods.get(spec["folder"])
        f, body = _resource(mod, "aws_cloudwatch_log_group", spec["resource"]) if mod else (None, None)
        if body is None:
            out.append(Violation(f"{spec['folder']}:aws_cloudwatch_log_group.{spec['resource']}", "registry",
                                 "not found"))
            continue
        where = f"{mod.rel}/{f}:aws_cloudwatch_log_group.{spec['resource']}"
        expr = _attr(body, "retention_in_days")
        if expr is None:
            out.append(Violation(where, "log", "no retention_in_days"))
            continue
        for w, days, problem in _effective_days(mods, mod, expr, "retention_in_days"):
            out += _check_window(where if w == mod.rel else f"{w} -> {where}", days, problem, "log",
                                 "retention_in_days", ceiling)
    return out


def _lifecycle_window(mods: dict, mod: Module, where: str, block: str, ceiling: int) -> list[Violation]:
    """The `lifecycle { delete_after = N }` directly inside one backup rule or copy_action body."""
    lifecycles = list(_sub_blocks(block, "lifecycle"))
    expr = _attr(lifecycles[0], "delete_after") if lifecycles else None
    if expr is None:
        return [Violation(where, "backup-plan", "no lifecycle { delete_after }: AWS Backup keeps these recovery points "
                                                "forever")]
    out = []
    for w, days, problem in _effective_days(mods, mod, expr, "delete_after"):
        out += _check_window(where if w == mod.rel else f"{w} -> {where}", days, problem, "backup-plan",
                             "delete_after", ceiling)
    return out


def backup_plan_violations(mods: dict, reg: dict) -> list[Violation]:
    """Every rule of every aws_backup_plan, and every copy_action of it, expires its recovery points in time.

    AA-1269: the weekly RDS copy to a second region (accounts/aa365/rds_backup_dr.tf) is a copy of tenant data that the
    snapshot expiry Lambda never touches ("awsbackup:" snapshots); AWS Backup's own lifecycle is the only thing that
    removes it, so the guard reads it wherever a plan is declared, without a registry entry.
    """
    ceiling, out = reg["ceiling_days"], []
    for mod in mods.values():
        for f, text in sorted(mod.texts.items()):
            for name, body in _blocks(text, 'resource "aws_backup_plan"'):
                where = f"{mod.rel}/{f}:aws_backup_plan.{name}"
                rules = list(_sub_blocks(body, "rule"))
                if not rules:
                    out.append(Violation(where, "backup-plan", "no rule block (the guard must read one)"))
                for i, rule in enumerate(rules):
                    label = (_attr(rule, "rule_name") or f"#{i}").strip('"')
                    copies = list(_sub_blocks(rule, "copy_action"))
                    own = rule
                    for copy in copies:  # the rule's own lifecycle, not the one of a copy_action
                        own = own.replace(copy, "{}", 1)
                    out += _lifecycle_window(mods, mod, f"{where} rule {label}", own, ceiling)
                    for j, copy in enumerate(copies):
                        out += _lifecycle_window(mods, mod, f"{where} rule {label} copy_action #{j}", copy, ceiling)
    return out


def exempt_prefix_violations(mods: dict, reg: dict) -> list[Violation]:
    """An exempt S3 prefix (kind s3_prefix) must still be a prefix rule of its bucket's lifecycle.

    The exemption states why the current objects under that prefix may outlive the ceiling (the DM-7.3 retention
    archive: ledger rows without Agency content, tenant-keyed archives in the erasure scan). A stale entry would let a
    renamed prefix pass unseen, so the guard reads the bucket's lifecycle for an enabled rule filtered on it.
    """
    out = []
    for item in reg.get("exempt", []):
        if item.get("kind") != "s3_prefix":
            continue
        folder, resource, prefix = item.get("folder"), item.get("resource"), item.get("prefix")
        where = f"exempt:{item.get('store')}"
        if not (folder and resource and prefix):
            raise InputError(f"registry: exempt s3_prefix {item.get('store')!r} needs folder, resource and prefix")
        mod = mods.get(folder)
        f, body = _resource(mod, "aws_s3_bucket_lifecycle_configuration", resource) if mod else (None, None)
        if body is None:
            out.append(Violation(where, "registry", f"{folder}:aws_s3_bucket_lifecycle_configuration.{resource} "
                                                    "not found"))
            continue
        found = False
        for rule in _sub_blocks(body, "rule"):
            if (_attr(rule, "status") or "").strip('"') != "Enabled":
                continue
            for flt in _sub_blocks(rule, "filter"):
                if (_attr(flt, "prefix") or "").strip('"') == prefix:
                    found = True
        if not found:
            out.append(Violation(where, "registry", f"no enabled lifecycle rule filtered on prefix {prefix!r} in "
                                                    f"{mod.rel}/{f}: the exemption is stale"))
    return out


def static_violations(repo_root: str = REPO_ROOT, registry: str = DEFAULT_REGISTRY) -> tuple[list[Violation], dict]:
    reg = load_registry(registry)
    mods = load_modules(repo_root)
    out = (rds_violations(mods, reg) + snapshot_violations(repo_root, mods, reg)
           + db_migrate_violations(repo_root, reg) + bucket_violations(mods, reg) + log_violations(mods, reg)
           + backup_plan_violations(mods, reg) + exempt_prefix_violations(mods, reg))
    return out, {"buckets": len(reg.get("buckets", [])), "log_groups": len(reg.get("log_groups", [])),
                 "ceiling": reg["ceiling_days"], "promise": reg["promise_days"]}


# --- live (read-only) --------------------------------------------------------------------------------------------------

def _age_days(created: str, now: datetime) -> float:
    dt = datetime.fromisoformat(created.replace("Z", "+00:00"))
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return round((now - dt).total_seconds() / 86400, 2)


def _is_hold(ident: str, tags: dict) -> bool:
    return ident.startswith("keep-") or tags.get("aa:retain", "").strip().lower() == "keep"


def live_violations(run: AwsRunner, reg: dict, region: str, now: datetime) -> tuple[list[Violation], dict, list]:
    ceiling, out, notes = reg["ceiling_days"], [], []
    counts = {"snapshots": 0, "buckets": 0, "log_groups": 0, "backup_plans": 0}
    inst = reg["rds"]["live_instance"]
    dbs = run(["rds", "describe-db-instances", "--region", region, "--db-instance-identifier", inst,
               "--query", "DBInstances[].{id:DBInstanceIdentifier,days:BackupRetentionPeriod}"]) or []
    for db in dbs:
        if (db.get("days") or 0) > ceiling:
            out.append(Violation(f"rds:{db.get('id')}", "live-rds",
                                 f"automated backups kept {db.get('days')} days, above the {ceiling}-day ceiling"))
    snaps = run(["rds", "describe-db-snapshots", "--region", region, "--db-instance-identifier", inst,
                 "--snapshot-type", "manual", "--query",
                 "DBSnapshots[].{id:DBSnapshotIdentifier,created:SnapshotCreateTime,status:Status,tags:TagList}"]) or []
    for s in snaps:
        counts["snapshots"] += 1
        if not s.get("created"):
            continue
        tags = {t.get("Key", ""): t.get("Value", "") for t in (s.get("tags") or [])}
        age = _age_days(s["created"], now)
        ident = s.get("id", "")
        until = tags.get("aa:retain-until", "")
        if re.fullmatch(r"\d{4}-\d{2}-\d{2}", until):
            created_day = datetime.fromisoformat(s["created"].replace("Z", "+00:00")).date()
            if (date.fromisoformat(until) - created_day).days > ceiling:
                notes.append(f"snapshot `{ident}`: aa:retain-until {until} is beyond the ceiling; the expiry "
                             "function counts it only up to creation + ceiling")
        if age > ceiling + LIVE_LAG_DAYS:
            why = "an explicit hold (keep- name or aa:retain=keep)" if _is_hold(ident, tags) else "not yet expired"
            out.append(Violation(f"snapshot:{ident}", "live-snapshot",
                                 f"{age} days old, above the {ceiling}-day ceiling + {LIVE_LAG_DAYS} day ({why})"))
    exempt = {e["store"] for e in reg.get("exempt", [])}
    names = run(["s3api", "list-buckets", "--region", region, "--query", "Buckets[].Name"]) or []
    for spec in reg.get("buckets", []):
        matches = [n for n in names if n.startswith(spec["live_prefix"])]
        if not matches:
            out.append(Violation(f"bucket:{spec['live_prefix']}*", "live-bucket", "no bucket with this name prefix"))
            continue
        for name in matches:
            counts["buckets"] += 1
            label = f"bucket:{spec['live_prefix']}*"
            status = run(["s3api", "get-bucket-versioning", "--region", region, "--bucket", name,
                          "--query", "Status"])
            if status not in ("Enabled", "Suspended"):
                continue  # never versioned: a delete is final
            rules = run(["s3api", "get-bucket-lifecycle-configuration", "--region", region, "--bucket", name,
                         "--query", "Rules"]) or []
            days = [r.get("NoncurrentVersionExpiration", {}).get("NoncurrentDays") for r in rules
                    if r.get("Status") == "Enabled" and _live_whole_bucket(r)]
            days = [d for d in days if isinstance(d, int)]
            if not days:
                out.append(Violation(label, "live-bucket", "versioned, but no enabled whole-bucket rule expires "
                                                           "older versions"))
            elif min(days) > ceiling:
                out.append(Violation(label, "live-bucket", f"older versions expire after {min(days)} days, above the "
                                                           f"{ceiling}-day ceiling"))
    for spec in reg.get("log_groups", []):
        groups = run(["logs", "describe-log-groups", "--region", region, "--log-group-name-prefix", spec["live_name"],
                      "--query", "logGroups[].{name:logGroupName,days:retentionInDays}"]) or []
        group = next((g for g in groups if g.get("name") == spec["live_name"]), None)
        if group is None:
            out.append(Violation(f"log:{spec['live_name']}", "live-log", "log group not found"))
            continue
        counts["log_groups"] += 1
        days = group.get("days")
        if spec["live_name"] in exempt:
            continue
        if not days or days > ceiling:
            out.append(Violation(f"log:{spec['live_name']}", "live-log",
                                 f"kept {days or 'forever'} days, above the {ceiling}-day ceiling"))
    plans = run(["backup", "list-backup-plans", "--region", region,
                 "--query", "BackupPlansList[].{id:BackupPlanId,name:BackupPlanName}"]) or []
    for plan in plans:
        counts["backup_plans"] += 1
        rules = run(["backup", "get-backup-plan", "--region", region, "--backup-plan-id", plan["id"],
                     "--query", "BackupPlan.Rules[].{rule:RuleName,days:Lifecycle.DeleteAfterDays,"
                     "copies:CopyActions[].Lifecycle.DeleteAfterDays}"]) or []
        for r in rules:
            if not r.get("days") or r["days"] > ceiling:
                out.append(Violation(f"backup-plan:{plan.get('name')}/{r.get('rule')}", "live-backup",
                                     f"recovery points kept {r.get('days') or 'forever'} days, above the "
                                     f"{ceiling}-day ceiling"))
            # AA-1269: a copy action has its own lifecycle (the copy in the other region); JMESPath gives None for a
            # copy without one.
            for j, days in enumerate(r.get("copies") or []):
                if not days or days > ceiling:
                    out.append(Violation(f"backup-plan:{plan.get('name')}/{r.get('rule')}/copy#{j}", "live-backup",
                                         f"copies kept {days or 'forever'} days, above the {ceiling}-day ceiling"))
    return out, counts, notes


def _live_whole_bucket(rule: dict) -> bool:
    if "Filter" in rule:
        flt = rule["Filter"] or {}
        return not flt or flt == {"Prefix": ""}
    return rule.get("Prefix", "") == ""


# --- report ------------------------------------------------------------------------------------------------------------

def render(violations: list[Violation], head: str, notes: Iterable[str] = ()) -> tuple[str, int]:
    lines = [head]
    if violations:
        lines.append(f"FAILED: {len(violations)} store(s) keep a copy of tenant data longer than the backup ceiling "
                     "(root data standard DM-9.7, DPA 11.3). Lower the window, or record an exemption with its reason "
                     "in tools/terraform/backup_retention_stores.json after the tech lead decides it.")
    else:
        lines.append("OK: every listed store keeps tenant data copies within the backup ceiling.")
    lines.extend(f"- `{v.where}` ({v.kind}): {v.detail}" for v in violations)
    lines.extend(f"- note: {n}" for n in notes)
    return "\n".join(lines), (1 if violations else 0)


def main(argv: Optional[list] = None, runner: Optional[AwsRunner] = None, now: Optional[datetime] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo-root", default=REPO_ROOT, help="repository root (default: this checkout)")
    ap.add_argument("--registry", help="store registry JSON (default: tools/terraform/backup_retention_stores.json)")
    ap.add_argument("--live", action="store_true", help="read the live stores instead (AWS CLI, read-only)")
    ap.add_argument("--profile", help="--live: AWS CLI profile")
    ap.add_argument("--region", default="us-west-1", help="--live: region (default us-west-1)")
    ap.add_argument("--summary", help="append the report to this file (e.g. $GITHUB_STEP_SUMMARY)")
    args = ap.parse_args(argv)
    registry = args.registry or os.path.join(args.repo_root, "tools", "terraform", "backup_retention_stores.json")
    try:
        if args.live:
            reg = load_registry(registry)
            violations, counts, notes = live_violations(runner or cli_runner(args.profile), reg, args.region,
                                                        now or datetime.now(timezone.utc))
            head = (f"Backup retention (live, {args.region}): ceiling {reg['ceiling_days']} days, promise "
                    f"{reg['promise_days']} days; {counts['snapshots']} manual snapshot(s), {counts['buckets']} "
                    f"bucket(s), {counts['log_groups']} log group(s), {counts['backup_plans']} AWS Backup plan(s).")
            text, code = render(violations, head, notes)
        else:
            violations, counts = static_violations(args.repo_root, registry)
            head = (f"Backup retention (static): ceiling {counts['ceiling']} days, promise {counts['promise']} days; "
                    f"RDS, snapshot expiry, DB Migrate, {counts['buckets']} bucket(s), {counts['log_groups']} log "
                    "group(s), every AWS Backup plan.")
            text, code = render(violations, head)
    except InputError as exc:
        text, code = f"Backup retention: ERROR, {exc} (fail closed).", 2
    print(text, file=sys.stderr if code else sys.stdout)
    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as fh:
            fh.write("### Backup retention guard\n\n" + text + "\n\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
