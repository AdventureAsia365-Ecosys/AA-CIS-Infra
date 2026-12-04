# =============================================================================
# AA-1185 (S304, Done-when 2) — DMARC aggregate reports for lumiguides.it.com, received by SES in this account.
#
# Before: _dmarc.lumiguides.it.com sent `rua` to the ops inbox on the company mail domain. A report address in another
# organizational domain is used only when that domain publishes the authorization record
# lumiguides.it.com._report._dmarc.<that domain> (RFC 7489 section 7.1). That zone is outside our control (S304), so
# receivers dropped every report.
#
# Now the report address is inside the same organizational domain, so no authorization record is needed anywhere:
#   `it.com` is a public suffix (Public Suffix List, private section), so the organizational domain of
#   dmarc.lumiguides.it.com is lumiguides.it.com, the policy domain itself (RFC 7489 section 3.2).
#
#   _dmarc.lumiguides.it.com  TXT  "...; rua=mailto:rua@dmarc.lumiguides.it.com"          (ses.tf local.ses_dmarc)
#   MX dmarc.lumiguides.it.com -> inbound-smtp.us-west-1.amazonaws.com
#     -> the region's one active receipt rule set aa-cis-dev-e2e (e2e_mailbox.tf), rule dmarc-reports, appended last
#     -> s3://aa-cis-dev-dmarc-reports-<account>/aggregate/<SES message id>   (objects expire after
#        var.dmarc_report_retention_days, default 30)
#     <- tools/security/dmarc_report_summary.py (read-only, run by the tech lead with the MFA admin profile)
#        lists pass/fail per sending source. Runbook: docs/runbooks/dmarc-reports.md.
#
# Why a dedicated sub-domain and bucket, not e2e-mail.: the E2E bucket holds sign-in codes, keeps them 1 day and
# denies object reads to everyone but two roles; reports need 30 days and an ordinary admin read. The apex MX is
# Zoho (dns.tf) and bounce. is the SES MAIL FROM (ses.tf); `dmarc` was a free label in the zone.
#
# Receiving needs a verified identity: sub-domains inherit verification from the apex identity lumiguides.it.com
# (ses.tf, verified). The rule accepts the one report address only; anything else to the sub-domain bounces.
# TLS is optional on this rule (not Require like the E2E and CRM rules): a few reporting receivers still deliver in
# plaintext, and an aggregate report holds sending IPs and message counts only, no message content or codes.
#
# CI: covered by the existing apply role grants (SESReceiptRuleManage in cicd_split.tf, AmazonS3FullAccess,
# Route53ZoneManage); no bootstrap step.
#
# Cost: SES receiving $0.10 per 1,000 mails + $0.09 per 1,000 256-KB chunks; a few reports a day, each a few KB,
# kept 30 days -> well under $0.01/month. The MX record sits in the existing zone, the rule in the existing set.
# =============================================================================

locals {
  dmarc_report_domain   = "dmarc.${var.dns_zone_name}"
  dmarc_rua_address     = "rua@${local.dmarc_report_domain}"
  dmarc_report_bucket   = "${local.name_prefix}-dmarc-reports-${var.account_id}"
  dmarc_report_prefix   = "aggregate/"
  dmarc_report_rule     = "dmarc-reports"
  dmarc_report_rule_arn = "arn:aws:ses:${var.aws_region}:${var.account_id}:receipt-rule-set/${local.e2e_mail_rule_set}:receipt-rule/${local.dmarc_report_rule}"
  dmarc_report_tags     = merge(local.ecosys_tags, { App = "shared", Component = "mail", DataClassification = "internal", Issue = "AA-1185" })
}

# ── 1. DNS: MX for the report sub-domain ─────────────────────────────────────────────────────────
resource "aws_route53_record" "dmarc_reports_mx" {
  zone_id = aws_route53_zone.lumiguides.zone_id
  name    = local.dmarc_report_domain
  type    = "MX"
  ttl     = 300
  records = ["10 inbound-smtp.${var.aws_region}.amazonaws.com"]
}

# Belt and braces, in our own zone: a receiver whose public suffix list is older than the `it.com` entry would take
# it.com as the organizational domain, see dmarc.lumiguides.it.com as "another domain" and look for this
# authorization record before sending (RFC 7489 section 7.1). Publishing it costs nothing and covers that case.
resource "aws_route53_record" "dmarc_reports_authorization" {
  zone_id = aws_route53_zone.lumiguides.zone_id
  name    = "${var.dns_zone_name}._report._dmarc.${local.dmarc_report_domain}"
  type    = "TXT"
  ttl     = 1800
  records = ["v=DMARC1"]
}

# ── 2. S3 bucket for the received reports ────────────────────────────────────────────────────────
resource "aws_s3_bucket" "dmarc_reports" {
  bucket        = local.dmarc_report_bucket
  force_destroy = true # only expiring aggregate reports; never blocks a destroy

  tags = local.dmarc_report_tags
}

resource "aws_s3_bucket_public_access_block" "dmarc_reports" {
  bucket                  = aws_s3_bucket.dmarc_reports.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "dmarc_reports" {
  bucket = aws_s3_bucket.dmarc_reports.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "dmarc_reports" {
  bucket = aws_s3_bucket.dmarc_reports.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "dmarc_reports" {
  bucket = aws_s3_bucket.dmarc_reports.id

  rule {
    id     = "expire-dmarc-reports"
    status = "Enabled"

    filter {}

    expiration {
      days = var.dmarc_report_retention_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

data "aws_iam_policy_document" "dmarc_reports_bucket" {
  # SES writes received reports under aggregate/ only, and only from this account's dmarc-reports rule
  # (confused-deputy guard).
  statement {
    sid       = "AllowSesPutFromDmarcRule"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.dmarc_reports.arn}/${local.dmarc_report_prefix}*"]

    principals {
      type        = "Service"
      identifiers = ["ses.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.account_id]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.dmarc_report_rule_arn]
    }
  }

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.dmarc_reports.arn, "${aws_s3_bucket.dmarc_reports.arn}/*"]

    principals {
      type        = "AWS"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "dmarc_reports" {
  bucket = aws_s3_bucket.dmarc_reports.id
  policy = data.aws_iam_policy_document.dmarc_reports_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.dmarc_reports]
}

# ── 3. Receipt rule in the region's one active set (e2e_mailbox.tf), appended last ────────────────
# Order: e2e-cognito -> aa-crm-<env>-ingest -> e2e-cognito-admin (dev) -> dmarc-reports. Appending keeps every
# existing rule's `after` unchanged (no perpetual diff); the recipients are disjoint from every other rule.
resource "aws_ses_receipt_rule" "dmarc_reports" {
  name          = local.dmarc_report_rule
  rule_set_name = aws_ses_receipt_rule_set.e2e.rule_set_name
  after         = local.e2e_admin_enabled ? aws_ses_receipt_rule.e2e_cognito_admin[0].name : aws_ses_receipt_rule.crm_ingest.name
  recipients    = [local.dmarc_rua_address]
  enabled       = true
  scan_enabled  = true
  tls_policy    = "Optional"

  s3_action {
    position          = 1
    bucket_name       = aws_s3_bucket.dmarc_reports.id
    object_key_prefix = local.dmarc_report_prefix
  }

  # SES writes a setup-notification object when the rule is created: the bucket policy must exist.
  depends_on = [aws_s3_bucket_policy.dmarc_reports]
}

output "dmarc_reports" {
  description = "Where DMARC aggregate reports land (docs/runbooks/dmarc-reports.md)."
  value = {
    rua_address = local.dmarc_rua_address
    bucket      = aws_s3_bucket.dmarc_reports.id
    prefix      = local.dmarc_report_prefix
  }
}
