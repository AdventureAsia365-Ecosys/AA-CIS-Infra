-- migrate: destructive
-- Migration 590: AA-923 (WM-34, data standards DM-3.9 step 2) — drop the two learning tables quarantined in `retired`
-- by CIS 316: retired.pipeline_lessons (the AA-132 lessons loop) and retired.acp_output_rules (the N8 output rules).
-- The schema `retired` stays, empty, for the next quarantine.
--
-- Why now. 316 moved both to `retired` with no grant to any role but the owner. Its code was merged on 30/10/2026, so
-- the 14 days of DM-3.9 are over; no runtime file names either table (tests/unit/test_aa923_retired_lesson_paths.py)
-- and a forgotten reader would have failed with 42501. The tech lead approved the drop in S330: DRY RUN, copy to S3,
-- then drop.
--
-- Before the apply (AA-CIS-Infra db/scripts/aa923_retired_tables_archive.py, DB Migrate mode=run-script, read-only):
-- it must print `SCRIPT verdict ready=true`, and the two exported objects must be copied to their final keys
-- archive/pipeline_lessons/2027/01/ and archive/acp_output_rules/2027/01/ in the bronze bucket (DM-7.3). Right before
-- the apply it runs again and must print ready=true and the sha256 of both archive copies: this file checks row counts,
-- so only the hash shows a row that was edited or replaced after the export.
--
-- Guard. The whole file is refused when:
--   * 316 is not registered;
--   * a table in `retired` is not an ordinary table;
--   * 316 was registered >= 14 days ago (Dev) and a table holds another count than the verified one (pipeline_lessons
--     10, acp_output_rules 47) or 0: someone wrote to it, stop and re-check;
--   * 316 was registered < 14 days ago and a table holds rows, unless they are a replay's seed rows. A migration
--     replay registers 316 minutes before this file: the CIS CI replay has an empty pipeline_lessons and no
--     acp_output_rules; the AA-CIS-Infra replays (DB Schema Dump drift, Expand classify) build acp_output_rules from
--     db/replay_baseline/, so it holds exactly the 22 rows CIS 020 seeds. Dev can never pass on 22: its 316 is older.
-- An absent table is skipped (a re-run, the CIS CI replay).
--
-- RESTRICT (the default; nothing cascades): a view or an inbound foreign key that appeared since the quarantine stops
-- the drop and rolls the whole file back. The indexes, the acp_output_rules policy and the owned sequence
-- pipeline_lessons_id_seq go with their tables. Neither table has a foreign key, so no other table is locked.
--
-- Rollback: none in SQL. The rows are in the S3 archive (JSON Lines, one object per table); for 30 days the pre-apply
-- snapshot db-migrate-590-<run>-<attempt> (taken by DB Migrate because of the first line) holds the tables too.
-- Shapes: CIS 049 (pipeline_lessons) and AA-CIS-Infra db/replay_baseline/002_acp_lineage.sql + CIS 037
-- (acp_output_rules, no repo migration created it).
--
-- Run by DB Migrate as the owner of the CIS schemas (cis_owner). No REQUIRED_CIS_SCHEMA bump: no code needs it.

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
DECLARE
    -- rows: exact counts on Dev since the 316 apply. seed: rows a migration replay leaves in the table (CIS 020).
    w jsonb := '[
      {"name": "pipeline_lessons", "rows": 10, "seed": 0},
      {"name": "acp_output_rules", "rows": 47, "seed": 22}
    ]';
    e           jsonb;
    o           regclass;
    n           bigint;
    quarantined timestamptz;
BEGIN
    SELECT applied_at INTO quarantined FROM shared.schema_versions WHERE version = '316';
    IF quarantined IS NULL THEN
        RAISE EXCEPTION 'migration 590: the quarantine 316 is not registered';
    END IF;
    FOR e IN SELECT * FROM jsonb_array_elements(w) LOOP
        o := to_regclass(format('retired.%I', e->>'name'));
        CONTINUE WHEN o IS NULL;                                     -- already dropped (re-run) or never there
        IF (SELECT relkind FROM pg_class WHERE oid = o) <> 'r' THEN
            RAISE EXCEPTION 'migration 590: % is not a table', o;
        END IF;
        EXECUTE format('LOCK TABLE %s IN ACCESS EXCLUSIVE MODE', o);  -- no write between the count and the drop
        EXECUTE format('SELECT count(*) FROM %s', o) INTO n;
        CONTINUE WHEN n = 0;                                         -- nothing to protect
        IF quarantined > now() - interval '14 days' THEN
            IF n <> (e->>'seed')::bigint THEN
                RAISE EXCEPTION 'migration 590: % holds % rows and was quarantined less than 14 days ago (316 applied '
                                '%): drop not before %', o, n, quarantined, quarantined + interval '14 days';
            END IF;
        ELSIF n <> (e->>'rows')::bigint THEN
            RAISE EXCEPTION 'migration 590: % has % rows, the verified count is % (someone wrote to it: stop and '
                            're-check)', o, n, e->>'rows';
        END IF;
    END LOOP;
END $$;

DROP TABLE IF EXISTS retired.pipeline_lessons;
DROP TABLE IF EXISTS retired.acp_output_rules;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('590', now(),
        'AA-923 WM-34 (DM-3.9 step 2): drop retired.pipeline_lessons and retired.acp_output_rules, quarantined by 316 '
        '(rows archived to S3)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
