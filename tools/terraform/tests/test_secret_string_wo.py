"""A secret set outside Terraform uses the write-only argument (AA-1425, lesson S296 AA-1182).

Tests check 2 of tools/terraform/scheduler_secret_guard.py (the rule and the waiting list KNOWN_SECRETS are there), its
command line, and that the required Terraform Plan (dev) check and the pre-push hook run it.

Run: python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_secret_string_wo.py
"""
from __future__ import annotations

import os
import re
import sys
import textwrap

import pytest
import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, os.path.abspath(os.path.join(HERE, "..")))
import scheduler_secret_guard as guard  # noqa: E402
from scheduler_secret_guard import KNOWN_SECRETS, secret_version_findings, secret_violations  # noqa: E402


BAD = [
    '''
    resource "aws_secretsmanager_secret_version" "dsn" {
      secret_id     = aws_secretsmanager_secret.dsn.id
      secret_string = "REPLACE_ME"
      lifecycle {
        ignore_changes = [secret_string]
      }
    }
    ''',
    '''
    resource "aws_secretsmanager_secret_version" "dsn" {
      secret_id     = aws_secretsmanager_secret.dsn.id
      secret_string = jsonencode({ url = "set-by-cli" })
      lifecycle {
        ignore_changes = [secret_string, version_stages]
      }
    }
    ''',
    '''
    resource "aws_secretsmanager_secret_version" "dsn" {
      secret_id     = aws_secretsmanager_secret.dsn.id
      secret_string = jsonencode({ key = "CHANGE_ME" })
    }
    ''',
]

GOOD = [
    '''
    resource "aws_secretsmanager_secret_version" "key" {
      secret_id                = aws_secretsmanager_secret.key.id
      secret_string_wo         = ephemeral.random_password.key.result
      secret_string_wo_version = var.key_version
    }
    ''',
    '''
    resource "aws_secretsmanager_secret_version" "generated" {
      secret_id     = aws_secretsmanager_secret.generated.id
      secret_string = random_password.generated.result
    }
    ''',
    '''
    resource "aws_secretsmanager_secret_version" "reference" {
      secret_id     = aws_secretsmanager_secret.reference.id
      secret_string = jsonencode({ url = local.todo_list_url })
    }
    ''',
]


@pytest.mark.parametrize("tf", BAD)
def test_a_placeholder_or_ignored_secret_string_is_refused(tf):
    assert secret_version_findings({"demo.tf": textwrap.dedent(tf)}) == ["demo.tf:dsn"]


@pytest.mark.parametrize("tf", GOOD)
def test_write_only_or_a_generated_value_passes(tf):
    assert secret_version_findings({"demo.tf": textwrap.dedent(tf)}) == []


def test_this_repo_has_no_new_placeholder_secret_version():
    assert secret_violations(guard.repo_tf()) == []


def test_a_waiting_entry_that_no_longer_violates_must_be_removed():
    out = secret_violations({"demo.tf": textwrap.dedent(GOOD[0])}, known={"demo.tf:key": "2026-01-01 AA-1 demo"})
    assert len(out) == 1 and "remove it from KNOWN_SECRETS" in out[0]


def test_known_entries_are_dated_with_an_issue():
    for key, why in KNOWN_SECRETS.items():
        assert re.match(r"\d{4}-\d{2}-\d{2} AA-\d+", why), key


# --- the command line and where it runs ------------------------------------------------------------------------------

SCHEDULE_ARN_TRUST = """
data "aws_iam_policy_document" "a" {
  statement {
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [aws_scheduler_schedule.digest.arn]
    }
  }
}
"""


@pytest.mark.parametrize("folder", ["accounts/aa365", "modules/eventbridge"])
def test_cli_refuses_a_bad_secret_and_a_bad_trust_in_any_folder(tmp_path, monkeypatch, capsys, folder):
    monkeypatch.setattr(guard, "KNOWN_SECRETS", {})
    (tmp_path / folder).mkdir(parents=True)
    tf = tmp_path / folder / "demo.tf"
    tf.write_text(textwrap.dedent(BAD[0]) + SCHEDULE_ARN_TRUST, encoding="utf-8")
    summary = tmp_path / "summary.md"
    assert guard.main(["--repo-root", str(tmp_path), "--summary", str(summary)]) == 1
    err = capsys.readouterr().err
    assert f"{folder}/demo.tf:dsn" in err and "schedule-group ARN" in err
    assert f"{folder}/demo.tf:dsn" in summary.read_text(encoding="utf-8")
    tf.write_text(textwrap.dedent(GOOD[0]), encoding="utf-8")
    assert guard.main(["--repo-root", str(tmp_path)]) == 0


def test_cli_fails_closed_when_there_is_nothing_to_scan(tmp_path):
    assert guard.main(["--repo-root", str(tmp_path)]) == 2


def test_the_required_plan_check_runs_it_on_every_pr_before_any_credential():
    with open(os.path.join(REPO_ROOT, ".github", "workflows", "terraform-plan.yml"), encoding="utf-8") as fh:
        wf = yaml.safe_load(fh)
    assert "paths" not in wf[True]["pull_request"]  # PyYAML reads a bare `on:` key as True
    steps = wf["jobs"]["terraform-plan"]["steps"]
    runs = [i for i, s in enumerate(steps) if "tools/terraform/scheduler_secret_guard.py" in s.get("run", "")]
    creds = [i for i, s in enumerate(steps) if "configure-aws-credentials" in s.get("uses", "")]
    assert len(runs) == 1 and runs[0] < creds[0]
    assert "if" not in steps[runs[0]] and "continue-on-error" not in steps[runs[0]]
    with open(os.path.join(REPO_ROOT, "scripts", "pre-push.sh"), encoding="utf-8") as fh:
        assert "tools/terraform/scheduler_secret_guard.py" in fh.read()
