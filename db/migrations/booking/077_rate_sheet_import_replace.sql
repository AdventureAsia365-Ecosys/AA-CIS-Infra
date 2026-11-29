-- Migration bk-077: AA-1187 (supplier pack, review fix) — the import record of a draft contract is replaced when a
-- supplier pack imported again replaces that draft's rates.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/077_rate_sheet_import_replace.sql and Migration Apply applies it on Dev as bk_owner once every
-- job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: booking.rate_sheet_imports (bk-069) holds one row per draft contract an import made: the file hash and name,
-- the row count, the business checks and the diff against the previous contract at import time. The publisher's
-- review shows that row and reviews the draft against its previous_contract_id. The supplier pack (AA-1187) re-imports
-- into an existing draft of the same Title and Valid from: it deletes the draft's rates and creates the file's. With
-- the row append-only (role booking: SELECT, INSERT), the draft kept the FIRST import's record, so the second person
-- saw the wrong file, row count, checks and previous contract after a re-import.
--
-- What: role booking may UPDATE booking.rate_sheet_imports (the pack's upsert on supplier_contract_id rewrites the
-- row of a draft it replaces). Still no DELETE: a row leaves only with its contract (ON DELETE CASCADE). The rates of a
-- published contract are fixed (bk-069 guards), and the pack refuses a published or expired contract, so the record of
-- a published contract does not change in practice; the code is the only writer (no route edits the row).
--
-- Class: contract (root ADR 0017 d3: a privilege on an existing table). Migration-only PR first (MIG-4), then the code
-- PR raises readiness to bk-077. The running code before the code PR never updates the table, so nothing changes here.
-- DM-6.1: no personal data (supply data; imported_by is a staff key, as before). DM-7.1: no new table.
-- Locks: GRANT and COMMENT take a short lock on the table; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): GRANT and COMMENT are idempotent.
-- Number: owner main max + 1 after the reserved bk-076. If it moves, renumber: file name, this header, the checks, the
-- registration and the tests that name it (git grep '077_' and 'bk-077').
-- Undo (a later bk- file, after the code is reverted): REVOKE UPDATE ON booking.rate_sheet_imports FROM booking.

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('booking.rate_sheet_imports') IS NULL THEN
        RAISE EXCEPTION 'bk-077: needs booking.rate_sheet_imports (bk-069) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-077' AND description NOT LIKE 'AA-1187 %') THEN
        RAISE EXCEPTION 'bk-077: the key bk-077 is already held by another migration (not AA-1187): renumber one';
    END IF;
END $$;

GRANT UPDATE ON booking.rate_sheet_imports TO booking;

COMMENT ON TABLE booking.rate_sheet_imports IS
    'bk-069 (AA-1153, T10): one row per rate-sheet import that made a draft supplier contract: file hash and name, rows, the business checks and the diff against the supplier''s previous contract at import time. bk-077 (AA-1187): a supplier pack imported again into the same draft replaces the row (the record of the rates the draft holds); never deleted (it leaves with its contract).';

-- Post-check: role booking may update the record, never delete it.
DO $$
BEGIN
    IF NOT has_table_privilege('booking', 'booking.rate_sheet_imports', 'UPDATE') THEN
        RAISE EXCEPTION 'bk-077: role booking cannot UPDATE booking.rate_sheet_imports';
    END IF;
    IF has_table_privilege('booking', 'booking.rate_sheet_imports', 'DELETE') THEN
        RAISE EXCEPTION 'bk-077: role booking must not DELETE from booking.rate_sheet_imports';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-077', now(), 'AA-1187 supplier pack: a re-import replaces the import record of the draft it replaces (UPDATE on rate_sheet_imports)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
