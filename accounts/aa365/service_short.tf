# =============================================================================
# AA-1481 (S322) — service-down signal that is published at zero tasks too.
# EventBridge Scheduler (every minute) -> Lambda -> ecs:DescribeServices -> one 0/1 custom metric per ECS service
# behind the shared ALB -> one alarm per service on the alerts topic.
#
# Why: the HealthyHostCount alarms (var.service_down_alarm, alert_severity.tf) watch a series that STOPS at zero tasks.
# A sliding-window alarm keeps judging the last healthy points of a stopped series, so the S321 game days measured 10 to
# 12 minutes to ALARM against a 5-minute target, and CloudWatch did not keep the wall clock window. Those alarms stay
# as they are (they also see a running task that fails its health check); this metric adds the fast signal.
#
# Value (lambda_src/service_short/handler.py, tests in lambda_src/service_short_tests/): 1 = short, 0 = fine. Short is
# running < desired, OR desired < 1. Plain running minus desired reads 0 (healthy) when somebody scales a service to 0,
# which is exactly the drill and a real mistake; and at desired 0 the last task still counts as running while its target
# drains (300 s default on the CIS api target group), so desired 0 is short at once.
#
# Time to ALARM: up to 1 minute to the first short sample + 2 more samples + evaluation delay = 3 to 5 minutes. OK after
# the first sample with every desired task running. A rolling deploy keeps running >= desired and does not trip it; an
# autoscaling step out is short only while its new task starts (well under 3 minutes).
#
# Publisher silent: the service alarms ignore missing data (they keep their state: no false OK in the middle of an
# outage, no 7 mails for one broken function) and one extra alarm watches the sample count of the metric itself, which
# covers every cause (schedule off, function error, denied ECS or CloudWatch call).
#
# Cost (us-west-1 list price, CloudWatch free tier not counted): 7 custom metrics x 0.30 = 2.10 USD/month; 8 standard
# alarms x 0.10 = 0.80; PutMetricData 43,200 calls/month (0.43 beyond the 1M free API requests); Lambda, Scheduler and
# logs about 0.10 beyond their free tiers. Approved S321: about 2.10 (the metrics).
#
# IAM: role names match aa-*-dev-* with the workload boundary, the schedule sits in the module.eventbridge group, so the
# CI apply role can create everything here (same as rds_snapshot_expiry.tf). No bootstrap / local apply.
# =============================================================================

variable "service_short" {
  description = "AA-1481: the running-vs-desired service alarms. namespace = CloudWatch namespace of the ServiceShort metric; schedule_expression = how often it is published; alarm_period_s x alarm_periods = time short before the alarm (default 3 minutes; publish at least once per alarm_period_s); silent_period_s x silent_periods = time without any datapoint before the publisher alarm."
  type = object({
    namespace           = string
    schedule_expression = string
    alarm_period_s      = number
    alarm_periods       = number
    silent_period_s     = number
    silent_periods      = number
  })
  default = {
    namespace           = "AA/Services"
    schedule_expression = "rate(1 minute)"
    alarm_period_s      = 60
    alarm_periods       = 3
    silent_period_s     = 300
    silent_periods      = 2
  }

  validation {
    condition     = can(regex("^[A-Za-z0-9/_.-]{1,255}$", var.service_short.namespace)) && !startswith(var.service_short.namespace, "AWS/") && can(regex("^(rate|cron)\\(.+\\)$", var.service_short.schedule_expression))
    error_message = "service_short: namespace is a custom CloudWatch namespace (not AWS/...), schedule_expression a rate(...) or cron(...)."
  }
  validation {
    condition     = alltrue([for s in [var.service_short.alarm_period_s, var.service_short.silent_period_s] : s >= 60 && s % 60 == 0]) && var.service_short.alarm_periods >= 1 && var.service_short.alarm_periods <= 10 && var.service_short.silent_periods >= 1 && var.service_short.silent_periods <= 10
    error_message = "service_short: periods are multiples of 60 seconds, alarm_periods and silent_periods 1-10."
  }
}

locals {
  service_short_fn_name     = "${local.name_prefix}-service-short"
  service_short_metric_name = "ServiceShort"
  service_short_tags        = merge(local.shared_tags, { Component = "observability", Issue = "AA-1481" })

  # The services that have a HealthyHostCount service-down alarm (var.service_down_alarm). Static keys, live names.
  service_short_services = {
    cis_api         = { name = module.ecs.service_name, app = "cis", component = "api" }
    cis_admin       = { name = module.environment.staff_web_ecs_service_names["cis"], app = "cis", component = "admin" }
    booking_api     = { name = module.environment.booking_ecs_service_name, app = "booking", component = "api" }
    booking_admin   = { name = module.environment.staff_web_ecs_service_names["booking"], app = "booking", component = "admin" }
    crm_api         = { name = module.environment.crm_ecs_service_name, app = "crm", component = "api" }
    crm_web         = { name = module.environment.crm_web_ecs_service_name, app = "crm", component = "web" }
    tripplanner_web = { name = module.environment.tripplanner_web_ecs_service_name, app = "tripplanner", component = "web" }
  }
}

# ── Package the zero-dependency handler ──────────────────────────────────────
data "archive_file" "service_short" {
  type        = "zip"
  source_dir  = "${path.module}/lambda_src/service_short"
  output_path = "${path.module}/lambda_src/service_short.zip"
  # Same two guards as dfs_balance.tf (S240 bytecode drift, AA-806 file-mode drift).
  excludes         = ["__pycache__", "__pycache__/**", "**/*.pyc"]
  output_file_mode = "0666"
}

# ── Lambda execution role ────────────────────────────────────────────────────
data "aws_iam_policy_document" "service_short_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "service_short_exec" {
  name                 = "${local.service_short_fn_name}-exec"
  permissions_boundary = aws_iam_policy.workload_boundary.arn
  assume_role_policy   = data.aws_iam_policy_document.service_short_assume.json
  tags                 = local.service_short_tags
}

resource "aws_iam_role_policy" "service_short_perms" {
  name = "${local.service_short_fn_name}-perms"
  role = aws_iam_role.service_short_exec.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "WriteOwnLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.service_short.arn}:log-stream:*"
      },
      {
        # Read only, and only the watched services.
        Sid      = "DescribeWatchedServices"
        Effect   = "Allow"
        Action   = ["ecs:DescribeServices"]
        Resource = [for s in local.service_short_services : "arn:aws:ecs:${var.aws_region}:${var.account_id}:service/${module.ecs.cluster_name}/${s.name}"]
      },
      {
        # PutMetricData has no resource ARN; the namespace condition limits it.
        Sid       = "PutServiceShortMetric"
        Effect    = "Allow"
        Action    = "cloudwatch:PutMetricData"
        Resource  = "*"
        Condition = { StringEquals = { "cloudwatch:namespace" = var.service_short.namespace } }
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "service_short" {
  name              = "/aws/lambda/${local.service_short_fn_name}"
  retention_in_days = 30 # AA-872 (S241 D-09): app logs 30 days
  tags              = local.service_short_tags
}

# ── Lambda function (outside the VPC: control-plane APIs only, so it does not depend on the NAT instance) ─────────────
resource "aws_lambda_function" "service_short" {
  function_name = local.service_short_fn_name
  description   = "AA-1481: publish a 0/1 service-short metric per ECS service every minute"
  role          = aws_iam_role.service_short_exec.arn
  handler       = "handler.handler"
  runtime       = "python3.12"
  architectures = ["arm64"]
  timeout       = 40 # two calls x two attempts x (3 s connect + 5 s read), and under the 60 s schedule
  memory_size   = 128

  filename         = data.archive_file.service_short.output_path
  source_code_hash = data.archive_file.service_short.output_base64sha256

  environment {
    variables = {
      CLUSTER_NAME     = module.ecs.cluster_name
      SERVICE_NAMES    = join(",", [for s in local.service_short_services : s.name])
      METRIC_NAMESPACE = var.service_short.namespace
      METRIC_NAME      = local.service_short_metric_name
    }
  }

  depends_on = [
    aws_cloudwatch_log_group.service_short,
    aws_iam_role_policy.service_short_perms,
  ]

  tags = merge(local.service_short_tags, { Function = "service-short" })
}

# The next minute's run is the retry: a late repeat would publish an old minute's state as the current one.
resource "aws_lambda_function_event_invoke_config" "service_short" {
  function_name                = aws_lambda_function.service_short.function_name
  maximum_retry_attempts       = 0
  maximum_event_age_in_seconds = 60
}

# ── EventBridge Scheduler → Lambda (dedicated invoke role) ───────────────────
data "aws_iam_policy_document" "service_short_scheduler_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.account_id]
    }
  }
}

resource "aws_iam_role" "service_short_scheduler" {
  name                 = "${local.service_short_fn_name}-scheduler"
  permissions_boundary = aws_iam_policy.workload_boundary.arn
  assume_role_policy   = data.aws_iam_policy_document.service_short_scheduler_assume.json
  tags                 = local.service_short_tags
}

resource "aws_iam_role_policy" "service_short_scheduler_invoke" {
  name = "invoke-service-short-lambda"
  role = aws_iam_role.service_short_scheduler.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "lambda:InvokeFunction"
      Resource = aws_lambda_function.service_short.arn
    }]
  })
}

resource "aws_scheduler_schedule" "service_short" {
  name        = local.service_short_fn_name
  description = "AA-1481: publish the service-short metric"
  # The CI role's scheduler grants are scoped to the module.eventbridge group (see dfs_balance.tf).
  group_name = module.eventbridge.schedule_group_name

  schedule_expression          = var.service_short.schedule_expression
  schedule_expression_timezone = "UTC"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_lambda_function.service_short.arn
    role_arn = aws_iam_role.service_short_scheduler.arn
    input    = jsonencode({ source = "aa-1481-service-short" })

    retry_policy { # the next minute is the retry
      maximum_retry_attempts       = 0
      maximum_event_age_in_seconds = 60
    }
  }
}

# ── Alarms ───────────────────────────────────────────────────────────────────
# State alarms, page severity (AA-1110), ALARM and OK, same topic as the no-healthy-task alarms.
resource "aws_cloudwatch_metric_alarm" "service_short" {
  for_each = local.service_short_services

  alarm_name          = "${each.value.name}-service-short"
  alarm_description   = "ECS service ${each.value.name} has had fewer running tasks than desired, or is scaled to 0, for ${var.service_short.alarm_period_s * var.service_short.alarm_periods / 60} minutes. Check the service events (stopped tasks, failed deploy, a manual scale-down).${local.runbook_suffix.api_5xx}"
  namespace           = var.service_short.namespace
  metric_name         = local.service_short_metric_name
  dimensions          = { ClusterName = module.ecs.cluster_name, ServiceName = each.value.name }
  statistic           = "Maximum"
  period              = var.service_short.alarm_period_s
  evaluation_periods  = var.service_short.alarm_periods
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1        # the metric is 0 or 1, not a tunable level
  treat_missing_data  = "ignore" # keep the state; a silent publisher has its own alarm below
  alarm_actions       = local.alert_actions.page
  ok_actions          = local.alert_actions.page

  tags = merge(local.service_short_tags, { App = each.value.app }, local.alert_tags.page, { Component = each.value.component }) # AA-1110: page, service down (the business owner takes page mail only)
}

# All services are published in one call, so one series (the CIS api) stands for the publisher.
resource "aws_cloudwatch_metric_alarm" "service_short_silent" {
  alarm_name          = "${local.service_short_fn_name}-silent"
  alarm_description   = "The service-short function has published nothing for ${var.service_short.silent_period_s * var.service_short.silent_periods / 60} minutes or more: the <service>-service-short alarms are blind and keep their last state. Check the ${local.service_short_fn_name} log group, its schedule and its role.${local.runbook_suffix.incident}"
  namespace           = var.service_short.namespace
  metric_name         = local.service_short_metric_name
  dimensions          = { ClusterName = module.ecs.cluster_name, ServiceName = local.service_short_services.cis_api.name }
  statistic           = "SampleCount"
  period              = var.service_short.silent_period_s
  evaluation_periods  = var.service_short.silent_periods
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "breaching"
  alarm_actions       = local.alert_actions.ticket
  ok_actions          = local.alert_actions.ticket

  tags = merge(local.service_short_tags, local.alert_tags.ticket) # AA-1171: ticket, a monitoring gap; the services are up
}
