# =============================================================================
# AA-1269 (S309, tech lead decision D7, option A, about 2 USD/month): a weekly copy of the Dev RDS instance in a second
# region, so a region loss of us-west-1 still leaves a backup no older than 8 days. Before this, every backup of
# aa-cis-dev-db (14 days of automated backups, the manual snapshots) lived in us-west-1 only (ecosystem audit 7.1).
#
# MECHANISM: one AWS Backup plan, one weekly rule.
#   aa-cis-dev-db --(weekly snapshot, AWS Backup)--> vault aa-cis-dev-rds-dr-source (us-west-1, kept 1 day)
#                 --(copy action, same job)-------> vault aa-cis-dev-rds-dr-copy   (us-west-2, kept 14 days)
# AWS Backup needs a vault in the source region for the snapshot it copies; that recovery point only lives until the
# copy is done (var.rds_backup_dr_source_retention_days). Both lifecycles are enforced by AWS Backup itself, so the
# copies obey the backup ceiling (root data standard DM-9.7, at most 30 days) without the snapshot expiry Lambda, which
# never touches "awsbackup:" snapshots (rds_snapshot_expiry.tf). tools/terraform/backup_retention_guard.py reads both
# delete_after values of every aws_backup_plan (static, in the required Terraform Plan check).
#
# WHY NOT THE ALTERNATIVES (prices read 09/12/2026 with aws pricing get-products: RDS backup storage in us-west-2
# 0.095 USD/GB-month, cross-region transfer us-west-1 -> us-west-2 0.02 USD/GB; the snapshot is ~4.5 GB of used
# storage, the database 2.5 GB):
#   - RDS automated backup replication (aws_db_instance_automated_backups_replication) copies every transaction log
#     continuously: the 14-day PITR window grows the backup storage by ~41 GB a week here (modules/rds comment), so
#     ~3.6 USD/month of transfer plus the storage of a second PITR chain; more than the approved budget.
#   - A Lambda with CopyDBSnapshot on a schedule: same price as AWS Backup, but our own code for the copy, the
#     retention and the failure path, where AWS Backup gives the lifecycle and the job events for free.
#   Estimate (implementation note AA-1269): 2 copies x 4.5 GB x 0.095 = 0.86 USD/month worst case (full copies; RDS
#   copies incrementally while the previous copy still exists in the region with the same key, which the 14-day
#   retention keeps) + 4.3 copies a month x 4.5 GB x 0.02 = 0.39 USD/month transfer worst case + the 1-day source
#   snapshot (incremental against the automated chain, < 0.05). About 1.3 USD/month at most, typically less.
#   AWS Backup itself, the vaults, the plan and the event rules cost nothing.
#
# KMS: the instance is encrypted with the AWS managed key aws/rds. AWS Backup does not fully manage RDS, so a same-account
# cross-region copy into a vault on the AWS managed backup key is re-encrypted with the aws/rds key OF THE TARGET REGION
# (AWS Backup developer guide, "Encryption for copies to a different account or AWS Region"). No customer managed key:
# it would add 1 USD/month (half the budget) and is needed only for a cross-account copy (prod, root DM-9.6). The same
# key on every copy is also what keeps the cross-region copies incremental.
# LIMIT (review of the fix pass): the copy is a byte copy of the database, and the field-encrypted columns in it open
# only with keys that live in us-west-1 alone: every CRM personal field (per-tenant data keys in crm.tenant_key, wrapped
# by aws_kms_key.crm_data, modules/environment/crm_data.tf) and the Booking supplier bank accounts (data keys wrapped
# by aws_kms_key.booking_supplier_bank). Neither key is multi-Region. While us-west-1 KMS answers, a restored copy reads
# in full; after a loss of the whole region, CRM client fields and bank accounts in it cannot be decrypted, so until
# those keys have a us-west-2 replica (a new multi-Region key and a re-wrap of the data keys, follow-up before the prod
# DM-9.6 target) the copy protects the plaintext schemas only. The drill counts rows and cannot show this.
#
# RETENTION: weekly copies kept 14 days = two copies most of the time (three for at most a day while the oldest
# expires). If one weekly copy fails, the previous one (up to 14 days old) is still there while the alert below is
# handled. 14 days also stays within the backup ceiling with room (validation: 8..rds_backup_copy_max_age_days).
# No Vault Lock / Object Lock (option B of D7 was not chosen): a locked vault cannot shorten or delete a copy, which
# would fight the erasure promise.
#
# SCHEDULE: Sunday 05:00 UTC (12:00 ICT), after the RDS backup window (03:00-04:00 UTC), outside the Monday maintenance
# window and the 22:00 UTC snapshot expiry run. A snapshot of a single-AZ instance suspends I/O for a moment.
#
# ALERTS: an EventBridge rule on this region's default bus mails the alerts topic (ticket) when the weekly backup job
# fails, is aborted or expires (did not start in its window), or when its copy job fails or is aborted. AWS Backup runs
# a cross-region copy job from the source region; a us-west-2 rule forwards that region's copy-job failures too, in
# case AWS reports them there (a failure may then mail twice; a missed one would be worse). Prefix aa-sec-<env>-: the
# topic policy statement AllowSecurityEventBridgeRules (identity_alerts.tf) and the apply role's SecEventRuleManage
# (cicd_sec.tf, every region) already cover rule/aa-sec-*; the us-west-2 rule reuses the forwarder role of
# security_baseline.tf. Cost: 0 USD (AWS service events are free, SNS e-mail in the free tier).
#
# IAM: a service role for AWS Backup with an inline least-privilege policy (only the RDS, vault and KMS actions of
# AWSBackupServiceRolePolicyForBackup that an RDS snapshot and its copy use, scoped to this instance, the
# awsbackup:* snapshots and the two regions), under the workload boundary like every CI-managed role.
#
# BOOTSTRAP: the CI apply role has no backup:* grant before this change. cicd_crm.tf (Sids BackupDr*, placed there for
# room under the managed-policy size limit) adds them; that policy is a bootstrap object, so it is applied locally first:
#   terraform plan / apply -target=aws_iam_policy.tf_apply_crm   (local, aa365-sso, from main after merge)
# then the CI Terraform Apply (root aa365) creates the rest.
#
# TURNING IT OFF (two steps): AWS Backup deletes an expired RDS recovery point as the IAM role that created it
# (rds:DeleteDBSnapshot of the policy below). If that role is gone, the points go to state EXPIRED and stay, billed,
# with no end (above the DM-9.7 ceiling; the CI role has no DeleteRecoveryPoint), and the vaults cannot be deleted. So
# the role, its policy and the two vaults count on rds_dr_keep (rds_backup_dr_enabled OR rds_backup_dr_keep_role), not
# on the plan flag alone:
#   1. rds_backup_dr_enabled = false (keep rds_backup_dr_keep_role = true): the plan, the selection and the alerts go;
#      the points keep expiring on their lifecycle, as the role that is still there.
#   2. After the longest window (14 days), once
#        aws backup list-recovery-points-by-backup-vault --backup-vault-name aa-cis-dev-rds-dr-source ... (us-west-1)
#        aws backup list-recovery-points-by-backup-vault --backup-vault-name aa-cis-dev-rds-dr-copy ... (us-west-2)
#      both return no point: rds_backup_dr_keep_role = false removes the role, its policy and the vaults.
#
# RESTORE DRILL: root docs/ops/runbooks/restore-rds-pitr.md, section "Restore from the cross-region copy".
# =============================================================================

variable "rds_backup_dr_enabled" {
  description = "AA-1269: weekly AWS Backup copy of the RDS instance to the second region (us-west-2). Off by default; terraform.tfvars turns it on for Dev"
  type        = bool
  default     = false
}

variable "rds_backup_dr_keep_role" {
  description = "AA-1269: keep the AWS Backup service role, its policy and the two vaults after rds_backup_dr_enabled is turned off, so AWS Backup can still delete the expiring recovery points as that role. Set false only when both vaults hold no recovery point (header, TURNING IT OFF)"
  type        = bool
  default     = false
}

variable "rds_backup_dr_schedule" {
  description = "AA-1269: AWS Backup cron (UTC) of the weekly snapshot that is copied to the second region"
  type        = string
  default     = "cron(0 5 ? * SUN *)"

  validation {
    condition     = can(regex("^cron\\(.+\\)$", var.rds_backup_dr_schedule))
    error_message = "rds_backup_dr_schedule must be an AWS Backup cron(...) expression."
  }
}

variable "rds_backup_dr_copy_retention_days" {
  description = "AA-1269: days AWS Backup keeps each copy in the second region (14 = two weekly copies)"
  type        = number
  default     = 14

  validation {
    # >= 8: with one copy a week the previous copy must outlive the next one. <= 30: the backup ceiling (root DM-9.7);
    # the cross-variable check against rds_backup_copy_max_age_days is the precondition on the plan below.
    condition     = var.rds_backup_dr_copy_retention_days >= 8 && var.rds_backup_dr_copy_retention_days <= 30
    error_message = "rds_backup_dr_copy_retention_days must be between 8 and 30 (weekly copies, backup ceiling DM-9.7)."
  }
}

variable "rds_backup_dr_source_retention_days" {
  description = "AA-1269: days AWS Backup keeps the weekly snapshot in the source region (it only feeds the copy)"
  type        = number
  default     = 1

  validation {
    condition     = var.rds_backup_dr_source_retention_days >= 1 && var.rds_backup_dr_source_retention_days <= 7
    error_message = "rds_backup_dr_source_retention_days must be between 1 and 7."
  }
}

locals {
  rds_dr_on        = var.rds_backup_dr_enabled
  rds_dr_keep      = var.rds_backup_dr_enabled || var.rds_backup_dr_keep_role # role, policy, vaults: outlive the plan
  rds_dr_prefix    = "${local.name_prefix}-rds-dr"
  rds_dr_region    = "us-west-2" # the aws.us_west_2 provider (versions.tf); a provider region cannot come from a variable
  rds_dr_tags      = merge(local.shared_tags, { Component = "db", Issue = "AA-1269", DataClassification = "restricted" })
  rds_dr_regions   = [var.aws_region, local.rds_dr_region]
  rds_dr_snapshots = [for r in local.rds_dr_regions : "arn:aws:rds:${r}:${var.account_id}:snapshot:awsbackup:*"]
  rds_dr_vaults    = [for r in local.rds_dr_regions : "arn:aws:backup:${r}:${var.account_id}:backup-vault:${local.rds_dr_prefix}-*"]
  rds_dr_kms_keys  = [for r in local.rds_dr_regions : "arn:aws:kms:${r}:${var.account_id}:key/*"]
}

# ── Vaults (AWS managed key aws/backup; the RDS copy itself is on the target region's aws/rds key, see header) ──────
resource "aws_backup_vault" "rds_dr_source" {
  count = local.rds_dr_keep ? 1 : 0

  name = "${local.rds_dr_prefix}-source"
  tags = local.rds_dr_tags
}

resource "aws_backup_vault" "rds_dr_copy" {
  count    = local.rds_dr_keep ? 1 : 0
  provider = aws.us_west_2

  name = "${local.rds_dr_prefix}-copy"
  tags = local.rds_dr_tags
}

# ── Service role of AWS Backup ───────────────────────────────────────────────
data "aws_iam_policy_document" "rds_dr_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["backup.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.account_id]
    }
  }
}

resource "aws_iam_role" "rds_dr_backup" {
  count = local.rds_dr_keep ? 1 : 0

  name                 = "${local.rds_dr_prefix}-backup"
  description          = "AA-1269: AWS Backup weekly snapshot of ${module.rds.db_identifier} and its copy to ${local.rds_dr_region}"
  permissions_boundary = aws_iam_policy.workload_boundary.arn
  assume_role_policy   = data.aws_iam_policy_document.rds_dr_assume.json
  tags                 = local.rds_dr_tags
}

# The RDS part of AWSBackupServiceRolePolicyForBackup (statements DynamoDBBackupPermissions (its RDS actions),
# RDSBackupPermissions, BackupVaultPermissions, BackupVaultCopyPermissions, KMSPermissions, KMSCreateGrantPermissions,
# GetResourcesPermissions, RecoveryPointTaggingPermissions), narrowed to this instance, the awsbackup:* snapshots, the
# two vaults and the two regions. No cluster, EBS, EC2 or other service action.
data "aws_iam_policy_document" "rds_dr_backup" {
  # Reads AWS Backup makes before and after a job. Describe calls on RDS take "*" in the managed policy; kept so.
  statement {
    sid       = "RdsDescribe"
    actions   = ["rds:DescribeDBInstances", "rds:DescribeDBSnapshots", "rds:ListTagsForResource"]
    resources = ["*"]
  }

  # The weekly snapshot of this one instance (CreateDBSnapshot is authorized on the instance and on the new snapshot).
  statement {
    sid       = "RdsSnapshotThisInstance"
    actions   = ["rds:CreateDBSnapshot", "rds:AddTagsToResource"]
    resources = concat([module.rds.db_arn], local.rds_dr_snapshots)
  }

  # The cross-region copy (source and target are awsbackup:* snapshots) and the lifecycle deletion of both.
  statement {
    sid       = "RdsCopyAndExpireBackupSnapshots"
    actions   = ["rds:CopyDBSnapshot", "rds:DeleteDBSnapshot", "rds:ModifyDBSnapshotAttribute"]
    resources = local.rds_dr_snapshots
  }

  statement {
    sid       = "BackupVaults"
    actions   = ["backup:DescribeBackupVault", "backup:CopyIntoBackupVault"]
    resources = local.rds_dr_vaults
  }

  # As in the managed policy, on "*": the request is authorized on the source recovery point, whose ARN for RDS is the
  # snapshot ARN rather than a backup recovery-point ARN; a narrower resource risks a failed copy found only live. It
  # only reads from a vault; where the copy may go is limited by BackupVaults above (CopyIntoBackupVault).
  statement {
    sid       = "BackupCopyFrom"
    actions   = ["backup:CopyFromBackupVault"]
    resources = ["*"]
  }

  statement {
    sid       = "BackupTagRecoveryPoints"
    actions   = ["backup:TagResource"]
    resources = [for r in local.rds_dr_regions : "arn:aws:backup:${r}:${var.account_id}:recovery-point:*"]
  }

  # The encrypted copy: RDS re-encrypts under the target region's aws/rds key through a grant AWS Backup creates.
  statement {
    sid       = "KmsDescribe"
    actions   = ["kms:DescribeKey"]
    resources = local.rds_dr_kms_keys
  }

  statement {
    sid       = "KmsGrantForAwsResource"
    actions   = ["kms:CreateGrant"]
    resources = local.rds_dr_kms_keys
    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }
  }

  # AWS Backup lists the resources of a selection through the tagging API, even for a selection by ARN.
  statement {
    sid       = "TagRead"
    actions   = ["tag:GetResources"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "rds_dr_backup" {
  count = local.rds_dr_keep ? 1 : 0

  name   = "rds-dr-backup-and-copy"
  role   = aws_iam_role.rds_dr_backup[0].id
  policy = data.aws_iam_policy_document.rds_dr_backup.json
}

# ── Plan and selection ───────────────────────────────────────────────────────
resource "aws_backup_plan" "rds_dr" {
  count = local.rds_dr_on ? 1 : 0

  name = "${local.rds_dr_prefix}-weekly"

  rule {
    rule_name         = "weekly-copy-to-${local.rds_dr_region}"
    target_vault_name = aws_backup_vault.rds_dr_source[0].name
    schedule          = var.rds_backup_dr_schedule

    lifecycle {
      delete_after = var.rds_backup_dr_source_retention_days
    }

    copy_action {
      destination_vault_arn = aws_backup_vault.rds_dr_copy[0].arn

      lifecycle {
        delete_after = var.rds_backup_dr_copy_retention_days
      }
    }

    recovery_point_tags = local.rds_dr_tags
  }

  tags = local.rds_dr_tags

  lifecycle {
    precondition {
      condition     = var.rds_backup_dr_copy_retention_days <= var.rds_backup_copy_max_age_days
      error_message = "rds_backup_dr_copy_retention_days must not exceed rds_backup_copy_max_age_days (the backup ceiling, root DM-9.7)."
    }
  }
}

resource "aws_backup_selection" "rds_dr" {
  count = local.rds_dr_on ? 1 : 0

  name         = "${local.rds_dr_prefix}-db"
  plan_id      = aws_backup_plan.rds_dr[0].id
  iam_role_arn = aws_iam_role.rds_dr_backup[0].arn
  resources    = [module.rds.db_arn]

  # The role's policy must exist before the first job assumes it.
  depends_on = [aws_iam_role_policy.rds_dr_backup]
}

# ── Failure alert (ticket) ───────────────────────────────────────────────────
locals {
  rds_dr_failed_pattern = local.rds_dr_on ? jsonencode({
    source = ["aws.backup"]
    "$or" = [
      {
        "detail-type" = ["Backup Job State Change"]
        detail = {
          backupVaultName = [aws_backup_vault.rds_dr_source[0].name]
          state           = ["FAILED", "ABORTED", "EXPIRED"]
        }
      },
      {
        "detail-type" = ["Copy Job State Change"]
        detail = {
          sourceBackupVaultArn = [aws_backup_vault.rds_dr_source[0].arn]
          state                = ["FAILED", "ABORTED"]
        }
      },
    ]
  }) : null
}

resource "aws_cloudwatch_event_rule" "rds_dr_failed" {
  count = local.rds_dr_on ? 1 : 0

  name          = "${local.sec_prefix}-rds-dr-failed"
  description   = "AA-1269: the weekly RDS backup for the second region, or its copy to ${local.rds_dr_region}, failed, was aborted or expired (AWS Backup event).${local.runbook_suffix.restore_pitr}"
  event_pattern = local.rds_dr_failed_pattern
  tags          = merge(local.rds_dr_tags, local.alert_tags.ticket) # AA-1171: ticket, the previous copy (<= 14 days) is still there
}

resource "aws_cloudwatch_event_target" "rds_dr_failed" {
  count = local.rds_dr_on ? 1 : 0

  rule      = aws_cloudwatch_event_rule.rds_dr_failed[0].name
  target_id = "alerts-sns"
  arn       = aws_sns_topic.alerts.arn

  input_transformer {
    # Only fields that never carry a double quote: EventBridge does not escape input-path values inside a quoted
    # template, and AWS's own failed-job events quote text in detail.statusMessage, which would make the target input
    # invalid JSON and lose the mail (FailedInvocations). The job id leads to the reason in the console. Each event has
    # only one of the two ids; the other variable is not created (EventBridge user guide, "Common issues with
    # transforming input"), so the mail shows it empty or as its bare placeholder, never anything with a quote.
    input_paths = {
      kind       = "$.detail-type"
      state      = "$.detail.state"
      backup_job = "$.detail.backupJobId"
      copy_job   = "$.detail.copyJobId"
      time       = "$.time"
      where      = "$.region"
    }
    input_template = "\"[aa-rds-dr] ${module.rds.db_identifier}: <kind> <state> in <where> at <time>, backup job <backup_job> / copy job <copy_job>. The weekly copy to ${local.rds_dr_region} did not land; the previous copy (at most ${var.rds_backup_dr_copy_retention_days} days old) is still there. Read the reason of that job in the AWS Backup console (Jobs, ${var.aws_region}), fix the cause, then follow the runbook section 'Re-run a missed weekly copy' (an on-demand backup job does not run the plan's copy action).${local.runbook_suffix.restore_pitr}\""
  }
}

# Copy-job failures as AWS may report them in the destination region: forwarded to this region's default bus, where the
# rule above matches them (same source vault ARN).
resource "aws_cloudwatch_event_rule" "rds_dr_forward_usw2" {
  count    = local.rds_dr_on ? 1 : 0
  provider = aws.us_west_2

  name        = "${local.sec_prefix}-rds-dr-forward"
  description = "AA-1269: forward the RDS DR copy-job failures (us-west-2) to ${var.aws_region}."
  event_pattern = jsonencode({
    source        = ["aws.backup"]
    "detail-type" = ["Copy Job State Change"]
    detail = {
      sourceBackupVaultArn = [aws_backup_vault.rds_dr_source[0].arn]
      state                = ["FAILED", "ABORTED"]
    }
  })
  tags = local.rds_dr_tags
}

resource "aws_cloudwatch_event_target" "rds_dr_forward_usw2" {
  count    = local.rds_dr_on ? 1 : 0
  provider = aws.us_west_2

  rule      = aws_cloudwatch_event_rule.rds_dr_forward_usw2[0].name
  target_id = "${replace(var.aws_region, "-", "")}-default-bus"
  arn       = "arn:aws:events:${var.aws_region}:${var.account_id}:event-bus/default"
  role_arn  = aws_iam_role.sec_forwarder.arn
}

output "rds_backup_dr" {
  description = "AA-1269: the DR backup plan and the vault of the copies in the second region (null while the flag is off)"
  value = local.rds_dr_on ? {
    plan_id         = aws_backup_plan.rds_dr[0].id
    copy_vault_name = aws_backup_vault.rds_dr_copy[0].name
    copy_region     = local.rds_dr_region
  } : null
}
