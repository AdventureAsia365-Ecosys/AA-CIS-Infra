# ============================================================
# ECS Module — AA-CIS
# Cluster + IAM + ECR + Task Definition + Service + Auto Scaling
# ============================================================

data "aws_caller_identity" "current" {}

locals {
  name_prefix = "${var.project}-${var.environment}"

  # AA-1182: what the task role's Secrets Manager and Bedrock grants name (ecs_task_data_access). The account comes
  # from the caller identity, so no new account ID is written here.
  task_account_id = data.aws_caller_identity.current.account_id
  cis_runtime_secret_arns = concat(
    [for n in var.runtime_secret_names : "arn:aws:secretsmanager:${var.aws_region}:${local.task_account_id}:secret:${var.project}/${var.environment}/${n}-??????"],
    [
      # The LLM gateway's vendor keys (AA-CIS-App shared/llm_client/connections.py SECRET_NAME_RE aa-llm/<env>/<name>).
      "arn:aws:secretsmanager:${var.aws_region}:${local.task_account_id}:secret:aa-llm/${var.environment}/*",
      # Tenant channel credentials (api/routers/v1_integrations.py, v1_publish.py; written by the statements below).
      "arn:aws:secretsmanager:${var.aws_region}:${local.task_account_id}:secret:acp/cms/*",
      "arn:aws:secretsmanager:${var.aws_region}:${local.task_account_id}:secret:acp/social/*",
    ],
  )
  # A cross-region profile (us. / global.) authorizes InvokeModel on the foundation model in the member region that
  # serves the call, and a global profile also on the region-less foundation-model ARN: "*" in the region matches
  # both (same list-every-form rule as modules/environment tripplanner.tf tp_embed_model_arns).
  cis_bedrock_invoke_arns = flatten([
    for p in var.bedrock_invoke_providers : [
      "arn:aws:bedrock:*::foundation-model/${p}.*",
      "arn:aws:bedrock:*:${local.task_account_id}:inference-profile/*.${p}.*",
    ]
  ])

  # AA-993 G1: the test-only job kind noop_sleep (AA-CIS-App services/jobs/noop_sleep_job.py, deploy-gate exempt) for
  # the worker-drain live proof. Registered only when JOB_TEST_KINDS=1; Dev only, on api AND worker (the verify's
  # worker-kinds row compares both sides, and the api's deploy gate must see the kind as exempt).
  job_test_kinds_env = [
    { name = "JOB_TEST_KINDS", value = var.environment == "dev" ? "1" : "0" },
  ]

  # AA-828: operator alert e-mail (spend budget crossings, job ops_alert_email) for the api and the
  # worker. Empty values are fine: the app logs and sends nothing (shared/ops_alerts.py).
  # AA-913: ALERTS_TOPIC_ARN + ALERT_BOOTSTRAP_EMAIL let the admin page (Platform > Alert recipients)
  # manage the e-mail subscriptions of the alerts topic and show the Terraform bootstrap locked; the
  # worker reads them too (ops_alert_email reconciles the recipient list). Empty ARN = page read-only.
  ops_alert_mail_env = [
    { name = "ALERT_EMAIL_TO", value = var.ops_alert_email },
    { name = "SES_FROM_ADDRESS", value = var.ses_from_address },
    { name = "SES_CONFIGURATION_SET", value = var.ses_configuration_set },
    { name = "ALERTS_TOPIC_ARN", value = var.alerts_topic_arn },
    { name = "ALERT_BOOTSTRAP_EMAIL", value = var.alert_bootstrap_email },
    # AA-1171 (D5): the page-severity topic; the same admin page manages its e-mail subscriptions ("Page alerts only").
    { name = "PAGE_TOPIC_ARN", value = var.page_topic_arn },
  ]

  # AA-902: the Bedrock / Cost Explorer satellite account ID (shared/llm_client/bedrock_satellite.py
  # builds every satellite ARN from it; the public repo carries no account ID). AA-1095 (S278): plus acc1, the account
  # that serves Bedrock chat models while acc3 is blocked (CIS connection `acc1`, account_id_env BEDROCK_ACCT_PAYER).
  bedrock_satellite_env = [
    { name = "BEDROCK_ACCT_PRIMARY", value = var.bedrock_acct_primary },
    { name = "BEDROCK_ACCT_PAYER", value = var.bedrock_acct_payer },
    # AA-1171 (D7): the AA management account, so Platform > Alerts > Catalogue names its budgets by account ID
    # (static rows; no cross-account read). Empty = "ID not configured".
    { name = "AWS_MGMT_ACCOUNT_ID", value = var.mgmt_account_id },
  ]

  # AA-847 lines: the place_shape job's kill switch (AA-CIS-App services/jobs/place_shape_job.py; the job runs on the
  # worker, the api reads it for the /admin/places/shapes/backfill 409). Same value on api and worker.
  place_shapes_env = [
    { name = "PLACE_SHAPES_ENABLED", value = var.place_shapes_enabled ? "on" : "off" },
  ]

  # AA-988: the segment_gc stage of the platform recompute job (AA-CIS-App services/acp_contract/segment_gc.py): report
  # (default, counts only), apply (deletes zero-reference orphan segments, <= 10,000 per pass) or off. The job runs
  # on the worker; the api carries the same value so a recompute it runs inline behaves the same.
  segment_gc_env = [
    { name = "SEGMENT_GC_MODE", value = var.segment_gc_mode },
  ]

  # AA-905 / AA-989 (S236 paid-run gate, flipped S252 after the AA-905 place backfill): automatic place_extract
  # triggers (end of A3 atomize, place-card relink) also for a source with no place build yet (AA-CIS-App
  # services/places/enqueue.py auto_allowed; "on" is one of 1/true/on/yes). Off = only already-built sources are
  # kept in step (set-active / restore never checked it, audit S252 §5.4). The triggers run on the worker and in
  # api requests, so api and worker carry the same value.
  place_pipeline_auto_env = [
    { name = "PLACE_PIPELINE_AUTO", value = var.place_pipeline_auto ? "on" : "off" },
  ]

  # AA-1018: the daily LLM connection probe (AA-CIS-App services/jobs/llm_probe_job.py, default off). The api's ops
  # metrics sampler queues one llm_connection_probe job per UTC day from 05:00 and the admin's live run is refused
  # while it is off; the job re-checks it on the worker before any call. So api and worker carry the same value.
  # One tiny call (32 output tokens) per enabled text deployment of every enabled connection, at most 30 a run.
  llm_daily_probe_env = [
    { name = "LLM_DAILY_PROBE", value = var.llm_daily_probe ? "on" : "off" },
  ]

  # AA-1038: where the CIS tour lifecycle notice goes (AA-CIS-App services/jobs/tripplanner_purge_job.py
  # TRIPPLANNER_REVALIDATE_URL, also read by services/acp_shared/subject_gate.py). null = no env: the app default (the
  # public TripPlanner host since the Vercel retirement). The root sets the public host of its zone, served by ECS
  # behind CloudFront (tripplanner_web_edge.tf). Never "": an empty value switches delivery off.
  tripplanner_revalidate_env = var.tripplanner_revalidate_url == null ? [] : [
    { name = "TRIPPLANNER_REVALIDATE_URL", value = var.tripplanner_revalidate_url },
  ]

  # AA-839: the data_erasure job's apply switch (AA-CIS-App services/jobs/erasure_job.py). The api checks the flag
  # before it enqueues an apply (403) and the job re-checks it on the worker, so api and worker carry the same value.
  # Apply is on only for the string "true"; "false" behaves like unset.
  # The tenant retention window is the admin-editable setting cis.erasure.tenant_retention_days (CIS 407, seed 30);
  # its one-release env override ERASURE_TENANT_RETENTION_DAYS was retired (AA-1096 l5, CIS 424): no env var here.
  erasure_env = [
    { name = "ERASURE_APPLY_ENABLED", value = var.erasure_apply_enabled ? "true" : "false" },
  ]

  # AA-779 (CIS ADR 0011): the T9 blog FAQ question filter's mode (AA-CIS-App services/acp_content_writing/faq_filter.py).
  # The T9 write runs as a job on the worker, so only the worker task definition carries it.
  t9_faq_filter_env = [
    { name = "T9_FAQ_LLM_FILTER", value = var.t9_faq_llm_filter },
  ]

  # AA-1049 (CIS ADR 0020, W3): the T2 linear orchestrator and the T9 SEO builder (AA-CIS-App
  # services/content_generation/t2_orchestrator.py T2_ORCHESTRATOR, services/acp_content_writing/service.py
  # T9_SEO_BUILDER). Both writers run as jobs on the worker, so only the worker task definition carries them.
  # null = no env: the app default (graph / off), the same task definition as before the variables existed.
  # T9_REGRESSION_GUARD_MODE stays unset (off) on purpose.
  # S276: the S1 train's switch (services/content_generation/s1_train.py S1_CONTROL; the A1 rewrite runs as an
  # s1_rewrite job on the worker), null until the tech lead turns it on.
  aa1049_w3_env = concat(
    var.t2_orchestrator != null ? [{ name = "T2_ORCHESTRATOR", value = var.t2_orchestrator }] : [],
    var.t9_seo_builder != null ? [{ name = "T9_SEO_BUILDER", value = var.t9_seo_builder }] : [],
    var.s1_control != null ? [{ name = "S1_CONTROL", value = var.s1_control }] : [],
  )

  # AA-835 (S6 review): the supply_media_purge job (AA-CIS-App services/jobs/supply_media_purge_job.py, worker only)
  # invalidates /supply/<type>/<media_id>-* on the photos CDN after it deletes a withdrawn Booking photo's CIS copies.
  # Empty ARN (CDN gated off) = no env, no grant: the job then skips the invalidation ("not_configured").
  # AA-1480: the api carries it too: a photo rejected (or brought back) on the admin Photos page is tagged and leaves
  # the edge caches right after the answer (services/photos/reject_tag.py); the photo_sync job does the rest (worker).
  photos_cdn_distribution_id = var.photos_cdn_distribution_arn == "" ? "" : element(split("/", var.photos_cdn_distribution_arn), 1)
  photos_cdn_env = local.photos_cdn_distribution_id == "" ? [] : [
    { name = "PHOTO_CDN_DISTRIBUTION_ID", value = local.photos_cdn_distribution_id },
  ]

  # AA-1090 R8: the agency-domain job (AA-CIS-App services/jobs/tripplanner_custom_domain_job.py, worker) and its Tenant 360
  # editor (api, which answers 409 without it) read the TripPlanner AGENCY distribution (its own distribution: the public
  # TripPlanner host never shares a certificate with an agency). Empty = custom domains off: no env, no grant
  # (aws_iam_role_policy.ecs_task_tripplanner_custom_domain).
  # A plan-time boolean (never derived from the distribution ARN, which is unknown until the distribution exists).
  tp_custom_domain_on = var.tripplanner_custom_domains_enabled
  tp_custom_domain_env = local.tp_custom_domain_on ? [
    { name = "TP_AGENCY_DISTRIBUTION_ID", value = element(split("/", var.tripplanner_agency_distribution_arn), 1) },
  ] : []
  # The tag every certificate the job requests carries, and the only tag keys it may write (AA-CIS-App tp_edge.tags()).
  tp_custom_domain_tag      = { key = "aa-managed-by", value = "tripplanner-custom-domain" }
  tp_custom_domain_tag_keys = ["aa-managed-by", "aa-domain-id", "aa-edge"]

  # AA-874 S5: Redis connection for api and worker (AA-CIS-App shared/cache/redis_conn.py). REDIS_TLS and the
  # REDIS_AUTH_TOKEN secret appear only when set, so a module call without them renders the old plain env.
  # REDIS_CLUSTER_ID names the node GET /admin/infra/status describes (admin_pipeline.py).
  redis_env = concat(
    var.redis_host != null ? [{ name = "REDIS_HOST", value = var.redis_host }] : [],
    var.redis_tls ? [{ name = "REDIS_TLS", value = "true" }] : [],
    var.redis_cluster_id != null ? [{ name = "REDIS_CLUSTER_ID", value = var.redis_cluster_id }] : [],
  )
  redis_secrets = var.redis_auth_secret_arn != null ? [
    { name = "REDIS_AUTH_TOKEN", valueFrom = var.redis_auth_secret_arn },
  ] : []

  # AA-645 (S248): the S1 writer v2 switch. Set by hand on the worker revision until S250; a Terraform apply
  # touching this module then registered a template revision without it, and CIS deploy-dev copies the latest
  # revision, so the next deploy would have put the S1 waves back on writer v1 (lesson S250). Worker only.
  s1_writer_env = [
    { name = "S1_WRITER_V2", value = var.s1_writer_v2_enabled ? "on" : "off" },
  ]
}

# ── ECS Exec session log (S241 D-07) ──────────────────────────
# Every ECS Exec session on this cluster (CIS api, CIS worker, Booking api) is recorded here: the
# SSM agent in the task uploads the session transcript when the session ends. No KMS key: no other
# log group in this stack uses a CMK, and CloudWatch Logs encrypts at rest with its own key anyway.
# The transcript holds whatever the session printed (kept 365 days, AA-872, readable by anyone with
# logs:GetLogEvents on the account): never run env/printenv in an exec session, and scripts print
# counts and ids only, never DSNs or secret values.
resource "aws_cloudwatch_log_group" "exec_sessions" {
  name              = "/ecs/${local.name_prefix}/exec-sessions"
  retention_in_days = 365 # AA-872 (S241 D-09): security/audit logs 365 days

  tags = merge(var.tags, { Component = "security" }) # S271: audit log of ECS Exec sessions (tagging standard FIN-03)
}

# ── ECS Cluster ───────────────────────────────────────────────
resource "aws_ecs_cluster" "main" {
  name = "${local.name_prefix}-cluster"
  setting {
    name  = "containerInsights"
    value = "disabled"
  }

  # S241 D-07: DEFAULT writes exec transcripts into each task definition's awslogs group (mixed with
  # app logs, 14-day retention; Booking's task role cannot write there). OVERRIDE sends every
  # session on the cluster to the dedicated group above. Each task role needs the logs grant to
  # write there (CIS: aws_iam_role_policy.ecs_task_exec_logging below, enforced by depends_on;
  # Booking: accounts/aa365/booking.tf, applied before the cluster, see
  # docs/implementation-notes/S241-exec-logging.md). Rollback: set logging = "DEFAULT" and drop
  # log_configuration; deleting this block may leave OVERRIDE live with no Terraform owner.
  configuration {
    execute_command_configuration {
      logging = "OVERRIDE"
      log_configuration {
        cloud_watch_log_group_name     = aws_cloudwatch_log_group.exec_sessions.name
        cloud_watch_encryption_enabled = false
      }
    }
  }
  # Without this, UpdateCluster can run before the CIS task role may write to the group.
  depends_on = [aws_iam_role_policy.ecs_task_exec_logging]

  # AA-828: the cluster also runs aws_ecs_service.booking (accounts/aa365/booking.tf), so the root
  # passes cluster_tags = { App = "shared" }. A cluster has no cost line of its own; task cost is
  # attributed through the service tags propagated to each task (propagate_tags below).
  tags = merge(var.tags, var.cluster_tags, { Name = "${local.name_prefix}-cluster" })
}

resource "aws_ecs_cluster_capacity_providers" "main" {
  cluster_name       = aws_ecs_cluster.main.name
  capacity_providers = ["FARGATE", "FARGATE_SPOT"]
  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
    base              = 1
  }
}

# ── IAM Roles ─────────────────────────────────────────────────
resource "aws_iam_role" "ecs_execution" {
  name                 = "${local.name_prefix}-ecs-execution-role"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = var.tags
}

resource "aws_iam_role_policy_attachment" "ecs_execution" {
  role       = aws_iam_role.ecs_execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# AmazonECSTaskExecutionRolePolicy does not include secretsmanager:GetSecretValue,
# which the execution role needs to inject the task definition's `secrets` block.
# Optional — only created when execution_role_secrets_arn_pattern is set.
resource "aws_iam_role_policy" "ecs_execution_secrets" {
  count = var.execution_role_secrets_arn_pattern != null ? 1 : 0

  name = "${local.name_prefix}-ecs-execution-secrets"
  role = aws_iam_role.ecs_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue"]
      Resource = [var.execution_role_secrets_arn_pattern]
    }]
  })
}

resource "aws_iam_role" "ecs_task" {
  name                 = "${local.name_prefix}-ecs-task-role"
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = var.tags
}
# AWS managed policy required for ECS Exec (execute-command) — grants ssmmessages:
# CreateControlChannel/CreateDataChannel/OpenControlChannel/OpenDataChannel on the task role.
# Account 1 already has this attached out-of-band (not in prior Terraform state) — same
# class of drift as ecs_execution_secrets above. AttachRolePolicy is idempotent, so applying
# this where it already exists in AWS is safe (no EntityAlreadyExists on this resource type).
resource "aws_iam_role_policy_attachment" "ecs_task_ssm" {
  role       = aws_iam_role.ecs_task.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# S241 D-07: what the SSM agent in a task needs to upload an ECS Exec session log. CreateLogStream,
# DescribeLogStreams and PutLogEvents are scoped to the exec log group; DescribeLogGroups is a list
# call that takes no log group ARN (as in the AWS ECS Exec guide) and only returns names. The broad
# logs:* grant in ecs_task_policy already covers part of this; this policy keeps the exec path
# working if that grant is ever narrowed.
resource "aws_iam_role_policy" "ecs_task_exec_logging" {
  name = "${local.name_prefix}-ecs-task-exec-logging"
  role = aws_iam_role.ecs_task.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ExecSessionLogDescribeGroups"
        Effect   = "Allow"
        Action   = ["logs:DescribeLogGroups"]
        Resource = "*"
      },
      {
        Sid      = "ExecSessionLogWrite"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:DescribeLogStreams", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.exec_sessions.arn}:*"
      },
    ]
  })
}

# ── AA-1374 (S304): the larger grants of the CIS task role are customer managed policies ──────────────────────────────
# Every inline policy of a role shares ONE 10,240-character limit (whitespace not counted), and the eleven inline
# policies of this role reached 10,015 in S303 (Infra #1125 failed PutRolePolicy with LimitExceeded; #1126 folded the
# grant into an existing statement). The four largest moved, statement for statement, into customer managed policies of
# the same name (6,144 characters EACH, attached to the role): ecs_task_policy, ecs_task_tripplanner_custom_domain and
# ecs_task_infra_status_readonly here, cis_ecs_task_alert_recipients in accounts/aa365/alert_recipients.tf. The policy
# bodies are unchanged, so the role's effective permissions are too (an explicit Deny in a managed policy wins exactly
# as it did inline). Proof: tools/terraform/iam_role_policies.py plan-diff / compare (normalized action x resource x
# condition atoms before vs after). Size guard: the same tool's `size` step in terraform-plan.yml fails the required
# Terraform Plan (dev) check when the inline total or a managed policy of the CIS task / execution roles passes 90 % of
# its limit. A new CIS task-role grant goes into one of these managed policies (or a new one), never a new inline one
# (tools/terraform/tests/test_aa1182_tfstate_protection.py pins the seven inline policies that remain).
#
# BOOTSTRAP OBJECTS, like ecs_task_data_access below: the CI apply role has no iam:CreatePolicy / CreatePolicyVersion,
# so creating these policies, and every later change to their text, is a local apply with the MFA admin profile
# (aa365-admin) from an up-to-date main checkout of accounts/aa365. First rollout in two steps, so the role is never
# without a grant: (1) a targeted apply of the four aws_iam_policy + four attachments (the old inline policies stay,
# the grants are doubled for a moment); (2) a full plan that shows only the four inline policy deletes, then its apply.
# docs/implementation-notes/AA-1374.md has the exact commands. Cost: 0 USD (IAM).
resource "aws_iam_policy" "ecs_task_policy" {
  name        = "${local.name_prefix}-ecs-task-policy"
  description = "CIS ECS task role: tenant channel secret writes, named bronze prefix reads and denies, other-owner secret denies. Local MFA apply only."
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      # AA-1182 (S296, least privilege for the task role; background in Linear): the first statement of this policy
      # used to grant S3, Secrets Manager reads, SQS, CloudWatch Logs writes and Bedrock invoke on "*". The named grants
      # that replace it live in the customer managed policy ecs_task_data_access below, not here: all inline policies
      # of a role share one 10,240-character limit, and this role's eleven inline policies already render to about
      # 9.8k without that statement. SQS and CloudWatch Logs writes are gone (no ECS code path uses them; the awslogs
      # driver writes with the execution role, ECS Exec session logs have their own policy, ecs_task_exec_logging).
      # The explicit Denies below stay as they are and still win over the managed policy's Allows (S18/S19 master /
      # migrator DSNs, other owners' prefixes).
      # S263 (AA-1025): the AA-380 PutMetricData grant on namespace "acp" is gone; its only emitter
      # (AA-CIS-App services/acp_produce/metrics.py) had no caller and was deleted.
      # AA-459 — the first runtime-WRITE Secrets Manager use in this codebase (every prior
      # use, incl. the GetSecretValue statement above, is read-only against secrets an
      # admin/Terraform already pre-created). AA-CIS-App's api/routers/v1_integrations.py
      # (AA-457) writes one Secrets Manager secret per tenant at
      # acp/cms/{tenant_id} (create-or-update: create_secret, falling back to
      # put_secret_value on ResourceExistsException) — confirmed live 25/08/2026 via
      # CloudWatch that the task role lacked this, 502ing POST /v1/integrations/wordpress
      # for every real tenant. Deliberately a SEPARATE statement from the GetSecretValue
      # one above (that one is Resource="*", bundled with unrelated s3/sqs/logs/bedrock
      # actions) rather than widening that grant — this is scoped ONLY to the acp/cms/
      # namespace the Python code actually writes to, least-privilege, not
      # secretsmanager:* and not an unscoped Resource. secretsmanager:TagResource is the
      # separate TagChannelSecretsOnCreate statement below (AA-1463).
      {
        Effect = "Allow"
        Action = [
          "secretsmanager:CreateSecret",
          "secretsmanager:PutSecretValue"
        ]
        Resource = "arn:aws:secretsmanager:${var.aws_region}:005097885195:secret:acp/cms/*"
      },
      # AA-462 — same gap as AA-459 (comment above), same fix, different prefix. T11's new
      # Facebook integration (api/routers/v1_integrations.py::save_facebook()) writes to
      # acp/social/{tenant_id} — deliberately NOT acp/cms/{tenant_id} (a Page Access Token
      # isn't a CMS credential, and a tenant connecting both needs two independent secrets,
      # see that file's own header comment) — so the acp/cms/* grant above doesn't cover it.
      # Confirmed live before this PR: POST /v1/integrations/facebook 502'd "Could not save
      # credentials — try again" for a real tenant, identical shape to the AA-459 bug this
      # mirrors. Kept as its own statement (not widened into acp/cms/* or acp/*) for the same
      # least-privilege reasoning AA-459 already established — scoped only to the namespace
      # the Python code actually writes to.
      {
        Effect = "Allow"
        Action = [
          "secretsmanager:CreateSecret",
          "secretsmanager:PutSecretValue"
        ]
        Resource = "arn:aws:secretsmanager:${var.aws_region}:005097885195:secret:acp/social/*"
      },
      # AA-1463 (OC-113): the CIS API now passes the eight mandatory tags of the tagging standard (root FIN-03) to
      # create_secret, and a CreateSecret with Tags also needs TagResource. Same two prefixes as the writes above, and
      # only the mandatory keys: the app cannot add or rewrite any other tag key. Until this is applied, the API
      # falls back to an untagged create (v1_integrations.py), so the deploy order does not matter.
      {
        Sid    = "TagChannelSecretsOnCreate"
        Effect = "Allow"
        Action = ["secretsmanager:TagResource"]
        Resource = [
          "arn:aws:secretsmanager:${var.aws_region}:${local.task_account_id}:secret:acp/cms/*",
          "arn:aws:secretsmanager:${var.aws_region}:${local.task_account_id}:secret:acp/social/*",
        ]
        Condition = {
          "ForAllValues:StringEquals" = {
            "aws:TagKeys" = ["Environment", "Project", "App", "Component", "Owner", "ManagedBy", "CostCenter", "DataClassification"]
          }
        }
      },
      # AA-1036 R3 slice 3 (root ADR 0019 d6): the S237 grant on aa-cis/dev/e2e-tenant/* (DescribeSecret +
      # PutSecretValue, the E2E test tenants' key copies) went with the tenant API keys; nothing writes them now.
      # Deny-list for other owners' secrets (AA-860, AA-873). Secrets Manager ARNs end in "-" plus 6 random
      # characters, so `rds-??????` matches only aa-cis/<env>/rds, never rds-app-user or rds-cis-app; likewise
      # db-migrator-??????.
      {
        Sid    = "DenyMasterAndOtherAppSecrets"
        Effect = "Deny"
        Action = ["secretsmanager:GetSecretValue"]
        Resource = [
          "arn:aws:secretsmanager:${var.aws_region}:005097885195:secret:${var.project}/${var.environment}/rds-??????",
          "arn:aws:secretsmanager:${var.aws_region}:005097885195:secret:${var.project}/${var.environment}/db-migrator-??????",
          "arn:aws:secretsmanager:${var.aws_region}:005097885195:secret:booking/*",
          "arn:aws:secretsmanager:${var.aws_region}:005097885195:secret:tripplanner/*",
          "arn:aws:secretsmanager:${var.aws_region}:005097885195:secret:crm/*", # AA-932 partner CRM
          "arn:aws:secretsmanager:${var.aws_region}:005097885195:secret:aa-crm/*",
          "arn:aws:secretsmanager:${var.aws_region}:005097885195:secret:aa-ecosys/*",
          "arn:aws:secretsmanager:${var.aws_region}:005097885195:secret:aa-identity/*",
        ]
      },
      # AA-894 scope 2 — the admin data-model view (AA-CIS-App GET /admin/data-model) reads the ERD model that
      # the DB Schema Dump workflow writes (db-schema-dump.yml ERD_S3_PREFIX): exactly these two objects. The
      # s3:GetObject on "*" above already covers them; this statement names the only read the view needs, so it
      # keeps working when that "*" is narrowed later.
      {
        Sid    = "ReadErdModel"
        Effect = "Allow"
        Action = ["s3:GetObject"]
        Resource = [
          "arn:aws:s3:::${var.bronze_bucket_name}/data-model/erd/latest.json",
          "arn:aws:s3:::${var.bronze_bucket_name}/data-model/erd/previous.json",
        ]
      },
      # AA-894 scope 2 — the full catalog dumps (db-schema-dump/latest.json, db-schema-dump/<run id>/schema.json:
      # roles, grants, policies, functions) are for the dump workflow only; no CIS code reads or writes that prefix
      # (grep 22/10/2026). The dump task itself runs with the migrator task role (accounts/aa365/db_migrator.tf),
      # not this one. An explicit Deny wins over the "*" grants above.
      {
        Sid      = "DenySchemaDumpPrefix"
        Effect   = "Deny"
        Action   = ["s3:GetObject", "s3:PutObject"]
        Resource = "arn:aws:s3:::${var.bronze_bucket_name}/db-schema-dump/*"
      },
      # AA-894 scope 2 — CIS only reads the ERD model; the dump workflow's CI role is its only writer.
      {
        Sid      = "DenyErdModelWrite"
        Effect   = "Deny"
        Action   = ["s3:PutObject", "s3:DeleteObject"]
        Resource = "arn:aws:s3:::${var.bronze_bucket_name}/data-model/*"
      },
      # AA-898 — the admin docs reader (AA-CIS-App GET /admin/docs/manifest, /admin/docs/page) reads the bundle the
      # root repo Docs sync workflow uploads (manifest.json + pages/<repo>/<path>.md under docs-reader/). The "*"
      # GetObject above already covers it; this names the read so it survives a narrowing of that grant.
      {
        Sid      = "ReadDocsReader"
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = "arn:aws:s3:::${var.bronze_bucket_name}/docs-reader/*"
      },
      # AA-898 — only CI (accounts/aa365/docs_reader.tf aa-cis-<env>-docs-sync) writes what the admin shows; the
      # "*" PutObject above must not reach this prefix.
      {
        Sid      = "DenyDocsReaderWrites"
        Effect   = "Deny"
        Action   = ["s3:PutObject", "s3:DeleteObject"]
        Resource = "arn:aws:s3:::${var.bronze_bucket_name}/docs-reader/*"
      },
      # AA-1105 (root ADR 0022, decision D8) — the AA Academy lesson videos and captions live under learn-media/ (built
      # locally with AA-Ecosys tools/uat and uploaded by a human; never by CIS). The learning API reads nothing there
      # itself: it presigns a short-lived GET for a learner after its access check, and a presigned URL carries the
      # signer's rights, so the read is named here and survives a narrowing of the "*" GetObject above.
      {
        Sid      = "ReadLearnMedia"
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = "arn:aws:s3:::${var.bronze_bucket_name}/learn-media/*"
      },
      # AA-1105 — CIS never writes or deletes a lesson video; the "*" PutObject above must not reach this prefix.
      {
        Sid      = "DenyLearnMediaWrites"
        Effect   = "Deny"
        Action   = ["s3:PutObject", "s3:DeleteObject"]
        Resource = "arn:aws:s3:::${var.bronze_bucket_name}/learn-media/*"
      },
      # AA-835 (S6 review) — DM-7 row "supply_media": when Booking withdraws a supply photo's usage rights or removes
      # it, the supply_media_purge job deletes the CIS WebP copies (photos/supply/<type>/<media_id>-{1600,600}.webp).
      # The only S3 delete this role holds, on that prefix only; every other CIS photo (photos/<country slug>/) stays
      # put/get only.
      {
        Sid      = "DeleteSupplyPhotoCopies"
        Effect   = "Allow"
        Action   = ["s3:DeleteObject"]
        Resource = "arn:aws:s3:::${var.bronze_bucket_name}/photos/supply/*"
      },
      # AA-1024 D2 (S263 gateway plan, OPS-04) — the nightly llm_model_lifecycle_sync job (AA-CIS-App
      # services/jobs/llm_model_lifecycle_job.py) reads the lifecycle status and end-of-life date of the foundation
      # models on acc2 (task-role Bedrock connection). Read only, free; ListFoundationModels has no resource-level
      # permission, so the resource is "*". The acc3 side is the satellite role's own grant (accounts/acc3-bedrock).
      {
        Sid      = "BedrockModelLifecycleRead"
        Effect   = "Allow"
        Action   = ["bedrock:ListFoundationModels"]
        Resource = "*"
      }
      ],
      # AA-835 (S6 review) — the same job invalidates the deleted copies on the photos CDN (TTL up to a year, min one
      # day). Only on this one distribution; absent when the CDN is gated off.
      var.photos_cdn_distribution_arn == "" ? [] : [
        {
          Sid      = "InvalidateSupplyPhotoCopies"
          Effect   = "Allow"
          Action   = ["cloudfront:CreateInvalidation"]
          Resource = var.photos_cdn_distribution_arn
        }
    ])
  })

  tags = merge(var.tags, { Component = "security" }) # S271 tagging standard (FIN-03)

  # AA-1182: narrow only after the named grants are attached. If the managed policy cannot be created (CI apply before
  # the bootstrap apply: the apply role has no iam:CreatePolicy), the attachment fails and this policy keeps its old
  # body, so the CIS tasks never run without their S3, Secrets Manager and Bedrock grants.
  depends_on = [aws_iam_role_policy_attachment.ecs_task_data_access]
}

resource "aws_iam_role_policy_attachment" "ecs_task_policy" {
  role       = aws_iam_role.ecs_task.name
  policy_arn = aws_iam_policy.ecs_task_policy.arn
}

# ── AA-1182 (S296, S295 security audit SA-05 + SA-66): the CIS task role's data grants, named ─────────────────────────
# What the CIS code calls instead of the old S3 / GetSecretValue / Bedrock invoke on "*" (inventory with the code path
# per grant: docs/implementation-notes/AA-1182.md):
#   - S3: the bronze bucket (photos, uploads, docs/learn/ERD reads, retention archive, eval fixtures, batch inputs) and,
#     in the gold bucket, only the tenant backup prefix exports/tenants/ (AA-CIS-App services/tenant_backup/store.py,
#     catalogue.object_prefix); the gold bucket's published-tour and webhook objects are out of reach. ListBucket on
#     gold has no s3:prefix condition on purpose: S3 answers a GET/HEAD of a missing key with 404 only when the caller
#     may list the bucket, and that check carries no prefix, so a condition would turn the restore drill's
#     "object_missing" answer into AccessDenied. A listing returns key names only;
#   - the Booking supply-media read (AA-CIS-App services/supply_content/photos.py; the Booking bucket policy grants the
#     same read and denies every CIS write, booking_media.tf);
#   - Secrets: the names in var.runtime_secret_names, the LLM gateway's aa-llm/<env>/* and the tenant channel
#     credentials acp/cms/* + acp/social/* (written by ecs_task_policy);
#   - Bedrock: the providers in var.bedrock_invoke_providers on this account.
# The compliance evidence read lives in accounts/aa365/compliance_evidence.tf.
#
# Why a customer managed policy (6,144 characters of its own) and not inline statements: the eleven inline policies of
# this role shared one 10,240-character limit and rendered to about 9.8k without these grants (offline render
# 27/11/2026, lane notes); these grants (about 2.3k) would fail PutRolePolicy with LimitExceeded at apply, which a plan
# does not check. Guards: tools/terraform/tests/test_aa1182_tfstate_protection.py (no new inline policy on this role,
# policy size budget) and, since AA-1374, the plan-time size gate tools/terraform/iam_role_policies.py size.
#
# BOOTSTRAP OBJECT: the CI apply role has no iam:CreatePolicy / CreatePolicyVersion (cicd_crm.tf, cicd_sec.tf), so the
# policy is created, and later changed, by a local apply with the MFA admin profile (aa365-admin) from an up-to-date
# main checkout of accounts/aa365, BEFORE the CI apply of the change:
#   terraform plan / apply -target=module.ecs.aws_iam_policy.ecs_task_data_access
# The CI apply then attaches it (the task role carries the workload boundary, so AttachRolePolicy is allowed) and only
# after that narrows ecs_task_policy (depends_on above). Cost: 0 USD (IAM).
locals {
  cis_gold_backup_prefix = "exports/tenants/"
}

data "aws_iam_policy_document" "ecs_task_data_access" {
  statement {
    sid       = "CisBronzeObjectReadWrite"
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["arn:aws:s3:::${var.bronze_bucket_name}/*"]
  }

  statement {
    sid       = "CisGoldTenantBackupReadWrite"
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["arn:aws:s3:::${var.gold_bucket_name}/${local.cis_gold_backup_prefix}*"]
  }

  # AA-1480 slice 5b: a rejected photo's files carry the tag the photos CDN is denied on (modules/s3
  # DenyPhotosCdnReadRejected); an undo removes it (AA-CIS-App services/photos/reject_tag.py). Photo files only.
  statement {
    sid       = "TagRejectedPhotos"
    actions   = ["s3:GetObjectTagging", "s3:PutObjectTagging", "s3:DeleteObjectTagging"]
    resources = ["arn:aws:s3:::${var.bronze_bucket_name}/photos/*"]
  }

  statement {
    sid       = "CisBucketList"
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${var.bronze_bucket_name}", "arn:aws:s3:::${var.gold_bucket_name}"]
  }

  statement {
    sid       = "ReadCisRuntimeSecrets"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = local.cis_runtime_secret_arns
  }

  statement {
    sid       = "BedrockInvokeOwnAccountModels"
    actions   = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
    resources = local.cis_bedrock_invoke_arns
  }

  dynamic "statement" {
    for_each = var.booking_supply_media_bucket_name == "" ? [] : [var.booking_supply_media_bucket_name]
    content {
      sid       = "ReadBookingSupplyMedia"
      actions   = ["s3:GetObject"]
      resources = ["arn:aws:s3:::${statement.value}/*"]
    }
  }
}

resource "aws_iam_policy" "ecs_task_data_access" {
  name        = "${local.name_prefix}-ecs-task-data-access"
  description = "AA-1182: named S3, Secrets Manager and Bedrock grants of the CIS ECS task role. Local MFA apply only."
  policy      = data.aws_iam_policy_document.ecs_task_data_access.json

  tags = merge(var.tags, { Component = "security" }) # S271 tagging standard (FIN-03)
}

resource "aws_iam_role_policy_attachment" "ecs_task_data_access" {
  role       = aws_iam_role.ecs_task.name
  policy_arn = aws_iam_policy.ecs_task_data_access.arn
}

# AA-1090 R8 — the agency-domain job of the TripPlanner web (AA-CIS-App services/tenant_account/tp_edge.py). Least
# privilege (policy text policies/tripplanner_custom_domain.json.tftpl; tools/terraform/tests/test_aa1090_tp_custom_domain.py
# renders and checks it):
#   RequestCertificate      only in us-east-1, only with DNS validation, the job's tag and its three tag keys (ACM has
#                           no resource ARN before the request, so "*" with those conditions);
#   AddTagsToCertificate    us-east-1 certificates, only writing the job's tag with those keys (needed to tag at request);
#   Describe / Delete       only certificates carrying the job's tag (one per agency domain and the edge certificate);
#   Get / UpdateDistribution the TripPlanner agency distribution only (aliases + viewer certificate);
#   Deny                    tagging, untagging and deleting any certificate tagged ManagedBy = terraform (provider
#                           default_tags: every certificate of this root) and the listed protected certificates.
# Cost: 0 (IAM). Not merged by auto-merge: an IAM change gets its own review (repo convention).
# AA-1374: a customer managed policy attached to the task role (bootstrap object, local MFA apply; see ecs_task_policy).
resource "aws_iam_policy" "ecs_task_tripplanner_custom_domain" {
  count = local.tp_custom_domain_on ? 1 : 0

  name        = "${local.name_prefix}-ecs-task-tripplanner-custom-domain"
  description = "CIS ECS task role: the TripPlanner agency-domain job (ACM in us-east-1, the agency distribution). Local MFA apply only."
  policy = jsonencode(jsondecode(templatefile("${path.module}/policies/tripplanner_custom_domain.json.tftpl", {
    account_id          = element(split(":", var.tripplanner_agency_distribution_arn), 4)
    distribution_arn    = var.tripplanner_agency_distribution_arn
    tag_key             = local.tp_custom_domain_tag.key
    tag_value           = local.tp_custom_domain_tag.value
    tag_keys            = jsonencode(local.tp_custom_domain_tag_keys)
    protected_cert_arns = jsonencode(var.tripplanner_custom_domain_protected_cert_arns)
  })))

  tags = merge(var.tags, { Component = "security" }) # S271 tagging standard (FIN-03)
}

resource "aws_iam_role_policy_attachment" "ecs_task_tripplanner_custom_domain" {
  count = local.tp_custom_domain_on ? 1 : 0

  role       = aws_iam_role.ecs_task.name
  policy_arn = aws_iam_policy.ecs_task_tripplanner_custom_domain[0].arn
}

# AA-257 — GET /admin/infra/status (live ECS/RDS/NAT/ElastiCache health, aa-cis-dev-api's
# admin_pipeline.py) and the pre-existing GET /admin/metrics/spot-workers (built earlier,
# never actually granted this) both need read-only describe/list access this role has never
# had. Confirmed live before this PR: /admin/metrics/spot-workers has been returning
# AccessDeniedException on ecs:ListTasks in prod this whole time (degrades to zeros — no
# outage, but silently non-functional since it shipped).
#
# All Resource="*" — none of ecs:Describe*/List*, rds:DescribeDBInstances,
# ec2:DescribeInstances, elasticache:DescribeCacheClusters, or ecr:DescribeImages support
# resource-level ARN scoping in IAM (same constraint documented on the cloudwatch:PutMetricData
# statement above); every action here is describe/list/read-only, no write/delete verb in
# this statement, scoped to exactly the AWS API surface both endpoints' code actually calls.
#
# Deliberately opened as its own PR, NOT auto-merged — per the repo-wide "no self-added IAM
# via Terraform auto-merge" convention (same one AA-256's Cost Explorer ask hit), IAM changes
# get a manual look regardless of CI outcome.
#
# AA-1374: a customer managed policy attached to the task role (bootstrap object, local MFA apply; see ecs_task_policy).
resource "aws_iam_policy" "ecs_task_infra_status_readonly" {
  name        = "${local.name_prefix}-ecs-task-infra-status-readonly"
  description = "CIS ECS task role: read-only infrastructure status, cost, metrics, alarm catalogue and own log group search. Local MFA apply only."
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "ecs:DescribeServices",
          "ecs:DescribeTasks",
          "ecs:ListTasks",
          "ecs:DescribeTaskDefinition",
          "ecr:DescribeImages",
          "rds:DescribeDBInstances",
          "ec2:DescribeInstances",
          "elasticache:DescribeCacheClusters"
        ]
        Resource = "*"
      },
      # AA-623 — GET /admin/cost-explorer (aa-cis-dev-api's admin_llm_ops.py) reconciles the
      # External Spend page's token-derived cost estimate (AA-622) against real AWS billing.
      # Cost Explorer is IAM-global (no per-account/per-resource ARN scoping — same constraint
      # already documented on cloudwatch:PutMetricData above), and does not support
      # resource-level restriction on ce:GetCostAndUsage either, so Resource="*" here is the
      # only form AWS accepts, not a broadened grant. Read-only (Get*, no write/delete verb),
      # same class of statement as the ecs/rds/ec2/elasticache describes already in this
      # policy. Deliberately landed in its own PR per this file's own "no self-added IAM via
      # Terraform auto-merge" convention noted below — Nghiệp reviews/merges/applies by hand.
      {
        Effect   = "Allow"
        Action   = ["ce:GetCostAndUsage"]
        Resource = "*"
      },
      # AA-858 — GET /admin/overview/ops (AA-CIS-App api/services/ops_overview/) shows request / error / p95 /
      # throttle numbers per app (API Gateway aa-cis-dev-api + aa-booking-dev-api, Lambdas
      # aa-tripplanner-dev-browse/-assembly) and an "alarm firing" pill per app. Read-only, cached in Redis
      # (5 min), so a page view is not an API call. cloudwatch:GetMetricData has no resource-level permission
      # in IAM (Resource="*" is the only form AWS accepts; it returns metric values only). Cost: $0.01 per
      # 1,000 metrics requested, ~16 per cache miss, worst case ≈ $0.60/month.
      {
        Effect   = "Allow"
        Action   = ["cloudwatch:GetMetricData"]
        Resource = "*"
      },
      # DescribeAlarms (names, states, thresholds; free within the API free tier) supports the alarm ARN, so it is
      # scoped to this account's alarms in this region rather than "*". Not narrowed to per-prefix ARNs
      # (aa-cis-dev-*, aa-booking-dev-*, …): DescribeAlarms is a list call made with AlarmNamePrefix, and whether
      # IAM matches a prefix-pattern ARN for it is unverified; alarm:* also covers the aa-identity-dev-* /
      # aa-email-dev-* alarms if the overview adds them. No lambda:GetFunctionConfiguration (it returns env vars).
      {
        Effect   = "Allow"
        Action   = ["cloudwatch:DescribeAlarms"]
        Resource = "arn:aws:cloudwatch:${var.aws_region}:005097885195:alarm:*"
      },
      # AA-1003 R2 (DATA-01) — the daily KPI snapshot and the OPS-12 digest (worker, AA-CIS-App
      # services/reports/probes.py) read the `SCRIPT verdict` line of the nightly DB probes (tour liveness gate,
      # freshness probe) that the DB migrator task writes to this app's own log group (streams migrate/migrate/<task
      # id>). Read-only search on that one log group only: the ARN comes from the log group resource (no account ID
      # here), the bare form and the ":*" form both listed because IAM evaluates log-group actions against either.
      # No per-call charge (one paged query a day for the snapshot, one for the digest).
      # AA-1003 R4 part 2 — logs:DescribeLogStreams on the same group: the reader first lists the day's migrator
      # streams (newest last event first, 2-3 pages a day) and then searches only those streams by name; a search by
      # stream prefix alone scanned the api / worker streams too and timed out (18 s for 16 h on Dev, 30/10/2026).
      # AA-1171 (alerts catalogue P0, S287 decision D1): Platform > Alerts > Catalogue (AA-CIS-App
      # api/services/alerts_catalogue/) lists every alarm and SNS-notifying EventBridge rule with its App / Severity /
      # Component / Mutable tags. Read only, cached 5 minutes in Redis, free within the API free tier.
      # tag:GetResources has no resource-level permission (Resource "*" is the only form AWS accepts; it returns ARNs
      # and tags, never values); events:ListRules likewise. ListTagsForResource (the fallback when GetResources is
      # refused) and ListTargetsByRule (which topic a rule notifies) take the alarm / rule ARN, so they are scoped to
      # this account and region. No write verb: no TagResource (the Mutable tag must stay out of the app's reach), no
      # PutMetricAlarm (D2: Terraform is the only writer of alarm thresholds), no Budgets read (budgets are shown from
      # the Terraform docs output, D7).
      {
        Sid      = "AlertsCatalogueListRead"
        Effect   = "Allow"
        Action   = ["tag:GetResources", "events:ListRules"]
        Resource = "*"
      },
      {
        Sid    = "AlertsCatalogueScopedRead"
        Effect = "Allow"
        Action = ["cloudwatch:ListTagsForResource", "events:ListTargetsByRule", "events:ListTagsForResource"]
        Resource = [
          "arn:aws:cloudwatch:${var.aws_region}:005097885195:alarm:*",
          "arn:aws:events:${var.aws_region}:005097885195:rule/*",
        ]
      },
      {
        Sid      = "FilterOwnLogGroup"
        Effect   = "Allow"
        Action   = ["logs:FilterLogEvents", "logs:DescribeLogStreams"]
        Resource = [aws_cloudwatch_log_group.ecs.arn, "${aws_cloudwatch_log_group.ecs.arn}:*"]
      }
    ]
  })

  tags = merge(var.tags, { Component = "security" }) # S271 tagging standard (FIN-03)
}

resource "aws_iam_role_policy_attachment" "ecs_task_infra_status_readonly" {
  role       = aws_iam_role.ecs_task.name
  policy_arn = aws_iam_policy.ecs_task_infra_status_readonly.arn
}

# ── CloudWatch Log Group ──────────────────────────────────────
resource "aws_cloudwatch_log_group" "ecs" {
  name              = "/ecs/${local.name_prefix}"
  retention_in_days = 30 # AA-872 (S241 D-09): app logs 30 days

  tags = var.tags
}

# ── ECR Repository ────────────────────────────────────────────
# AA-869: IMMUTABLE. Deploy Dev pushes only dev-<sha> (AA-CIS-App, since AA-869), so a tag always
# names one image and a rollback to an older task-def revision gets exactly the image it ran.
resource "aws_ecr_repository" "api" {
  name                 = "${local.name_prefix}-api"
  image_tag_mutability = "IMMUTABLE"
  image_scanning_configuration {
    scan_on_push = true
  }
  tags = merge(var.tags, { Name = "${local.name_prefix}-api" })
}

resource "aws_ecr_lifecycle_policy" "api" {
  repository = aws_ecr_repository.api.name
  # AA-869: keep 30 deploy images (~1.5 days at the S241 deploy rate, so recent task-def revisions
  # still have their image for a rollback; estimated ~13 GB / +0.7 USD/month, measured 27-48 GB in November 2026,
  # 3.68 USD that month at 0.10 USD/GB-month, S299 cost history 4.8), expire
  # untagged layers after 7 days. The frozen :latest image also carries its dev-<sha> tag, so it
  # ages out with rule 2; the task definitions' :latest placeholder then names a missing tag, which
  # is harmless (services ignore task_definition; every deploy rewrites the image).
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 7 days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep the last 30 dev-<sha> deploy images"
        selection = {
          tagStatus     = "tagged"
          tagPrefixList = ["dev-"]
          countType     = "imageCountMoreThan"
          countNumber   = 30
        }
        action = { type = "expire" }
      },
    ]
  })
}

# ── AA-1173 (S307): read-only root filesystem ──────────────────
# accounts/aa365 ecs_readonly_rootfs.tf has the why and the rollout. The CIS image runs as root (no USER), so Fargate bind
# volumes (task ephemeral storage, created root:root 0755) are writable for it. Runtime write paths of the image
# (docs/implementation-notes/AA-1173.md, S307): /tmp only (tempfile: upload spools of python-multipart, the xlsx
# uploads, delivery range snapshots, tenant backup exports; ECS exec scripts and tools/ecs/ecsx_runner.py). A failed
# __pycache__ write under /app is ignored by Python. The SSM agent of ECS Exec writes /var/lib/amazon and
# /var/log/amazon.
# S308 check: no library of the image writes under HOME (/root) at run time (sentry-sdk and langfuse buffer in memory;
# xlsxwriter and python-multipart spool to tempfile, i.e. /tmp). An ECS exec script runs with cwd /app: it must write
# under /tmp only. Known writer outside /tmp: services/eval/regression.py --capture-itinerary-baseline (on-demand
# Eval Regression workflow) writes services/eval/baselines/ and fails with EROFS; follow-up in the CIS repo.
locals {
  readonly_root_volumes = ["tmp", "ecs-exec-var-lib-amazon", "ecs-exec-var-log-amazon"]

  readonly_root_container = {
    readonlyRootFilesystem = true
    mountPoints = [
      { sourceVolume = "tmp", containerPath = "/tmp", readOnly = false },
      { sourceVolume = "ecs-exec-var-lib-amazon", containerPath = "/var/lib/amazon", readOnly = false },
      { sourceVolume = "ecs-exec-var-log-amazon", containerPath = "/var/log/amazon", readOnly = false },
    ]
  }

  # Merged into each container definition: empty while the switch is off (same JSON as before, no new revision).
  api_readonly_root    = [for c in [local.readonly_root_container] : c if var.readonly_root_filesystem_api]
  worker_readonly_root = [for c in [local.readonly_root_container] : c if var.readonly_root_filesystem_worker]
}

# ── Task Definition ───────────────────────────────────────────
resource "aws_ecs_task_definition" "api" {
  family                   = "${local.name_prefix}-api"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = aws_iam_role.ecs_execution.arn
  task_role_arn            = aws_iam_role.ecs_task.arn

  dynamic "volume" {
    for_each = var.readonly_root_filesystem_api ? toset(local.readonly_root_volumes) : toset([])
    content {
      name = volume.value
    }
  }

  container_definitions = jsonencode([merge({
    name         = "api"
    image        = "${aws_ecr_repository.api.repository_url}:latest"
    essential    = true
    portMappings = [{ containerPort = 8000, protocol = "tcp" }]
    environment = concat([
      { name = "PORT", value = "8000" },
      { name = "ENVIRONMENT", value = var.environment },
      { name = "PROJECT", value = var.project },
      { name = "AWS_REGION", value = var.aws_region },
      { name = "STEP_FUNCTIONS_ARN", value = var.step_functions_arn },
      { name = "BRONZE_BUCKET", value = var.bronze_bucket_name },
      # AA-651 — the durable job runner now has its own ECS service (aws_ecs_service.worker
      # below). Turn OFF the API's in-process worker so jobs are claimed only by the worker
      # task, never double-claimed. (A single DB-wide advisory lock in queue.claim keeps the
      # per-kind caps exact even if both ran, but running jobs in the API process is exactly
      # the event-loop contention AA-651 removes — see api/main.py JOB_WORKER_IN_API.)
      { name = "JOB_WORKER_IN_API", value = "false" },
      ],
      local.ops_alert_mail_env,
      local.bedrock_satellite_env,
      local.place_shapes_env,
      local.segment_gc_env,
      local.place_pipeline_auto_env,
      local.erasure_env,
      local.llm_daily_probe_env,
      local.photos_cdn_env,
      local.tripplanner_revalidate_env,
      local.tp_custom_domain_env,
      local.redis_env,
      local.job_test_kinds_env,
    )
    secrets = concat([
      { name = "DATABASE_URL", valueFrom = var.secret_rds_arn },
      { name = "OPENAI_API_KEY", valueFrom = var.secret_openai_arn },
      # { name = "LANGFUSE_SECRET_KEY", valueFrom = var.secret_langfuse_arn },            # AA-23: removed
      { name = "ADMIN_SECRET", valueFrom = var.secret_admin_arn },
      { name = "JWT_SECRET", valueFrom = var.secret_jwt_arn },
      # { name = "LANGFUSE_PUBLIC_KEY", valueFrom = var.secret_langfuse_public_key_arn }, # AA-23: removed
      # { name = "LANGFUSE_HOST",       valueFrom = var.secret_langfuse_host_arn },        # AA-23: removed
      # ANTHROPIC_API_KEY: removed AA-518 — provisioned but 0 callers in app code (direct-Anthropic
      # calls never shipped; the app only ever calls Claude via the Bedrock satellite pattern,
      # AA-296/397). Secret aa-cis/dev/anthropic-key itself deleted from Secrets Manager same PR.
      { name = "DATAFORSEO_LOGIN", valueFrom = "${var.secret_dataforseo_arn}:login::" },
      { name = "DATAFORSEO_PASSWORD", valueFrom = "${var.secret_dataforseo_arn}:password::" },
      ],
      local.redis_secrets,
    )
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.ecs.name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = "api"
      }
    }
    healthCheck = {
      command     = ["CMD-SHELL", "curl -f http://localhost:8000/health || exit 1"]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 60
    }
    # AA-310 (AA-295 Direction 3) — SIGTERM→SIGKILL window. Fargate default is 30s, but the app's
    # shutdown needs: uvicorn finishing in-flight HTTP requests (LLM-backed endpoints run 15-30s)
    # + the lifespan drain of background jobs (asyncio.wait timeout=25, api/main.py) + pool/redis
    # close + CancelledError→mark_interrupted() on jobs still pending. 90s covers that with margin
    # and stays under both the Fargate cap (120s) and the FARGATE_SPOT 2-minute interruption notice
    # (the service runs weight-3 Spot). It does NOT let a run_tour job finish (p50 ~13 min, max ~38
    # min measured 24/09) — it only lets it be marked `interrupted` cleanly instead of SIGKILLed.
    # Clean shutdowns exit in ~0.1s, so this does not slow normal deploys.
    stopTimeout = 90
  }, local.api_readonly_root...)])

  tags = merge(var.tags, { Name = "${local.name_prefix}-api-task" })
}

# ── ECS Service ───────────────────────────────────────────────
resource "aws_ecs_service" "api" {
  name            = "${local.name_prefix}-api"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.api.arn
  desired_count   = var.service_desired_count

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

  deployment_minimum_healthy_percent = 50
  deployment_maximum_percent         = 200

  # AA-176 (scope item 2): a failed rolling deploy (new task never reaches healthy — bad image,
  # crashed startup, failing health check) used to just sit there consuming the deployment's
  # maximumPercent headroom indefinitely with no automatic rollback -- required a human to
  # notice and manually re-deploy the previous task definition revision. This does not touch
  # image tagging strategy (still :latest per this repo's own current convention -- see
  # AA-CIS-App CLAUDE.md "Image tag: always :latest" -- deliberately NOT changed here, that's
  # a separate, explicitly-conflicting decision this PR does not make) -- ECS's circuit
  # breaker triggers on deployment health regardless of tag scheme, and auto-rolls the SERVICE
  # back to the last-known-good task definition revision when the new deployment's tasks fail
  # to stabilize, closing the "nobody noticed, deploy just hangs broken" half of this gap on
  # its own.
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = var.private_subnet_ids
    security_groups  = [var.sg_api_id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = var.target_group_arn
    container_name   = "api"
    container_port   = 8000
  }

  enable_execute_command = true

  # AA-828: copy the service tags (App = "cis") onto every task it starts, so Fargate cost lands
  # under the App cost allocation tag. SERVICE, not TASK_DEFINITION: the AA-CIS-App deploy workflow
  # registers each new revision from `describe-task-definition` output, which carries no tags, so
  # the revisions that actually run are untagged. In-place UpdateService; running tasks keep their
  # old (empty) tags until the next deployment replaces them.
  propagate_tags = "SERVICE"

  lifecycle {
    ignore_changes = [desired_count, task_definition]
  }

  depends_on = [aws_iam_role_policy_attachment.ecs_execution]

  tags = merge(var.tags, { Name = "${local.name_prefix}-api-service" })
}

# ── Auto Scaling ──────────────────────────────────────────────
# S263 alert diet (AA-1025): the scalable targets stay (bounds for a manual scale), the CPU / memory target-tracking
# policies of the api and the worker are removed (8 TargetTracking-* alarms). Dev runs 1 api + 1 worker task.
# AA-859 (S240, sizing option A): max 10 -> 7 api tasks. The tenant pool goes from 1 to 2 connections per
# task (AA-CIS-App api/core/aa544_tenant_pool.py TENANT_POOL_MAX_SIZE), and 2 x 7 = 14 stays under the
# aa_app_user CONNECTION LIMIT 15 (CIS migration 234). Data standard C2.2/C2.3c: change this value only
# together with the tenant pool size and the C2.2 budget table. Dev runs 1 task, so the cap costs nothing.
# AA-838 D2 (first C8 capacity review, S256): 7 -> 3. With 7 tasks x the 10-connection main pool the C2.2
# worst case was 168 of the 135 ceiling (cis_app 100 of its limit 90), carried as an accepted overage. The
# review proposed shrinking the main pool to 5 instead, but its own gauge baseline (aa859_main_pool_gauge,
# 16-28/10/2026) shows one task's pool at 6-10 in use about ten times a day on ordinary admin traffic and at
# 10 with 3.9 s waits in the AA-859 burst: a pool of 5 would queue those and time the burst out (5 s
# acquire timeout). Autoscaling never went above 3 tasks since late September (scaling activity history),
# so capping the task count keeps today's per-task behaviour and brings the budget to 120 of 135
# (cis_app 60 of 90, aa_app_user 6 of 15); the two accepted overages are gone. Raise it again only with the C2.2 table and connection_budget.json.
resource "aws_appautoscaling_target" "api" {
  max_capacity       = 3
  min_capacity       = var.service_desired_count
  resource_id        = "service/${aws_ecs_cluster.main.name}/${aws_ecs_service.api.name}"
  scalable_dimension = "ecs:service:DesiredCount"
  service_namespace  = "ecs"

  tags = var.tags # S271: tagging standard (FIN-03)
}

# ============================================================
# AA-651 — Worker ECS service (durable job runner, own process)
# ============================================================
# Same image, execution role and TASK role as the api (so the Bedrock satellite trust and every
# secret grant still apply — the issue requires the invoker IAM unchanged). Differences from api:
#   - command override `python -m worker` (runs the job loop, not uvicorn)
#   - no portMappings, no healthCheck, no ALB target (not an HTTP service)
#   - stopTimeout 120s (the Fargate max): a worker drain releases running jobs back to the queue;
#     give it the full window (api uses 90s because it also fronts the ALB deregistration).
#   - its own `worker` log-stream prefix.
# Env/secrets mirror the api so a job handler has the identical runtime (DB, OpenAI, DataForSEO,
# Bedrock via the task role). JOB_WORKER_IN_API is irrelevant here (that flag only gates the API's
# in-process loop); the worker process always runs the loop.

resource "aws_ecs_task_definition" "worker" {
  family                   = "${local.name_prefix}-worker"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.worker_task_cpu
  memory                   = var.worker_task_memory
  execution_role_arn       = aws_iam_role.ecs_execution.arn
  task_role_arn            = aws_iam_role.ecs_task.arn

  dynamic "volume" {
    for_each = var.readonly_root_filesystem_worker ? toset(local.readonly_root_volumes) : toset([])
    content {
      name = volume.value
    }
  }

  container_definitions = jsonencode([merge({
    name      = "worker"
    image     = "${aws_ecr_repository.api.repository_url}:latest"
    essential = true
    command   = ["python", "-m", "worker"]
    environment = concat([
      { name = "ENVIRONMENT", value = var.environment },
      { name = "PROJECT", value = var.project },
      { name = "AWS_REGION", value = var.aws_region },
      { name = "STEP_FUNCTIONS_ARN", value = var.step_functions_arn },
      { name = "BRONZE_BUCKET", value = var.bronze_bucket_name },
      # AA-801 (S236): T2 judge with tenant score anchors (anchors: spread <= 1 on 9/9; brand-swap control:
      # brand_fit 7-8 -> 5.67). AA-1096 L6 (S279): the gate (brand_fit) and the T3 background facts switch (on) are
      # admin-editable settings now (CIS 412: cis.quality_modes.t2_judge_gate / .t3_background_facts); the worker no
      # longer reads T2_JUDGE_GATE or T3_BACKGROUND_FACTS, so neither is set here.
      { name = "T2_JUDGE_ANCHORS", value = "on" },
      # AA-993 G1: the drain window on SIGTERM (shared/jobs/worker.py). It must leave 15 s of the 120 s stopTimeout
      # below; a running job that does not finish in time is released (not counted while a newer revision is alive).
      { name = "JOB_WORKER_GRACE_SECONDS", value = "100" },
      ],
      local.ops_alert_mail_env,
      local.bedrock_satellite_env,
      local.place_shapes_env,
      local.segment_gc_env,
      local.place_pipeline_auto_env,
      local.erasure_env,
      local.t9_faq_filter_env,
      local.aa1049_w3_env,
      local.photos_cdn_env,
      local.s1_writer_env,
      local.llm_daily_probe_env,
      local.tripplanner_revalidate_env,
      local.tp_custom_domain_env,
      local.redis_env,
      local.job_test_kinds_env,
    )
    secrets = concat([
      { name = "DATABASE_URL", valueFrom = var.secret_rds_arn },
      { name = "OPENAI_API_KEY", valueFrom = var.secret_openai_arn },
      { name = "ADMIN_SECRET", valueFrom = var.secret_admin_arn },
      { name = "JWT_SECRET", valueFrom = var.secret_jwt_arn },
      { name = "DATAFORSEO_LOGIN", valueFrom = "${var.secret_dataforseo_arn}:login::" },
      { name = "DATAFORSEO_PASSWORD", valueFrom = "${var.secret_dataforseo_arn}:password::" },
      ],
      local.redis_secrets,
    )
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.ecs.name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = "worker"
      }
    }
    # The worker drains by releasing running jobs back to the queue on SIGTERM (shared.jobs.worker
    # shutdown). 120s = Fargate max, comfortably over the loop's grace_seconds (20s) + release.
    stopTimeout = 120
  }, local.worker_readonly_root...)])

  tags = merge(var.tags, { Name = "${local.name_prefix}-worker-task", Component = "worker" })
}

resource "aws_ecs_service" "worker" {
  name            = "${local.name_prefix}-worker"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.worker.arn
  desired_count   = var.worker_desired_count

  # Same Spot-weighted strategy as the api: the job runner tolerates interruption (a reaped job is
  # re-queued, S201), so running mostly on Spot is both safe and ~70% cheaper.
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

  deployment_minimum_healthy_percent = 50
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = var.private_subnet_ids
    security_groups  = [var.sg_worker_id]
    assign_public_ip = false
  }

  # No load_balancer block — the worker is not an HTTP service.

  enable_execute_command = true

  # AA-828: same as the api service: service tags (App = "cis") reach every task.
  propagate_tags = "SERVICE"

  # The App deploy workflow registers a new task def (new image) and points the service at it on
  # every push, so Terraform must not fight it on task_definition; desired_count is autoscaled.
  lifecycle {
    ignore_changes = [desired_count, task_definition]
  }

  depends_on = [aws_iam_role_policy_attachment.ecs_execution]

  tags = merge(var.tags, { Name = "${local.name_prefix}-worker-service", Component = "worker" })
}

# Worker scalable target: min = desired, max = worker_max_count (default 3). S263 alert diet (AA-1025): no
# target-tracking policy any more (each policy kept two CloudWatch alarms, 8 for api + worker, 0.80 USD/month, with
# the AlarmLow ones in ALARM all day). Dev runs one worker; a heavy wave raises the desired count by hand
# (root docs/ops/job-kinds.md). The target stays so those documented commands keep working and the per-kind DB-wide
# caps still bound real concurrency (a3_atomize stays 1).
resource "aws_appautoscaling_target" "worker" {
  max_capacity       = var.worker_max_count
  min_capacity       = var.worker_desired_count
  resource_id        = "service/${aws_ecs_cluster.main.name}/${aws_ecs_service.worker.name}"
  scalable_dimension = "ecs:service:DesiredCount"
  service_namespace  = "ecs"

  tags = merge(var.tags, { Component = "worker" }) # S271: tagging standard (FIN-03)
}
