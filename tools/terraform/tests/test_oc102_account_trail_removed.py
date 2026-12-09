"""Static tests for ops calendar OC-102 (AA-1004, S309): the nonprod account's own trail is gone, the organization trail
feeds its CloudTrail EventBridge rules, and the old log bucket and key stay until the Object Lock retention ends.

Offline: reads the .tf files; no Terraform, no AWS. Run from the repo root:
python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_oc102_account_trail_removed.py
"""
from __future__ import annotations

import glob
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
AA365 = os.path.join(REPO_ROOT, "accounts", "aa365")
MGMT_TRAIL = os.path.join(REPO_ROOT, "accounts", "management", "cloudtrail.tf")


def _code(path: str) -> str:
    """The file without comment lines (headers explain the removed trail by name)."""
    with open(path, encoding="utf-8") as fh:
        return "\n".join(line for line in fh.read().splitlines() if not line.lstrip().startswith("#"))


AA365_CODE = {os.path.basename(p): _code(p) for p in sorted(glob.glob(os.path.join(AA365, "*.tf")))}
ALL_AA365 = "\n".join(AA365_CODE.values())


def _block(code: str, opener: str) -> str:
    start = code.index(opener)
    depth = 0
    for i in range(start, len(code)):
        if code[i] == "{":
            depth += 1
        elif code[i] == "}":
            depth -= 1
            if depth == 0:
                return code[start:i + 1]
    raise AssertionError(f"unbalanced block after {opener!r}")


def test_no_trail_resource_left_in_the_account_root():
    assert not re.search(r'resource\s+"aws_cloudtrail"', ALL_AA365)
    assert "aws_cloudtrail.main" not in ALL_AA365


def test_log_bucket_key_and_retention_stay():
    for opener in (
        'resource "aws_s3_bucket" "cloudtrail_logs"',
        'resource "aws_s3_bucket_policy" "cloudtrail_logs"',
        'resource "aws_s3_bucket_lifecycle_configuration" "cloudtrail_logs"',
        'resource "aws_s3_bucket_versioning" "cloudtrail_logs"',
        'resource "aws_s3_bucket_object_lock_configuration" "cloudtrail_logs"',
        'resource "aws_s3_bucket_public_access_block" "cloudtrail_logs"',
        'resource "aws_kms_key" "cloudtrail"',
    ):
        assert opener in ALL_AA365, opener
    lock = _block(ALL_AA365, 'resource "aws_s3_bucket_object_lock_configuration" "cloudtrail_logs"')
    assert '"GOVERNANCE"' in lock and "365" in lock


def test_policies_still_name_the_old_trail_arn_for_a_one_resource_rollback():
    obs = AA365_CODE["observability.tf"]
    assert "cloudtrail_trail_name = " in obs and "cloudtrail_trail_arn  = " in obs
    bucket_policy = _block(obs, 'data "aws_iam_policy_document" "cloudtrail_logs"')
    assert bucket_policy.count("local.cloudtrail_trail_arn") == 2
    key_policy = _block(AA365_CODE["security_cloudtrail.tf"], 'data "aws_iam_policy_document" "cloudtrail_kms"')
    assert key_policy.count("local.cloudtrail_trail_arn") == 2


def test_rules_that_need_read_only_events_exist_so_the_org_trail_must_log_reads():
    # identity_alerts.tf / security_*.tf rely on read-only management events (GetSecretValue, AssumeRoleWithSAML).
    assert "ENABLED_WITH_ALL_CLOUDTRAIL_MANAGEMENT_EVENTS" in AA365_CODE["identity_alerts.tf"]
    org = _block(_code(MGMT_TRAIL), 'resource "aws_cloudtrail" "organization"')
    assert re.search(r"is_organization_trail\s*=\s*true", org)
    assert re.search(r"is_multi_region_trail\s*=\s*true", org)
    assert re.search(r"include_global_service_events\s*=\s*true", org)
    # No selector at all = management events, read + write. A selector that drops read events (or management events)
    # would silently mute the member account's read-only alert rules now that its own trail is gone.
    assert "advanced_event_selector" not in org
    if "event_selector" in org:
        sel = _block(org, "event_selector")
        assert re.search(r'read_write_type\s*=\s*"All"', sel)
        assert not re.search(r"include_management_events\s*=\s*false", sel)
