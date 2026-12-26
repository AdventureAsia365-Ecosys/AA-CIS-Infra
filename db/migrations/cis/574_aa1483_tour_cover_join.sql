-- Migration 574: AA-1483 — a read of catalog.v_tour that does not take the cover photo no longer ranks every photo.
-- Speed only: the view gives the same rows and values.
--
-- Why. 566 (as 225 before it) joins shared.v_tour_photos ON tour_id AND position = 1. position is a row_number() over
-- the photos of every tour. The planner cannot see that position = 1 is one row per tour, so it must keep the join and
-- rank all matched photos (4,184 on Dev: 20 ms) also for a keyed read of the title alone. The agency tariff read of
-- AA-Booking does one such lookup per priced plan (13 plans: 270 ms).
--
-- What. The cover side of the join is grouped by tour_id. The grouping proves one row per tour, so the planner removes
-- the join when no cover column is read. max() only picks the value of the one row.
-- Not a LATERAL aggregate per tour, the shape of catalog.v_destination: it makes a keyed read of the cover fast too, but
-- a full read of the view gets 6 to 12 percent slower (numbers: docs/implementation-notes/AA-1483.md).
--
-- Guards (RAISE rolls the file back). Every row reads the same before and after, all columns, content_hash and
-- updated_at included. Exception (566's rule): where two different files tie for position 1 (same order keys, so
-- row_number() may pick either, before this file too), the cover columns and content_hash are left out for that tour;
-- a NOTICE counts those tours. Same column list and types, owner, security_barrier, grants and comment; no CREATE left
-- with catalog_owner.
--
-- PII (DM-6.1). None. DM-7.1: no new table, so no retention row.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a changed view definition. Applied on Dev by
-- Infra Migration Apply when every job table is idle (ADR 0017a). No code needs it; readiness is not raised.
--
-- Runner. DB Migrate runs cis/ files as cis_owner. Never RESET ROLE, no SECURITY DEFINER, no role DDL, no dynamic SQL.
--
-- Locks. CREATE OR REPLACE of one view (ACCESS EXCLUSIVE until COMMIT; reads of v_tour wait for the guard, seconds).
-- lock_timeout 10s: fail fast, re-run when idle. Idempotent, one transaction, self-registering.
--
-- Rollback. A new forward migration with 566's statement of catalog.v_tour (same columns).

BEGIN;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = '566') THEN
        RAISE EXCEPTION 'migration 574: apply 566 first';
    END IF;
    IF (SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'catalog') IS DISTINCT FROM 'cis_owner' THEN
        RAISE EXCEPTION 'migration 574: schema catalog is not owned by cis_owner (apply 245 first)';
    END IF;
END $$;

-- ── Tours whose cover is a tie between different files (as cis_owner: it reads shared.place_photo) ────────────────
DO $$
DECLARE
    tied uuid[];
BEGIN
    WITH v AS MATERIALIZED (
        SELECT t.tour_id, t.path, t.position, t.match_source = 'manual' AS by_hand, p.file_name,
               p.photo_kind IS NOT DISTINCT FROM 'tour_cover' AS chosen
          FROM shared.v_tour_photos t JOIN shared.place_photo p ON p.id = t.photo_id
    )
    SELECT COALESCE(array_agg(DISTINCT a.tour_id), '{}') INTO tied
      FROM v a
      JOIN v b ON b.tour_id = a.tour_id AND b.path <> a.path
              AND (b.by_hand, b.chosen, b.file_name) IS NOT DISTINCT FROM (a.by_hand, a.chosen, a.file_name)
     WHERE a.position = 1;
    PERFORM set_config('aa.m574_tied', tied::text, true);
    IF cardinality(tied) > 0 THEN
        RAISE NOTICE 'migration 574: % tours have two files tied for the cover', cardinality(tied);
    END IF;
END $$;

GRANT CREATE ON SCHEMA catalog TO catalog_owner;
SET LOCAL ROLE catalog_owner;

-- What the closing check compares with (as catalog_owner: only its RLS policy admits rows)
DO $$
DECLARE
    v text;
BEGIN
    PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-000000000000', true);
    SELECT count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '')
      INTO v
      FROM (SELECT md5((CASE WHEN t.tour_id = ANY (current_setting('aa.m574_tied')::uuid[])
                             THEN to_jsonb(t) - ARRAY['cover_photo_path', 'content_hash', 'cover_url_large',
                                                      'cover_url_medium', 'cover_url_small']
                             ELSE to_jsonb(t) END)::text) AS r
              FROM catalog.v_tour t) x;
    PERFORM set_config('aa.m574_rows', v, true);
    PERFORM set_config('app.tenant_id', '', true);
    PERFORM set_config('aa.m574_cols',
           (SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ',' ORDER BY a.attnum)
              FROM pg_attribute a
             WHERE a.attrelid = 'catalog.v_tour'::regclass AND a.attnum > 0 AND NOT a.attisdropped), true);
    PERFORM set_config('aa.m574_meta',
           (SELECT pg_get_userbyid(c.relowner) || ' ' || COALESCE(c.reloptions::text, '') || ' ' || COALESCE(c.relacl::text, '')
                   || ' ' || COALESCE(obj_description(c.oid, 'pg_class'), '')
              FROM pg_class c WHERE c.oid = 'catalog.v_tour'::regclass), true);
END $$;

-- ── Tours: 566's statement, the cover join provably one row per tour ──────────────────────────────────────────────
CREATE OR REPLACE VIEW catalog.v_tour WITH (security_barrier = true) AS
WITH enriched AS (
    SELECT l.*,
           cover.path AS cover_photo_path,
           cover.url_large AS cover_url_large, cover.url_medium AS cover_url_medium,
           cover.url_small AS cover_url_small,
           COALESCE(photos.n, 0) AS photo_count,
           photos.last_update AS photos_updated_at,
           COALESCE(
               substring(lower(l.duration) FROM '(\d+)\s*-?\s*days?')::int,
               -- 289: the highest day a canonical heading covers (day_parse.day_range)
               (SELECT max(CASE WHEN m[2] IS NOT NULL AND (m[2])::int > (m[1])::int
                                     AND (m[2])::int <= (m[1])::int + 14
                                THEN (m[2])::int ELSE (m[1])::int END)
                  FROM regexp_matches(l.aa_itineraries,
                                      '(?:^|\n)Days?\s+(\d+)(?:[ \t]*(?:[-–]|to)[ \t]*(\d{1,3}))?\s+—', 'g') AS m)
           ) AS duration_days
      FROM catalog._live_tour l
      -- AA-1483: keep the GROUP BY. position = 1 already is one row per tour, but only the grouping proves it to the
      -- planner, which then drops this join (a ranking of the photos of every tour) when no cover column is read.
      LEFT JOIN (
          SELECT c.tour_id, max(c.path) AS path, max(c.url_large) AS url_large, max(c.url_medium) AS url_medium,
                 max(c.url_small) AS url_small
            FROM shared.v_tour_photos c
           WHERE c.position = 1
           GROUP BY c.tour_id
      ) cover ON cover.tour_id = l.tour_id
      LEFT JOIN LATERAL (
          SELECT count(*) AS n, max(p.updated_at) AS last_update
            FROM shared.v_tour_photos p
           WHERE p.tour_id = l.tour_id
      ) photos ON true
)
SELECT 'cis'::text                AS source_system,
       e.source_id,
       e.tour_id,
       e.source_version,
       e.sku,
       trim(BOTH '-' FROM left(regexp_replace(lower(e.aa_name || ' ' || COALESCE(e.country, '')),
                                              '[^a-z0-9]+', '-', 'g'), 80))
           || '-' || left(replace(e.source_id, '-', ''), 8) AS slug,
       e.aa_name                  AS title,
       e.aa_subtitle              AS subtitle,
       e.aa_summary               AS summary,
       e.aa_description           AS description,
       e.aa_highlights            AS highlights,
       e.country,
       e.duration                 AS duration_raw,
       e.duration_days,
       e.activities,
       e.inclusions,
       e.exclusions,
       e.best_time_to_go,
       e.group_size,
       e.lifecycle_stage::text    AS lifecycle_stage,
       e.aa_itineraries           AS itinerary_text,
       e.cover_photo_path,
       e.photo_count,
       e.published_at,
       -- 273: published_at is the first publish (a rewrite keeps it); the Master row's updated_at records the
       -- rewrite. Still not a change cursor (catalog.tour.v1): consumers diff content_hash.
       GREATEST(e.published_at, e.master_updated_at, e.photos_updated_at) AS updated_at,
       md5(jsonb_build_array(
           e.aa_name, e.aa_subtitle, e.aa_summary, e.aa_description, e.aa_highlights, e.aa_itineraries,
           e.country, e.duration, e.activities, e.inclusions, e.exclusions, e.best_time_to_go,
           e.group_size, e.lifecycle_stage::text, e.sku, e.cover_photo_path
       )::text)                   AS content_hash,
       -- 359 (AA-1040): when the served Master text last changed — the Master row's updated_at (moved only by a
       -- Master publish / promote, 273), else the first publish. Photos do not move it (updated_at above does).
       COALESCE(e.master_updated_at, e.published_at) AS text_updated_at,
       -- 566 (AA-1480), appended: the cover's final URLs. Not in content_hash: a switch of the photo host is no
       -- change of the tour.
       e.cover_url_large,
       e.cover_url_medium,
       e.cover_url_small
  FROM enriched e;

-- ── Closing checks ────────────────────────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    v text;
BEGIN
    PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-000000000000', true);
    SELECT count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '')
      INTO v
      FROM (SELECT md5((CASE WHEN t.tour_id = ANY (current_setting('aa.m574_tied')::uuid[])
                             THEN to_jsonb(t) - ARRAY['cover_photo_path', 'content_hash', 'cover_url_large',
                                                      'cover_url_medium', 'cover_url_small']
                             ELSE to_jsonb(t) END)::text) AS r
              FROM catalog.v_tour t) x;
    PERFORM set_config('app.tenant_id', '', true);
    IF v IS DISTINCT FROM current_setting('aa.m574_rows') THEN
        RAISE EXCEPTION 'migration 574: catalog.v_tour changed (% -> %)', current_setting('aa.m574_rows'), v;
    END IF;
    IF (SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ',' ORDER BY a.attnum)
              FROM pg_attribute a
             WHERE a.attrelid = 'catalog.v_tour'::regclass AND a.attnum > 0 AND NOT a.attisdropped)
       IS DISTINCT FROM current_setting('aa.m574_cols') THEN
        RAISE EXCEPTION 'migration 574: the columns of catalog.v_tour changed';
    END IF;
    IF (SELECT pg_get_userbyid(c.relowner) || ' ' || COALESCE(c.reloptions::text, '') || ' ' || COALESCE(c.relacl::text, '')
                   || ' ' || COALESCE(obj_description(c.oid, 'pg_class'), '')
              FROM pg_class c WHERE c.oid = 'catalog.v_tour'::regclass)
       IS DISTINCT FROM current_setting('aa.m574_meta') THEN
        RAISE EXCEPTION 'migration 574: owner, options, grants or comment of catalog.v_tour changed';
    END IF;
END $$;

SET LOCAL ROLE cis_owner;
REVOKE CREATE ON SCHEMA catalog FROM catalog_owner;

DO $$
BEGIN
    IF has_schema_privilege('catalog_owner', 'catalog', 'CREATE') THEN
        RAISE EXCEPTION 'migration 574: catalog_owner still has CREATE on schema catalog';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('574', now(), 'AA-1483: catalog.v_tour drops the cover join when no cover column is read (same rows and values)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
