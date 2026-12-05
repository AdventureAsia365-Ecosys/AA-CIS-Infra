# ============================================================
# RDS Module — AA-CIS PostgreSQL 15
# ============================================================

locals {
  name_prefix = "${var.project}-${var.environment}"
}

# -----------------------------------------------------------------------------
# AA-824 (S237 data review §5.1, decision E5): guardrails for the shared instance (CIS + TripPlanner
# + Booking). Custom parameter group instead of default.postgres15.
#
# Checked live on default.postgres15 (15/10/2026): shared_preload_libraries = pg_stat_statements,
# rds.force_ssl = 1 and track_io_timing = 1 are already the RDS system defaults. They are set here
# anyway so the group states them explicitly and a future engine default change cannot drop them
# silently. Every parameter below is dynamic except shared_preload_libraries and pg_stat_statements.max
# (both static; the second waits for the next planned reboot, AA-838 D13). Attaching a new group to the
# instance still needs one reboot to reach "in-sync", which the instance class change takes anyway (see
# apply_immediately).
# pg_stat_statements still needs CREATE EXTENSION in a CIS migration (not in this repo).
# -----------------------------------------------------------------------------
resource "aws_db_parameter_group" "main" {
  name        = "${local.name_prefix}-pg15"
  family      = "postgres15"
  description = "AA-824 guardrails for ${local.name_prefix}-db (slow-query log, lock waits, idle-in-transaction timeout)"

  # Log statements slower than 500 ms (ms).
  parameter {
    name  = "log_min_duration_statement"
    value = "500"
  }

  # The slow-query log runs on asyncpg prepared statements, so PostgreSQL would also log the bind
  # values ("DETAIL: parameters: $1 = ...") at full length by default (-1). Those can be Booking
  # customer PII or sign-in codes, and this log is exported to CloudWatch. 0 = log the statement
  # text only, never the bind values.
  parameter {
    name  = "log_parameter_max_length"
    value = "0"
  }

  # AA-1265: "terse" leaves DETAIL, HINT, QUERY and CONTEXT out of the server log. Those lines can carry row values
  # (a constraint error logs "DETAIL: Key (email)=(...) already exists" or "Failing row contains (...)"), and this log
  # is exported to CloudWatch, where erased tenant data would outlive the erasure promise. The client still receives
  # the full error. Dynamic and engine-default, so "immediate" applies it to new sessions with no reboot.
  parameter {
    name  = "log_error_verbosity"
    value = "terse"
  }

  parameter {
    name  = "log_lock_waits"
    value = "1"
  }

  # S241 D-08: one line per connection opened and closed (user, database, client host, session
  # length), so a DB session can be traced to a client. Both are dynamic and engine-default (not
  # system) on postgres15, so "immediate" applies them to new connections with no reboot and no
  # permanent plan diff (unlike the AA-832 parameters below). Lands in the exported postgresql log.
  parameter {
    name  = "log_connections"
    value = "1"
  }

  parameter {
    name  = "log_disconnections"
    value = "1"
  }

  # Kill sessions idle inside an open transaction for 60 s (ms). Default is 86400000 (24 h).
  parameter {
    name  = "idle_in_transaction_session_timeout"
    value = "60000"
  }

  # AA-832: track_io_timing and rds.force_ssl equal the engine defaults, so RDS stores them as
  # Source = system and always reads them back with apply_method "pending-reboot", whatever was sent.
  # With the provider default ("immediate") every plan showed a permanent in-place diff on this group.
  # Declaring what RDS returns makes the plan clean; both are dynamic and their values do not change,
  # so nothing waits for a reboot (instance ParameterApplyStatus stayed in-sync, checked 16/10/2026).
  parameter {
    name         = "track_io_timing"
    value        = "1"
    apply_method = "pending-reboot"
  }

  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }

  parameter {
    name         = "shared_preload_libraries"
    value        = "pg_stat_statements"
    apply_method = "pending-reboot"
  }

  # AA-838 D13 (first C8 capacity review, S255/S256): the statement table was full (4,928 of 5,000 kept, 1,466
  # deallocations in three weeks), so rare statements lost their history before a weekly C4.3 check could see
  # them. 10,000 entries cost a few MB of shared memory (shared_buffers is 516 MB on db.t4g.small). The
  # parameter is STATIC: it applies only at the next reboot, so "pending-reboot" is the only valid method.
  # Until that reboot the instance shows ParameterApplyStatus = pending-reboot and pg_settings still says 5000.
  # The reboot is a planned orchestrator step in a quiet window (all job tables idle, C5.5a), never part of
  # an apply. 5000 is the engine default (Source = engine-default), so this value reads back as "user".
  # AA-1267 (S305): 20,000. The 10,000 table was full again (9,876 kept on 30/11; 7,941 of them the RDS monitoring
  # login's own statements), so app statements were still evicted between weekly checks. Each entry is about 0.5 KB
  # of shared memory (texts live in a file), so the step costs ~5 MB of the 2 GiB. Applied with the same planned
  # reboot, then pg_stat_statements_reset(), so the next C4.3 probe measures new calls only.
  parameter {
    name         = "pg_stat_statements.max"
    value        = "20000"
    apply_method = "pending-reboot"
  }

  tags = merge(var.tags, {
    Name = "${local.name_prefix}-pg15"
  })
}

# RDS creates /aws/rds/instance/<id>/postgresql on the first export with no expiry; creating it
# first lets Terraform own the retention (var.log_retention_days: 365 by default, the security log class of AA-872;
# Dev passes 30 since AA-1265, because the log written before log_error_verbosity = terse can hold row values).
resource "aws_cloudwatch_log_group" "postgresql" {
  name              = "/aws/rds/instance/${local.name_prefix}-db/postgresql"
  retention_in_days = var.log_retention_days

  tags = merge(var.tags, {
    Name = "${local.name_prefix}-db-postgresql"
  })
}

resource "aws_db_instance" "main" {
  identifier        = "${local.name_prefix}-db"
  engine            = "postgres"
  engine_version    = "15.17"
  instance_class    = var.instance_class
  allocated_storage = var.allocated_storage
  # AA-824: storage autoscaling up to 100 GB (free until used). The provider ignores the
  # allocated_storage drift once RDS grows the volume.
  max_allocated_storage = var.max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name  = var.db_name
  username = var.db_username
  # AA-1182 (S297): RDS manages the master password in Secrets Manager (secret rds!db-<id>, JSON {username, password},
  # aws/secretsmanager key). Turning it on is an in-place ModifyDBInstance that RDS applies at once whatever
  # apply_immediately says, with no reboot and no downtime; RDS sets a new random master password at that moment, so
  # the old one stops working. No password argument and no TF_VAR_db_password from here on. Rotation schedule: the
  # aws_secretsmanager_secret_rotation below (the RDS default is every 7 days).
  manage_master_user_password = true

  db_subnet_group_name   = var.db_subnet_group_name
  vpc_security_group_ids = [var.sg_rds_id]
  parameter_group_name   = aws_db_parameter_group.main.name

  # AA-824: false = the class change and the parameter group attach wait for the maintenance
  # window (mon 04:00-05:00 UTC). The orchestrator may apply with -var to take the reboot now, in a
  # window where shared.job and booking.job are idle.
  apply_immediately = var.apply_immediately

  # Dev settings
  multi_az            = false
  publicly_accessible = false
  # AA-824: keep a final snapshot if the instance is ever deleted (deletion_protection is on too).
  skip_final_snapshot       = false
  final_snapshot_identifier = "${local.name_prefix}-db-final"
  copy_tags_to_snapshot     = true
  # S235 Phase 0 (AA-678): shared CIS + TripPlanner + Booking database. In-place modify
  # (ModifyDBInstance, no reboot, no replacement). A deliberate delete now needs this set back to
  # false in a reviewed PR first.
  deletion_protection = true

  # Backup. ADR 0019 d16 (S265, tech lead yes): 14 days for the pilot window; free up to the provisioned DB storage
  # in the region, then 0.095 USD per GB-month. The "under 1 USD a month" estimate was wrong: the 7 extra days add
  # ~41 GB, ~3.9 USD/month; charged backup in total ran 4-12 USD/month in November 2026 (S299 cost history 4.3).
  # In-place modify, no reboot.
  backup_retention_period = 14
  backup_window           = "03:00-04:00"
  maintenance_window      = "mon:04:00-mon:05:00"

  # Monitoring. AA-824: Performance Insights at the free tier (7 days). db.t3.micro also supports
  # it for PG 15.17 (describe-orderable-db-instance-options), but it ships with the t4g.small resize
  # (decision E5) so there is one reboot.
  performance_insights_enabled          = true
  performance_insights_retention_period = 7
  enabled_cloudwatch_logs_exports       = ["postgresql"]

  tags = merge(var.tags, {
    Name = "${local.name_prefix}-db"
  })

  # AA-267 / AA-1182: the state still holds the long-dead password of the pre-S93 era (never valid since S93; RDS owns
  # the password now). Keeping password ignored means the switch to manage_master_user_password plans without a
  # password diff (an update would otherwise send an empty MasterUserPassword next to ManageMasterUserPassword).
  lifecycle {
    ignore_changes = [password]
  }

  depends_on = [aws_cloudwatch_log_group.postgresql]
}

# AA-1182 (S297): the RDS-managed master secret rotates every var.master_password_rotation_days (180, tech lead S295)
# instead of the RDS default of 7 days. RDS owns the secret and its rotation function; Secrets Manager only takes the
# schedule (no rotation_lambda_arn for a managed secret). rotate_immediately = false: enabling the management already
# set a fresh password, so no second rotation right after the apply. Each RDS rotation changes the password without a
# restart; readers fetch the secret per run (DB Migrate) and no app logs in as the master.
# Two applies (review S297): provider 6.69.1 does not mark master_user_secret unknown when
# manage_master_user_password flips, so during the first plan it is still the empty list of the state and a [0] index
# fails the plan ("Invalid index"). count = length(...) is 0 in the apply that turns management on, and 1 from the
# next plan on, which then creates this schedule (the RDS default of 7 days is active in between).
resource "aws_secretsmanager_secret_rotation" "master" {
  count = length(aws_db_instance.main.master_user_secret)

  secret_id          = aws_db_instance.main.master_user_secret[0].secret_arn
  rotate_immediately = false

  rotation_rules {
    automatically_after_days = var.master_password_rotation_days
  }
}
