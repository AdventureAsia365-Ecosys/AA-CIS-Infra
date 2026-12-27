# =============================================================================
# AA-246 Track B — account acc2 (aa365), us-west-1
# No db_password: RDS manages the master password in Secrets Manager (AA-1182, modules/rds).
# Values marked REPLACE_ME are placeholders: enough for `terraform plan` to
# succeed (plain string interpolation, no data-source validation), but MUST
# be replaced with real values before `terraform apply`.
# =============================================================================

aws_region  = "us-west-1"
environment = "dev"
project     = "aa-cis"
account_id  = "005097885195"

# Own CIDR range (10.2.0.0/16) — non-overlapping with account 1's 10.1.0.0/16
vpc_cidr             = "10.2.0.0/16"
availability_zones   = ["us-west-1a", "us-west-1c"]
public_subnet_cidrs  = ["10.2.1.0/24", "10.2.2.0/24"]
private_subnet_cidrs = ["10.2.10.0/24", "10.2.11.0/24"]
db_subnet_cidrs      = ["10.2.20.0/24", "10.2.21.0/24"]

db_username = "aa_cis_admin"

# ALB HTTPS + API Gateway custom domain (issued in account acc2)
acm_certificate_arn = "arn:aws:acm:us-west-1:005097885195:certificate/257ca800-d552-4db7-8ad0-b6ddb72fbed0"
domain_name         = "api-cis-aa365.lumiguides.it.com"

task_cpu              = 512
task_memory           = 1024
service_desired_count = 1

# Secrets NOT covered by modules/secrets data sources — create manually in
# account acc2 first, then replace with the real ARNs.
# (secret_dataforseo_arn is wired via a module.secrets output instead: the secret
# "aa-cis/dev/dataforseo" MUST exist before `terraform plan` will succeed at all.
# AA-1182: the old master DSN secret is no longer looked up.)
secret_openai_arn = "arn:aws:secretsmanager:us-west-1:005097885195:secret:aa-cis/dev/openai-key-Wcxuae"
secret_admin_arn  = "arn:aws:secretsmanager:us-west-1:005097885195:secret:aa-cis/dev/admin-secret-gudNmP"
secret_jwt_arn    = "arn:aws:secretsmanager:us-west-1:005097885195:secret:aa-cis/dev/jwt-secret-KOjq6l"

# Lambda plaintext runtime config — placeholders, enter real values by hand
# (do NOT copy account-1 values across).
database_url        = "postgresql://REPLACE_ME:REPLACE_ME@REPLACE_ME:5432/aa_cis_dev?sslmode=require"
dataforseo_login    = "REPLACE_ME"
dataforseo_password = "REPLACE_ME"

# "aa-cis/dev/api-keys" (APIFY_API_TOKEN placeholder, created by hand, never Terraform-managed):
# AA-878 (S243) found no reader on main of any repo (api/main.py no longer reads it); it is an
# orphan, deleted by hand with a 30-day recovery window after a DRY RUN (AA-878 step M2).

# AA-Booking (S235): immutable GitHub repo id — pins the aa-booking-dev-app-deploy OIDC trust to this repo.
booking_github_repo_id = "1418188499"

# AA-Partner (S248, AA-933): immutable GitHub repo id — pins the aa-crm-dev-app-deploy OIDC trust to this repo.
crm_github_repo_id = "1430388300"

# AA-1192 (S298): the commercial site repo AA-Website; turns on the aa-website-dev-deploy OIDC role.
website_github_repo_id = "1476204368"

# AA-1192 (S298, tech lead 29/11/2026): site v2 on a sub-domain of the Dev domain (noindex kept). The name is in the
# lumiguides.it.com zone, so the certificate, its validation record and the alias A / AAAA records are all made here.
website_domain = "partners.lumiguides.it.com"

# AA-939 (S249): the CRM web signs in with the partner pool (partner-web client, MFA required). The e2e users exist on
# the partner pool and are members of the synthetic agencies; after the apply: crm_dev_identity.py web-secret --pool
# partner --apply, then deploy the web.
crm_partner_signin_enabled = true

# AA-938 (S249): the F3 scrub guardrail (detect only) and its grants (crm_scrub.tf). The apply-role statements
# CrmBedrockGuardrail* were applied locally with MFA first (bootstrap). ~$0.75/month.
crm_scrub_guardrail_enabled = true

# AA-1027 F4 (S266): the CRM AI gateway on Amazon Nova Lite (acc2) with the task role (crm_llm.tf). Applied after
# AA-Partner crm-042 (the draft route). Each agency still needs ai_assist + AI on; < $0.05/month on Dev.
crm_llm_bedrock_enabled = true
# AA-1138 (S285): the CRM draft stage runs Claude Haiku 5.5 on acc1 first (AA-Partner crm-078); needs the acc1 trust.
crm_llm_acc1_enabled = true
# AA-1280 (S306): TripPlanner's chat and narration answer from acc1 when acc3 refuses; needs the acc1 trust first.
tripplanner_llm_acc1_enabled = true

# AA-811 (S238): AA-Booking sends the staff "new inquiry" e-mail (SES, ses.tf) to this inbox on Dev.
booking_staff_notify_email = "nghieppham@adventure.asia"

# AA-871 (S247): map booking/dev/sentry-dsn into the Booking task (SENTRY_DSN + SENTRY_REQUIRED=true).
# Only after the secret holds the DSN of Sentry project aa-booking-api (ECS cannot start a task on a
# secret with no value); the next AA-Booking deploy carries the new task-definition revision.
booking_sentry_enabled = true

# AA-1111 (S282): Sentry for the AA-Partner API + crm.job worker (crm_sentry_enabled: SENTRY_DSN from crm/dev/sentry-dsn
# + SENTRY_REQUIRED=true) and the AA-Partner web (crm_web_sentry_enabled: SENTRY_DSN from key sentry_dsn of
# crm/dev/web). Only after both values exist (Sentry projects aa-partner-api / aa-partner-web; tools/identity/README.md
# "Runbook: Sentry for the AA-Partner API and web"): ECS cannot start a task on a missing value or key. The next
# AA-Partner Deploy Dev / Deploy Web Dev carries the new revisions.
crm_sentry_enabled     = true
crm_web_sentry_enabled = true

# AA-828 (S238): CIS spend budget alert e-mails (job ops_alert_email, SES) go to this inbox on Dev.
cis_ops_alert_email = "nghieppham@adventure.asia"

# AA-1185 (S295 audit SA-38, S304): DMARC aggregate reports (rua) go to rua@dmarc.<zone>, received by SES into a
# private bucket (dmarc_reports.tf, kept dmarc_report_retention_days = 30 by default). The policy stays p=none until 2-4
# weeks of reports show every sender aligned. The earlier ops inbox on another domain is dropped: it needed an
# authorization record in a zone this Terraform does not control.

# AA-908 (S250): the shared Cognito web ACL with the rate rules on the WORKFORCE, EXTERNAL and PARTNER pools
# (about $9/month: $5 ACL + 4 rules; Nghiep's go in the S250 pre-approval).
identity_waf_enabled = true
# AA-908 S4/S5 (S250, option b) turned traveller native sign-up on for the TripPlanner BFF's passwordless SignUp.
# AA-1275 closed it: the BFF sign-in is retired (AA-1115), the EXTERNAL pool is admin-create only and its two
# traveller clients are gone (identity.tf), so this flag opens nothing. It stays true only so this change needs no
# bootstrap apply: false deletes the BFF sign-up proof key, which edits two bootstrap policies (cicd_split.tf
# local.tf_plan_secret_arns). The clean-up is false + a local admin apply + a TripPlanner Deploy Web Dev
# (implementation note AA-1275, "Follow-up").
identity_external_native_signup_enabled = true

# AA-945 (S252): Google OAuth client stored in crm/dev/mail-oauth; map it into the CRM task as MAIL_OAUTH.
crm_mail_oauth_enabled = true

# AA-979 P2b: portal.lumiguides.it.com points at the crm_agency CloudFront distribution since the S253 cutover; the
# switch crm_agency_live and the Vercel rollback target were removed at the clean-up (runbook 4.5, S256).

# AA-911 (staff_web_edge.tf): the 60 s switch window on aa-cis. and booking. is closed since the Vercel retirement
# (root runbook staff-web-ecs-cutover.md section 4 step 4): TTLs back to 1800 s / 300 s. The cut-over switch
# staff_web_dns_on_ecs and the apex switch staff_web_apex_on_alb were removed with their Vercel targets (both hosts and
# the apex point at the shared ALB, staff_web_edge.tf / dns.tf).
staff_web_dns_switch_window = false

# AA-1038 R5 (S272): tripplanner.<zone> points at the CloudFront distribution (ECS) since the cut-over of 08/11/2026.
# The switch tripplanner_web_dns_on_cloudfront and its Vercel target were removed at the Vercel retirement (root
# runbook tripplanner-web-ecs-cutover.md section 4 step 3): the record always names the distribution. The 60 s window
# is closed: TTL back to 300 s.
tripplanner_web_dns_switch_window = false

# AA-1004 (S273): the organization admin role OrganizationAccountAccessRole (org_access.tf), trusting only the
# management account's aa-org-member-access role, ahead of the move into the AA organization on 01/12/2026. Its two
# IDs come from TF_VAR_org_management_account_id / TF_VAR_org_management_org_id (repo secrets in CI, the aa-mgmt
# profile locally), never from this file. Set org_access_adopt_existing_role = true only if the management README
# section 6 step 0 check finds a role with that name already in this account.
# Stays false until the tech lead's local targeted apply (management README section 6 step 2, run with
# -var org_access_role_enabled=true) has created the role; a one-line PR flips it to true right after. True before
# that apply would make every CI apply of this root fail on the role it may not write.
org_access_role_enabled        = false
org_access_adopt_existing_role = false

# AA-1060 (test_wp_edge.tf, modules/environment test_wp.tf): the WordPress test site sidecar on the Booking admin task.
# Step 1: container in the task definition, target group, ALB rules, DNS record, security group port.
# Step 2 (after a Booking admin deploy has put a revision with the container on the service): the service registers
# it in the target group.
# AA-1185 (S295 security audit, tech lead decision Q10): OFF outside an E2E test window. A window turns step 1 on,
# deploys the Booking admin, turns step 2 on, and both go back to false when the checks are done (runbook: Infra
# docs/runbooks/test-wp-window.md). Off, no WordPress image runs, so the nightly Image Scan has nothing to report on it.
# While a window is open, one dated "# Test window: opened <date>, closes by <date>" line sits right above the switches
# (tools/terraform/tests/test_aa1060_test_wp.py: at most 2 days, every .trivyignore entry expires by the close date);
# the closing PR removes that line with both switches.
test_wp_enabled          = false
test_wp_service_attached = false

# AA-1173 follow-up (S307, ecs_readonly_rootfs.tf): read-only root filesystem per ECS workload (Prowler
# ecs_task_definitions_containers_readonly_access). Stage 1 was the Booking api canary (tmpfs /tmp + ECS Exec volumes,
# checked live: deploy, health, ECS exec, logs). Stage 2 (S308) turns on the others one app per PR, in this order:
# CIS api + worker, CRM api + web, CIS admin, Booking admin, TripPlanner web, DB Migrate (last: its next run uses the
# new revision at once). Each other switch reaches its task at the next deploy of its app. A key set back to false
# (and an apply) is the rollback; the next deploy of that app copies the writable revision.
# S309: DB Migrate on, the last workload: every main container of the cluster now runs read-only (the WordPress test
# sidecar stays writable by design). Its rollback is the same line set to false + an apply; the next DB Migrate /
# Schema Dump / probe run then copies the writable revision.
ecs_readonly_root_filesystem = {
  booking_api     = true
  cis_api         = true
  cis_worker      = true
  crm_api         = true
  crm_web         = true
  cis_admin       = true
  booking_admin   = true
  tripplanner_web = true
  db_migrate      = true
}

# AA-1092 (S278 audit M24, pre-PII): the shared REGIONAL web ACL (modules/waf) on the CIS and Booking REST API stages,
# where WAF sees the real client IP: per-IP RateLimit1000 for api-cis / api-booking (NAT egress scoped out), the API
# hosts scoped out of GeoBlock. No new ACL and no new rule (no fixed fee): about 0.60 USD per million requests
# inspected (Dev: well under 1 million a month, estimate < 0.60 USD/month). The IP set is free.
waf_protect_rest_api_stages = true

# AA-1165 (S286 decision D10, about 1 USD/month: one WAF rule, no new ACL): CloudFrontViewerRateLimit BLOCKS with a 429
# past crm_edge_rate_limit (variable default). The COUNT window ran first (docs/waf-count-review.md); to observe again,
# set crm_edge_rate_count_only = true here.

# AA-1112 (S284, tech lead approved 18/11/2026): the CRM job-row retention may run live on Dev; the admin switch
# crm.retention.job_dry_run (maker-checker, Settings page) still has to be turned off as well.
crm_job_retention_dry_run = "false"

# AA-1117 (S309, go-live gate GL-20; tech lead decision sec-Q12 of S295): the Terraform floors of the CRM hard deletes
# and the audit retention are off on Dev, so the admin switches crm.retention.lifecycle_dry_run and
# crm.retention.audit_dry_run (maker-checker, Settings page, default on = counts only) are the one gate left; a live
# run of either kind still stops at 2x the previous run's count (DM-7.2, AA-Partner crm-099 settings).
crm_lifecycle_dry_run       = "false"
crm_audit_retention_dry_run = "false"

# AA-873 G7 (S309, tech lead approved 09/12/2026): GuardDuty on now on Dev (~15-20 USD/month, quote in
# security_guardduty.tf) to measure cost and detection before prod. Read get-usage-statistics after 7 days.
guardduty_enabled = true

# AA-1269 (S309 decision D7, option A, tech lead approved 09/12/2026, about 1-2 USD/month, quote in rds_backup_dr.tf):
# weekly AWS Backup copy of aa-cis-dev-db to us-west-2, copies kept 14 days. Needs the bootstrap apply of
# aws_iam_policy.tf_apply_crm (cicd_crm.tf, BackupDr* grants) before the CI apply.
rds_backup_dr_enabled = true
# Keeps the AWS Backup role and the vaults when the line above is turned off, so the expiring copies are still deleted
# (two-step turn-off in the rds_backup_dr.tf header). Set false only once both vaults hold no recovery point.
rds_backup_dr_keep_role = true

# AA-842 (S309 pilot, tech lead decision G11): the CIS span log group (/ecs/aa-cis-dev/llm-spans, 30 days) and the CIS
# task role's grant to send AI gateway spans to the X-Ray OTLP endpoint into it (llm_tracing.tf). The app traces only
# while its admin setting cis.llm.tracing_enabled is on (off by default). The IAM part is a local admin apply (no
# iam:CreatePolicy on the CI apply role): targeted apply right after merge, before any CI apply. Estimate < 2 USD/month.
cis_llm_tracing_enabled = true

# GL-28 S325: erase apply window for the synthetic end-to-end Dev drill (one synthetic traveller of the E2E agency),
# together with local.erasure_drill in main.tf. Closed again by the next PR right after the applies and the verification.
booking_tenant_erase_apply_enabled          = "true"
tripplanner_jobs_tenant_erase_apply_enabled = "true"
