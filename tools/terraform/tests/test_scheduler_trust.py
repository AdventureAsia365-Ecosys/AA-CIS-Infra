"""EventBridge Scheduler execution-role trusts: aws:SourceArn names the schedule GROUP (AA-1425, lesson S296 AA-873).

Tests check 1 of tools/terraform/scheduler_secret_guard.py (the rule is in its docstring). The scan of this repo also runs
in the required Terraform Plan (dev) check on every PR, so a .tf change does not need to trigger these tests.

Run: python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_scheduler_trust.py
"""
from __future__ import annotations

import os
import sys
import textwrap

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.abspath(os.path.join(HERE, "..")))
from scheduler_secret_guard import repo_tf, scheduler_statements, scheduler_trust_findings  # noqa: E402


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
    DOC_TEMPLATE % _arn_condition("local.scheduler_group_arn"),
    JSON_TEMPLATE % '"arn:aws:scheduler:${var.region}:${var.account_id}:schedule-group/default"',
])
def test_source_account_only_or_a_schedule_group_passes(tf):
    assert scheduler_trust_findings({"demo.tf": tf}) == []


def test_other_services_are_not_checked():
    tf = (DOC_TEMPLATE % _arn_condition('"arn:aws:events:us-west-1:ACCOUNT:rule/x"')).replace(
        "scheduler.amazonaws.com", "events.amazonaws.com")
    assert scheduler_trust_findings({"demo.tf": tf}) == []


def test_this_repo_scheduler_trusts_name_the_group_or_the_account():
    files = repo_tf()
    assert scheduler_trust_findings(files) == []
    # Not vacuous: the scan sees the scheduler trusts of the roots.
    statements = sum(len(scheduler_statements(t)) for t in files.values())
    assert statements >= 5, statements
