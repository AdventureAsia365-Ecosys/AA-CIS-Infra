# =============================================================================
# AA-Booking (AAA) — Dev runtime (AA-678, root ADR 0004 decision 5). NEW service, NOT part of AA-CIS.
#
# WHAT THIS FILE ADDS (report for reviewers):
#   AA-Booking is a separate product (repo AdventureAsia365-Ecosys/AA-Booking, FastAPI + asyncpg)
#   that runs in the SAME acc2 VPC, ECS cluster and RDS as AA-CIS (ADR 0001
#   decisions 6-7). Same self-contained pattern as tripplanner.tf: every resource here uses the
#   `aa-booking-<env>-*` name prefix and only READS the shared platform it is given as module
#   inputs (VPC, ECS cluster, ALB / VPC link, see variables.tf). It creates no VPC/subnet/SG/RDS/cluster/ALB.
#
#   AA-1004 P0 slice 1: this file, booking_media.tf and booking_ops_docs.tf moved from the accounts/aa365 root
#   into modules/environment (moved blocks in accounts/aa365/environment.tf, a pure no-op for Dev), so a future
#   accounts/aa-prod root instantiates the same Booking stack. Values the root used to reach directly
#   (module.vpc, module.ecs, module.alb, module.s3, the workload boundary, the IAM propagation sleep, the SES
#   configuration set, the M2M pool, the alerts topic, the GitHub OIDC provider, aws_security_group.booking_api)
#   are now inputs with the same values.
#
#   Resources:
#     - ECR repo aa-booking-dev-api (immutable git-SHA tags, keep last 10)
#     - log group /ecs/aa-booking-dev
#     - secret booking/dev/database-url: CONTAINER ONLY, no value (Nghiep sets it out-of-band)
#     - execution role + task role (least privilege, see below)
#     - task definition aa-booking-dev-api (placeholder image tag, replaced by the app deploy)
#     - ECS service aa-booking-dev-api on aa-cis-dev-cluster, desired_count 0 at create
#     - ALB target group aa-booking-dev-api-tg (health check /booking/health)
#     - (in the root, accounts/aa365/alb_rules.tf) ONE listener rule (/booking, /booking/*) on the
#       existing CIS ALB HTTP listener
#     - REST API aa-booking-dev-api on the existing VPC link (/booking, /booking/{proxy+})
#     - GitHub OIDC deploy role aa-booking-dev-app-deploy, trusted only by AA-Booking
#
#   The ONLY touch on a CIS resource is the aws_lb_listener_rule on module.alb's HTTP
#   listener (priority 100, path-scoped; declared in the root, alb_rules.tf). The listener's default action (CIS target group) is
#   unchanged, so every non-/booking path still reaches CIS exactly as before.
#
# PREREQUISITE: Infra phase 1 (cicd.tf BookingRoleTagging / BookingEcrRepoManage /
# BookingAlbListenerRuleManage + modules/alb http_listener_arn output) must be APPLIED before this
# file is planned/applied in CI, or CreateRole/CreateRepository/CreateRule are AccessDenied (IAM
# propagation trap, see observability.tf time_sleep.wait_for_iam_propagation).
#
# ROUTING (why a separate REST API):
#   API Gateway REST -> VPC link -> internal NLB :80 -> ALB HTTP :80 -> target group.
#   The CIS REST API (modules/api_gateway) has no catch-all proxy, and both CIS custom domains
#   (api-cis.lumiguides.it.com, api-cis-aa365.lumiguides.it.com) use an EMPTY base path mapping,
#   which API Gateway does not allow to coexist with a second mapping on the same domain. Booking
#   gets its own domain api-booking.lumiguides.it.com in custom_domains.tf (AA-818), gated by
#   var.custom_domains_enabled. AA-1185: the default execute-api endpoint is off while that domain
#   exists (var.execute_api_endpoint_disabled); every caller uses the custom domain.
#
# EXPOSURE: the CIS ALB is internet-facing, but since S235 Phase 0 its security group admits :80
# only from the VPC CIDR (the VPC-link NLB), so /booking/* is reachable only through this REST API.
# The gateway does no auth (authorization NONE, same as CIS): the Booking app must authenticate
# every non-health route.
# =============================================================================

locals {
  bk_name_prefix = "aa-booking-${var.environment}"
  bk_service     = "${local.bk_name_prefix}-api"
  bk_container   = "api"
  bk_port        = 8000

  # S271 (tagging standard FIN-03): Project / Environment / ManagedBy come from default_tags; Component replaces Service.
  bk_tags = {
    App       = "booking" # S235 Phase 0: per-app cost allocation tag (additive)
    Component = "api"
    Issue     = "AA-678"
  }

  bk_cluster_arn      = var.ecs_cluster_arn
  bk_service_arn      = "arn:aws:ecs:${var.aws_region}:${var.account_id}:service/${var.ecs_cluster_name}/${local.bk_service}"
  bk_task_def_pattern = "arn:aws:ecs:${var.aws_region}:${var.account_id}:task-definition/${local.bk_service}:*"

  # GitHub OIDC subjects for the AA-Booking deploy role. The org has no org-level subject
  # template; the program's repos turn on GitHub's immutable subject at repo level, giving
  #   repo:AdventureAsia365-Ecosys@276539096/<repo>@<repo_id>:<context>
  # (see cicd_split.tf local.oidc_sub_cis_app). AA-Booking does not exist yet, so its repo id is
  # unknown: until var.booking_github_repo_id is set, both the immutable form (any id, exact repo
  # name, pinned org id) and the plain form are accepted. Once the id is set, only the immutable
  # form with that exact id is trusted (fail closed).
  #
  # Context: ONLY `environment:<var.environment>` (= `environment:dev` on Dev; AA-1004 P0 builds it from the
  # environment name so a prod root trusts `environment:prod`, never dev). AA-1022 (S263): every job that assumes this role runs with
  # `environment: dev` (deploy-dev.yml preflight + deploy, post-deploy-verify.yml verify, called by
  # deploy-dev.yml or dispatched); the role ARN is an environment variable of `dev` only, so no job
  # without that environment uses it. The former `ref:refs/heads/main` context (a job without an
  # environment) had no user and is dropped. "main only" is held twice, as for aa-cis-dev-app-deploy:
  # the `dev` environment's deployment-branch policy (main) and the `ref` claim in the trust below.
  bk_oidc_contexts = ["environment:${var.environment}"]
  bk_oidc_repo_id  = var.booking_github_repo_id != "" ? var.booking_github_repo_id : "*"
  bk_oidc_subjects = concat(
    [for c in local.bk_oidc_contexts : "repo:AdventureAsia365-Ecosys@276539096/AA-Booking@${local.bk_oidc_repo_id}:${c}"],
    var.booking_github_repo_id != "" ? [] : [for c in local.bk_oidc_contexts : "repo:AdventureAsia365-Ecosys/AA-Booking:${c}"],
  )
}

# -----------------------------------------------------------------------------
# ECR. Immutable tags: the app deploy pushes one tag per git SHA (ADR 0004 decision 4), so a tag
# always names exactly one image. This is deliberately NOT the CIS ":latest" convention.
# -----------------------------------------------------------------------------
resource "aws_ecr_repository" "booking" {
  name                 = local.bk_service
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = local.bk_tags

  # CreateRepository is granted by cicd.tf BookingEcrRepoManage (phase 1).
  depends_on = [var.iam_propagation_gate]
}

resource "aws_ecr_lifecycle_policy" "booking" {
  repository = aws_ecr_repository.booking.name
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
# Logs
# -----------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "booking" {
  name              = "/ecs/${local.bk_name_prefix}"
  retention_in_days = 30 # AA-872 (S241 D-09): app logs 30 days
  tags              = local.bk_tags
}

# -----------------------------------------------------------------------------
# DB connection secret — CONTAINER ONLY. There is deliberately no aws_secretsmanager_secret_version:
# Terraform never holds the DSN, not even a placeholder. Nghiep puts the value (postgresql DSN for
# role `booking`, sslmode=require) with put-secret-value BEFORE the service is scaled above 0;
# until then a task would fail to start on the missing secret value, which is the intended
# fail-closed behaviour. The `booking` LOGIN password is set out-of-band (bk-001 creates the role
# NOLOGIN).
# -----------------------------------------------------------------------------
resource "aws_secretsmanager_secret" "booking_db" {
  name                    = "booking/${var.environment}/database-url"
  description             = "AA-Booking DB connection string (role booking, schema booking, shared RDS). Value set out-of-band."
  recovery_window_in_days = var.environment == "dev" ? 0 : 30
  tags                    = merge(local.bk_tags, { DataClassification = "restricted" })
}

# -----------------------------------------------------------------------------
# AA-871: Sentry DSN secret — SHELL ONLY, same rule as booking_db above: no secret_version, Terraform
# never holds the DSN. Nghiep / the orchestrator puts the DSN of Sentry project aa-booking-api with
# put-secret-value; only then var.booking_sentry_enabled maps it into the task (SENTRY_DSN). A DSN is
# ingest-only (low sensitivity), but it stays out of the task definition, state and repo like any
# other credential. The CIS task role cannot read it (modules/ecs DenyMasterAndOtherAppSecrets, booking/*).
# -----------------------------------------------------------------------------
resource "aws_secretsmanager_secret" "booking_sentry_dsn" {
  name                    = "booking/${var.environment}/sentry-dsn"
  description             = "AA-Booking Sentry DSN (project aa-booking-api), SENTRY_DSN of the api + job worker. Value set out-of-band."
  recovery_window_in_days = var.environment == "dev" ? 0 : 30
  tags                    = merge(local.bk_tags, { Issue = "AA-871", DataClassification = "restricted" })
}

# -----------------------------------------------------------------------------
# Execution role (ECS agent): pull this repo's image, write this log group, read this ONE secret.
# AmazonECSTaskExecutionRolePolicy is NOT attached (it grants ECR pull on every repo and logs on
# every group).
# -----------------------------------------------------------------------------
data "aws_iam_policy_document" "booking_ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.account_id]
    }
  }
}

resource "aws_iam_role" "booking_ecs_execution" {
  name                 = "${local.bk_name_prefix}-ecs-execution-role"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy   = data.aws_iam_policy_document.booking_ecs_tasks_assume.json
  tags                 = local.bk_tags

  # Tagged role -> CreateRole calls iam:TagRole (cicd.tf BookingRoleTagging, phase 1).
  depends_on = [var.iam_propagation_gate]
}

resource "aws_iam_role_policy" "booking_ecs_execution" {
  name = "${local.bk_name_prefix}-ecs-execution"
  role = aws_iam_role.booking_ecs_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # GetAuthorizationToken has no resource-level scoping.
        Sid      = "EcrAuth"
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken"]
        Resource = "*"
      },
      {
        Sid      = "EcrPullBookingRepo"
        Effect   = "Allow"
        Action   = ["ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage"]
        Resource = aws_ecr_repository.booking.arn
      },
      {
        Sid      = "WriteBookingLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.booking.arn}:log-stream:*"
      },
      {
        Sid      = "ReadBookingDbSecret"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = aws_secretsmanager_secret.booking_db.arn
      },
      {
        # AA-871: granted always (one ARN), used only while var.booking_sentry_enabled maps it.
        Sid      = "ReadBookingSentryDsnSecret"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = aws_secretsmanager_secret.booking_sentry_dsn.arn
      },
    ]
  })
}

# -----------------------------------------------------------------------------
# Task role (the app process). DATABASE_URL is injected by the execution role. Grants: the SSM channel
# for ECS Exec (debugging, same access path as CIS, SSM only) and the exec session log writes below, and SES send as
# var.ses_from_address through the transactional configuration set (ses.tf
# aws_iam_role_policy.booking_ecs_task_ses_send, AA-811), and sns:Publish on the alerts topic only
# (observability_ecosys.tf aws_iam_role_policy.booking_ecs_task_publish_alerts: the in-app job checks, S263 / AA-1025;
# the AA-751 PutMetricData grant is gone), and s3:PutObject / s3:GetObject on supply-media/* of the Booking supply-media
# bucket (booking_media.tf aws_iam_role_policy.booking_ecs_task_supply_media, supplier photos, AA-835), and
# s3:PutObject / s3:GetObject on ops-docs/* of the Booking ops-docs bucket (booking_ops_docs.tf
# aws_iam_role_policy.booking_ecs_task_ops_docs, vouchers / evidence / bills, AA-682; the bucket policy denies every
# other principal the objects), and
# s3:PutObject on archive/booking/* of the CIS bronze bucket (aws_iam_role_policy.booking_ecs_task_retention_archive
# below: the bk_retention_job archive of failed / cancelled jobs before delete, AA-825), and kms:GenerateDataKey /
# Decrypt on the supplier bank account key under its encryption context (booking_supplier_bank.tf
# aws_iam_role_policy.booking_ecs_task_supplier_bank, AA-1158 part 2). No Bedrock, no other S3, no CIS secrets: add
# them only when a feature needs them.
# -----------------------------------------------------------------------------
resource "aws_iam_role" "booking_ecs_task" {
  name                 = "${local.bk_name_prefix}-ecs-task-role"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy   = data.aws_iam_policy_document.booking_ecs_tasks_assume.json
  tags                 = local.bk_tags

  depends_on = [var.iam_propagation_gate]
}

resource "aws_iam_role_policy" "booking_ecs_task" {
  name = "${local.bk_name_prefix}-ecs-task"
  role = aws_iam_role.booking_ecs_task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # ECS Exec (enable_execute_command). ssmmessages has no resource-level scoping.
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
        # S241 D-07: the cluster sends ECS Exec session logs to one group (modules/ecs
        # aws_cloudwatch_log_group.exec_sessions, logging OVERRIDE); the SSM agent in the task
        # uploads them with this role. DescribeLogGroups takes no log group ARN (AWS ECS Exec guide).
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
  })
}

# AA-825 (S251): Booking retention archive. bk_retention_job writes each batch of finished booking.job rows (succeeded
# after 30 d, failed / cancelled after 90 d) to
# s3://<bronze>/archive/booking/job/<yyyy>/<mm>/<job>-<run>-<part>-b<NNNNN>.jsonl.gz (SSE AES256, the bucket default)
# in the same transaction as their DELETE, so without this grant a live run with any candidates fails before it
# deletes them (AA-Booking backend/app/retention/policy.py ARCHIVE_PREFIX). PutObject only, on the Booking-only
# prefix: the CIS archive (archive/<table>/..., CIS task role) and every other bronze prefix stay out of reach; no
# read, list or delete (restore is an operator task). Cost: IAM is free; the objects are a few KB a month.
resource "aws_iam_role_policy" "booking_ecs_task_retention_archive" {
  name = "${local.bk_name_prefix}-ecs-task-retention-archive"
  role = aws_iam_role.booking_ecs_task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "RetentionArchivePut"
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "${var.bronze_bucket_arn}/archive/booking/*"
      },
    ]
  })
}

# -----------------------------------------------------------------------------
# Task definition. The image tag `bootstrap` is never pushed: the service starts at
# desired_count 0, and the AA-Booking deploy workflow registers a new revision from this one with
# only containerDefinitions[0].image swapped to <repo>:<git_sha>. ignore_changes on the service's
# task_definition keeps Terraform from reverting that.
#
# Env names read by the app (backend/app/settings.py): DATABASE_URL (secret), DB_SSL, ENVIRONMENT, and the
# AA-811 staff e-mail settings (bk_notify_email job): STAFF_NOTIFY_EMAIL, SES_FROM_ADDRESS (must equal
# var.ses_from_address, the only From the task role may send as, ses.tf), SES_CONFIGURATION_SET (the
# transactional stream of ses.tf), STAFF_ADMIN_URL (links to the staff admin). AA-972: COGNITO_M2M_ISSUER and
# COGNITO_M2M_CRM_CLIENT_ID (identity_m2m.tf; the B2B API answers 503 without them). GIT_SHA is baked into the
# image at build time. AA-871: SENTRY_DSN (secret booking/<env>/sentry-dsn) and SENTRY_REQUIRED=true, both only
# while var.booking_sentry_enabled (booking_variables.tf says why it waits for the secret value). AA-835:
# SUPPLY_MEDIA_BUCKET (booking_media.tf), where the supplier photo upload writes. AA-682: OPS_DOCS_BUCKET
# (booking_ops_docs.tf), where the operations document upload writes. AA-825 (S251):
# RETENTION_OVERRIDE_ENABLED, the explicit opt-in for the retention manual_override proof run; the app refuses an
# override unless ENVIRONMENT is dev / test / local AND this is "true" (fail closed, no default), so only dev sets it.
# AA-993 G4: JOB_TEST_KINDS ("1" on dev only) registers the test job kind bk_noop_sleep for the worker-drain proof;
# it stays on dev after the proof, like the CIS one (harmless: exempt, never deploy-blocking; reused by later proofs).
# AA-1158 part 2: SUPPLIER_BANK_KMS_KEY_ID (booking_supplier_bank.tf), the alias of the supplier bank account key.
#
# A change here registers a new revision that the service ignores (ignore_changes below); the next
# AA-Booking deploy copies the family's LATEST revision (deploy-dev.yml, AA-811) and carries it to the task.
# -----------------------------------------------------------------------------
resource "aws_ecs_task_definition" "booking" {
  family                   = local.bk_service
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.booking_ecs_execution.arn
  task_role_arn            = aws_iam_role.booking_ecs_task.arn

  # AA-1173 (S307, ecs_readonly_rootfs.tf): the ECS Exec agent volumes while the read-only root switch is on.
  dynamic "volume" {
    for_each = local.readonly_root.booking_api ? toset(local.readonly_root_exec_volumes) : toset([])
    content {
      name = volume.value
    }
  }

  container_definitions = jsonencode([merge({
    name         = local.bk_container
    image        = "${aws_ecr_repository.booking.repository_url}:bootstrap"
    essential    = true
    portMappings = [{ containerPort = local.bk_port, protocol = "tcp" }]
    environment = concat([
      { name = "ENVIRONMENT", value = var.environment },
      { name = "DB_SSL", value = "require" },
      { name = "STAFF_NOTIFY_EMAIL", value = var.booking_staff_notify_email },
      { name = "SES_FROM_ADDRESS", value = var.ses_from_address },
      { name = "SES_CONFIGURATION_SET", value = var.ses_configuration_set_name },
      { name = "STAFF_ADMIN_URL", value = var.booking_staff_admin_url },
      # AA-972: the B2B API /booking/b2b/v1 trusts client-credentials tokens of the M2M pool (identity_m2m.tf) from
      # the AA-Partner (CRM) client only. Public values (issuer, client id); the client secret never reaches Booking.
      { name = "COGNITO_M2M_ISSUER", value = "https://${var.m2m_pool_endpoint}" },
      { name = "COGNITO_M2M_CRM_CLIENT_ID", value = var.m2m_crm_client_id },
      # AA-835: supplier photos (booking_media.tf); the app writes supply-media/<type>/<entity>/<id>.<ext> there.
      { name = "SUPPLY_MEDIA_BUCKET", value = aws_s3_bucket.booking_supply_media.bucket },
      # AA-682: operations documents (booking_ops_docs.tf); the app writes ops-docs/<kind>/<id>.<ext> there.
      { name = "OPS_DOCS_BUCKET", value = aws_s3_bucket.booking_ops_docs.bucket },
      # AA-825: the retention manual_override (explicit-cutoff proof run) is Dev only; any other environment gets false.
      { name = "RETENTION_OVERRIDE_ENABLED", value = var.environment == "dev" ? "true" : "false" },
      # AA-993 G4 proof: the Dev-only test job kind bk_noop_sleep (AA-Booking app/jobs/noop_sleep.py, deploy-gate
      # exempt, never deploy-blocking), registered only when JOB_TEST_KINDS is truthy. Same rule as the CIS api/worker
      # (modules/ecs local.job_test_kinds_env): kept on dev after the proof. Any other environment gets "0".
      { name = "JOB_TEST_KINDS", value = var.environment == "dev" ? "1" : "0" },
      # S263 (AA-1025): the in-app job checks (app/jobs/ops_checks.py) publish their alerts to this topic.
      { name = "ALERTS_TOPIC_ARN", value = var.alerts_topic_arn },
      # AA-1171: the CIS admin app client of the WORKFORCE pool. Booking accepts its access token on one read route
      # only, GET /booking/ops/checks (the job check registry the CIS alerts catalogue reads with the staff member's own
      # token); every staff route keeps accepting the booking-staff client alone. Not a secret (a client id).
      { name = "COGNITO_CIS_ADMIN_CLIENT_ID", value = var.cognito_workforce_cis_admin_client_id },
      # AA-1389 (root ADR 0025 decision 6): the CRM staff console client, accepted by GET /booking/workqueue/v1/counts
      # only (the CRM Today relay). Set explicitly: the app's Dev default applies in dev / test / local only.
      { name = "COGNITO_CRM_STAFF_CLIENT_ID", value = var.cognito_workforce_crm_staff_client_id },
      # AA-1093 (S279): the bk_tenant_erase kill switch (booking_variables.tf); "false" unless an approved erasure runs.
      { name = "TENANT_ERASE_APPLY_ENABLED", value = var.booking_tenant_erase_apply_enabled },
      # AA-1158 part 2: the alias of the supplier bank account key (booking_supplier_bank.tf); the app wraps each bank
      # account's data key with it (GenerateDataKey / Decrypt under the {purpose, supplier_id} context). A name, not a
      # secret; empty would make bank account entry and reads answer 503.
      { name = "SUPPLIER_BANK_KMS_KEY_ID", value = aws_kms_alias.booking_supplier_bank.name },
      ], var.booking_sentry_enabled ? [
      { name = "SENTRY_REQUIRED", value = "true" },
    ] : [])
    secrets = concat([
      { name = "DATABASE_URL", valueFrom = aws_secretsmanager_secret.booking_db.arn },
      ], var.booking_sentry_enabled ? [
      { name = "SENTRY_DSN", valueFrom = aws_secretsmanager_secret.booking_sentry_dsn.arn },
    ] : [])
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.booking.name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = local.bk_container
      }
    }
    # Liveness only (no DB call, ADR 0004 decision 9). python:3.12-slim has no curl.
    healthCheck = {
      command     = ["CMD-SHELL", "python -c \"import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:${local.bk_port}/booking/health', timeout=4).status == 200 else 1)\""]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 30
    }
    stopTimeout = 30
  }, local.readonly_root_booking_api...)])

  tags = local.bk_tags
}

# -----------------------------------------------------------------------------
# ALB target group. The single listener rule on the shared ALB's HTTP listener (/booking, /booking/*) stays in the
# account root (accounts/aa365/alb_rules.tf), next to the priority map that orders every rule on that listener; the
# root passes its ARN back in as var.booking_listener_rule_gate (aws_ecs_service.booking below waits for it).
# -----------------------------------------------------------------------------
resource "aws_lb_target_group" "booking" {
  name        = "${local.bk_service}-tg"
  port        = local.bk_port
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "ip" # Fargate

  # One small task; 300s (AWS default) would make every deploy wait 5 minutes on draining.
  deregistration_delay = 30

  health_check {
    enabled             = true
    path                = "/booking/health"
    port                = "traffic-port"
    protocol            = "HTTP"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    timeout             = 5
    interval            = 30
    matcher             = "200"
  }

  tags = local.bk_tags
}

# -----------------------------------------------------------------------------
# ECS service. desired_count = 0 at create: nothing runs (and nothing is billed) until Nghiep has
# set the DB secret value and the first image is deployed, then scales it to 1 with
# `aws ecs update-service ... --desired-count 1`. ignore_changes keeps Terraform from scaling it
# back to 0 or reverting the app's task definition revision.
# -----------------------------------------------------------------------------
resource "aws_ecs_service" "booking" {
  name            = local.bk_service
  cluster         = var.ecs_cluster_arn
  task_definition = aws_ecs_task_definition.booking.arn
  desired_count   = 0

  # Same strategy as CIS api: the first task on on-demand FARGATE, any extra on Spot.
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

  # Single task: keep it serving while the new one starts.
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  health_check_grace_period_seconds = 60

  network_configuration {
    subnets          = var.private_subnet_ids
    security_groups  = [var.booking_security_group_id] # ADR 0004b (X1 S13a): own SG, ALB -> 8000 allowed, admitted by RDS
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.booking.arn
    container_name   = local.bk_container
    container_port   = local.bk_port
  }

  enable_execute_command = true

  # AA-828: copy the service tags (local.bk_tags, App = "booking") onto every task, so Fargate cost
  # lands under the App cost allocation tag. SERVICE, not TASK_DEFINITION: deploy-dev.yml registers
  # each revision from `describe-task-definition` output, which carries no tags, so the revisions
  # that run are untagged. In-place UpdateService; it reaches tasks started after the change.
  propagate_tags = "SERVICE"

  lifecycle {
    ignore_changes = [desired_count, task_definition]
  }

  tags = local.bk_tags

  # ECS rejects a service whose target group is not attached to a load balancer yet. The listener rule lives in the
  # root (alb_rules.tf); var.booking_listener_rule_gate is its ARN, so this still waits for it.
  depends_on = [var.booking_listener_rule_gate, aws_iam_role_policy.booking_ecs_execution]
}

# -----------------------------------------------------------------------------
# API Gateway — separate REST API on the EXISTING VPC link (var.vpc_link_id = module.alb.vpc_link_id -> NLB).
# Routes: ANY /booking and ANY /booking/{proxy+} -> http://<nlb>/booking[/{proxy}]. The path keeps
# its /booking prefix end to end, so the ALB rule above matches it.
# -----------------------------------------------------------------------------
resource "aws_api_gateway_rest_api" "booking" {
  name        = local.bk_service
  description = "AA-Booking ${title(var.environment)} API (AA-678). Proxies /booking/* to the shared ALB via the CIS VPC link."
  endpoint_configuration {
    types = ["REGIONAL"]
  }
  # AA-1185: the default execute-api endpoint answers 403 once the stage is updated (deployment trigger below);
  # clients use api-booking.<zone> (accounts/aa365 custom_domains.tf).
  disable_execute_api_endpoint = var.execute_api_endpoint_disabled
  tags                         = local.bk_tags
}

resource "aws_api_gateway_resource" "booking" {
  rest_api_id = aws_api_gateway_rest_api.booking.id
  parent_id   = aws_api_gateway_rest_api.booking.root_resource_id
  path_part   = "booking"
}

resource "aws_api_gateway_resource" "booking_proxy" {
  rest_api_id = aws_api_gateway_rest_api.booking.id
  parent_id   = aws_api_gateway_resource.booking.id
  path_part   = "{proxy+}"
}

resource "aws_api_gateway_method" "booking_any" {
  rest_api_id   = aws_api_gateway_rest_api.booking.id
  resource_id   = aws_api_gateway_resource.booking.id
  http_method   = "ANY"
  authorization = "NONE" # the app authenticates (same model as CIS, AA-750)
}

resource "aws_api_gateway_integration" "booking_any" {
  rest_api_id             = aws_api_gateway_rest_api.booking.id
  resource_id             = aws_api_gateway_resource.booking.id
  http_method             = aws_api_gateway_method.booking_any.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/booking"
}

resource "aws_api_gateway_method" "booking_proxy_any" {
  rest_api_id   = aws_api_gateway_rest_api.booking.id
  resource_id   = aws_api_gateway_resource.booking_proxy.id
  http_method   = "ANY"
  authorization = "NONE"

  request_parameters = {
    "method.request.path.proxy" = true
  }
}

resource "aws_api_gateway_integration" "booking_proxy_any" {
  rest_api_id             = aws_api_gateway_rest_api.booking.id
  resource_id             = aws_api_gateway_resource.booking_proxy.id
  http_method             = aws_api_gateway_method.booking_proxy_any.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = var.vpc_link_id
  uri                     = "http://${var.nlb_dns_name}/booking/{proxy}"

  request_parameters = {
    "integration.request.path.proxy" = "method.request.path.proxy"
  }
}

# AA-1111 (S284, ZAP baseline triage): the answers API Gateway gives itself (missing route 403 "Missing Authentication
# Token", throttling 429, integration 5xx) carry the headers the app adds to its own responses (FastAPI
# SecurityHeadersMiddleware): HSTS (two years, sub-domains, no preload, same value as every app) and nosniff. The body
# is the gateway's default JSON message, written out because a gateway response without a template answers an empty
# body. Part of the deployment hash below: a stage serves a frozen snapshot (the AA-432 trap).
locals {
  bk_gateway_security_headers = {
    "gatewayresponse.header.Strict-Transport-Security" = "'max-age=63072000; includeSubDomains'"
    "gatewayresponse.header.X-Content-Type-Options"    = "'nosniff'"
  }
  bk_gateway_default_message = { "application/json" = "{\"message\":$context.error.messageString}" }
}

resource "aws_api_gateway_gateway_response" "booking_security_headers" {
  for_each = toset(["DEFAULT_4XX", "DEFAULT_5XX"])

  rest_api_id         = aws_api_gateway_rest_api.booking.id
  response_type       = each.key
  response_parameters = local.bk_gateway_security_headers
  response_templates  = local.bk_gateway_default_message
}

# S294 (AA-1111): a request the WAF blocks at the stage gets the WAF's own 403, which already carries the security
# headers (modules/waf local.security_response_headers). Without this entry WAF_FILTERED falls under DEFAULT_4XX and
# the gateway adds HSTS and nosniff a second time (ZAP: "Strict-Transport-Security Multiple Header Entries").
# S295 (AA-1111): status_code is set to the WAF_FILTERED default (403); left out, every plan showed
# "status_code 403 -> null" plus a redeployment of the stage (see modules/api_gateway/main.tf).
resource "aws_api_gateway_gateway_response" "booking_security_headers_waf_filtered" {
  rest_api_id        = aws_api_gateway_rest_api.booking.id
  response_type      = "WAF_FILTERED"
  status_code        = "403"
  response_templates = local.bk_gateway_default_message
}

resource "aws_api_gateway_deployment" "booking" {
  rest_api_id = aws_api_gateway_rest_api.booking.id

  # A stage serves a frozen deployment snapshot: hash every route/integration attribute so any
  # change forces a new deployment (the CIS AA-432/AA-465 trap).
  triggers = {
    redeployment = sha1(jsonencode([
      # AA-1185: the default endpoint setting takes effect only when the stage is updated (a new deployment).
      aws_api_gateway_rest_api.booking.disable_execute_api_endpoint,
      aws_api_gateway_resource.booking.id,
      aws_api_gateway_resource.booking_proxy.id,
      aws_api_gateway_method.booking_any.id,
      aws_api_gateway_method.booking_any.authorization,
      aws_api_gateway_method.booking_proxy_any.id,
      aws_api_gateway_method.booking_proxy_any.authorization,
      aws_api_gateway_integration.booking_any.uri,
      aws_api_gateway_integration.booking_any.connection_id,
      aws_api_gateway_integration.booking_any.timeout_milliseconds,
      aws_api_gateway_integration.booking_proxy_any.uri,
      aws_api_gateway_integration.booking_proxy_any.connection_id,
      aws_api_gateway_integration.booking_proxy_any.timeout_milliseconds,
      # AA-1111: the gateway responses' headers and bodies.
      { for k, r in aws_api_gateway_gateway_response.booking_security_headers : k => [r.response_parameters, r.response_templates] },
      # S295: only attributes set in config (response_parameters is unset: null when planned, {} once read back).
      [aws_api_gateway_gateway_response.booking_security_headers_waf_filtered.status_code, aws_api_gateway_gateway_response.booking_security_headers_waf_filtered.response_templates], # S294
    ]))
  }

  depends_on = [
    aws_api_gateway_integration.booking_any,
    aws_api_gateway_integration.booking_proxy_any,
    aws_api_gateway_gateway_response.booking_security_headers,              # AA-1111
    aws_api_gateway_gateway_response.booking_security_headers_waf_filtered, # S294 (AA-1111)
  ]

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_api_gateway_stage" "booking" {
  rest_api_id   = aws_api_gateway_rest_api.booking.id
  deployment_id = aws_api_gateway_deployment.booking.id
  stage_name    = var.environment
  tags          = local.bk_tags

  # Stage tagging (provider default_tags) — same propagation guard as tripplanner.tf.
  depends_on = [var.iam_propagation_gate]
}

# Unauthenticated edge: cap the stage so a scan cannot run up the shared ALB/RDS. Throttling only
# (no execution logging, which needs nothing new but is not wanted for Dev). AA-1096 L6: values from
# booking_variables.tf (was the literal 20 / 40).
resource "aws_api_gateway_method_settings" "booking_throttle" {
  rest_api_id = aws_api_gateway_rest_api.booking.id
  stage_name  = aws_api_gateway_stage.booking.stage_name
  method_path = "*/*"

  settings {
    throttling_rate_limit  = var.booking_throttle_rate_limit
    throttling_burst_limit = var.booking_throttle_burst_limit
  }
}

# -----------------------------------------------------------------------------
# App deploy role — assumed via GitHub OIDC by AA-Booking's deploy workflow ONLY. Least privilege:
# push to this ECR repo, register revisions of THIS task family, point THIS service at them, wait
# for it and read back the running image. Separate from the broad aa-cis-dev-role (retired in
# AA-806 step 3), which AA-Booking never received.
# -----------------------------------------------------------------------------
resource "aws_iam_role" "booking_app_deploy" {
  name                 = "${local.bk_name_prefix}-app-deploy"
  permissions_boundary = var.permissions_boundary_arn

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = var.github_oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        # AA-1022: `ref` pins main independently of the GitHub environment settings (AWS evaluates the key for
        # GitHub tokens, see cicd_split.tf aa-cis-dev-app-deploy). A reusable workflow carries its caller's ref.
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:ref" = "refs/heads/main"
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" = local.bk_oidc_subjects
        }
      }
    }]
  })

  tags = local.bk_tags

  depends_on = [var.iam_propagation_gate]
}

resource "aws_iam_role_policy" "booking_app_deploy" {
  name = "${local.bk_name_prefix}-app-deploy-policy"
  role = aws_iam_role.booking_app_deploy.id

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
        Sid    = "EcrPushBookingRepo"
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
        Resource = aws_ecr_repository.booking.arn
      },
      {
        # Read-only; DescribeTaskDefinition has no resource-level scoping.
        Sid      = "EcsDescribeTaskDefinition"
        Effect   = "Allow"
        Action   = ["ecs:DescribeTaskDefinition"]
        Resource = "*"
      },
      {
        # RegisterTaskDefinition IS resource-scoped (task-definition/<family>:<rev>), so this role
        # can only add revisions to the Booking family. It must never write a revision into the
        # CIS families: CIS deploy-dev copies the LATEST revision of aa-cis-dev-api/-worker.
        Sid      = "EcsRegisterBookingTaskDefinition"
        Effect   = "Allow"
        Action   = ["ecs:RegisterTaskDefinition"]
        Resource = local.bk_task_def_pattern
      },
      {
        # Only if the workflow registers with tags.
        Sid      = "EcsTagOnRegister"
        Effect   = "Allow"
        Action   = ["ecs:TagResource"]
        Resource = local.bk_task_def_pattern
        Condition = {
          StringEquals = { "ecs:CreateAction" = "RegisterTaskDefinition" }
        }
      },
      {
        Sid      = "EcsDescribeBookingService"
        Effect   = "Allow"
        Action   = ["ecs:DescribeServices"]
        Resource = local.bk_service_arn
      },
      {
        # The service can only be pointed at a Booking task definition. IfExists: a call that
        # changes only the desired count carries no task definition. Pass the full ARN returned by
        # register-task-definition (the CIS workflow does the same).
        Sid      = "EcsUpdateBookingService"
        Effect   = "Allow"
        Action   = ["ecs:UpdateService"]
        Resource = local.bk_service_arn
        Condition = {
          StringLikeIfExists = {
            "ecs:task-definition" = [local.bk_task_def_pattern, "${local.bk_service}:*"]
          }
        }
      },
      {
        # Post-deploy check: running task image == commit SHA.
        Sid      = "EcsListTasksInCluster"
        Effect   = "Allow"
        Action   = ["ecs:ListTasks"]
        Resource = "*"
        Condition = {
          ArnEquals = { "ecs:cluster" = local.bk_cluster_arn }
        }
      },
      {
        Sid      = "EcsDescribeTasksInCluster"
        Effect   = "Allow"
        Action   = ["ecs:DescribeTasks"]
        Resource = "arn:aws:ecs:${var.aws_region}:${var.account_id}:task/${var.ecs_cluster_name}/*"
      },
      {
        # Registering a task definition that names these roles requires PassRole on them.
        Sid    = "PassBookingTaskRoles"
        Effect = "Allow"
        Action = ["iam:PassRole"]
        Resource = [
          aws_iam_role.booking_ecs_execution.arn,
          aws_iam_role.booking_ecs_task.arn,
        ]
        Condition = {
          StringEquals = { "iam:PassedToService" = "ecs-tasks.amazonaws.com" }
        }
      },
    ]
  })
}

# -----------------------------------------------------------------------------
# Outputs (values for the AA-Booking `dev` environment; names only, no secrets).
# -----------------------------------------------------------------------------
output "booking_app_deploy_role_arn" {
  value = aws_iam_role.booking_app_deploy.arn
}

output "booking_ecr_repository_url" {
  value = aws_ecr_repository.booking.repository_url
}

output "booking_ecs_service_name" {
  value = aws_ecs_service.booking.name
}

output "booking_task_definition_family" {
  value = aws_ecs_task_definition.booking.family
}

output "booking_api_base_url" {
  description = "Dev base URL; health = <this>/booking/health and <this>/booking/health/ready. AA-1185: the custom domain while the default execute-api endpoint is off (it answers 403 then)."
  value       = var.execute_api_endpoint_disabled ? "https://api-booking.${var.dns_zone_name}" : aws_api_gateway_stage.booking.invoke_url
}

output "booking_database_url_secret_arn" {
  value = aws_secretsmanager_secret.booking_db.arn
}
