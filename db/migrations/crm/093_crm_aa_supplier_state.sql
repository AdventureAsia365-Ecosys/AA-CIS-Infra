-- Migration crm-093: AA-1357 (Jira PR-33 pipeline steps 1 to 3) — an AA line remembers what AA's suppliers answered
-- before the agency quotes it, so the agency line reads "Waiting for supplier, due <time>" while AA waits.
--
-- Owner: AA-Partner (api/migrations/093_crm_aa_supplier_state.sql). AA-CIS-Infra db/migrations/crm/ holds the byte
-- copy Migration Apply runs. Key crm-093 (owner main max crm-092 + 1); if the numbers move, renumber: file name, this
-- header, Guard 0 and the registration below, and the tests that name it (git grep '093_' and 'crm-093').
--
-- Why. Since Booking bk-081 (AA-1357), a quote the CRM asks with request_suppliers: true makes Booking send one
-- request per supplier (hotel, transport, guide) and wait for its answer (contract booking.b2b.v1 1.15). The quote
-- answer carries each line's supplier_request {state, due_at}; every later change arrives as a line.supplier_status
-- event. The CRM stores both on the AA line.
--
-- What:
--   1. crm.booking_line gains two nullable columns, AA lines only:
--        aa_supplier_state  text: waiting | confirmed | price_changed | declined | not_requested (NULL = no supplier
--                           was asked: an allotment, a fixed departure, or a line quoted before bk-081);
--        aa_supplier_due_at timestamptz: when the supplier must answer (waiting only).
--   2. CHECK booking_line_aa_supplier_chk: both NULL on an agency line, the state from the list, the due time only
--      with waiting. A new constraint, not a change to booking_line_aa_chk (crm-017), so a rollback drops it alone.
--   3. Register crm-093.
--   No backfill: every existing line keeps NULL ("no supplier asked"); the next quote or event fills it.
--
-- Behaviour on apply: none for running code. The columns are NULL everywhere; nothing writes or reads them until the
-- code PR, which raises readiness to crm-093. crm-014 guard_booking_line already lets only a job: / platform: actor
-- change an AA line, so a member cannot set these columns; the table grants of crm_app cover the new columns.
--
-- Class: contract (ALTER TABLE of an existing table and a new CHECK; no '-- migrate:' directive). MIG-4: a
-- migration-only PR, applied on Dev by Infra Migration Apply once every job table is idle (root ADR 0017a), then the
-- code PR. No new table (no DM-7.1 row), no personal data (a code and a time per line), no crm.erase_subject change:
-- the columns live on the booking line, erased with it.
--
-- Rollback (a new forward migration, after the code PR is reverted; the old code never reads the columns, so they can
-- also simply stay): ALTER TABLE crm.booking_line DROP CONSTRAINT booking_line_aa_supplier_chk, DROP COLUMN
-- aa_supplier_state, DROP COLUMN aa_supplier_due_at (destructive file).
--
-- Runs as crm_owner (the owner of crm.booking_line), one BEGIN … COMMIT block, no role DDL. Re-runnable (ADD COLUMN IF
-- NOT EXISTS, DROP CONSTRAINT IF EXISTS before ADD).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, after crm-092 ────────────────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-093: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-092') THEN
        RAISE EXCEPTION 'crm-093: crm-092 lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-093' AND description NOT LIKE 'AA-1357 AA supplier state:%') THEN
        RAISE EXCEPTION 'crm-093: the key crm-093 is already held by another migration (not AA-1357): renumber one';
    END IF;
END $$;

-- ── 1. The supplier state of an AA line ──────────────────────────────────────────────────────────
ALTER TABLE crm.booking_line
    ADD COLUMN IF NOT EXISTS aa_supplier_state  TEXT,
    ADD COLUMN IF NOT EXISTS aa_supplier_due_at timestamptz;
COMMENT ON COLUMN crm.booking_line.aa_supplier_state IS
    'AA-1357 (crm-093): AA lines only, what AA''s suppliers answered before the agency quotes (contract booking.b2b.v1 '
    '1.15, from the quote answer and line.supplier_status): waiting, confirmed, price_changed, declined, not_requested; '
    'NULL = no supplier was asked.';
COMMENT ON COLUMN crm.booking_line.aa_supplier_due_at IS
    'AA-1357 (crm-093): when the supplier must answer (aa_supplier_state waiting only); the agency line shows it.';

-- ── 2. AA lines only, known states, a due time only while waiting ────────────────────────────────
ALTER TABLE crm.booking_line DROP CONSTRAINT IF EXISTS booking_line_aa_supplier_chk;
ALTER TABLE crm.booking_line ADD CONSTRAINT booking_line_aa_supplier_chk CHECK (
    (supplier_kind = 'aa' OR (aa_supplier_state IS NULL AND aa_supplier_due_at IS NULL))
    AND (aa_supplier_state IS NULL
         OR aa_supplier_state IN ('waiting', 'confirmed', 'price_changed', 'declined', 'not_requested'))
    AND (aa_supplier_due_at IS NULL OR aa_supplier_state IS NOT DISTINCT FROM 'waiting')
);

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF (SELECT count(*) FROM information_schema.columns
         WHERE table_schema = 'crm' AND table_name = 'booking_line'
           AND column_name IN ('aa_supplier_state', 'aa_supplier_due_at')) <> 2 THEN
        RAISE EXCEPTION 'crm-093: crm.booking_line.aa_supplier_state / aa_supplier_due_at missing';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conname = 'booking_line_aa_supplier_chk' AND conrelid = 'crm.booking_line'::regclass) THEN
        RAISE EXCEPTION 'crm-093: the CHECK booking_line_aa_supplier_chk is missing';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-093', now(), 'AA-1357 AA supplier state: crm.booking_line.aa_supplier_state + aa_supplier_due_at (what AA''s suppliers answered before the agency quotes; "Waiting for supplier, due <time>") + CHECK booking_line_aa_supplier_chk')
ON CONFLICT (version) DO NOTHING;

COMMIT;
