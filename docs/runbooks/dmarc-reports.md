# DMARC aggregate reports for lumiguides.it.com (AA-1185)

Receivers that check DMARC (large mailbox providers) send a daily aggregate report for the mail domain: which IPs sent
mail as `lumiguides.it.com`, how many messages, and whether DKIM and SPF passed and aligned. The policy stays
`p=none` (monitor only) until 2 to 4 weeks of reports show every legitimate sender aligned; then it can move to
`quarantine`.

Terraform: `accounts/aa365/dmarc_reports.tf` (mailbox) and `accounts/aa365/ses.tf` (`_dmarc` TXT).

```
_dmarc.lumiguides.it.com  TXT  "v=DMARC1; p=none; adkim=r; aspf=r; rua=mailto:rua@dmarc.lumiguides.it.com"
receiver --(report mail, XML zipped or gzipped)--> rua@dmarc.lumiguides.it.com
  MX dmarc.lumiguides.it.com -> inbound-smtp.us-west-1.amazonaws.com
  -> active rule set aa-cis-dev-e2e, rule dmarc-reports (appended last; spam/virus scan; TLS optional)
  -> s3://aa-cis-dev-dmarc-reports-<account>/aggregate/<SES message id>   (expires after 30 days)
  <- tools/security/dmarc_report_summary.py (read-only; run by the tech lead with the MFA admin profile)
```

## Why the address is inside lumiguides.it.com

A report address in another organizational domain is used only when that domain publishes
`lumiguides.it.com._report._dmarc.<that domain> TXT "v=DMARC1"` (RFC 7489 section 7.1). The earlier `rua` pointed at
the ops inbox on the company mail domain, whose DNS zone neither the tech lead nor the agent can edit, so receivers
dropped every report. `it.com` is a public suffix, so the organizational domain of `dmarc.lumiguides.it.com` is
`lumiguides.it.com` itself: no authorization record is needed anywhere. For a receiver with an older suffix list, the
zone also publishes `lumiguides.it.com._report._dmarc.dmarc.lumiguides.it.com TXT "v=DMARC1"` (our zone, no cost).

## Rules that must not be broken

- **One active receipt rule set per region.** The rule joins `aa-cis-dev-e2e` (owned by `e2e_mailbox.tf`); never
  create or activate a second set, it switches off the Cognito E2E and AA-Partner forward-in mailboxes.
- The rule stays **last** (`after` the dev-only `e2e-cognito-admin`, else after `aa-crm-dev-ingest`); its one
  recipient `rua@dmarc.<zone>` is disjoint from every other rule.
- The rule name must match `local.dmarc_report_rule_arn` in the bucket policy (SES may write only under
  `aggregate/`, only from this rule). Guard: `tools/terraform/tests/test_aa1185_dmarc_reports.py`.
- Retention is `var.dmarc_report_retention_days` (default 30, 1 to 365). Infra has no admin settings page; change it in
  `terraform.tfvars` by PR.

## After the apply (read-only checks, single-line commands)

1. The TXT record: `dig +short TXT _dmarc.lumiguides.it.com` answers
   `"v=DMARC1; p=none; adkim=r; aspf=r; rua=mailto:rua@dmarc.lumiguides.it.com"`.
2. The MX: `dig +short MX dmarc.lumiguides.it.com` answers `10 inbound-smtp.us-west-1.amazonaws.com.`, and
   `dig +short TXT lumiguides.it.com._report._dmarc.dmarc.lumiguides.it.com` answers `"v=DMARC1"`.
3. The rule order: `aws ses describe-receipt-rule-set --rule-set-name aa-cis-dev-e2e --profile aa365-admin --region us-west-1 --query 'Rules[].Name'`
   ends with `"dmarc-reports"`, and `aws ses describe-active-receipt-rule-set --profile aa365-admin --region us-west-1 --query 'Metadata.Name'`
   is still `aa-cis-dev-e2e`.
4. SES wrote its setup notice when the rule was created:
   `aws s3 ls s3://aa-cis-dev-dmarc-reports-<account>/aggregate/ --profile aa365-admin --region us-west-1` lists
   `AMAZON_SES_SETUP_NOTIFICATION` (the summary tool skips it).
5. The Cognito E2E and the AA-Partner forward-in still pass (same rule set).

## Read the reports

The first reports arrive the day after the TXT change is live (receivers send once a day, for the previous UTC day).

```
python3 tools/security/dmarc_report_summary.py --profile aa365-admin --region us-west-1
python3 tools/security/dmarc_report_summary.py --profile aa365-admin --region us-west-1 --since-days 7 --json
```

The tool derives the bucket from the profile's account (`--bucket` overrides it), copies `aggregate/` to a temporary
folder, parses every report (zip, gzip or plain XML; reports with a DOCTYPE or ENTITY declaration, or larger than
`--max-report-bytes` once decompressed, are skipped with a reason) and prints one row per sending source:

| Column | Meaning |
|---|---|
| `msgs` | messages the receivers saw from this IP with this header From domain |
| `pass` / `FAIL` | DMARC result (pass = DKIM or SPF passed and aligned) |
| `dkim_ok` / `spf_ok` | messages with an aligned DKIM or SPF pass |
| `disposition` | what the receiver did (`none` while `p=none`) |

Failing sources are listed first. Expected senders: Amazon SES (DKIM `lumiguides.it.com`, MAIL FROM `bounce.`) and
Zoho (DKIM selector `zmail`). A failing source that is one of ours needs its DKIM or SPF fixed before `p=quarantine`;
an unknown source is someone spoofing the domain, which is what the policy change will stop. `--fail-on-fail` exits 1
when any message failed, for a later scheduled check.

## Cost

SES receiving $0.10 per 1,000 mails plus $0.09 per 1,000 256-KB chunks; a few reports a day of a few KB each, kept
30 days: well under $0.01 a month. No new paid service.
