# AA-1110 — the Dev-only E2E business owner in the WORKFORCE trigger (A10j)

The Infra half of root ADR 0006a A10j (S326): a permanent test account for the business owner's add / lock right.

## Decisions

- One more entry of `workforce.E2E_DEV_ONLY_TEST_STAFF`: `e2e-business-owner@e2e-mail.lumiguides.it.com`, exactly
  `cis-admin`, behind `E2E_DEV_ONLY_STAFF_ENABLED` (dev only). Any other group set denies the token. No extra set.
- It shares `cis-admin` with A10b `e2e-cis-admin@` on purpose. The trigger and CIS key on the address, and each has its
  own write allow-list in CIS.
- Its codes go to `inbound-admin/` (rule `e2e-cognito-admin`, MFA admin only): it is an administrator sign-in.
- No Cognito tool command: the E2E owner adds the account on the CIS Staff page (AdminCreateUser, no password).

## Changed

- `accounts/aa365/lambda_src/identity_triggers/workforce.py`, `accounts/aa365/e2e_mailbox.tf`, their tests, `CONTEXT.md`.
- `tools/identity/e2e_identity_fence.py` (+ test, README): the pilot-day fence lists and disables it as A10j.

## Tradeoffs

- None new: the same pattern as A10i.

## Should know

- Apply after the CIS migration and the CIS code are on Dev, then add the row on the Staff page. The apply touches the two
  WORKFORCE trigger Lambdas and one SES receipt rule.
- The admin-group alarm may fire once when the account joins `cis-admin`.
