"""EventBridge Scheduler execution-role trusts: aws:SourceArn names the schedule GROUP (AA-1425, lesson S296 AA-873).

A trust statement for scheduler.amazonaws.com that conditions on aws:SourceArn must name the schedule-group ARN
(`arn:aws:scheduler:<region>:<account>:schedule-group/<group>`), never a schedule ARN (`...:schedule/<group>/<name>`):
the Scheduler validates the role against the group, so a schedule ARN makes CreateSchedule fail. aws:SourceAccount
alone is fine. Offline: scans the .tf files of accounts/ and modules/ (jsonencode and aws_iam_policy_document).

Run: python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_scheduler_trust.py
"""
from __future__ import annotations

import os
import re
import sys
import textwrap

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, os.path.abspath(os.path.join(HERE, "..")))
from iam_trust_inventory import _block_end, _strip_comments, _sub_blocks, _value_after  # noqa: E402

SCHEDULER = "scheduler.amazonaws.com"
SOURCE_ARN = "aws:SourceArn"


def _jsonencode_statements(text: str) -> list[str]:
    """The innermost `{ ... }` blocks that hold a Principal (one IAM statement each) and name the Scheduler."""
    out = []
    for m in re.finditer(r"\{", text):
        block = text[m.start():_block_end(text, m.start())]
        if SCHEDULER in block and re.search(r"(?<![\w\"])Principal\s*=", block) and "Statement" not in block:
            out.append(block)
    # Keep only the innermost statement blocks (a statement block never contains another one).
    return [b for b in out if not any(o != b and o in b for o in out)]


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
        text = _strip_comments(raw)
        statements = [s for s in _sub_blocks(text, "statement") if SCHEDULER in s]
        statements += _jsonencode_statements(text)
        for stmt in statements:
            for value in _source_arn_values(stmt):
                group = re.search(r"schedule-group/|schedule_group", value)
                schedule = re.search(r":schedule/|aws_scheduler_schedule\.", value)
                if schedule or not group:
                    findings.append(f"{path}: scheduler trust aws:SourceArn {value.strip()[:120]!r} must be the "
                                    "schedule-group ARN (...:schedule-group/<group>), not a schedule ARN")
    return findings


def _repo_tf() -> dict[str, str]:
    files = {}
    for top in ("accounts", "modules"):
        for base, dirs, names in os.walk(os.path.join(REPO_ROOT, top)):
            dirs[:] = [d for d in dirs if not d.startswith(".")]
            for n in names:
                if n.endswith(".tf"):
                    p = os.path.join(base, n)
                    with open(p, encoding="utf-8") as fh:
                        files[os.path.relpath(p, REPO_ROOT)] = fh.read()
    return files


DOC_TEMPLATE = textwrap.dedent('''
    data "aws_iam_policy_document" "scheduler_assume" {
      statement {
        actions = ["sts:AssumeRole"]
        principals {
          type        = "Service"
          identifiers = ["scheduler.amazonaws.com"]
        }
        condition {
          test     = "StringEquals"
          variable = "aws:SourceAccount"
          values   = [var.account_id]
        }
        %s
      }
    }
''')

JSON_TEMPLATE = textwrap.dedent('''
    resource "aws_iam_role" "scheduler" {
      name = "demo-scheduler"
      assume_role_policy = jsonencode({
        Version = "2012-10-17"
        Statement = [{
          Effect    = "Allow"
          Principal = { Service = "scheduler.amazonaws.com" }
          Action    = "sts:AssumeRole"
          Condition = { ArnLike = { "aws:SourceArn" = %s } }
        }]
      })
    }
''')


def _arn_condition(value: str) -> str:
    return 'condition {\n      test     = "ArnLike"\n      variable = "aws:SourceArn"\n      values   = [%s]\n    }' % value


@pytest.mark.parametrize("tf", [
    DOC_TEMPLATE % _arn_condition('"arn:aws:scheduler:${var.region}:${var.account_id}:schedule/default/x"'),
    DOC_TEMPLATE % _arn_condition("aws_scheduler_schedule.digest.arn"),
    JSON_TEMPLATE % '"arn:aws:scheduler:${var.region}:${var.account_id}:schedule/default/x"',
])
def test_a_schedule_arn_in_the_trust_is_refused(tf):
    assert len(scheduler_trust_findings({"demo.tf": tf})) == 1


@pytest.mark.parametrize("tf", [
    DOC_TEMPLATE % "",
    DOC_TEMPLATE % _arn_condition('"arn:aws:scheduler:${var.region}:${var.account_id}:schedule-group/default"'),
    DOC_TEMPLATE % _arn_condition("aws_scheduler_schedule_group.jobs.arn"),
    JSON_TEMPLATE % '"arn:aws:scheduler:${var.region}:${var.account_id}:schedule-group/default"',
])
def test_source_account_only_or_a_schedule_group_passes(tf):
    assert scheduler_trust_findings({"demo.tf": tf}) == []


def test_other_services_are_not_checked():
    tf = (DOC_TEMPLATE % _arn_condition('"arn:aws:events:us-west-1:ACCOUNT:rule/x"')).replace(
        "scheduler.amazonaws.com", "events.amazonaws.com")
    assert scheduler_trust_findings({"demo.tf": tf}) == []


def test_this_repo_scheduler_trusts_name_the_group_or_the_account():
    files = _repo_tf()
    assert scheduler_trust_findings(files) == []
    # Not vacuous: the scan sees the scheduler trusts of the roots.
    statements = sum(len([s for s in _sub_blocks(_strip_comments(t), "statement") if SCHEDULER in s])
                     + len(_jsonencode_statements(_strip_comments(t))) for t in files.values())
    assert statements >= 5, statements
