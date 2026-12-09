# =============================================================================
# AA-842 (S309 pilot, tech lead decision G11): OpenTelemetry tracing of the CIS AI gateway's calls.
#
# The CIS api / worker (shared/llm_client/tracing.py) export gen_ai spans, metadata only (ids, counts, timings, outcome
# classes; never prompt or reply text), straight to the X-Ray OTLP endpoint of the region, signed with SigV4 by the
# task role, with the x-aws-log-group / x-aws-log-stream headers. X-Ray then writes the spans with the caller's identity
# into the log group named in the headers ("Sending spans to your own log group", CloudWatch user guide). So:
#   - no collector sidecar, no ADOT distro, no Lambda layer;
#   - no account-wide change: Transaction Search stays off and the aws/spans log group is not created; the spans live
#     in ONE log group of ours, with our retention (30 days, the app log class of AA-872 D-09) and our access;
#   - the spans are read with CloudWatch Logs Insights on that log group (fields name, traceId, attributes.*). The X-Ray
#     trace list / map needs CloudWatch Logs to index them as trace summaries: the X-Ray resource policy below, behind
#     its own switch cis_llm_spans_xray_index (off). Before turning it on, the Terraform apply role must be able to
#     read X-Ray resource policies on refresh (xray:ListResourcePolicies, a bootstrap change of cicd.tf applied
#     locally), else every later CI apply fails at refresh (lesson S274). How many spans are indexed is the account's
#     Default indexing rule (1 % free; more is $0.75 per million spans indexed in us-west-1, the tech lead's call).
#
# IAM: the CI apply role has no iam:CreatePolicy (modules/ecs/main.tf, AA-1374 note), so the managed policy and its
# attachment are a LOCAL apply with the admin profile, targeted (commands in docs/implementation-notes/AA-842.md);
# the log group is created by the same targeted apply. Cost: 0 USD for IAM and the empty log group; spans are billed
# per GB ingested and stored (the AA-842 note has the estimate: under 2 USD a month at the Dev volume).
#
# Whether the app traces at all is the CIS admin setting cis.llm.tracing_enabled (off by default, maker-checker). This
# file only makes it possible. Rollback: cis_llm_tracing_enabled = false (destroys the log group with its spans, the
# policy and its attachment, and the X-Ray resource policy if any); the app then gets AccessDenied on export, logs one
# warning and keeps working (the exporter runs on a background thread, never in the call).
# =============================================================================

variable "cis_llm_spans_xray_index" {
  description = "AA-842: let CloudWatch Logs index the CIS spans as X-Ray trace summaries (X-Ray resource policy). Needs cis_llm_tracing_enabled, and the apply role's xray:ListResourcePolicies first (see the header)."
  type        = bool
  default     = false
}

variable "cis_llm_tracing_enabled" {
  description = "AA-842: the CIS span log group, the CIS task role's permission to send spans to the X-Ray OTLP endpoint into it, and the X-Ray resource policy that lets CloudWatch Logs index them. The app traces only when its admin setting cis.llm.tracing_enabled is also on."
  type        = bool
  default     = false
}

locals {
  cis_llm_spans_log_group = "/ecs/${var.project}-${var.environment}/llm-spans"
  cis_llm_spans_arn       = "arn:aws:logs:${var.aws_region}:${var.account_id}:log-group:${local.cis_llm_spans_log_group}"
}

resource "aws_cloudwatch_log_group" "cis_llm_spans" {
  count             = var.cis_llm_tracing_enabled ? 1 : 0
  name              = local.cis_llm_spans_log_group
  retention_in_days = 30 # AA-872 (S241 D-09): app logs 30 days

  tags = merge(local.cis_app_tags, { Component = "observability" }) # S271 tagging standard (FIN-03)
}

data "aws_iam_policy_document" "cis_llm_spans_write" {
  count = var.cis_llm_tracing_enabled ? 1 : 0

  # The OTLP traces endpoint authorizes a span export as PutTraceSegments; it has no resource-level permission.
  statement {
    sid       = "SendSpansToXRay"
    effect    = "Allow"
    actions   = ["xray:PutTraceSegments"]
    resources = ["*"]
  }

  # X-Ray writes the spans with the sender's identity, so the task role needs the write on this log group only. Each
  # process writes its own stream (cis-api, cis-worker), which X-Ray creates on the first export.
  statement {
    sid       = "WriteSpansToTheCisSpanLogGroup"
    effect    = "Allow"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = [aws_cloudwatch_log_group.cis_llm_spans[0].arn, "${aws_cloudwatch_log_group.cis_llm_spans[0].arn}:*"]
  }
}

resource "aws_iam_policy" "cis_ecs_task_llm_spans" {
  count       = var.cis_llm_tracing_enabled ? 1 : 0
  name        = "aa-cis-${var.environment}-ecs-llm-spans"
  description = "CIS ECS task role: send AI gateway spans to the X-Ray OTLP endpoint, into the CIS span log group only."
  policy      = data.aws_iam_policy_document.cis_llm_spans_write[0].json

  tags = merge(local.cis_app_tags, { Component = "observability" }) # S271 tagging standard (FIN-03)
}

resource "aws_iam_role_policy_attachment" "cis_ecs_task_llm_spans" {
  count      = var.cis_llm_tracing_enabled ? 1 : 0
  role       = module.ecs.task_role_name
  policy_arn = aws_iam_policy.cis_ecs_task_llm_spans[0].arn
}

data "aws_iam_policy_document" "cis_llm_spans_index" {
  count = var.cis_llm_tracing_enabled && var.cis_llm_spans_xray_index ? 1 : 0

  statement {
    sid       = "IndexSpansFromTheCisSpanLogGroup"
    effect    = "Allow"
    actions   = ["xray:PutSpansForIndexing"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["logs.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.account_id]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["${local.cis_llm_spans_arn}:*"]
    }
  }

  # Without this statement CloudWatch Logs cannot read the indexing percentage and indexes nothing.
  statement {
    sid       = "ReadIndexingRules"
    effect    = "Allow"
    actions   = ["xray:GetIndexingRules"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["logs.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.account_id]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:logs:${var.aws_region}:${var.account_id}:*"]
    }
  }
}

resource "aws_xray_resource_policy" "cis_llm_spans_index" {
  count           = var.cis_llm_tracing_enabled && var.cis_llm_spans_xray_index ? 1 : 0
  policy_name     = "aa-cis-${var.environment}-llm-spans-index"
  policy_document = data.aws_iam_policy_document.cis_llm_spans_index[0].json
}
