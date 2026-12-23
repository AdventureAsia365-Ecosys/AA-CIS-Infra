# AA-1176 — Dev-only E2E owner (root ADR 0006a A10h), AA-CIS-Infra part

Tech lead decision S288: the orchestrating agent signs in as "an admin like me" (never the business owner) for the
owner-only live checks: staff view-as in CIS and Booking, Platform › Compliance › Refresh, Staff › Add, a Booking sale
exception on a synthetic plan. One new WORKFORCE address, `e2e-owner@e2e-mail.lumiguides.it.com`. The app sides are in
AA-CIS-App, AA-Booking and AA-Partner `docs/implementation-notes/AA-1176-e2e-owner.md`.

## Decisions
- **Trigger entry.** `workforce.E2E_OWNER_TEST_STAFF_EMAIL` / `_GROUPS = ("booking-admin", "cis-admin")`, one entry in
  `E2E_DEV_ONLY_TEST_STAFF`, no extra group set. The tech lead's real set is `cis-admin, booking-admin,
  crm-platform-admin` (root access review S283 §5 W2); the E2E owner mirrors it without the CRM platform group (the
  Refresh evidence only needs a `cis-admin` OPS reader in the CRM). The pre token trigger refuses any other set.
- **No `identity.tf` change.** The Dev-only flag `E2E_DEV_ONLY_STAFF_ENABLED` (`var.environment == "dev"`) and the
  `lifecycle.precondition` on `aws_lambda_function.identity_trigger` (A10b) already gate every entry of the map; a test
  pins the new entry inside that map, not in the always-on `E2E_TEST_STAFF`.
- **Mailbox.** `local.e2e_mail_owner_recipient` appended to `aws_ses_receipt_rule.e2e_cognito_admin` (prefix
  `inbound-admin/`, object reads denied to everyone but the MFA admin role by `DenyAdminPrefixReadsExceptMfaAdmin`).
  Never on `e2e_cognito` (CI-readable `inbound/`). No bucket statement changes: same prefix. That read being MFA-admin
  only is what lets CIS, Booking and the CRM exempt this administrator from their MFA switches.
- **Cognito user.** `tools/identity/crm_dev_identity.py e2e-owner [--apply]`: AdminCreateUser with SUPPRESS,
  `email_verified`, no password, name "E2E owner", then the two groups; refuses any other group and any env but dev.
- **Directory row + owner marker: a master run-script, not a migration seed.** `db/scripts/aa1176_e2e_owner_row.py`
  (clone of the S287 `aa1155_custom_maker_grants.py` pattern), merged with `READ_ONLY = True`. A seed would put an owner
  row on every future environment; the script runs on Dev only, by hand, reviewed. It inserts the row when missing
  (Staff page shape), upserts the Booking `admin` grant, sets `is_owner` with an UPDATE that repeats the CIS 473 scope
  (admin, no custom role, no password, not the business owner, active), audits each write (actor
  `script:db-migrate-aa1176`, `source: db-script:aa1176`, `e2e_owner: true`), and refuses two rows, a business owner,
  another role, a custom role, a password, a disabled row (a person re-enables it) or a CRM role. `REMOVE = True` is the
  cleanup after Staff › Disable (marker off, grant deleted, audited): it refuses while the row is still active and ends
  every run with a `cognito` line saying the Cognito user was NOT touched. It refuses to run before CIS 473 is applied.

## Changed
- `accounts/aa365/lambda_src/identity_triggers/workforce.py` (+ docstring A10h) and its tests.
- `accounts/aa365/e2e_mailbox.tf` (one local, the admin rule's recipients, header comment) and its tests.
- `tools/identity/crm_dev_identity.py` (`e2e-owner`), its tests and `tools/identity/README.md`.
- `db/scripts/aa1176_e2e_owner_row.py`, `db/tests/test_aa1176_e2e_owner_row.py`.
- `CONTEXT.md` (mailbox line).

## Tradeoffs
- An owner-level identity exempt from the MFA switches is the real widening. It holds because: the token exists only on
  Dev (flag + precondition, and CIS / Booking / CRM each refuse it outside dev), its groups are exact, its code is
  readable only by the MFA admin role, and the row can never be the business owner (CHECK + code).
- The run-script does not disable the Cognito user in REMOVE mode (no Cognito access from the migrator task). That
  matters: Booking takes `admin` from the token's groups (and its own staff row), the CRM is token-only, so after a
  database-only removal the enabled Cognito user would still be a full, MFA-exempt Booking administrator and a CRM
  reader; only CIS would refuse it. So Platform › Staff › Disable (row inactive + AdminDisableUser + global sign-out) is
  the only immediate removal, and REMOVE refuses an active row: it can only run as the cleanup after Disable, never
  instead of it (review finding, S288). Rejected: giving the migrator task Cognito rights (a new IAM grant to a
  master-DB task for one Dev identity).

## Should know — expected Terraform plan (Terraform Plan on main, then Apply)
Only these changes; anything else: stop.
- the 4 identity trigger Lambdas get a new version (one `archive_file` hash change) and their 4 `live` aliases move;
- `aws_ses_receipt_rule.e2e_cognito_admin[0]` updated in place: one more recipient.
Verify after apply:
`aws ses describe-receipt-rule --rule-set-name aa-cis-dev-e2e --rule-name e2e-cognito-admin --profile aa365-admin --region us-west-1`
(the recipient list holds `e2e-owner@…`; `e2e-cognito` does not).

## Should know — live order
1. CIS 473 applied (Infra copy PR → Migration Apply → `bot/db-schema-reference` PR merged).
2. CIS, Booking and Partner code PRs merged and deployed (their refusals and exemptions live) BEFORE step 3.
3. This PR merged, Terraform Plan read, Terraform Apply.
4. `crm_dev_identity.py e2e-owner --env dev` dry run, then `--apply` (exported credentials, `--profile ""`,
   `</dev/null`; check the account first).
5. DB Migrate `mode=run-script script=aa1176_e2e_owner_row` (DRY RUN), review, one-line PR `READ_ONLY = False`,
   dispatch again: expect `is_owner` true, business owner false, Booking grant admin, audit rows, identity not linked.
6. CIS sign-in first (AA-CIS-App `tests/e2e/admin-evidence/owner-live.spec.ts`, `E2EOWNER=1`), then Booking.

## Removal
- At once, and only this way: a CIS owner disables the row on Platform › Staff (row inactive, AdminDisableUser, global
  sign-out); check that both Cognito steps report no error. Database-only removal is NOT a removal (the token alone
  still opens Booking and the CRM).
- Afterwards (cleanup, optional before the family removal): the run-script's REMOVE mode clears the owner marker and
  deletes the Booking grant; it refuses while the row is still active.
- With the A10 family (AA-1054): the trigger entry, the recipient, the tool command, the run-script, the app constants
  and guards, the row (DRY RUN procedure) and the Cognito user, a CIS migration restoring the 462 CHECK, Terraform
  Apply.

## S320 — A10h-2: the E2E owner also holds `crm-platform-admin` on Dev (AA-1467)
Tech lead decision S320 (23/12/2026): the AA-1467 rehearsal of the root runbook `docs/ops/runbooks/pilot-agency-onboarding.md`
stopped at step 2 / 3.2 (CRM agency create and first owner invite answer 403 `missing_group` without
`crm-platform-admin`, which only the tech lead held). The E2E owner gets that group on Dev only, so the orchestrating
agent can run the whole runbook on a synthetic agency.

### Decisions
- **An extra exact set, not a new own set.** `workforce.E2E_OWNER_CRM_ADMIN_TEST_STAFF_GROUPS = ("booking-admin",
  "cis-admin", "crm-platform-admin")` is the E2E owner's one `E2E_DEV_ONLY_EXTRA_GROUP_SETS` entry (same mechanism as
  A10e-2). `E2E_OWNER_TEST_STAFF_GROUPS` stays `("booking-admin", "cis-admin")`, so the token is valid before the group
  is added and after it is removed: Terraform Apply and the tool run can happen in either order and a rollback is one
  `admin-remove-user-from-group`. Any other set is still denied (tests pin the 3-set, deny 2-sets with the CRM group,
  4-sets, `crm-ops` / `crm-support` instead, and the 3-set on every other E2E address and without the exact flag).
- **No other E2E address may hold `crm-platform-admin`** (own set, `E2E_TEST_STAFF` or extra set): guard in
  `test_a10h_constants_and_scope`.
- **Tool.** `crm_dev_identity.py e2e-owner` now ensures the three groups; on the existing user it adds only
  `crm-platform-admin` (the existing missing-group path, idempotent; test
  `test_e2e_owner_adds_only_crm_platform_admin_to_the_existing_a10h_user`). Still Dev only, still refuses any group
  outside the three.
- **No Terraform resource or variable change.** The Dev-only flag `E2E_DEV_ONLY_STAFF_ENABLED` and its precondition
  are unchanged; the set is a code constant, no setting can widen it (a security invariant, not an admin setting).

### Changed
- `accounts/aa365/lambda_src/identity_triggers/workforce.py` (docstring A10h-2, constant, extra set entry) and
  `identity_triggers_tests/test_workforce.py`.
- `tools/identity/crm_dev_identity.py` (`E2E_OWNER` groups, help, docstrings), `tools/identity/tests/test_crm_dev_identity.py`,
  `db/tests/test_aa1176_e2e_owner_row.py` (the pinned tool constant), `tools/identity/README.md`.

### Tradeoffs
- **The widening.** An identity whose second factor is the MFA-only mailbox read (no authenticator code, exempt from
  the administrator MFA switches) is now also CRM platform admin on Dev: it can create agencies, invite their first
  owner and use every `/crm/ops/v1` write. It holds because the flag, the precondition and every app's ENVIRONMENT check
  keep it on Dev, where every agency is synthetic or test data, the codes are readable only by
  the MFA admin role, and the tech lead chose it to let the agent rehearse the runbook unattended. Prod never sees it.
- **Alarm AA-1185** (`identity_alerts.tf`, a WORKFORCE user added to an admin group) fires once when the tool adds
  `crm-platform-admin`. Expected; not silenced. Acknowledge it with this note as the reason.

### Should know — CIS, AA-Booking and AA-Partner must accept the 3-set first
Each app pins the E2E owner's groups exactly to `{cis-admin, booking-admin}` and refuses any other set:
AA-CIS-App `api/core/e2e_staff.E2E_OWNER_GROUPS` (staff_identity `_check_e2e_owner`, 403 `e2e_owner_scope`), AA-Booking
`backend/app/auth/e2e_owner.E2E_OWNER_GROUPS` (`check_session`, 403 `e2e_scope`), AA-Partner
`api/app/auth/e2e_staff.E2E_OWNER_GROUPS` (`e2e_owner_allowed` via route_guard, 403 `e2e_read_only`). Until each also
accepts the A10h-2 set, adding the group locks the E2E owner out of all three. AA-Partner also has to decide how far the
platform-admin E2E owner reaches (all agencies, or synthetic agencies only like A10c).

### Should know — live order (S320)
1. This PR merged; Terraform Plan on main shows only the 4 identity trigger Lambdas' new version (one `archive_file`
   hash) and their 4 `live` aliases; then Terraform Apply Dev (`root=aa365`).
2. CIS, AA-Booking and AA-Partner PRs that accept the 3-set merged and deployed.
3. `crm_dev_identity.py --env dev e2e-owner` dry run (`groups_missing: ["crm-platform-admin"]`), then `--apply`
   (`groups_added: ["crm-platform-admin"]`); a second `--apply` adds nothing.
4. Sign in as the E2E owner to CIS, Booking and CRM; the CRM agency create / first owner invite no longer answer
   `missing_group`. Alarm AA-1185 fires once (expected).
