# =============================================================================
# AA-1004 (S300) — resource control policies (RCPs): the smallest safe baseline.
#
# An RCP limits what can be done TO a resource in a member account (S3 buckets, STS role trusts, KMS keys, secrets,
# queues), whoever the caller is, the way an SCP limits what a principal of the account can do. Like SCPs, RCPs never
# apply to the management account, and not to service-linked roles. Enabling the policy type (organization.tf) makes
# AWS attach its managed RCPFullAWSAccess to the root, every OU and every account; it cannot be detached and allows
# everything, so it changes nothing. Terraform does not manage those attachments, so it never fights them. At most 5
# RCPs per target, RCPFullAWSAccess included; 5,120 characters per policy (this one: about 0.3k minified).
#
# One RCP today: aa-rcp-enforce-tls, deny any request to s3, sts, kms, secretsmanager or sqs that does not use TLS.
# It is the AWS example "Restrict access to only HTTPS connections to your resources"
# (aws-samples/resource-control-policy-examples), cut to the five services RCPs launched with. That example has no
# service-principal exemption and none is needed: aws:SecureTransport is always in the request context, and AWS
# services deliver over TLS. The S300 inventory (private session notes, AA-1004) found no client of the nonprod
# account that calls these services over plain HTTP: presigned URLs are https and no app sets an http endpoint.
# After the apply, check that AWS deliveries into the account's buckets (CloudTrail, ALB access logs, SES) keep
# arriving (README "Resource control and tag policies").
#
# Attached to OUs Transitional and NonProd only: not the root (AWS advises against an untested root RCP), not Prod
# (no account yet), not Suspended (nothing runs there). Widen it by adding the OU to rcp_ou_policies below.
#
# NOT here, on purpose: a "deny access from outside the organization" (data perimeter) RCP. Web-identity (GitHub
# Actions OIDC) and SAML (Identity Center) role sessions carry no aws:PrincipalOrgID, and AWS log delivery and Cognito
# sign-in need their own exemptions, so a copied template would cut CI and sign-in. It is a follow-up with its own
# exemptions and its own test (AA-1004).
# =============================================================================

locals {
  rcps = {
    "aa-rcp-enforce-tls" = {
      description = "Deny requests without TLS to s3, sts, kms, secretsmanager and sqs resources of member accounts (AA-1004)."
      content = templatefile("${path.module}/policies/rcp-enforce-tls.json.tftpl", {
        actions = jsonencode(["s3:*", "sts:*", "kms:*", "secretsmanager:*", "sqs:*"])
      })
    }
  }

  rcp_target_ous = {
    transitional = aws_organizations_organizational_unit.transitional.id
    nonprod      = aws_organizations_organizational_unit.nonprod.id
    prod         = aws_organizations_organizational_unit.prod.id
    suspended    = aws_organizations_organizational_unit.suspended.id
  }

  # Which RCPs each OU carries. Prod and Suspended get the TLS RCP when an account first lands there.
  rcp_ou_policies = {
    transitional = ["aa-rcp-enforce-tls"]
    nonprod      = ["aa-rcp-enforce-tls"]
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
