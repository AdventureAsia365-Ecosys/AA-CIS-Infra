# Nonprod account move day, 02/12/2026: checklist (AA-1004)

> **Profiles (AA-1004, S305).** The move is done. Since then the daily operator profile of the nonprod account is
> `aa365-sso` (Identity Center, permission set AA-Admin); `aa365-admin` (IAM user + MFA) is the fallback and the
> break-glass path. The commands below keep the profile they were run with on the day, as the record.

The nonprod account (acc2, profile `aa365-admin`) joins the AA organization by **direct account transfer** on
**02/12/2026, Vietnam time (ICT, UTC+7)**: the AA management account (profile `aa-mgmt`) invites, the nonprod account
accepts while still in the reseller's organization. No standalone window, nothing to do on the reseller's side. The
procedure and its reasons are in [`accounts/management/README.md`](../../accounts/management/README.md) §6, the
rollback in §9, the read-only checks and the reseller questions in
[`org-move-readiness-checks.md`](org-move-readiness-checks.md). This page is the order of work for the day.

Facts this list builds on (S298, 29/11): the management account accepted the reseller's Billing Transfer (status
`ACCEPTED`, start 2026-12-01 00:00 UTC = 07:00 ICT; the status stays `ACCEPTED` after the start); the reseller
confirmed the date and the direct transfer; the reseller's SCPs allow the nonprod admin role
`organizations:AcceptHandshake` and `organizations:LeaveOrganization` (simulated); cost allocation tags are active in
the management account; the nonprod account's `SECURITY` and `OPERATIONS` alternate contacts are set.

Rules:

- Every command is one line (WSL2). `# WRITE` marks the three steps that change AWS: invite (step 3), accept
  (step 4), apply 3 (step 6); the tech lead runs them. Everything else is read only and the agent may run it.
- IDs are placeholders (`<management-account-id>`, `<nonprod-account-id>`, `<handshake-id>`, `<transfer-id>`). Real
  values stay in the local profile, the git-ignored `terraform.tfvars` and the private session notes, masked
  (`python3 tools/docs/aws_mask.py`) if they go into any repo. Never in this public repo.
- Organizations and the transfer calls use `--region us-east-1` (a global service); everything else `us-west-1`.
- Check identities first: `aws sts get-caller-identity --profile aa365-admin --region us-west-1` and
  `aws sts get-caller-identity --profile aa-mgmt --region us-west-1` (sign in with
  `aws sso login --sso-session aa-mgmt-sso --no-browser --use-device-code` when it has expired).

## 0. Freeze

From the evening of 01/12 (ICT) until step 7 is done on 02/12:

- no merge or deploy of a backend (CIS api/worker, Booking, AA-Partner, TripPlanner Lambdas and web), no DB Migrate,
  no Migration Apply, no Terraform apply of any root except apply 3 below;
- no wave; the job tables `shared.job`, `booking.job`, `crm.job` have no queued or running job (DM-11.4) apart from
  the scheduled ones the apps queue themselves;
- docs PRs are fine.

## 1. Pre-move snapshot (agent, morning of 02/12, before the invite)

Write the results (masked) into the session's state snapshot; step 5 compares against them.

| # | What | Command or place | Expected |
|---|---|---|---|
| 1.1 | Where the account sits now | `aws organizations describe-organization --profile aa365-admin --region us-east-1 --query Organization.MasterAccountId --output text` | The reseller's management account (do not paste it anywhere public) |
| 1.2 | ECS | `aws ecs describe-services --cluster aa-cis-dev-cluster --services aa-cis-dev-api aa-cis-dev-worker aa-cis-dev-admin aa-booking-dev-api aa-booking-dev-admin aa-crm-dev-api aa-crm-dev-web aa-tripplanner-dev-web --profile aa365-admin --region us-west-1 --query "services[].[serviceName,runningCount,desiredCount,deployments[0].rolloutState,taskDefinition]" --output table` | Every service running = desired, rollout `COMPLETED`; note the revisions |
| 1.3 | Health | `curl -s https://api-cis.lumiguides.it.com/health/ready`, `curl -s https://api-booking.lumiguides.it.com/booking/health/ready`, `curl -s https://partner-dev.lumiguides.it.com/crm/health/ready`, and `curl -s -o /dev/null -w "%{http_code}"` on `https://aa-cis.lumiguides.it.com/api/healthz`, `https://booking.lumiguides.it.com/api/healthz`, `https://portal.lumiguides.it.com/healthz`, `https://tripplanner.lumiguides.it.com/api/health` | Ready bodies ok with their git SHA; 200 for the rest |
| 1.4 | RDS | `aws rds describe-db-instances --db-instance-identifier aa-cis-dev-db --profile aa365-admin --region us-west-1 --query "DBInstances[0].DBInstanceStatus" --output text` | `available` |
| 1.5 | TripPlanner Lambdas | `aws lambda get-function-configuration --function-name aa-tripplanner-dev-browse --profile aa365-admin --region us-west-1 --query "[State,LastUpdateStatus,CodeSha256]" --output text` (and `aa-tripplanner-dev-assembly`, `aa-tripplanner-dev-jobs`) | `Active Successful`, note the code hash |
| 1.6 | Bedrock models of the nonprod account | `aws bedrock get-foundation-model-availability --model-id <model> --profile aa365-admin --region us-west-1` for each of `cohere.embed-v4:0`, `amazon.titan-embed-text-v2:0`, `amazon.nova-pro-v1:0`, `amazon.nova-lite-v1:0`, `meta.llama4-maverick-17b-instruct-v1:0`, `writer.palmyra-x5-v1:0` | Each available and authorized (as on 29/11); Anthropic models stay not available on this account |
| 1.7 | Job tables idle | the session-close snapshot method (skill `aa-session`) | No queued or running job outside the scheduled ones |
| 1.8 | Final CIS Cost Explorer refresh, 25/11-02/12 | CIS admin, AI & spend › Spend: custom window `2026-11-25` → `2026-12-02`, then "Refresh from AWS" (it calls `POST /admin/cost-explorer/check?start=2026-11-25&end=2026-12-02`; about 0.03 USD) | `row_count` above 0 and no `errors`; the page shows the window filled |

Why 1.8, and the caveat for the days after it (CIS code, read only):

- After the accept, the nonprod account no longer sees its reseller-era Cost Explorer data. The CIS daily refresh
  (`api/services/cost_explorer_daily.py`, job `cost_explorer_refresh`) fetches the month to date and reaches back
  `FINAL_AFTER` (3 days) + `CE_LAG` (2 days): `refresh_window(today)` starts at the earlier of the 1st of the current
  UTC month and today minus 5 days. So the runs of 03/12-06/12 ask again for 28/11-02/12 (shrinking day by day), and
  every run from 07/12 to 31/12 still asks again for 01/12 and 02/12, because the month to date starts on the 1st.
  The account can no longer see any of 01/12 or the hours of 02/12 before the accept. Only from 01/01 does the window
  (from 27/12) stop reaching days before the accept.
- Opening Spend › By app for December also re-reads the App-tag split of the month to date when its stored data is
  stale (the lazy refresh in `api/services/platform_cost.py`); the daily switch below does not stop it.
- Snapshot rows are insert-only and readers take the newest fetch per account, service and day
  (`shared/aws_client/cost_explorer.py`). If Cost Explorer then answers with no groups, the rows of step 1.8 stay; if it
  answers with zero-valued groups, a zero becomes the newest value and hides the pre-move figure (not checked which).
  Either way the last days before the move never get their final values in CIS: step 1.8 is the best figure CIS will
  hold, and the final November figure comes from the reseller's statement (readiness question R5).
- Optional, tech lead's call, with the daily switch `cis.spend.ce_daily_refresh_enabled` (Platform › Settings, area
  spend), off right after step 1.8:
  - **Off until 01/01**: no run asks again for a pre-accept day, but CIS holds no December Cost Explorer data for the
    whole month (Spend shows the "stale" badge, the nightly reconcile has no December figures to compare).
  - **Off until 06/12, back on from 07/12**: the late-November rows of step 1.8 are safe, but 01/12 and the pre-accept
    part of 02/12 may read 0 or pro forma in CIS for the rest of December, and the nightly reconcile then reports
    `mismatch` for the nonprod account's Bedrock connections on 01/12 and 02/12. Expected, not a fault.
  - Left on, both of the above apply to 28/11-30/11 as well until 06/12.
- The nightly LLM cost reconcile (`services/llm_cost/reconcile.py`) compares the stored Bedrock gross usage of each
  AWS account with `shared.llm_call_log`. From the accept, the nonprod account's figures are pro forma (the
  reseller's pricing plan, credits not shown), and 02/12 is split between two payers. So `mismatch` rows for the
  nonprod account's Bedrock connections on 02/12, and while the pricing plan is unknown (question R6), are expected and
  each raises at most one admin bell per 24 h; review them from 03/12, do not chase them on the day. Its schedule is an
  ECS environment switch, so it is not changed during the freeze. The LLM serving accounts (Bedrock chat) are not part
  of the move and are not affected.

## 2. The Billing Transfer is in force (tech lead or agent, `aa-mgmt`)

```bash
aws organizations describe-responsibility-transfer --id <transfer-id> --profile aa-mgmt --region us-east-1
```

Go on only when `Status` is `ACCEPTED`, the current time is at or after `StartTimestamp` (2026-12-01 07:00 ICT) and
there is no `EndTimestamp`; the Billing console of the management account, Billing transfer, shows it in force.
**Stop** on `WITHDRAWN`, `CANCELED` or an `EndTimestamp`: do not invite, ask the reseller. (`list-outbound-responsibility-transfers --type BILLING --profile aa-mgmt --region us-east-1` finds the ID.)

## 3. Invite (tech lead, `aa-mgmt`)

```bash
aws organizations invite-account-to-organization --target Id=<nonprod-account-id>,Type=ACCOUNT --profile aa-mgmt --region us-east-1  # WRITE
```

Expected: a handshake with `State` `OPEN`. Note its ID in the private notes. An error here (management e-mail not
verified, account not eligible) changes nothing; read it and stop.

## 4. Accept (tech lead, `aa365-admin`)

```bash
aws organizations list-handshakes-for-account --profile aa365-admin --region us-east-1
aws organizations accept-handshake --handshake-id <handshake-id> --profile aa365-admin --region us-east-1  # WRITE
```

Expected: `State` `ACCEPTED`. Then:

- `aws organizations describe-organization --profile aa365-admin --region us-east-1 --query Organization.MasterAccountId --output text` prints the AA management account;
- `aws organizations list-parents --child-id <nonprod-account-id> --profile aa-mgmt --region us-east-1` shows the root.

If the accept fails (Seller of Record mismatch, delegated administrator, an SCP), AWS changes nothing: the account
stays in the reseller's organization and everything keeps running. Record the error class, do not retry blindly, and
take it to the reseller.

## 5. Smoke under the root, before apply 3 (agent)

| # | What | Expected |
|---|---|---|
| 5.1 | Repeat 1.2-1.6 | Same as the snapshot: same revisions and code hashes, health ok, RDS `available`, the six models available |
| 5.2 | One LLM call per route, through the gateway | The CIS daily LLM probe run by hand, live (`POST /admin/job-runner/llm-probe/run` with `{"dry_run": false}`; a live run needs `LLM_DAILY_PROBE=on` on the worker, otherwise use AI gateway › Connections, "Test connection" per deployment). It makes one tiny call per enabled deployment through `LLMClient` and one embedding per enabled embedding deployment, each logged in `shared.llm_call_log` (stage `adhoc_conn_test`). Claude: Anthropic API, then the LLM serving account, then the fallback account; GPT: the LLM serving account, then the fallback account, then the OpenAI API. Every route answers as in the "before" probe |
| 5.3 | Cohere Embed v4 and the judge models on the nonprod account | Part of 5.2: the `cohere-embed-v4` deployment on the nonprod account answers an embedding, and the nonprod account's judge / validate deployments answer a call. These are the Marketplace-billed paths that change payer today |

If something broke because of the move: README §9, row "under the root" (direct transfer back, or remove-account).
If **only** Cohere Embed v4 or Writer fails, raise it with the reseller the same day before any rollback (readiness
question R7): embeddings have no second model; read in the same probe whether the fallback account's embedding
deployment answers before deciding anything else.

## 6. Apply 3, LOCAL (tech lead, `aa-mgmt` `AA-Admin` session)

From `accounts/management/` of an up-to-date `main` checkout, README §4 wrapper, full plan, no `-target`:

1. In the local `terraform.tfvars`, add `member_accounts.nonprod` (name `aa-nonprod`, the root e-mail, `account_id`,
   `ou = "transitional"`, `budget_usd` per the tech lead's decision). Drop the ID from
   `org_access_pending_account_ids` if it is there.
2. In the same step, set the CI secret from that file (README §11.2 item 3):
   `grep -vE '^[[:space:]]*aws_profile[[:space:]]*=' terraform.tfvars | gh secret set MGMT_TFVARS --repo AdventureAsia365-Ecosys/AA-CIS-Infra`
3. The trusted access check of README §4.
4. Plan. Expected: the account imported, `parent_id` root to `Transitional` (in place), its budget, anomaly monitor and
   subscription, 2 Identity Center assignments, `aws_iam_role_policy.org_member_access[0]`; **0 to destroy**. Anything
   else: stop. Then apply that saved plan.
5. Check: `aws organizations list-parents --child-id <nonprod-account-id> --profile aa-mgmt --region us-east-1` shows
   the `Transitional` OU; `aws organizations list-policies-for-target --target-id <transitional-ou-id> --filter SERVICE_CONTROL_POLICY --profile aa-mgmt --region us-east-1`
   lists `FullAWSAccess` and `aa-scp-deny-leave-close`.
6. Sign in once through the access portal with `AA-Admin` into the nonprod account.
7. Run Terraform Drift by hand on `main`: the `accounts/management` entry reads "In sync" (README §11.3). Then, in the
   same session, one Terraform Apply Dev dispatch with `root = management` that plans no change: after a local apply
   that added an IAM object, it proves the CI apply role can still refresh this root (S274 lesson); an AccessDenied
   names the read to add (README §11.3 item 3).

Rollback from here: README §9, row "in `Transitional`" (move it to the root first, or remove-account).

## 7. Close the day (agent)

- Repeat 1.2-1.3 once more; record ECS revisions, health and membership in the state snapshot.
- Lift the freeze.

## From 03/12 (first session on or after)

- **Billing view.** The nonprod account's Cost Explorer shows December as pro forma, and the management account shows
  the nonprod account; the CIS Spend page shows December rows; the per-App budgets of the nonprod account read above 0
  after about 24 h (budget history restarts at the join). Re-set the budget thresholds on the pro forma numbers. If the
  December view is empty, ask the reseller about the billing group (R6).
- **Spend alarm.** The nonprod account's anomaly monitor stops evaluating (`LastEvaluatedDate` no longer moves):
  record it; budgets are the only spend alarm now, so agree tighter or daily budgets on the nonprod account with the
  tech lead.
- **Cost reconcile.** Review the nonprod account's Bedrock `mismatch` rows of 02/12 onward against the pricing plan;
  if the daily Cost Explorer refresh was paused, switch it back on on the date the tech lead chose (07/12, accepting
  0 or pro forma for 01/12-02/12 and their `mismatch` rows, or 01/01).
- **CloudTrail second copy.** About 17-53 USD per 30 days until `aa-cis-dev-trail` is removed (README §8, §10): read
  the CloudTrail line in Cost Explorer after a few days; after 7 days of clean `aa-org-trail` delivery, remove the
  account's own trail through the CI apply role (README §8).
- **Reseller access.** After the reseller answers R3: remove its Identity Center role and SAML provider from the
  nonprod account, then run readiness check 1.6 again.
- **Organization admin role.** README §6 steps 2-3, now in `Transitional`.
- **RCP and tag policy (S300).** After apply 3a (README §4): the checks of README §7a, above all that the account's
  CloudTrail, ALB access-log and SES deliveries keep arriving under the TLS RCP.
- **Before apply 4** (one quiet week): readiness check 1.8, the us-east-2 rule vs SCP 3, SCP 2 and the `aa365-admin`
  role (README §6 step 7), a clean `accounts/aa365` plan, then the SCP tests of README §7.
- **Paperwork** (tech lead and business owner): support plans of both accounts aligned (Basic), the management
  account's tax registration and billing address, its card kept as the fallback if the transfer is ever withdrawn,
  the reseller's November statement and invoices (R5).
