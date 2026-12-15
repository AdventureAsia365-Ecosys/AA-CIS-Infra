-- Migration 541: AA-1413 (S312; tech lead 12/12/2026: "do it all, fully, with a plan for scale-up and new countries")
-- — the Drive source registry of the photo sync and the columns the full-tree walk needs on shared.place_photo. The
-- three scale settings of the sync ship with the code that reads them (CIS 542, the AA-1413 code PR).
--
-- Why. The photo sync (AA-708) read seven Drive folders written in the code (services/photos/sync.py CON_FOLDERS):
-- adding a country was a code change and a deploy, a country could sync one folder a night (the daily idempotency key
-- was per country, so Sri Lanka's two folders collided), the walk stopped at three folder levels without saying so,
-- a file deleted or moved in Drive was never noticed, and every copy of the same photo was downloaded again. The
-- content team's Jira board lists twelve folders; on 12/12/2026 3,232 of their 5,942 photos were in CIS (Laos,
-- Pakistan and the flat place libraries of Sri Lanka, Thailand and Vietnam were missing). After this file and the
-- AA-1413 code PR a staff member adds a source by pasting a Drive link in Content > Photos > Sources, with no deploy.
--
-- What:
--   1. shared.drive_source, one row per Drive source (a folder, or a root whose child folders are confirmed one by
--      one as sources):
--        id               uuid primary key
--        country_iso2     ISO 3166-1 alpha-2, FK to shared.countries (iso2); the photos of the source take the
--                         country's name (shared.countries.name, the spelling raw_tours.country uses, CIS 288)
--        drive_id         the Drive folder or file id, unique (one Drive folder is one source)
--        label            the name staff see (1-200 characters)
--        kind             auto (default) | tour_folders | place_library | sheets | root
--        supplier_hint    optional supplier name the folder belongs to (a soft hint for the matcher, <= 200)
--        active           false = the daily sync skips it (a source is never deleted by the app)
--        last_walk_at, last_ok_at, last_error (<= 2000), counts (jsonb object: the last walk's counts by reason)
--        created_by       admin:<admin_users.id> | migration:541; created_at, updated_at
--      No tenant column (platform reference data, like shared.countries), so no RLS (X2 rule a does not apply).
--   2. Seed: only the seven folders the code synced until now (services/photos/sync.py CON_FOLDERS on main, with the
--      board card they came from): Bhutan, China, South Korea, Mongolia, Philippines, Sri Lanka (tour folders),
--      Taiwan. These ids were already in this public repo. The five other folders of the content team's board
--      (CON-44: Laos, Pakistan and the place libraries of Sri Lanka, Thailand and Vietnam) are NOT written here: a
--      Drive id of a link-shared folder opens the folder, so a new id never goes into a public repo (DM-6.10). Staff
--      add them after the code PR by pasting each link in Content > Photos > Sources (audited, a live step).
--   3. shared.place_photo, three nullable columns and a wider status:
--        drive_source_id  FK to shared.drive_source (ON DELETE SET NULL): the source whose walk last saw the file
--        md5              the Drive md5Checksum of the bytes stored (32 lower-case hex): a file whose md5 is already
--                         stored is never downloaded again; the new row points at the stored renditions
--        gone_at          when a complete walk of its source last missed the file (NULL = seen)
--        status           + 'gone' (the file is no longer in its source; soft delete, needs gone_at). A file seen
--                         again gets its status back. The photo views read status 'matched' only, so a gone photo
--                         leaves the catalogue; the stored objects stay (a URL handed out earlier keeps working).
--      Backfill: drive_source_id of every existing row whose drive_root_id is a seeded source (about 3,232 rows on Dev:
--      every synced row came from one of the seven folders; one UPDATE), so the first complete walk of each source can
--      tell gone files from files of another source.
--      Indexes: (drive_source_id), (md5) where md5 is set.
--   4. Post-checks and register 541.
--   Not here: the three photo sync scale settings (cis.photos.sync_max_parallel_sources, sync_max_new_per_run,
--   sync_walk_max_depth). A settings seed ships with the code that reads it (the Settings Lint reads a seeded key
--   without its reader as a dead setting; root tools/github/migration_only.py), so they are CIS 542, an expand file in
--   the AA-1413 code PR.
--
-- Behaviour on apply. None for running code until the AA-1413 code PR ships: the code on main reads the seven folders
-- of CON_FOLDERS and never reads shared.drive_source or the new columns; the status CHECK only gains a value. The
-- backfill writes only the new column.
--
-- PII (DM-6.1). None: Drive ids, folder labels, supplier names; created_by is an actor id, never an e-mail.
-- Public repo (DM-6.10): the seed holds only the seven Drive ids already public in services/photos/sync.py.
-- Retention (DM-7.1). shared.drive_source is kept while CIS runs (a few dozen rows of reference data; a source is
-- deactivated, never deleted). Row in root data standards Part B section 7 and root docs/database/schema-ownership.md,
-- in the root PR of this change (it merges before the Infra copy).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): ALTER TABLE of an existing table (columns, a
-- CHECK and a FK), a backfill UPDATE and a REVOKE, next to a new table and its seed. No settings seed (that is 542,
-- with its reader). MIG-4: this migration-only PR, applied on Dev by Infra Migration Apply when every job table is
-- idle (root ADR 0017a), then the AA-1413 code PR (542 expand; readiness requires 542).
--
-- Number. 541 on 12/12/2026: CIS main max is 540 (AA-1406). If the owner main max + 1 differs at merge, renumber:
-- git grep '541_' and "'541'" (this file, tests/integration/test_aa1413_migration_541.py,
-- tests/integration/test_aa851_migration_279.py, docs/implementation-notes/AA-1413.md).
--
-- Preflight (read-only; expected: countries 1, place_photo 1, source table 0, rows to backfill about 3,232 on Dev):
--   SELECT to_regclass('shared.countries') IS NOT NULL AS countries,
--          to_regclass('shared.place_photo') IS NOT NULL AS place_photo,
--          to_regclass('shared.drive_source') IS NOT NULL AS source_table,
--          (SELECT count(*) FROM shared.place_photo) AS rows_to_backfill;
--
-- Runner. No SET ROLE: Migration Apply runs cis/ files as cis_owner, the owner of schema shared, of
-- shared.place_photo and shared.countries. cis_app holds table-level grants on shared.place_photo,
-- which cover the new columns.
--
-- Locks. CREATE TABLE of a new table; ALTER TABLE shared.place_photo ADD COLUMN (nullable, no default: catalog only),
-- ADD FOREIGN KEY on an all-NULL column, the status CHECK swap (validates about 3,232 rows), the backfill UPDATE and
-- two CREATE INDEX take ACCESS EXCLUSIVE / SHARE on shared.place_photo until COMMIT, well under a second at this
-- size; photo reads wait that long. The FK takes SHARE ROW EXCLUSIVE on shared.countries (read-only reference data).
-- lock_timeout 10s: fail fast and re-run when idle. Idempotent (IF NOT EXISTS, guarded constraints, a backfill that
-- only fills NULLs, ON CONFLICT DO NOTHING), one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): UPDATE shared.place_photo SET status = 'unmatched'
-- WHERE status = 'gone' (the next sync re-matches them); restore the four-value status CHECK; DROP the two indexes,
-- the FK and the three columns; DROP TABLE shared.drive_source.

BEGIN;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
    IF to_regclass('shared.countries') IS NULL THEN
        RAISE EXCEPTION 'migration 541: shared.countries missing (CIS 279)';
    END IF;
    IF to_regclass('shared.place_photo') IS NULL THEN
        RAISE EXCEPTION 'migration 541: shared.place_photo missing (CIS 198)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'place_photo' AND column_name = 'photo_kind') THEN
        RAISE EXCEPTION 'migration 541: shared.place_photo.photo_kind missing (apply 528 first)';
    END IF;
END $$;

-- ── 1. The source registry ────────────────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS shared.drive_source (
    id             uuid         NOT NULL DEFAULT gen_random_uuid(),
    country_iso2   character(2) NOT NULL,
    drive_id       text         NOT NULL,
    label          text         NOT NULL,
    kind           text         NOT NULL DEFAULT 'auto',
    supplier_hint  text,
    active         boolean      NOT NULL DEFAULT true,
    last_walk_at   timestamptz,
    last_ok_at     timestamptz,
    last_error     text,
    counts         jsonb        NOT NULL DEFAULT '{}'::jsonb,
    created_by     text         NOT NULL,
    created_at     timestamptz  NOT NULL DEFAULT now(),
    updated_at     timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT drive_source_pkey PRIMARY KEY (id),
    CONSTRAINT drive_source_drive_id_key UNIQUE (drive_id),
    CONSTRAINT drive_source_country_fkey FOREIGN KEY (country_iso2) REFERENCES shared.countries (iso2),
    CONSTRAINT drive_source_drive_id_chk CHECK (drive_id ~ '^[A-Za-z0-9_-]{10,200}$'),
    CONSTRAINT drive_source_label_chk CHECK (char_length(btrim(label)) BETWEEN 1 AND 200),
    CONSTRAINT drive_source_kind_chk CHECK (kind IN ('auto', 'tour_folders', 'place_library', 'sheets', 'root')),
    CONSTRAINT drive_source_supplier_hint_chk CHECK (supplier_hint IS NULL
                                                     OR char_length(btrim(supplier_hint)) BETWEEN 1 AND 200),
    CONSTRAINT drive_source_last_error_chk CHECK (last_error IS NULL OR char_length(last_error) <= 2000),
    CONSTRAINT drive_source_counts_chk CHECK (jsonb_typeof(counts) = 'object'),
    CONSTRAINT drive_source_created_by_chk CHECK (char_length(created_by) BETWEEN 1 AND 64)
);

CREATE INDEX IF NOT EXISTS drive_source_country_idx ON shared.drive_source (country_iso2);

COMMENT ON TABLE shared.drive_source IS
    'AA-1413 (CIS 541): the Google Drive sources of the photo sync, one row per folder (or root) staff added in '
    'Content > Photos > Sources. The daily sync queues one photo_sync job per active source and UTC day (idempotency '
    'key photo_sync:<id>:<day>). kind root: its child folders are listed, each becomes a source once a person confirms '
    'its country. Kept while CIS runs; a source is deactivated (active false), never deleted by the app (DM-7.1).';
COMMENT ON COLUMN shared.drive_source.country_iso2 IS
    'AA-1413 (541): the country of every photo of the source; shared.place_photo.country gets shared.countries.name.';
COMMENT ON COLUMN shared.drive_source.kind IS
    'AA-1413 (541): auto (the walk reads the tree as it is) | tour_folders | place_library (photos of places, no tour '
    'folder) | sheets (no photo is imported) | root (lists child folders to confirm as sources; no photo is imported).';
COMMENT ON COLUMN shared.drive_source.counts IS
    'AA-1413 (541): the counts of the last walk and sync: folders, photos, distinct md5, downloaded, reused, '
    'unchanged, deferred by the per-run cap, gone, max depth, and every skipped item by reason (video, doc, sheet, '
    'desktop_ini, oversize, decode_error, depth_limit, shortcut_loop, ...).';
COMMENT ON COLUMN shared.drive_source.created_by IS
    'AA-1413 (541): admin:<admin_users.id> of the person who added the source, or migration:541 (the seed).';

-- cis_app reads and writes the registry; a source is never deleted by the app (CIS 245's default privileges would
-- give DELETE).
GRANT SELECT, INSERT, UPDATE ON shared.drive_source TO cis_app;
REVOKE DELETE, TRUNCATE ON shared.drive_source FROM cis_app;

-- ── 2. Seed: the seven folders of CON_FOLDERS (already public in services/photos/sync.py) ─────────────────────────
INSERT INTO shared.drive_source (country_iso2, drive_id, label, kind, supplier_hint, created_by)
VALUES ('BT', '1SnPWO2-tDVXmVDwOJM2P0t8xRWw3_mC9', 'Bhutan (CON-32)', 'auto', NULL, 'migration:541'),
       ('CN', '1yuz_t8Hgwk4283jMlhwWP_kSjDTROpX1', 'China (CON-24)', 'auto', NULL, 'migration:541'),
       ('KR', '1eGe9jMRK45UYPDzv7MTyJgT-zgHqJOCK', 'South Korea (CON-18)', 'auto', NULL, 'migration:541'),
       ('MN', '1iZ7MMyFAOUGF29x2bEYaiL8ECo6u37RK', 'Mongolia - Jinchin Tour (CON-19)', 'auto', 'Jinchin Tour',
        'migration:541'),
       ('PH', '1KWXPa3AJElzkSHa3JbX2W6MNWCPkBovz', 'Philippines (CON-30)', 'auto', NULL, 'migration:541'),
       ('LK', '1qm8YGNj2Tz2Hddl1LZRcZgR8y9kdOZlI', 'Sri Lanka tours (CON-36)', 'auto', NULL, 'migration:541'),
       ('TW', '1NHsu_IEaqwsY5Vp_PkLx_48HtDqMHsnJ', 'Taiwan (CON-28)', 'auto', NULL, 'migration:541')
ON CONFLICT (drive_id) DO NOTHING;

-- ── 3. shared.place_photo: source, md5, gone ─────────────────────────────────────────────────────────────────────
ALTER TABLE shared.place_photo
    ADD COLUMN IF NOT EXISTS drive_source_id uuid,
    ADD COLUMN IF NOT EXISTS md5 text,
    ADD COLUMN IF NOT EXISTS gone_at timestamptz;

DO $$
DECLARE
    c record;
BEGIN
    FOR c IN SELECT * FROM (VALUES
        ('place_photo_drive_source_fkey',
         'FOREIGN KEY (drive_source_id) REFERENCES shared.drive_source (id) ON DELETE SET NULL'),
        ('place_photo_md5_check', 'CHECK (md5 ~ ''^[0-9a-f]{32}$'')'),
        ('place_photo_gone_check', 'CHECK (status <> ''gone'' OR gone_at IS NOT NULL)')
    ) AS v(name, def) LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_constraint
                        WHERE conname = c.name AND conrelid = 'shared.place_photo'::regclass) THEN
            EXECUTE format('ALTER TABLE shared.place_photo ADD CONSTRAINT %I %s', c.name, c.def);
        END IF;
    END LOOP;
    -- The status CHECK gains 'gone' (swapped once; a re-run finds the new definition and leaves it).
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conname = 'place_photo_status_check' AND conrelid = 'shared.place_photo'::regclass
                      AND pg_get_constraintdef(oid) LIKE '%gone%') THEN
        ALTER TABLE shared.place_photo DROP CONSTRAINT IF EXISTS place_photo_status_check;
        ALTER TABLE shared.place_photo ADD CONSTRAINT place_photo_status_check
            CHECK (status IN ('matched', 'unmatched', 'rejected', 'error', 'gone'));
    END IF;
END $$;

-- The gone check above is added before the status swap on purpose: no row is 'gone' yet, so both validate at once.
UPDATE shared.place_photo p SET drive_source_id = s.id
  FROM shared.drive_source s
 WHERE p.drive_source_id IS NULL AND p.drive_root_id = s.drive_id;

CREATE INDEX IF NOT EXISTS place_photo_drive_source_idx ON shared.place_photo (drive_source_id)
    WHERE drive_source_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS place_photo_md5_idx ON shared.place_photo (md5) WHERE md5 IS NOT NULL;

COMMENT ON COLUMN shared.place_photo.drive_source_id IS
    'AA-1413 (CIS 541): the shared.drive_source whose walk last saw this file (a moved file follows its new source; '
    'folder_path, drive_root_id and country follow too).';
COMMENT ON COLUMN shared.place_photo.md5 IS
    'AA-1413 (CIS 541): Drive md5Checksum of the bytes this row''s renditions were made from. A listed file whose md5 '
    'is already stored is not downloaded again: its row points at the stored renditions (same sha256).';
COMMENT ON COLUMN shared.place_photo.gone_at IS
    'AA-1413 (CIS 541): when a complete walk of the row''s source last missed the file. status gone = soft delete '
    '(a rejected row keeps status rejected); seen again = gone_at NULL and its status back.';

-- ── 4. Post-checks ────────────────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF (SELECT count(*) FROM shared.drive_source WHERE created_by = 'migration:541') < 7 THEN
        RAISE EXCEPTION 'migration 541: the seven seeded Drive sources are missing';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conname = 'place_photo_status_check' AND conrelid = 'shared.place_photo'::regclass
                      AND pg_get_constraintdef(oid) LIKE '%gone%') THEN
        RAISE EXCEPTION 'migration 541: shared.place_photo status does not take gone';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('541', now(), 'AA-1413: shared.drive_source (Drive source registry, seven sources seeded), '
                      'place_photo.drive_source_id / md5 / gone_at and status gone')
ON CONFLICT (version) DO NOTHING;

COMMIT;
