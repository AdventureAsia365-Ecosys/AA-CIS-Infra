# =============================================================================
# AA-623 — grant acc2's ECS task role permission to assume the
# AA3-CostExplorer-Reader (acc3) role, so the CE reconcile job can read the
# satellite account's own Cost Explorer data. AA-998: the acc1
# AA-CostExplorer-Reader grant is removed (acc1 left the ecosystem).
# Mirrors bedrock_satellite_assume.tf's shape (separate resource, does
# NOT touch that file or the Bedrock statements in it).
#
# acc2 itself already has direct `ce:GetCostAndUsage` on its own task role
# (modules/ecs/main.tf ecs_task_infra_status_readonly, AA-623 PR #68) — no
# AssumeRole needed for acc2's own costs, only for reaching acc3.
#
# AA-1197 (S299, tech lead decision 30/11/2026; root ADR 0001a Note S299): two more read-only cost roles for the
# monthly AWS bills and the whole-system cost statement, each statement present only when its account ID input is set
# (an unset secret leaves the policy exactly as before, in place):
#   - AssumeCostExplorerReaderAcc1: acc1's AA1-CostExplorer-Reader (accounts/acc1-bedrock/cost_explorer_reader.tf;
#     Cost Explorer + invoice summaries / PDF; acc1 pays the organization of acc1 + acc3). acc1's ID is
#     local.bedrock_acct_payer (bedrock_satellite_assume.tf, repo secret BEDROCK_ACCT_PAYER_ID); the CIS app gets it
#     as env BEDROCK_ACCT_PAYER.
#   - AssumeCostExplorerReaderMgmt: the management account's AA4-CostExplorer-Reader
#     (accounts/management/cost_explorer_reader.tf; pro forma Cost Explorer under the Billing Transfer). Its ID is
#     var.org_management_account_id (org_access.tf, repo secret MGMT_ACCOUNT_ID); the CIS app gets it as env
#     AWS_MGMT_ACCOUNT_ID.
# Cost: 0 USD (IAM); 0.01 USD per Cost Explorer request on the called account.
# =============================================================================

locals {
  cost_reader_mgmt_account = var.org_management_account_id == null ? "" : var.org_management_account_id
}

resource "aws_iam_role_policy" "ecs_assume_cost_explorer_reader" {
  name = "aa-cis-dev-ecs-assume-cost-explorer-reader"
  role = module.ecs.task_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid      = "AssumeSatelliteCostExplorerReaderAcc3"
        Effect   = "Allow"
        Action   = "sts:AssumeRole"
        Resource = "arn:aws:iam::786888028788:role/AA3-CostExplorer-Reader"
      }
      ],
      local.bedrock_acct_payer == "" ? [] : [
        {
          Sid      = "AssumeCostExplorerReaderAcc1"
          Effect   = "Allow"
          Action   = "sts:AssumeRole"
          Resource = "arn:aws:iam::${local.bedrock_acct_payer}:role/AA1-CostExplorer-Reader"
        }
      ],
      local.cost_reader_mgmt_account == "" ? [] : [
        {
          Sid      = "AssumeCostExplorerReaderMgmt"
          Effect   = "Allow"
          Action   = "sts:AssumeRole"
          Resource = "arn:aws:iam::${local.cost_reader_mgmt_account}:role/AA4-CostExplorer-Reader"
        }
    ])
  })
}
