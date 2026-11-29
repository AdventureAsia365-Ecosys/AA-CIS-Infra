# AA-1004, lane l5 (S298): org move docs after the read-only audit

Docs only. Brings `accounts/management/README.md` §6, §8-§10 and `docs/runbooks/org-move-readiness-checks.md` in
line with the S298 read-only audit of the nonprod account's move (synthesis plus two verifier passes; the verifiers'
corrections won), and adds `docs/runbooks/org-move-day-of-checklist.md` for 02/12/2026. Nothing is applied.

## Decisions

- **Direct transfer is the method.** AWS supports direct account transfers between organizations (What's New
  2025-11; `orgs_account_migration.html`): the new organization invites, the member accepts, with no leave step and no
  standalone window. The reseller confirmed it for 02/12. So the old "leave, then accept" text, the standalone-window
  payment-method precondition and R4 as a move blocker are gone; the payment method, contacts and support plan stay
  only as conditions of the remove-account rollback.
- **Check 1.3 now simulates the accept**, not only the leave: AWS docs say the accepting principal of a direct
  transfer needs `organizations:AcceptHandshake` and `organizations:LeaveOrganization` (plus
  `iam:CreateServiceLinkedRole` when the Organizations service-linked role is missing).
- **Apply 3 is local only**, with `MGMT_TFVARS` set again in the same step. No pending ID was ever set, so the plan
  adds `aws_iam_role_policy.org_member_access[0]` (count 0 to 1), which the CI apply boundary denies; and a CI plan
  against an old secret wants to drop `member["nonprod"]` (prevent_destroy, CI red).
- **Two rollback cases**: under the root (direct transfer back, or remove-account) and in `Transitional` (SCP 1 denies
  `LeaveOrganization`, so first `ou = "root"` or detach SCP 1, or remove-account, which SCPs never block).
- **CloudTrail second copy**: the billing verifier's measured range (28k-88k events/day, 17-53 USD per 30 days) is
  used, not the synthesis' 65-70 USD/month (top of that range) or the old README "0-1".
- **Transfer status**: `ACCEPTED` stays after the start (no `ACTIVE` value); the started check is status +
  `StartTimestamp` passed + no `EndTimestamp`.
- **New question R7** (Marketplace charges on the transferred bill), and R6 reworded to pro forma visibility (who
  pays is stated by AWS; what we see depends on the billing group and pricing plan).

## Changed

- README: header note, file table row of `cost_anomaly_app_tag.tf`, §4 apply 3 row, §6 rewritten (direct transfer,
  step 4 done on 29/11, step 5 invite + accept with the permissions, step 6 apply 3 local + secret, step 7 adds the
  us-east-2 rule and SCP 2's alternate-contact deny, rollback by position), §8 wording on who pays the second copy,
  §9 rollback rows, §10 cost line and its explanation.
- Runbook: intro, 1.1-1.8 results and reframing (1.3 accept, 1.7 rollback-only), section 2 (tag activation), section 3
  table with a status column, R7 added.
- New day-of checklist page.
- The Terraform comments that name "Billing Transfer of 01/12/2026" (`organization.tf`, `scp.tf`,
  `org_member_access.tf`) stay: that is the transfer's start date, still true, and touching `.tf` would trigger plans.

## Tradeoffs

- Organizations commands on the new page use `--region us-east-1` (global endpoint, as the S298 audit ran them); the
  older README §7 and runbook commands keep `us-west-1`, which also works.
- The day-of LLM smoke uses the existing CIS probe job (one call per enabled deployment through `LLMClient`, logged
  as `adhoc_conn_test`) instead of a new script; a live run needs `LLM_DAILY_PROBE=on`, with "Test connection" as the
  fallback.
- Pausing the CIS daily Cost Explorer refresh is left as an option for the tech lead. Its window is the month to
  date (from the 1st) or 5 days back, whichever starts earlier, so every December run asks again for 01/12-02/12 and
  the 03/12-06/12 runs also for 28/11-30/11. Off until 06/12 protects the late-November rows only; 01/12-02/12 stay
  exposed (0 or pro forma, reconcile `mismatch`) unless it stays off until 01/01, which leaves no December Cost
  Explorer data in CIS for the month. Review fix (S298): the first draft wrongly said 07/12 ended the exposure.

## Should know

- No account ID, ARN, organization ID or e-mail in any changed file; accounts by role, IDs as placeholders.
- The CIS reconcile schedule is an ECS environment switch (`LLM_COST_RECONCILE`) with an hour constant, not an
  admin-editable setting (S279 thresholds rule): follow-up, not changed here (docs-only lane).
