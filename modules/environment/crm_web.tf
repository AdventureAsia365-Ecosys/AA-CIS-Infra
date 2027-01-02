# =============================================================================
# AA-935 (CRM-07) — AA-Partner CRM web (Next.js standalone) on Dev: image repo, ECS service, roles, secret shell.
#
# Repo AdventureAsia365-Ecosys/AA-Partner `web/`, design v3 §6.3 card CRM-07, root ADR 0010 decision 2 (one agency host
# behind CloudFront). Same self-contained pattern as crm_app.tf: CRM naming contract of cicd_crm.tf (aa-crm-<env>-*,
# tag App = "crm"), resources in this file (plus the security group in app_security_groups.tf, the partner host's
# default ALB rule in crm_edge.tf and the deploy-role grants in crm_app.tf), module outputs read only.
#
#   Resources:
#     - ECR repo aa-crm-dev-web (IMMUTABLE, one tag per git SHA, scan on push, keep last 10)
#     - secret shell crm/dev/web (JSON {cognito_client_secret, session_secret, staff_cognito_client_secret,
#       staff_session_secret, academy_*, sentry_dsn (AA-1111)}; NO secret_version: the value is set out of band by
#       tools/identity/crm_dev_identity.py web-secret / staff-web-secret / academy-web-secret / web-sentry-dsn, so
#       Terraform and the plan role never read it)
#     - execution role aa-crm-dev-web-ecs-execution-role: pull this repo, write the CRM log group, read crm/dev/web only
#       (never the DSN: the web has no database access)
#     - task role aa-crm-dev-web-ecs-task-role: ECS Exec channel + exec session logs only (no AWS API the app calls)
#     - task definition aa-crm-dev-web (Fargate ARM64, 0.25 vCPU / 1 GB since S313, was 0.5 GB; port 3000, placeholder
#       tag `bootstrap`)
#     - ALB target group aa-crm-dev-web-tg (health /healthz). The partner host's default rule (crm_edge.tf
#       crm_partner_default, priority 10, below crm_api) forwards to it, so every partner path except /crm and /crm/*
#       reaches the web
#     - ECS service aa-crm-dev-web on aa-cis-dev-cluster, desired_count 0 at create, FARGATE_SPOT (stateless, no worker)
#     - alarms: no healthy target; memory high (S313)
#
# Routing: viewer -> CloudFront partner-dev. -> VPC origin -> NLB -> ALB :80 host + X-AA-Origin rules (alb_rules.tf):
# crm_api (/crm, /crm/*) first, then crm_partner_default -> this service. The web calls the API back through the
# public partner host (CRM_API_ORIGIN, egress via the NAT instance): it never holds the CloudFront origin secret.
# Sign-in: the partner pool's web client (AA-939; its URLs in identity_partner.tf). The EXTERNAL `cis-portal` client of
# the first CRM release (design v3 Fix C10) was removed in AA-1134.
# AA-1019: the AA staff console (/staff on the agency host) signs in with the WORKFORCE crm-staff client (root ADR 0006b
# decision 6): STAFF_COGNITO_DOMAIN / STAFF_COGNITO_CLIENT_ID here, STAFF_COGNITO_CLIENT_SECRET / STAFF_SESSION_SECRET
# from two more keys of crm/dev/web. ORDER: write those keys (crm_dev_identity.py staff-web-secret --apply) BEFORE the
# AA-1019 Terraform apply (tools/identity/README.md runbook); a task whose secret lacks a mapped key fails to start.
# (The service ignores task_definition changes, so the apply alone never restarts the running task: writing the keys
# after the apply and before the next web deploy would also work, but the runbook uses one order.)
# AA-1111 (S282 Sentry coverage): with var.crm_web_sentry_enabled the task also maps SENTRY_DSN from the key sentry_dsn
# of crm/dev/web (the server SDK of the web, Sentry project aa-partner-web; the execution role already reads this
# secret). ORDER: write the key (crm_dev_identity.py web-sentry-dsn --apply) BEFORE the apply that turns the flag on,
# then deploy the web (the deploy copies the family's latest revision). The browser DSN is a build arg, not this key.
# AA-948 (card CRM-20): with var.crm_web_mapbox_enabled the task also maps MAPBOX_PUBLIC_TOKEN from the key
# mapbox_public_token of crm/dev/web: the URL-restricted public Mapbox token of the proposal builder's map (AA-Partner
# web/lib/mapConfig.ts reads it per request; empty or missing = the map shows its "not set up" state). Same ORDER as
# AA-1111: write the key (crm_dev_identity.py web-mapbox-token --apply) BEFORE the apply that turns the flag on, then
# deploy the web.
# AA-1105 (root ADR 0022): the AA Academy host academy.<zone> (accounts/aa365 academy_edge.tf) is served by this web:
# WEB_ACADEMY_HOSTS / ACADEMY_COGNITO_DOMAIN / ACADEMY_COGNITO_CLIENT_ID (WORKFORCE client academy-web) here,
# ACADEMY_COGNITO_CLIENT_SECRET / ACADEMY_SESSION_SECRET from the academy_* keys of crm/dev/web. Same ORDER as AA-1019:
# crm_dev_identity.py academy-web-secret --apply after the client exists and BEFORE the next web deploy (the client is
# created by the same apply, so: apply -> academy-web-secret --apply -> deploy the web).
#
# Order of applies: after AA-933 (crm_app.tf, crm_edge.tf). The secret value must exist before the first task starts
# (a task whose secret has no value fails to start): apply -> `crm_dev_identity.py web-secret --apply` -> deploy the
# first image (AA-Partner Deploy Web Dev, variable CRM_WEB_ENABLED=true) -> scale 0 -> 1.
#
# Cost (us-west-1, est., D-19): $0 compute at desired 0; ECR < $0.05/month; secret $0.40/month; 2 alarms $0.20/month.
# At desired 1 on FARGATE_SPOT ARM64 0.25 vCPU / 0.5 GB: ~ $2.2/month (on demand would be ~ $7.2). Web -> API calls
# through the NAT instance and CloudFront at Dev volume: < $0.10/month. Total ~ $0.65/month idle, ~ $2.9/month running.
# S313 (1 GB, memory alarm): +0.5 GB = +1.49 USD/month on demand (Pricing API, Fargate ARM memory 0.00409 USD/GB-hour
# in us-west-1, 730 h), about +0.45 USD/month on FARGATE_SPOT (at the "up to 70 %" Spot discount). The memory alarm
# is the second of the "2 alarms" above (S263 had left only no-healthy-task).
# Compute at desired 1 from today's Pricing API prices (vCPU 0.03725, GB 0.00409 USD/hour): on demand 8.29 -> 9.78
# USD/month, FARGATE_SPOT at 70 % off about 2.5 -> 2.9 USD/month.
# =============================================================================

variable "crm_web_execute_command_enabled" {
  description = "AA-1440: ECS Exec into aa-crm-dev-web (service flag + the task role's only policy: the SSM channel and session-log grants). Off by default; break-glass only, by the tech lead with -var on one targeted apply, then off again (root docs/ops/runbooks/crm-exec-break-glass.md)."
  type        = bool
  default     = false
}

variable "crm_partner_signin_enabled" {
  description = "AA-939 (ADR 0006b): the CRM web signs in with the partner pool (partner-web client, MFA required) instead of the EXTERNAL cis-portal client. Flip only after the e2e users exist on the partner pool; then write the web secret for the partner client (crm_dev_identity.py web-secret --pool partner) and deploy the web. Since AA-979 P2b the CRM API no longer accepts cis-portal tokens on /crm/v1, so false is NOT a working rollback any more: keep it true."
  type        = bool
  default     = true

  validation {
    condition     = var.crm_partner_signin_enabled
    error_message = "false is retired since AA-979 P2b: the CRM API refuses cis-portal tokens on /crm/v1, so a CRM web on the cis-portal client breaks every agency page after sign-in."
  }
}

variable "crm_web_client_hosts" {
  description = "AA-935: extra traveller (client) hosts the CRM web serves /c/* on (WEB_CLIENT_HOSTS). AA-936 adds go-dev. itself (crm_client_edge.tf); list only additional hosts here."
  type        = list(string)
  default     = []
}

variable "crm_web_sentry_enabled" {
  description = "AA-1111: map key sentry_dsn of the crm/<env>/web secret into the CRM web task (SENTRY_DSN, the server half of Sentry project aa-partner-web). Turn on only AFTER the key exists (crm_dev_identity.py web-sentry-dsn --apply): a task whose secret lacks a mapped key fails to start."
  type        = bool
  default     = false
}

variable "crm_web_mapbox_enabled" {
  description = "AA-948: map key mapbox_public_token of the crm/<env>/web secret into the CRM web task (MAPBOX_PUBLIC_TOKEN, the URL-restricted public token of the proposal builder's map). Turn on only AFTER the key exists (crm_dev_identity.py web-mapbox-token --apply): a task whose secret lacks a mapped key fails to start."
  type        = bool
  default     = false
}

locals {
  crm_web_service   = "${local.crm_name_prefix}-web"
  crm_web_container = "web"
  crm_web_port      = 3000

  crm_web_tags = merge(local.crm_tags, { Component = "web", Issue = "AA-935" })

  crm_web_service_arn      = "arn:aws:ecs:${var.aws_region}:${var.account_id}:service/${var.ecs_cluster_name}/${local.crm_web_service}"
  crm_web_task_def_pattern = "arn:aws:ecs:${var.aws_region}:${var.account_id}:task-definition/${local.crm_web_service}:*"

  # Managed login of the pool the web signs in with: the partner pool's partner-web client (AA-939; the variable
  # crm_partner_signin_enabled is pinned to true by its validation since AA-979 P2b). AA-1134: the EXTERNAL cis-portal
  # fallback is gone with that client. The client secret in crm/dev/web belongs to partner-web
  # (tools/identity/crm_dev_identity.py web-secret, which defaults to the partner pool).
  crm_web_external_domain = var.identity_custom_domains_enabled ? "https://${var.identity_external_custom_domain}" : "https://${var.cognito_external_prefix_domain}.auth.${var.aws_region}.amazoncognito.com"
  crm_web_cognito_domain  = var.crm_partner_signin_enabled ? var.cognito_partner_login_base : local.crm_web_external_domain
  crm_web_client_id       = var.cognito_partner_web_client_id
  # AA-1019: the WORKFORCE managed login (staff-auth. custom domain when on, else the prefix domain; same expression as
  # identity.tf output identity_managed_login_base_urls.workforce).
  crm_web_staff_domain = var.identity_custom_domains_enabled ? "https://${var.identity_workforce_custom_domain}" : "https://${var.cognito_workforce_prefix_domain}.auth.${var.aws_region}.amazoncognito.com"

  # Env names read by the web (AA-Partner web/lib/config.ts). Public values only; the two secrets come from
  # crm/dev/web.
  crm_web_env = [
    { name = "ENVIRONMENT", value = var.environment },
    # AA-979 clean-up: the fallback public origin is the agency host (the old partner host answers 301 there except
    # /crm/*, so the web only sees portal. requests).
    { name = "WEB_PUBLIC_ORIGIN", value = "https://${var.crm_agency_host}" },
    # AA-979 P2b (Q1, Q12): the web answers BOTH hosts, each with its own public origin (AA-Partner web/lib/hosts.ts
    # publicOriginFor); kept after the clean-up so removing the partner-host 301 needs no web change. CRM_API_ORIGIN
    # stays on the partner host: server to server, /crm/* is not redirected.
    { name = "WEB_PARTNER_HOSTS", value = join(",", var.crm_edge_on == 1 ? [var.crm_partner_host, var.crm_agency_host] : [var.crm_partner_host]) },
    # AA-936: the client host of crm_client_edge.tf, plus any extra host given here.
    { name = "WEB_CLIENT_HOSTS", value = join(",", distinct(concat(var.crm_client_hosts, var.crm_web_client_hosts))) },
    { name = "CRM_API_ORIGIN", value = "https://${var.crm_partner_host}" },
    { name = "COGNITO_DOMAIN", value = local.crm_web_cognito_domain },
    { name = "COGNITO_CLIENT_ID", value = local.crm_web_client_id },
    # Content studio cross-link (design v3 Fix C10): the tenant portal host (custom_domains_variables.tf `portal`).
    # AA-979 P2b: same-origin on portal.; on partner-dev. the web turns the path into the portal. URL.
    { name = "CONTENT_STUDIO_URL", value = "https://portal.${var.dns_zone_name}" },
    # AA-1036 (R3 slice 2, root ADR 0019 d7): the Content studio lives in this app since AA-Partner #210 and the agency
    # host's studio rules forward here (crm_agency_edge.tf), so a tenant lands on Content: "/" answers 307 to
    # /portal/dashboard and the CRM home is /home (AA-Partner web/lib/config.ts). Reaches the task on the next web
    # deploy (the service ignores task_definition; the deploy copies the family's latest revision).
    { name = "WEB_CONTENT_HOME", value = "true" },
    # AA-979 P2b runbook 4.3: the client-host trip page /trip/<id> (AA-Partner web/lib/tripPage.ts) reads the public
    # CIS GET /v1/trip/{id} from here; the same CIS API origin the CRM API pulls the membership feed from (crm_app.tf).
    { name = "CIS_API_URL", value = var.crm_cis_api_url },
    # AA-1019: the AA staff console's WORKFORCE client (its secret and cookie key come from crm/dev/web).
    { name = "STAFF_COGNITO_DOMAIN", value = local.crm_web_staff_domain },
    { name = "STAFF_COGNITO_CLIENT_ID", value = var.cognito_workforce_crm_staff_client_id },
    # AA-1390 (root ADR 0025 decision 6): the admin hosts the staff console's Today rows and Apps menu open. A missing one
    # leaves that app out of the console (AA-Partner web/lib/config.ts).
    { name = "STAFF_CIS_ADMIN_URL", value = "https://aa-cis.${var.dns_zone_name}" },
    { name = "STAFF_BOOKING_ADMIN_URL", value = var.crm_booking_admin_url },
    # AA-1105 (root ADR 0022, D17): the AA Academy host. The web serves only the academy pages there and refuses them
    # on every other host (AA-Partner web/lib/hosts.ts). Same WORKFORCE managed login as the staff console, its own
    # client academy-web; its secret and its own cookie key come from crm/dev/web (academy_* keys).
    { name = "WEB_ACADEMY_HOSTS", value = join(",", var.crm_academy_hosts) },
    { name = "ACADEMY_COGNITO_DOMAIN", value = local.crm_web_staff_domain },
    { name = "ACADEMY_COGNITO_CLIENT_ID", value = var.cognito_workforce_academy_client_id },
    # S313: an explicit V8 old-space cap below the task memory (1024 MiB), so Node collects garbage hard before the
    # cgroup limit instead of growing toward a heap limit of its own choosing. The E2E Dev suite after a deploy pushed
    # the 512 MiB task (no cap) to an OOM kill (exit 137) four times (08/12-15/12). 640 leaves ~380 MiB for code,
    # buffers, native memory and the read-only root tmpfs mounts (/tmp 32 + /app/.next/cache 64 MiB,
    # ecs_readonly_rootfs.tf).
    { name = "NODE_OPTIONS", value = "--max-old-space-size=640" },
  ]
}

# -----------------------------------------------------------------------------
# ECR (immutable; the AA-Partner Deploy Web Dev workflow pushes one tag per git SHA).
# -----------------------------------------------------------------------------
resource "aws_ecr_repository" "crm_web" {
  name                 = local.crm_web_service
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = local.crm_web_tags

  # CreateRepository: cicd_crm.tf CrmEcrRepoManage (aa-crm-<env>-*).
  depends_on = [var.iam_propagation_gate]
}

resource "aws_ecr_lifecycle_policy" "crm_web" {
  repository = aws_ecr_repository.crm_web.name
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
# Secret shell (no secret_version, same rule as crm_sentry_dsn): JSON {cognito_client_secret, session_secret}.
# The CIS task role is denied crm/* (modules/ecs, AA-932).
# -----------------------------------------------------------------------------
resource "aws_secretsmanager_secret" "crm_web" {
  name                    = "crm/${var.environment}/web"
  description             = "AA-Partner CRM web (AA-935, AA-1019, AA-1105): JSON {cognito_client_secret, session_secret, staff_cognito_client_secret, staff_session_secret, academy_cognito_client_secret, academy_session_secret}. Set by AA-CIS-Infra tools/identity/crm_dev_identity.py web-secret, staff-web-secret and academy-web-secret, never by Terraform."
  recovery_window_in_days = var.environment == "dev" ? 0 : 30
  tags                    = merge(local.crm_web_tags, { DataClassification = "restricted" })
}

# -----------------------------------------------------------------------------
# Execution role: pull the web repo, write the CRM log group (stream prefix `web`), read crm/dev/web only.
# -----------------------------------------------------------------------------
resource "aws_iam_role" "crm_web_ecs_execution" {
  name                 = "${local.crm_web_service}-ecs-execution-role"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy   = data.aws_iam_policy_document.booking_ecs_tasks_assume.json
  tags                 = local.crm_web_tags

  depends_on = [var.iam_propagation_gate]
}

resource "aws_iam_role_policy" "crm_web_ecs_execution" {
  name = "${local.crm_web_service}-ecs-execution"
  role = aws_iam_role.crm_web_ecs_execution.id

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
        Sid      = "EcrPullWebRepo"
        Effect   = "Allow"
        Action   = ["ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage"]
        Resource = aws_ecr_repository.crm_web.arn
      },
      {
        Sid      = "WriteCrmLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.crm_api.arn}:log-stream:*"
      },
      {
        Sid      = "ReadWebSecret"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = aws_secretsmanager_secret.crm_web.arn
      },
    ]
  })
}

# -----------------------------------------------------------------------------
# Task role: nothing but ECS Exec (SSM channel, never SSH) and its session logs. The web calls no AWS API.
# -----------------------------------------------------------------------------
resource "aws_iam_role" "crm_web_ecs_task" {
  name                 = "${local.crm_web_service}-ecs-task-role"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy   = data.aws_iam_policy_document.booking_ecs_tasks_assume.json
  tags                 = local.crm_web_tags

  depends_on = [var.iam_propagation_gate]
}

# AA-1440: the web task role holds only the ECS Exec grants, so the policy exists only while the web's exec switch is on
# (var.crm_web_execute_command_enabled; break-glass). Off, the role has no permission at all.
resource "aws_iam_role_policy" "crm_web_ecs_task" {
  count = var.crm_web_execute_command_enabled ? 1 : 0
  name  = "${local.crm_web_service}-ecs-task"
  role  = aws_iam_role.crm_web_ecs_task.id

  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = local.crm_exec_statements
  })
}

moved {
  from = aws_iam_role_policy.crm_web_ecs_task
  to   = aws_iam_role_policy.crm_web_ecs_task[0]
}

# -----------------------------------------------------------------------------
# Task definition. `bootstrap` is never pushed; the deploy copies the family's LATEST revision with only the image
# swapped (AA-Partner .github/workflows/deploy-web-dev.yml), so a change here reaches the task on the next deploy.
# -----------------------------------------------------------------------------
resource "aws_ecs_task_definition" "crm_web" {
  family                   = local.crm_web_service
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "1024" # S313: was 512, OOM-killed under the E2E Dev suite (crm_web_memory_high below)
  execution_role_arn       = aws_iam_role.crm_web_ecs_execution.arn
  task_role_arn            = aws_iam_role.crm_web_ecs_task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "ARM64"
  }

  # AA-1173 (S307, ecs_readonly_rootfs.tf): the ECS Exec agent volumes while the read-only root switch is on.
  dynamic "volume" {
    for_each = local.readonly_root.crm_web ? toset(local.readonly_root_exec_volumes) : toset([])
    content {
      name = volume.value
    }
  }

  container_definitions = jsonencode([merge({
    name         = local.crm_web_container
    image        = "${aws_ecr_repository.crm_web.repository_url}:bootstrap"
    essential    = true
    portMappings = [{ containerPort = local.crm_web_port, protocol = "tcp" }]
    environment  = local.crm_web_env
    secrets = concat([
      { name = "COGNITO_CLIENT_SECRET", valueFrom = "${aws_secretsmanager_secret.crm_web.arn}:cognito_client_secret::" },
      { name = "WEB_SESSION_SECRET", valueFrom = "${aws_secretsmanager_secret.crm_web.arn}:session_secret::" },
      # AA-1019: the staff console's client secret and its own cookie key (never the agency key above).
      { name = "STAFF_COGNITO_CLIENT_SECRET", valueFrom = "${aws_secretsmanager_secret.crm_web.arn}:staff_cognito_client_secret::" },
      { name = "STAFF_SESSION_SECRET", valueFrom = "${aws_secretsmanager_secret.crm_web.arn}:staff_session_secret::" },
      # AA-1105: the academy host's client secret and its own cookie key (never the agency or the staff console key).
      { name = "ACADEMY_COGNITO_CLIENT_SECRET", valueFrom = "${aws_secretsmanager_secret.crm_web.arn}:academy_cognito_client_secret::" },
      { name = "ACADEMY_SESSION_SECRET", valueFrom = "${aws_secretsmanager_secret.crm_web.arn}:academy_session_secret::" },
      ], var.crm_web_sentry_enabled ? [
      # AA-1111: the server-side Sentry DSN (AA-Partner web/instrumentation.ts reads SENTRY_DSN; the browser DSN is the
      # build arg from the AA-Partner `dev` variable WEB_PUBLIC_SENTRY_DSN). Only while var.crm_web_sentry_enabled.
      { name = "SENTRY_DSN", valueFrom = "${aws_secretsmanager_secret.crm_web.arn}:sentry_dsn::" },
      ] : [], var.crm_web_mapbox_enabled ? [
      # AA-948: the public Mapbox token of the builder map (AA-Partner web/lib/mapConfig.ts). Only while the flag is on.
      { name = "MAPBOX_PUBLIC_TOKEN", valueFrom = "${aws_secretsmanager_secret.crm_web.arn}:mapbox_public_token::" },
    ] : [])
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.crm_api.name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = local.crm_web_container
      }
    }
    # Liveness only (no dependency). The image has node, no curl.
    healthCheck = {
      command     = ["CMD-SHELL", "node -e \"fetch('http://127.0.0.1:${local.crm_web_port}/healthz').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))\""]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 20
    }
    stopTimeout = 20
  }, local.readonly_root_crm_web...)])

  tags = local.crm_web_tags
}

# -----------------------------------------------------------------------------
# ALB target group. The listener rule in front of it is crm_edge.tf crm_partner_default.
# -----------------------------------------------------------------------------
resource "aws_lb_target_group" "crm_web" {
  name                 = "${local.crm_web_service}-tg"
  port                 = local.crm_web_port
  protocol             = "HTTP"
  vpc_id               = var.vpc_id
  target_type          = "ip"
  deregistration_delay = 30

  health_check {
    enabled             = true
    path                = "/healthz"
    port                = "traffic-port"
    protocol            = "HTTP"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    timeout             = 5
    interval            = 30
    matcher             = "200"
  }

  tags = local.crm_web_tags
}

# -----------------------------------------------------------------------------
# ECS service. desired_count 0 at create; FARGATE_SPOT only (stateless pages, no job worker, a Spot interruption is a
# few seconds of 503 on Dev). ignore_changes keeps Terraform from scaling it back or reverting the deployed revision.
# -----------------------------------------------------------------------------
resource "aws_ecs_service" "crm_web" {
  name            = local.crm_web_service
  cluster         = var.ecs_cluster_arn
  task_definition = aws_ecs_task_definition.crm_web.arn
  desired_count   = 0

  capacity_provider_strategy {
    capacity_provider = "FARGATE_SPOT"
    weight            = 1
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
    security_groups  = [var.crm_web_security_group_id] # ALB -> 3000 only; not admitted by RDS
    assign_public_ip = false
  }

  dynamic "load_balancer" {
    for_each = var.crm_edge_on == 1 ? [1] : []
    content {
      target_group_arn = aws_lb_target_group.crm_web.arn
      container_name   = local.crm_web_container
      container_port   = local.crm_web_port
    }
  }

  # AA-1440: off unless the break-glass switch is on (exec works only on tasks started after the flag changed).
  enable_execute_command = var.crm_web_execute_command_enabled
  propagate_tags         = "SERVICE"

  lifecycle {
    ignore_changes = [desired_count, task_definition]
  }

  tags = local.crm_web_tags

  depends_on = [var.crm_partner_default_rule_gate, aws_iam_role_policy.crm_web_ecs_execution]
}

# -----------------------------------------------------------------------------
# Alarms (crm_app.tf pattern; AA-1481: no-healthy-task reads var.service_down_alarm, web_missing_data default
# breaching, so zero tasks alarm). S263 (AA-1025): only
# no-healthy-task stayed; S313 adds memory-high (OOM early warning).
# -----------------------------------------------------------------------------
resource "aws_cloudwatch_metric_alarm" "crm_web_no_healthy_task" {
  count = var.crm_edge_on

  alarm_name          = "${local.crm_web_service}-no-healthy-task"
  alarm_description   = "AA-Partner web target group ${aws_lb_target_group.crm_web.name} has no healthy target for ${var.service_down_alarm.period_s * var.service_down_alarm.evaluation_periods / 60} minutes (service down or failing /healthz).${var.runbook_suffix.api_5xx}"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HealthyHostCount"
  dimensions          = { TargetGroup = aws_lb_target_group.crm_web.arn_suffix, LoadBalancer = var.alb_arn_suffix }
  statistic           = "Minimum"
  period              = var.service_down_alarm.period_s
  evaluation_periods  = var.service_down_alarm.evaluation_periods
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = var.service_down_alarm.web_missing_data
  alarm_actions       = local.alert_actions.page
  ok_actions          = local.alert_actions.page

  dynamic "evaluation_window" { # AA-1481 F-4: exactly the last evaluation_periods minutes, no wider look-back
    for_each = var.service_down_alarm.wall_clock_window ? [1] : []
    content {
      wall_clock_window {}
    }
  }

  tags = merge(var.ecosys_tags, { App = "crm" }, var.alert_tags.page, { Component = "web" }) # AA-1110: page, service down (the business owner takes page mail only)
}

# S313: memory early warning. AWS/ECS MemoryUtilization of the service (published every minute while a task runs, free,
# no Container Insights; the same namespace as the CIS worker liveness alarm, accounts/aa365 alert_severity.tf).
# Maximum >= 85 % in 2 consecutive 5-minute windows: the 512 MiB task climbed 36 % -> 88 %+ under the E2E Dev suite
# and was OOM-killed; this warns before the kill. Missing data does not alarm (desired 0 stays quiet). Severity ticket
# (Dev, no real users yet). State alarm: ALARM and OK. Cost 0.10 USD/month.
resource "aws_cloudwatch_metric_alarm" "crm_web_memory_high" {
  alarm_name          = "${local.crm_web_service}-memory-high"
  alarm_description   = "AA-Partner web service ${local.crm_web_service}: memory utilization at or above 85 % of the task memory in 2 consecutive 5-minute windows (an OOM kill, exit 137, is next). Check the service events and the web logs; the V8 heap cap is NODE_OPTIONS in the task definition.${var.runbook_suffix.incident}"
  namespace           = "AWS/ECS"
  metric_name         = "MemoryUtilization"
  dimensions          = { ClusterName = var.ecs_cluster_name, ServiceName = aws_ecs_service.crm_web.name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 2
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 85
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alert_actions.ticket
  ok_actions          = local.alert_actions.ticket

  tags = merge(var.ecosys_tags, { App = "crm" }, var.alert_tags.ticket, { Component = "web" }) # S313: ticket, capacity early warning on Dev
}

# -----------------------------------------------------------------------------
# Outputs (values for the AA-Partner `dev` environment variables; names only).
# -----------------------------------------------------------------------------
output "crm_web_ecr_repository_url" {
  value = aws_ecr_repository.crm_web.repository_url
}

output "crm_web_ecs_service_name" {
  value = aws_ecs_service.crm_web.name
}

output "crm_web_task_definition_family" {
  value = aws_ecs_task_definition.crm_web.family
}

output "crm_web_secret_name" {
  description = "AA-935: the secret tools/identity/crm_dev_identity.py web-secret writes."
  value       = aws_secretsmanager_secret.crm_web.name
}
