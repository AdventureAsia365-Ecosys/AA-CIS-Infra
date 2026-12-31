# =============================================================================
# AA-246 Track B — variables
# =============================================================================

variable "aws_region" {
  description = "AWS region"
  type        = string
  default     = "us-west-1"
}

variable "environment" {
  description = "Environment name (dev/staging/prod)"
  type        = string
  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "Must be dev, staging, or prod."
  }
}

variable "project" {
  description = "Project name"
  type        = string
  default     = "aa-cis"
}

variable "account_id" {
  description = "AWS Account ID (aa365 — must NOT default to the account-1 value). AA-1111: also the provider allowed_account_ids of every provider in versions.tf."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be the 12-digit ID of the account this root manages."
  }
}

# ── Networking (own CIDR range — non-overlapping with account 1's 10.1.0.0/16) ──
variable "vpc_cidr" {
  description = "VPC CIDR block"
  type        = string
  default     = "10.2.0.0/16"
}

variable "availability_zones" {
  type    = list(string)
  default = ["us-west-1a", "us-west-1c"]
}

variable "public_subnet_cidrs" {
  type    = list(string)
  default = ["10.2.1.0/24", "10.2.2.0/24"]
}

variable "private_subnet_cidrs" {
  type    = list(string)
  default = ["10.2.10.0/24", "10.2.11.0/24"]
}

variable "db_subnet_cidrs" {
  type    = list(string)
  default = ["10.2.20.0/24", "10.2.21.0/24"]
}

# ── RDS ──
variable "db_username" {
  description = "RDS master username"
  type        = string
  default     = "aa_cis_admin"
}

# AA-1182 (S297): no db_password variable. RDS manages the master password in Secrets Manager (modules/rds); the
# GitHub copy TF_VAR_DB_PASSWORD is no longer read by any workflow.

variable "rds_apply_immediately" {
  description = "AA-824: false (default) defers the RDS class change + parameter group reboot to the maintenance window. Pass -var=rds_apply_immediately=true only in a window where shared.job and booking.job are idle."
  type        = bool
  default     = false
}

# ── S3 ──
variable "s3_allowed_role_arns" {
  description = "IAM Role ARNs allowed to access CIS S3 buckets"
  type        = list(string)
  default     = []
}

# ── ALB / ACM ──
variable "acm_certificate_arn" {
  description = "ACM certificate ARN for HTTPS on ALB (aa365 domain, issued in this account)"
  type        = string
}

variable "domain_name" {
  description = "Custom domain for API Gateway regional custom domain mapping (aa365)"
  type        = string
}

# ── ECS ──
variable "task_cpu" {
  type    = number
  default = 512
}

variable "task_memory" {
  type    = number
  default = 1024
}

variable "service_desired_count" {
  type    = number
  default = 1
}

# ── Secrets referenced directly by ARN (not covered by modules/secrets data sources) ──
variable "secret_openai_arn" {
  description = "Secrets Manager ARN for OPENAI_API_KEY (aa365 — create manually first)"
  type        = string
}

variable "secret_admin_arn" {
  description = "Secrets Manager ARN for ADMIN_SECRET (aa365 — create manually first)"
  type        = string
}

variable "secret_jwt_arn" {
  description = "Secrets Manager ARN for JWT_SECRET (aa365 — create manually first, AA-506)"
  type        = string
}

# ── Lambda runtime config (plaintext vars, same pattern as existing root module) ──
variable "database_url" {
  description = "PostgreSQL connection string for Lambda functions — placeholder until real RDS provisioned"
  type        = string
  sensitive   = true
}

variable "dataforseo_login" {
  type      = string
  default   = ""
  sensitive = true
}

variable "dataforseo_password" {
  type      = string
  default   = ""
  sensitive = true
}

# ── Observability (AA-284/286/287) ──
variable "alert_email" {
  description = "Bootstrap recipient of the alerts topic (the one Terraform-managed e-mail subscription, shown locked in the CIS admin page, AA-913); AWS Budgets now notify the topic. Work inbox since S245; was a personal Gmail"
  type        = string
  default     = "nghieppham@adventure.asia"
}

# AA-1110 (S283): the second alert channel (observability.tf aws_sns_topic_subscription.alerts_email_secondary).
# "" = off (no subscription, the default). Set to the second key-holder's or a role inbox, never the bootstrap
# address; a recipient, not a threshold, so it is a Terraform input like var.alert_email. It comes from the repo secret
# ALERT_EMAIL_SECONDARY (TF_VAR_alert_email_secondary in the three Terraform workflows), never terraform.tfvars: this repo
# is public and the inbox receives every alarm (spam / phishing target). Unset secret = "" = off.
variable "alert_email_secondary" {
  description = "Second Terraform-managed e-mail recipient of the alerts topic (AA-1110). From the repo secret ALERT_EMAIL_SECONDARY in CI; never in a committed file. Empty = no second subscription."
  type        = string
  default     = ""
  # Kept out of plan output (public run logs) on top of GitHub's secret masking.
  sensitive = true

  validation {
    condition     = var.alert_email_secondary == "" || can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", var.alert_email_secondary))
    error_message = "alert_email_secondary must be empty or one e-mail address."
  }

  validation {
    condition     = var.alert_email_secondary == "" || lower(var.alert_email_secondary) != lower(var.alert_email)
    error_message = "alert_email_secondary must differ from alert_email (the bootstrap recipient)."
  }
}

# AA-1110 (S297): the chat alert channel (chat_alerts.tf, Amazon Q Developer in chat applications -> Slack). A switch and
# two recipient IDs, not thresholds. The switch is set in terraform.tfvars by a reviewed PR; the IDs come from the repo
# secrets CHAT_ALERTS_SLACK_TEAM_ID / CHAT_ALERTS_SLACK_CHANNEL_ID (TF_VAR_* in the three Terraform workflows), never a
# committed file (public repo). Unset secrets = "" (the plan fails if the switch is on without them).
variable "chat_alerts_enabled" {
  description = "Create the Slack chat alert channel (AA-1110). false (default) = nothing is created. Needs the Slack workspace authorised once in the console and both chat_alerts_slack_* values set."
  type        = bool
  default     = false
}

variable "chat_alerts_slack_team_id" {
  description = "Slack workspace ID authorised in Amazon Q Developer in chat applications (AA-1110). From the repo secret CHAT_ALERTS_SLACK_TEAM_ID; never committed."
  type        = string
  default     = ""
  sensitive   = true

  validation {
    condition     = !var.chat_alerts_enabled || can(regex("^T[A-Z0-9]{6,}$", var.chat_alerts_slack_team_id))
    error_message = "chat_alerts_enabled = true needs chat_alerts_slack_team_id: the Slack workspace ID (starts with T), from the repo secret CHAT_ALERTS_SLACK_TEAM_ID."
  }
}

variable "chat_alerts_slack_channel_id" {
  description = "Slack channel ID that receives the alarms (AA-1110). From the repo secret CHAT_ALERTS_SLACK_CHANNEL_ID; never committed."
  type        = string
  default     = ""
  sensitive   = true

  validation {
    condition     = !var.chat_alerts_enabled || can(regex("^[CG][A-Z0-9]{6,}$", var.chat_alerts_slack_channel_id))
    error_message = "chat_alerts_enabled = true needs chat_alerts_slack_channel_id: the Slack channel ID (starts with C or G), from the repo secret CHAT_ALERTS_SLACK_CHANNEL_ID."
  }
}

variable "chat_alerts_topic" {
  description = "Which alerts the Slack channel gets (AA-1110): \"all\" = the alerts topic (every alarm), \"page\" = the page topic (urgent ones only)."
  type        = string
  default     = "all"

  validation {
    condition     = contains(["all", "page"], var.chat_alerts_topic)
    error_message = "chat_alerts_topic must be \"all\" or \"page\"."
  }
}

# AA-896 (S255): monthly USD limit of the whole-account budget (aws_budgets_budget.total_monthly,
# observability.tf). It also covers untagged spend (~50 USD/month: CloudWatch, public IPv4, some
# secrets), which no per-App budget sees. 250 (AA-287) -> 300: the run-rate 20-27/10/2026 is ~8.6
# USD/day (~261 USD/month) after the CRM api/web/portal services (23-26/10) and the identity WAF
# (25/10), plus ~18 USD/month for the AA-873 security baseline. Root audit
# docs/audits/2026-10-28-S255-finops-security/ (decision D1).
variable "total_monthly_budget_usd" {
  description = "Monthly USD budget for the whole acc2 account (AA-287; AA-896 S255: 250 -> 300)"
  type        = number
  default     = 300

  validation {
    condition     = var.total_monthly_budget_usd > 0
    error_message = "The account budget must be > 0 USD."
  }
}

# AA-828: monthly USD limit per `App` cost allocation tag value (one aws_budgets_budget each,
# observability.tf). Keys must be App tag values (DM-10.1); untagged spend is covered only by the
# total budget. History of the defaults:
#   AA-828 (S238): cis 150, tripplanner 25, booking 25, shared 50 (split of the 250 USD total).
#   AA-896 (S248): rebalanced from the run-rate 16-22/10/2026 (Cost Explorer by App tag, x 30.4 days):
#     cis ~58, shared ~84 (RDS db.t4g.small since ~15/10, ALB + NLB, WAF, NAT instance), booking ~10,
#     tripplanner ~1 USD/month. shared at 50 would alarm every month; cis at 150 never would.
#   AA-932 (S248): crm 25 for the AA-Partner Dev stack (design v3 §7); tripplanner 25 -> 10.
#   AA-896 (S255): run-rate 20-27/10/2026 x 30.4 (CRM and identity from their last 3 days): shared ~100,
#     cis ~66, crm ~23 (portal since 26/10), booking ~11, identity ~10, tripplanner ~1.5. shared 100 -> 120
#     (100 = the run-rate, so FORECASTED 100 % would fire every month), crm 25 -> 35, new identity 10
#     (Cognito WAF web ACL + identity secrets carry App = "identity", identity.tf, and had no budget).
#     Sum 290 <= the 300 USD account budget.
#   S329 (31/12/2026, tech lead): December identity ~10.1, at its limit every month; identity 10 -> 12, cis 90 -> 88.
#     Sum unchanged, no new spending.
# Starting points only: tune after each monthly FinOps review (root docs/ops/finops.md).
variable "per_app_monthly_budgets" {
  description = "Monthly USD budget per App cost allocation tag value (AA-828)"
  type        = map(number)
  default = {
    cis         = 88
    tripplanner = 10
    booking     = 25
    crm         = 35
    identity    = 12
    shared      = 120 # shared RDS/NAT/ALB/NLB/WAF
  }

  validation {
    condition     = alltrue([for k, v in var.per_app_monthly_budgets : contains(["cis", "tripplanner", "booking", "crm", "identity", "shared"], k) && v > 0])
    error_message = "Keys must be App tag values (cis, tripplanner, booking, crm, identity, shared) and amounts must be > 0."
  }
}

# AA-896: an anomaly whose total cost impact reaches this many USD is sent to the alerts SNS topic
# (cost_anomaly.tf). $5 is ~2% of the $250 account budget: small enough to catch a runaway batch or a
# forgotten resource within a day, large enough to skip day-to-day noise. Raise it if it is noisy.
variable "cost_anomaly_alert_usd" {
  description = "Total-impact threshold (USD) for Cost Anomaly Detection alerts to the alerts SNS topic (AA-896)"
  type        = number
  default     = 5

  validation {
    condition     = var.cost_anomaly_alert_usd >= 1
    error_message = "Use at least 1 USD."
  }
}

# S235 Phase 0 (AA-678): associate the REGIONAL web ACL (modules/waf) with the CIS and Booking REST
# API stages. Keep false until (1) the CI role has apigateway:SetWebACL (otherwise the CI apply
# fails with AccessDenied on the association) and (2) the geo allow-list is confirmed for Booking
# (customers outside the 10 allowed countries would be blocked).
# AA-876 (S246): still deferred per S241 (turn on when customer sign-up opens). Until then the edge caps are the
# API Gateway method throttles (modules/api_gateway) plus the CIS app's per-IP login throttle. Reusing this web
# ACL on the stages adds no ACL or rule fee, only ~0.60 USD per million requests inspected (blocker (2) above
# still applies).
# AA-1092 (S278 audit M24, pre-PII): turned on in terraform.tfvars. Blocker (1) is gone (cicd_split.tf
# APIGatewaySetWebACL); blocker (2) is answered by scoping the API hosts out of GeoBlock (main.tf geo_exempt_hosts),
# and the NAT egress out of RateLimit1000 (rate_limit_exempt_cidrs).
variable "waf_protect_rest_api_stages" {
  type    = bool
  default = false
}

# S235 Phase 0 (AA-678): AWSManagedRulesCommonRuleSet rollout switch. true (default) = the whole
# managed group runs in COUNT: matches show up in the WAF log (terminatingRuleMatchDetails is empty,
# look at nonTerminatingMatchingRules / labels) and in AWS/WAFV2 CountedRequests, nothing is
# blocked. Set false to enforce once the counted matches have been reviewed.
# AA-806 (S239): reviewed. Count window 14/10 02:00Z..16/10 04:01Z had 0 CommonRuleSet matches on
# ~70.7k requests; the pre-flip test (large real content writes) matched only SizeRestrictions_BODY
# and GenericLFI_BODY, both kept in COUNT by modules/waf managed_rule_count_overrides.
variable "waf_common_rules_count_only" {
  type    = bool
  default = false
}

# -----------------------------------------------------------------------------
# AA-1096 L6 (S279 thresholds audit, section 4): edge limits stay in Terraform (the app roles never hold
# wafv2:UpdateWebACL or apigateway write access), but as named variables instead of literals in the module calls, and
# published read-only in output platform_limits (outputs_platform_limits.tf). The defaults are the values in force.
# -----------------------------------------------------------------------------
variable "waf_rate_limit" {
  description = "Requests per 5 minutes per client IP on the ALB web ACL rule RateLimit1000 (every host except the staff and TripPlanner hosts, which have their own rules; the NAT egress is scoped out). The rule keeps its historical name."
  type        = number
  default     = 1000

  validation {
    condition     = floor(var.waf_rate_limit) == var.waf_rate_limit && var.waf_rate_limit >= 100 && var.waf_rate_limit <= 2000000000
    error_message = "waf_rate_limit must be a whole number from 100 to 2,000,000,000."
  }
}

# AA-876: the CIS REST API stage throttles, sized from 14 days of execution logs (21/10/2026; main.tf module
# "api_gateway"). Rates are requests per second per method, bursts the token bucket size.
variable "cis_api_stage_throttle_rate_limit" {
  description = "CIS REST API stage default (*/*) requests per second, applied to each method."
  type        = number
  default     = 50
}

variable "cis_api_stage_throttle_burst_limit" {
  description = "CIS REST API stage default (*/*) burst, applied to each method."
  type        = number
  default     = 100
}

variable "cis_api_login_throttle_rate_limit" {
  description = "CIS REST API requests per second on each of the two login routes (all callers together)."
  type        = number
  default     = 20
}

variable "cis_api_login_throttle_burst_limit" {
  description = "CIS REST API burst on each of the two login routes."
  type        = number
  default     = 40
}

variable "cis_api_content_throttle_rate_limit" {
  description = "CIS REST API requests per second on GET /content/{content_proxy+} (photos, tour reads, TripPlanner cover images)."
  type        = number
  default     = 300
}

variable "cis_api_content_throttle_burst_limit" {
  description = "CIS REST API burst on GET /content/{content_proxy+}."
  type        = number
  default     = 600
}

# AA-806: phase 3 of the CI role split (docs/ci-role-split.md). When true, the Terraform apply
# role's boundary also requires the workload boundary on role policy writes (Put/Delete/Attach/
# DetachRolePolicy), not only on CreateRole. Requires every aa-*-dev-* role the apply role writes to
# carry aws_iam_policy.workload_boundary (step 4, S237), or every policy change to such a role is
# denied. Turned on in step 3 (S239), together with the removal of the unbounded aa-cis-dev-role.
# The boundary policy is a bootstrap object: flipping this is a local MFA admin apply.
variable "tf_apply_require_boundary_on_role_policy_writes" {
  type    = bool
  default = true
}

# AA-1183 (S296): the days before expiry on which an "ACM Certificate Approaching Expiration" event alerts
# (security_baseline.tf section 5). ACM emits the event daily from 45 days before expiry by default (account setting
# DaysBeforeExpiry, 1-45), so a day above 45 never matches. Infra setting (Terraform variable), not an app admin setting: see the PR follow-up.
variable "acm_expiry_alert_days" {
  description = "Days before an ACM certificate expires on which the approaching-expiration event alerts (AA-1183)."
  type        = list(number)
  default     = [30, 14, 7, 3, 1]

  validation {
    condition     = length(var.acm_expiry_alert_days) > 0 && alltrue([for d in var.acm_expiry_alert_days : d >= 1 && d <= 45 && floor(d) == d])
    error_message = "acm_expiry_alert_days must list whole days between 1 and 45 (ACM emits the event from 45 days before expiry by default)."
  }
}
