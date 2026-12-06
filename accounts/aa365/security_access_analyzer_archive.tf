# =============================================================================
# AA-873 (S256) — IAM Access Analyzer archive rules for the findings triaged as intended.
#
# The external-access analyzer (security_baseline.tf) reported 11 ACTIVE findings on its first scan (28/10/2026,
# read with list-findings-v2 / get-finding-v2, root audit docs/audits/2026-10-28-S256-aa873-triage/). All 11 are
# intended; none is a real exposure:
#   - 9 IAM roles trusted by the GitHub Actions OIDC provider (a 10th, aa-cis-infra-db-auto-apply of AA-993 I1,
#     appeared at 14:48 UTC the same day: environment dev-db-auto + ref main, same pins, triaged in review). Access Analyzer drops the token claims from the
#     finding ("condition": {}), so each trust policy was read in this repo: every one pins the audience
#     (sts.amazonaws.com) AND an exact subject of one repo by immutable owner/repo ids (no wildcard: the Booking and
#     CRM repo-id variables are set in terraform.tfvars), most also the ref (refs/heads/main or master).
#   - 1 role of the organization's IAM Identity Center permission set AdministratorAccess (trusts the AWSSSO SAML
#     provider). Created and owned by Identity Center, not by this repo; it cannot be removed here.
#   - 1 statement of the bronze bucket policy for the Bedrock batch-inference service role of the LLM account
#     (modules/s3, AA-399/AA-606). AA-1278 (S306) removed that statement (and its archive rule): the finding turns
#     RESOLVED after the apply. The former statement for the retired account is RESOLVED too (AA-998).
#
# AA-1278 (S306) triage of the 2 ACTIVE findings left after the account joined the AA organization (01/12/2026): the
# roles of the AA organization's Identity Center permission sets AA-Admin and AA-Developer
# (role/aws-reserved/sso.amazonaws.com/us-west-1/AWSReservedSSO_<set>_<suffix>), trusting the account's AWSSSO SAML
# provider with sts:AssumeRoleWithSAML + sts:TagSession, no condition. Identity Center (management account) creates
# and owns them; they are the intended human way in. Archived by the rule identity_center_permission_sets below.
#
# Why explicit resource lists and not "any role trusted by the OIDC provider": the analyzer cannot see the subject
# claim, so a new OIDC role with a loose trust (repo:*, a branch wildcard) would look identical. Each new OIDC role
# therefore raises one "[aa-sec] access_analyzer" e-mail; review its trust, then add it below. The guard test
# tools/terraform/tests/test_sec_access_analyzer.py fails when an OIDC role is missing here or its trust is loose.
#
# Archive rules act on NEW findings only. After the first apply the orchestrator archives the existing findings (11 + the AA-993 role)
# once with `aws accessanalyzer apply-archive-rule` (one call per rule, MFA admin; root .tmp-session/S256/aa873/).
#
# Cost: 0 USD (archive rules are free; the external-access analyzer is free).
# Apply: the apply role needs access-analyzer:*ArchiveRule + ListArchiveRules (cicd_sec.tf, bootstrap policy
# aa-cis-infra-tf-apply-sec): targeted local MFA apply of aws_iam_policy.tf_apply_sec first, then CI applies this file.
# =============================================================================

locals {
  # Every role trusted by aws_iam_openid_connect_provider.github_actions, reviewed one by one (S256 triage table).
  sec_aa_github_oidc_roles = concat(
    [
      aws_iam_role.cis_app_deploy.arn,                    # AA-CIS-App, environment dev, ref main
      aws_iam_role.e2e_mail_reader.arn,                   # AA-CIS-App + AA-Partner, environment e2e, ref main
      aws_iam_role.tf_plan.arn,                           # AA-CIS-Infra, pull_request or ref main (read only)
      aws_iam_role.tf_apply.arn,                          # AA-CIS-Infra, environment dev, ref main
      aws_iam_role.docs_sync.arn,                         # root repo, ref master
      module.environment.booking_app_deploy_role_arn,     # AA-Booking, environment dev, ref main (AA-1022)
      module.environment.tripplanner_app_deploy_role_arn, # AA-TripPlanner-Web, ref main
      module.environment.crm_app_deploy_role_arn,         # AA-Partner, environment dev, ref main (AA-1022)
      aws_iam_role.db_auto_apply.arn,                     # AA-CIS-Infra, environment dev-db-auto, ref main (AA-993 I1)
      aws_iam_role.image_scan_upload.arn,                 # AA-CIS-Infra, ref main, one S3 key only (AA-1164)
      aws_iam_role.compliance_evidence.arn,               # root master + AA-CIS-Infra main, one workflow file each (AA-1173)
    ],
    module.environment.crm_scrub_corpus_role_arns, # AA-Partner, environment scrub-corpus, ref main (only when the guardrail is on)
    aws_iam_role.website_deploy[*].arn,            # AA-Website, environment dev, ref main (AA-1192; once the repo id is set)
  )

  # AA-1278: the Identity Center permission sets of the AA organization whose roles in this account are archived. A
  # role of any other permission set (or of another organization's Identity Center, which the old reseller's
  # AdministratorAccess set was) stays ACTIVE, so a new way in is never silent. Keep in step with the permission sets
  # assigned to this account in accounts/management/identity_center.tf.
  sec_aa_identity_center_permission_sets = ["AA-Admin", "AA-Developer"]
}

resource "aws_accessanalyzer_archive_rule" "github_oidc_roles" {
  analyzer_name = aws_accessanalyzer_analyzer.external.analyzer_name
  rule_name     = "github-oidc-deploy-roles"

  filter {
    criteria = "resourceType"
    eq       = ["AWS::IAM::Role"]
  }

  # Only the OIDC trust is archived: if one of these roles later trusts another account as well, that finding has a
  # principal.AWS and stays ACTIVE.
  filter {
    criteria = "principal.Federated"
    eq       = [aws_iam_openid_connect_provider.github_actions.arn]
  }

  filter {
    criteria = "resource"
    eq       = local.sec_aa_github_oidc_roles
  }

  lifecycle {
    precondition {
      condition     = length(local.sec_aa_github_oidc_roles) <= 20
      error_message = "An Access Analyzer filter takes at most 20 values: split github_oidc_roles into two rules."
    }
  }
}

# Identity Center: only the permission sets listed in local.sec_aa_identity_center_permission_sets, and only their
# SAML trust. The rule name is kept from S256 (a rename replaces the rule); its filter changes in place. Since the
# account joined the AA organization the roles sit under the region path (.../sso.amazonaws.com/us-west-1/), which the
# S256 filter (the reseller's AdministratorAccess set, now RESOLVED) did not match.
resource "aws_accessanalyzer_archive_rule" "identity_center_admin" {
  analyzer_name = aws_accessanalyzer_analyzer.external.analyzer_name
  rule_name     = "identity-center-admin-permission-set"

  filter {
    criteria = "resourceType"
    eq       = ["AWS::IAM::Role"]
  }

  filter {
    criteria = "resource"
    contains = [for ps in local.sec_aa_identity_center_permission_sets : "role/aws-reserved/sso.amazonaws.com/us-west-1/AWSReservedSSO_${ps}_"]
  }

  filter {
    criteria = "principal.Federated"
    contains = [":saml-provider/AWSSSO_"]
  }
}
