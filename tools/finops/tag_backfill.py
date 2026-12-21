#!/usr/bin/env python3
"""Add the missing mandatory tags to Secrets Manager secrets and manual RDS snapshots outside Terraform (AA-1463, OC-113).

One-off backfill for the tagging standard (root docs/architecture/tagging-standard.md, FIN-03; machine copy
tools/terraform/tag_policy.json). DRY RUN by default: it lists what it would tag and the untagged count. --apply adds
the tags and counts again.

Tags only. It calls secretsmanager ListSecrets (names and tags; a secret value is never read or written: no
GetSecretValue, PutSecretValue or UpdateSecret), secretsmanager TagResource, rds DescribeDBSnapshots and rds
AddTagsToResource. Nothing else.

What it changes:
- It adds a missing mandatory key, and replaces a value outside the policy list. A valid value already on a resource
  stays as it is.
- It skips a secret that says ManagedBy = terraform (fix it in Terraform: an out-of-band tag is drift the next apply
  removes), a secret owned by an AWS service (the RDS-managed master secret) and a secret no rule below matches. Each
  skip is listed with its reason.
- Values: Environment from --environment (the nonprod account says dev), Project, Owner, CostCenter as in the standard,
  DataClassification = restricted (every secret, the snapshots of the shared RDS), ManagedBy = manual (created by a
  person, a person's click in an app or a local tool, not Terraform or a workflow), App and Component from the name.

Credentials: the acc2 profile, exported first (one line, inside `bash -c`; root steering):
  C=$(aws configure export-credentials --profile aa365-sso --format env-no-export </dev/null) ; grep -q '^AWS_ACCESS_KEY_ID=' <<<"$C" || exit 1 ; env -u AWS_PROFILE $(tr '\\n' ' ' <<<"$C") python3 tools/finops/tag_backfill.py

Usage:
  python3 tools/finops/tag_backfill.py [--apply] [--region us-west-1] [--environment dev] [--json out.json]
Exit codes: 0 done (or dry run); 1 something is still missing a mandatory tag after --apply; 2 bad input or AWS error.
Output: secret names and snapshot identifiers only (no ARN, no account ID).
"""
from __future__ import annotations

import argparse
import dataclasses
import json
import os
import re
import sys
from typing import Any, Callable, Iterable, Optional

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(REPO_ROOT, "tools", "terraform"))

import tag_guard  # noqa: E402

DEFAULT_REGION = "us-west-1"

# The keys every resource of this backfill shares (tagging standard, "Mandatory keys").
COMMON = {
    "Project": "aa-ecosys",
    "Owner": "tech-lead",
    "ManagedBy": "manual",
    "CostCenter": "technology",
    "DataClassification": "restricted",
}

# Secret name -> (App, Component). First match wins. Names follow the owner prefixes of the secrets register.
SECRET_RULES: tuple[tuple[re.Pattern, str, str], ...] = (
    (re.compile(r"^acp/(cms|social)/"), "cis", "api"),  # tenant channel credentials, written by the CIS API
    (re.compile(r"^aa-cis/[a-z]+/e2e-"), "cis", "auth"),  # E2E sign-in and test-site credentials
    (re.compile(r"^aa-cis/[a-z]+/openai-key$"), "shared", "llm"),  # LLM vendor key of the gateway
    (re.compile(r"^aa-cis/[a-z]+/"), "cis", "api"),  # CIS API and worker runtime keys
    (re.compile(r"^crm/[a-z]+/e2e-test-"), "crm", "auth"),  # E2E users of the synthetic CRM agencies
    (re.compile(r"^aa-llm/[a-z]+/"), "shared", "llm"),  # LLM gateway vendor keys (aa-llm/<env>/<name>)
    (re.compile(r"^aa-ecosys/"), "shared", "cicd"),  # ops automation keys (GitHub App, Linear)
)
SNAPSHOT_APP = ("shared", "db")  # the shared RDS is App = shared (DM-10.3)


class InputError(Exception):
    """Bad arguments or policy."""


@dataclasses.dataclass
class Item:
    kind: str  # secret | snapshot
    name: str
    target: str  # ARN for the API call; never printed
    tags: dict[str, str]
    add: dict[str, str] = dataclasses.field(default_factory=dict)
    skip: str = ""


def load_policy(path: str = tag_guard.DEFAULT_POLICY) -> tag_guard.Policy:
    """The plan guard's policy, without the plan-only ManagedBy = terraform rule (as tools/finops/untagged_report.py)."""
    return dataclasses.replace(tag_guard.load_policy(path), plan_values={})


def missing_keys(tags: dict[str, str], policy: tag_guard.Policy) -> list[str]:
    """Mandatory keys that are absent, empty or hold a value outside the policy list."""
    return [k for k, allowed in policy.mandatory.items() if tags.get(k) not in allowed]


def wanted_tags(app: str, component: str, environment: str) -> dict[str, str]:
    return {"Environment": environment, "App": app, "Component": component, **COMMON}


def plan_secret(item: Item, policy: tag_guard.Policy, environment: str, owning_service: str = "") -> Item:
    if not missing_keys(item.tags, policy):
        return item
    if owning_service:
        item.skip = f"owned by the AWS service {owning_service}"
        return item
    if item.tags.get("ManagedBy") == "terraform":
        item.skip = "ManagedBy = terraform: fix the tags in Terraform"
        return item
    rule = next(((app, comp) for rx, app, comp in SECRET_RULES if rx.search(item.name)), None)
    if rule is None:
        item.skip = "no naming rule matches: tag it by hand or add a rule"
        return item
    want = wanted_tags(rule[0], rule[1], environment)
    item.add = {k: want[k] for k in missing_keys(item.tags, policy)}
    return item


def plan_snapshot(item: Item, policy: tag_guard.Policy, environment: str) -> Item:
    want = wanted_tags(SNAPSHOT_APP[0], SNAPSHOT_APP[1], environment)
    item.add = {k: want[k] for k in missing_keys(item.tags, policy)}
    return item


def _tag_map(raw: Optional[Iterable[dict]]) -> dict[str, str]:
    return {str(t["Key"]): str(t.get("Value", "")) for t in raw or []}


def list_secrets(sm: Any) -> list[tuple[Item, str]]:
    """(item, owning service) for every secret. ListSecrets returns names and tags, never a value."""
    out: list[tuple[Item, str]] = []
    token: Optional[str] = None
    while True:
        kw: dict[str, Any] = {"MaxResults": 100}
        if token:
            kw["NextToken"] = token
        page = sm.list_secrets(**kw)
        for s in page.get("SecretList", []):
            out.append((Item("secret", s["Name"], s["ARN"], _tag_map(s.get("Tags"))), s.get("OwningService") or ""))
        token = page.get("NextToken")
        if not token:
            return out


def list_manual_snapshots(rds: Any) -> list[Item]:
    out: list[Item] = []
    marker: Optional[str] = None
    while True:
        kw: dict[str, Any] = {"SnapshotType": "manual"}
        if marker:
            kw["Marker"] = marker
        page = rds.describe_db_snapshots(**kw)
        for s in page.get("DBSnapshots", []):
            out.append(Item("snapshot", s["DBSnapshotIdentifier"], s["DBSnapshotArn"], _tag_map(s.get("TagList"))))
        marker = page.get("Marker")
        if not marker:
            return out


def collect(sm: Any, rds: Any, policy: tag_guard.Policy, environment: str) -> list[Item]:
    items = [plan_secret(i, policy, environment, owner) for i, owner in list_secrets(sm)]
    items += [plan_snapshot(i, policy, environment) for i in list_manual_snapshots(rds)]
    return items


def counts(items: list[Item], policy: tag_guard.Policy) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for kind in ("secret", "snapshot"):
        mine = [i for i in items if i.kind == kind]
        out[kind] = {
            "total": len(mine),
            "missing": sum(1 for i in mine if missing_keys(i.tags, policy)),
            "no_tags": sum(1 for i in mine if not i.tags),
        }
    return out


def apply(items: list[Item], sm: Any, rds: Any) -> list[str]:
    """Tag every planned item; returns the errors (name: code), never raises for one item."""
    errors: list[str] = []
    for i in items:
        if not i.add or i.skip:
            continue
        tags = [{"Key": k, "Value": v} for k, v in i.add.items()]
        try:
            if i.kind == "secret":
                sm.tag_resource(SecretId=i.target, Tags=tags)
            else:
                rds.add_tags_to_resource(ResourceName=i.target, Tags=tags)
        except Exception as exc:  # noqa: BLE001 — one failed item must not stop the rest
            code = getattr(exc, "response", {}).get("Error", {}).get("Code") or type(exc).__name__
            errors.append(f"{i.name}: {code}")
            continue
        i.tags.update(i.add)
    return errors


def render(items: list[Item], before: dict, after: Optional[dict], errors: list[str], applied: bool) -> str:
    lines = [f"tag backfill ({'APPLY' if applied else 'DRY RUN'})"]
    for i in items:
        if i.skip:
            lines.append(f"  skip  {i.kind:8} {i.name}: {i.skip}")
        elif i.add:
            verb = "tagged" if applied and not any(e.startswith(f"{i.name}:") for e in errors) else "would tag"
            lines.append(f"  {verb:9} {i.kind:8} {i.name}: {', '.join(f'{k}={v}' for k, v in i.add.items())}")
    for e in errors:
        lines.append(f"  ERROR {e}")
    for kind in ("secret", "snapshot"):
        b = before[kind]
        line = f"{kind}s: {b['missing']} of {b['total']} miss a mandatory tag ({b['no_tags']} with no tag) before"
        if after is not None:
            line += f"; {after[kind]['missing']} of {after[kind]['total']} after"
        lines.append(line)
    return "\n".join(lines)


def main(argv: Optional[Iterable[str]] = None, clients: Optional[Callable[[str], tuple[Any, Any]]] = None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--apply", action="store_true", help="add the tags (default: dry run)")
    p.add_argument("--region", default=DEFAULT_REGION)
    p.add_argument("--environment", default="dev", help="Environment value of this account (default dev)")
    p.add_argument("--policy", default=tag_guard.DEFAULT_POLICY)
    p.add_argument("--json", dest="json_out", help="also write the counts and the per-item plan as JSON")
    args = p.parse_args(list(argv) if argv is not None else None)
    try:
        policy = load_policy(args.policy)
        if args.environment not in policy.mandatory["Environment"]:
            raise InputError(f"--environment {args.environment!r} is not an allowed Environment value")
        for key, value in {**COMMON, "App": SNAPSHOT_APP[0], "Component": SNAPSHOT_APP[1]}.items():
            if value not in policy.mandatory[key]:
                raise InputError(f"{key}={value!r} is not in the tag policy")
        for _, app, comp in SECRET_RULES:
            if app not in policy.mandatory["App"] or comp not in policy.mandatory["Component"]:
                raise InputError(f"rule App={app!r} Component={comp!r} is not in the tag policy")
    except (tag_guard.InputError, InputError) as exc:
        print(f"tag_backfill: {exc}", file=sys.stderr)
        return 2
    try:
        if clients is None:
            import boto3  # noqa: PLC0415 — only for a live run; the tests pass stub clients

            session = boto3.session.Session(region_name=args.region)
            sm, rds = session.client("secretsmanager"), session.client("rds")
        else:
            sm, rds = clients(args.region)
        items = collect(sm, rds, policy, args.environment)
        before = counts(items, policy)
        errors: list[str] = []
        after: Optional[dict] = None
        if args.apply:
            errors = apply(items, sm, rds)
            after = counts(collect(sm, rds, policy, args.environment), policy)
    except Exception as exc:  # noqa: BLE001 — AWS or credential error: say what, never a traceback with ARNs
        code = getattr(exc, "response", {}).get("Error", {}).get("Code") or type(exc).__name__
        print(f"tag_backfill: AWS error {code}", file=sys.stderr)
        return 2
    print(render(items, before, after, errors, args.apply))
    if args.json_out:
        plan = [{"kind": i.kind, "name": i.name, "add": i.add, "skip": i.skip} for i in items if i.add or i.skip]
        with open(args.json_out, "w", encoding="utf-8") as fh:
            json.dump({"before": before, "after": after, "errors": errors, "plan": plan}, fh, indent=2)
    if args.apply and (errors or any(after[k]["missing"] for k in after)):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
