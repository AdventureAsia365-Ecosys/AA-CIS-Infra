# =============================================================================
# AA-931 (CRM-03) — apply-role grants for the AA-Partner (CRM) stack. BOOTSTRAP OBJECT.
#
# Design: root docs/audits/2026-10-21-S246-crm-design-v3/design-v3.md §4.1 (keys, buckets), §6.3 card
# CRM-03 and §6.5 ("through the GitHub OIDC apply role after CRM-03"). These grants let the later CRM
# cards (CRM-04 infra + keys, CRM-12 audit buckets, CRM-17 SES, CRM-P2 host flip) go through the CI
# apply role aa-cis-infra-tf-apply instead of a local MFA apply each.
#
# Why a customer managed policy and not more inline statements: every inline policy of a role shares one
# 10,240-character limit, which AA-846 already had to trim. The role had the default quota of 10 managed
# policies, so cicd.tf drops AWSStepFunctionsFullAccess in the same apply (no Step Functions resource
# exists since AA-750). The apply role has no iam:CreatePolicy / CreatePolicyVersion, and the apply
# boundary denies version edits on this policy (DenyBoundaryPolicyEdits): CI cannot widen it. Applied
# locally with the MFA admin profile, like cicd_split.tf.
#
# Naming contract the CRM cards must follow (the grants and the boundary denies key on it):
#   - every CRM resource carries the tag App = "crm" (cost allocation, DM-10.1, and the KMS conditions);
#   - ECR repositories aa-crm-<env>-*; IAM roles aa-crm-<env>-* (inside tf_managed_role_arns, workload
#     boundary required); EventBridge rules aa-crm-*;
#   - KMS keys tagged App = "crm" with aliases alias/crm-<env>/{data,ingest,seal};
#   - audit buckets aa-crm-<env>-audit-<mode>-<account> (cicd_split.tf boundary statement
#     DenyCrmAuditObjectTampering); every CRM bucket is aa-crm-<env>-* (the data / ingest key policies allow SSE-KMS
#     only for that prefix, with or without S3 Bucket Keys: aws:s3:arn may be the object or the bucket ARN);
#   - break-glass role aa-crm-<env>-breakglass (CRM-13b): trust only the MFA admin role, with
#     aws:MultiFactorAuthPresent, MaxSessionDuration 3600 and a required session tag tenant_id (sts:TagSession). The
#     data key policy (crm_data.tf CrmBreakGlassOneAgency) lets it Decrypt only that agency's envelope keys.
#     AA-1004 (S305), by design: the trust stays on the MFA admin role (IAM user + MFA, profile aa365-admin); the
#     daily Identity Center profile aa365-sso is not trusted, like the WORKFORCE break-glass secret.
#
# What CI may NOT do on CRM keys (boundary DenyCrmKeyUseAndPolicyEdits): any crypto use (Decrypt,
# Encrypt, GenerateDataKey*, ReEncrypt*, Sign), CreateGrant, PutKeyPolicy, ScheduleKeyDeletion,
# DisableKey. CRM-04 puts the 3-statement key policy inside aws_kms_key (CreateKey), so creating the keys
# can go through CI; any later key-policy change is a local MFA apply. The design's alarms on
# PutKeyPolicy / CreateGrant / ScheduleKeyDeletion / DisableKey (CRM-04) then only ever fire for a human.
#
# Already granted elsewhere, nothing added here: S3 incl. Object Lock (AmazonS3FullAccess), Cognito
# pools / clients / resource servers / domains / branding (CognitoUserPoolManage), SES identities,
# configuration sets and receipt rules (SESIdentityManage, SESReceiptRuleManage), ACM, Route 53,
# CloudFront distributions + cache / headers policies (PhotosCdnCloudFront), budgets, ELB target groups
# and listener rules on the CIS ALB, ECS (AmazonECS_FullAccess), logs (CloudWatchFullAccess).
#
# AA-1269 (S309): also the AWS Backup grants of the weekly RDS copy to us-west-2 (rds_backup_dr.tf, Sids BackupDr*), for
# lack of room in cicd_sec.tf (see the statements). Bootstrap before the CI apply that creates the vaults and the plan
# (terraform.tfvars turns rds_backup_dr_enabled on):
#   terraform plan / apply -target=aws_iam_policy.tf_apply_crm   (local, aa365-sso, from main after merge)
# =============================================================================

locals {
  # AA-1004 slice 2: the CRM naming contract (aa-crm-<env>, tags with App = "crm") has one definition, in
  # modules/environment/crm_inputs.tf; this root reads it back (environment.tf re-exports it as local.crm_name_prefix
  # and local.crm_tags for this file, the edge files and the identity grants).

  crm_kms_key_arns   = "arn:aws:kms:${var.aws_region}:${var.account_id}:key/*"
  crm_kms_alias_arns = "arn:aws:kms:${var.aws_region}:${var.account_id}:alias/crm-*"

  # cicd_split.tf boundary: object-level tamper deny on the audit buckets (CRM-04 / CRM-12).
  crm_audit_object_arns = "arn:aws:s3:::${local.crm_name_prefix}-audit-*/*"
}

data "aws_iam_policy_document" "tf_apply_crm" {
  # CloudFront VPC origins (this card), origin request policies (managed AllViewer* lookups and own
  # policies) and CloudFront Functions (CRM-P2b may 301 /trip/* at the edge). Global service; the
  # VPC-origin and policy actions take no ARN of ours at create time. Distributions are in
  # PhotosCdnCloudFront (cicd_split.tf). No invalidation, key group or field-level-encryption verbs.
  statement {
    sid = "CrmCloudFrontEdge"
    actions = [
      "cloudfront:*VpcOrigin*", "cloudfront:*OriginRequestPolicy*", "cloudfront:*Function*",
    ]
    resources = ["*"]
  }

  # Read-only lookups the edge's data sources (crm_edge.tf) need at plan time (S247: the first CI apply failed on all
  # three). The wildcards above do not cover them: "*OriginRequestPolicy*" / "*CachePolicy*" never match the
  # plural List*Policies verbs. The prefix list is CloudFront's origin-facing list for the NLB security group.
  statement {
    sid = "CrmEdgeReadLookups"
    actions = [
      "cloudfront:ListCachePolicies", "cloudfront:GetCachePolicy",
      "cloudfront:ListOriginRequestPolicies", "cloudfront:GetOriginRequestPolicy",
      "ec2:DescribeManagedPrefixLists", "ec2:GetManagedPrefixListEntries",
    ]
    resources = ["*"]
  }

  # The first CreateVpcOrigin in the account creates AWSServiceRoleForCloudFrontVPCOrigin. Only that
  # one service-linked role.
  statement {
    sid       = "CloudFrontVpcOriginServiceLinkedRole"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["arn:aws:iam::${var.account_id}:role/aws-service-role/vpcorigin.cloudfront.amazonaws.com/*"]
    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values   = ["vpcorigin.cloudfront.amazonaws.com"]
    }
  }

  # modules/alb attaches a second group to the CIS ALB (CloudFront path). ELBManageVpcLinkNLB has no
  # SetSecurityGroups. Only the shared ALB and NLB.
  statement {
    sid     = "SharedLbSetSecurityGroups"
    actions = ["elasticloadbalancing:SetSecurityGroups"]
    resources = [
      "arn:aws:elasticloadbalancing:${var.aws_region}:${var.account_id}:loadbalancer/app/${local.name_prefix}-alb/*",
      "arn:aws:elasticloadbalancing:${var.aws_region}:${var.account_id}:loadbalancer/net/${local.name_prefix}-nlb/*",
    ]
  }

  # CRM-04: ECR x2 (api, web). Same verbs as BookingEcrRepoManage, scoped to aa-crm-<env>-*.
  # AA-1038: + the one TripPlanner web image repository (modules/environment/tripplanner_web.tf), the same verbs. Here
  # and not in cicd.tf: the apply role's inline policy is near its 10,240-character limit (AA-911 notes).
  statement {
    sid = "CrmEcrRepoManage"
    actions = [
      "ecr:CreateRepository", "ecr:DeleteRepository", "ecr:BatchDeleteImage", "ecr:PutLifecyclePolicy",
      "ecr:DeleteLifecyclePolicy", "ecr:PutImageScanningConfiguration", "ecr:PutImageTagMutability",
      "ecr:TagResource", "ecr:UntagResource",
    ]
    resources = [
      "arn:aws:ecr:${var.aws_region}:${var.account_id}:repository/${local.crm_name_prefix}-*",
      "arn:aws:ecr:${var.aws_region}:${var.account_id}:repository/aa-tripplanner-${var.environment}-web",
    ]
  }

  # CRM-04 keys: create only with the App = crm tag (CreateKey with Tags also needs TagResource).
  statement {
    sid       = "CrmKmsCreateTagged"
    actions   = ["kms:CreateKey", "kms:TagResource"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/App"
      values   = ["crm"]
    }
  }

  # Refresh and the non-destructive admin verbs, on CRM keys only. CancelKeyDeletion only undoes a
  # human's ScheduleKeyDeletion.
  statement {
    sid = "CrmKmsManageTagged"
    actions = [
      "kms:DescribeKey", "kms:GetKeyPolicy", "kms:ListKeyPolicies", "kms:GetKeyRotationStatus",
      "kms:EnableKeyRotation", "kms:UpdateKeyDescription", "kms:ListResourceTags", "kms:GetPublicKey",
      "kms:CancelKeyDeletion",
    ]
    resources = [local.crm_kms_key_arns]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/App"
      values   = ["crm"]
    }
  }

  # Untag anything on a CRM key except the App key itself (removing it would lift the boundary deny).
  statement {
    sid       = "CrmKmsUntagExceptApp"
    actions   = ["kms:UntagResource"]
    resources = [local.crm_kms_key_arns]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/App"
      values   = ["crm"]
    }
    condition {
      test     = "ForAllValues:StringNotEquals"
      variable = "aws:TagKeys"
      values   = ["App"]
    }
  }

  statement {
    sid       = "KmsList"
    actions   = ["kms:ListKeys", "kms:ListAliases"]
    resources = ["*"]
  }

  # Alias verbs are checked on the alias AND on the key, so two statements (an alias has no tags).
  statement {
    sid       = "CrmKmsAliasOnAlias"
    actions   = ["kms:CreateAlias", "kms:DeleteAlias", "kms:UpdateAlias"]
    resources = [local.crm_kms_alias_arns]
  }

  statement {
    sid       = "CrmKmsAliasOnKey"
    actions   = ["kms:CreateAlias", "kms:DeleteAlias", "kms:UpdateAlias"]
    resources = [local.crm_kms_key_arns]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/App"
      values   = ["crm"]
    }
  }

  # CRM-04 key alarms (PutKeyPolicy, CreateGrant, ScheduleKeyDeletion, DisableKey, foreign Decrypt) and
  # CRM-17 SES bounce events: EventBridge rules on the default bus named aa-crm-*.
  statement {
    sid = "CrmEventRuleManage"
    actions = [
      "events:PutRule", "events:DeleteRule", "events:DescribeRule", "events:EnableRule",
      "events:DisableRule", "events:PutTargets", "events:RemoveTargets", "events:ListTargetsByRule",
      "events:TagResource", "events:UntagResource", "events:ListTagsForResource",
    ]
    resources = ["arn:aws:events:${var.aws_region}:${var.account_id}:rule/aa-crm-*"]
  }

  # design §5.6: crm-marketing one-click unsubscribe uses an SES contact list. Control plane only
  # (no contact writes: those are the app's).
  statement {
    sid = "CrmSesContactListManage"
    actions = [
      "ses:CreateContactList", "ses:DeleteContactList", "ses:GetContactList", "ses:UpdateContactList",
      "ses:ListContactLists", "ses:TagResource", "ses:UntagResource", "ses:ListTagsForResource",
    ]
    resources = ["arn:aws:ses:${var.aws_region}:${var.account_id}:contact-list/*"]
  }

  # AA-938 (CRM-10, design §4.5): the F3 scrub guardrail aa-crm-<env>-scrub (crm_scrub.tf) and its published
  # versions. Control plane only: no ApplyGuardrail / InvokeModel for the apply role. Like the CRM-04 keys, every
  # mutating verb is limited to guardrails tagged App = crm (crm_scrub_tags carries it): create only with the tag, then
  # update / version / delete / tag only a guardrail that has it, and never remove the App tag. Reads stay unscoped
  # (refresh of a guardrail before its tags are known).
  statement {
    sid       = "CrmBedrockGuardrailCreateTagged"
    actions   = ["bedrock:CreateGuardrail", "bedrock:TagResource"]
    resources = ["arn:aws:bedrock:${var.aws_region}:${var.account_id}:guardrail/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/App"
      values   = ["crm"]
    }
  }
  statement {
    sid = "CrmBedrockGuardrailManageTagged"
    actions = [
      "bedrock:UpdateGuardrail", "bedrock:DeleteGuardrail", "bedrock:CreateGuardrailVersion", "bedrock:TagResource",
    ]
    resources = ["arn:aws:bedrock:${var.aws_region}:${var.account_id}:guardrail/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/App"
      values   = ["crm"]
    }
  }
  statement {
    sid       = "CrmBedrockGuardrailUntagExceptApp"
    actions   = ["bedrock:UntagResource"]
    resources = ["arn:aws:bedrock:${var.aws_region}:${var.account_id}:guardrail/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/App"
      values   = ["crm"]
    }
    condition {
      test     = "ForAllValues:StringNotEquals"
      variable = "aws:TagKeys"
      values   = ["App"]
    }
  }
  statement {
    sid       = "BedrockGuardrailRead"
    actions   = ["bedrock:GetGuardrail", "bedrock:ListTagsForResource"]
    resources = ["arn:aws:bedrock:${var.aws_region}:${var.account_id}:guardrail/*"]
  }
  statement {
    sid       = "BedrockGuardrailList"
    actions   = ["bedrock:ListGuardrails"]
    resources = ["*"]
  }

  # AA-1269 (S309): the weekly RDS copy to the second region (rds_backup_dr.tf): the two vaults aa-cis-dev-rds-dr-*
  # (us-west-1 and us-west-2), the backup plan and its selection (create, read, update, delete, tags). A plan ARN
  # carries a generated id, not the name, so the plan and selection verbs take every plan of this region. No
  # DeleteRecoveryPoint, no vault lock, no vault access policy, no restore: deleting or restoring a copy stays a
  # person's step (restore drill runbook). iam:PassRole of the backup role (an aa-*-dev-* name) is in IAMRoleManageStack
  # (cicd_split.tf); the event rules are aa-sec-* (cicd_sec.tf SecEventRuleManage). Not CRM grants: they sit in this
  # policy only because it has room under the 6,144-character limit of a managed policy and aa-cis-infra-tf-apply-sec
  # (cicd_sec.tf) does not (about 5,500 characters rendered, 09/12/2026 estimate); the role is at its quota of 10
  # managed policies, so there is no third one.
  statement {
    sid = "BackupDrManage"
    actions = [
      "backup:*BackupVault", "backup:*BackupPlan", "backup:*BackupSelection", "backup:ListTags", "backup:TagResource",
      "backup:UntagResource",
    ]
    resources = [
      "arn:aws:backup:*:${var.account_id}:backup-vault:${local.name_prefix}-rds-dr-*",
      "arn:aws:backup:${var.aws_region}:${var.account_id}:backup-plan:*",
    ]
  }

  # CreateBackupVault mounts the vault storage (no resource-level permission) and uses the vault key, here the AWS
  # managed key aws/backup of each region, matched by its alias (AWS Backup guide "Backup vault creation and deletion").
  statement {
    sid       = "BackupDrVaultStorage"
    actions   = ["backup-storage:MountCapsule"]
    resources = ["*"]
  }

  statement {
    sid       = "BackupDrVaultKey"
    actions   = ["kms:CreateGrant", "kms:DescribeKey", "kms:RetireGrant", "kms:Decrypt", "kms:GenerateDataKey"]
    resources = ["arn:aws:kms:*:${var.account_id}:key/*"]
    condition {
      test     = "ForAnyValue:StringEquals"
      variable = "kms:ResourceAliases"
      values   = ["alias/aws/backup"]
    }
  }
}

resource "aws_iam_policy" "tf_apply_crm" {
  name        = "aa-cis-infra-tf-apply-crm"
  description = "AA-931: aa-cis-infra-tf-apply grants for the AA-Partner (CRM) stack (bootstrap, MFA apply)"
  policy      = data.aws_iam_policy_document.tf_apply_crm.json

  tags = merge(local.shared_tags, { Component = "cicd" }) # S271: tagging standard (FIN-03)
}

# Takes the slot freed by AWSStepFunctionsFullAccess (cicd.tf), so the role stays at 10 managed policies.
resource "aws_iam_role_policy_attachment" "tf_apply_crm" {
  role       = aws_iam_role.tf_apply.name
  policy_arn = aws_iam_policy.tf_apply_crm.arn
}
