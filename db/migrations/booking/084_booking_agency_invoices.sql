-- Migration bk-084: AA-1361 (S304; Jira PR-33 pipeline steps 4, 5 and 7, gap analysis §2.3 slice 5, business owner
-- decision D4c of 04/12/2026: the deposit deadline follows the DMC and AA applies it again to the agency) — per-booking
-- agency invoices: the deposit invoice is issued when AA confirms a booking and the balance invoice before the balance
-- date, instead of waiting for the monthly settlement draft; their terms come from the supplier side.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/084_booking_agency_invoices.sql and Migration Apply applies it on Dev as bk_owner once every
-- job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: AA bills the agency through one settlement draft per month that a person issues, due 14 days after issue, so
-- there is no deposit invoice at confirmation and the balance of a late booking can fall due after departure (PR-33
-- steps 4, 5, 7). Decision D4c: the deposit % and its due date (days after the confirmation) and the balance due date
-- (days before departure) are those of the supplier contracts that price the booking's lines
-- (booking.supplier_contract_terms, bk-060; the strictest when several suppliers: highest deposit %, earliest dates),
-- applied again to the agency; without supplier terms the AA default stays: the deposit % and balance days of the
-- agency's terms, the deposit due 3 business days after the confirmation (the policy value below). Overdue invoices are
-- reminded, never cancelled automatically. Each booking now gets its own settlement invoices (AAT- numbers, one line
-- each), so one agency can hold several settlement invoices in a month.
--
-- What:
--   1. booking.agency_invoice.source_hold_id: the booking (B2B hold) a per-booking invoice bills; NULL on the monthly
--      drafts (software fee, and the settlement draft that keeps cancellation and departure fees). Only a settlement
--      invoice names a hold (agency_invoice_hold_chk). Index agency_invoice_hold_idx.
--   2. The "one live invoice per agency, kind, period and currency" rule (bk-041 agency_invoice_period_uq) now holds
--      for the monthly invoices only: replaced by agency_invoice_month_uq (same columns, WHERE source_hold_id IS NULL).
--      Per-booking invoices are kept apart by their idempotency key (booking:<hold>:<role>, bk-041
--      agency_invoice_idempotency_uq) and their lines by agency_invoice_line_hold_uq (one live line per hold and role).
--   3. booking.agency_invoice.terms_basis (jsonb object, per-booking invoices only, agency_invoice_terms_chk): the terms
--      the job used and which supplier contract set each of them (deposit %, deposit due, balance due) or the AA
--      default, so staff see "DMC terms: <supplier>" or "AA default" on the invoice. Commercial (supplier names and
--      their terms): staff only, never in the agency contract.
--   4. One pricing policy parameter, version 1 approved (Pricing > Policy, section agency_billing, finance group):
--      agency_deposit_due_business_days = 3 (business days, Mon-Fri, ops time zone, after the confirmation): the AA
--      default deposit due when no supplier contract of the booking sets a deposit.
--
-- Class: contract (root ADR 0017 d3: ADD COLUMNs + CHECKs on booking.agency_invoice, an index replaced, config rows into
-- booking.pricing_policy). Migration-only PR first (MIG-4); the code PR raises readiness to bk-084. The running code
-- never writes source_hold_id (NULL: every invoice stays a monthly one), so the new index holds exactly what the old one
-- held, and app.pricing.policy_values ignores a key the code does not know: nothing changes until the code PR.
-- DM-6.1: no personal data (a hold id, supplier terms tagged conf:commercial, a policy value). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.agency_invoice (two nullable ADD COLUMNs, no rewrite; the CHECKs
-- validate a few dozen rows) and SHARE ROW EXCLUSIVE on booking.b2b_holds for the FK; the unique index is built before the old
-- one is dropped, so the rule never lapses. lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ADD COLUMN IF NOT EXISTS, DROP CONSTRAINT IF EXISTS + ADD,
-- CREATE INDEX IF NOT EXISTS, DROP INDEX IF EXISTS (bk-041 re-creates agency_invoice_period_uq on a replay; this file
-- drops it again), ON CONFLICT DO NOTHING.
-- Number: owner main max + 1 after the parallel lane's bk-083 (S304 coordinator: this lane bk-084). If it moves,
-- renumber: file name, this header, the guard, the ids (…b84…), the post-check, the registration, the tests that name it
-- and CONTEXT.md (git grep '084_' and 'bk-084').
-- Undo (a later bk- file, after the code is reverted and no per-booking invoice is live): CREATE the bk-041
-- agency_invoice_period_uq again, DROP INDEX agency_invoice_month_uq and agency_invoice_hold_idx, DROP CONSTRAINT
-- agency_invoice_terms_chk and agency_invoice_hold_chk, DROP COLUMN terms_basis and source_hold_id; DELETE the
-- seed:bk-084 policy events and version.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-084: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.agency_invoice') IS NULL OR to_regclass('booking.pricing_policy') IS NULL THEN
        RAISE EXCEPTION 'bk-084: needs bk-041 (agency invoices) and bk-050 (pricing policy) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-084' AND description NOT LIKE 'AA-1361:%') THEN
        RAISE EXCEPTION 'bk-084: the key bk-084 is already held by another migration (not AA-1361): renumber one';
    END IF;
END $$;

-- ── 1. The booking a per-booking invoice bills ───────────────────────────────────────────────────────────────────

ALTER TABLE booking.agency_invoice ADD COLUMN IF NOT EXISTS source_hold_id uuid REFERENCES booking.b2b_holds (id);

ALTER TABLE booking.agency_invoice DROP CONSTRAINT IF EXISTS agency_invoice_hold_chk;
ALTER TABLE booking.agency_invoice ADD CONSTRAINT agency_invoice_hold_chk
    CHECK (source_hold_id IS NULL OR invoice_kind = 'settlement');

CREATE INDEX IF NOT EXISTS agency_invoice_hold_idx ON booking.agency_invoice (source_hold_id)
    WHERE source_hold_id IS NOT NULL;

COMMENT ON COLUMN booking.agency_invoice.source_hold_id IS
    'bk-084 (AA-1361): the B2B hold (booking) a per-booking settlement invoice bills (its deposit, balance or full '
    'line); NULL on the monthly invoices (software fee; the settlement draft of cancellation and departure fees).';

-- ── 2. The terms a per-booking invoice was computed with, and who set them ─────────────────────────────────────────

ALTER TABLE booking.agency_invoice ADD COLUMN IF NOT EXISTS terms_basis jsonb;

ALTER TABLE booking.agency_invoice DROP CONSTRAINT IF EXISTS agency_invoice_terms_chk;
ALTER TABLE booking.agency_invoice ADD CONSTRAINT agency_invoice_terms_chk
    CHECK (terms_basis IS NULL OR (source_hold_id IS NOT NULL AND jsonb_typeof(terms_basis) = 'object'));

COMMENT ON COLUMN booking.agency_invoice.terms_basis IS
    'conf:commercial; bk-084 (AA-1361, decision D4c): the payment terms a per-booking invoice was computed with '
    '(deposit %, deposit due day, balance days before departure) and the supplier contract that set each one '
    '(supplier name, contract title) or null for the AA default; staff only, never sent to the agency.';

-- ── 3. One live invoice per period: the monthly invoices only ────────────────────────────────────────────────────

CREATE UNIQUE INDEX IF NOT EXISTS agency_invoice_month_uq
    ON booking.agency_invoice (party_tenant_id, invoice_kind, period_start, currency)
    WHERE status <> 'void' AND source_hold_id IS NULL;
DROP INDEX IF EXISTS booking.agency_invoice_period_uq;

COMMENT ON COLUMN booking.agency_invoice.idempotency_key IS
    'The monthly draft job key <kind>:<tenant>:<period start>:<currency> (one live invoice per period, '
    'agency_invoice_month_uq), the per-booking key booking:<hold>:<role> (bk-084), or a staff key.';

-- ── 4. The policy parameter, version 1 ───────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b8400010', 'agency_deposit_due_business_days', 1, '3'::jsonb, 'business days',
     DATE '2026-01-01',
     'PR-33 decision D4c: without supplier deposit terms the agency deposit is due 3 business days after AA confirms.',
     'seed:bk-084')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-084' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S304 (PR-33 business owner decision D4c of 2026-12-04: AA default when no supplier terms)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-084' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 5. Post-check ────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(*) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.version_no = 1 AND p.param_key IN ('agency_deposit_due_business_days');
    IF n <> 1 THEN
        RAISE EXCEPTION 'bk-084: % approved version 1 of agency_deposit_due_business_days (1 expected)', n
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
    IF to_regclass('booking.agency_invoice_period_uq') IS NOT NULL
       OR to_regclass('booking.agency_invoice_month_uq') IS NULL THEN
        RAISE EXCEPTION 'bk-084: the monthly unique index was not replaced';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                    WHERE conrelid = 'booking.agency_invoice'::regclass AND conname = 'agency_invoice_terms_chk') THEN
        RAISE EXCEPTION 'bk-084: agency_invoice.terms_basis has no CHECK';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-084', now(), 'AA-1361: agency_invoice.source_hold_id + terms_basis (per-booking deposit / balance invoices on supplier terms), one live invoice per period for monthly invoices only, agency_deposit_due_business_days')
ON CONFLICT (version) DO NOTHING;

COMMIT;
