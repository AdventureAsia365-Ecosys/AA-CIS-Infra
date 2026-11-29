# =============================================================================
# AA-1197 (S299) — AA4-CostExplorer-Reader in the management account: a READ-ONLY Cost Explorer role.
#
# Why. From 02/12/2026 the nonprod (infrastructure) account is a member of this organization, and under the Billing
# Transfer (start 2026-12-01) this management account sees the organization's pro forma cost in Cost Explorer. The CIS
# admin's monthly AWS bills and the whole-system cost statement (AA-1197) read those months through this role.
#
# Shape: the acc3 AA3-CostExplorer-Reader pattern (accounts/acc3-bedrock/cost_explorer_reader.tf).
#   - trust: the nonprod account's CIS ECS task role only (aa-cis-dev-ecs-task-role; api and worker share it), with a
#     pinned ExternalId. This root writes no account ID (versions.tf header), so the caller account is the input
#     cost_reader_caller_account_id (git-ignored terraform.tfvars and the MGMT_TFVARS secret). Unset (null, the
#     default): no role, so a plan with older inputs shows no change. The caller grant is the
#     AssumeCostExplorerReaderMgmt statement of accounts/aa365/cost_explorer_satellite_assume.tf; the CIS app builds the
#     role ARN from the task env AWS_MGMT_ACCOUNT_ID (modules/ecs, repo secret MGMT_ACCOUNT_ID).
#   - permissions: Cost Explorer GetCostAndUsage / GetCostForecast / GetDimensionValues only (read; no resource-level
#     permission in Cost Explorer, so Resource "*" is the only form AWS accepts). No invoices here: the Billing
#     Transfer's invoices are issued to the bill-transfer account, not to this one.
#
# Applied locally (README §4 wrapper, profile aa-mgmt): the CI apply role's boundary denies every IAM role write
# (README §11), so this file is a bootstrap object like cicd.tf and org_member_access.tf.
#
# Cost: 0 USD for the role (IAM is free). Each Cost Explorer API request is 0.01 USD (about 0.30 USD a month for the
# monthly bill job across the accounts).
# =============================================================================

variable "cost_reader_caller_account_id" {
  description = "AA-1197: 12-digit ID of the nonprod (infrastructure) account whose CIS ECS task role assumes AA4-CostExplorer-Reader. Only in the git-ignored terraform.tfvars and the MGMT_TFVARS secret. Null: the role is not created."
  type        = string
  default     = null

  validation {
    condition     = var.cost_reader_caller_account_id == null || can(regex("^[0-9]{12}$", var.cost_reader_caller_account_id))
    error_message = "cost_reader_caller_account_id must be null or a 12-digit AWS account ID."
  }
}

locals {
  cost_reader_external_id = "aa1197-cost-reader-mgmt"
  cost_reader_enabled     = var.cost_reader_caller_account_id != null
}

resource "aws_iam_role" "cost_explorer_reader" {
  count = local.cost_reader_enabled ? 1 : 0

  name                 = "AA4-CostExplorer-Reader"
  description          = "AA-1197: the nonprod CIS task role reads this organization's Cost Explorer, read only"
  max_session_duration = 3600

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowNonprodCisTaskRoleAssume"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${var.cost_reader_caller_account_id}:role/aa-cis-dev-ecs-task-role" }
        Action    = "sts:AssumeRole"
        Condition = {
          StringEquals = { "sts:ExternalId" = local.cost_reader_external_id }
        }
      }
    ]
  })

  tags = { Component = "billing", Issue = "AA-1197" } # tagging standard (FIN-03); App stays the root default
}

resource "aws_iam_role_policy" "cost_explorer_reader_policy" {
  count = local.cost_reader_enabled ? 1 : 0

  name = "CostExplorerReadOnly"
  role = aws_iam_role.cost_explorer_reader[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "CostExplorerRead"
        Effect   = "Allow"
        Action   = ["ce:GetCostAndUsage", "ce:GetCostForecast", "ce:GetDimensionValues"]
        Resource = "*"
      }
    ]
  })
}

output "cost_explorer_reader_role_arn" {
  description = "AA-1197: AA4-CostExplorer-Reader (null while cost_reader_caller_account_id is unset)."
  value       = local.cost_reader_enabled ? aws_iam_role.cost_explorer_reader[0].arn : null
}
