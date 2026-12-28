# AA-1110 — the Dev-only E2E business owner in the WORKFORCE trigger (A10j)

The Infra half of root ADR 0006a A10j (S326): a permanent test account for the business owner's add / lock right.

## Decisions

- One more entry of `workforce.E2E_DEV_ONLY_TEST_STAFF`: `e2e-business-owner@e2e-mail.lumiguides.it.com`, exactly
  `cis-admin`, behind `E2E_DEV_ONLY_STAFF_ENABLED` (dev only). Any other group set denies the token. No extra set.
- It shares `cis-admin` with A10b `e2e-cis-admin@` on purpose. The trigger and CIS key on the address, and each has its
  own write allow-list in CIS.
- Its codes go to `inbound-admin/` (rule `e2e-cognito-admin`, MFA admin only): it is an administrator sign-in.
- **Held by its own switch, off by default** (review finding): `E2E_BUSINESS_OWNER_ENABLED`, from
  `var.identity_e2e_business_owner_enabled`. A `cis-admin` token reaches AA-Partner `/crm/ops/v1` without CIS, and the
  CRM caps the E2E identities by exact address. Until it knows this one, the studio invitation route would let the
  account send a real mail to any address. While the switch is off the trigger refuses both the user and the token.
- No Cognito tool command: the E2E owner adds the account on the CIS Staff page (AdminCreateUser, no password).

## Changed

- `accounts/aa365/lambda_src/identity_triggers/workforce.py`, `accounts/aa365/e2e_mailbox.tf`, `identity.tf`,
  `identity_variables.tf`, their tests, `CONTEXT.md`.
- `tools/identity/e2e_identity_fence.py` (+ test, README): the pilot-day fence lists and disables it as A10j.

## Tradeoffs

- One switch more than A10i, and a second small Terraform change to turn it on. In return this PR is safe to apply
  before the AA-Partner change exists.

## Should know

- Order: the CIS migration and the CIS code on Dev, this apply, the AA-Partner change on Dev, then a PR that sets
  `identity_e2e_business_owner_enabled = true` and its apply, then the row on the Staff page. This apply touches the two
  WORKFORCE trigger Lambdas and one SES receipt rule.
- The admin-group alarm may fire once when the account joins `cis-admin`.
