-- Migration 545: AA-1415 phase 2 (S313; tech lead 15/12/2026 "the data is there, we have not loaded it into the system
-- yet") — the Upload keeps where each tour came from in the sheet and the cells it did not map.
--
-- Why. The root audit docs/audits/2026-12-15-S313-aa1415-sheets-reconcile/ (section 4) read the 53 tabs of the 27
-- supplier sheet files against the Upload code: only the first tab of a file was read, a column the static map did not
-- know was dropped with one log line, and the parsed row (raw_data), the region / trip type / SEO columns and the tab
-- and rows a tour came from had no column to land in. The code PR reads every tab, finds the header row in the first
-- rows, lists the columns it will not import, merges every column of a block tour's continuation rows and stores the
-- source cells; the sheet backfill fills only the empty source fields of tours already in CIS from the reconciled
-- sheets, with one history row and one audit row per tour.
--
-- What:
--   1. silver_aa_internal.raw_tours, four nullable columns (no default, no backfill):
--        raw_data         jsonb object: the source cells of the tour as the Upload read them (the cells of every row of
--                         the tour, the columns it did not map, region / trip type / SEO columns, how the inclusions &
--                         exclusions cell was split). Supplier text only; contact-like columns are left out by the
--                         parser. NULL for a tour uploaded before the code PR.
--        source_tab       the tab (sheet) of the uploaded workbook the tour came from (1..100 characters).
--        source_row_from  first row of the tour in that tab (1-based, the header row counted as in the sheet).
--        source_row_to    last row of the tour (a block tour spans several rows); >= source_row_from.
--      Three CHECK constraints keep the shapes (added with the columns, so no existing row is scanned for a violation).
--   2. A post-check of the columns and the checks, and register 545.
--   The four policy values of the multi-tab Upload and of the sheet backfill (cis.content.upload.* and
--   cis.content.sheet_backfill.*) are not seeded here: a settings seed ships with the code that reads it (root
--   tools/github/migration_only.py, GRD-18: the Settings Lint reads a seeded key without its reader as a dead setting),
--   so they are CIS 546 (546_aa1415_upload_backfill_settings.sql) in the AA-1415 code PR, as CIS 541 / 542 did.
--
-- Behaviour on apply. None for running code until the code PR ships: nothing on main reads or writes the new columns.
-- No data changes.
--
-- PII (DM-6.1). raw_data and source_tab hold supplier sheet text (tour names, places, prices, itineraries), the same
-- content as the src_* columns; no traveller data. DM-7.1: no new table (the columns follow raw_tours' retention).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): columns and constraints added to an existing
-- table and a DO post-check. MIG-4: this migration-only PR, applied on Dev by Infra Migration Apply when every job table
-- is idle (root ADR 0017a), then the code PR (readiness requires 545: both INSERTs into raw_tours name the new columns).
--
-- Number. 545 on 15/12/2026: CIS main max is 544 (AA-1413). If the owner main max + 1 differs at merge, renumber with
-- tools/github/mig_number.py (this file, tests/integration/test_aa1415_migration_545.py,
-- docs/implementation-notes/AA-1415-migration.md; in the code PR api/core/readiness.py, docs/implementation-notes/
-- AA-1415.md and the code that names CIS 545).
--
-- Preflight (read-only; expected: table 1, new columns 0):
--   SELECT to_regclass('silver_aa_internal.raw_tours') IS NOT NULL AS table_present,
--          (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'silver_aa_internal'
--              AND table_name = 'raw_tours' AND column_name IN ('raw_data', 'source_tab', 'source_row_from',
--              'source_row_to')) AS present;
--
-- Runner. No SET ROLE: DB Migrate runs cis/ files as cis_owner, the owner of silver_aa_internal.raw_tours. No grant
-- change: cis_app, aa_app_user and catalog_owner hold table-level grants on raw_tours, which cover new columns.
--
-- Locks. ALTER TABLE ... ADD COLUMN (nullable, no default: catalog only) and ADD CONSTRAINT CHECK on columns that are
-- NULL in every row (about 1,000 rows on Dev, scanned in milliseconds) take ACCESS EXCLUSIVE on raw_tours until COMMIT,
-- well under a second; tour reads wait that long. lock_timeout 10s: fail fast and re-run when idle. Idempotent (IF NOT
-- EXISTS, guarded constraints), one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): drop the three constraints and the four columns.

BEGIN;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
    IF to_regclass('silver_aa_internal.raw_tours') IS NULL THEN
        RAISE EXCEPTION 'migration 545: silver_aa_internal.raw_tours missing';
    END IF;
END $$;

ALTER TABLE silver_aa_internal.raw_tours
    ADD COLUMN IF NOT EXISTS raw_data jsonb,
    ADD COLUMN IF NOT EXISTS source_tab text,
    ADD COLUMN IF NOT EXISTS source_row_from integer,
    ADD COLUMN IF NOT EXISTS source_row_to integer;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'raw_tours_raw_data_chk'
                      AND conrelid = 'silver_aa_internal.raw_tours'::regclass) THEN
        ALTER TABLE silver_aa_internal.raw_tours ADD CONSTRAINT raw_tours_raw_data_chk
            CHECK (raw_data IS NULL OR jsonb_typeof(raw_data) = 'object');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'raw_tours_source_tab_chk'
                      AND conrelid = 'silver_aa_internal.raw_tours'::regclass) THEN
        ALTER TABLE silver_aa_internal.raw_tours ADD CONSTRAINT raw_tours_source_tab_chk
            CHECK (source_tab IS NULL OR char_length(source_tab) BETWEEN 1 AND 100);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'raw_tours_source_rows_chk'
                      AND conrelid = 'silver_aa_internal.raw_tours'::regclass) THEN
        ALTER TABLE silver_aa_internal.raw_tours ADD CONSTRAINT raw_tours_source_rows_chk
            CHECK ((source_row_from IS NULL AND source_row_to IS NULL)
                   OR (source_row_from IS NOT NULL AND source_row_to IS NOT NULL
                       AND source_row_from >= 1 AND source_row_to >= source_row_from));
    END IF;
END $$;

COMMENT ON COLUMN silver_aa_internal.raw_tours.raw_data IS
    'AA-1415 (545): the source cells of the tour as the Upload read them (every row of the tour, unmapped columns, '
    'region / trip type / SEO columns); supplier text only, no traveller data. NULL before the multi-tab Upload.';
COMMENT ON COLUMN silver_aa_internal.raw_tours.source_tab IS
    'AA-1415 (545): the tab of the uploaded workbook the tour came from.';
COMMENT ON COLUMN silver_aa_internal.raw_tours.source_row_from IS
    'AA-1415 (545): first row of the tour in source_tab (1-based, as the sheet numbers it).';
COMMENT ON COLUMN silver_aa_internal.raw_tours.source_row_to IS
    'AA-1415 (545): last row of the tour in source_tab (a block tour spans several rows).';

DO $$
BEGIN
    IF (SELECT count(*) FROM information_schema.columns
         WHERE table_schema = 'silver_aa_internal' AND table_name = 'raw_tours'
           AND column_name IN ('raw_data', 'source_tab', 'source_row_from', 'source_row_to')) <> 4 THEN
        RAISE EXCEPTION 'migration 545: the four raw_tours source columns are missing';
    END IF;
    IF (SELECT count(*) FROM pg_constraint
         WHERE conrelid = 'silver_aa_internal.raw_tours'::regclass
           AND conname IN ('raw_tours_raw_data_chk', 'raw_tours_source_tab_chk', 'raw_tours_source_rows_chk')) <> 3 THEN
        RAISE EXCEPTION 'migration 545: the three raw_tours source checks are missing';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('545', now(), 'AA-1415: raw_tours source cells, tab and rows (raw_data, source_tab, source_row_from, '
                      'source_row_to) and their shape checks')
ON CONFLICT (version) DO NOTHING;

COMMIT;
