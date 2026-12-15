-- Migration bk-098: AA-1416 (tech lead S312, final) — an agency cancel cancels every DMC booking of the case and
-- passes the DMCs' fees on to the agency; AA never absorbs a supplier fee by design.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/098_supplier_cancel_requests.sql and Migration Apply applies it on Dev as bk_owner once every
-- job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: when an agency cancelled a confirmed booking, Booking kept the agency's tier fee, computed the DMCs' fees from
-- their contract tiers and recorded the difference as AA's loss (bk-097 watch row). The tech lead rejects that design:
-- each DMC booking of the case is cancelled at the DMC too (the DMC is told by the cancel e-mail of its supplier
-- request, else by the desk), the DMC's confirmation and fee are recorded per line, and whatever the DMC charges under
-- its contract is charged on to the agency. A gap that can remain (a DMC fee above what the agency's terms can charge)
-- is a contract mismatch to fix the terms, never an accepted AA cost (AA-Booking ADR 0003, Proposed).
--
-- What:
--   1. booking.supplier_cancel_requests (new): one row per DMC exposure of an agency cancellation (a supplier booking
--      the DMC was asked for or confirmed, or a confirmed supplier request with no supplier booking yet): how the DMC
--      was told (its supplier request's cancel e-mail, or the desk), the fee its contract tiers charge on the cancel
--      day (basis, amount, currency), the share charged on to the agency (in the agency's currency), and the DMC's
--      confirmation (its fee, who recorded it, when). No personal data (ids, codes, amounts, times).
--   2. A Pricing > Policy parameter, section payments, approved by the finance group:
--        b2b_cancel_fee_rule  "max_policy_or_supplier"  how the agency's cancellation fee covers the DMCs' fees:
--                             max_policy_or_supplier = the agency's own tier fee or the DMCs' fees passed through,
--                             whichever is higher (default); supplier_plus_policy = the DMCs' fees passed through
--                             plus the agency's tier fee as AA's own fee. The business owner picks later (owner
--                             agenda item in ADR 0003); either way the fee never leaves AA below zero on the case.
--      A version 1 made by the migration ('seed:bk-098'), submitted and approved by another actor.
--   3. Register bk-098.
--
-- Class: contract (root ADR 0017 d3): config rows in an existing table, and a new table in the same file. MIG-4:
-- shipped alone in a migration-only PR, applied on Dev by Infra Migration Apply once every job table is idle (root
-- ADR 0017a), then the AA-1416 code PR raises readiness to bk-098. Before the code PR: the running code never reads
-- the new table or parameter (app.pricing.policy_values ignores a key the code does not know).
-- DM-6.1: no personal data; the fee columns are conf:commercial. DM-7.1: the table has its retention row in the root
-- data standards (kept with its agency cancellation).
-- Locks: none on a live table beyond the policy INSERTs (a new table); lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): IF NOT EXISTS, DROP ... IF EXISTS + ADD, ON CONFLICT DO
-- NOTHING, repeatable grants.
-- Number: bk-098 (bk-097 is the last on main). If it moves, renumber: file name, this header, the guard, the policy
-- id (...b980000...), the registration, app/db.py and the tests that name it (git grep '098_' and 'bk-098').
-- Rollback (DB Migrate run-script as bk_owner, after the code is reverted): DROP TABLE
-- booking.supplier_cancel_requests; DELETE the seed:bk-098 policy events and version; DELETE the bk-098 row of
-- shared.schema_versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-098: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.b2b_cancellations') IS NULL OR to_regclass('booking.supplier_requests') IS NULL
       OR to_regclass('booking.pricing_policy') IS NULL THEN
        RAISE EXCEPTION 'bk-098: needs bk-021 (cancellations), bk-081 (supplier requests) and the pricing policy first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-098' AND description NOT LIKE 'AA-1416:%') THEN
        RAISE EXCEPTION 'bk-098: the key bk-098 is already held by another migration (not AA-1416): renumber one';
    END IF;
END $$;

-- ── 1. The DMC cancel requests ───────────────────────────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS booking.supplier_cancel_requests (
    id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    cancellation_id       UUID NOT NULL REFERENCES booking.b2b_cancellations (id),
    trip_case_id          UUID NOT NULL REFERENCES booking.trip_cases (id),
    supplier_id           UUID NOT NULL REFERENCES booking.suppliers (id),
    source                TEXT NOT NULL,
    supplier_booking_id   UUID REFERENCES booking.supplier_bookings (id),
    supplier_request_id   UUID REFERENCES booking.supplier_requests (id),
    ref                   TEXT NOT NULL,
    told_via              TEXT NOT NULL,
    fee_basis             TEXT NOT NULL,
    contract_fee          NUMERIC(16, 2),
    contract_fee_currency CHAR(3),
    passed_on             NUMERIC(14, 2) NOT NULL DEFAULT 0,
    status                TEXT NOT NULL DEFAULT 'asked',
    dmc_fee               NUMERIC(16, 2),
    dmc_fee_currency      CHAR(3),
    confirmed_at          TIMESTAMPTZ,
    confirmed_by          TEXT,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT supplier_cancel_requests_source_chk CHECK (
        source IN ('supplier_booking', 'supplier_request')
        AND (source = 'supplier_booking') = (supplier_booking_id IS NOT NULL)
        AND (source = 'supplier_request') = (supplier_request_id IS NOT NULL)),
    CONSTRAINT supplier_cancel_requests_ref_chk CHECK (length(ref) BETWEEN 1 AND 40),
    CONSTRAINT supplier_cancel_requests_told_chk CHECK (told_via IN ('request_mail', 'staff')),
    CONSTRAINT supplier_cancel_requests_basis_chk CHECK (
        fee_basis IN ('contract_tiers', 'not_confirmed', 'no_net', 'no_tiers', 'no_rate')),
    CONSTRAINT supplier_cancel_requests_fee_chk CHECK (
        (contract_fee IS NULL) = (contract_fee_currency IS NULL)
        AND (contract_fee IS NULL OR contract_fee >= 0)
        AND (contract_fee_currency IS NULL OR contract_fee_currency ~ '^[A-Z]{3}$')
        AND passed_on >= 0),
    CONSTRAINT supplier_cancel_requests_status_chk CHECK (
        status IN ('asked', 'confirmed')
        AND (status = 'confirmed') = (confirmed_at IS NOT NULL)
        AND (status = 'confirmed') = (confirmed_by IS NOT NULL)
        AND (status = 'confirmed') = (dmc_fee IS NOT NULL)
        AND (dmc_fee IS NULL) = (dmc_fee_currency IS NULL)
        AND (dmc_fee IS NULL OR dmc_fee >= 0)
        AND (dmc_fee_currency IS NULL OR dmc_fee_currency ~ '^[A-Z]{3}$')
        AND (confirmed_by IS NULL OR length(confirmed_by) BETWEEN 1 AND 128))
);

CREATE UNIQUE INDEX IF NOT EXISTS supplier_cancel_requests_booking_uq ON booking.supplier_cancel_requests
    (cancellation_id, supplier_booking_id) WHERE supplier_booking_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS supplier_cancel_requests_request_uq ON booking.supplier_cancel_requests
    (cancellation_id, supplier_request_id) WHERE supplier_request_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS supplier_cancel_requests_case_idx ON booking.supplier_cancel_requests (trip_case_id);
CREATE INDEX IF NOT EXISTS supplier_cancel_requests_supplier_idx ON booking.supplier_cancel_requests (supplier_id);
CREATE INDEX IF NOT EXISTS supplier_cancel_requests_booking_idx ON booking.supplier_cancel_requests
    (supplier_booking_id) WHERE supplier_booking_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS supplier_cancel_requests_request_idx ON booking.supplier_cancel_requests
    (supplier_request_id) WHERE supplier_request_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS supplier_cancel_requests_asked_idx ON booking.supplier_cancel_requests (created_at)
    WHERE status = 'asked';

COMMENT ON TABLE booking.supplier_cancel_requests IS
    'bk-098 (AA-1416): one row per DMC exposure of an agency cancellation: how the DMC was told (its supplier request''s cancel e-mail, or the desk), the fee its contract tiers charge, the share charged on to the agency, and the DMC''s confirmation with its fee. Kept with its agency cancellation. No personal data.';
COMMENT ON COLUMN booking.supplier_cancel_requests.contract_fee IS
    'conf:commercial; bk-098 (AA-1416): the DMC''s fee by the cancellation tiers of its contract in force on the service date, on the cancel day (null: not computable, fee_basis says why).';
COMMENT ON COLUMN booking.supplier_cancel_requests.passed_on IS
    'conf:commercial; bk-098 (AA-1416): the part of this DMC''s fee charged on to the agency, in the agency cancellation''s currency (rounded up to the currency unit).';
COMMENT ON COLUMN booking.supplier_cancel_requests.dmc_fee IS
    'conf:commercial; bk-098 (AA-1416): the fee the DMC confirmed for the cancel (0 = none), recorded by the desk.';

-- ── 2. The fee rule, version 1 ───────────────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b9800000', 'b2b_cancel_fee_rule', 1, '"max_policy_or_supplier"'::jsonb, NULL,
     DATE '2026-01-01',
     'Tech lead S312 (AA-1416): the agency cancellation fee covers the DMC fees; the higher of the agency tier fee and the DMC fees passed through until the business owner picks a rule.',
     'seed:bk-098')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-098' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S312 (agency cancel passes the DMC fees on: seeded default, editable on Pricing > Policy)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-098' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── Grants (per object) ──────────────────────────────────────────────────────────────────────────────────────────

REVOKE ALL ON booking.supplier_cancel_requests FROM booking;
GRANT SELECT, INSERT ON booking.supplier_cancel_requests TO booking;
GRANT UPDATE (status, dmc_fee, dmc_fee_currency, confirmed_at, confirmed_by)
    ON booking.supplier_cancel_requests TO booking;

-- ── Self-check ───────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM booking.pricing_policy p
                   JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
                   WHERE p.version_no = 1 AND p.param_key = 'b2b_cancel_fee_rule') THEN
        RAISE EXCEPTION 'bk-098: b2b_cancel_fee_rule has no approved version 1'
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
    IF NOT has_column_privilege('booking', 'booking.supplier_cancel_requests', 'dmc_fee', 'UPDATE')
       OR has_column_privilege('booking', 'booking.supplier_cancel_requests', 'passed_on', 'UPDATE')
       OR has_column_privilege('booking', 'booking.supplier_cancel_requests', 'contract_fee', 'UPDATE') THEN
        RAISE EXCEPTION 'bk-098: role booking updates only the DMC confirmation columns of supplier_cancel_requests';
    END IF;
    IF has_table_privilege('booking', 'booking.supplier_cancel_requests', 'DELETE') THEN
        RAISE EXCEPTION 'bk-098: role booking never deletes a DMC cancel request';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-098', now(), 'AA-1416: supplier_cancel_requests (one row per DMC of an agency cancellation: how it was told, its contract fee, the share passed on to the agency, its confirmed fee) and the parameter b2b_cancel_fee_rule')
ON CONFLICT (version) DO NOTHING;

COMMIT;
