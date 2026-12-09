# =============================================================================
# S102 Phase 3a — Observability/governance gaps found in the Phase 1 audit on
# account acc2: 0 SNS topics, 0 AWS Budgets, 0 CloudTrail trails.
# AA-284 (alerting) + AA-287 (budgets) + AA-286 (CloudTrail).
#
# AA-61 originally created aa-cis-dev-acp-alerts + a DLQ-depth alarm on
# account 1 (acc1, decommissioned). That resource is gone with the
# account — this is a fresh build on account 2, not an import/fix.
#
# NOTIFICATIONS: state alarms e-mail on ALARM and OK, event alarms on ALARM only (S263 alert diet, AA-1025;
# observability_ecosys.tf header).
# =============================================================================

# -----------------------------------------------------------------------------
# AA-287 — IAM propagation race (run #61). aa-cis-dev-role's (retired S239) inline policy
# (accounts/aa365/cicd.tf, aws_iam_role_policy.cicd_inline) picked up the
# Budgets/CloudTrail Sids correctly, but Terraform started creating
# aws_budgets_budget.total_monthly ~130ms after the policy update API call
# returned success — before AWS's IAM/STS authorization propagation caught
# up for the already-active assumed-role session. Result: AccessDenied on an
# action that WAS present in the (by-then-correct) policy. Standard,
# documented mitigation for AWS IAM's eventual consistency — not a
# permissions bug, a sequencing one.
#
# AA-402 (2026-08-15): same race recurred for cicd_inline's new EventBridge/
# Scheduler statements (run #70/#71) — module.eventbridge's resources started
# before the policy update had propagated. Added `triggers` keyed to the
# policy's own content hash (not aws_iam_role_policy.cicd_inline.id, which is
# just "role_name:policy_name" and never changes on a content-only update) so
# this resource re-creates — and re-sleeps — on every future policy change,
# not just its original creation. Makes this a general fix for any consumer
# that depends_on it, not a one-off tied to AA-287's original resources.
#
# AA-806 step 3 (S239): aa-cis-dev-role and cicd_inline are retired; CI applies
# as aa-cis-infra-tf-apply, so the gate now follows that role's inline policy.
# Re-pointing replaces this time_sleep once (new id), which re-tags the three
# module.eventbridge resources that carry its id as the _iam_gate tag (in place).
# -----------------------------------------------------------------------------

resource "time_sleep" "wait_for_iam_propagation" {
  depends_on      = [aws_iam_role_policy.tf_apply]
  create_duration = "15s"

  triggers = {
    policy_hash = md5(aws_iam_role_policy.tf_apply.policy)
  }
}

# -----------------------------------------------------------------------------
# AA-284 — SNS alert topic + CloudWatch alarms
# -----------------------------------------------------------------------------

resource "aws_sns_topic" "alerts" {
  name = "${local.name_prefix}-acp-alerts"

  tags = merge(local.shared_tags, { Issue = "AA-284", Component = "observability" }) # AA-828: CIS, Booking, TripPlanner and shared alarms all publish here
}

# The bootstrap recipient (AA-913): the one subscription Terraform manages. The
# CIS admin page (Platform > Alert recipients) shows it locked and never edits
# or removes it, so alarms still reach someone when the app or the DB is down.
# Every other e-mail subscription on this topic is created and removed by the
# CIS api (alert_recipients.tf grant) and is NOT in Terraform state, by design
# (no drift: Terraform only tracks this resource).
# Created PendingConfirmation: the owner of var.alert_email must click the
# confirmation link AWS e-mails. Terraform cannot complete this step.
resource "aws_sns_topic_subscription" "alerts_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# AA-1110 (S283): a second alert channel, OFF until a recipient is set. The bootstrap above is a single inbox; a
# second, Terraform-managed recipient (the second key-holder's inbox, a role address) keeps every alarm reaching a
# second person when the first inbox is unread or lost. count = 0 while var.alert_email_secondary is "" (the default),
# so this file changes nothing until the tech lead sets the repo secret ALERT_EMAIL_SECONDARY (mapped to
# TF_VAR_alert_email_secondary in terraform-plan, -apply and -drift; never terraform.tfvars, this repo is public and the
# inbox receives every alarm) and applies. Like the bootstrap it is
# created PendingConfirmation: its owner clicks the AWS confirmation link once. The CIS admin page (Platform > Alert
# recipients) lists it as an address it does not manage and never removes it; the DenyUnsubscribeBootstrap statement
# (alert_recipients.tf) names it too. Cost: 0 USD (SNS e-mail, inside the 1,000 notifications/month free tier).
resource "aws_sns_topic_subscription" "alerts_email_secondary" {
  # nonsensitive(): count may not depend on a sensitive value; whether it is set is not a secret.
  count = nonsensitive(var.alert_email_secondary == "") ? 0 : 1

  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email_secondary
}

# RDS CPU sustained high (S102). One of the three RDS alarms the S263 alert diet keeps (CPU, free storage,
# connections; AA-1025): the apps cannot see the instance CPU.
resource "aws_cloudwatch_metric_alarm" "rds_cpu_high" {
  alarm_name          = "${local.name_prefix}-rds-cpu-high"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 3 # AA-824: 15 minutes (was 2 = 10 minutes)
  metric_name         = "CPUUtilization"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Average"
  threshold           = 80
  treat_missing_data  = "notBreaching" # AA-832: data standard C4.1a (was the default "missing")
  alarm_description   = "RDS ${local.name_prefix}-db CPU above 80% for 15 minutes.${local.runbook_suffix.database}"
  alarm_actions       = local.alert_actions.ticket
  ok_actions          = local.alert_actions.ticket

  dimensions = {
    DBInstanceIdentifier = "${local.name_prefix}-db"
  }

  tags = merge(local.shared_tags, { Issue = "AA-284", Component = "observability" }, local.alert_tags.ticket, { Component = "db" }) # AA-1171: ticket, RDS capacity early warning, the database is up
}

# -----------------------------------------------------------------------------
# S263 (AA-1025): the AA-362 N7 piece alarms (held rate, grounding floor, repair count, namespace "acp") are removed:
# their only emitter (AA-CIS-App services/acp_produce/metrics.py) had no caller, so they could never fire. Held pieces
# are reviewed in /admin/atom-curation.
#
# No Bedrock daily cost alarm either. Decision (AA-828, S238): no CloudWatch alarm and no Cost Explorer rollup Lambda.
#   - Per-app and per-stage LLM spend is guarded in the application ledger (AA-CIS-App shared/cost_guard.py, table
#     shared.spend_budget, alerting to shared.notifications, edited on the admin AI providers page), reconciled
#     against Cost Explorer under AA-804.
#   - Most Bedrock spend runs in the acc3 satellite account, which the acc2 budgets below do not cover.
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# AA-287 — AWS Budgets
# Single total-account budget: $250/mo at AA-287 (Execute Plan program-level number),
# var.total_monthly_budget_usd = $300/mo since AA-896 S255 (CRM api/web/portal and the
# identity WAF raised the base run-rate to ~261 USD/month). A tag-based split into ACP $180 +
# total $250 is possible but this account has no cost-allocation tags applied
# per project yet, so a per-project budget would silently cover $0 today —
# noted here rather than built, since it'd just be misleading.
# That gap is closed by the per-App budgets (AA-828) below this resource:
# `App` is now an active cost allocation tag. This total budget stays as the
# account-wide backstop (it also catches shared and untagged spend).
# Notifications go to the alerts topic (AA-913, S245), not to an e-mail address:
# AA-287 first chose direct e-mail to avoid a topic policy statement for
# budgets.amazonaws.com. AA-913 added that statement (identity_alerts.tf,
# Sid AllowBudgets) so budgets reach the same recipient list as every alarm:
# the Terraform bootstrap subscription plus the recipients managed on the CIS
# admin page (Platform > Alert recipients).
# -----------------------------------------------------------------------------

resource "aws_budgets_budget" "total_monthly" {
  name         = "${local.name_prefix}-monthly-total"
  budget_type  = "COST"
  limit_amount = tostring(var.total_monthly_budget_usd) # AA-896 (S255): was the literal "250"
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 80
    threshold_type            = "PERCENTAGE"
    notification_type         = "ACTUAL"
    subscriber_sns_topic_arns = [aws_sns_topic.alerts.arn]
  }

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 100
    threshold_type            = "PERCENTAGE"
    notification_type         = "ACTUAL"
    subscriber_sns_topic_arns = [aws_sns_topic.alerts.arn]
  }

  # AA-896 (S255): warn before the month ends, like the per-App budgets below. Without it the November
  # overrun forecast in the S255 FinOps audit (~255-265 USD at the 20-27/10 run-rate) would only be
  # e-mailed after it had happened (ACTUAL 80 % / 100 %).
  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 100
    threshold_type            = "PERCENTAGE"
    notification_type         = "FORECASTED"
    subscriber_sns_topic_arns = [aws_sns_topic.alerts.arn]
  }

  # AA-896 (S255): the per-App budgets must fit inside the account budget, or a per-App FORECASTED
  # alert could never come before the account one and the split stops meaning anything.
  lifecycle {
    precondition {
      condition     = sum(values(var.per_app_monthly_budgets)) <= var.total_monthly_budget_usd
      error_message = "The per-App budgets (var.per_app_monthly_budgets) add up to more than var.total_monthly_budget_usd."
    }
  }

  # AA-913: Budgets checks its publish right on the topic when the SNS subscriber is set.
  depends_on = [time_sleep.wait_for_iam_propagation, aws_sns_topic_policy.alerts]

  tags = merge(local.shared_tags, { Component = "billing" }) # S271: tagging standard (FIN-03)
}

# -----------------------------------------------------------------------------
# AA-828 — per-App monthly budgets (data standard DM-10.2, X9)
# One COST budget per value of the `App` cost allocation tag (activated in
# Billing by the payer account on 15/10/2026; Cost Explorer data lags ~24 h).
# Filter: TagKeyValue "user:App$<value>" = cost of resources tagged
# App = <value>. Alerts: 80% of ACTUAL and 100% of FORECASTED spend, published
# to the alerts topic like the total budget above (AA-913: one recipient list,
# managed on the CIS admin page). Amounts: var.per_app_monthly_budgets.
#
# Coverage today (read before trusting a number):
#   - booking / tripplanner: their resources carry App via local.bk_tags /
#     local.tp_tags (S235 Phase 0) and local.ecosys_tags overrides.
#   - cis: local.common_tags carries App = "cis" (main.tf), and the CIS modules
#     (ecs, s3, api_gateway incl. its stage, elasticache, secrets, eventbridge)
#     get it through their tags input. The api/worker services propagate their
#     tags to each Fargate task (propagate_tags = "SERVICE"); tasks started
#     before that apply stay untagged until the next CIS deploy.
#   - identity: the Cognito pools, their WAF web ACL and the identity secrets
#     (identity.tf local.id_tags, App = "identity"); own budget since AA-896 S255.
#   - shared: VPC/NAT/EIP, RDS, ALB + VPC-link NLB, WAF, ECS cluster, the alert
#     topic, CloudTrail and the AA-272 diagnostics carry App = "shared"
#     (local.shared_tags / local.shared_app_tags, DM-10.1/10.3).
#   - Untagged spend (data transfer, the bootstrap CI/agent IAM roles, anything
#     created outside Terraform) is in NO per-App budget — only
#     aws_budgets_budget.total_monthly covers it.
#   - Tags apply only to usage from the moment they are set; Cost Explorer does
#     not re-tag earlier usage, so the month of the apply is partly untagged.
#   - Bedrock calls made in the acc3 satellite account are billed there,
#     not here; LLM spend is guarded by the AA-CIS-App ledger (see AA-362 note).
# -----------------------------------------------------------------------------

resource "aws_budgets_budget" "per_app_monthly" {
  for_each = var.per_app_monthly_budgets

  name         = "${local.name_prefix}-monthly-app-${each.key}"
  budget_type  = "COST"
  limit_amount = tostring(each.value)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "TagKeyValue"
    values = [format("user:App$%s", each.key)]
  }

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 80
    threshold_type            = "PERCENTAGE"
    notification_type         = "ACTUAL"
    subscriber_sns_topic_arns = [aws_sns_topic.alerts.arn]
  }

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 100
    threshold_type            = "PERCENTAGE"
    notification_type         = "FORECASTED"
    subscriber_sns_topic_arns = [aws_sns_topic.alerts.arn]
  }

  tags = merge(local.ecosys_tags, { App = each.key, Component = "billing", Issue = "AA-828" })

  # AA-913: Budgets checks its publish right on the topic when the SNS subscriber is set.
  depends_on = [time_sleep.wait_for_iam_propagation, aws_sns_topic_policy.alerts]
}

# -----------------------------------------------------------------------------
# AA-286 — CloudTrail log bucket of the account's former own trail
# The account's own trail (aws_cloudtrail.main, name local.cloudtrail_trail_name) was removed in S309 (ops calendar
# OC-102, AA-1004; accounts/management/README.md §8): the organization trail aa-org-trail of the management account
# logs this account (multi-region, management events read + write, log file validation) since the account joined
# the organization on 01/12/2026, and it is the trail that now feeds the CloudTrail events of the EventBridge rules
# (identity_alerts.tf, security_baseline.tf, security_sso_signin.tf, identity_partner.tf). AWS creates a copy of an
# organization trail in every member account and Region, and EventBridge needs "a trail that is currently logging
# management events" in the account (AWS CloudTrail User Guide, CloudTrail integration with Amazon EventBridge).
#
# What stays, on purpose: this bucket, its policy, its lifecycle, versioning, Object Lock GOVERNANCE 365 days and
# the KMS key (security_cloudtrail.tf). Every log object stays locked for 365 days after its write and the key is
# needed to read them; the lifecycle only cleans up replaced versions. The bucket policy and the key policy still
# name local.cloudtrail_trail_arn: no trail of that ARN exists any more, so those statements grant nothing, and
# keeping them makes a rollback one resource (re-add aws_cloudtrail.main from git history and apply; a create
# passes the plan guard). Delete the bucket, its policy and the key in a later change, once the last object's
# retention has ended (about one year after S309).
# -----------------------------------------------------------------------------

locals {
  cloudtrail_trail_name = "${local.name_prefix}-trail"
  cloudtrail_trail_arn  = "arn:aws:cloudtrail:${var.aws_region}:${var.account_id}:trail/${local.cloudtrail_trail_name}"
}

resource "aws_s3_bucket" "cloudtrail_logs" {
  bucket = "${local.name_prefix}-cloudtrail-logs-${var.account_id}"

  tags = merge(local.shared_tags, { Issue = "AA-286", Component = "security", DataClassification = "confidential" }) # AA-828: account-wide audit trail
}

resource "aws_s3_bucket_public_access_block" "cloudtrail_logs" {
  bucket                  = aws_s3_bucket.cloudtrail_logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "cloudtrail_logs" {
  bucket = aws_s3_bucket.cloudtrail_logs.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# AA-873 PR 2 (S255): the AA-286 rule "Standard 30 days -> Glacier Deep Archive" never ran: S3 skips
# objects under 128 KB by default (transition_default_minimum_object_size = all_storage_classes_128K) and
# CloudTrail files average ~62 KB. Forcing it would cost more than it saves (0.05 USD per 1,000 transitions
# x ~9k files/month vs ~0.01 USD/month of storage saved). Logs stay in Standard, current versions never
# expire (AA-286 "retain indefinitely"); the rule now only cleans up what versioning leaves behind:
# replaced versions after the 365-day Object Lock window, and stale multipart uploads.
resource "aws_s3_bucket_lifecycle_configuration" "cloudtrail_logs" {
  bucket = aws_s3_bucket.cloudtrail_logs.id

  rule {
    id     = "noncurrent-and-mpu-cleanup"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 400 # after the 365-day GOVERNANCE retention, which blocks an earlier delete anyway
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.cloudtrail_logs]
}

data "aws_iam_policy_document" "cloudtrail_logs" {
  statement {
    sid     = "AWSCloudTrailAclCheck"
    effect  = "Allow"
    actions = ["s3:GetBucketAcl"]

    resources = [aws_s3_bucket.cloudtrail_logs.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.cloudtrail_trail_arn]
    }
  }

  statement {
    sid     = "AWSCloudTrailWrite"
    effect  = "Allow"
    actions = ["s3:PutObject"]

    resources = ["${aws_s3_bucket.cloudtrail_logs.arn}/AWSLogs/${var.account_id}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.cloudtrail_trail_arn]
    }
  }
}

resource "aws_s3_bucket_policy" "cloudtrail_logs" {
  bucket = aws_s3_bucket.cloudtrail_logs.id
  policy = data.aws_iam_policy_document.cloudtrail_logs.json
}

# -----------------------------------------------------------------------------
# AA-756 -> S263 (AA-1025): a lost cost / decision log row (llm_call_log, decision_log, llm_shadow_log, dfs_call_log
# *_write_failed events) is no longer a log metric filter + alarm here. The CIS processes catch those log events
# themselves (AA-CIS-App shared/ops_checks.py) and raise the admin bell + one e-mail a day on the alerts topic.
# -----------------------------------------------------------------------------
