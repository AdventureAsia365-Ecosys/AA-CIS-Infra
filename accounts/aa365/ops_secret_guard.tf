# =============================================================================
# AA-873 (S261, architecture review F1 step 1) — resource policies on the two ecosystem ops keys:
#
#   aa-ecosys/github/aa-agent-app-key  (ADR 0011)
#   aa-ecosys/ops/linear-api-key
#
# Terraform does NOT manage the secrets: they are referenced by data source (metadata only, never the value),
# so nothing is imported, recreated or deleted, and the value never enters state. Only the resource policy
# below is managed here, same pattern as the break-glass secret (identity_alerts.tf, ADR 0006 decision 11).
# The allowed readers are local.ops_secret_reader_role_arns: the MFA admin role (CLI profile aa365-admin) and, since
# AA-1004 (S305), the company Identity Center permission set var.identity_admin_sso_permission_set_name (CLI profile
# aa365-sso), the tech lead's day-to-day way in after the move to the company organization; the root repo's GitHub App
# and Linear tools read the keys with that profile by default. The Identity Center role name carries a random suffix
# and a path that may hold the Identity Center region, so it is matched by pattern (ArnNotLike), never written out.
# LOCAL-APPLY ONLY (an admin profile, aa365-sso after the move): a CI apply that creates or changes
# aws_secretsmanager_secret_policy.ops fails with AccessDenied by design.
# Analysis: Linear AA-873, AA-1004.
#
# Rotation of either key: unchanged (admin profile, put-secret-value), docs/security/github-apps.md.
# Cost: 0 USD (resource policies are free).
# =============================================================================

locals {
  ops_secret_names = {
    github_agent_app = "aa-ecosys/github/aa-agent-app-key"
    linear_api       = "aa-ecosys/ops/linear-api-key"
  }

  # The principals that may read or write the values: the MFA admin role (identity_alerts.tf local
  # id_admin_role_arns, the role admin_role.tf creates) and the company Identity Center admin permission set in this
  # account (AA-1004, S305). An Identity Center role lives under aws-reserved/sso.amazonaws.com/[<region>/] and is
  # named AWSReservedSSO_<permission set>_<random suffix>; IAM reserves that path, so no other principal can match.
  # Only these two keys: the break-glass secret (identity_alerts.tf) keeps the MFA admin role alone.
  ops_secret_reader_role_arns = concat(
    local.id_admin_role_arns,
    ["arn:aws:iam::${var.account_id}:role/aws-reserved/sso.amazonaws.com/*AWSReservedSSO_${var.identity_admin_sso_permission_set_name}_*"],
  )
}

data "aws_secretsmanager_secret" "ops" {
  for_each = local.ops_secret_names
  name     = each.value
}

data "aws_iam_policy_document" "ops_secret" {
  statement {
    sid    = "DenyValueAccessExceptAdminRole"
    effect = "Deny"
    actions = [
      "secretsmanager:GetSecretValue", "secretsmanager:PutSecretValue", "secretsmanager:UpdateSecret",
      "secretsmanager:RotateSecret", "secretsmanager:ReplicateSecretToRegions",
    ]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotLike"
      variable = "aws:PrincipalArn"
      values   = local.ops_secret_reader_role_arns
    }
  }
}

resource "aws_secretsmanager_secret_policy" "ops" {
  for_each            = local.ops_secret_names
  secret_arn          = data.aws_secretsmanager_secret.ops[each.key].arn
  policy              = data.aws_iam_policy_document.ops_secret.json
  block_public_policy = true
}
