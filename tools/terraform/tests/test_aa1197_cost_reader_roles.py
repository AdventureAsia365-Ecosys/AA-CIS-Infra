"""AA-1197 (S299): offline guards for the two read-only cost roles the CIS Cost Explorer client assumes (root ADR 0001a
Note S299 for acc1).

1. acc1 AA1-CostExplorer-Reader (accounts/acc1-bedrock/cost_explorer_reader.tf): trust = the acc2 CIS ECS task role only,
   ExternalId aa1197-cost-reader-acc1; permissions = Cost Explorer reads + invoice summaries / PDF (+ the
   aws-portal:ViewBilling read both invoice operations authorize), nothing else; tagged Component billing.
2. management AA4-CostExplorer-Reader (accounts/management/cost_explorer_reader.tf): trust = the CIS ECS task role of
   the account named by the input cost_reader_caller_account_id (no literal ID; null = no role), ExternalId
   aa1197-cost-reader-mgmt; permissions = the three Cost Explorer reads only; the input is in terraform.tfvars.example.
3. acc2 grant (accounts/aa365/cost_explorer_satellite_assume.tf): sts:AssumeRole on exactly the two new roles, built
   from local.bedrock_acct_payer (acc1) and var.org_management_account_id (management), each statement left out when
   its ID is unset; acc3's statement unchanged.
4. The static trust inventory acknowledges both trusts for the CIS task role only.

Offline: reads the files; no Terraform, no AWS. Run from the repo root:
python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1197_cost_reader_roles.py
"""
from __future__ import annotations

import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ACC1 = (ROOT / "accounts" / "acc1-bedrock" / "cost_explorer_reader.tf").read_text(encoding="utf-8")
MGMT = (ROOT / "accounts" / "management" / "cost_explorer_reader.tf").read_text(encoding="utf-8")
MGMT_EXAMPLE = (ROOT / "accounts" / "management" / "terraform.tfvars.example").read_text(encoding="utf-8")
GRANT = (ROOT / "accounts" / "aa365" / "cost_explorer_satellite_assume.tf").read_text(encoding="utf-8")
ALLOW = json.loads((ROOT / "tools" / "terraform" / "iam_trust_allowlist.json").read_text(encoding="utf-8"))

ACCOUNT_ID = re.compile(r"(?<![0-9])\d{12}(?![0-9])")
CE_READS = ["ce:GetCostAndUsage", "ce:GetCostForecast", "ce:GetDimensionValues"]


def _code(text: str) -> str:
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def _block(text: str, opener: str) -> str:
    start = text.index(opener)
    depth = 0
    for i in range(start, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[start : i + 1]
    raise AssertionError(f"unclosed block: {opener}")


def _actions(policy_block: str) -> list[str]:
    return re.findall(r'"([a-z0-9-]+:[A-Za-z]+)"', " ".join(re.findall(r"Action\s*=\s*\[([^\]]*)\]", policy_block)))


# --- 1. acc1 -----------------------------------------------------------------------------------------------------------

def test_acc1_role_trusts_only_the_cis_task_role_with_its_external_id():
    role = _block(ACC1, 'resource "aws_iam_role" "cost_explorer_reader" {')
    assert 'name                 = "AA1-CostExplorer-Reader"' in role
    principals = re.findall(r"Principal\s*=\s*\{\s*AWS\s*=\s*\"([^\"]+)\"", role)
    assert len(principals) == 1 and principals[0].endswith(":role/aa-cis-dev-ecs-task-role")
    assert '"sts:ExternalId" = local.cost_reader_external_id' in role
    assert 'cost_reader_external_id = "aa1197-cost-reader-acc1"' in ACC1
    assert 'tags = { Component = "billing", Issue = "AA-1197" }' in role


def test_acc1_policy_is_cost_and_invoice_reads_only():
    policy = _block(ACC1, 'resource "aws_iam_role_policy" "cost_explorer_reader_policy" {')
    assert sorted(_actions(policy)) == sorted(CE_READS + [
        "invoicing:ListInvoiceSummaries", "invoicing:GetInvoicePDF", "aws-portal:ViewBilling"])
    assert '"Deny"' not in policy and "NotAction" not in policy


def test_acc1_file_holds_no_id_but_acc2s():
    ids = set(ACCOUNT_ID.findall(_code(ACC1)))
    assert len(ids) == 1  # acc2, in the literal principal ARN (test_aa1095_acc1_no_id.py checks which one)


# --- 2. management ------------------------------------------------------------------------------------------------------

def test_mgmt_role_is_gated_on_the_caller_input_and_writes_no_id():
    assert not ACCOUNT_ID.search(MGMT)
    var = _block(MGMT, 'variable "cost_reader_caller_account_id" {')
    assert "default     = null" in var
    assert "cost_reader_enabled     = var.cost_reader_caller_account_id != null" in MGMT
    role = _block(MGMT, 'resource "aws_iam_role" "cost_explorer_reader" {')
    assert "count = local.cost_reader_enabled ? 1 : 0" in role
    assert 'name                 = "AA4-CostExplorer-Reader"' in role
    assert ('Principal = { AWS = "arn:aws:iam::${var.cost_reader_caller_account_id}:role/aa-cis-dev-ecs-task-role" }'
            in role)
    assert '"sts:ExternalId" = local.cost_reader_external_id' in role
    assert 'cost_reader_external_id = "aa1197-cost-reader-mgmt"' in MGMT
    assert 'Component = "billing"' in role


def test_mgmt_policy_is_the_three_cost_explorer_reads_only():
    policy = _block(MGMT, 'resource "aws_iam_role_policy" "cost_explorer_reader_policy" {')
    assert "count = local.cost_reader_enabled ? 1 : 0" in policy
    assert sorted(_actions(policy)) == sorted(CE_READS)


def test_mgmt_input_is_documented_with_a_placeholder():
    assert '# cost_reader_caller_account_id = "<12-digit id of the nonprod account>"' in MGMT_EXAMPLE


# --- 3. acc2 grant -------------------------------------------------------------------------------------------------------

def test_acc2_grant_assumes_exactly_the_three_reader_roles():
    code = _code(GRANT)
    resources = re.findall(r'Resource\s*=\s*"([^"]+)"', code)
    assert resources == [
        "arn:aws:iam::786888028788:role/AA3-CostExplorer-Reader",
        "arn:aws:iam::${local.bedrock_acct_payer}:role/AA1-CostExplorer-Reader",
        "arn:aws:iam::${local.cost_reader_mgmt_account}:role/AA4-CostExplorer-Reader",
    ]
    assert set(re.findall(r'Action\s*=\s*"([^"]+)"', code)) == {"sts:AssumeRole"}


def test_acc2_grant_leaves_unset_accounts_out():
    code = _code(GRANT)
    assert 'local.bedrock_acct_payer == "" ? [] : [' in code
    assert 'local.cost_reader_mgmt_account == "" ? [] : [' in code
    assert ('cost_reader_mgmt_account = var.org_management_account_id == null ? "" : var.org_management_account_id'
            in code)


# --- 4. trust inventory --------------------------------------------------------------------------------------------------

def test_trust_inventory_acknowledges_both_roles_for_the_cis_task_role_only():
    for match in ("accounts/acc1-bedrock:aws_iam_role.cost_explorer_reader",
                  "accounts/management:aws_iam_role.cost_explorer_reader"):
        entries = [e for e in ALLOW["acknowledged"] if e["match"] == match]
        assert len(entries) == 1, match
        assert entries[0]["kind"] == "AWS"
        assert entries[0]["principal"] == "arn:*:iam::*:role/aa-cis-dev-ecs-task-role"
