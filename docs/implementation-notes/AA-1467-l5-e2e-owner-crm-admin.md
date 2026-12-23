# AA-1467 (S320 lane l5) — the Dev-only E2E owner also holds `crm-platform-admin`, AA-CIS-Infra part

The full record is the S320 section of `docs/implementation-notes/AA-1176-e2e-owner.md` (the E2E owner design lives
there); this file only points to it for the AA-1467 change guard.

## Decisions
- Trigger set A10h-2: `("booking-admin", "cis-admin", "crm-platform-admin")` as the E2E owner's one extra exact set;
  its A10h set stays valid. Dev only (same flag and precondition). Root ADR 0006a A10h-2.
- `crm_dev_identity.py e2e-owner` ensures the three groups; on the existing user it adds only `crm-platform-admin`.

## Changed
- `accounts/aa365/lambda_src/identity_triggers/workforce.py` + tests; `tools/identity/crm_dev_identity.py` + tests;
  `db/tests/test_aa1176_e2e_owner_row.py`; `tools/identity/README.md`.

## Tradeoffs
- The MFA-exempt E2E owner is now also CRM platform admin on Dev (see the AA-1176 note, S320 Tradeoffs).

## Should know
- CIS, AA-Booking and AA-Partner pin the owner's group set exactly; run the tool's `--apply` only after each accepts the
  three-group set, or the E2E owner is refused in all three. Alarm AA-1185 fires once when the group is added.
