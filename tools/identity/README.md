# tools/identity — WORKFORCE bootstrap tool (AA-854, root ADR 0006)

`workforce_bootstrap.py` is run by hand by an AWS admin: profile `aa365-sso` (Identity Center) by default,
`AA_AWS_PROFILE` overrides it, `--profile` overrides both (AA-1004, S305). `breakglass-init` and `breakglass-verify`
default to the MFA profile `aa365-admin` instead: by design the break-glass secret is readable only by the MFA admin
role. The other identity tools here follow the same default. CI only runs its
tests (`.github/workflows/identity-triggers-test.yml`, job `workforce-bootstrap-tests`). It uses the
standard library and boto3 only. Run it with any Python that has boto3, for example the CIS venv:

```bash
PY=/home/nghiep/projects/AA-Ecosys/apps/AA-CIS-App/.venv/bin/python
T=/home/nghiep/projects/AA-Ecosys/infra/AA-CIS-Infra/tools/identity/workforce_bootstrap.py
```

The tool first checks that the credentials are for acc2 (`--expect-account`; the ID is in the private account map).
It reuses the AWS CLI assume-role cache, so one MFA prompt covers both the tool and `aws`.

| Command | What it does | Plan step |
|---|---|---|
| `$PY $T create-staff --email someone@adventure.asia --groups cis-admin,booking-admin [--name "..."]` | AdminCreateUser with `MessageAction=SUPPRESS` and `email_verified=true`, then AdminAddUserToGroup. It never sets a password. A re-run adds the groups to the existing user. Addresses outside `@adventure.asia` and unknown groups are refused before any AWS call. | A3 |
| `$PY $T create-staff --email x@example.com --groups cis-admin --trigger-refusal-test` | Skips the client-side domain check only (the address must be outside `@adventure.asia`) and never adds groups. Prints `trigger: refused server-side (UserLambdaValidationException): ...` and exits 0 when the pre sign-up trigger refuses. If Cognito accepts the user instead, the tool disables it, prints the `admin-delete-user` command and exits 1. Client-side refusals always start with `refused client-side:`, so they cannot be mistaken for the trigger's. | A5 |
| `$PY $T breakglass-init` | Creates the break-glass user (`admin@adventure.asia`, decision D1) or rotates it, adds it to cis-admin and booking-admin, sets a random permanent password, signs in on `aa-workforce-dev-breakglass`, enrols and verifies TOTP, and stores `{username, password, totp_seed, created_at}` in `aa-identity/dev/breakglass`. First it checks that the secret exists (DescribeSecret, metadata only), so a missing secret fails before the user is touched. A `finally` block then revokes the refresh token, signs the user out everywhere and **disables** the user. | A2 |
| `$PY $T breakglass-verify` | Reads the secret, enables the user, waits for a fresh TOTP window, signs in with password + TOTP, prints the access-token claim summary, then revokes, signs out and **disables** the user (`finally`). | A2 |
| `$PY $T breakglass-otp-probe` | Root ADR 0006a A4 check (AA-816): does Cognito offer `EMAIL_OTP` (an e-mail code) as a first factor to the TOTP-enrolled break-glass user? Enables the user if it is disabled, then for each of `aa-workforce-dev-breakglass` and `aa-workforce-dev-cis-admin` calls InitiateAuth `USER_AUTH` with **USERNAME + SECRET_HASH only** (client secret read with DescribeUserPoolClient, kept in memory): once with no preference, then with `PREFERRED_CHALLENGE=EMAIL_OTP` unless EMAIL_OTP was already listed. It never sends a password, never answers a challenge, never creates a Secrets Manager client (so no I1 secret alert) and so never gets a token (no token alarm). A `finally` block puts the user back: global sign-out + **disable** if it was disabled at the start; a user that was already enabled is left enabled (with a warning). stdout is one JSON document (`verdict`, per client `no_preference` / `prefer_email_otp` with `challenge`, `available_challenges`, `error`), progress goes to stderr. Exit **0** = EMAIL_OTP not offered on any client, **1** = offered (the finding; Cognito then sends one code e-mail to the mailbox) or inconclusive, **2** = cleanup incomplete (run the printed `admin-disable-user`). Never run it while a break-glass sign-in test is running. | A4 |
| `$PY $T staff-totp-enroll --email someone@adventure.asia [--client cis-admin\|booking-staff\|crm-staff] [--rotate]` | AA-1111 S2 (root ADR 0006c). **Run it yourself in your own terminal, never through an agent.** Refuses the break-glass address, unknown or disabled users and an already enrolled user without `--rotate`, before any change. Asks the person for a new password twice (hidden; at least 16 characters), sets it permanent, signs in on the staff client, prints the TOTP setup key and an `otpauth://` URI **once** on stderr (the reveal channel, never through the redactor), asks for the 6-digit code from the app (3 tries), verifies it and makes TOTP the preferred MFA. A `finally` block revokes the refresh token and signs the user out everywhere; the user is **never disabled**. Reads the staff client's secret with DescribeUserPoolClient, or, once the client has rotated secrets, from its Secrets Manager key (client_secret_rotate.py location; S303: the cis-admin client is rotated). Runbook: `docs/runbooks/staff-admin-mfa.md`. | AA-1111 |
| `$PY $T staff-totp-check --email someone@adventure.asia` | AA-1111 S2: asks the password and the current code, signs in, prints the safe access-token claims including `amr` / `acr`, exit **0** only when `amr` holds `otp` (the claim CIS, Booking and the CRM check before their MFA switches go on), **1** otherwise; then revokes and signs out (never disables). | AA-1111 |
| `$PY $T authorize-url` | Spike: prints the managed-login authorize URL for `cis-admin` with `http://localhost:3000/api/auth/callback/cognito`, PKCE S256. The verifier and state go to `.tmp-session/identity-spike/pkce-pending.json` (mode 0600). | A3 |
| `$PY $T exchange-code` | Spike: paste the callback URL from the browser (prompted, so it stays out of shell history). The tool checks the state and the redirect URI, exchanges the code with the client secret (read with DescribeUserPoolClient, kept in memory), prints the non-secret claims of the access and ID tokens, then revokes the refresh token. The pending file is deleted. | A3 |

## Pilot day: `e2e_identity_fence.py` (AA-1054)

`e2e_identity_fence.py` lists the Dev-only E2E staff users of the WORKFORCE pool (root ADR 0006a A10 ... A10i: every
`E2E_*_EMAIL` constant of `accounts/aa365/lambda_src/identity_triggers/workforce.py`, read with `ast`, plus any other
pool user of the E2E mailbox domain as `unmapped`) with their exception code, a masked label, `in_pool`, `enabled` and
the Cognito status. It never prints an e-mail address or a Cognito username. It reads the pool with ListUsers only.

| Command | What it does |
|---|---|
| `$PY tools/identity/e2e_identity_fence.py` | DRY RUN (the default): the listing, nothing changed. Exit 0. |
| `$PY tools/identity/e2e_identity_fence.py --json` | The same listing as one JSON document on stdout. |
| `$PY tools/identity/e2e_identity_fence.py --apply` | **Pilot day only** (tech lead decision S295 sec-Q11): AdminDisableUser + AdminUserGlobalSignOut for every enabled E2E user, then the listing again (read-back). Exit 0 only when every E2E user in the pool reads `enabled: false`; 1 when one stays enabled. Never deletes a user, never touches another address. |

A new `E2E_*_EMAIL` constant in the trigger without a code in `CODES` stops the tool before any AWS call (exit 2) and
fails `tools/identity/tests/test_e2e_identity_fence.py`. The order of the pilot day (the CIS pilot fence setting first,
then this tool) is in the root runbook `docs/ops/runbooks/pilot-agency-onboarding.md`, section "Pilot day". Undo, only
if the pilot is called off: `aws cognito-idp admin-enable-user` per user, by hand.

## EXTERNAL pool review: `external_pool_review.py` (AA-1275)

Read only (Describe / List calls only; `tools/identity/tests/test_external_pool_review.py` pins the call list). The
DRY RUN before the AA-1275 apply that closes self sign-up on the EXTERNAL pool, and the read-back after it. Prints the
pool's `allow_admin_create_user_only`, MFA, deletion protection, pre sign-up trigger and estimated user count, the app
client names and identity providers, then the users as counts only: by status, enabled, creation path (read from the
status), e-mail class (`e2e_mailbox`, `staff_domain`, `platform_domain`, `public_webmail`, `other`) and creation month.
No address, username or `sub` is printed. Verdict: `closed` (admin-create only and no client left), `admin_only` (the
flag is on, a client is left), `open`.

| Command | What it does |
|---|---|
| `$PY tools/identity/external_pool_review.py` | The review as text. Exit 0. |
| `$PY tools/identity/external_pool_review.py --json` | The same as one JSON document on stdout. |
| `$PY tools/identity/external_pool_review.py --expect-closed` | After the apply: exit 1 unless the verdict is `closed`. |

## IAM users without MFA: `iam_user_mfa_check.py` (AA-1111, S295 audit SA-85)

Read only. Lists the IAM users of one account with `console_login`, `mfa_devices`, `active_access_keys` and a
verdict (`FLAG` = console password and no MFA device), then one line for the root user from GetAccountSummary (root
access keys present = `FLAG`; root MFA off = `review`, expected only for a member account under centralized root
access). User names are masked (`user-<6 hex>`) unless `--show-names`; the output never holds an account ID, an ARN or
an access key id. The account must be `--expect-account` (default acc2; `''` turns the guard off for another profile).

| Command | What it does |
|---|---|
| `$PY tools/identity/iam_user_mfa_check.py` | acc2 (profile `aa365-sso`, or `AA_AWS_PROFILE`): the table + the root line. Exit 0 no flag, 1 a flag, 2 usage / account / AWS error. |
| `$PY tools/identity/iam_user_mfa_check.py --json` | The same as one JSON document (`users`, `root`, `flagged`). |
| `$PY tools/identity/iam_user_mfa_check.py --profile aa-mgmt --expect-account ''` | Another account (here the management account after `aws sso login --sso-session aa-mgmt-sso`). |

What to do with a flag: `docs/runbooks/iam-user-mfa.md`.

## What to expect

- Break-glass sign-in (init and verify) fires the alarm `aa-identity-dev-breakglass-token-issued`
  (ALARM, then OK). Reading or writing the secret fires the I1 CloudTrail alert. Both are expected;
  note each run in the session log.
- Output is status lines, claim summaries and the secret's `VersionId`. Passwords, TOTP seeds and codes,
  client secrets, authorization codes and tokens are never printed. Errors print as one line, with no
  traceback.
- A re-run of `breakglass-init` rotates both the password and the TOTP seed: it clears the old TOTP
  preference first, so it never needs the old secret value.
- **Fail closed.** If any cleanup step (revoke, global sign-out, disable) fails, the command exits 1
  (`breakglass-otp-probe`: exit 2), prints `cleanup INCOMPLETE` with the `admin-disable-user` command to
  run by hand, and does not print `done`/`OK`, even when the main work succeeded.
- `breakglass-otp-probe` raises neither break-glass alert. After it, confirm the user is disabled:
  `aws cognito-idp admin-get-user --user-pool-id "$(terraform -chdir=accounts/aa365 output -raw identity_workforce_pool_id)" --username admin@adventure.asia --profile aa365-sso --region us-west-1 --query Enabled`
  (AdminGetUser counts as one MAU; the tool itself uses ListUsers).
- If `breakglass-init` fails after the new password is set but before the secret is written, it warns
  `break-glass credentials NOT stored`: the previous password is already invalid, so re-run `breakglass-init`.

## Tests

```bash
cd /home/nghiep/projects/AA-Ecosys/infra/AA-CIS-Infra
$PY -m pytest -p no:cacheprovider -q tools/identity/tests
```

The tests cover the RFC 6238 vectors, botocore Stubber checks (SUPPRESS and `email_verified` always sent,
out-of-domain addresses refused before any call, the user disabled even when a step fails; for
`breakglass-otp-probe`: exact InitiateAuth parameters with no PASSWORD, RespondToAuthChallenge trapped,
no Secrets Manager client created, an enabled user left enabled, exit 2 on a failed disable) and a
capsys check that no secret value reaches stdout or stderr. They make no AWS calls.

`scripts/` is gitignored in this repo, so this tool lives in `tools/`. Check with `git ls-files tools/identity`.

## crm_dev_identity.py — AA-Partner (CRM) Dev identity (AA-935)

Same rules as above (admin with MFA, stdlib + boto3, account guard, values never printed). DRY RUN unless `--apply`.
Pools and clients are found by name (`aa-<pool>-<env>`; client `aa-partner-<env>-partner-web`). `--pool external` or
`--pool partner` (AA-939, root ADR 0006b: the partner pool, MFA required); without `--pool`, `web-secret` uses the
partner pool and the other commands the external pool (AA-1134: the EXTERNAL `cis-portal` client is retired).

| Command | What it does |
|---|---|
| `$PY tools/identity/crm_dev_identity.py e2e-users [--apply] [--write-secrets]` | The e2e users of the synthetic CRM agencies (`crm_e2e_users.json`, same agency keys and roles as AA-Partner `api/app/seed/catalogue.py`) in the EXTERNAL pool: `e2e-test-crm-<agency>-<role>@e2e-mail.lumiguides.it.com`, AdminCreateUser with `MessageAction=SUPPRESS` and `email_verified=true`, no password (e-mail code sign-in; the codes land in the e2e mailbox bucket, `e2e_mailbox.tf`). Re-runs create only the missing users. Prints each user's `sub`, the seeder argument `--member <agency>:<role>:<sub>` and the full `python -m app.seed --apply ...` command to run in the CRM API container (ECS Exec). `--write-secrets` stores `{email, sub, agency, role, pool}` in `crm/dev/e2e-test-crm/<agency>-<role>`. |
| `$PY tools/identity/crm_dev_identity.py --pool partner e2e-users --apply --write-secrets` | AA-939: the same users in the partner pool. A new user is created with SUPPRESS and a random temporary password, then enrolled through the partner-web client the way a person signs in the first time (USER_AUTH + PASSWORD, a random permanent password, TOTP enrolment), and `{email, sub, agency, role, pool, password, totp_secret}` is stored in its secret (`--write-secrets` is required: the values exist nowhere else). Existing users keep their stored values. Entries with `"invitee": true` are skipped. Expect one partner-pool "admin bypass" alert mail per run (identity_partner.tf). The E2E environment secrets `E2ECRMPASSWORD` / `E2ECRMTOTP` are copied from the owner's secret. |
| `$PY tools/identity/crm_dev_identity.py --pool partner invitee-reset [--apply]` | AA-939: deletes the partner-pool account of the `"invitee": true` address so the one-off timed E2E "invite -> active < 5 min" (AA-Partner `e2e/tests/invite.spec.ts`) starts from no account. |
| `$PY tools/identity/crm_dev_identity.py --pool partner invitee-reset --invitee studio-viewer [--apply]` (or `studio-editor`) | AA-979: deletes the partner-pool account of one Content studio invitee (`e2e-test-studio-<role>@e2e-mail.lumiguides.it.com`, `studio_invitees` in `crm_e2e_users.json`, a recipient of the e2e mailbox rule) before the phase 2 re-enrolment E2E invites it again (staff invitation from the Dev-only E2E CIS admin, synthetic tenants only, root ADR 0006a A10b-1). One role per run, so the other role's account and saved credentials stay. Without `--invitee` the CRM invitee is reset, as before. |
| `$PY tools/identity/crm_dev_identity.py web-secret [--apply] [--rotate-session]` | Writes `crm/dev/web` (the `crm_web.tf` secret shell) = `{cognito_client_secret, session_secret}`: the client secret read from the partner pool's `partner-web` client (the default since AA-1134; `--pool external` is refused, the `cis-portal` client is retired), the session secret random and kept on re-runs unless `--rotate-session` (signs every CRM web user out). Run it before the first web task starts. |
| `$PY tools/identity/crm_dev_identity.py academy-web-secret [--apply] [--rotate-academy-session]` | AA-1105: adds the AA Academy host's two keys to `crm/dev/web`: `academy_cognito_client_secret` (read from the WORKFORCE client `aa-workforce-dev-academy-web`) and `academy_session_secret` (random, kept on re-runs unless `--rotate-academy-session`, never equal to the agency or staff console key). Every other key stays as it is. Run it after the Terraform apply that creates the client and before the next web deploy. |
| `$PY tools/identity/crm_dev_identity.py web-sentry-dsn [--sentry-dsn DSN] [--apply]` | AA-1111: sets the key `sentry_dsn` of `crm/dev/web`, the server-side DSN of Sentry project `aa-partner-web` (the task maps it as `SENTRY_DSN` once `crm_web_sentry_enabled = true`). `--sentry-dsn` must be an `https://` DSN, or `''` (Sentry off). Without `--sentry-dsn` it only reports `"sentry": "on"`/`"off"`. The value is never printed; every other key stays as it is. Run it BEFORE the apply that turns the flag on. |
| `$PY tools/identity/crm_dev_identity.py web-mapbox-token --mapbox-token - [--apply]` | AA-948: sets the key `mapbox_public_token` of `crm/dev/web`, the URL-restricted public Mapbox token (`pk.`) of the AA-Partner proposal builder map (the task maps it as `MAPBOX_PUBLIC_TOKEN` once `crm_web_mapbox_enabled = true`). `-` reads the token from stdin, so it stays out of the shell history; a secret `sk.` token is refused; `''` removes the map. Without `--mapbox-token` it only reports `"map": "on"`/`"off"`. The value is never printed; every other key stays as it is. Run it BEFORE the apply that turns the flag on. |
| `$PY tools/identity/crm_dev_identity.py staff-web-secret [--apply] [--rotate-staff-session]` | AA-1019: adds the AA staff console's two keys to `crm/dev/web`: `staff_cognito_client_secret` (read from the WORKFORCE client `aa-workforce-dev-crm-staff`) and `staff_session_secret` (random, kept on re-runs unless `--rotate-staff-session`, never equal to the agency `session_secret`). The agency keys stay as they are (and `web-secret` now keeps the staff keys). Run it BEFORE the AA-1019 Terraform apply (the `aa-workforce-dev-crm-staff` client already exists; the apply only changes its URLs). Either order works, because the running service ignores task definition changes, but the runbook below uses this one: the task maps both keys and does not start without them. |
| `$PY tools/identity/crm_dev_identity.py e2e-staff [--apply]` | AA-1019 (root ADR 0006a A10c), Dev only: the AA-Partner staff E2E user `e2e-crm-staff@e2e-mail.lumiguides.it.com` in the WORKFORCE pool, groups exactly `crm-ops` + `crm-support`: AdminCreateUser with `MessageAction=SUPPRESS` and `email_verified=true`, no password, then AdminAddUserToGroup for the missing groups; refuses a user that holds any other group. Needs the AA-1019 trigger (Dev flag on) applied first, or the pre sign-up trigger refuses the address. Sign-in is the e-mail code: it lands in the e2e mailbox prefix `inbound-admin/` (rule `e2e-cognito-admin`), which only the MFA admin role reads. The CRM API lets this identity reach synthetic agencies only. |
| `$PY tools/identity/crm_dev_identity.py e2e-booking-writers [--apply]` | AA-1087 (root ADR 0006a A10e), Dev only: the write-capable AA-Booking E2E users in the WORKFORCE pool, each in exactly one group: `e2e-booking-staff@` (`booking-sales`), `e2e-booking-maker@` and `e2e-booking-checker@` (`booking-finance`), and since AA-1091 (A10e-2) the pricing checker `e2e-booking-pricing-checker@` (`booking-contracting`), all `@e2e-mail.lumiguides.it.com`. Same steps and refusals as `e2e-staff` (SUPPRESS, `email_verified=true`, no password, refuses a user in any other group). Needs the AA-1087 trigger (Dev flag on) applied first. Codes land in `inbound-admin/` (MFA admin role only). AA-Booking holds each user to its own writes on synthetic agencies only. |
| `$PY tools/identity/crm_dev_identity.py e2e-custom-maker [--apply]` | AA-1155 (root ADR 0006a A10g), Dev only: the custom-role maker `e2e-custom-maker@e2e-mail.lumiguides.it.com` in the WORKFORCE pool, groups exactly `cis-custom` + `booking-custom`. Same steps and refusals as `e2e-staff`. The two groups grant nothing alone: CIS and Booking read which custom role it holds from its CIS directory row (CIS 462; the CIS Staff page links the row to this user). Needs the AA-1155 trigger (Dev flag on) applied first. Codes land in `inbound-admin/` (MFA admin role only). Proof after Terraform Apply: sign in once and decode the access token; `cognito:groups` is `["booking-custom", "cis-custom"]`. |
| `$PY tools/identity/crm_dev_identity.py e2e-owner [--apply]` | AA-1176 (root ADR 0006a A10h), Dev only: the E2E owner `e2e-owner@e2e-mail.lumiguides.it.com` in the WORKFORCE pool, groups exactly `booking-admin` + `cis-admin` + `crm-platform-admin` (an administrator like the tech lead, never the business owner; `crm-platform-admin` since AA-1467 S320, trigger set A10h-2, so the agent can run the pilot agency onboarding runbook on Dev). Same steps and refusals as `e2e-staff`; on the existing user it adds only the missing group. Run `--apply` only after CIS, AA-Booking and AA-Partner accept the three-group set (each refuses the owner's token with the extra group until then). Its CIS directory row, Booking admin grant and owner marker come from the master run-script `db/scripts/aa1176_e2e_owner_row.py` (DB Migrate `mode=run-script`, CIS 473 applied first), not from this tool. Needs the AA-1176 trigger entry applied first. Codes land in `inbound-admin/` (MFA admin role only). Removal: a CIS owner disables it on Platform › Staff; full removal with the A10 family. |

### Runbook: an invitee lost the one-time password (AA-939)

The partner pool is admin-create only with required MFA, so the claim step shows the temporary password once (it
lives 15 minutes in a sealed cookie). If the person closed the page before the first sign-in, the account stays in
`FORCE_CHANGE_PASSWORD`: a second claim answers `already_claimed` without a password, and a new invitation to the same
address answers 409 `account_setup_pending` on its claim. The CRM task role may not reset it (the ADR 0006b
allow-list), so AA support does, after the agency owner confirms the address:

1. The owner withdraws the open invitation on Settings > Team (if there is one).
2. An admin with MFA checks the account never signed in (`UserStatus` must be `FORCE_CHANGE_PASSWORD`; never delete a
   `CONFIRMED` account here — that is the lost-factor runbook), with the pool id from `terraform output identity_partner_pool_id`:
   `aws cognito-idp admin-get-user --user-pool-id <partner-pool-id> --username <address> --profile aa365-sso --region us-west-1`
3. Delete it (one partner-pool "admin bypass" alert mail is expected):
   `aws cognito-idp admin-delete-user --user-pool-id <partner-pool-id> --username <address> --profile aa365-sso --region us-west-1`
4. The owner invites the address again; the new claim creates a fresh account and shows a new one-time password.

### Runbook: the AA Academy host keys (AA-1105, root ADR 0022)

Run by the orchestrator with the MFA admin role, after the AA-1105 Infra PR is merged:

1. Terraform Apply (creates the WORKFORCE client `aa-workforce-dev-academy-web`, the `academy.` alias and ALB rule, and
   the web task definition with the `ACADEMY_*` values; the running web task is not restarted).
2. `$PY tools/identity/crm_dev_identity.py academy-web-secret` (dry run: `would_write`, both keys), then `--apply`.
   This must happen before the next CRM web deploy: the task maps `academy_cognito_client_secret` and
   `academy_session_secret` and does not start without them.
3. Deploy the CRM web (AA-Partner Deploy Web Dev); `/healthz` on `academy.lumiguides.it.com` answers 200.

### Runbook: Sentry for the AA-Partner API and web (AA-1111)

Run by the orchestrator with the MFA admin role. The DSN values never go into a repo, a PR or a log.

1. Create the Sentry projects `aa-partner-api` and `aa-partner-web` and one client key each.
2. API: write the `aa-partner-api` DSN into the existing secret shell `crm/dev/sentry-dsn` (a plain string; the
   Secrets Manager `put-secret-value` call, with the value from a file or a pipe so it is not in the shell history).
3. Web, server half: `$PY tools/identity/crm_dev_identity.py web-sentry-dsn --sentry-dsn "$DSN"` (dry run:
   `would_write`, `"sentry": "on"`), then the same with `--apply`.
4. Web, browser half: set the AA-Partner `dev` environment variable `WEB_PUBLIC_SENTRY_DSN` (public by design).
5. Merge the tfvars PR (`crm_sentry_enabled = true`, `crm_web_sentry_enabled = true`), then Terraform Apply. The
   services ignore task definition changes: the apply restarts nothing.
6. Deploy the CRM API and the CRM web (AA-Partner Deploy Dev / Deploy Web Dev); each deploy copies the family's latest
   revision. The API logs its `sentry_enabled` line; a test error per service shows in Sentry with `environment=dev`.

A task whose secret lacks a mapped key, or whose secret has no value, fails to start: steps 2 and 3 come before 5.

The browser half (step 4) is baked into the web image at build time. ECR `aa-crm-dev-web` is IMMUTABLE and Deploy Web
Dev reuses the image already pushed for the commit it runs on, so a dispatch on a `main` commit whose web image exists
ships the old browser bundle (the server half still turns on: it comes from the task definition). The browser DSN
lands with the first web image built after step 4: check the run log for "already in ECR: reusing it"; if it says so,
the browser half waits for the next AA-Partner commit that touches `web/**`.

### Runbook: the Dev E2E staff user (AA-1019, root ADR 0006a A10c)

Run by the orchestrator with the MFA admin role, in this order, after the AA-1019 Infra PR is merged:

1. `$PY tools/identity/crm_dev_identity.py staff-web-secret` (dry run: `would_write`, both keys), then `--apply`.
2. Terraform Apply (publishes the WORKFORCE triggers with the A10c entry, the crm-staff callback on `portal.`, the web
   task definition with the `STAFF_*` values and the mailbox recipient).
3. `$PY tools/identity/crm_dev_identity.py e2e-staff` (dry run), then `e2e-staff --apply`; note the printed `sub`.
4. Deploy the CRM web (AA-Partner Deploy Web Dev); `/healthz` must answer `staff_auth_configured: true`.
5. Sign in at `https://portal.lumiguides.it.com/staff`: enter the address, then read the newest object under
   `inbound-admin/` of the e2e mailbox bucket with the MFA admin role for the code
   (`aws s3 ls s3://<e2e-mail-bucket>/inbound-admin/ --profile aa365-sso --region us-west-1`, then `aws s3 cp` that
   object to a local scratch file and read the 6-digit code; delete the local copy afterwards).

Expected alerts: none from creating the user (SUPPRESS, no password). Every token issue logs
`workforce_e2e_test_token_issued` with the address. The CIS staff reconcile may list the user as not in the CIS directory
(the Booking E2E user of A10a is the same case).

Removal (with A10 / A10a / A10b): `aws cognito-idp admin-delete-user` of the address, drop the trigger entry, the mailbox
recipient, the AA-Partner `E2E_CRM_STAFF_EMAIL` rule and the `e2e-staff` command; Terraform Apply.

### Runbook: the Dev Booking E2E write users (AA-1087, root ADR 0006a A10e)

Run by the orchestrator with the MFA admin role, after the AA-1087 Infra PR is merged:

1. Terraform Apply (publishes the WORKFORCE triggers with the three A10e entries and the three mailbox recipients of
   `e2e-cognito-admin`).
2. `$PY tools/identity/crm_dev_identity.py e2e-booking-writers` (dry run: three `would_create`), then `--apply`; note
   the three printed `sub` values.
3. Sign in at `https://booking.lumiguides.it.com/login` with one of the addresses and read its code under
   `inbound-admin/` as in the A10c runbook step 5. The first sign-in creates its `booking.staff_users` row.

Expected alerts: none (SUPPRESS, no password). Every token issue logs `workforce_e2e_test_token_issued`. The CIS staff
reconcile may list the users as not in the CIS directory, like A10a / A10c.

A10e-2 (AA-1091, S279): after the A10e-2 Infra PR, Terraform Apply, then the same command creates only the pricing
checker (`created`; the three A10e users print `exists`). The maker is the A10d user `e2e-cis-cs@`, which gets
`booking-contracting` from the CIS Staff page "Pricing team" preset (an owner), not from this tool.

Removal (with A10 / A10a / A10b / A10c / A10d, AA-1054): `aws cognito-idp admin-delete-user` of the four addresses,
drop the trigger entries, the mailbox recipients and the `e2e-booking-writers` command; Terraform Apply; AA-Booking
drops `app/auth/e2e_staff.py`. Faster stop on Dev: `aws cognito-idp admin-disable-user` of an address.

## staff_web_secret.py — staff frontends on ECS (AA-911, root ADR 0019 d23)

Fills the two secret shells of `modules/environment/staff_web.tf` from the WORKFORCE app clients (DescribeUserPoolClient,
values kept in memory, never printed): `aa-cis/<env>/admin-web` {`cis_admin_client_secret`, `breakglass_client_secret`}
and `booking/<env>/admin-web` {`booking_staff_client_secret`}. DRY RUN unless `--apply`; `--only cis|booking` for one
app; other keys of a secret are kept; a re-run with nothing to change writes nothing.

Order: Terraform apply (creates the shells) -> this tool `--apply` -> the first deploy of each app -> scale each
app's service (`aa-cis-<env>-admin`, `aa-booking-<env>-admin`) to 1. A client-secret rotation is
`client_secret_rotate.py` (below), which stores the new value itself; this tool then keeps the stored value (Describe
returns no secret for a rotated client) and never writes `None`.

```bash
python3 tools/identity/staff_web_secret.py            # dry run: which keys would change
python3 tools/identity/staff_web_secret.py --apply
```

Tests: `tools/identity/tests/test_staff_web_secret.py` (fakes, no AWS).

## client_secret_rotate.py — Cognito client secret rotation (AA-1182, key ceremony group 4)

Cognito returns a new client secret value **once**, in the `AddUserPoolClientSecret` response. Once a client has
rotated secrets, `DescribeUserPoolClient` returns no `ClientSecret` (the CLI prints `None` with `--output text`), so
"add, then read it back with Describe" loses the value (S296 incident on the CRM M2M client). This tool takes the
value from the add response, merges it into the client's Secrets Manager key in the same step (memory only, never
printed), reads it back and compares SHA-256 hashes. If the write or the check fails twice, it first moves the Secrets
Manager secret back to the version that was AWSCURRENT before the add (a put may have landed even though the read-back
failed), then deletes the secret it just added (the apps keep the old one) and exits 1. When that move is not safe
(no earlier version, a version it did not write is current, or the move fails) it KEEPS the new Cognito secret and
prints the manual steps instead, so the stored value never points at a deleted secret.

Clients (`CLIENTS` in the tool): `crm-m2m`, `partner-web`, `cis-admin`, `breakglass`, `booking-staff`, `crm-staff`,
`academy-web`, each with its secret, key and the ECS service(s) that read it at task start.

```bash
python3 tools/identity/client_secret_rotate.py status                                   # ids + dates, never values
python3 tools/identity/client_secret_rotate.py add --client crm-m2m                     # dry run
python3 tools/identity/client_secret_rotate.py add --client crm-m2m --apply             # prints the new id + restart command
python3 tools/identity/client_secret_rotate.py retire --client crm-m2m --keep <new id> --apply
```

Order per client (two-secret overlap): `add --apply` -> force a new deployment of the printed service(s) and wait
for it -> check sign-in (staff / agency) or an M2M call (CRM jobs that call Booking / CIS) -> `retire --keep <new id>
--apply`. `retire` is refused unless the kept id is the newest secret and the Secrets Manager secret changed after it
was created. `add` is refused while the client already has two secrets. `workforce_bootstrap.py`,
`staff_web_secret.py` and `crm_dev_identity.py` read the stored copy when Describe returns no secret. To avoid a
second MFA prompt from boto3, export the CLI credentials and pass `--profile ''` (root `.kiro/steering` pattern).

Tests: `tools/identity/tests/test_client_secret_rotate.py` (fakes plus a botocore Stubber run against the Cognito
model, no AWS).

## tripplanner_web_secret.py — TripPlanner frontend on ECS (AA-1038, root ADR 0019 d23)

Fills the secret shell `tripplanner/<env>/web` of `modules/environment/tripplanner_web.tf` (values in memory, never
printed): `session_secret` (kept when one of 32+ characters exists, else a new random key), `catalog_revalidate_secret`
(copied from the CIS purge key `aa-cis/<env>/tripplanner-revalidate-hmac`) and `sentry_dsn` (`--sentry-dsn`, else the
stored value, else empty = Sentry off). DRY RUN unless `--apply`; other keys are kept; a re-run with nothing to change
writes nothing.

Order: Terraform apply (creates the shell) -> this tool `--apply` -> the first AA-TripPlanner-Web Deploy Web Dev ->
scale `aa-tripplanner-<env>-web` to 1. After a rotation of the CIS purge key: run it again, then force a new
deployment of the service. `--rotate-session` (AA-1182, key ceremony) replaces the session key, which signs every
traveller out; then force a new deployment.

```bash
python3 tools/identity/tripplanner_web_secret.py                       # dry run: which keys would change
python3 tools/identity/tripplanner_web_secret.py --apply --sentry-dsn "$DSN"
```

Tests: `tools/identity/tests/test_tripplanner_web_secret.py` (fakes, no AWS).
