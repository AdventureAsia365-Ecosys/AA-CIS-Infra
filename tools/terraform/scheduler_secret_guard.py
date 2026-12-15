#!/usr/bin/env python3
"""Scheduler trust and placeholder secret guard (AA-1425): two static checks over every .tf file of accounts/ and modules/.

1. EventBridge Scheduler execution-role trusts (lesson S296 AA-873). A trust statement for scheduler.amazonaws.com that
   conditions on aws:SourceArn must name the schedule-group ARN
   (`arn:aws:scheduler:<region>:<account>:schedule-group/<group>`), never a schedule ARN (`...:schedule/<group>/<name>`):
   the Scheduler validates the role against the group, so a schedule ARN makes CreateSchedule fail. aws:SourceAccount
   alone is fine. Reads jsonencode and aws_iam_policy_document.

2. A secret set outside Terraform uses the write-only argument (lesson S296 AA-1182).
   `lifecycle { ignore_changes = [secret_string] }` does not keep the live value out of the state: every refresh reads the
   current value back. So an aws_secretsmanager_secret_version that Terraform only seeds with a placeholder (a literal
   such as "REPLACE_ME"), or whose secret_string is ignored, must use secret_string_wo + secret_string_wo_version (as
   modules/elasticache does), or the secret is created outside Terraform. The existing case waits in KNOWN_SECRETS; an
   entry that no longer violates must be removed, so the list only shrinks.

No AWS, no Terraform, stdlib only. CI: the required "Terraform Plan (dev)" check (.github/workflows/terraform-plan.yml)
before any credential, on every PR, plus scripts/pre-push.sh on any .tf change.

    python3 tools/terraform/scheduler_secret_guard.py [--summary $GITHUB_STEP_SUMMARY]

Output: file paths, resource names and source expressions only. Exit 0 = clean, 1 = violations, 2 = nothing to scan (fail closed).
"""
from __future__ import annotations

import argparse
import os
import re
import sys
from typing import Optional

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE)
# The HCL helpers of the IAM trust inventory (S271 G13): bracket matching that skips strings, comments and heredocs.
from iam_trust_inventory import _block_end, _blocks, _strip_comments, _sub_blocks, _value_after  # noqa: E402

SCHEDULER = "scheduler.amazonaws.com"
SOURCE_ARN = "aws:SourceArn"

# "<path>:<resource name>" -> why it waits (dated). Remove the entry in the PR that moves it to secret_string_wo.
KNOWN_SECRETS = {
    "modules/environment/tripplanner.tf:tripplanner_db": "2026-12-15 AA-1425: TripPlanner DSN seeded with REPLACE_ME, "
                                                          "value set by CLI; move to secret_string_wo (AA-1182 follow-up)",
}
PLACEHOLDER = re.compile(r"REPLACE|CHANGE_?ME|PLACEHOLDER|TODO|DUMMY", re.I)


def repo_tf(repo_root: str = REPO_ROOT) -> dict[str, str]:
    """{repo-relative path: text} of every .tf file under accounts/ and modules/."""
    files = {}
    for top in ("accounts", "modules"):
        for base, dirs, names in os.walk(os.path.join(repo_root, top)):
            dirs[:] = [d for d in dirs if not d.startswith(".")]
            for n in names:
                if n.endswith(".tf"):
                    p = os.path.join(base, n)
                    with open(p, encoding="utf-8") as fh:
                        files[os.path.relpath(p, repo_root).replace(os.sep, "/")] = fh.read()
    return files


# --- 1. scheduler trusts ---------------------------------------------------------------------------------------------

def _jsonencode_statements(text: str) -> list[str]:
    """The innermost `{ ... }` blocks that hold a Principal (one IAM statement each) and name the Scheduler."""
    out = []
    for m in re.finditer(r"\{", text):
        block = text[m.start():_block_end(text, m.start())]
        if SCHEDULER in block and re.search(r"(?<![\w\"])Principal\s*=", block) and "Statement" not in block:
            out.append(block)
    # Keep only the innermost statement blocks (a statement block never contains another one).
    return [b for b in out if not any(o != b and o in b for o in out)]


def scheduler_statements(raw: str) -> list[str]:
    """Every trust statement of one .tf text that names the Scheduler."""
    text = _strip_comments(raw)
    return [s for s in _sub_blocks(text, "statement") if SCHEDULER in s] + _jsonencode_statements(text)


def _source_arn_values(statement: str) -> list[str]:
    values = []
    # aws_iam_policy_document: condition { variable = "aws:SourceArn" values = [...] }
    for cond in _sub_blocks(statement, "condition"):
        if (_value_after(cond, "variable") or "").strip('"') == SOURCE_ARN:
            values.append(_value_after(cond, "values") or "")
    # jsonencode: Condition = { ArnLike = { "aws:SourceArn" = "..." } }
    for m in re.finditer(r'"aws:SourceArn"\s*=\s*', statement):
        rest = statement[m.end():]
        values.append(rest[:_block_end(rest, 0, "[", "]")] if rest.startswith("[") else rest.split("\n", 1)[0])
    return values


def scheduler_trust_findings(files: dict[str, str]) -> list[str]:
    """{path: text} -> one finding per scheduler trust statement whose aws:SourceArn is not a schedule group."""
    findings = []
    for path, raw in sorted(files.items()):
        for stmt in scheduler_statements(raw):
            for value in _source_arn_values(stmt):
                group = re.search(r"schedule-group/|schedule_group|\b(?:local|var|module)\.[\w.]*group", value)
                schedule = re.search(r":schedule/|aws_scheduler_schedule\.", value)
                if schedule or not group:
                    findings.append(f"{path}: scheduler trust aws:SourceArn {value.strip()[:120]!r} must be the "
                                    "schedule-group ARN (...:schedule-group/<group>), not a schedule ARN")
    return findings


# --- 2. placeholder secret versions ----------------------------------------------------------------------------------

def _is_placeholder(expr: str) -> bool:
    expr = expr.strip()
    literal = expr.startswith('"') and expr.endswith('"') and "${" not in expr
    # only words inside a string literal: local.todo_list_url is a reference, not a placeholder
    return literal or any(PLACEHOLDER.search(text) for text in re.findall(r'"[^"]*"', expr))


def secret_version_findings(files: dict[str, str]) -> list[str]:
    """{path: text} -> '<path>:<name>' of each secret version with a placeholder or an ignored secret_string and no
    secret_string_wo."""
    found = []
    for path, raw in sorted(files.items()):
        for name, body in _blocks(_strip_comments(raw), 'resource "aws_secretsmanager_secret_version"'):
            if re.search(r"\bsecret_string_wo\s*=", body):
                continue
            value = _value_after(body, "secret_string")
            ignored = any(re.search(r"\bsecret_string\b", _value_after(lc, "ignore_changes") or "")
                          for lc in _sub_blocks(body, "lifecycle"))
            if ignored or (value is not None and _is_placeholder(value)):
                found.append(f"{path}:{name}")
    return found


def secret_violations(files: dict[str, str], known: Optional[dict] = None) -> list[str]:
    """New placeholder secret versions, plus the KNOWN_SECRETS entries that no longer violate."""
    known = KNOWN_SECRETS if known is None else known
    found = secret_version_findings(files)
    out = [f"{f}: use secret_string_wo + secret_string_wo_version (ignore_changes still writes the live value to state)"
           for f in found if f not in known]
    out += [f"{k}: no longer a placeholder, remove it from KNOWN_SECRETS in tools/terraform/scheduler_secret_guard.py"
            for k in known if k not in found]
    return out


def main(argv: Optional[list] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo-root", default=REPO_ROOT, help="repository root (default: this checkout)")
    ap.add_argument("--summary", help="append the report to this file (e.g. $GITHUB_STEP_SUMMARY)")
    args = ap.parse_args(argv)
    files = repo_tf(args.repo_root)
    if not files:
        text, code = "Scheduler trust and placeholder secrets: ERROR, no .tf file under accounts/ or modules/ (fail closed).", 2
    else:
        violations = scheduler_trust_findings(files) + secret_violations(files)
        trusts = sum(len(scheduler_statements(t)) for t in files.values())
        head = (f"Scheduler trust and placeholder secrets (static): {len(files)} .tf file(s), {trusts} scheduler trust "
                f"statement(s), {len(KNOWN_SECRETS)} waiting secret(s).")
        text = "\n".join([head, *(f"- {v}" for v in violations)] if violations else [head + " OK."])
        code = 1 if violations else 0
    print(text, file=sys.stderr if code else sys.stdout)
    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as fh:
            fh.write("### Scheduler trust and placeholder secret guard\n\n" + text + "\n\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
