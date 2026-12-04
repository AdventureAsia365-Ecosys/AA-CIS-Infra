# =============================================================================
# AA-1197 (S299) — AA1-CostExplorer-Reader on account 1 (acc1): a READ-ONLY cost role (root ADR 0001a, Note S299).
#
# Why. acc1 serves the gateway's Bedrock chat models (AA-1095) and is the payer of the AWS Organization that holds acc1
# and acc3 (S277), so its Cost Explorer and its invoices cover both accounts. The CIS admin's monthly AWS bills and the
# whole-system cost statement (AA-1197) need those months; the tech lead allowed this one more role on acc1 (30/11/2026).
# Still no data, secret, compute or other workload on acc1.
#
# Shape: the acc3 AA3-CostExplorer-Reader pattern (accounts/acc3-bedrock/cost_explorer_reader.tf).
#   - trust: the acc2 CIS ECS task role only (api and worker share it, modules/ecs aws_iam_role.ecs_task), by literal
#     ARN like the invoker role in main.tf (tools/terraform/iam_trust_inventory.py reads principals statically; the
#     acknowledgement is in tools/terraform/iam_trust_allowlist.json), ExternalId pinned. The caller grant is the
#     AssumeCostExplorerReaderAcc1 statement of accounts/aa365/cost_explorer_satellite_assume.tf; the CIS app builds
#     the role ARN from the task env BEDROCK_ACCT_PAYER (modules/ecs), so this public repo carries no acc1 ID.
#   - permissions: read only. Cost Explorer GetCostAndUsage / GetCostForecast / GetDimensionValues (no resource-level
#     permission in Cost Explorer: Resource "*" is the only form AWS accepts) and the AWS Invoicing reads
#     ListInvoiceSummaries / GetInvoicePDF (no resource type either). AWS Invoicing also authorizes
#     aws-portal:ViewBilling (Read) on both operations, so that action is granted too; it is a read of billing data, no
#     write. Action names: https://docs.aws.amazon.com/service-authorization/latest/reference/list_invoicing.html
#     (section "API operations defined by AWS Invoicing Service", read 30/11/2026).
#   - nothing else: no write, no Budgets, no CUR / Data Exports, no Organizations call.
#
# ExternalId aa1197-cost-reader-acc1: the value the CIS Cost Explorer client sends. Not a secret (acc3's is public in
# this repo too); it pins the trust to that assume call.
#
# Cost: 0 USD for the role (IAM is free). Each Cost Explorer API request is 0.01 USD (about 0.30 USD a month for the
# monthly bill job across the accounts); ListInvoiceSummaries / GetInvoicePDF carry no charge.
# =============================================================================

locals {
  cost_reader_external_id = "aa1197-cost-reader-acc1"
}

resource "aws_iam_role" "cost_explorer_reader" {
  name                 = "AA1-CostExplorer-Reader"
  description          = "AA-1197: the acc2 CIS task role reads acc1 Cost Explorer and invoices, read only (root ADR 0001a, Note S299)"
  max_session_duration = 3600

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowAcc2ECSTaskRoleAssume"
        Effect = "Allow"
        # The CIS ECS task role (acc2), a literal like main.tf's AllowAcc2ECSTaskRoleAssume (static trust inventory).
        Principal = { AWS = "arn:aws:iam::005097885195:role/aa-cis-dev-ecs-task-role" }
        Action    = "sts:AssumeRole"
        Condition = {
          StringEquals = { "sts:ExternalId" = local.cost_reader_external_id }
        }
      }
    ]
  })

  tags = { Component = "billing", Issue = "AA-1197" } # tagging standard (FIN-03): a billing read, not the llm role
}

resource "aws_iam_role_policy" "cost_explorer_reader_policy" {
  name = "CostAndInvoiceReadOnly"
  role = aws_iam_role.cost_explorer_reader.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "CostExplorerRead"
        Effect   = "Allow"
        Action   = ["ce:GetCostAndUsage", "ce:GetCostForecast", "ce:GetDimensionValues"]
        Resource = "*"
      },
      {
        # ListInvoiceSummaries / GetInvoicePDF also authorize aws-portal:ViewBilling (service authorization
        # reference, list_invoicing.html, linked in the header).
        Sid      = "InvoiceRead"
        Effect   = "Allow"
        Action   = ["invoicing:ListInvoiceSummaries", "invoicing:GetInvoicePDF", "aws-portal:ViewBilling"]
        Resource = "*"
      }
    ]
  })
}
