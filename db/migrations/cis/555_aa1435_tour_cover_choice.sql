-- Migration 555: AA-1435 (S315, step 8 of the one tour workspace) — the cover photo staff choose for a tour from its
-- own Drive photos is the cover every consumer serves.
--
-- Why. A sheet tour's cover is position 1 of shared.v_tour_photos: today the first of its matched photos by file name
-- (290's order), so no tour has a hand-picked cover, and when stock photos are hidden the next file by name becomes the
-- cover without anyone choosing it. The choice already has a home: shared.place_photo.photo_kind = 'tour_cover' (CIS
-- 528, the photo import sheet's "tour cover"; one per tour by place_photo_one_tour_cover_idx), kept by the photo sync
-- while the photo stays on that tour and cleared when it moves or is rejected. The view ignores it. The code PR adds a
-- "Set as cover" button (with undo) on the tour editor and on Content › Photos › Tours that writes that column; this file
-- makes the view serve it.
--
-- What:
--   1. shared.v_tour_photos (CIS 200 / 290 / 505; owner cis_owner): same columns, names, types and order, same rows.
--      Only the order of a tour's Drive photos changes: the photo with photo_kind 'tour_cover' comes first among them,
--      then 290's order. A hand-made tour keeps its picks first (505: its cover is raw_tours.manual_facts.cover_photo,
--      chosen in the content workspace), so a tour_cover row of a hand-made tour follows its picks.
--      The catalog views (catalog.v_tour cover_photo_path / photo_count, catalog.v_tour_photo, catalog.v_tenant_tour_v1
--      through v_tour), the pool cover chain (services/photos/covers.py level 1), the photo coverage counts and the tour
--      sync checks read this view live, so a chosen cover reaches TripPlanner, the agency pool and Booking with no
--      consumer change (TripPlanner's page cache is told by the code PR: one tripplanner_purge catalog_text notice).
--   2. Register 555.
--
-- Guard. Before the view change the file hashes every row of the view of the tours WITHOUT a chosen cover (505's
-- ROW(...)::text with the position, NULL only where 290's own order is not defined) and refuses to commit when the same
-- rows read differently afterwards. On Dev no photo holds 'tour_cover' yet (S313 inventory: 0 of 1,014 tours), so the
-- whole view answers exactly as before.
--
-- PII (DM-6.1). None: photo ids and positions. DM-7.1: no new table, so no retention row.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a view definition change. Migration-only PR
-- (MIG-4), then the code PR. Applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a).
--
-- Contract. catalog.tour.v1 / catalog.v_tour_photo keep their columns and rows; only which row is the cover can change,
-- and only for a tour where a person chose one.
--
-- Number. 555 is the placeholder tools/github/mig_number.py turns into the CIS main max + 1 at ship (this file,
-- tests/integration/test_aa1435_tour_cover_pg.py and docs/implementation-notes/AA-1435.md name it).
--
-- Runner. Like 290 / 505 (lesson S253): no SET ROLE; DB Migrate runs cis/ files as cis_owner, the owner of schema
-- shared and of the view; raw_tours' policy raw_tours_cis_owner_all lets the view owner read every row.
--
-- Locks. One CREATE OR REPLACE VIEW (ACCESS EXCLUSIVE on shared.v_tour_photos until COMMIT; catalog reads wait
-- milliseconds). lock_timeout 10s: fail fast, re-run when idle. Idempotent (CREATE OR REPLACE with the same statement,
-- ON CONFLICT DO NOTHING), one transaction, self-registering.
--
-- Rollback (a new forward migration, after the code PR is reverted): CREATE OR REPLACE shared.v_tour_photos with 505's
-- statement. The choices stay in place_photo.photo_kind, unread by the view.

BEGIN;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
    IF to_regprocedure('shared.manual_tour_photo_ids(jsonb)') IS NULL THEN
        RAISE EXCEPTION 'migration 555: shared.manual_tour_photo_ids(jsonb) missing (apply 505 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'shared'
                      AND table_name = 'place_photo' AND column_name = 'photo_kind') THEN
        RAISE EXCEPTION 'migration 555: shared.place_photo.photo_kind missing (apply 528 first)';
    END IF;
END $$;

-- ── Guard, before: the rows of every tour without a chosen cover ─────────────────────────────────────────────────
DO $$
BEGIN
    PERFORM set_config('aa.m555_before', (
        SELECT count(*)::text || ':' || coalesce(md5(string_agg(g.r, ',' ORDER BY g.r)), '')
          FROM (SELECT ROW(v.tour_id, v.photo_id, v.path, v.place_label, v.destination_id, v.match_source,
                           CASE WHEN count(*) OVER (PARTITION BY v.tour_id, p.match_source = 'manual', p.file_name) = 1
                                THEN v.position END)::text AS r
                  FROM shared.v_tour_photos v
                  JOIN shared.place_photo p ON p.id = v.photo_id
                 WHERE NOT EXISTS (SELECT 1 FROM shared.place_photo c
                                    WHERE c.tour_id = v.tour_id AND c.photo_kind = 'tour_cover'
                                      AND c.status = 'matched' AND c.s3_key_large IS NOT NULL)) g), true);
END $$;

-- ── 1. The tour photo read view, a chosen cover first among the tour's Drive photos ─────────────────────────────
CREATE OR REPLACE VIEW shared.v_tour_photos AS
WITH picks AS MATERIALIZED (
    SELECT DISTINCT ON (rt.tour_id, COALESCE(p.sha256, p.id::text))
           rt.tour_id, p.id AS photo_id, COALESCE(p.sha256, p.id::text) AS file_key, p.sha256, p.place_label,
           p.destination_id, p.width, p.height, p.updated_at, p.file_name, pk.day_n, pk.photo_n
      FROM silver_aa_internal.raw_tours rt
     CROSS JOIN LATERAL shared.manual_tour_photo_ids(rt.manual_facts) pk
      JOIN shared.place_photo p ON p.id = pk.photo_id
     WHERE rt.entry_origin = 'manual' AND rt.manual_facts IS NOT NULL
       AND p.status = 'matched' AND p.s3_key_large IS NOT NULL
     ORDER BY rt.tour_id, COALESCE(p.sha256, p.id::text), pk.day_n, pk.photo_n
),
photo_rows AS (
    SELECT k.tour_id, k.photo_id, COALESCE(c.id, k.photo_id) AS canon_id, k.place_label, k.destination_id, k.width,
           k.height, 'manual'::text AS match_source, k.updated_at, k.file_name, 0 AS grp, k.day_n, k.photo_n,
           false AS chosen
      FROM picks k
      LEFT JOIN LATERAL (
            SELECT q.id FROM shared.place_photo q
             WHERE q.sha256 = k.sha256 AND q.status = 'matched' AND q.s3_key_large IS NOT NULL
             ORDER BY q.created_at, q.id LIMIT 1) c ON k.sha256 IS NOT NULL
    UNION ALL
    SELECT p.tour_id, p.id, COALESCE(c.id, p.id), p.place_label, p.destination_id, p.width, p.height, p.match_source,
           p.updated_at, p.file_name, 1, NULL::bigint, NULL::bigint, p.photo_kind IS NOT DISTINCT FROM 'tour_cover'
      FROM shared.place_photo p
      LEFT JOIN LATERAL (
            SELECT q.id FROM shared.place_photo q
             WHERE q.sha256 = p.sha256 AND q.status = 'matched' AND q.s3_key_large IS NOT NULL
             ORDER BY q.created_at, q.id LIMIT 1) c ON p.sha256 IS NOT NULL
     WHERE p.status = 'matched' AND p.tour_id IS NOT NULL AND p.s3_key_large IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM picks k
                        WHERE k.tour_id = p.tour_id AND k.file_key = COALESCE(p.sha256, p.id::text))
)
SELECT r.tour_id, r.photo_id, '/content/photos/' || r.canon_id::text AS path, r.place_label,
       r.destination_id, r.width, r.height, r.match_source, r.updated_at,
       row_number() OVER (PARTITION BY r.tour_id
                          ORDER BY r.grp, r.day_n, r.photo_n, r.chosen DESC, (r.match_source = 'manual') DESC,
                                   r.file_name)
           AS position
  FROM photo_rows r;
COMMENT ON VIEW shared.v_tour_photos IS 'AA-708 — matched AA photos per tour (read contract for TripPlanner / portal / '
    'AA-Booking). AA-995 (290): path names the canonical row of the same file (sha256). AA-1181 (505): a hand-made '
    'tour also lists the library photos staff picked for it (raw_tours.manual_facts cover_photo, then days[].photos), '
    'first, once per file, with match_source manual. AA-1435 (555): the Drive photo staff chose as the tour''s '
    'cover (place_photo.photo_kind tour_cover) comes first among the tour''s Drive photos.';

-- ── Guard, after ──────────────────────────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    v_after text;
BEGIN
    SELECT count(*)::text || ':' || coalesce(md5(string_agg(g.r, ',' ORDER BY g.r)), '')
      INTO v_after
      FROM (SELECT ROW(v.tour_id, v.photo_id, v.path, v.place_label, v.destination_id, v.match_source,
                       CASE WHEN count(*) OVER (PARTITION BY v.tour_id, p.match_source = 'manual', p.file_name) = 1
                            THEN v.position END)::text AS r
              FROM shared.v_tour_photos v
              JOIN shared.place_photo p ON p.id = v.photo_id
             WHERE NOT EXISTS (SELECT 1 FROM shared.place_photo c
                                WHERE c.tour_id = v.tour_id AND c.photo_kind = 'tour_cover'
                                  AND c.status = 'matched' AND c.s3_key_large IS NOT NULL)) g;
    IF v_after IS DISTINCT FROM current_setting('aa.m555_before', true) THEN
        RAISE EXCEPTION 'migration 555: shared.v_tour_photos changed for tours without a chosen cover (% -> %)',
            current_setting('aa.m555_before', true), v_after;
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('555', now(), 'AA-1435: the Drive photo chosen as a tour''s cover (place_photo.photo_kind tour_cover) is '
                           'position 1 of shared.v_tour_photos among the tour''s Drive photos')
ON CONFLICT (version) DO NOTHING;

COMMIT;
