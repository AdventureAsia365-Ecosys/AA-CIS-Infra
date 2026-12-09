"""AA-1269 (S309, tech lead decision D7, option A): offline guards for the weekly RDS copy to a second region.

1. Behind a flag: off in code, on in terraform.tfvars; every resource of rds_backup_dr.tf is counted on it, except the
   role, its policy and the vaults, counted on the flag OR rds_backup_dr_keep_role (on in tfvars) so a turn-off keeps
   the role AWS Backup deletes the expiring recovery points as (two-step turn-off, file header).
2. AWS Backup: one plan, one weekly rule into a us-west-1 vault, one copy_action into a us-west-2 vault (the aws.us_west_2
   provider); both lifecycles are variables, the copy one 8..30 days and never above the backup ceiling variable
   (root DM-9.7); no vault lock (option B was not chosen); no customer managed key (the copy lands on the target
   region's aws/rds key, see the file header); the selection names only the RDS instance.
3. The RDS instance itself is not touched (the Terraform Plan guard refuses aws_db_instance changes).
4. The AWS Backup service role: workload boundary, trust backup.amazonaws.com from this account only, least privilege
   (no wildcard action, nothing outside RDS snapshots of this instance / the awsbackup:* snapshots, the two vaults and
   the two regions; never a restore, a ModifyDBInstance or a delete of a non-AWS-Backup snapshot).
5. Failure alert: an aa-sec-<env>-* rule (the prefix the topic policy and the CI grant already admit) on failed /
   aborted / expired backup jobs and failed / aborted copy jobs of the DR vault, ticket severity, runbook link, alerts
   topic target; a us-west-2 forward rule through the existing forwarder role.
6. CI apply grants (bootstrap, cicd_crm.tf): vault, plan and selection management scoped to the rds-dr vaults and the
   source-region plans, the vault storage mount, the aws/backup key by alias; no recovery point delete, restore, vault
   lock or vault access policy.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1269_rds_backup_dr.py
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
DR = (AA365 / "rds_backup_dr.tf").read_text(encoding="utf-8")
TFVARS = (AA365 / "terraform.tfvars").read_text(encoding="utf-8")
CRM = (AA365 / "cicd_crm.tf").read_text(encoding="utf-8")
EXPIRY = (AA365 / "rds_snapshot_expiry.tf").read_text(encoding="utf-8")
ALL_TF = "\n".join(p.read_text(encoding="utf-8") for p in sorted(ROOT.glob("**/*.tf")) if ".terraform" not in p.parts)


def _code(text: str) -> str:
    return re.sub(r"(?m)^\s*#.*$", "", text)


def _block(text: str, opener: str) -> str:
    m = re.search(rf"^{re.escape(opener)} \{{", text, re.M)
    assert m, f"{opener} not found"
    body = text[m.end():]
    end = re.search(r"^\}", body, re.M)
    return body[: end.start()]


def _statements(doc: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for part in re.split(r"^  statement \{", doc, flags=re.M)[1:]:
        sid = re.search(r'sid\s*=\s*"([^"]+)"', part)
        assert sid, "every statement names a sid"
        out[sid.group(1)] = part
    return out


def _default(var: str) -> str:
    body = _block(DR, f'variable "{var}"')
    m = re.search(r"(?m)^\s*default\s*=\s*(.+)$", body)
    assert m, f"{var} has a default"
    return m.group(1).strip()


class FlagTest(unittest.TestCase):
    def test_off_in_code_on_in_tfvars(self):
        self.assertEqual(_default("rds_backup_dr_enabled"), "false")
        self.assertRegex(TFVARS, r"(?m)^rds_backup_dr_enabled\s*=\s*true\s*$")
        self.assertIn("rds_dr_on        = var.rds_backup_dr_enabled", DR)

    # Counted on rds_dr_keep (the flag OR rds_backup_dr_keep_role), never on the plan flag alone: AWS Backup deletes an
    # expired RDS recovery point as this role; without it the points stay EXPIRED and billed with no end (DM-9.7).
    KEPT = {("aws_backup_vault", "rds_dr_source"), ("aws_backup_vault", "rds_dr_copy"),
            ("aws_iam_role", "rds_dr_backup"), ("aws_iam_role_policy", "rds_dr_backup")}

    def test_every_resource_is_counted_on_the_flag(self):
        code = _code(DR)
        resources = re.findall(r'(?m)^resource "([^"]+)" "([^"]+)" \{', code)
        self.assertGreaterEqual(len(resources), 10)
        self.assertTrue(self.KEPT <= set(resources))
        for kind, name in resources:
            body = _block(code, f'resource "{kind}" "{name}"')
            flag = "rds_dr_keep" if (kind, name) in self.KEPT else "rds_dr_on"
            self.assertRegex(body, rf"(?m)^\s*count\s*=\s*local\.{flag} \? 1 : 0$", f"{kind}.{name}")

    def test_role_and_vaults_outlive_the_plan(self):
        self.assertIn("rds_dr_keep      = var.rds_backup_dr_enabled || var.rds_backup_dr_keep_role", DR)
        self.assertEqual(_default("rds_backup_dr_keep_role"), "false")
        # Set in tfvars now, so turning rds_backup_dr_enabled off alone never takes the role with it.
        self.assertRegex(TFVARS, r"(?m)^rds_backup_dr_keep_role\s*=\s*true\s*$")
        role = _block(_code(DR), 'resource "aws_iam_role" "rds_dr_backup"')
        self.assertNotIn("rds_dr_on", role)
        self.assertIn("TURNING IT OFF (two steps)", DR)
        self.assertIn("list-recovery-points-by-backup-vault", DR)


class PlanTest(unittest.TestCase):
    plan = _block(DR, 'resource "aws_backup_plan" "rds_dr"')

    def test_weekly_rule_with_copy_to_second_region(self):
        self.assertIn("target_vault_name = aws_backup_vault.rds_dr_source[0].name", self.plan)
        self.assertIn("schedule          = var.rds_backup_dr_schedule", self.plan)
        self.assertIn("destination_vault_arn = aws_backup_vault.rds_dr_copy[0].arn", self.plan)
        self.assertEqual(self.plan.count("copy_action {"), 1)
        self.assertEqual(_default("rds_backup_dr_schedule"), '"cron(0 5 ? * SUN *)"')
        copy_vault = _block(DR, 'resource "aws_backup_vault" "rds_dr_copy"')
        self.assertIn("provider = aws.us_west_2", copy_vault)
        source_vault = _block(DR, 'resource "aws_backup_vault" "rds_dr_source"')
        self.assertNotIn("provider", source_vault)

    def test_retention_windows(self):
        self.assertRegex(self.plan, r"delete_after = var\.rds_backup_dr_source_retention_days")
        self.assertRegex(self.plan, r"delete_after = var\.rds_backup_dr_copy_retention_days")
        self.assertEqual(_default("rds_backup_dr_copy_retention_days"), "14")
        self.assertEqual(_default("rds_backup_dr_source_retention_days"), "1")
        validation = _block(DR, 'variable "rds_backup_dr_copy_retention_days"')
        self.assertIn(">= 8", validation)
        self.assertIn("<= 30", validation)
        # Never above the backup ceiling variable of the snapshot expiry (root DM-9.7).
        self.assertIn("var.rds_backup_dr_copy_retention_days <= var.rds_backup_copy_max_age_days", self.plan)
        ceiling = re.search(r'variable "rds_backup_copy_max_age_days" \{.*?default\s*=\s*(\d+)', EXPIRY, re.S)
        self.assertLessEqual(14, int(ceiling.group(1)))

    def test_no_vault_lock_and_no_customer_key(self):
        code = _code(ALL_TF)
        self.assertNotIn("aws_backup_vault_lock_configuration", code)
        self.assertNotIn("aws_backup_vault_policy", _code(DR))
        for name in ("rds_dr_source", "rds_dr_copy"):
            self.assertNotIn("kms_key_arn", _block(DR, f'resource "aws_backup_vault" "{name}"'))
        self.assertNotIn("force_destroy", _code(DR))

    def test_selection_is_the_instance_only(self):
        sel = _block(DR, 'resource "aws_backup_selection" "rds_dr"')
        self.assertIn("resources    = [module.rds.db_arn]", sel)
        self.assertNotIn("selection_tag", sel)
        self.assertNotIn("condition", sel)

    def test_rds_instance_untouched(self):
        code = _code(DR)
        self.assertNotIn("aws_db_instance", code.replace("aws_db_instance_automated_backups_replication", ""))
        self.assertNotIn("aws_db_instance_automated_backups_replication", code)

    def test_tags(self):
        self.assertIn('Component = "db", Issue = "AA-1269", DataClassification = "restricted"', DR)
        self.assertIn("merge(local.shared_tags,", DR)


class RoleTest(unittest.TestCase):
    role = _block(DR, 'resource "aws_iam_role" "rds_dr_backup"')
    trust = _block(DR, 'data "aws_iam_policy_document" "rds_dr_assume"')
    stmts = _statements(_block(DR, 'data "aws_iam_policy_document" "rds_dr_backup"'))

    def test_boundary_and_trust(self):
        self.assertIn("permissions_boundary = aws_iam_policy.workload_boundary.arn", self.role)
        self.assertIn('name                 = "${local.rds_dr_prefix}-backup"', self.role)  # aa-cis-dev-rds-dr-backup
        self.assertIn('identifiers = ["backup.amazonaws.com"]', self.trust)
        self.assertIn('variable = "aws:SourceAccount"', self.trust)

    def test_least_privilege(self):
        self.assertEqual(set(self.stmts), {
            "RdsDescribe", "RdsSnapshotThisInstance", "RdsCopyAndExpireBackupSnapshots", "BackupVaults",
            "BackupCopyFrom", "BackupTagRecoveryPoints", "KmsDescribe", "KmsGrantForAwsResource", "TagRead",
        })
        joined = "\n".join(self.stmts.values())
        for verb in ("rds:ModifyDBInstance", "rds:Restore", "rds:DeleteDBInstance", "backup:StartRestoreJob",
                     "backup:DeleteRecoveryPoint", "kms:Decrypt", "iam:"):
            self.assertNotIn(verb, joined)
        self.assertNotRegex(joined, r'actions\s*=\s*\[[^\]]*"[a-z-]+:\*"')
        # Writes on snapshots only on the awsbackup:* snapshots of the two regions; the snapshot of this one instance.
        self.assertIn("resources = local.rds_dr_snapshots", self.stmts["RdsCopyAndExpireBackupSnapshots"])
        self.assertIn("concat([module.rds.db_arn], local.rds_dr_snapshots)", self.stmts["RdsSnapshotThisInstance"])
        self.assertIn('snapshot:awsbackup:*"]', DR)
        self.assertIn("resources = local.rds_dr_vaults", self.stmts["BackupVaults"])
        self.assertIn('"kms:GrantIsForAWSResource"', self.stmts["KmsGrantForAwsResource"])
        # Resource "*" only for the reads and CopyFromBackupVault (read side of a copy; the target is BackupVaults).
        for sid, body in self.stmts.items():
            if 'resources = ["*"]' in body:
                self.assertIn(sid, {"RdsDescribe", "TagRead", "BackupCopyFrom"})


class AlertTest(unittest.TestCase):
    rule = _block(DR, 'resource "aws_cloudwatch_event_rule" "rds_dr_failed"')
    target = _block(DR, 'resource "aws_cloudwatch_event_target" "rds_dr_failed"')

    def test_rule(self):
        self.assertIn('name          = "${local.sec_prefix}-rds-dr-failed"', self.rule)
        self.assertIn("local.alert_tags.ticket", self.rule)
        self.assertIn("${local.runbook_suffix.restore_pitr}", self.rule)
        self.assertIn('"Backup Job State Change"', DR)
        self.assertIn('state           = ["FAILED", "ABORTED", "EXPIRED"]', DR)
        self.assertIn('"Copy Job State Change"', DR)
        self.assertIn("sourceBackupVaultArn = [aws_backup_vault.rds_dr_source[0].arn]", DR)

    def test_target(self):
        self.assertIn("arn       = aws_sns_topic.alerts.arn", self.target)
        self.assertIn("${local.runbook_suffix.restore_pitr}", self.target)

    def test_template_reads_only_quote_free_fields(self):
        # EventBridge does not escape input-path values inside the quoted template; AWS's failed-job events quote text
        # in detail.statusMessage, which would make the SNS input invalid JSON and lose the mail.
        paths = dict(re.findall(r'(?m)^\s*(\w+)\s*=\s*"(\$\.[^"]+)"', _code(self.target)))
        self.assertEqual(
            set(paths.values()),
            {"$.detail-type", "$.detail.state", "$.detail.backupJobId", "$.detail.copyJobId", "$.time", "$.region"},
        )
        self.assertNotIn("statusMessage", _code(self.target))
        template = re.search(r'(?m)^\s*input_template\s*=\s*(.+)$', self.target).group(1)
        for var in re.findall(r"<(\w+)>", template):
            self.assertIn(var, paths, f"template variable <{var}> has an input path")

    def test_template_points_at_the_rerun_procedure(self):
        # AWS Backup has no "run the plan now": an on-demand job skips the copy action, so the mail names the runbook
        # section that re-runs both steps with lifecycles.
        self.assertIn("'Re-run a missed weekly copy'", self.target)
        self.assertNotIn("on-demand run of the plan", self.target)

    def test_forward_from_second_region(self):
        rule = _block(DR, 'resource "aws_cloudwatch_event_rule" "rds_dr_forward_usw2"')
        target = _block(DR, 'resource "aws_cloudwatch_event_target" "rds_dr_forward_usw2"')
        self.assertIn("provider = aws.us_west_2", rule)
        self.assertIn('name        = "${local.sec_prefix}-rds-dr-forward"', rule)
        self.assertIn("role_arn  = aws_iam_role.sec_forwarder.arn", target)
        self.assertIn(":event-bus/default", target)


class CiGrantTest(unittest.TestCase):
    stmts = _statements(_block(CRM, 'data "aws_iam_policy_document" "tf_apply_crm"'))

    def test_grants_present_and_scoped(self):
        manage = self.stmts["BackupDrManage"]
        self.assertIn("backup-vault:${local.name_prefix}-rds-dr-*", manage)
        self.assertIn("backup-plan:*", manage)
        self.assertEqual(self.stmts["BackupDrVaultStorage"].count("backup-storage:MountCapsule"), 1)
        key = self.stmts["BackupDrVaultKey"]
        self.assertIn('"kms:ResourceAliases"', key)
        self.assertIn('["alias/aws/backup"]', key)

    def test_no_destructive_or_restore_grant(self):
        joined = "\n".join(b for s, b in self.stmts.items() if s.startswith("BackupDr"))
        for verb in ("DeleteRecoveryPoint", "StartRestoreJob", "VaultLock", "BackupVaultAccessPolicy",
                     "backup:*\"", "StartBackupJob", "StartCopyJob", "kms:Encrypt", "kms:PutKeyPolicy"):
            self.assertNotIn(verb, joined)


if __name__ == "__main__":
    unittest.main()
