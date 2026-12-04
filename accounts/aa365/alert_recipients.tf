# =============================================================================
# AA-913 (S245) — alert recipients managed from the CIS admin page (Platform > Alert recipients).
#
# The CIS api (and worker: one shared task role, modules/ecs aws_iam_role.ecs_task) manages the
# e-mail subscriptions of the alerts topic aws_sns_topic.alerts (observability.tf). Every platform
# alert path publishes to that topic: CloudWatch alarms of CIS, Booking, TripPlanner and shared,
# the identity EventBridge rules, Cost Anomaly Detection and (since AA-913) AWS Budgets.
#
#   - Terraform keeps exactly one subscription, the bootstrap aws_sns_topic_subscription.alerts_email
#     (var.alert_email). The app shows it locked and never touches it.
#   - Subscriptions the app creates are NOT in Terraform state, by design: Terraform does not track
#     them, so there is no drift and no fight between a plan and the admin page.
#   - The topic ARN and the bootstrap address reach the app as env ALERTS_TOPIC_ARN and
#     ALERT_BOOTSTRAP_EMAIL (modules/ecs local.ops_alert_mail_env, set from main.tf module "ecs").
#     The public CIS repo carries neither.
#
# Grant: the four SNS actions of the Linear scope, on this one topic only. No sns:Publish, no
# sns:SetSubscriptionAttributes, no account-wide sns:ListSubscriptions.
# Resource types (Service Authorization Reference, Amazon SNS, read S245): Subscribe and
# ListSubscriptionsByTopic require the topic; Unsubscribe and GetSubscriptionAttributes list the
# topic as OPTIONAL and the API takes a subscription ARN (<topic ARN>:<uuid>), so both the topic ARN
# and "<topic ARN>:*" are listed. Topic names cannot contain ":", so the wildcard names only
# subscriptions of this topic.
#
# Cost: IAM policy, $0. SNS e-mail is free up to 1,000 notifications/month.
# AA-1374 (S304): a customer managed policy attached to the CIS task role, no longer inline (the role's inline policies
# share one 10,240-character limit and were full; modules/ecs/main.tf ecs_task_policy has the background). The CI apply
# role has no iam:CreatePolicy / CreatePolicyVersion, so creating this policy and every later change to its text is a
# local apply with the MFA admin profile (bootstrap object; docs/implementation-notes/AA-1374.md).
# =============================================================================

# AA-1171 (D5): the page topic (alert_severity.tf) has its recipients managed on the same admin page (a recipient chooses
# "All alerts" = this topic or "Page alerts only" = the page topic). Subscribe, list, unsubscribe and read a subscription
# on both topics; Publish stays on the alerts topic only (the in-app checks are ticket severity). Terraform keeps no
# subscription on the page topic, so DenyUnsubscribeBootstrap below is unchanged.
locals {
  recipient_topic_arns = [aws_sns_topic.alerts.arn, aws_sns_topic.page.arn]
}

data "aws_iam_policy_document" "cis_alert_recipients" {
  # Subscribe: e-mail protocol only (no http/sqs/lambda endpoints from the app).
  statement {
    sid       = "AlertsTopicSubscribeEmail"
    effect    = "Allow"
    actions   = ["sns:Subscribe"]
    resources = local.recipient_topic_arns

    condition {
      test     = "StringEquals"
      variable = "sns:Protocol"
      values   = ["email"]
    }
  }

  # S263 alert diet (AA-1025): the CIS in-app checks (shared/ops_checks.py: job queue, per-role connections, XID age,
  # lost cost-log writes, tenant-pool fail-closed states) e-mail through this topic, the one the CloudWatch alarms they
  # replace used. Publish only, to this topic only.
  statement {
    sid       = "AlertsTopicPublishOpsChecks"
    effect    = "Allow"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
  }
  statement {
    sid       = "AlertsTopicListSubscriptions"
    effect    = "Allow"
    actions   = ["sns:ListSubscriptionsByTopic"]
    resources = local.recipient_topic_arns
  }

  # Unsubscribe / GetSubscriptionAttributes are called with the SUBSCRIPTION ARN (<topic ARN>:<uuid>).
  # The topic ARN is listed too because the reference names the topic as the (optional) resource type;
  # both forms name only this topic.
  statement {
    sid       = "AlertsTopicSubscriptionManage"
    effect    = "Allow"
    actions   = ["sns:Unsubscribe", "sns:GetSubscriptionAttributes"]
    resources = flatten([for arn in local.recipient_topic_arns : [arn, "${arn}:*"]])
  }

  # Defense in depth (AA-913 review): the ":*" allow above also names the bootstrap subscription. The app
  # never unsubscribes it (fail closed without ALERT_BOOTSTRAP_EMAIL, endpoint checks on remove and
  # reconcile); this Deny keeps a bug or a compromised api / worker task from silencing every alarm.
  # The provider subscribes with ReturnSubscriptionArn, so .arn is a real ARN even while pending.
  # It only bites if SNS authorizes Unsubscribe against the subscription ARN (see the implementation
  # notes: verify with iam simulate-principal-policy after apply); if SNS evaluates the topic ARN only,
  # this statement is inert and the app-side guards are the control.
  # AA-1110: the second Terraform-managed recipient, when set, is protected the same way (an empty list while
  # var.alert_email_secondary is unset, so the policy JSON is unchanged).
  statement {
    sid       = "DenyUnsubscribeBootstrap"
    effect    = "Deny"
    actions   = ["sns:Unsubscribe"]
    resources = concat([aws_sns_topic_subscription.alerts_email.arn], aws_sns_topic_subscription.alerts_email_secondary[*].arn)
  }
}

resource "aws_iam_policy" "cis_ecs_task_alert_recipients" {
  name        = "aa-cis-${var.environment}-ecs-alert-recipients"
  description = "CIS ECS task role: manage the e-mail recipients of the alerts and page topics. Local MFA apply only."
  policy      = data.aws_iam_policy_document.cis_alert_recipients.json

  tags = merge(local.cis_app_tags, { Component = "security" }) # S271 tagging standard (FIN-03)
}

resource "aws_iam_role_policy_attachment" "cis_ecs_task_alert_recipients" {
  role       = module.ecs.task_role_name
  policy_arn = aws_iam_policy.cis_ecs_task_alert_recipients.arn
}
