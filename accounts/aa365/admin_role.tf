# =============================================================================
# AA-1004 (S273) — the MFA admin role of this account, now in Terraform.
#
# The tech lead's CLI profiles aa365-admin and default assume this role from the IAM user
# var.identity_admin_user_name with an MFA code (~/.aws/config role_arn + mfa_serial). Since AA-1004 (S305) the daily
# profile is aa365-sso (Identity Center, local.id_admin_sso_role_arn_pattern below); this role is the MFA fallback and
# the break-glass path, kept alive (prevent_destroy) for it. It replaces the role
# 'nghiep-admin-8h-session', made by hand on 09/07/2026 and never in Terraform: same trust (that one user,
# MFA present, sts:AssumeRole only), same three AWS managed policies, same 12-hour maximum session. Its name
# is var.identity_breakglass_admin_role_name, so every resource policy that names "the MFA admin role"
# (local.id_admin_role_arns in identity_alerts.tf) follows this resource.
#
# Transition (done in two PRs): the first created this role and kept the hand-made role's name in
# local.id_admin_role_arns until the CLI profiles assumed this role; the second dropped that name and deleted the
# hand-made role (single-line CLI, runbook in docs/implementation-notes/AA-1004-l13-admin-role.md).
#
# LOCAL-APPLY ONLY (MFA admin profile, targeted; runbook in the PR): the CI apply role cannot create or change
# a role without the workload boundary or outside aa-*-dev-* by design (CONTEXT.md, AA-806 role split). No
# permissions_boundary on purpose: this is the account administrator. prevent_destroy: a plan that would
# delete or replace it fails. Cost: 0 USD (IAM roles are free).
# =============================================================================

locals {
  # The managed policies of the hand-made role (S273 inventory): full admin plus the two billing policies
  # (AdministratorAccess does not cover every Billing console action on its own).
  admin_role_managed_policies = {
    administrator   = "arn:aws:iam::aws:policy/AdministratorAccess"
    billing         = "arn:aws:iam::aws:policy/job-function/Billing"
    billing_conduct = "arn:aws:iam::aws:policy/AWSBillingConductorFullAccess"
  }

  # AA-1004 (S305): the tech lead's day-to-day way into this account is the company Identity Center permission set
  # var.identity_admin_sso_permission_set_name (CLI profile aa365-sso); the MFA role above (profile aa365-admin) is the
  # fallback and the only way to the break-glass paths. An Identity Center role lives under
  # aws-reserved/sso.amazonaws.com/[<region>/] and is named AWSReservedSSO_<permission set>_<random suffix>; IAM
  # reserves that path, so only the company Identity Center can create a role that matches. The ONE place that builds
  # the pattern: every policy that admits "the admin" next to local.id_admin_role_arns concatenates it.
  # Use it only with ArnLike / ArnNotLike (a wildcard in a StringEquals / StringNotEquals list matches nothing, so
  # the SSO session would stay denied without any error) and never put it into local.id_admin_role_arns: that list is
  # also the Resource of the IAM user's sts:AssumeRole policy below.
  # Deliberately NOT used (IAM user + MFA by design): the WORKFORCE break-glass secret (identity_alerts.tf), the acc1
  # break-glass role and the future CRM break-glass role (cicd_crm.tf contract).
  id_admin_sso_role_arn_pattern = "arn:aws:iam::${var.account_id}:role/aws-reserved/sso.amazonaws.com/*AWSReservedSSO_${var.identity_admin_sso_permission_set_name}_*"
}

data "aws_iam_policy_document" "admin_role_assume" {
  statement {
    sid     = "TechLeadUserWithMfa"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${var.account_id}:user/${var.identity_admin_user_name}"]
    }

    condition {
      test     = "Bool"
      variable = "aws:MultiFactorAuthPresent"
      values   = ["true"]
    }
  }
}

resource "aws_iam_role" "admin" {
  name                 = var.identity_breakglass_admin_role_name
  description          = "AA-1004: MFA admin role of the tech lead (CLI profiles aa365-admin and default). Local apply only."
  assume_role_policy   = data.aws_iam_policy_document.admin_role_assume.json
  max_session_duration = 43200 # 12 h, same as the hand-made role it replaces

  tags = merge(local.shared_tags, { Component = "security", Issue = "AA-1004" }) # S271 tagging standard (FIN-03)

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_iam_role_policy_attachment" "admin" {
  for_each   = local.admin_role_managed_policies
  role       = aws_iam_role.admin.name
  policy_arn = each.value
}

# S273 (orchestrator, found by the live baseline): the tech lead's IAM user may only assume the admin role through its
# hand-made inline policy AssumeAdminSessionRole, which named the old role alone. Brought under Terraform (imported,
# same name) and pointed at local.id_admin_role_arns: both roles during the switch, the new role only after PR 2.
import {
  to = aws_iam_user_policy.admin_assume
  id = "${var.identity_admin_user_name}:AssumeAdminSessionRole"
}

resource "aws_iam_user_policy" "admin_assume" {
  name = "AssumeAdminSessionRole"
  user = var.identity_admin_user_name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "sts:AssumeRole"
      Resource = local.id_admin_role_arns
    }]
  })
}
