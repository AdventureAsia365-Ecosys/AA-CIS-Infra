# Removing the nonprod account's own trail (ops calendar OC-102, AA-1004)

The nonprod account joined the AA organization on 01-02/12/2026. Since then the organization trail `aa-org-trail` of
the management account logs it (multi-region, all management events read + write, log file validation, SSE-KMS), and
the account's own trail `aa-cis-dev-trail` (`aws_cloudtrail.main`) is a second, billed copy of the same events
(`accounts/management/README.md` §8 and §10). This page is the order of work for removing that trail and proving that
the account's CloudTrail alerts still fire afterwards.

What changes: only `aws_cloudtrail.main` is destroyed. The log bucket, its policy, lifecycle, versioning, Object Lock
(GOVERNANCE, 365 days) and the KMS key stay until the last object's retention has ended (header of the CloudTrail
section in `accounts/aa365/observability.tf`).

Rules: every command is one line (WSL2); profile `aa365-sso` for the nonprod account, `aa-mgmt` for the management
account; no account IDs or bucket names with an account ID in this public repo (use the placeholders).

## Why the alerts keep working

The EventBridge rules of the account (`identity_alerts.tf`, `security_baseline.tf`, `security_sso_signin.tf`,
`identity_partner.tf`) match `AWS API Call via CloudTrail` events on the account's default bus; some are read-only
events (state `ENABLED_WITH_ALL_CLOUDTRAIL_MANAGEMENT_EVENTS`, e.g. `GetSecretValue`, SSO `AssumeRoleWithSAML`).

- EventBridge needs "a trail that is currently logging management or data events" in the account
  ([CloudTrail integration with Amazon EventBridge](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/cloudtrail-aws-service-specific-topics.html));
  read-only events need that trail's selector to log read events
  ([AWS Compute Blog, read-only management events in EventBridge](https://aws.amazon.com/blogs/compute/introducing-support-for-read-only-management-events-in-amazon-eventbridge/);
  [EventBridge User Guide](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-service-event-cloudtrail.html)).
- An organization trail is created as a copy in every member account and every enabled Region, visible there with
  `describe-trails`, and logs that account's events
  ([Creating a trail for an organization](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/creating-trail-organization.html)).
- Read live from the nonprod account (S309, 09/12/2026): `describe-trails --include-shadow-trails` lists
  `aa-org-trail` (organization trail, multi-region, log file validation on, global service events on);
  `get-trail-status` shows `IsLogging` true; `get-event-selectors` shows `ReadWriteType` `All` with management
  events.

No AWS page says in one sentence "an organization trail feeds the member account's EventBridge rules", so the post-apply
check below is the proof, and the rollback is ready.

## 1. Before the apply: baseline (read only, plus one denied call)

1. Both trails are seen and logging:
   `aws cloudtrail describe-trails --include-shadow-trails --profile aa365-sso --region us-west-1 --query "trailList[].[Name,IsOrganizationTrail,IsMultiRegionTrail,LogFileValidationEnabled]" --output text`
   Expected: `aa-cis-dev-trail False True True` and `aa-org-trail True True True`.
2. The monitored call (harmless: the daily operator profile is refused this value by design, so nothing is
   returned):
   `aws secretsmanager get-secret-value --secret-id aa-identity/dev/breakglass --profile aa365-sso --region us-west-1 --query Name --output text`
   Expected: `AccessDeniedException`. Note the time (ICT).
3. Within about 15 minutes one alert e-mail arrives on the alerts topic (and its chat channel): either
   `[aa-identity] Break-glass secret aa-identity/dev/breakglass: GetSecretValue by ...` or
   `[aa-identity] Denied secret access: GetSecretValue by ...` (which one depends on whether CloudTrail logs the
   secret id for this deny). Note which one. The same proof without the mailbox:
   `aws cloudwatch get-metric-statistics --namespace AWS/Events --metric-name TriggeredRules --dimensions Name=RuleName,Value=aa-identity-dev-denied-secret-read --start-time $(date -u -d '-1 hour' +%FT%TZ) --end-time $(date -u +%FT%TZ) --period 3600 --statistics Sum --profile aa365-sso --region us-west-1`
   and the same with `Value=aa-identity-dev-breakglass-secret-access`. One of the two shows `Sum` 1 or more. (No
   datapoint at all: `aws cloudwatch list-metrics --namespace AWS/Events --metric-name TriggeredRules --profile aa365-sso --region us-west-1`
   shows the dimension set to use.)

Tell the tech lead first: both rules page.

## 2. Apply (CI, never local)

SCP `aa-scp-protect-audit-billing` denies `DeleteTrail` outside the exempt roles, and the plan guard refuses every
`aws_cloudtrail` delete. Dispatch **Terraform Apply Dev** from `main` with `root = aa365`, `allow_guarded = true`,
`allow_reason = "OC-102: remove the account's own trail aa-cis-dev-trail; the organization trail aa-org-trail logs the account (accounts/management/README.md §8)"`.

Expected plan: `aws_cloudtrail.main` destroy, nothing else (0 to add, 0 to change, 1 to destroy). Anything else in
the plan: stop. Expected side effect: the trail-tamper rule e-mails `[aa-sec] trail_tamper: DeleteTrail by
aa-cis-infra-tf-apply` once.

## 3. After the apply (wait at least 10 minutes)

1. Only the organization trail is left and it is logging:
   `aws cloudtrail describe-trails --include-shadow-trails --profile aa365-sso --region us-west-1 --query "trailList[].Name" --output text`
   Expected: `aa-org-trail` only.
   `aws cloudtrail get-trail-status --name $(aws cloudtrail describe-trails --include-shadow-trails --profile aa365-sso --region us-west-1 --query "trailList[?Name=='aa-org-trail'].TrailARN" --output text) --profile aa365-sso --region us-west-1 --query IsLogging`
   Expected: `true`.
2. Repeat step 1.2 (the denied `GetSecretValue`) and step 1.3. Expected: the same alert as in the baseline arrives,
   and the same rule's `TriggeredRules` sum goes up. **This is the proof that read-only CloudTrail events still reach
   the account's rules.** The next `aws sso login` also raises the `[aa-sec]` administrator sign-in mail
   (`security_sso_signin.tf`, a read-only event forwarded from us-east-1).
3. The organization trail still writes the account's files (management account):
   `aws s3 ls s3://<org-trail-bucket>/AWSLogs/<org-id>/<nonprod-account-id>/CloudTrail/us-west-1/<yyyy>/<mm>/<dd>/ --profile aa-mgmt --region us-west-1 | wc -l`
   Expected: a growing count through the day (about 300 files a day in us-west-1 in the week before).
4. The old bucket stays and gets no new objects: no new key under
   `s3://aa-cis-dev-cloudtrail-logs-<nonprod-account-id>/AWSLogs/<nonprod-account-id>/CloudTrail/us-west-1/<today>/`
   after the apply time.
5. Next nightly runs: Compliance (AWS) check `aws_cloudtrail_logging` stays pass (it counts the organization trail's
   copy); Terraform Drift shows no change for `accounts/aa365`.
6. A few days later: Cost Explorer, service CloudTrail, daily: the second-copy cost (about 0.55-1.75 USD a day) stops
   from the apply day (README §10).

## Rollback (an alert stops arriving)

Revert the removal PR (re-adds `aws_cloudtrail.main` exactly as before), then Terraform Apply Dev, `root = aa365`
(a create passes the plan guard; no `allow_guarded`). The bucket policy and the KMS key policy still name this trail's
ARN, so delivery works at once: `get-trail-status --name aa-cis-dev-trail` shows `IsLogging` true and an empty
`LatestDeliveryError`. Then open an AWS Support case on the organization trail not feeding member-account rules.

## Later

Once the last object of the old bucket has passed its 365-day Object Lock retention (about one year after the apply),
remove the bucket, its policy and settings and the KMS key in one change (the plan guard refuses a delete of a bucket
with Object Lock: that apply also needs `allow_guarded`).
