#!/usr/bin/env python3
"""The IAM policies of a role: size budget and permission equivalence (AA-1374, S304).

Why: every inline policy of an IAM role shares ONE 10,240-character limit and every customer managed policy has its own
6,144-character limit (IAM does not count white space). A plan does not check either: PutRolePolicy / CreatePolicyVersion
fail at apply with LimitExceeded (S303: the CIS task role reached 10,015 inline characters, Infra #1125). And when
statements move between policies (inline -> managed), the role's effective permissions must stay exactly the same.

Subcommands
  size PLAN_OR_SNAPSHOT [--gate-role-regex R] [--report-role-regex R] [--max-ratio 0.9] [--summary FILE]
      The policies of each matching role after the plan (planned_values of `terraform show -json tfplan`) or in a
      snapshot (below): the inline total (minified) against 10,240, each customer managed policy against 6,144 and the
      number of attached managed policies against the default quota of 10. Exit 1 when a role matched by
      --gate-role-regex (default: the CIS ECS task and execution roles) passes --max-ratio of a limit (or the quota);
      a role matched only by --report-role-regex (default: every ECS task / execution role) gets a warning line.
      A policy text still unknown at plan time is listed as "known after apply" and not counted.
  plan-diff PLAN --role NAME [--report-only] [--summary FILE]
      The role's effective statements before the plan (prior_state) against after it (planned_values): exit 0 when the
      normalized sets are equal, 1 when they differ, 2 when a document cannot be resolved (unknown at plan time and no
      configuration reference). --report-only always exits 0 (CI report line).
  snapshot --role NAME --out FILE [--profile P] [--region R]
      Read only, live: the role's inline policies (GetRolePolicy) and attached managed policies (default version of
      each customer managed policy; AWS managed policies are kept by ARN only) through the aws CLI.
  compare BEFORE AFTER
      Two snapshot files (or a snapshot and a plan read with --role): equal effective statements -> exit 0, else 1.

Normalization ("atoms"): each statement becomes the set of (Version, Effect, action, resource, condition, principal)
tuples. Action and Resource lists are split one by one (a statement with actions A and resources R allows / denies
exactly the pairs A x R under its condition); a NotAction or NotResource list stays one sorted tuple (its meaning is
the whole list); actions and condition keys are compared case-insensitively, a condition is compared as a whole
(operators and keys sorted, values as sorted strings), Sids are ignored. An AWS managed policy attachment is one atom
named by its ARN. Equal atom sets mean equal permissions (the converse does not hold: a rewrite into different but
equivalent statements reads as a change, which is the safe direction for a guard).

`size` (the CI step) prints policy names and character counts only, never a policy text. plan-diff / compare list the
atoms that differ (for a local run before an apply); every line goes through tools/docs/aws_mask.py.

Usage:
  terraform show -json tfplan > plan.json
  python3 tools/terraform/iam_role_policies.py size plan.json --summary "$GITHUB_STEP_SUMMARY"
  python3 tools/terraform/iam_role_policies.py plan-diff plan.json --role aa-cis-dev-ecs-task-role
  python3 tools/terraform/iam_role_policies.py snapshot --role aa-cis-dev-ecs-task-role --profile aa365-admin --out a.json
  python3 tools/terraform/iam_role_policies.py compare before.json after.json
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.parse
from dataclasses import dataclass, field
from typing import Any, Callable, Iterable, Optional

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(_HERE), "docs"))
from aws_mask import mask_text  # noqa: E402

INLINE_LIMIT = 10240  # all inline policies of one role together (IAM quotas, white space not counted)
MANAGED_LIMIT = 6144  # one customer managed policy
ATTACHED_QUOTA = 10  # managed policies attached to one role (default quota; raisable to 20)
DEFAULT_MAX_RATIO = 0.9
DEFAULT_GATE = r"^aa-cis-[a-z0-9]+-ecs-(task|execution)-role$"
DEFAULT_REPORT = r"ecs-(task|execution)-role$"

Runner = Callable[[list[str]], str]


class InputError(Exception):
    """A plan, snapshot or AWS answer that cannot be read."""


# ── normalization ──────────────────────────────────────────────────────────────────────────────────────────────────


def _as_list(v: Any) -> list:
    if v is None:
        return []
    return list(v) if isinstance(v, list) else [v]


def _scalar(v: Any) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    return str(v)


def _canon_condition(cond: Any) -> str:
    if not cond:
        return ""
    if not isinstance(cond, dict):
        raise InputError("a Condition is not an object")
    out = {}
    for op, block in cond.items():
        if not isinstance(block, dict):
            raise InputError(f"condition operator {op} is not an object")
        keys: dict[str, list[str]] = {}
        for key, vals in block.items():
            keys.setdefault(key.lower(), []).extend(_scalar(v) for v in _as_list(vals))
        out[op] = {k: sorted(set(v)) for k, v in keys.items()}
    return json.dumps(out, sort_keys=True, separators=(",", ":"))


def _canon_principal(p: Any) -> str:
    if p is None:
        return ""
    if isinstance(p, str):
        return json.dumps(p)
    return json.dumps({k: sorted(_scalar(x) for x in _as_list(v)) for k, v in p.items()}, sort_keys=True)


def atoms(doc: Any) -> set[tuple]:
    """The normalized (version, effect, action, resource, condition, principal) tuples of one policy document."""
    if isinstance(doc, str):
        try:
            doc = json.loads(doc)
        except ValueError as e:
            raise InputError(f"policy text is not JSON: {e}") from e
    if not isinstance(doc, dict):
        raise InputError("policy document is not an object")
    version = doc.get("Version", "2008-10-17")
    out: set[tuple] = set()
    for st in _as_list(doc.get("Statement")):
        if not isinstance(st, dict) or st.get("Effect") not in ("Allow", "Deny"):
            raise InputError("a statement has no Allow / Deny effect")
        cond = _canon_condition(st.get("Condition"))
        principal = ""
        if "Principal" in st or "NotPrincipal" in st:
            kind = "Principal" if "Principal" in st else "NotPrincipal"
            principal = kind + ":" + _canon_principal(st[kind])
        if "Action" in st:
            acts = [("Action", a.lower()) for a in _as_list(st["Action"])]
        elif "NotAction" in st:
            acts = [("NotAction", tuple(sorted({a.lower() for a in _as_list(st["NotAction"])})))]
        else:
            raise InputError("a statement has neither Action nor NotAction")
        if "Resource" in st:
            ress = [("Resource", r) for r in _as_list(st["Resource"])]
        elif "NotResource" in st:
            ress = [("NotResource", tuple(sorted(set(_as_list(st["NotResource"])))))]
        else:
            ress = [("Resource", None)]
        for a in acts:
            for r in ress:
                out.add((version, st["Effect"], a, r, cond, principal))
    return out


def minified_size(doc: Any) -> int:
    """Characters IAM counts: the document without white space outside strings."""
    if isinstance(doc, str):
        doc = json.loads(doc)
    return len(json.dumps(doc, separators=(",", ":"), ensure_ascii=False))


# ── the policies of one role ───────────────────────────────────────────────────────────────────────────────────────


@dataclass
class RolePolicies:
    role: str
    inline: dict[str, Optional[str]] = field(default_factory=dict)  # name -> text (None = known after apply)
    managed: dict[str, Optional[str]] = field(default_factory=dict)  # key (ARN or address) -> text (None = AWS managed)
    unresolved: list[str] = field(default_factory=list)  # attachments whose policy text cannot be found

    def effective(self) -> set[tuple]:
        if self.unresolved or any(t is None for t in self.inline.values()):
            raise InputError(f"{self.role}: a policy text is unknown or unresolved: "
                             + ", ".join(self.unresolved + [n for n, t in self.inline.items() if t is None]))
        out: set[tuple] = set()
        for text in self.inline.values():
            out |= atoms(text)
        for key, text in self.managed.items():
            out |= {("managed-ref", key)} if text is None else atoms(text)
        return out


def _is_aws_managed(arn: str) -> bool:
    return ":aws:policy/" in arn


def _walk(module: Optional[dict]) -> Iterable[dict]:
    if not module:
        return
    yield from module.get("resources") or []
    for child in module.get("child_modules") or []:
        yield from _walk(child)


def _module_of(address: str) -> str:
    """module.a.module.b.aws_x.y[0] -> module.a.module.b (root: "")."""
    m = re.match(r"^((?:module\.[A-Za-z0-9_-]+(?:\[[^\]]*\])?\.)*)", address)
    return m.group(1).rstrip(".") if m else ""


def _config_resources(plan: dict) -> dict[str, dict]:
    """Configuration address (module path without instance keys + type.name) -> resource configuration."""
    out: dict[str, dict] = {}

    def walk(module: dict, prefix: str) -> None:
        for r in module.get("resources") or []:
            out[(prefix + "." if prefix else "") + r["address"]] = r
        for name, call in (module.get("module_calls") or {}).items():
            walk(call.get("module") or {}, (prefix + "." if prefix else "") + f"module.{name}")

    walk((plan.get("configuration") or {}).get("root_module") or {}, "")
    return out


def _strip_keys(address: str) -> str:
    return re.sub(r"\[[^\]]*\]", "", address)


def from_values(resources: list[dict], role: str, plan: Optional[dict] = None) -> RolePolicies:
    """The role's policies in one set of resource values (prior_state or planned_values)."""
    rp = RolePolicies(role)
    by_address = {r["address"]: r for r in resources}
    policies_by_arn = {}
    for r in resources:
        if r.get("type") == "aws_iam_policy":
            arn = (r.get("values") or {}).get("arn")
            if arn:
                policies_by_arn[arn] = r
    config = _config_resources(plan) if plan else {}
    for r in resources:
        if r.get("mode", "managed") != "managed":
            continue
        v = r.get("values") or {}
        if r.get("type") == "aws_iam_role_policy" and v.get("role") == role:
            name = v.get("name") or r["address"]
            text = v.get("policy")
            rp.inline[name] = text if isinstance(text, str) and text.strip() else None
        elif r.get("type") == "aws_iam_role_policy_attachment" and v.get("role") == role:
            arn = v.get("policy_arn")
            if arn:
                if arn in policies_by_arn:
                    rp.managed[arn] = (policies_by_arn[arn].get("values") or {}).get("policy")
                    if rp.managed[arn] is None:
                        rp.unresolved.append(r["address"])
                elif _is_aws_managed(arn):
                    rp.managed[arn] = None
                else:
                    rp.unresolved.append(r["address"])  # a customer managed policy outside this plan
                continue
            # policy_arn known only after apply: follow the configuration reference to the aws_iam_policy.
            target = _referenced_policy(r, config, by_address)
            if target is None:
                rp.unresolved.append(r["address"])
                continue
            text = (target.get("values") or {}).get("policy")
            key = (target.get("values") or {}).get("arn") or target["address"]
            rp.managed[key] = text
            if text is None:
                rp.unresolved.append(r["address"])
    return rp


def _referenced_policy(att: dict, config: dict[str, dict], by_address: dict[str, dict]) -> Optional[dict]:
    cfg = config.get(_strip_keys(att["address"]))
    if not cfg:
        return None
    refs = ((cfg.get("expressions") or {}).get("policy_arn") or {}).get("references") or []
    module = _module_of(att["address"])
    index = att.get("index")
    for ref in refs:
        m = re.match(r"^(aws_iam_policy\.[A-Za-z0-9_-]+)(\[(\d+)\])?(\.arn)?$", ref)
        if not m:
            continue
        base = (module + "." if module else "") + m.group(1)
        candidates = [f"{base}[{m.group(3)}]"] if m.group(3) is not None else []
        if index is not None:
            candidates.append(f"{base}[{json.dumps(index)}]")
        candidates.append(base)
        for c in candidates:
            if c in by_address:
                return by_address[c]
    return None


def _plan_sides(plan: dict) -> tuple[list[dict], list[dict]]:
    if not isinstance(plan, dict) or "planned_values" not in plan:
        raise InputError("not a Terraform plan JSON (no planned_values)")
    prior = list(_walk(((plan.get("prior_state") or {}).get("values") or {}).get("root_module")))
    after = list(_walk((plan.get("planned_values") or {}).get("root_module")))
    return prior, after


def roles_in(resources: list[dict]) -> set[str]:
    out = set()
    for r in resources:
        if r.get("type") == "aws_iam_role":
            name = (r.get("values") or {}).get("name")
            if name:
                out.add(name)
        elif r.get("type") in ("aws_iam_role_policy", "aws_iam_role_policy_attachment"):
            name = (r.get("values") or {}).get("role")
            if name:
                out.add(name)
    return out


# ── snapshots (live, read only) ────────────────────────────────────────────────────────────────────────────────────


def aws_cli(args: list[str]) -> str:
    try:
        out = subprocess.run(["aws", *args, "--output", "json"], capture_output=True, text=True, check=True,
                             timeout=120, stdin=subprocess.DEVNULL)
    except FileNotFoundError as e:
        raise InputError("aws CLI not found") from e
    except subprocess.CalledProcessError as e:
        raise InputError(f"aws {' '.join(args[:2])} failed: {mask_text((e.stderr or '').strip()[:300])}") from e
    except subprocess.TimeoutExpired as e:
        raise InputError(f"aws {' '.join(args[:2])} timed out") from e
    return out.stdout


def _doc_text(doc: Any) -> str:
    """GetRolePolicy / GetPolicyVersion return the document URL-encoded (API) or decoded (CLI); keep JSON text."""
    if isinstance(doc, dict):
        return json.dumps(doc, separators=(",", ":"))
    if isinstance(doc, str):
        text = doc if doc.lstrip().startswith("{") else urllib.parse.unquote(doc)
        json.loads(text)
        return text
    raise InputError("policy document has an unexpected shape")


def snapshot(role: str, base: list[str], run: Runner = aws_cli) -> dict:
    inline: dict[str, str] = {}
    names = json.loads(run(["iam", "list-role-policies", "--role-name", role, *base])).get("PolicyNames", [])
    for name in names:
        doc = json.loads(run(["iam", "get-role-policy", "--role-name", role, "--policy-name", name, *base]))
        inline[name] = _doc_text(doc.get("PolicyDocument"))
    managed: dict[str, Optional[str]] = {}
    attached = json.loads(run(["iam", "list-attached-role-policies", "--role-name", role, *base]))
    for item in attached.get("AttachedPolicies", []):
        arn = item["PolicyArn"]
        if _is_aws_managed(arn):
            managed[arn] = None
            continue
        pol = json.loads(run(["iam", "get-policy", "--policy-arn", arn, *base]))["Policy"]
        ver = json.loads(run(["iam", "get-policy-version", "--policy-arn", arn, "--version-id",
                              pol["DefaultVersionId"], *base]))["PolicyVersion"]
        managed[arn] = _doc_text(ver.get("Document"))
    return {"role": role, "inline": inline, "managed": managed}


def from_snapshot(data: dict) -> RolePolicies:
    if not isinstance(data, dict) or "inline" not in data or "managed" not in data:
        raise InputError("not a snapshot (role / inline / managed)")
    return RolePolicies(data.get("role", ""), dict(data["inline"]), dict(data["managed"]))


# ── size ───────────────────────────────────────────────────────────────────────────────────────────────────────────


@dataclass
class SizeRow:
    role: str
    kind: str  # inline-total | managed | attached-count
    name: str
    size: Optional[int]
    limit: int
    gated: bool

    def over(self, ratio: float) -> bool:
        if self.size is None:
            return False
        if self.kind == "attached-count":
            return self.size > self.limit
        return self.size > int(self.limit * ratio)


def _short(key: str) -> str:
    """A managed policy key for a log line: its name, never the account part of the ARN."""
    return key.rsplit("/", 1)[-1] if key.startswith("arn:") else key


def size_rows(rp: RolePolicies, gated: bool) -> list[SizeRow]:
    rows = []
    known = [t for t in rp.inline.values() if t is not None]
    unknown_inline = [n for n, t in rp.inline.items() if t is None]
    total = sum(minified_size(t) for t in known)
    label = f"{len(rp.inline)} inline" + (f" ({len(unknown_inline)} known after apply)" if unknown_inline else "")
    rows.append(SizeRow(rp.role, "inline-total", label, total, INLINE_LIMIT, gated))
    for key, text in sorted(rp.managed.items()):
        if text is None:
            continue  # AWS managed: not ours to size
        rows.append(SizeRow(rp.role, "managed", _short(key), minified_size(text), MANAGED_LIMIT, gated))
    for addr in rp.unresolved:
        rows.append(SizeRow(rp.role, "managed", _short(addr) + " (known after apply)", None, MANAGED_LIMIT, gated))
    rows.append(SizeRow(rp.role, "attached-count", "attached managed policies",
                        len(rp.managed) + len(rp.unresolved), ATTACHED_QUOTA, gated))
    return rows


def render_size(rows: list[SizeRow], ratio: float) -> str:
    lines = ["## IAM role policy size (AA-1374)", "",
             f"Gate: more than {int(ratio * 100)} % of a limit (inline total {INLINE_LIMIT}, managed policy "
             f"{MANAGED_LIMIT} characters, white space not counted) or more than {ATTACHED_QUOTA} attached policies.",
             "", "| Role | Policy | Characters | Limit | Use | Status |", "|---|---|---|---|---|---|"]
    for r in rows:
        use = "" if r.size is None else f"{(100 * r.size / r.limit):.0f} %"
        if r.size is None:
            status = "known after apply"
        elif r.over(ratio):
            status = "FAIL" if r.gated else "warning"
        else:
            status = "ok"
        size = "?" if r.size is None else str(r.size)
        lines.append(f"| `{r.role}` | {mask_text(r.name)} | {size} | {r.limit} | {use} | {status} |")
    return "\n".join(lines) + "\n"


def cmd_size(args) -> int:
    data = _load(args.input)
    gate, report = re.compile(args.gate_role_regex), re.compile(args.report_role_regex)
    rows: list[SizeRow] = []
    if "planned_values" in data:
        _, after = _plan_sides(data)
        for role in sorted(roles_in(after)):
            if gate.search(role) or report.search(role):
                rows += size_rows(from_values(after, role, data), bool(gate.search(role)))
    else:
        rp = from_snapshot(data)
        rows += size_rows(rp, True)
    text = render_size(rows, args.max_ratio)
    print(text)
    _summary(args.summary, text)
    failed = [r for r in rows if r.gated and r.over(args.max_ratio)]
    for r in rows:
        if r.over(args.max_ratio):
            level = "error" if r.gated else "warning"
            print(f"::{level} title=IAM role policy size::{r.role} {mask_text(r.name)}: {r.size} of {r.limit}",
                  file=sys.stderr)
    if not any(gate.search(r.role) for r in rows) and "planned_values" in data:
        print("::error title=IAM role policy size::no role of the plan matches the gate regex", file=sys.stderr)
        return 1
    return 1 if failed else 0


# ── equivalence ────────────────────────────────────────────────────────────────────────────────────────────────────


def _atom_line(a: tuple) -> str:
    if a[0] == "managed-ref":
        return mask_text(f"attached {a[1]}")
    _, effect, (akind, action), (rkind, resource), cond, principal = a
    action = action if isinstance(action, str) else "[" + ",".join(action) + "]"
    resource = resource if isinstance(resource, str) or resource is None else "[" + ",".join(resource) + "]"
    extra = (" if " + cond if cond else "") + (" " + principal if principal else "")
    return mask_text(f"{effect} {akind} {action} on {rkind} {resource}{extra}")


def diff_report(role: str, before: set[tuple], after: set[tuple]) -> tuple[bool, str]:
    gone, new = sorted(before - after, key=repr), sorted(after - before, key=repr)
    same = not gone and not new
    lines = [f"## Effective permissions of `{role}` (AA-1374)", "",
             f"{len(before)} statement atoms before, {len(after)} after: "
             + ("**equal**." if same else f"**different**: {len(gone)} removed, {len(new)} added.")]
    for title, items in (("Removed", gone), ("Added", new)):
        if items:
            lines += ["", f"{title}:"] + [f"- {_atom_line(a)}" for a in items[:50]]
            if len(items) > 50:
                lines.append(f"- ... {len(items) - 50} more")
    return same, "\n".join(lines) + "\n"


def cmd_plan_diff(args) -> int:
    plan = _load(args.plan)
    prior, after = _plan_sides(plan)
    try:
        b = from_values(prior, args.role, plan).effective()
        a = from_values(after, args.role, plan).effective()
    except InputError as e:
        print(f"iam_role_policies: {e}", file=sys.stderr)
        _summary(args.summary, f"## Effective permissions of `{args.role}` (AA-1374)\n\nnot comparable: "
                 f"{mask_text(str(e))}\n")
        return 0 if args.report_only else 2
    same, text = diff_report(args.role, b, a)
    print(text)
    _summary(args.summary, text)
    return 0 if (same or args.report_only) else 1


def _side(path: str, role: Optional[str], which: str) -> RolePolicies:
    data = _load(path)
    if "planned_values" in data:
        if not role:
            raise InputError("a plan needs --role")
        prior, after = _plan_sides(data)
        return from_values(prior if which == "before" else after, role, data)
    return from_snapshot(data)


def cmd_compare(args) -> int:
    try:
        before = _side(args.before, args.role, "before")
        after = _side(args.after, args.role, "after")
        if before.role and after.role and before.role != after.role:
            raise InputError(f"different roles: {before.role} / {after.role}")
        same, text = diff_report(before.role or args.role or "?", before.effective(), after.effective())
    except InputError as e:
        print(f"iam_role_policies: {e}", file=sys.stderr)
        return 2
    print(text)
    _summary(args.summary, text)
    return 0 if same else 1


def cmd_snapshot(args, run: Runner) -> int:
    base = ["--region", args.region] + (["--profile", args.profile] if args.profile else [])
    data = snapshot(args.role, base, run)
    old = os.umask(0o077)
    try:
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=1, sort_keys=True)
    finally:
        os.umask(old)
    rp = from_snapshot(data)
    print(f"{args.role}: {len(rp.inline)} inline, {len(rp.managed)} attached -> {args.out}")
    return 0


# ── plumbing ───────────────────────────────────────────────────────────────────────────────────────────────────────


def _load(path: str) -> dict:
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError) as e:
        raise InputError(f"{path}: {e}") from e


def _summary(path: Optional[str], text: str) -> None:
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write(text)


def main(argv: Optional[list[str]] = None, *, run: Runner = aws_cli) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("size")
    s.add_argument("input")
    s.add_argument("--gate-role-regex", default=DEFAULT_GATE)
    s.add_argument("--report-role-regex", default=DEFAULT_REPORT)
    s.add_argument("--max-ratio", type=float, default=DEFAULT_MAX_RATIO)
    s.add_argument("--summary")
    d = sub.add_parser("plan-diff")
    d.add_argument("plan")
    d.add_argument("--role", required=True)
    d.add_argument("--report-only", action="store_true")
    d.add_argument("--summary")
    n = sub.add_parser("snapshot")
    n.add_argument("--role", required=True)
    n.add_argument("--out", required=True)
    n.add_argument("--profile")
    n.add_argument("--region", default="us-west-1")
    c = sub.add_parser("compare")
    c.add_argument("before")
    c.add_argument("after")
    c.add_argument("--role")
    c.add_argument("--summary")
    args = p.parse_args(argv)
    try:
        if args.cmd == "size":
            if not 0 < args.max_ratio <= 1:
                raise InputError("--max-ratio must be in (0, 1]")
            return cmd_size(args)
        if args.cmd == "plan-diff":
            return cmd_plan_diff(args)
        if args.cmd == "snapshot":
            return cmd_snapshot(args, run)
        return cmd_compare(args)
    except InputError as e:
        print(f"iam_role_policies: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
