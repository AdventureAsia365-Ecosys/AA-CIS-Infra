# =============================================================================
# AA-1454 slice 2 (S317) — the raw event of every security alert, in one log group the session agent can read.
#
# The aa-sec-<env>-* and aa-identity-<env>-* EventBridge rules of this region send a short text to the alerts topic
# (input transformer, e-mail) and, for page severity, to the page topic. The session agent reads neither mailbox: its
# alerts section (root tools/session/snapshot.py) saw only the rule's MatchedEvents count, not what happened. This
# file adds one more target on each of those rules that copies the raw event into one CloudWatch Logs group, and the
# snapshot reads the newest events from it (bounded filter-log-events, one line per event: detail-type, service,
# eventName or eventTypeCode, resource, time; account ids masked, no e-mail address, no IP).
#
# Unchanged: every SNS target, its target id and its input transformer (the e-mail text stays as it is).
# Not included: the forwarders in other regions (sec_global_forward, sec_root_forward_*, sec_acm_expiry_forward,
# rds_dr_forward_usw2): they pass the event to this region's default bus, where the rules below match and log it;
# identity_partner_password_reset already logs into its own group (identity_partner.tf, AA-1397).
#
# Retention 365 days: security/audit class (root DM-7.1 row "CloudWatch security/audit logs", S241 D-09), like the
# other /aws/events/* groups; listed under "exempt" in tools/terraform/backup_retention_stores.json (CloudTrail and
# AWS service event fields, no tenant content). No KMS key: the other /aws/events/* groups use the CloudWatch Logs
# default encryption too.
# Cost: ingestion of a few events a day (each session's admin sign-in, AWS Health notices), cents a month.
# Apply: CI (events:PutTargets on rule/aa-sec-* in cicd_sec.tf SecEventRuleManage and rule/aa-identity-* in
# cicd_split.tf EventBridgeIdentityRuleManage; log group and resource policy in CloudWatchFullAccess). The plan adds
# the log group, its resource policy and one target per rule below, and changes nothing else.
# =============================================================================

locals {
  sec_events_log_group = "/aws/events/${local.sec_prefix}-security-events"

  # Every aa-sec-* / aa-identity-* rule of this region whose alert goes to the alerts topic. Keys are static (for_each
  # needs them at plan time); a new security rule adds its line here (tools/terraform/tests/test_aa1454_sec_events_log.py
  # fails on a rule that is missing).
  sec_events_log_rules = merge(
    {
      sec_access_analyzer_finding                 = aws_cloudwatch_event_rule.sec_access_analyzer_finding.name
      sec_acm_expiry                              = aws_cloudwatch_event_rule.sec_acm_expiry.name
      sec_aws_health                              = aws_cloudwatch_event_rule.sec_aws_health.name
      rds_instance_event                          = aws_cloudwatch_event_rule.rds_instance_event.name
      identity_breakglass_secret                  = aws_cloudwatch_event_rule.identity_breakglass_secret.name
      identity_denied_secret_read                 = aws_cloudwatch_event_rule.identity_denied_secret_read.name
      identity_workforce_admincreateuser_password = aws_cloudwatch_event_rule.identity_workforce_admincreateuser_password.name
      identity_workforce_admin_membership         = aws_cloudwatch_event_rule.identity_workforce_admin_membership.name
      identity_workforce_enable_user              = aws_cloudwatch_event_rule.identity_workforce_enable_user.name
      identity_workforce_mfa_preference           = aws_cloudwatch_event_rule.identity_workforce_mfa_preference.name
      identity_partner_pool_config                = aws_cloudwatch_event_rule.identity_partner_pool_config.name
      identity_partner_admin_bypass               = aws_cloudwatch_event_rule.identity_partner_admin_bypass.name
    },
    { for k, name in local.sec_cloudtrail_rules : "sec_cloudtrail_rules.${k}" => name },
    { for k, r in aws_cloudwatch_event_rule.sec_sso_admin_signin : "sec_sso_admin_signin.${k}" => r.name },
    { for r in aws_cloudwatch_event_rule.sec_guardduty_finding : "sec_guardduty_finding" => r.name },
    { for r in aws_cloudwatch_event_rule.rds_dr_failed : "rds_dr_failed" => r.name },
    module.environment.booking_security_rule_names,
  )
}

resource "aws_cloudwatch_log_group" "sec_events" {
  name              = local.sec_events_log_group
  retention_in_days = 365 # security/audit class (CloudTrail-derived and AWS service events), DM-7.1 / S241 D-09
  tags              = merge(local.sec_tags, { Issue = "AA-1454" })
}

# EventBridge needs a CloudWatch Logs resource policy to deliver to a log group (one account-wide policy per name;
# the account holds at most 10). Only the rules above may write.
data "aws_iam_policy_document" "sec_events_logs" {
  statement {
    sid       = "EventBridgeToSecurityEventsLog"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.sec_events.arn}:*"]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com", "delivery.logs.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = sort([for name in values(local.sec_events_log_rules) : "arn:aws:events:${var.aws_region}:${var.account_id}:rule/${name}"])
    }
  }
}

resource "aws_cloudwatch_log_resource_policy" "sec_events" {
  policy_name     = "${local.sec_prefix}-security-events"
  policy_document = data.aws_iam_policy_document.sec_events_logs.json
}

# The raw event, no input transformer: the log line is the whole EventBridge event (detail-type, source, time,
# resources, detail). The SNS targets of the same rules are untouched.
resource "aws_cloudwatch_event_target" "sec_events_log" {
  for_each = local.sec_events_log_rules

  rule      = each.value
  target_id = "security-events-log"
  arn       = aws_cloudwatch_log_group.sec_events.arn

  depends_on = [aws_cloudwatch_log_resource_policy.sec_events]
}
