"""AA-1185 (S304, Done-when 2): offline guards for the DMARC aggregate-report mailbox.

The `rua` address must stay inside the policy's organizational domain (lumiguides.it.com), received by SES here, so no
report-authorization record is needed in a zone this Terraform does not control. The report rule joins the region's
one active receipt rule set, appended last, and SES may write only under the report prefix from that rule.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1185_dmarc_reports.py
"""
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
DMARC = (AA365 / "dmarc_reports.tf").read_text(encoding="utf-8")
SES = (AA365 / "ses.tf").read_text(encoding="utf-8")
SES_VARS = (AA365 / "ses_variables.tf").read_text(encoding="utf-8")
TFVARS = (AA365 / "terraform.tfvars").read_text(encoding="utf-8")


def _block(text: str, kind: str, name: str) -> str:
    m = re.search(rf'^(?:resource|data) "{kind}" "{name}" \{{', text, re.M)
    assert m, f"{kind}.{name} not found"
    body = text[m.end():]
    end = re.search(r"^\}", body, re.M)
    return body[: end.start()]


def _local(name: str) -> str:
    m = re.search(rf"^  {name}\s+= (.+)$", DMARC, re.M)
    assert m, f"local.{name} not found"
    return m.group(1).strip()


def test_rua_is_the_in_zone_report_address_only():
    rua_lines = [line for line in SES.splitlines() if "rua=" in line]
    assert rua_lines == ['    "rua=mailto:${local.dmarc_rua_address}",']
    assert _local("dmarc_report_domain") == '"dmarc.${var.dns_zone_name}"'
    assert _local("dmarc_rua_address") == '"rua@${local.dmarc_report_domain}"'
    # The old cross-domain mailbox variable is gone everywhere (it needed an external authorization record).
    assert 'variable "ses_dmarc_rua_email"' not in SES_VARS
    assert not re.search(r"^ses_dmarc_rua_email\s*=", TFVARS, re.M)
    assert "var.ses_dmarc_rua_email" not in SES + DMARC
    assert "adventure.asia" not in SES + DMARC
    assert "p=none" in SES


def test_mx_points_the_report_domain_at_ses_inbound():
    mx = _block(DMARC, "aws_route53_record", "dmarc_reports_mx")
    assert "zone_id = aws_route53_zone.lumiguides.zone_id" in mx
    assert "name    = local.dmarc_report_domain" in mx
    assert 'records = ["10 inbound-smtp.${var.aws_region}.amazonaws.com"]' in mx


def test_rule_joins_the_one_active_set_last_with_one_recipient():
    rule = _block(DMARC, "aws_ses_receipt_rule", "dmarc_reports")
    assert "rule_set_name = aws_ses_receipt_rule_set.e2e.rule_set_name" in rule
    assert "after         = local.e2e_admin_enabled ? aws_ses_receipt_rule.e2e_cognito_admin[0].name : aws_ses_receipt_rule.crm_ingest.name" in rule
    assert "recipients    = [local.dmarc_rua_address]" in rule
    assert "scan_enabled  = true" in rule
    assert "bucket_name       = aws_s3_bucket.dmarc_reports.id" in rule
    assert "object_key_prefix = local.dmarc_report_prefix" in rule
    assert "depends_on = [aws_s3_bucket_policy.dmarc_reports]" in rule
    assert _local("dmarc_report_rule") == '"dmarc-reports"'
    # Never a second rule set or a second active set: that would switch off the E2E and CRM mailboxes.
    assert "aws_ses_receipt_rule_set\" " not in DMARC
    assert "aws_ses_active_receipt_rule_set" not in DMARC


def test_ses_writes_only_the_report_prefix_from_the_report_rule():
    policy = _block(DMARC, "aws_iam_policy_document", "dmarc_reports_bucket")
    assert 'resources = ["${aws_s3_bucket.dmarc_reports.arn}/${local.dmarc_report_prefix}*"]' in policy
    assert 'identifiers = ["ses.amazonaws.com"]' in policy
    assert 'variable = "aws:SourceArn"' in policy and "values   = [local.dmarc_report_rule_arn]" in policy
    assert 'variable = "aws:SourceAccount"' in policy
    assert 'variable = "aws:SecureTransport"' in policy
    assert _local("dmarc_report_rule_arn").endswith(':receipt-rule/${local.dmarc_report_rule}"')
    assert "receipt-rule-set/${local.e2e_mail_rule_set}" in _local("dmarc_report_rule_arn")


def test_bucket_is_private_encrypted_and_expires_by_the_retention_variable():
    assert "restrict_public_buckets = true" in _block(DMARC, "aws_s3_bucket_public_access_block", "dmarc_reports")
    assert 'sse_algorithm = "AES256"' in _block(DMARC, "aws_s3_bucket_server_side_encryption_configuration", "dmarc_reports")
    assert 'object_ownership = "BucketOwnerEnforced"' in _block(DMARC, "aws_s3_bucket_ownership_controls", "dmarc_reports")
    life = _block(DMARC, "aws_s3_bucket_lifecycle_configuration", "dmarc_reports")
    assert "days = var.dmarc_report_retention_days" in life
    var = SES_VARS[SES_VARS.index('variable "dmarc_report_retention_days"') :]
    assert re.search(r"default\s+= 30\n", var)
    assert "var.dmarc_report_retention_days <= 365" in var


def test_tags_name_the_issue_and_mail_component():
    tags = _local("dmarc_report_tags")
    assert 'Component = "mail"' in tags and 'Issue = "AA-1185"' in tags and 'App = "shared"' in tags
    assert "tags = local.dmarc_report_tags" in _block(DMARC, "aws_s3_bucket", "dmarc_reports")


def test_the_in_zone_authorization_record_covers_old_suffix_lists():
    auth = _block(DMARC, "aws_route53_record", "dmarc_reports_authorization")
    assert 'name    = "${var.dns_zone_name}._report._dmarc.${local.dmarc_report_domain}"' in auth
    assert 'type    = "TXT"' in auth and 'records = ["v=DMARC1"]' in auth
    assert "zone_id = aws_route53_zone.lumiguides.zone_id" in auth
