-- Migration bk-089: AA-1355 (S307; root ADR 0024 decisions 5, 7c, 7d and 12) — the agency's hold after a price change:
-- a final quote records until when the agency's hold is kept at the new price, and on which terms.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/089_final_quote_hold_kept.sql and Migration Apply applies it on Dev as bk_owner once every
-- job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: a final quote (bk-083, AA-1359) applies the suppliers' confirmed nets to an agency hold at once, up or down. The
-- tech lead's decisions of 05/12/2026 (ADR 0024 decision 7c and 12) keep the agency's hold at the new price for the
-- hold-after-change hours (Pricing > Policy b2b_hold_after_price_change_hours, seeded 48 by bk-087), never longer than
-- the price hold the DMC stated on its contract (bk-087 price_hold_hours), so AA never carries a gap. Releasing the
-- hold stays free. The code PR that follows this file moves the hold's expiry and records, on the final quote row, the
-- time the agency's hold is kept until (shown to the agency in the CRM and to staff on the B2B desk) and the basis it
-- was set on (decision 5: value + source + ref for every decision; staff only).
--
-- What:
--   1. booking.b2b_final_quotes.hold_kept_until timestamptz (nullable): the time the agency's hold at this final price
--      runs until (the hold's expires_at after the final quote). NULL on every row made before the code PR.
--   2. booking.b2b_final_quotes.terms_basis jsonb (nullable, an object when set, at most 4000 bytes): the values the
--      hold was kept on (the agency hold-after-change hours with its source, the DMC price hold with its source and
--      contract, the hours applied and which side limited them). conf:commercial, never shown to an agency.
--   The table stays append-only (role booking: SELECT and INSERT only): both columns are written once, at the INSERT.
--
-- Class: contract (root ADR 0017 d3: ADD COLUMN and a new CHECK on an existing table). Migration-only PR first (MIG-4);
-- the code PR raises readiness to bk-089. The running code names neither column, so nothing changes until the code PR.
-- DM-6.1: no personal data (a time and a basis of ids, hours and codes). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.b2b_final_quotes (nullable ADD COLUMNs, no rewrite; the new CHECK
-- validates a handful of rows). lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ADD COLUMN IF NOT EXISTS, DROP CONSTRAINT IF EXISTS + ADD.
-- Number: bk-089, the next Booking key after bk-088 (the S307 lane first held a later key; renumbered before any copy
-- or apply because the other S307 lanes needed no migration). This file needs only bk-083. If it moves, renumber:
-- file name, this header, the guard, the post-check, the registration, the tests that name it, CONTEXT.md and the code
-- PR's readiness key (git grep '089_' and 'bk-089').
-- Undo (a later bk- file, after the code is reverted): DROP COLUMN terms_basis, DROP COLUMN hold_kept_until (the hold
-- expiries the code moved stay as they are: a later expiry is the hold the agency was told about).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-089: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.b2b_final_quotes') IS NULL THEN
        RAISE EXCEPTION 'bk-089: needs bk-083 (final quotes) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-089' AND description NOT LIKE 'AA-1355:%') THEN
        RAISE EXCEPTION 'bk-089: the key bk-089 is already held by another migration (not AA-1355): renumber one';
    END IF;
END $$;

-- ── 1. The hold kept at the final price ──────────────────────────────────────────────────────────────────────────

ALTER TABLE booking.b2b_final_quotes ADD COLUMN IF NOT EXISTS hold_kept_until timestamptz;
ALTER TABLE booking.b2b_final_quotes ADD COLUMN IF NOT EXISTS terms_basis jsonb;

ALTER TABLE booking.b2b_final_quotes DROP CONSTRAINT IF EXISTS b2b_final_quotes_hold_kept_chk;
ALTER TABLE booking.b2b_final_quotes ADD CONSTRAINT b2b_final_quotes_hold_kept_chk CHECK (
    (hold_kept_until IS NULL OR hold_kept_until > created_at - interval '1 minute')
    AND (terms_basis IS NULL OR (jsonb_typeof(terms_basis) = 'object' AND octet_length(terms_basis::text) <= 4000))
    AND ((terms_basis IS NULL) = (hold_kept_until IS NULL)));

COMMENT ON COLUMN booking.b2b_final_quotes.hold_kept_until IS
    'bk-089 (AA-1355, root ADR 0024 decisions 7c and 12): the time the agency''s hold at this final price runs until (the hold''s expires_at after the final quote): the hold-after-change hours (Pricing > Policy), never longer than the DMC''s stated price hold. Shown to the agency (booking.b2b.v1 FinalQuote.hold_kept_until) and to staff. NULL on rows made before bk-089.';
COMMENT ON COLUMN booking.b2b_final_quotes.terms_basis IS
    'conf:commercial; bk-089 (AA-1355, root ADR 0024 decision 5): the values the hold was kept on: the agency hold-after-change hours (value, source), the DMC price hold (value, source, contract), the hours applied and which side limited them. Staff only.';

-- ── 2. Post-check ────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF (SELECT count(*) FROM information_schema.columns
         WHERE table_schema = 'booking' AND table_name = 'b2b_final_quotes'
           AND column_name IN ('hold_kept_until', 'terms_basis')) <> 2 THEN
        RAISE EXCEPTION 'bk-089: booking.b2b_final_quotes lacks hold_kept_until or terms_basis';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                    WHERE conname = 'b2b_final_quotes_hold_kept_chk'
                      AND conrelid = 'booking.b2b_final_quotes'::regclass) THEN
        RAISE EXCEPTION 'bk-089: b2b_final_quotes_hold_kept_chk is missing';
    END IF;
    IF has_table_privilege('booking', 'booking.b2b_final_quotes', 'UPDATE') THEN
        RAISE EXCEPTION 'bk-089: role booking must not UPDATE booking.b2b_final_quotes (append-only)';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-089', now(), 'AA-1355: b2b_final_quotes.hold_kept_until and terms_basis (the agency hold kept after a price change, ADR 0024 7c/12)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
