# =============================================================================
# AA-1440 — CRM one-off read task: the path that replaces ECS exec into aa-crm-dev-api for the agent's read-only
# checks (tour-sync CRM checks, data checks through tools/db/q.sh and tools/ecs/ecsx.sh in task mode).
#
# An ECS exec session into the CRM API runs with the task role: the CRM data key (every agency's envelope keys), the
# mail OAuth secret, the documents / audit / ingest buckets, SES and Bedrock. That is how an exec session can read every
# agency mailbox and message (mail audit 17/12). This family runs the same CRM image as a one-off task instead:
#   - NO task role: the container has no AWS credentials at all (no KMS, no S3, no SES, no Secrets Manager), so an
#     encrypted value read from the database stays ciphertext and no mailbox can be reached;
#   - the only secret injected is DATABASE_URL (crm_app); the root tool (tools/ecs/ecsx_task_runner.py) also opens
#     every session of the script read-only (default_transaction_read_only=on, defence in depth, not a DB role);
#   - the script and the runner arrive through presigned S3 GET URLs (as DB Migrate, db_migrator.tf), the output
#     goes to the CRM log group under the stream prefix "ops-read" (30 days, AA-872) and the tool copies it to
#     .tmp-session/ecsx/ on the workstation;
#   - read-only root filesystem, worker off, 256 CPU / 512 MiB, ARM64 like the API.
#
# The image follows the API: AA-Partner deploy-dev.yml registers a revision of this family with the image it just
# deployed (the same copy-the-latest-revision rule as the API family, so a change here reaches the task on the next
# CRM deploy). Until the first such deploy the family names the never-pushed `bootstrap` tag and a run fails to pull.
# Who may start it: the admin profiles (aa365-sso, the default profile of the root tool). The agent session role
# (aa365-agent) gets no RunTask here: its DenyDangerous statement denies every iam:PassRole, and carving one out changes
# the agent's fence (the tech lead's call, implementation notes AA-1440). The execution role is the API's (it may read more CRM secrets, but only this definition decides what
# is injected, and the container never holds the execution role's credentials).
# =============================================================================

locals {
  crm_ops_read_family           = "${local.crm_name_prefix}-ops-read"
  crm_ops_read_container        = "ops-read"
  crm_ops_read_task_def_pattern = "arn:aws:ecs:${var.aws_region}:${var.account_id}:task-definition/${local.crm_ops_read_family}:*"
  crm_ops_read_tags             = merge(local.crm_tags, { Component = "jobs", Issue = "AA-1440" })
}

resource "aws_ecs_task_definition" "crm_ops_read" {
  family                   = local.crm_ops_read_family
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.crm_ecs_execution.arn
  # No task_role_arn on purpose: see the header.

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "ARM64"
  }

  container_definitions = jsonencode([{
    name      = local.crm_ops_read_container
    image     = "${aws_ecr_repository.crm_api.repository_url}:bootstrap"
    essential = true
    # Read-only root from the start (AA-1173 pattern without a switch: no ECS Exec, so no SSM agent paths); /tmp is the
    # same 64 MiB tmpfs as the API's for a library spool.
    readonlyRootFilesystem = true
    linuxParameters        = { tmpfs = [local.readonly_root_tmpfs_tmp_python] }
    # The tool always overrides the command (the bootstrap that fetches and checks the runner); this default only
    # makes a run started without it end at once instead of serving the API.
    command = ["python", "-c", "import sys; sys.exit('ops-read: start it with tools/ecs/ecsx.sh (task mode)')"]
    environment = [
      { name = "ENVIRONMENT", value = var.environment },
      { name = "DB_SSL", value = "require" },
      { name = "WORKER_ENABLED", value = "false" },
      { name = "PYTHONDONTWRITEBYTECODE", value = "1" },
    ]
    secrets = [
      { name = "DATABASE_URL", valueFrom = aws_secretsmanager_secret.crm_db.arn },
    ]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.crm_api.name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = local.crm_ops_read_container
      }
    }
    stopTimeout = 10
  }])

  tags = local.crm_ops_read_tags
}

output "crm_ops_read_family" {
  description = "AA-1440: the CRM one-off read task family (tools/ecs/ecsx.sh task mode)."
  value       = aws_ecs_task_definition.crm_ops_read.family
}
