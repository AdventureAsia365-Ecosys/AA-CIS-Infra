# =============================================================================
# X1 plan S11 (AA-852, ADR 0004b decision 4): the DB migrator task definition, its two roles and the
# two new DSN secret containers. EXPAND only: nothing runs this family until S12 points DB Migrate,
# Schema Dump and the isolation probe at it (today they run as an override of the CIS api service's
# current task definition, under the CIS task role, which reads every secret).
#
# Image. Containers cannot override the image in run-task, and the CIS image tag changes on every
# deploy (immutable dev-<sha>, AA-869). So this revision carries the same ":latest" placeholder as the
# api and worker task definitions (modules/ecs/main.tf), and S12 does what DB Migrate does today in
# spirit, "run the image the api runs now": per run, read the api service's task definition image,
# register a revision of this family copied from the latest one with only containerDefinitions[0].image
# swapped, and run that revision by ARN (the AA-Booking deploy pattern, booking.tf). Terraform keeps
# tracking its own revision; extra revisions registered by the workflow are not drift. Apply-role
# needs for that: ecs:RegisterTaskDefinition (AmazonECS_FullAccess) and iam:PassRole on the two
# roles below (IAMRoleManageStack, aa-*-dev-*), both already granted.
#
# Command. The default command exits non-zero on purpose: every run supplies its own command in
# containerOverrides, and a run without one must not start the api server with a DB login.
#
# X1 S22 (AA-860): the container's DATABASE_URL is db_migrator's DSN (aa-cis/dev/db-migrator, LOGIN, NOCREATEROLE,
# member of every owner role, catalog_owner, cis_app and pg_read_all_stats; rl-002). DB Migrate runs each owner-dir
# file as the live owner of its anchor schema (XD8), DB Schema Dump and the isolation probe's catalog cells read as
# db_migrator. The master is no longer injected: db/run_migration.py reads it in the task, with the task role below,
# only for roles/ files, mode=set-password and mode=run-script. AA-1182 (S297): first the RDS-managed master secret of
# the instance (DescribeDBInstances -> MasterUserSecret, JSON {username, password}; db/owners.yaml master_db_instance),
# then, until the orchestrator deletes it, the old hand-kept DSN secret aa-cis/dev/rds (db/owners.yaml master_secret).
#
# Roles: names inside aa-*-dev-* and the workload boundary, so the CI apply role may create and pass
# them (cicd_split.tf DenyCreateRoleWithoutWorkloadBoundary, tf_managed_role_arns). No Bedrock, no
# ECS Exec (no ssmmessages), no S3 read (scripts and SQL arrive through presigned URLs).
#
# Cost: roles, task definition and security group are free; the two secrets ~$0.80/month.
# =============================================================================

locals {
  db_migrate_family    = "${local.name_prefix}-db-migrate"
  db_migrate_container = "migrate"

  # ⚠️ HAND EDIT (Nghiệp, VSCode) before merge: replace the placeholder below with the name of the DSN
  # environment variable that db/run_migration.py reads (main(): the value passed to connect(),
  # line ~1184). It is the same name as the FIRST entry of the api task definition's secrets list
  # (modules/ecs/main.tf), which db/schema_dump.py and db/isolation_probe.py read too.
  # Underscore env var names are never written by the agent (workspace rule). The precondition on
  # aws_ecs_task_definition.db_migrate fails `terraform plan` while the placeholder is still here.
  db_migrate_dsn_env_name = "DATABASE_URL"

  # Secret ARN pattern of a secret Terraform does not manage (Secrets Manager appends "-" + 6 chars).
  secret_arn_prefix = "arn:aws:secretsmanager:${var.aws_region}:${var.account_id}:secret:"

  # DSN secrets the task itself reads with boto3: the master (X1 S22: the runner's in-task master
  # login for roles/ files, set-password and run-script; the probe's CIS-runtime cell if the api ever
  # ran on it again), the tenant pool, the two X1 logins (probe logins, set-password), and the Booking /
  # TripPlanner runtime logins (probe logins).
  # AA-1182 (S297): the master is the RDS-managed secret. Its exact ARN (module.rds.master_user_secret_arn) is null in
  # the apply that turns management on and is added from the next apply on (compact drops the null); statement
  # ReadManagedMasterSecret below grants the same secret from the first apply on, by name pattern + instance tag, so
  # DB Migrate can read the new password the moment RDS sets it. The old DSN secret aa-cis/<env>/rds stays readable by
  # its ARN pattern only (no data source), so the orchestrator can delete it after the switch is verified without
  # breaking a plan. Drop the pattern line in the clean-up PR.
  db_migrate_task_secret_arns = compact([
    module.rds.master_user_secret_arn,
    "${local.secret_arn_prefix}${var.project}/${var.environment}/rds-??????",
    "${local.secret_arn_prefix}${var.project}/${var.environment}/rds-app-user-??????",
    aws_secretsmanager_secret.rds_cis_app.arn,
    aws_secretsmanager_secret.db_migrator.arn,
    module.environment.booking_database_url_secret_arn,
    module.environment.tripplanner_db_secret_arn,
    module.environment.crm_db_secret_arn, # AA-932: crm_app set-password + isolation probe login
  ])

  # The only S3 write a migrator task makes itself: db/schema_dump.py put_object of
  # db-schema-dump/<run id>/schema.json (db-schema-dump.yml DUMP_KEY). The probe returns its result
  # through the task log (PROBE lines), not S3, so it gets no S3 grant. Workflow-side copies
  # (db-schema-dump/latest.json, uploads of runner/SQL) use the CI role, not this one.
  db_migrate_s3_put_arns = [
    "${module.s3.bronze_bucket_arn}/db-schema-dump/*",
  ]
}

# -----------------------------------------------------------------------------
# Secret containers (no value in Terraform). Same pattern as booking_db (booking.tf): Nghiệp writes
# the DSN in the Console (XD2 / SEC-2), so Terraform never holds or reads it. Deliberately NOT the
# tripplanner_db pattern (REPLACE_ME version + ignore_changes): an aws_secretsmanager_secret_version
# is read on every refresh, so it would have to join local.tf_plan_secret_arns (cicd_split.tf,
# bootstrap = human MFA apply) and the read-only plan role would then read two DSNs.
# Under aa-cis/dev/* so the CIS execution role's existing pattern can inject rds-cis-app in S18.
# -----------------------------------------------------------------------------
resource "aws_secretsmanager_secret" "rds_cis_app" {
  name                    = "${var.project}/${var.environment}/rds-cis-app"
  description             = "X1 (AA-852/AA-860): DSN of LOGIN role cis_app, the CIS api + worker runtime (S18). Value set by hand in the Console (S17), then DB Migrate mode=set-password."
  recovery_window_in_days = var.environment == "dev" ? 0 : 30
  tags                    = merge(local.common_tags, { Component = "db", DataClassification = "restricted" })
}

resource "aws_secretsmanager_secret" "db_migrator" {
  name                    = "${var.project}/${var.environment}/db-migrator"
  description             = "X1 (AA-852): DSN of LOGIN role db_migrator, the DB Migrate login from S22. Value set by hand in the Console (S20/S22), then DB Migrate mode=set-password."
  recovery_window_in_days = var.environment == "dev" ? 0 : 30
  tags                    = merge(local.shared_tags, { Component = "db", DataClassification = "restricted" })
}

# -----------------------------------------------------------------------------
# Roles
# -----------------------------------------------------------------------------
data "aws_iam_policy_document" "db_migrate_assume" {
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

resource "aws_iam_role" "db_migrate_execution" {
  name                 = "${local.db_migrate_family}-execution-role"
  permissions_boundary = aws_iam_policy.workload_boundary.arn
  assume_role_policy   = data.aws_iam_policy_document.db_migrate_assume.json
  tags                 = merge(local.shared_tags, { Component = "db" })

  depends_on = [time_sleep.wait_for_iam_propagation]
}

# ECS agent: pull the CIS image, write stream prefix "migrate" of the CIS log group, inject the
# DB Migrate login's DSN. X1 S22: aa-cis/dev/db-migrator only (was the master, aa-cis/dev/rds, S11..S21),
# switched together with the task definition's secrets entry below (plan S22, H6).
# AmazonECSTaskExecutionRolePolicy is NOT attached (ECR pull on every repo, logs on every group).
resource "aws_iam_role_policy" "db_migrate_execution" {
  name = "${local.db_migrate_family}-execution"
  role = aws_iam_role.db_migrate_execution.id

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
        Sid      = "EcrPullCisRepo"
        Effect   = "Allow"
        Action   = ["ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage"]
        Resource = module.ecs.ecr_repository_arn
      },
      {
        Sid      = "WriteMigrateLogStreams"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${module.ecs.log_group_arn}:log-stream:${local.db_migrate_container}/*"
      },
      {
        Sid      = "InjectMigratorDsn"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = [aws_secretsmanager_secret.db_migrator.arn]
      },
    ]
  })
}

resource "aws_iam_role" "db_migrate_task" {
  name                 = "${local.db_migrate_family}-task-role"
  permissions_boundary = aws_iam_policy.workload_boundary.arn
  assume_role_policy   = data.aws_iam_policy_document.db_migrate_assume.json
  tags                 = merge(local.shared_tags, { Component = "db" })

  depends_on = [time_sleep.wait_for_iam_propagation]
}

resource "aws_iam_role_policy" "db_migrate_task" {
  name = "${local.db_migrate_family}-task"
  role = aws_iam_role.db_migrate_task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadDsnSecrets"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = local.db_migrate_task_secret_arns
      },
      {
        # AA-1182 (review S297): the RDS-managed master secret, known at plan time. RDS names it rds!db-<uuid> and tags
        # it aws:rds:primaryDBInstanceArn = the instance ARN, so this reads only the secret of aa-cis-<env>-db, from the
        # moment the first apply turns management on (the exact ARN joins ReadDsnSecrets from the second apply on).
        Sid      = "ReadManagedMasterSecret"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = "${local.secret_arn_prefix}rds!db-*"
        Condition = {
          StringEquals = { "secretsmanager:ResourceTag/aws:rds:primaryDBInstanceArn" = module.rds.db_arn }
        }
      },
      {
        # AA-1182: the runner finds the RDS-managed master secret through the instance (MasterUserSecret.SecretArn),
        # so no secret name or ARN has to reach the task (its definition carries no plain environment).
        Sid      = "DescribeMasterInstance"
        Effect   = "Allow"
        Action   = ["rds:DescribeDBInstances"]
        Resource = module.rds.db_arn
      },
      {
        Sid      = "PutSchemaDump"
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = local.db_migrate_s3_put_arns
      },
    ]
  })
}

# -----------------------------------------------------------------------------
# Task definition (0.25 vCPU / 0.5 GB, container "migrate", log stream migrate/migrate/<task id>).
# -----------------------------------------------------------------------------
resource "aws_ecs_task_definition" "db_migrate" {
  family                   = local.db_migrate_family
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.db_migrate_execution.arn
  task_role_arn            = aws_iam_role.db_migrate_task.arn

  # AA-1173 (S307, ecs_readonly_rootfs.tf): with local.db_migrate_readonly_root the container runs on a read-only root
  # filesystem and /tmp is a bind volume (task ephemeral storage). migrator-task.sh copies the whole revision, volumes
  # included, and only swaps the image.
  dynamic "volume" {
    for_each = local.db_migrate_readonly_root ? toset(["tmp"]) : toset([])
    content {
      name = volume.value
    }
  }

  container_definitions = jsonencode([merge({
    name      = local.db_migrate_container
    image     = "${module.ecs.ecr_repository_url}:latest" # placeholder; S12 swaps in the api's image per run
    essential = true
    command   = ["python3", "-c", "raise SystemExit('aa-cis-dev-db-migrate: the command is supplied per run (containerOverrides)')"]
    # ⚠️ HAND EDIT: the name comes from local.db_migrate_dsn_env_name (top of this file), which
    # Nghiệp edits by hand; it must be the DSN variable db/run_migration.py reads.
    # X1 S22 (H6, edited by the agent with Nghiệp's OK in S244): valueFrom = db_migrator's DSN, not the master's.
    secrets = [
      { name = local.db_migrate_dsn_env_name, valueFrom = aws_secretsmanager_secret.db_migrator.arn },
    ]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = module.ecs.log_group_name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = local.db_migrate_container
      }
    }
  }, local.db_migrate_readonly_root_container...)])

  tags = merge(local.shared_tags, { Name = "${local.db_migrate_family}-task", Component = "db" })

  lifecycle {
    # Merge gate for the hand edit above: ECS accepts any env name, so without this an unedited
    # placeholder would apply cleanly and only fail in S12 as a missing-DSN error inside the task.
    precondition {
      condition     = !startswith(local.db_migrate_dsn_env_name, "__NGHIEP")
      error_message = "db_migrator.tf: local.db_migrate_dsn_env_name is still the placeholder. Nghiệp: set it by hand (VSCode) to the DSN env var name db/run_migration.py reads, then re-run plan."
    }
  }
}

output "db_migrate_task_definition_arn" {
  value = aws_ecs_task_definition.db_migrate.arn
}

output "db_migrate_security_group_id" {
  value = aws_security_group.db_migrate.id
}
