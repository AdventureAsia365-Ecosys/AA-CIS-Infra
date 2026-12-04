# AA-1061 — clean-up after the bk-076 apply (lane b2c-script-cleanup, S298)

Booking bk-076 (`db/migrations/booking/076_aa1037_retire_b2c.sql`) was applied on Dev on 2026-11-29 (DB Migrate run
46219265876). It dropped `booking.customers`, `customer_identities`, `customer_otps`, `customer_sessions`,
`media_files`, `invoices`, `invoice_items`, `payment_schedule`, `payments`, the views `v_invoice_balance`,
`v_payment_schedule_status`, `v_customer_summary`, `v_ops_inquiry_inbox`, three sequences and
`trip_cases.customer_id`. Done-when of AA-1061: no allowlist entry and no script still names a dropped object; the
isolation probe and the liveness gate are green after the apply.

## Decisions

- **The AA-682 S1..S5 live checks are retired, not adapted.** `db/scripts/aa682_s1..s5_live_check.py` were one-off
  Dev checks (S252) that wrote a synthetic B2C customer, a B2C trip case and the customer invoice / payment rows. Every
  path they test is gone, and the b2b part of S1 needed the B2C case to exist first. Deleted with
  `db/tests/test_aa682_s1_live_check.py` and the README paragraph of S1 (S2..S5 had none). Git history keeps them.
- **The capacity probe loses its `booking_customers` SLI pattern.** It only ever matched statements on the dropped
  table; `booking_trip_cases` stays. The audit copies under the root `docs/audits/` are history and stay as they are.
- **DM-6.5 consent script: the chain reads redacted hand-off rows too (review fix).** Since AA-1046 the four queries
  read only `tripplanner.customers` and the `inquiry.submitted` rows of `booking.inbox_events`; that is the whole
  surviving consent chain. The first pass kept Q3's `redacted_at IS NULL` filter, which would have made the chain
  report `handoffs=0` with every mismatch 0 once the last hand-off passed 90 days: a green DM-6.5 line that checks
  nothing. Booking's DM-6.6 redaction (`backend/app/retention/redact.py`, `CUSTOMER_KEEP`) keeps
  `customer.customer_id`, `consent` and `consent_at`, which is all Q3 joins on and compares, so Q3 now reads every row
  and adds `handoffs_redacted`. Q4 keeps the filter: it matches on the e-mail, which redaction nulls. Checked on a
  local PostgreSQL 16 with one redacted and one unredacted hand-off: `handoffs=2 handoffs_redacted=1`, mismatches 0. `booking.retired_b2c_record` was checked as a source and left out: it holds the customer
  money rows only (invoices, items, schedule, payments), which carry no consent, and the customer master was dropped
  without an archive. The docstring said the master was "still live"; it now describes this chain. The README paragraph described
  the pre-AA-1046 chain (Booking master, `source = 'tripplanner_lead'`) and now describes what the script does. The
  root page `docs/legal/consent-capture-query.md` gets the same script text byte for byte (root PR of this lane).
- **A guard instead of a one-off grep:** `db/tests/test_aa1061_dropped_b2c_objects.py` reads the dropped set from the
  copied bk-076 file (`DROP TABLE|VIEW|SEQUENCE IF EXISTS booking.*`, with a pinned core so an empty parse fails) and
  checks every live file (`db/*.py`, `db/scripts/*.py`, `db/*.yaml`, `.github/workflows/*.yml`,
  `.github/scripts/*`) outside comment lines, the RLS allowlist keys, and the isolation probe cells (consumer grants,
  cross-app reads, owner-only relations).
- **The PII guard planner test's invented table renamed** from `booking.customers` / `v_customer_mail` to
  `booking.lead_contacts` / `v_lead_mail`: it builds its own throw-away database, so it never failed, but it read like
  a live table.

## Changed

- `db/rls_catalogue_rules.py`: nothing. The entry `booking.v_ops_inquiry_inbox:cis_app` already left with PR #1043
  (the comment that names it is part of the CIS byte copy).
- `db/isolation_probe.py`, `db/tests/test_isolation_probe.py`: no cell reads a dropped object (AA-1046 had moved the
  cross-app cells to `booking.trip_cases` and removed the inbox view cell). Only comments that said the drop was
  bk-045 now say bk-076 (also `db/README.md`, `db/owners.yaml`, `db/tests/test_dm65_consent_capture.py`).
- `db/tests/test_run_migration.py` keeps its `booking.customers` strings: they are the trimmed shape of the applied CIS
  244 file and a lint look-alike, never run against a database.

## Tradeoffs

- The guard skips comment lines so history notes can stay; a docstring that names a dropped table as live would pass
  it. Accepted: docstrings are reviewed, and the queries themselves are what fail on Dev.
- `.github/scripts/*` is scanned whole (shell and Python mixed); a `#` comment line is skipped in both.

## Should know

- The isolation probe already ran green twice after the apply (runs 46219641794 and 46221757536). The DB Tour
  Liveness Gate has not run since the apply (nightly 04:43 UTC); the orchestrator dispatches it after merge.
- Not in this repo: CIS `tests/integration/test_aa860_migration_244.py` / `_245.py` / `test_x1_cis_app_privileges.py`
  still probe `booking.customers` for cross-app denial (42P01 on Dev after the drop instead of 42501); listed as a
  follow-up in the lane report.
- The DM-6.5 page's `last_tested` still points at the 2026-10-20 run of the older query. After merge the orchestrator
  runs DB Migrate `mode=run-script script=db/scripts/dm65_consent_capture.py` on `main`, saves the log under the root
  `docs/audits/`, and raises `last_tested` / `tested_evidence` on the root page with that run id.
