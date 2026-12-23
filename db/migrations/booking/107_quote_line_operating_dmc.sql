-- Migration bk-107: AA-1466 (S320) — a sale cannot change under a hold: the quote line keeps the operating DMC of the
-- price the agency picked.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to db/migrations/booking/ and
-- Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR 0017a). Never run it from a
-- laptop.
--
-- Why: the S318 system audit (BK-06) found that the operating DMC of a tour sold at a hand price is read again from
-- booking.trip_plans when staff ask its supplier and when they generate its supplier booking, so a DMC change (or an
-- undo of one) while an agency holds the tour changed the sale. With several DMCs per tour (AA-1447), the DMC of the
-- price option the agency picked must also stay with the line.
--
-- What:
--   1. booking.b2b_quote_lines.operating_supplier_id (uuid, NULL, FK booking.suppliers): on a trip_plan line, the DMC
--      that operates the sale as quoted: the DMC of the price option the line was priced by (a DMC package), else the
--      tour's operating DMC (booking.trip_plans.supplier_id) at the quote. NULL on a hotel_room or service line, on a
--      tour with no operating DMC and on every line quoted before this migration (readers fall back to the tour's
--      operating DMC then). Quote lines are append-only (role booking: INSERT, SELECT), so the value never changes.
--   2. A partial index on it (the FK's index, and the staff read "which live sales does this DMC operate").
--   3. Register bk-107.
--
-- Class: contract (root ADR 0017 d3: ALTER TABLE on an existing table). MIG-4: shipped alone in a migration-only PR,
-- applied on Dev, then the AA-1466 code PR raises readiness to it. The running code names its quote line columns, so
-- it neither reads nor writes the new one; a NULL reads as "quoted before bk-107".
-- DM-6.1: no personal data (a supplier id). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.b2b_quote_lines (ADD COLUMN without a default is catalog only in
-- PostgreSQL 15; the FK validates against NULLs only); SHARE ROW EXCLUSIVE on booking.suppliers for the FK;
-- lock_timeout 5s. The index is built on about a thousand rows (no CONCURRENTLY inside the transaction).
-- Re-runnable (the Integration Tests replay every file): IF NOT EXISTS, DROP CONSTRAINT IF EXISTS + ADD,
-- ON CONFLICT DO NOTHING.
-- Undo (a later bk- file, after the code is reverted): ALTER TABLE booking.b2b_quote_lines DROP COLUMN
-- operating_supplier_id, DELETE the bk-107 row of shared.schema_versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-107: expected to run as bk_owner (live owner of schema booking), running as %',
            current_user;
    END IF;
    IF to_regclass('booking.b2b_quote_lines') IS NULL OR to_regclass('booking.suppliers') IS NULL THEN
        RAISE EXCEPTION 'bk-107: needs bk-008 and bk-019 first';
    END IF;
END $$;

-- ── 1. The operating DMC of the line as quoted ──────────────────────────────────────────────────────────────────

ALTER TABLE booking.b2b_quote_lines ADD COLUMN IF NOT EXISTS operating_supplier_id UUID;
ALTER TABLE booking.b2b_quote_lines DROP CONSTRAINT IF EXISTS b2b_quote_lines_operating_supplier_fk;
ALTER TABLE booking.b2b_quote_lines
    ADD CONSTRAINT b2b_quote_lines_operating_supplier_fk
    FOREIGN KEY (operating_supplier_id) REFERENCES booking.suppliers (id);
ALTER TABLE booking.b2b_quote_lines DROP CONSTRAINT IF EXISTS b2b_quote_lines_operating_supplier_chk;
ALTER TABLE booking.b2b_quote_lines
    ADD CONSTRAINT b2b_quote_lines_operating_supplier_chk
    CHECK (operating_supplier_id IS NULL OR component_kind = 'trip_plan');
COMMENT ON COLUMN booking.b2b_quote_lines.operating_supplier_id IS
    'conf:commercial; bk-107 (AA-1466): on a trip_plan line, the DMC that operates the sale as quoted (the DMC of the '
    'price option the line was priced by, else booking.trip_plans.supplier_id at the quote). NULL: no DMC, not a '
    'tour line, or quoted before bk-107 (readers fall back to the tour''s operating DMC). Never shown to an agency.';

-- ── 2. Index ────────────────────────────────────────────────────────────────────────────────────────────────────

CREATE INDEX IF NOT EXISTS b2b_quote_lines_operating_supplier_idx
    ON booking.b2b_quote_lines (operating_supplier_id) WHERE operating_supplier_id IS NOT NULL;

-- ── 3. Post-check ───────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'booking'
                   AND table_name = 'b2b_quote_lines' AND column_name = 'operating_supplier_id') THEN
        RAISE EXCEPTION 'bk-107: booking.b2b_quote_lines.operating_supplier_id was not added';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-107', now(), 'AA-1466: b2b_quote_lines.operating_supplier_id (the DMC of the sale as quoted)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
