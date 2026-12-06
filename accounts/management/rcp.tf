# =============================================================================
# AA-1004 (S300) — resource control policies (RCPs); AA-1278 (S306) — widened TLS RCP + the org-identity RCP.
#
# An RCP limits what can be done TO a resource in a member account (S3 buckets, STS role trusts, KMS keys, secrets,
# queues), whoever the caller is, the way an SCP limits what a principal of the account can do. Like SCPs, RCPs never
# apply to the management account, and not to service-linked roles. Enabling the policy type (organization.tf) makes
# AWS attach its managed RCPFullAWSAccess to the root, every OU and every account; it cannot be detached and allows
# everything, so it changes nothing. Terraform does not manage those attachments, so it never fights them. At most 5
# RCPs per target, RCPFullAWSAccess included (NonProd: 3); 5,120 characters per policy (TLS about 0.3k, identity about
# 0.9k minified; tools/terraform/tests/test_aa1278_rcp_identity.py checks the limit).
#
# 1. aa-rcp-enforce-tls: deny any request that does not use TLS to s3, sts, kms, secretsmanager, sqs, and since S306
#    ecr, logs, sns and cognito-idp. The AWS example "Restrict access to only HTTPS connections to your resources"
#    (aws-samples/resource-control-policy-examples). S306: "Bool" instead of "BoolIfExists": aws:SecureTransport is
#    always in the request context, so the two match the same plain-HTTP requests; "Bool" only differs when the key is
#    absent (a service-internal path of the newer services), where it does not deny. The S300 inventory (private
#    session notes) found no client of the nonprod account that calls these services over plain HTTP.
#
# 2. aa-rcp-org-identity (S306): only principals of this organization (and AWS services acting for an account of it)
#    may reach S3, SQS, KMS and Secrets Manager resources or assume a role of a member account. The AWS data-perimeter
#    sample, with the exemptions the S300 inventory found:
#    - STS: only sts:AssumeRole and sts:SetContext (the AWS Control Tower CT.STS.PV.1 list). Web-identity (GitHub
#      Actions OIDC) and SAML (Identity Center) calls carry no aws:PrincipalOrgID, so AssumeRoleWithWebIdentity,
#      AssumeRoleWithSAML, TagSession and SetSourceIdentity stay out; the sessions they create are member-account
#      principals and pass.
#    - S3: the ELB log-delivery account of us-west-1 (an AWS account, not a service principal) writes the ALB access
#      logs; it is exempt on s3:* only, read from data.aws_elb_service_account (no ID in this repo).
#    - Cognito user pools (sign-in calls are anonymous), AWS Sign-In, SNS (e-mail confirm links are anonymous), Logs,
#      ECR and the other newer RCP services are NOT in this policy.
#    - aws:PrincipalIsAWSService keeps AWS service principals out of the identity statements; the confused-deputy
#      statement then denies a service principal acting for an account outside the organization
#      (aws:SourceOrgID, only when aws:SourceAccount is present).
#    Calls FROM a member account to accounts outside the organization (the Bedrock invoker role of the LLM serving
#    account, the cost reader roles) are governed by the RCPs of the account that owns the resource, so this policy
#    never touches them. The bronze bucket statement for the old Bedrock batch role (an account outside the
#    organization) is removed in the same change (modules/s3).
#
# Attachments: the TLS RCP on OUs Transitional and NonProd; the identity RCP on NonProd only. Transitional is where an
# invited account lands with a workload nobody has inventoried yet, so it gets only the TLS RCP. Not the root (AWS
# advises against an untested root RCP), not Prod (no account yet), not Suspended (nothing runs there). Widen by adding
# the OU to rcp_ou_policies below.
# =============================================================================

# The AWS account that delivers ALB access logs in us-west-1 (a region from before 08/2022, so the bucket policy of
# accounts/aa365/diagnostics.tf grants this account, not a service principal). A static map in the provider: no API call.
data "aws_elb_service_account" "log_delivery_usw1" {
  region = "us-west-1"
}

locals {
  rcps = {
    "aa-rcp-enforce-tls" = {
      description = "Deny requests without TLS to s3, sts, kms, secretsmanager, sqs, ecr, logs, sns and cognito-idp resources of member accounts (AA-1004, AA-1278)."
      content = templatefile("${path.module}/policies/rcp-enforce-tls.json.tftpl", {
        actions = jsonencode(["s3:*", "sts:*", "kms:*", "secretsmanager:*", "sqs:*", "ecr:*", "logs:*", "sns:*", "cognito-idp:*"])
      })
    }

    "aa-rcp-org-identity" = {
      description = "Only principals of this organization (and AWS services acting for it) reach s3, sqs, kms, secretsmanager and sts:AssumeRole of member accounts (AA-1278)."
      content = templatefile("${path.module}/policies/rcp-org-identity.json.tftpl", {
        org_id             = jsonencode(aws_organizations_organization.this.id)
        s3_actions         = jsonencode(["s3:*"])
        s3_exempt_accounts = jsonencode([data.aws_elb_service_account.log_delivery_usw1.id])
        identity_actions   = jsonencode(["sqs:*", "kms:*", "secretsmanager:*", "sts:AssumeRole", "sts:SetContext"])
        deputy_actions     = jsonencode(["s3:*", "sqs:*", "kms:*", "secretsmanager:*", "sts:*"])
      })
    }
  }

  rcp_target_ous = {
    transitional = aws_organizations_organizational_unit.transitional.id
    nonprod      = aws_organizations_organizational_unit.nonprod.id
    prod         = aws_organizations_organizational_unit.prod.id
    suspended    = aws_organizations_organizational_unit.suspended.id
  }

  # Which RCPs each OU carries. Prod and Suspended get the TLS RCP when an account first lands there; Prod gets the
  # identity RCP with its first account, after the same CloudTrail check as NonProd (README §7c).
  rcp_ou_policies = {
    transitional = ["aa-rcp-enforce-tls"]
    nonprod      = ["aa-rcp-enforce-tls", "aa-rcp-org-identity"]
  }

  # Keys "<policy>:<ou>", the same scheme as the SCP attachments.
  rcp_attachments = merge([
    for ou, policies in local.rcp_ou_policies : {
      for policy in policies : "${policy}:${ou}" => { policy = policy, ou = ou }
    }
  ]...)
}

resource "aws_organizations_policy" "rcp" {
  for_each = local.rcps

  name        = each.key
  description = each.value.description
  type        = "RESOURCE_CONTROL_POLICY"
  content     = jsonencode(jsondecode(each.value.content))

  # RCPs exist only once the policy type is enabled on the root (organization.tf).
  depends_on = [aws_organizations_organization.this]
}

resource "aws_organizations_policy_attachment" "rcp" {
  for_each = local.rcp_attachments

  policy_id = aws_organizations_policy.rcp[each.value.policy].id
  target_id = local.rcp_target_ous[each.value.ou]
}
