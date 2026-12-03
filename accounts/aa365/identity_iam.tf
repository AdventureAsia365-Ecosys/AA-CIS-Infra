# =============================================================================
# AA-816 (Cognito Phase 1, root ADR 0006 "Ecosystem identity") — the CIS staff directory writes
# WORKFORCE users and groups from the CIS api / worker.
#
# ADR 0006 (IAM for the directory writer): an explicit allow-list on the WORKFORCE pool ARN only.
#   Allowed:  AdminCreateUser, AdminAddUserToGroup, AdminRemoveUserFromGroup, AdminDisableUser,
#             AdminEnableUser, AdminUserGlobalSignOut, ListUsers, ListUsersInGroup.
#   Excluded on purpose (not granted anywhere on this role):
#     - AdminSetUserPassword, AdminUpdateUserAttributes, AdminLinkProviderForUser,
#       AdminInitiateAuth, AdminRespondToAuthChallenge, AdminDeleteUser: with any of them a
#       compromised CIS API could point a staff account at an attacker mailbox or password and sign
#       in as that person. A staff email change is a manual, logged procedure.
#     - AdminGetUser: it counts as a Cognito MAU; reconcile and support tools use ListUsers.
#   The EXTERNAL pool (tenant invitations) is a later, separate grant; nothing here touches it.
#
# AA-1373 (root ADR 0006e, S303): AdminSetUserMFAPreference moves from the Deny to the WORKFORCE allow-list, for the
# CIS Staff page's "Reset sign-in" only (api/services/staff_sign_in_reset.py: an owner turns off ANOTHER person's
# authenticator app and signs them out everywhere, with a reason, audited staff.security.reset_by_admin). It cannot set
# a password, an e-mail or a sign-in session, so a compromised CIS API can at most drop a staff member back to the
# e-mail code (still behind their mailbox); AdminSetUserPassword and the other takeover actions stay denied, and every
# WORKFORCE AdminSetUserMFAPreference pages (identity_alerts.tf section 6). It stays denied on the EXTERNAL pool.
#
# Fail-closed: a second statement explicitly DENIES the excluded takeover actions on BOTH pools, so
# a later broad grant on this role (e.g. cognito-idp:*) cannot silently undo the exclusions. It does
# not widen anything, and the post-apply AccessDenied probe then proves the Deny, not just a missing
# Allow. A future EXTERNAL invitation grant (AdminCreateUser/ListUsers/AdminDisableUser/
# AdminUserGlobalSignOut) does not overlap this Deny list.
#
# Residual (review finding, S242): IAM cannot constrain AdminCreateUser parameters; detective alarm A8 in
# identity_alerts.tf; details in Linear AA-873.
#
# Role: module.ecs task role (aa-cis-<env>-ecs-task-role). The api AND worker task definitions use
# the same role (modules/ecs/main.tf aws_ecs_task_definition.api / .worker, task_role_arn =
# aws_iam_role.ecs_task.arn), so the reconcile job on the worker gets the same grant. The role
# carries the AA-806 workload boundary, which allows cognito-idp (it only denies IAM writes and
# account/organization actions). Same root-level pattern as ses.tf cis_ecs_task_ses_send.
#
# After apply (takes effect within seconds; no redeploy or credential refresh needed): probe once
# from inside the container (LES:14, "role applied" != "role usable") via S3-mediated ECS exec with
# output returned through S3: list_users(Limit=1) succeeds, admin_set_user_password on a dummy name
# returns AccessDenied (explicit Deny). AA-1373: the CIS Staff page's Reset sign-in answers 503 reset_not_configured until
# this is applied, and works without a redeploy afterwards.
# Cost: $0 (IAM; ListUsers/ListUsersInGroup do not count as MAU).
# =============================================================================

data "aws_iam_policy_document" "cis_workforce_directory" {
  statement {
    sid    = "WorkforceDirectoryWrite"
    effect = "Allow"
    actions = [
      "cognito-idp:AdminCreateUser",
      "cognito-idp:AdminAddUserToGroup",
      "cognito-idp:AdminRemoveUserFromGroup",
      "cognito-idp:AdminDisableUser",
      "cognito-idp:AdminEnableUser",
      "cognito-idp:AdminUserGlobalSignOut",
      "cognito-idp:ListUsers",
      "cognito-idp:ListUsersInGroup",
    ]
    resources = [aws_cognito_user_pool.workforce.arn]
  }

  # AA-1373: "Reset sign-in" on the CIS Staff page (authenticator off for another person). WORKFORCE only.
  statement {
    sid       = "WorkforceStaffSignInReset"
    effect    = "Allow"
    actions   = ["cognito-idp:AdminSetUserMFAPreference"]
    resources = [aws_cognito_user_pool.workforce.arn]
  }

  statement {
    sid    = "DenyStaffTakeoverActions"
    effect = "Deny"
    actions = [
      "cognito-idp:AdminSetUserPassword",
      "cognito-idp:AdminUpdateUserAttributes",
      "cognito-idp:AdminLinkProviderForUser",
      "cognito-idp:AdminInitiateAuth",
      "cognito-idp:AdminRespondToAuthChallenge",
      "cognito-idp:AdminDeleteUser",
    ]
    resources = [
      aws_cognito_user_pool.workforce.arn,
      aws_cognito_user_pool.external.arn,
    ]
  }

  # AA-1373: the MFA preference stays denied on the EXTERNAL pool (travellers and tenant users).
  statement {
    sid       = "DenyExternalMfaPreference"
    effect    = "Deny"
    actions   = ["cognito-idp:AdminSetUserMFAPreference"]
    resources = [aws_cognito_user_pool.external.arn]
  }
}

resource "aws_iam_role_policy" "cis_ecs_task_workforce_directory" {
  name   = "aa-cis-${var.environment}-ecs-workforce-directory"
  role   = module.ecs.task_role_name
  policy = data.aws_iam_policy_document.cis_workforce_directory.json
}
