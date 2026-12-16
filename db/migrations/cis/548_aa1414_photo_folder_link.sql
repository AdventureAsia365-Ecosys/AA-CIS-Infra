-- Migration 548: AA-1414 (S314; tech lead 16/12/2026) — where a photo folder belongs, and the photos a person must look
-- at: shared.photo_folder_link, shared.photo_place_review and shared.place_photo.drive_folder_id.
--
-- Why. The tour of a Drive photo folder lived only on its photos (place_photo.tour_id), matched again from the folder's
-- name on every sync. Nothing said why a folder matched or did not, a folder linked by hand did not carry its tour to
-- the photos added later, a renamed folder lost its identity (the path was the only key), and a folder the matcher was
-- not sure about showed as "unmatched" without its candidates. One row per Drive folder holds the answer, its score, its
-- candidates and the hand decision; one row per photo holds an open question about its place (read from the country-wide
-- place match and the wrong-country check of a later PR).
--
-- What:
--   1. shared.photo_folder_link, one row per Drive folder that holds photos, linked or not (key: the Drive folder id,
--      which survives a rename and a move):
--        state    auto (linked by the matcher) | hand (decided by a person) | confirm (an existing link the matcher
--                 would not make itself: kept, to confirm) | review (candidates, no link) | unlinked (no tour, with a
--                 reason) | library (a folder of places, not of a tour)
--        tour_id  the linked tour version (NULL: none, or the tour was deleted); tour_source_key
--                 COALESCE(source_group_id, tour_id) as text, resolved to the active version on each sync, so a
--                 re-uploaded tour keeps its photos
--        rule, score, reason, candidates (at most 3), rejected_tours, scorer_version: what the matcher answered
--        decided_by / decided_at / decided_name: the person (actor id, never an e-mail), when, and the folder name then
--        version  raised on every change (the decision route refuses a stale one)
--   2. shared.photo_place_review, at most one row per photo: kind wrong_country | place | no_place, the suggestion, the
--      candidates and the decision. Written and read by the place PR of this issue; empty until then.
--   3. shared.place_photo.drive_folder_id (nullable, no backfill: the next sync of each source writes it, also for
--      unchanged files) and its index.
--   4. Post-checks, and register 548. No settings seed (it ships with its readers in the code PR).
--
-- Behaviour on apply. None for running code: nothing on main reads or writes the new tables or column. No data change.
--
-- PII (DM-6.1). None: Drive ids, folder names and paths (tour and supplier names), tour and place ids; decided_by is an
-- actor id, never an e-mail. Public repo (DM-6.10): no Drive id here; the rows are written by the app.
-- RLS. None, like shared.drive_source and shared.place_photo: AA master data without a tenant column (X2 rule a).
-- Retention (DM-7.1). Both tables are kept while CIS runs (photo_folder_link: a few hundred rows, one per Drive folder;
-- photo_place_review: at most one row per photo, removed with its photo). Rows in root data standards Part B section 7
-- and root docs/database/schema-ownership.md, in the root PR of this change (it merges before the Infra copy).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): next to the two new tables, a column and an
-- index on an existing table, two REVOKEs (CIS 245's default privileges would let cis_app DELETE a hand decision; the
-- expand lint refuses REVOKE) and a DO post-check. Nothing here breaks running code. MIG-4: this migration-only PR,
-- applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a), then the AA-1414 code PR
-- (readiness requires 548).
--
-- Number. 548 on 16/12/2026: CIS main max is 547 (AA-1415). If the owner main max + 1 differs at merge, renumber with
-- tools/github/mig_number.py (this file, tests/integration/test_aa1414_migration_548.py,
-- tests/integration/test_aa851_migration_279.py, docs/implementation-notes/AA-1414.md; in the code PR
-- api/core/readiness.py).
--
-- Runner. No SET ROLE: Migration Apply runs cis/ files as cis_owner, the owner of schemas shared and silver_aa_internal.
--
-- Locks. CREATE TABLE of two new tables whose foreign keys take SHARE ROW EXCLUSIVE on shared.drive_source,
-- shared.place_photo, shared.countries, shared.destinations and silver_aa_internal.raw_tours (empty referencing tables:
-- nothing to validate); ADD COLUMN (nullable, no default: catalog only) and CREATE INDEX on shared.place_photo (about
-- 6,000 rows, all NULL). Held until COMMIT, well under a second. lock_timeout 10s: fail fast and re-run when idle.
-- Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DROP TABLE shared.photo_place_review,
-- shared.photo_folder_link; DROP the column. The photos keep the tours they have.

BEGIN;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
    IF to_regclass('shared.drive_source') IS NULL THEN
        RAISE EXCEPTION 'migration 548: shared.drive_source missing (apply 541 first)';
    END IF;
    IF to_regclass('shared.place_photo') IS NULL THEN
        RAISE EXCEPTION 'migration 548: shared.place_photo missing (CIS 198)';
    END IF;
END $$;

-- ── 1. One row per Drive folder that holds photos ─────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS shared.photo_folder_link (
    drive_folder_id  text         NOT NULL,
    drive_source_id  uuid         NOT NULL,
    folder_path      text         NOT NULL,
    folder_name      text,
    photos           integer      NOT NULL DEFAULT 0,
    state            text         NOT NULL,
    tour_id          uuid,
    tour_source_key  text,
    rule             text,
    score            numeric(4,3),
    reason           text,
    candidates       jsonb        NOT NULL DEFAULT '[]'::jsonb,
    rejected_tours   uuid[]       NOT NULL DEFAULT '{}'::uuid[],
    scorer_version   smallint,
    decided_by       text,
    decided_at       timestamptz,
    decided_name     text,
    version          integer      NOT NULL DEFAULT 1,
    first_seen_at    timestamptz  NOT NULL DEFAULT now(),
    last_seen_at     timestamptz  NOT NULL DEFAULT now(),
    updated_at       timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT photo_folder_link_pkey PRIMARY KEY (drive_folder_id),
    CONSTRAINT photo_folder_link_source_fkey FOREIGN KEY (drive_source_id) REFERENCES shared.drive_source (id),
    CONSTRAINT photo_folder_link_tour_fkey FOREIGN KEY (tour_id)
        REFERENCES silver_aa_internal.raw_tours (tour_id) ON DELETE SET NULL,
    CONSTRAINT photo_folder_link_folder_id_chk CHECK (drive_folder_id ~ '^[A-Za-z0-9_-]{10,200}$'),
    CONSTRAINT photo_folder_link_photos_chk CHECK (photos >= 0),
    CONSTRAINT photo_folder_link_state_chk
        CHECK (state IN ('auto', 'hand', 'confirm', 'review', 'unlinked', 'library')),
    CONSTRAINT photo_folder_link_rule_chk CHECK (rule IN ('sku', 'exact', 'same', 'head', 'fuzzy', 'hand')),
    CONSTRAINT photo_folder_link_score_chk CHECK (score BETWEEN 0 AND 1),
    CONSTRAINT photo_folder_link_candidates_chk
        CHECK (CASE WHEN jsonb_typeof(candidates) = 'array' THEN jsonb_array_length(candidates) <= 3 ELSE false END),
    CONSTRAINT photo_folder_link_version_chk CHECK (version >= 1),
    CONSTRAINT photo_folder_link_decided_by_chk CHECK (char_length(decided_by) BETWEEN 1 AND 64),
    -- A hand decision names its person; nothing else does. No CHECK on tour_id: deleting a tour sets it NULL.
    CONSTRAINT photo_folder_link_hand_chk CHECK ((state = 'hand') = (decided_by IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS photo_folder_link_state_idx ON shared.photo_folder_link (state);
CREATE INDEX IF NOT EXISTS photo_folder_link_source_idx ON shared.photo_folder_link (drive_source_id);
CREATE INDEX IF NOT EXISTS photo_folder_link_tour_idx ON shared.photo_folder_link (tour_id) WHERE tour_id IS NOT NULL;

COMMENT ON TABLE shared.photo_folder_link IS
    'AA-1414 (CIS 548): one row per Google Drive folder that holds photos: the tour it belongs to, or why it has none, '
    'the matcher''s score and candidates, and the hand decision. The first rows of a source are written by a reviewed '
    'photo_match apply; after that every photo_sync keeps them. Kept while CIS runs (DM-7.1); never deleted by the app.';
COMMENT ON COLUMN shared.photo_folder_link.drive_folder_id IS
    'AA-1414 (548): the Drive id of the folder that holds the files (the real folder behind a shortcut); it survives a '
    'rename and a move, so a hand decision stays with the folder.';
COMMENT ON COLUMN shared.photo_folder_link.state IS
    'AA-1414 (548): auto (linked by the matcher) | hand (decided by a person: a tour, or no tour with reason library / '
    'no_tour) | confirm (an existing link kept, the matcher alone would not make it) | review (candidates, no link) | '
    'unlinked (no tour, see reason) | library (a folder of places).';
COMMENT ON COLUMN shared.photo_folder_link.tour_source_key IS
    'AA-1414 (548): COALESCE(source_group_id, tour_id) of the linked tour; each sync resolves it to the active version, '
    'so a re-uploaded tour keeps its photos.';
COMMENT ON COLUMN shared.photo_folder_link.candidates IS
    'AA-1414 (548): at most three objects {tour_id, name, days, score, rule, name_score, supplier, places}, best first.';
COMMENT ON COLUMN shared.photo_folder_link.rejected_tours IS
    'AA-1414 (548): tours a person said this folder does not belong to; the matcher never offers them again.';
COMMENT ON COLUMN shared.photo_folder_link.decided_by IS
    'AA-1414 (548): admin:<admin_users.id>, or backfill:AA-1414 for a folder whose photos were all set by hand before '
    'this table; never an e-mail.';

GRANT SELECT, INSERT, UPDATE ON shared.photo_folder_link TO cis_app;
REVOKE DELETE, TRUNCATE ON shared.photo_folder_link FROM cis_app;

-- ── 2. One open question (or its answer) per photo ────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS shared.photo_place_review (
    photo_id                  uuid         NOT NULL,
    kind                      text         NOT NULL,
    label_key                 text         NOT NULL,
    source_country_iso2       character(2) NOT NULL,
    found_country_iso2        character(2),
    suggested_destination_id  uuid,
    candidates                jsonb        NOT NULL DEFAULT '[]'::jsonb,
    score                     numeric(4,3),
    reason                    text,
    state                     text         NOT NULL DEFAULT 'open',
    decided_by                text,
    decided_at                timestamptz,
    created_at                timestamptz  NOT NULL DEFAULT now(),
    updated_at                timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT photo_place_review_pkey PRIMARY KEY (photo_id),
    CONSTRAINT photo_place_review_photo_fkey FOREIGN KEY (photo_id) REFERENCES shared.place_photo (id)
        ON DELETE CASCADE,
    CONSTRAINT photo_place_review_source_country_fkey FOREIGN KEY (source_country_iso2)
        REFERENCES shared.countries (iso2),
    CONSTRAINT photo_place_review_found_country_fkey FOREIGN KEY (found_country_iso2)
        REFERENCES shared.countries (iso2),
    CONSTRAINT photo_place_review_destination_fkey FOREIGN KEY (suggested_destination_id)
        REFERENCES shared.destinations (id) ON DELETE SET NULL,
    CONSTRAINT photo_place_review_kind_chk CHECK (kind IN ('wrong_country', 'place', 'no_place')),
    CONSTRAINT photo_place_review_state_chk CHECK (state IN ('open', 'accepted', 'set', 'dismissed')),
    CONSTRAINT photo_place_review_candidates_chk CHECK (jsonb_typeof(candidates) = 'array'),
    CONSTRAINT photo_place_review_score_chk CHECK (score BETWEEN 0 AND 1),
    CONSTRAINT photo_place_review_decided_by_chk CHECK (char_length(decided_by) BETWEEN 1 AND 64),
    CONSTRAINT photo_place_review_decided_chk CHECK ((state = 'open') = (decided_by IS NULL))
);

CREATE INDEX IF NOT EXISTS photo_place_review_state_idx
    ON shared.photo_place_review (state, kind, source_country_iso2);
CREATE INDEX IF NOT EXISTS photo_place_review_label_idx
    ON shared.photo_place_review (source_country_iso2, label_key);
CREATE INDEX IF NOT EXISTS photo_place_review_destination_idx
    ON shared.photo_place_review (suggested_destination_id) WHERE suggested_destination_id IS NOT NULL;

COMMENT ON TABLE shared.photo_place_review IS
    'AA-1414 (CIS 548): photos whose place a person must look at (a place of another country, an unsure place, a library '
    'photo whose name gives no place) and the decision. At most one row per photo, removed with the photo. Written by '
    'the place matching of AA-1414. Kept while CIS runs (DM-7.1).';
COMMENT ON COLUMN shared.photo_place_review.label_key IS
    'AA-1414 (548): the normalised place label of the file name; one decision answers every photo of the country with '
    'the same label.';

GRANT SELECT, INSERT, UPDATE ON shared.photo_place_review TO cis_app;
REVOKE DELETE, TRUNCATE ON shared.photo_place_review FROM cis_app;

-- ── 3. The folder of each photo ───────────────────────────────────────────────────────────────────────────────────
ALTER TABLE shared.place_photo ADD COLUMN IF NOT EXISTS drive_folder_id text;
CREATE INDEX IF NOT EXISTS place_photo_drive_folder_idx ON shared.place_photo (drive_folder_id)
    WHERE drive_folder_id IS NOT NULL;
COMMENT ON COLUMN shared.place_photo.drive_folder_id IS
    'AA-1414 (CIS 548): the Drive folder that held the file when the sync last saw it (shared.photo_folder_link). NULL '
    'until the first sync after 548. No foreign key: a photo is stored before its folder has a link row.';

-- ── 4. Post-checks ────────────────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF to_regclass('shared.photo_folder_link') IS NULL OR to_regclass('shared.photo_place_review') IS NULL THEN
        RAISE EXCEPTION 'migration 548: the two photo matching tables are missing';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'place_photo' AND column_name = 'drive_folder_id') THEN
        RAISE EXCEPTION 'migration 548: shared.place_photo.drive_folder_id is missing';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('548', now(), 'AA-1414: shared.photo_folder_link (the tour of each Drive photo folder, with its reason and hand '
                      'decision), shared.photo_place_review, place_photo.drive_folder_id')
ON CONFLICT (version) DO NOTHING;

COMMIT;
