# =============================================================================
# AA-933 (CRM-05) — AA-Partner (partner CRM) API runtime on Dev: image repo, ECS service, deploy role.
#
# Repo AdventureAsia365-Ecosys/AA-Partner (public), root ADR 0010 decisions 1-3, design v3 §6.3 card CRM-05. Same
# self-contained pattern as booking.tf: every resource uses the CRM naming contract of cicd_crm.tf (aa-crm-<env>-*,
# tag App = "crm"), lives in this file (plus the security group in app_security_groups.tf and the job alarms in
# observability_ecosys.tf) and only READS module outputs. No VPC / subnet / RDS / cluster / ALB / NLB is created.
#
# AA-1004 slice 2 (S266): this file and the other CRM files now live in modules/environment (one moved block per
# resource in accounts/aa365/environment.tf). Root objects arrive as module inputs (crm_inputs.tf, variables.tf); the
# listener rule below stays in accounts/aa365/alb_rules.tf with the shared listener's order, and the edge files
# (crm_*edge.tf) stay in the root. File names below without a path are in this module or in accounts/aa365.
#
#   Resources:
#     - ECR repo aa-crm-dev-api (IMMUTABLE, one tag per git SHA, scan on push, keep last 10)
#     - log group /ecs/aa-crm-dev (30 days, AA-872)
#     - secret shell crm/dev/sentry-dsn (no value; the DSN secret crm/dev/database-url is crm_data.tf, AA-932)
#     - execution role aa-crm-dev-ecs-execution-role: pull this repo, write this log group, read the two secrets
#       and (AA-978) the CRM's M2M client credentials aa-crm/dev/m2m-booking-client (identity_m2m.tf)
#     - task role aa-crm-dev-ecs-task-role (the name the AA-932 KMS key policies already trust): ECS Exec channel,
#       exec session logs, sns:Publish on the alerts topic (S263, was PutMetricData into AA/Jobs/Crm), and (AA-934, CRM-06 KeyProvider) GenerateDataKey /
#       Decrypt / Encrypt on the CRM data key with exactly the context {tenant_id, purpose} the key policy allows.
#       No S3 or SES grant yet: the cards that use them add them (CRM-12 audit, CRM-17 mail).
#     - task definition aa-crm-dev-api (Fargate ARM64, 0.25 vCPU / 0.5 GB, placeholder tag `bootstrap`)
#     - ALB target group aa-crm-dev-api-tg (health /crm/health) + ONE listener rule on the HTTP listener:
#       Host = the partner host AND X-AA-Origin = the CloudFront secret AND path /crm or /crm/*  (alb_rules.tf crm_api,
#       above crm_partner_default, so /crm/* reaches the API and every other path of the host gets the fixed 404 JSON
#       of crm_edge.tf until the CRM web (AA-935) takes the host's default)
#     - ECS service aa-crm-dev-api on aa-cis-dev-cluster, desired_count 0 at create
#     - GitHub OIDC deploy role aa-crm-dev-app-deploy, trusted only by AA-Partner (immutable subject with the repo id)
#     - alarms: target group no healthy / unhealthy target, CPU (job backlog alarms: observability_ecosys.tf)
#
# Routing: viewer -> CloudFront partner-dev. -> VPC origin -> internal NLB -> ALB :80 (crm_edge.tf). The API is
# reachable ONLY through CloudFront: the rule needs the secret origin header, and the API Gateway path (no header) has
# no /crm rule, so /crm/* from API Gateway falls to the CIS default action, which has no /crm route (404). Every route
# except /crm/health* and the deploy gate authenticates in the app (route classes, ADR 0006b decision 6).
#
# Order of applies: AA-931 (cicd_crm.tf grants, edge) and AA-932 (crm_data.tf: DSN secret, keys) first. This file
# reads aws_secretsmanager_secret.crm_db and local.crm_task_role_name from crm_data.tf. The apply role already has every
# verb needed (cicd_crm.tf CrmEcrRepoManage; IAMRoleManage on aa-*-<env>-* roles; ELB / ECS / logs / EC2 SG grants
# used by booking.tf and crm_edge.tf), so no bootstrap MFA apply is needed.
#
# Cost (us-west-1, est., D-19): $0 at desired 0 (ECR storage < 1 GB of images ~ $0.05/month, log group cents,
# Sentry secret shell $0.40/month, 3 alarms here + 3 job alarms x $0.10 = $0.60/month). At desired 1: Fargate ARM64
# 0.25 vCPU / 0.5 GB ~ $7.2/month on demand (the first task runs on FARGATE, like Booking); CloudFront / NLB / ALB
# traffic at Dev volume < $0.10/month. Total ~ $1/month idle, ~ $8.3/month with one task around the clock.
# =============================================================================

variable "crm_github_repo_id" {
  description = "AA-933: numeric GitHub repository id of AdventureAsia365-Ecosys/AA-Partner (`gh api repos/AdventureAsia365-Ecosys/AA-Partner --jq .id`). Set: the deploy role trusts only the immutable OIDC subject with this exact id. Empty: any id with the exact repo name (fail open to the name only — keep it set)."
  type        = string
  default     = ""

  validation {
    condition     = var.crm_github_repo_id == "" || can(regex("^[0-9]+$", var.crm_github_repo_id))
    error_message = "crm_github_repo_id must be empty or a numeric GitHub repository id."
  }
}

variable "crm_cis_api_url" {
  description = "AA-978: CIS_API_URL of the AA-Partner task, the base URL the CRM worker pulls the CIS membership feed from (contract tenant.membership.v1, <this>/tenant/membership/v1). The public CIS REST API custom domain (route /tenant/membership/{membership_proxy+}, modules/api_gateway); no trailing slash."
  type        = string
  default     = "https://api-cis.lumiguides.it.com"

  validation {
    condition     = can(regex("^https://[a-z0-9.-]+$", var.crm_cis_api_url))
    error_message = "crm_cis_api_url must be an https origin without a path or trailing slash."
  }
}

variable "crm_booking_api_url" {
  description = "AA-947: BOOKING_API_URL of the AA-Partner task, the Booking API origin the CRM calls booking.b2b.v1 on (<this>/booking/b2b/v1: quotes, holds, confirms, the /events feed) with the same M2M_CLIENT (scopes booking.b2b/*, identity_m2m.tf). The public Booking REST API custom domain (custom_domains.tf); no path, no trailing slash. Empty: AA requests stay pending in the CRM."
  type        = string
  default     = "https://api-booking.lumiguides.it.com"

  validation {
    condition     = var.crm_booking_api_url == "" || can(regex("^https://[a-z0-9.-]+$", var.crm_booking_api_url))
    error_message = "crm_booking_api_url must be empty or an https origin without a path or trailing slash."
  }
}

variable "crm_booking_admin_url" {
  description = "AA-956 (CRM-26, design v3 Fix B3): BOOKING_ADMIN_URL of the AA-Partner task, the origin of the AA-Booking staff admin (ECS service aa-booking-<env>-admin since AA-911; the Vercel project aa-booking-admin was retired in S272). The S-02 ops release links AA ops to <this>/b2b-desk (tab Departures & incidents) to flag an incident on a departure; the CRM never flags one itself. No path, no trailing slash. Empty: S-02 shows the departure ids without the link."
  type        = string
  default     = "https://booking.lumiguides.it.com"

  validation {
    condition     = var.crm_booking_admin_url == "" || can(regex("^https://[a-z0-9.-]+$", var.crm_booking_admin_url))
    error_message = "crm_booking_admin_url must be empty or an https origin without a path or trailing slash."
  }
}

variable "crm_api_execute_command_enabled" {
  description = "AA-1440: ECS Exec into aa-crm-dev-api (service flag + the task role's SSM channel and session-log grants). Off by default: an exec session runs with the CRM task role (every agency's envelope keys, mailboxes). Break-glass only, by the tech lead with -var on one targeted apply, then off again (root docs/ops/runbooks/crm-exec-break-glass.md). Read-only checks use the one-off read task instead."
  type        = bool
  default     = false
}

variable "crm_sentry_enabled" {
  description = "AA-933: map secret crm/<env>/sentry-dsn into the AA-Partner task (SENTRY_DSN) and set SENTRY_REQUIRED=true. Turn on only AFTER the secret has a value (Sentry project aa-partner-api): a task whose secret has no value fails to start."
  type        = bool
  default     = false
}

locals {
  crm_service   = "${local.crm_name_prefix}-api"
  crm_container = "api"
  crm_port      = 8000

  crm_app_tags = merge(local.crm_tags, { Component = "api", Issue = "AA-933" })

  crm_cluster_arn      = var.ecs_cluster_arn
  crm_service_arn      = "arn:aws:ecs:${var.aws_region}:${var.account_id}:service/${var.ecs_cluster_name}/${local.crm_service}"
  crm_task_def_pattern = "arn:aws:ecs:${var.aws_region}:${var.account_id}:task-definition/${local.crm_service}:*"

  # GitHub OIDC subjects (same model as booking.tf): AA-Partner turns on GitHub's immutable subject at repo level
  #   repo:AdventureAsia365-Ecosys@276539096/AA-Partner@<repo_id>:<context>
  # Context: ONLY environment:dev. Every deploy-dev.yml job runs with `environment: dev`, so no ref subject is needed;
  # trusting ref:refs/heads/main as well (as booking.tf does) would let any future job on main with id-token: write
  # but no environment assume this role past the environment's protection rules (AA-933 review round). The
  # AA-Partner `dev` environment must exist with a deployment-branch policy of main only BEFORE this role is applied:
  # otherwise a branch job naming `environment: dev` auto-creates an unprotected environment with this subject.
  # AA-1022 (S263): the trust also checks the `ref` claim (main), so a branch job is refused even if the environment's
  # branch policy changes. Jobs on this role today, all `environment: dev` on main: deploy-dev.yml, deploy-web-dev.yml
  # and post-deploy-verify.yml (called by them or dispatched; deploy-portal-dev.yml went with the studio, AA-1036).
  # AA-1004 slice 2: the context is the module's environment name (accounts/aa365 passes var.environment = dev).
  crm_oidc_contexts = ["environment:${var.environment}"]
  crm_oidc_repo_id  = var.crm_github_repo_id != "" ? var.crm_github_repo_id : "*"
  crm_oidc_subjects = concat(
    [for c in local.crm_oidc_contexts : "repo:AdventureAsia365-Ecosys@276539096/AA-Partner@${local.crm_oidc_repo_id}:${c}"],
    var.crm_github_repo_id != "" ? [] : [for c in local.crm_oidc_contexts : "repo:AdventureAsia365-Ecosys/AA-Partner:${c}"],
  )

  # Identity values of the route classes (AA-Partner api/app/settings.py; ADR 0006b decision 6). Public values
  # (issuer URLs, client ids, pool id), never secrets. The repo is public, so they live only here (DM-6.10). AA-939:
  # the PARTNER pool and its partner-web client (identity_partner.tf) and the crm-staff WORKFORCE client (identity.tf)
  # are wired. AA-979 P2b runbook 4.4: the Dev EXTERNAL cis-portal bridge onto /crm/v1 is removed (AA-Partner no longer
  # reads COGNITO_EXTERNAL_ISSUER / COGNITO_CIS_PORTAL_CLIENT_ID; the CRM web signs in with the partner pool since
  # crm_partner_signin_enabled), so the two values are no longer passed.
  # AA-939 also passes the team values (app.members): the partner pool id for the invitation claim and member sign-out
  # (IAM allow-list in identity_partner.tf), the partner host origin (join links), and AA system mail (ses.tf sender +
  # transactional configuration set, IAM ses_send attached to the task role in identity_partner.tf).
  crm_identity_env = [
    { name = "COGNITO_WORKFORCE_ISSUER", value = "https://${var.cognito_workforce_pool_endpoint}" },
    { name = "COGNITO_CIS_ADMIN_CLIENT_ID", value = var.cognito_workforce_cis_admin_client_id },
    { name = "COGNITO_BREAKGLASS_CLIENT_ID", value = var.cognito_workforce_breakglass_client_id },
    { name = "COGNITO_CRM_STAFF_CLIENT_ID", value = var.cognito_workforce_crm_staff_client_id },
    # AA-1389 (root ADR 0025 decision 6): the Booking staff client, accepted by the CRM route class `workqueue` only
    # (GET /crm/workqueue/v1/counts, the Booking Today relay); every other class answers it 403 wrong_audience.
    { name = "COGNITO_BOOKING_STAFF_CLIENT_ID", value = var.cognito_workforce_booking_staff_client_id },
    { name = "COGNITO_PARTNER_ISSUER", value = var.cognito_partner_issuer },
    { name = "COGNITO_PARTNER_WEB_CLIENT_ID", value = var.cognito_partner_web_client_id },
    { name = "COGNITO_PARTNER_POOL_ID", value = var.cognito_partner_pool_id },
    # AA-979 clean-up: join links on the agency host (portal.); the old partner host answers 301 there except /crm/*.
    { name = "PARTNER_WEB_ORIGIN", value = "https://${var.crm_agency_host}" },
    { name = "SES_FROM_ADDRESS", value = var.ses_from_address },
    { name = "SES_CONFIGURATION_SET", value = var.ses_configuration_set_name },
  ]
}

# -----------------------------------------------------------------------------
# ECR. Immutable tags: the AA-Partner deploy pushes one tag per git SHA (as Booking, ADR 0004 decision 4).
# -----------------------------------------------------------------------------
resource "aws_ecr_repository" "crm_api" {
  name                 = local.crm_service
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = local.crm_app_tags

  # CreateRepository: cicd_crm.tf CrmEcrRepoManage (aa-crm-<env>-*).
  depends_on = [var.iam_propagation_gate]
}

resource "aws_ecr_lifecycle_policy" "crm_api" {
  repository = aws_ecr_repository.crm_api.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep last 10 images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 10
      }
      action = { type = "expire" }
    }]
  })
}

# -----------------------------------------------------------------------------
# Logs + Sentry DSN secret shell (same rule as booking_sentry_dsn: no secret_version, Terraform never holds the DSN;
# the CIS task role is denied crm/* by modules/ecs, AA-932).
# -----------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "crm_api" {
  name              = "/ecs/${local.crm_name_prefix}"
  retention_in_days = 30 # AA-872 (S241 D-09): app logs 30 days
  tags              = local.crm_app_tags
}

resource "aws_secretsmanager_secret" "crm_sentry_dsn" {
  name                    = "crm/${var.environment}/sentry-dsn"
  description             = "AA-Partner Sentry DSN (project aa-partner-api), SENTRY_DSN of the api + crm.job worker. Value set out-of-band."
  recovery_window_in_days = var.environment == "dev" ? 0 : 30
  tags                    = merge(local.crm_app_tags, { DataClassification = "restricted" })
}

# -----------------------------------------------------------------------------
# Execution role (ECS agent): pull this repo's image, write this log group, read the two CRM secrets only.
# AmazonECSTaskExecutionRolePolicy is NOT attached (ECR pull on every repo, logs on every group).
# -----------------------------------------------------------------------------
resource "aws_iam_role" "crm_ecs_execution" {
  name                 = "${local.crm_name_prefix}-ecs-execution-role"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy   = data.aws_iam_policy_document.booking_ecs_tasks_assume.json # ecs-tasks, this account only
  tags                 = local.crm_app_tags

  depends_on = [var.iam_propagation_gate]
}

resource "aws_iam_role_policy" "crm_ecs_execution" {
  name = "${local.crm_name_prefix}-ecs-execution"
  role = aws_iam_role.crm_ecs_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "EcrAuth" # GetAuthorizationToken has no resource-level scoping
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken"]
        Resource = "*"
      },
      {
        Sid      = "EcrPullCrmRepo"
        Effect   = "Allow"
        Action   = ["ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage"]
        Resource = aws_ecr_repository.crm_api.arn
      },
      {
        Sid      = "WriteCrmLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.crm_api.arn}:log-stream:*"
      },
      {
        # crm_data.tf (AA-932) names this role as the DSN secret's only runtime reader. AA-978: + the CRM's M2M client
        # credentials (identity_m2m.tf), injected as M2M_CLIENT; exactly that one secret, no aa-crm/* wildcard.
        Sid    = "ReadCrmSecrets"
        Effect = "Allow"
        Action = ["secretsmanager:GetSecretValue"]
        Resource = [
          aws_secretsmanager_secret.crm_db.arn,
          aws_secretsmanager_secret.crm_sentry_dsn.arn,
          var.m2m_crm_client_secret_arn,
          # AA-945: the agencies' send-as OAuth clients (crm_mail.tf), mapped only with crm_mail_oauth_enabled.
          aws_secretsmanager_secret.crm_mail_oauth.arn,
        ]
      },
    ]
  })
}

# -----------------------------------------------------------------------------
# Task role (the app process). The name is fixed by crm_data.tf (local.crm_task_role_name): the AA-932 key policies
# already allow crypto use to exactly this role ARN (aws:PrincipalArn), so creating it changes no key policy.
# -----------------------------------------------------------------------------
resource "aws_iam_role" "crm_ecs_task" {
  name                 = local.crm_task_role_name
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy   = data.aws_iam_policy_document.booking_ecs_tasks_assume.json
  tags                 = local.crm_app_tags

  depends_on = [var.iam_propagation_gate]
}

# AA-1440: the task role statements ECS Exec needs (SSM channel, session logs). Granted only while the service's exec
# switch is on (var.crm_api_execute_command_enabled / var.crm_web_execute_command_enabled; break-glass runbook in the
# root repo docs/ops/runbooks/crm-exec-break-glass.md). ssmmessages has no resource-level scoping.
locals {
  crm_exec_statements = [
    {
      # ECS Exec (enable_execute_command; SSM only, never SSH). ssmmessages has no resource-level scoping.
      Sid    = "EcsExecSsmChannel"
      Effect = "Allow"
      Action = [
        "ssmmessages:CreateControlChannel",
        "ssmmessages:CreateDataChannel",
        "ssmmessages:OpenControlChannel",
        "ssmmessages:OpenDataChannel",
      ]
      Resource = "*"
    },
    {
      # S241 D-07: ECS Exec session logs go to the cluster's one group (modules/ecs). DescribeLogGroups takes no ARN.
      Sid      = "EcsExecSessionLogDescribeGroups"
      Effect   = "Allow"
      Action   = ["logs:DescribeLogGroups"]
      Resource = "*"
    },
    {
      Sid      = "EcsExecSessionLogWrite"
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:DescribeLogStreams", "logs:PutLogEvents"]
      Resource = "${var.ecs_exec_session_log_group_arn}:*"
    },
  ]
}

resource "aws_iam_role_policy" "crm_ecs_task" {
  name = "${local.crm_name_prefix}-ecs-task"
  role = aws_iam_role.crm_ecs_task.id

  policy = jsonencode({
    Version = "2012-10-17"
    # AA-1440: the ECS Exec statements exist only while var.crm_api_execute_command_enabled is on (break-glass).
    Statement = concat(var.crm_api_execute_command_enabled ? local.crm_exec_statements : [], [
      {
        # S263 alert diet (AA-1025): the in-app checks of the job sampler (AA-Partner api/app/observability/
        # ops_alerts.py: job queue, audit export, break-glass, membership feed, ops release, bulk reveal) publish to
        # the alerts topic, the one the removed CloudWatch alarms used. Replaces the AA-751 PutMetricData grant.
        Sid      = "PublishOpsAlerts"
        Effect   = "Allow"
        Action   = "sns:Publish"
        Resource = var.alerts_topic_arn
      },
      {
        # AA-934 (CRM-06, design v3 §4.1): the KeyProvider's envelope keys. One DEK per agency per purpose, generated
        # and unwrapped under the encryption context {tenant_id, purpose}; Encrypt re-wraps a DEK (rewrap, the BYOK
        # path). Same conditions as the key policy's CrmRuntimeEnvelopeKeys (crm_data.tf): both must allow, because
        # that statement delegates to the account (IAM). No ReEncrypt: the app rewraps by Decrypt + Encrypt.
        Sid      = "CrmDataKeyEnvelope"
        Effect   = "Allow"
        Action   = ["kms:GenerateDataKey", "kms:Decrypt", "kms:Encrypt"]
        Resource = aws_kms_key.crm_data.arn
        Condition = {
          "ForAllValues:StringEquals" = { "kms:EncryptionContextKeys" = ["tenant_id", "purpose"] }
          "Null"                      = { "kms:EncryptionContext:tenant_id" = "false" }
          "StringEquals"              = { "kms:EncryptionContext:purpose" = local.crm_dek_purposes }
        }
      },
      {
        # AA-955 (CRM-25, design v3 §4.1 / §5.7): the platform seal on signed envelopes (AA-Partner api/app/esign/seal.py):
        # RSASSA-PSS SHA-256 over the envelope's SHA-256 (MessageType DIGEST) with the asymmetric seal key, and the
        # check of a stored seal. The key policy's CrmRuntimeSign statement (crm_data.tf) delegates to IAM, so both must
        # allow. Only that algorithm and digest messages: the key signs nothing else.
        Sid      = "CrmSealSignVerify"
        Effect   = "Allow"
        Action   = ["kms:Sign", "kms:Verify"]
        Resource = aws_kms_key.crm_seal.arn
        Condition = {
          "StringEquals" = { "kms:SigningAlgorithm" = "RSASSA_PSS_SHA_256", "kms:MessageType" = "DIGEST" }
        }
      },
      {
        # AA-955: the seal key's public key and description (an offline verify of a seal; the seal records the key ARN).
        Sid      = "CrmSealPublicKey"
        Effect   = "Allow"
        Action   = ["kms:GetPublicKey", "kms:DescribeKey"]
        Resource = aws_kms_key.crm_seal.arn
      },
      {
        # AA-937 (CRM-09, design v3 §4.1 Fix A7): agency documents. The app seals every object with the agency's docs
        # DEK before the PUT (AA-Partner api/app/documents), so the bucket only ever holds ciphertext; keys are
        # tenants/<tenant>/documents/<document>. Objects under that prefix only: no List, no bucket-level action, no
        # version or retention action. Delete is the trash purge and the erasures (CRM-14, AA-942). AA-942 adds the
        # agency offboarding export: exports/tenants/<tenant>/<request>.jsonl.enc, sealed with the agency's export
        # DEK before the PUT, removed by the erase and by the bucket rule exports-7d (crm_storage.tf).
        Sid    = "CrmDocumentsObjects"
        Effect = "Allow"
        Action = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"]
        Resource = [
          "${aws_s3_bucket.crm["documents"].arn}/tenants/*/documents/*",
          "${aws_s3_bucket.crm["documents"].arn}/exports/tenants/*",
        ]
      },
      {
        # The bucket's default SSE-KMS (data key, second layer, crm_storage.tf): through S3 only and bound to the
        # documents bucket (the key policy's CrmRuntimeS3Objects statement allows the same for this role). Bucket Keys
        # put the bucket ARN in the encryption context.
        Sid      = "CrmDocumentsSseKms"
        Effect   = "Allow"
        Action   = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource = aws_kms_key.crm_data.arn
        Condition = {
          "StringEquals" = { "kms:ViaService" = local.crm_s3_via_service }
          "ArnLike" = {
            "kms:EncryptionContext:aws:s3:arn" = [
              aws_s3_bucket.crm["documents"].arn,
              "${aws_s3_bucket.crm["documents"].arn}/*",
            ]
          }
        }
      },
    ])
  })
}

# -----------------------------------------------------------------------------
# Task definition. The tag `bootstrap` is never pushed: the service starts at desired_count 0 and the AA-Partner
# deploy registers a revision copied from the family's LATEST revision with only the image swapped
# (.github/workflows/deploy-dev.yml). ignore_changes on the service keeps Terraform from reverting it; a change here
# reaches the task on the next deploy.
#
# Env names read by the app (api/app/settings.py): DATABASE_URL (secret, role crm_app), DB_SSL, ENVIRONMENT,
# WORKER_ENABLED, JOB_RETENTION_DRY_RUN (DM-7.2: counts only until a human turns it off; var.crm_job_retention_dry_run, S284),
# RATE_LIMIT_XFF_HOPS (2 = CloudFront viewer address appended, then the NLB's; verify on the first live request),
# SENTRY_DSN / SENTRY_REQUIRED (only with var.crm_sentry_enabled), the identity values (local.crm_identity_env),
# the F3 scrub guardrail (AA-938, local.crm_scrub_env of crm_scrub.tf: SCRUB_GUARDRAIL_ID / _VERSION / _REGION, only
# when crm_scrub_guardrail_enabled), the AI gateway model (AA-1027 F4, local.crm_llm_env of crm_llm.tf: CRM_LLM_PROVIDER /
# _MODEL_ID / _USD_PER_MTOK_IN / _OUT / _REGION, only when crm_llm_bedrock_enabled; AA-1138 local.crm_llm_acc1_env of
# crm_llm_acc1.tf: CRM_LLM_ACC1_ROLE_ARN / _EXTERNAL_ID, only when crm_llm_acc1_enabled), and the key provider (AA-934): KEY_PROVIDER=kms and KMS_DATA_KEY_ID = the alias of the CRM data key (an alias, not the
# key ARN, so the public app repo never needs the account id; the app stores the ARN KMS returns per wrapped DEK);
# DOCUMENTS_BUCKET (AA-937): the documents bucket name (task role grant CrmDocumentsObjects above);
# AUDIT_BUCKET_COMPLIANCE / AUDIT_BUCKET_GOVERNANCE / AUDIT_RETENTION_DRY_RUN (AA-940): the two audit tiers and the
# retention dry run (var.crm_audit_retention_dry_run, AA-1117); LIFECYCLE_DRY_RUN (AA-942, var.crm_lifecycle_dry_run): every hard delete of agency data (daily crm_lifecycle run, erasure,
# offboarding erase) only counts while "true"; turning it off is an ops decision (DM-7.2), like JOB_RETENTION_DRY_RUN.
# PARTNER_ACCOUNT_CLEANUP_DRY_RUN (S263, AA-939 follow-up; root ADR 0006b amendment A1): the daily crm_partner_accounts
# clean-up and the one a test agency's delete queues delete never-signed-in partner-pool accounts nobody needs
# (identity_partner.tf AdminDeleteUser) only while "false"; the app's default is "true" (counts only). "false" on Dev
# is the tech lead's S263 decision ("clean up the e-mail accounts too"); it reaches the task on the next deploy.
# AA-978 (CRM-P1 membership feed): CIS_API_URL (var.crm_cis_api_url) and the secret M2M_CLIENT = the whole JSON of
# aa-crm/<env>/m2m-booking-client {client_id, client_secret, token_url, scopes} (identity_m2m.tf). The worker's
# crm_membership_pull asks for scope cis.tenant/read with it; while either is empty the job logs not_configured. The
# secret holds a value on Dev since AA-972 (a task whose valueFrom secret has no value fails to start).
# AA-1038 (R5 slice 3, root contract lead.submitted.v1): TRIPPLANNER_API_URL = the origin of the TripPlanner HTTP API
# (tripplanner.tf aws_apigatewayv2_api.tripplanner, its $default stage serves at the root, no path). The worker's
# crm_tp_lead_pull calls <this>/trip/m2m/v1/tenants/{agency}/leads with the same M2M_CLIENT and scope
# tripplanner.leads/deliver (identity_m2m.tf). The CRM refuses to start on a value that is not a lower-case https
# origin without a path, hence lower() and no trailing slash. Empty would mean not_configured (leads wait at TripPlanner).
# AA-1185 (S295 audit SA-55): the custom domain api-tripplanner.<zone> (accounts/aa365 custom_domains.tf, the same host
# the TripPlanner web calls), no longer the default execute-api endpoint, so that endpoint can be switched off later.
# AA-947 (CRM-19 B2B client): BOOKING_API_URL (var.crm_booking_api_url) with the same M2M_CLIENT (the CRM client holds
# every booking.b2b scope and cis.catalog/read already, identity_m2m.tf: no Cognito, IAM or secret change).
# AA-945 (CRM-17 mail, crm_mail.tf local.crm_mail_env / crm_mail_secrets): CRM_INGEST_BUCKET (the ingest bucket the
# forward-in rule writes raw/ to), CRM_INGEST_DOMAIN (crm-in.<zone>), MAIL_OAUTH_REDIRECT_BASE (the agency host since the
# AA-979 clean-up, where the web's OAuth callback /connect/mail/callback lives) and, only with var.crm_mail_oauth_enabled, the secret MAIL_OAUTH.
# AA-946 (CRM-18 traveller portal): PORTAL_OTP_DEV_ECHO = "true" on dev only: the portal's e-mail code is also returned
# in the API answer, because the synthetic Dev agencies have no mailbox to send it from (the Dev E2E signs in with it).
# The API refuses to start with it on outside dev / test / local.
# AA-955 (CRM-25 e-sign v1): KMS_SEAL_KEY_ID = the alias of the CRM seal key (an alias, like KMS_DATA_KEY_ID; the seal
# stores the key ARN KMS returns): every signed envelope is sealed with it (task role grant CrmSealSignVerify above).
# Without it the API seals with an HMAC dev stub on dev and refuses to sign on stg / prod.
# GIT_SHA and APP_VERSION are baked into the image.
# -----------------------------------------------------------------------------
resource "aws_ecs_task_definition" "crm_api" {
  family                   = local.crm_service
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.crm_ecs_execution.arn
  task_role_arn            = aws_iam_role.crm_ecs_task.arn

  # ADR 0010 decision 2: ARM64 (Graviton). The image is built natively on an arm64 runner.
  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "ARM64"
  }

  # AA-1173 (S307, ecs_readonly_rootfs.tf): the ECS Exec agent volumes while the read-only root switch is on.
  dynamic "volume" {
    for_each = local.readonly_root.crm_api ? toset(local.readonly_root_exec_volumes) : toset([])
    content {
      name = volume.value
    }
  }

  container_definitions = jsonencode([merge({
    name         = local.crm_container
    image        = "${aws_ecr_repository.crm_api.repository_url}:bootstrap"
    essential    = true
    portMappings = [{ containerPort = local.crm_port, protocol = "tcp" }]
    environment = concat([
      { name = "ENVIRONMENT", value = var.environment },
      { name = "DB_SSL", value = "require" },
      { name = "WORKER_ENABLED", value = "true" },
      { name = "JOB_RETENTION_DRY_RUN", value = var.crm_job_retention_dry_run },
      { name = "LIFECYCLE_DRY_RUN", value = var.crm_lifecycle_dry_run },
      # AA-1093 stage 2: the CRM step of the tenant erasure saga applies only while this is "true" (default "false").
      { name = "TENANT_ERASE_APPLY_ENABLED", value = var.crm_tenant_erase_apply_enabled },
      { name = "PARTNER_ACCOUNT_CLEANUP_DRY_RUN", value = "false" },
      { name = "RATE_LIMIT_XFF_HOPS", value = "2" },
      { name = "KEY_PROVIDER", value = "kms" },
      { name = "KMS_DATA_KEY_ID", value = aws_kms_alias.crm["data"].name },
      # AA-955: the platform seal of signed envelopes (CrmSealSignVerify).
      { name = "KMS_SEAL_KEY_ID", value = aws_kms_alias.crm["seal"].name },
      # AA-936: the public inquiry form (app.intake.public): pages on the client host may post. AA-1096 L4 / L6: the
      # rate limits are admin-editable CRM settings (crm-064: crm.rate.public_per_minute 60, crm.rate.intake_per_minute
      # 5, crm.rate.intake_form_per_hour 200 with a per-agency override). Their env vars were retired by AA-Partner
      # crm-070 (AA-1096 l5): the app no longer reads them.
      { name = "INTAKE_PAGE_ORIGINS", value = var.crm_intake_origin },
      { name = "DOCUMENTS_BUCKET", value = aws_s3_bucket.crm["documents"].bucket },
      # AA-940 (CRM-12): the hourly audit export to both Object Lock tiers (crm_storage.tf crm_ecs_task_audit_export);
      # the daily audit retention only reports partitions it would drop until a human turns the dry run off (DM-7.2).
      { name = "AUDIT_BUCKET_COMPLIANCE", value = aws_s3_bucket.crm["audit-c"].bucket },
      { name = "AUDIT_BUCKET_GOVERNANCE", value = aws_s3_bucket.crm["audit-g"].bucket },
      { name = "AUDIT_RETENTION_DRY_RUN", value = var.crm_audit_retention_dry_run },
      # AA-978: the CIS membership feed (crm_membership_pull); credentials in the secret M2M_CLIENT below.
      { name = "CIS_API_URL", value = var.crm_cis_api_url },
      # AA-947: booking.b2b.v1 (crm_booking_sync, the AA product look-up); the same M2M_CLIENT secret.
      { name = "BOOKING_API_URL", value = var.crm_booking_api_url },
      # AA-956: the Booking staff admin origin, the S-02 link to flag an incident on a departure (Fix B3).
      { name = "BOOKING_ADMIN_URL", value = var.crm_booking_admin_url },
      # AA-1038: the TripPlanner lead pull (crm_tp_lead_pull); the same M2M_CLIENT secret.
      { name = "TRIPPLANNER_API_URL", value = "https://api-tripplanner.${var.dns_zone_name}" },
      # AA-946: the portal code echo, Dev only (synthetic agencies, no mailbox); the API refuses it elsewhere.
      { name = "PORTAL_OTP_DEV_ECHO", value = var.environment == "dev" ? "true" : "false" },
      # S263 (AA-1025): the in-app ops checks publish their alerts here (task role PublishOpsAlerts).
      { name = "ALERTS_TOPIC_ARN", value = var.alerts_topic_arn },
      ], local.crm_identity_env, local.crm_scrub_env, local.crm_llm_env, local.crm_llm_acc1_env, local.crm_mail_env, var.crm_sentry_enabled ? [
      { name = "SENTRY_REQUIRED", value = "true" },
    ] : [])
    secrets = concat([
      { name = "DATABASE_URL", valueFrom = aws_secretsmanager_secret.crm_db.arn },
      { name = "M2M_CLIENT", valueFrom = var.m2m_crm_client_secret_arn }, # AA-978, identity_m2m.tf
      ], local.crm_mail_secrets, var.crm_sentry_enabled ? [
      { name = "SENTRY_DSN", valueFrom = aws_secretsmanager_secret.crm_sentry_dsn.arn },
    ] : [])
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.crm_api.name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = local.crm_container
      }
    }
    # Liveness only (no DB call). The image has no curl.
    healthCheck = {
      command     = ["CMD-SHELL", "python -c \"import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:${local.crm_port}/crm/health', timeout=4).status == 200 else 1)\""]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 30
    }
    stopTimeout = 30 # the worker releases its claimed job on SIGTERM
  }, local.readonly_root_crm_api...)])

  tags = local.crm_app_tags
}

# -----------------------------------------------------------------------------
# ALB target group. The CloudFront-path rule is accounts/aa365 alb_rules.tf crm_api (priority and order checked there by
# alb_rule_order.py); the service waits for it through var.crm_api_listener_rule_gate.
# -----------------------------------------------------------------------------
resource "aws_lb_target_group" "crm_api" {
  name                 = "${local.crm_service}-tg"
  port                 = local.crm_port
  protocol             = "HTTP"
  vpc_id               = var.vpc_id
  target_type          = "ip" # Fargate
  deregistration_delay = 30

  health_check {
    enabled             = true
    path                = "/crm/health"
    port                = "traffic-port"
    protocol            = "HTTP"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    timeout             = 5
    interval            = 30
    matcher             = "200"
  }

  tags = local.crm_app_tags
}

# -----------------------------------------------------------------------------
# ECS service. desired_count 0 at create: nothing runs until the crm_app DSN is set, crm-001 / crm-002 are applied and
# the first image is deployed; then `aws ecs update-service ... --desired-count 1` (a separate step). ignore_changes
# keeps Terraform from scaling it back or reverting the deployed revision.
# -----------------------------------------------------------------------------
resource "aws_ecs_service" "crm_api" {
  name            = local.crm_service
  cluster         = var.ecs_cluster_arn
  task_definition = aws_ecs_task_definition.crm_api.arn
  desired_count   = 0

  # Same as Booking: the first task on on-demand FARGATE (the worker holds job leases), any extra on Spot.
  capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
    base              = 1
  }
  capacity_provider_strategy {
    capacity_provider = "FARGATE_SPOT"
    weight            = 3
    base              = 0
  }

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  health_check_grace_period_seconds = var.crm_edge_on == 1 ? 60 : null

  network_configuration {
    subnets          = var.private_subnet_ids
    security_groups  = [var.crm_api_security_group_id] # ADR 0004b: own group, ALB -> 8000, admitted by RDS
    assign_public_ip = false
  }

  # Without the edge there is no rule in front of the target group, and ECS rejects a target group that is not
  # attached to a load balancer.
  dynamic "load_balancer" {
    for_each = var.crm_edge_on == 1 ? [1] : []
    content {
      target_group_arn = aws_lb_target_group.crm_api.arn
      container_name   = local.crm_container
      container_port   = local.crm_port
    }
  }

  # AA-1440: off unless the break-glass switch is on (exec works only on tasks started after the flag changed).
  enable_execute_command = var.crm_api_execute_command_enabled

  # App = crm on every task (cost allocation, DM-10.1). SERVICE, not TASK_DEFINITION: the deploy registers untagged
  # revisions (AA-828, as Booking).
  propagate_tags = "SERVICE"

  lifecycle {
    ignore_changes = [desired_count, task_definition]
  }

  tags = local.crm_app_tags

  depends_on = [var.crm_api_listener_rule_gate, aws_iam_role_policy.crm_ecs_execution]
}

# -----------------------------------------------------------------------------
# App deploy role — assumed via GitHub OIDC by AA-Partner's Deploy Dev workflows ONLY (API: deploy-dev.yml; web:
# deploy-web-dev.yml, AA-935; the Content studio is part of the web since AA-1036, its own service is retired). Least privilege (booking.tf booking_app_deploy): push to the two CRM repos, register
# revisions of the two CRM families, point the two CRM services at them, read their task counts (the API deploy job
# guard) and the running image.
# -----------------------------------------------------------------------------
resource "aws_iam_role" "crm_app_deploy" {
  name                 = "${local.crm_name_prefix}-app-deploy"
  permissions_boundary = var.permissions_boundary_arn

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = var.github_oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:ref" = "refs/heads/main" # AA-1022 (see crm_oidc_contexts)
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" = local.crm_oidc_subjects
        }
      }
    }]
  })

  tags = local.crm_app_tags

  depends_on = [var.iam_propagation_gate]
}

resource "aws_iam_role_policy" "crm_app_deploy" {
  name = "${local.crm_name_prefix}-app-deploy-policy"
  role = aws_iam_role.crm_app_deploy.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "EcrAuth"
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken"]
        Resource = "*"
      },
      {
        Sid    = "EcrPushCrmRepo"
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:InitiateLayerUpload",
          "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload",
          "ecr:PutImage",
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer",
          "ecr:DescribeImages",
          "ecr:DescribeRepositories",
        ]
        Resource = [aws_ecr_repository.crm_api.arn, aws_ecr_repository.crm_web.arn]
      },
      {
        Sid      = "EcsDescribeTaskDefinition" # read-only, no resource-level scoping
        Effect   = "Allow"
        Action   = ["ecs:DescribeTaskDefinition"]
        Resource = "*"
      },
      {
        # Resource-scoped: this role can add revisions to the CRM family only, never to the CIS / Booking families
        # (their deploys copy their family's LATEST revision).
        Sid      = "EcsRegisterCrmTaskDefinition"
        Effect   = "Allow"
        Action   = ["ecs:RegisterTaskDefinition"]
        Resource = [local.crm_task_def_pattern, local.crm_web_task_def_pattern, local.crm_ops_read_task_def_pattern]
      },
      {
        Sid      = "EcsTagOnRegister"
        Effect   = "Allow"
        Action   = ["ecs:TagResource"]
        Resource = [local.crm_task_def_pattern, local.crm_web_task_def_pattern, local.crm_ops_read_task_def_pattern]
        Condition = {
          StringEquals = { "ecs:CreateAction" = "RegisterTaskDefinition" }
        }
      },
      {
        # Also the deploy job guard (.github/scripts/partner-deploy-preflight.sh: running / pending / desired counts).
        Sid      = "EcsDescribeCrmService"
        Effect   = "Allow"
        Action   = ["ecs:DescribeServices"]
        Resource = [local.crm_service_arn, local.crm_web_service_arn]
      },
      {
        # Only a CRM task definition. IfExists: a desired-count-only call carries none (the workflow never makes one).
        Sid      = "EcsUpdateCrmService"
        Effect   = "Allow"
        Action   = ["ecs:UpdateService"]
        Resource = local.crm_service_arn
        Condition = {
          StringLikeIfExists = {
            "ecs:task-definition" = [local.crm_task_def_pattern, "${local.crm_service}:*"]
          }
        }
      },
      {
        # AA-935: the web service takes only a web revision (a web deploy can never point the API at a web image).
        Sid      = "EcsUpdateCrmWebService"
        Effect   = "Allow"
        Action   = ["ecs:UpdateService"]
        Resource = local.crm_web_service_arn
        Condition = {
          StringLikeIfExists = {
            "ecs:task-definition" = [local.crm_web_task_def_pattern, "${local.crm_web_service}:*"]
          }
        }
      },
      {
        Sid      = "EcsListTasksInCluster"
        Effect   = "Allow"
        Action   = ["ecs:ListTasks"]
        Resource = "*"
        Condition = {
          ArnEquals = { "ecs:cluster" = local.crm_cluster_arn }
        }
      },
      {
        Sid      = "EcsDescribeTasksInCluster"
        Effect   = "Allow"
        Action   = ["ecs:DescribeTasks"]
        Resource = "arn:aws:ecs:${var.aws_region}:${var.account_id}:task/${var.ecs_cluster_name}/*"
      },
      {
        Sid    = "PassCrmTaskRoles"
        Effect = "Allow"
        Action = ["iam:PassRole"]
        Resource = [
          aws_iam_role.crm_ecs_execution.arn,
          aws_iam_role.crm_ecs_task.arn,
          aws_iam_role.crm_web_ecs_execution.arn,
          aws_iam_role.crm_web_ecs_task.arn,
        ]
        Condition = {
          StringEquals = { "iam:PassedToService" = "ecs-tasks.amazonaws.com" }
        }
      },
    ]
  })
}

# -----------------------------------------------------------------------------
# Service health alarm (Booking pattern, observability_ecosys.tf). Container Insights is off on the cluster, so the
# target group metric is the signal. AA-1481: window and missing data from var.service_down_alarm (api_missing_data,
# default breaching): at zero tasks the ALB publishes no datapoint, so only breaching alarms (S321 game day F-1).
# S263 alert diet (AA-1025): only no-healthy-task stays; unhealthy-hosts (the same event with one task) and CPU went.
# -----------------------------------------------------------------------------
resource "aws_cloudwatch_metric_alarm" "crm_no_healthy_task" {
  count = var.crm_edge_on

  alarm_name          = "${local.crm_name_prefix}-no-healthy-task"
  alarm_description   = "AA-Partner target group ${aws_lb_target_group.crm_api.name} has no healthy target for ${var.service_down_alarm.period_s * var.service_down_alarm.evaluation_periods / 60} minutes (service down or failing /crm/health).${var.runbook_suffix.api_5xx}"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HealthyHostCount"
  dimensions          = { TargetGroup = aws_lb_target_group.crm_api.arn_suffix, LoadBalancer = var.alb_arn_suffix }
  statistic           = "Minimum"
  period              = var.service_down_alarm.period_s
  evaluation_periods  = var.service_down_alarm.evaluation_periods
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = var.service_down_alarm.api_missing_data
  alarm_actions       = local.alert_actions.page
  ok_actions          = local.alert_actions.page

  dynamic "evaluation_window" { # AA-1481 F-4: exactly the last evaluation_periods minutes, no wider look-back
    for_each = var.service_down_alarm.wall_clock_window ? [1] : []
    content {
      wall_clock_window {}
    }
  }

  tags = merge(var.ecosys_tags, { App = "crm" }, var.alert_tags.page, { Component = "api" }) # AA-1110: page, service down (the business owner takes page mail only)
}

# -----------------------------------------------------------------------------
# Outputs (values for the AA-Partner `dev` environment variables; names only, no secrets).
# -----------------------------------------------------------------------------
output "crm_app_deploy_role_arn" {
  description = "AA-933: AWS_ROLE_ARN of the AA-Partner GitHub environment dev."
  value       = aws_iam_role.crm_app_deploy.arn
}

output "crm_ecr_repository_url" {
  value = aws_ecr_repository.crm_api.repository_url
}

output "crm_ecs_service_name" {
  value = aws_ecs_service.crm_api.name
}

output "crm_task_definition_family" {
  value = aws_ecs_task_definition.crm_api.family
}

output "crm_api_base_url" {
  description = "AA-933: CRM_API_BASE_URL of the AA-Partner dev environment; health = <this>/crm/health and /crm/health/ready."
  value       = "https://${var.crm_partner_host}"
}
