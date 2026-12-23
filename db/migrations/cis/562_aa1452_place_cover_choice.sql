-- Migration 562: AA-1452 (S320) — staff choose a place's cover photo, and the automatic refill keeps the choice.
--
-- Why. A place's cover (shared.destinations.cover_image_url, read by TripPlanner, the agency pages and the pool cover
-- chain) is filled only by the photo sync and the destination match job (services/photos/sync.py
-- fill_destination_covers): the position-1 photo of shared.v_destination_photos, which is the first photo by file
-- name. Staff cannot pin a better photo, and a refill would move the cover again as soon as a new photo sorts first.
--
-- What:
--   1. shared.destinations gets the hand-made choice: cover_photo_id (the chosen shared.place_photo row; FK, ON DELETE
--      SET NULL), cover_chosen_by (the staff actor, the same text the audit row carries) and cover_chosen_at. A CHECK
--      keeps who / when with every choice. One column per place, so one choice per place; a UNIQUE partial index on
--      cover_photo_id (a photo shows one place: place_photo.destination_id) also serves the clear trigger's lookup.
--      Why not a photo_kind value (the AA-1435 pattern): photo_kind holds the photo import sheet's role (country
--      cover, tour cover, article photo); a place choice there would have to refuse a tour's cover or take its role
--      away. A column on the place keeps both, and holds who and when.
--   2. The clear rule, for every writer of place_photo (photo sync, one photo / folder assign, place decisions, the
--      destination match, the place recheck): trigger place_photo_place_cover_clear empties the choice of a place when
--      its chosen photo leaves the place (destination_id changes), is hidden or rejected, or is gone (status leaves
--      'matched'). Photos are never deleted; a delete would SET NULL by the FK.
--   3. shared.v_destination_photos (CIS 200 / 290; owner cis_owner): same columns, names, types and order, same rows.
--      Only the order of a place's photos changes: the chosen photo comes first, then 290's order (hand matches, file
--      name). fill_destination_covers, the destination match preview, the tour sync check place_cover_of_its_photo,
--      the pool cover chain (services/photos/covers.py) and catalog.v_destination_photo read this view live, so the
--      refill writes the chosen photo and never moves it.
--   4. Register 562.
--
-- Guard. Before the view change (after the new columns) the file hashes every row of the view of the places WITHOUT a
-- choice (290's ROW(...)::text with the position, NULL only where 290's own order is not defined) and refuses to commit
-- when the same rows read differently afterwards. On the first run no place holds a choice (the column is new), so the
-- whole view answers exactly as before.
--
-- PII (DM-6.1). cover_chosen_by is a staff actor id ("admin:<id>", the value of acp_shared.audit_log.actor for the same
-- change); no traveller or tenant data. DM-7.1: no new table, so no retention row.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): it ALTERs an existing table, adds a
-- constraint and a trigger, and changes a view definition. Migration-only PR (MIG-4), then the code PR. Applied on Dev
-- by Infra Migration Apply when the job tables are idle (ADR 0017a).
--
-- Contract. shared.v_destination_photos / catalog.v_destination_photo keep their columns and rows; only which row is
-- position 1 can change, and only for a place where a person chose one. cover_image_url keeps its meaning.
--
-- Number. 562 is the placeholder tools/github/mig_number.py turns into the CIS main max + 1 at ship (this file,
-- tests/integration/test_aa1452_place_cover_pg.py and docs/implementation-notes/AA-1452.md name it).
--
-- Runner. Like 290 / 555: no SET ROLE; DB Migrate runs cis/ files as cis_owner, the owner of schema shared, of
-- shared.destinations, shared.place_photo and the view. The trigger function runs as the caller (cis_app holds UPDATE on
-- shared.destinations).
--
-- Locks. ALTER TABLE shared.destinations (ACCESS EXCLUSIVE, metadata only: nullable columns, no default; the FK and
-- CHECK validate ~9k rows of NULL), the FK takes SHARE ROW EXCLUSIVE on shared.place_photo, CREATE TRIGGER on
-- place_photo, one CREATE OR REPLACE VIEW. All held until COMMIT, milliseconds. lock_timeout 10s: fail fast, re-run when
-- idle. Idempotent (IF NOT EXISTS, guarded constraint, CREATE OR REPLACE, ON CONFLICT DO NOTHING), one transaction,
-- self-registering.
--
-- Rollback (a new forward migration, after the code PR is reverted): CREATE OR REPLACE shared.v_destination_photos with
-- 290's statement, DROP TRIGGER place_photo_place_cover_clear, DROP FUNCTION shared.clear_place_cover_choice(), then
-- (contract) ALTER TABLE shared.destinations DROP the three columns.

BEGIN;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
    IF to_regclass('shared.v_destination_photos') IS NULL OR to_regclass('shared.place_photo') IS NULL THEN
        RAISE EXCEPTION 'migration 562: shared.v_destination_photos / shared.place_photo missing (apply 290 first)';
    END IF;
END $$;

-- ── 1. The hand-made choice on the place ───────────────────────────────────────────────────────────────────────────
ALTER TABLE shared.destinations
    ADD COLUMN IF NOT EXISTS cover_photo_id uuid REFERENCES shared.place_photo (id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS cover_chosen_by text,
    ADD COLUMN IF NOT EXISTS cover_chosen_at timestamptz;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'destinations_cover_choice_check'
                      AND conrelid = 'shared.destinations'::regclass) THEN
        ALTER TABLE shared.destinations ADD CONSTRAINT destinations_cover_choice_check
            CHECK (cover_photo_id IS NULL OR (cover_chosen_by IS NOT NULL AND cover_chosen_at IS NOT NULL
                                              AND char_length(cover_chosen_by) <= 64));
    END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS destinations_cover_photo_uidx
    ON shared.destinations (cover_photo_id) WHERE cover_photo_id IS NOT NULL;

COMMENT ON COLUMN shared.destinations.cover_photo_id IS
    'AA-1452 (CIS 562): the photo staff chose as this place''s cover (services/photos/place_cover.py); first in '
    'shared.v_destination_photos, so the automatic refill keeps it. Emptied when the photo leaves the place, is hidden '
    'or is gone (trigger place_photo_place_cover_clear). NULL: the automatic order.';
COMMENT ON COLUMN shared.destinations.cover_chosen_by IS
    'AA-1452 (CIS 562): the staff actor who chose cover_photo_id (the audit row''s actor).';
COMMENT ON COLUMN shared.destinations.cover_chosen_at IS 'AA-1452 (CIS 562): when cover_photo_id was chosen.';

-- ── Guard, before: the rows of every place without a chosen cover (all of them on the first run) ─────────────────
DO $$
BEGIN
    PERFORM set_config('aa.m562_before', (
        SELECT count(*)::text || ':' || coalesce(md5(string_agg(g.r, ',' ORDER BY g.r)), '')
          FROM (SELECT ROW(v.destination_id, v.photo_id, v.path, v.place_label, v.tour_id, v.match_source,
                           CASE WHEN count(*) OVER (PARTITION BY v.destination_id, p.match_source = 'manual',
                                                    p.file_name) = 1
                                THEN v.position END)::text AS r
                  FROM shared.v_destination_photos v
                  JOIN shared.place_photo p ON p.id = v.photo_id
                 WHERE NOT EXISTS (SELECT 1 FROM shared.destinations d
                                    WHERE d.id = v.destination_id AND d.cover_photo_id IS NOT NULL)) g), true);
END $$;

-- ── 2. The clear rule: a chosen photo that leaves the place, is hidden or gone is no longer its cover ───────────────
CREATE OR REPLACE FUNCTION shared.clear_place_cover_choice() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $fn$
BEGIN
    UPDATE shared.destinations
       SET cover_photo_id = NULL, cover_chosen_by = NULL, cover_chosen_at = NULL
     WHERE cover_photo_id = NEW.id;
    RETURN NULL;
END
$fn$;
COMMENT ON FUNCTION shared.clear_place_cover_choice() IS
    'AA-1452 (CIS 562): empties a place''s cover choice when its photo leaves the place or stops being matched.';

DROP TRIGGER IF EXISTS place_photo_place_cover_clear ON shared.place_photo;
CREATE TRIGGER place_photo_place_cover_clear
    AFTER UPDATE OF destination_id, status ON shared.place_photo
    FOR EACH ROW
    WHEN (OLD.destination_id IS DISTINCT FROM NEW.destination_id
          OR (OLD.status = 'matched' AND NEW.status IS DISTINCT FROM 'matched'))
    EXECUTE FUNCTION shared.clear_place_cover_choice();

-- ── 3. The place photo read view, a chosen cover first ─────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW shared.v_destination_photos AS
SELECT p.destination_id, p.id AS photo_id, '/content/photos/' || COALESCE(c.id, p.id)::text AS path, p.place_label,
       p.tour_id, p.width, p.height, p.match_source, p.updated_at,
       row_number() OVER (PARTITION BY p.destination_id
                          ORDER BY (ch.id IS NOT NULL) DESC, (p.match_source = 'manual') DESC, p.file_name)
           AS position
  FROM shared.place_photo p
  LEFT JOIN shared.destinations ch ON ch.id = p.destination_id AND ch.cover_photo_id = p.id
  LEFT JOIN LATERAL (
        SELECT q.id FROM shared.place_photo q
         WHERE q.sha256 = p.sha256 AND q.status = 'matched' AND q.s3_key_large IS NOT NULL
         ORDER BY q.created_at, q.id LIMIT 1) c ON p.sha256 IS NOT NULL
 WHERE p.status = 'matched' AND p.destination_id IS NOT NULL AND p.s3_key_large IS NOT NULL;
COMMENT ON VIEW shared.v_destination_photos IS 'AA-708 — matched AA photos per place. AA-995 (290): path names the '
    'canonical row of the same file (sha256). AA-1452 (562): the photo staff chose as the place''s cover '
    '(destinations.cover_photo_id) comes first.';

-- ── Guard, after ──────────────────────────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    v_after text;
BEGIN
    SELECT count(*)::text || ':' || coalesce(md5(string_agg(g.r, ',' ORDER BY g.r)), '')
      INTO v_after
      FROM (SELECT ROW(v.destination_id, v.photo_id, v.path, v.place_label, v.tour_id, v.match_source,
                       CASE WHEN count(*) OVER (PARTITION BY v.destination_id, p.match_source = 'manual',
                                                p.file_name) = 1
                            THEN v.position END)::text AS r
              FROM shared.v_destination_photos v
              JOIN shared.place_photo p ON p.id = v.photo_id
             WHERE NOT EXISTS (SELECT 1 FROM shared.destinations d
                                WHERE d.id = v.destination_id AND d.cover_photo_id IS NOT NULL)) g;
    IF v_after IS DISTINCT FROM current_setting('aa.m562_before', true) THEN
        RAISE EXCEPTION 'migration 562: shared.v_destination_photos changed for places without a chosen cover (% -> %)',
            current_setting('aa.m562_before', true), v_after;
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('562', now(), 'AA-1452: a place''s cover chosen by staff (destinations.cover_photo_id, by, at), cleared when '
                      'the photo leaves the place; first in shared.v_destination_photos so the refill keeps it')
ON CONFLICT (version) DO NOTHING;

COMMIT;
