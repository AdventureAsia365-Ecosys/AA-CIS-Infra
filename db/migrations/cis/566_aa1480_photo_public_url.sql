-- Migration 566: AA-1480 slice 2a (root docs/architecture/photo-delivery.md sections 3 and 4) — CIS publishes the final URL
-- of every photo size, built in one place, behind one setting. No behaviour change: the setting is seeded cis_api.
--
-- Why. The photo views hand out a path (/content/photos/<id>) and every app puts the CIS API host in front of it, so all
-- AA photos break when the CIS API is down, although the files sit on the photos CDN (CloudFront over private S3).
--
-- What, Part A (schema shared; the conftest replay runs it):
--   1. Setting cis.photos.public_host (enum cis_api | cdn, default cis_api, platform scope, single approval), with its
--      EN + VI guide (seed block below, read by scripts/settings/gen_compiled_defaults.py).
--   2. shared.v_photo_public_host: one row, the value in force (newest approved platform row in force, else the
--      definition default, else cis_api), the 435 pattern.
--   3. shared.photo_public_url(photo_id, size, s3_key_large, s3_key_medium, s3_key_small, sha256, public_host): the only
--      SQL that builds a photo URL. IMMUTABLE, no table read. cis_api: <CIS API>/content/photos/<id>?size=<size>, what
--      the apps build today. cdn: <CDN>/<slug>/<file>?v=<sha256[:12]>, what that route redirects to (medium falls back
--      to large, services/photos/sync.py SIZE_FALLBACK / cdn_url); a photo with no file of the size, or a key the CDN
--      cannot reach as is, keeps the CIS route URL. Any other size, original included: NULL.
--   4. shared.v_tour_photos (555) and shared.v_destination_photos (562): same statement, url_large / url_medium /
--      url_small appended, of the canonical row that path names.
-- Part B (schema catalog, the X1 S22 recipe):
--   5. catalog.v_tour_photo (253) and catalog.v_destination_photo (225) append url_large / url_medium / url_small;
--      catalog.v_tour (359) and catalog.v_destination (279) append cover_url_large / cover_url_medium / cover_url_small.
--      A place cover typed by hand (not a /content/photos/ URL) is passed as is, in every size.
--   6. Register 566.
--
-- Why the function takes the row's values and reads no table (the design page had (photo_id, size)). PostgreSQL runs a
-- function called in a view as the querying role, not as the view owner: booking and tripplanner may not read
-- shared.place_photo or the settings, and a SECURITY DEFINER routine in shared is refused by MIG-6 (CIS 245). The views
-- read the tables as cis_owner and hand the values over. EXECUTE stays with PUBLIC, as shared.manual_tour_photo_ids (505).
--
-- Cost. A reader that does not select the new columns pays nothing: the planner drops the unused join on the primary key
-- and the unused outputs.
--
-- Guards (RAISE rolls the whole file back). The rows of the four catalog and two shared views read the same before and
-- after without the new columns (a position only where the order is defined, 555's rule; v_tour without the cover path
-- and content_hash, which follow such a tie); while the value in force is cis_api every URL is the CIS host + path +
-- ?size=; exact column lists, owner, security_barrier, grants, and no CREATE left with catalog_owner.
--
-- PII (DM-6.1). None. DM-7.1: no new table, so no retention row.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): changed view definitions and a config row.
-- Applied on Dev by Infra Migration Apply when every job table is idle (ADR 0017a). It ships with the setting's reader
-- (services/photos/policy.py), not alone: the Settings Lint refuses a seed without a reader. That code needs nothing of
-- this file (compiled default cis_api), so either order is safe and readiness is not raised.
--
-- Contract. catalog.tour.v1 and the photo / destination views only append columns; no row or existing value changes.
--
-- Runner. DB Migrate runs cis/ files as cis_owner. Never RESET ROLE, no SECURITY DEFINER, no role DDL, no dynamic SQL.
--
-- Locks. CREATE OR REPLACE of six views (ACCESS EXCLUSIVE until COMMIT; catalog reads wait for the guards, seconds).
-- lock_timeout 10s: fail fast, re-run when idle. Idempotent, one transaction, self-registering.
--
-- Rollback. To stop handing out CDN URLs, set cis.photos.public_host back to cis_api. To remove the columns: revert the
-- readers, then a new forward migration drops and re-creates the six views (555, 562, 359, 279, 253, 225) and drops the
-- function, the host view and the setting.

BEGIN;
SET LOCAL lock_timeout = '10s';

-- ── Part A: schema shared ─────────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF to_regprocedure('shared.manual_tour_photo_ids(jsonb)') IS NULL
       OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'shared'
                         AND table_name = 'destinations' AND column_name = 'cover_photo_id') THEN
        RAISE EXCEPTION 'migration 566: apply 505, 555 and 562 first';
    END IF;
END $$;

-- ── Guard, before ─────────────────────────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    v text;
BEGIN
    SELECT string_agg(g.n || ':' || g.h, ' ' ORDER BY g.n)
      INTO v
      FROM (SELECT 'tour' AS n, count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '') AS h
              FROM (SELECT ROW(v.tour_id, v.photo_id, v.path, v.place_label, v.destination_id, v.width, v.height,
                               v.match_source, v.updated_at,
                               CASE WHEN count(*) OVER (PARTITION BY v.tour_id, p.match_source = 'manual',
                                                        p.file_name) = 1 THEN v.position END)::text AS r
                      FROM shared.v_tour_photos v JOIN shared.place_photo p ON p.id = v.photo_id) x
            UNION ALL
            SELECT 'place', count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '')
              FROM (SELECT ROW(v.destination_id, v.photo_id, v.path, v.place_label, v.tour_id, v.width, v.height,
                               v.match_source, v.updated_at,
                               CASE WHEN count(*) OVER (PARTITION BY v.destination_id, p.match_source = 'manual',
                                                        p.file_name) = 1 THEN v.position END)::text AS r
                      FROM shared.v_destination_photos v JOIN shared.place_photo p ON p.id = v.photo_id) x) g;
    PERFORM set_config('aa.m566_shared', v, true);
END $$;

-- ── 1. The setting ────────────────────────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.photos.public_host", "app": "cis", "area": "content", "label": "Photo links: where apps load AA photos from", "description": "Which address the photo links handed to the other apps point at. cis_api: the CIS API photo route, which forwards to the photo CDN (photos stop loading when the CIS API is down). cdn: the photo CDN file itself (photos keep loading when the CIS API is down). Both kinds of link keep working whatever the value is. Read by the photo and catalog views (shared.v_photo_public_host) and through services/photos/policy.py. Keep cis_api while the photo CDN is switched off (PHOTO_CDN_BASE=off).", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["cis_api", "cdn"], "default_value": "cis_api", "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Where the trip planner, Booking and the agency pages load AA photos from: through the CIS API, or straight from the photo CDN.", "raise": "This is a choice, not a number. Choosing cdn makes the photo links point straight at the photo CDN, so photos keep loading while the CIS API is down.", "lower": "Choosing cis_api sends every photo link through the CIS API first, as before; photos stop loading while the CIS API is down.", "when": "Choose cdn once every app reads the new photo links. Go back to cis_api if photos fail to load from the CDN.", "example": "With the default cis_api, a tour cover opens through the CIS API; with cdn, the same cover opens straight from the photo CDN. A page that is already open keeps its links until it reloads."}, "vi": {"what": "Trình lập chuyến đi, Booking và các trang đại lý tải ảnh AA từ đâu: qua CIS API, hay thẳng từ CDN ảnh.", "raise": "Đây là một lựa chọn, không phải con số. Chọn cdn thì link ảnh trỏ thẳng tới CDN ảnh, nên ảnh vẫn hiện khi CIS API ngừng.", "lower": "Chọn cis_api thì mọi link ảnh đi qua CIS API trước, như cũ; ảnh không hiện khi CIS API ngừng.", "when": "Chọn cdn khi mọi ứng dụng đã đọc link ảnh mới. Quay lại cis_api nếu ảnh không tải được từ CDN.", "example": "Với mặc định cis_api, ảnh bìa tour mở qua CIS API; với cdn, cùng ảnh bìa đó mở thẳng từ CDN ảnh. Trang đang mở giữ link cũ tới khi tải lại."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.setting_definition
                    WHERE key = 'cis.photos.public_host' AND app = 'cis' AND value_type = 'enum' AND enforced
                      AND default_value = '"cis_api"'::jsonb AND allowed_values = '["cis_api", "cdn"]'::jsonb
                      AND shared.setting_guide_complete(guide)) THEN
        RAISE EXCEPTION 'migration 566: cis.photos.public_host is not the row of this file';
    END IF;
END $$;

-- ── 2. The value in force ─────────────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW shared.v_photo_public_host AS
SELECT COALESCE((SELECT sv.value #>> '{}'
                   FROM shared.setting_value sv
                  WHERE sv.key = 'cis.photos.public_host' AND sv.tenant_id IS NULL AND sv.status = 'approved'
                    AND sv.effective_from <= now()
                  ORDER BY sv.effective_from DESC, sv.version DESC
                  LIMIT 1),
                (SELECT d.default_value #>> '{}' FROM shared.setting_definition d
                  WHERE d.key = 'cis.photos.public_host'),
                'cis_api') AS public_host;
COMMENT ON VIEW shared.v_photo_public_host IS
    'AA-1480 (CIS 566): one row, the value in force of the setting cis.photos.public_host (cis_api or cdn), for the photo '
    'views. Python code reads it through shared.settings.';
REVOKE ALL ON shared.v_photo_public_host FROM PUBLIC, cis_app;
GRANT SELECT ON shared.v_photo_public_host TO cis_app;

-- ── 3. The one SQL builder of a photo URL ─────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION shared.photo_public_url(photo_id uuid, size text, s3_key_large text, s3_key_medium text,
                                                   s3_key_small text, sha256 text, public_host text)
    RETURNS text
    LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = pg_catalog
AS $fn$
    SELECT CASE
             WHEN size IS NULL OR size NOT IN ('large', 'medium', 'small') THEN NULL
             WHEN public_host = 'cdn' AND k.s3_key ~ '^photos/[A-Za-z0-9_.~/-]+$'
             THEN 'https://img.lumiguides.it.com/' || substr(k.s3_key, 8)
                  || CASE WHEN sha256 <> '' THEN '?v=' || left(sha256, 12) ELSE '' END
             ELSE 'https://api-cis.lumiguides.it.com/content/photos/' || photo_id::text || '?size=' || size
           END
      FROM (SELECT CASE size WHEN 'large' THEN s3_key_large
                             WHEN 'medium' THEN COALESCE(s3_key_medium, s3_key_large)
                             WHEN 'small' THEN s3_key_small END AS s3_key) k
$fn$;
COMMENT ON FUNCTION shared.photo_public_url(uuid, text, text, text, text, text, text) IS
    'AA-1480 (CIS 566): the public URL of one photo size (large, medium, small) for a photo host (shared.v_photo_public_host): '
    'cdn = the photos CDN file, else the CIS route /content/photos/<id>. NULL for another size (an original is never '
    'handed out). Reads no table: it runs as the role that queries the view.';

-- ── 4. The two photo read views, the URLs appended ────────────────────────────────────────────────────────────────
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
           AS position,
       -- 566 (AA-1480), appended: the final URL of each size, of the canonical row ``path`` names
       shared.photo_public_url(r.canon_id, 'large', f.s3_key_large, f.s3_key_medium, f.s3_key_small, f.sha256,
                               h.public_host) AS url_large,
       shared.photo_public_url(r.canon_id, 'medium', f.s3_key_large, f.s3_key_medium, f.s3_key_small, f.sha256,
                               h.public_host) AS url_medium,
       shared.photo_public_url(r.canon_id, 'small', f.s3_key_large, f.s3_key_medium, f.s3_key_small, f.sha256,
                               h.public_host) AS url_small
  FROM photo_rows r
  LEFT JOIN shared.place_photo f ON f.id = r.canon_id
 CROSS JOIN shared.v_photo_public_host h;
COMMENT ON VIEW shared.v_tour_photos IS 'AA-708 — matched AA photos per tour (read contract for TripPlanner / portal / '
    'AA-Booking). AA-995 (290): path names the canonical row of the same file (sha256). AA-1181 (505): a hand-made '
    'tour also lists the library photos staff picked for it (raw_tours.manual_facts cover_photo, then days[].photos), '
    'first, once per file, with match_source manual. AA-1435 (555): the Drive photo staff chose as the tour''s '
    'cover (place_photo.photo_kind tour_cover) comes first among the tour''s Drive photos. AA-1480 (566): url_large, '
    'url_medium, url_small are the final URLs of the file path names; use them as is.';

CREATE OR REPLACE VIEW shared.v_destination_photos AS
SELECT p.destination_id, p.id AS photo_id, '/content/photos/' || COALESCE(c.id, p.id)::text AS path, p.place_label,
       p.tour_id, p.width, p.height, p.match_source, p.updated_at,
       row_number() OVER (PARTITION BY p.destination_id
                          ORDER BY (ch.id IS NOT NULL) DESC, (p.match_source = 'manual') DESC, p.file_name)
           AS position,
       -- 566 (AA-1480), appended: the final URL of each size, of the canonical row ``path`` names
       shared.photo_public_url(f.id, 'large', f.s3_key_large, f.s3_key_medium, f.s3_key_small, f.sha256,
                               h.public_host) AS url_large,
       shared.photo_public_url(f.id, 'medium', f.s3_key_large, f.s3_key_medium, f.s3_key_small, f.sha256,
                               h.public_host) AS url_medium,
       shared.photo_public_url(f.id, 'small', f.s3_key_large, f.s3_key_medium, f.s3_key_small, f.sha256,
                               h.public_host) AS url_small
  FROM shared.place_photo p
  LEFT JOIN shared.destinations ch ON ch.id = p.destination_id AND ch.cover_photo_id = p.id
  LEFT JOIN LATERAL (
        SELECT q.id FROM shared.place_photo q
         WHERE q.sha256 = p.sha256 AND q.status = 'matched' AND q.s3_key_large IS NOT NULL
         ORDER BY q.created_at, q.id LIMIT 1) c ON p.sha256 IS NOT NULL
  LEFT JOIN shared.place_photo f ON f.id = COALESCE(c.id, p.id)
 CROSS JOIN shared.v_photo_public_host h
 WHERE p.status = 'matched' AND p.destination_id IS NOT NULL AND p.s3_key_large IS NOT NULL;
COMMENT ON VIEW shared.v_destination_photos IS 'AA-708 — matched AA photos per place. AA-995 (290): path names the '
    'canonical row of the same file (sha256). AA-1452 (562): the photo staff chose as the place''s cover '
    '(destinations.cover_photo_id) comes first. AA-1480 (566): url_large, url_medium, url_small are the final URLs of the '
    'file path names; use them as is.';

-- ── Guard, after ──────────────────────────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    v text;
BEGIN
    SELECT string_agg(g.n || ':' || g.h, ' ' ORDER BY g.n)
      INTO v
      FROM (SELECT 'tour' AS n, count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '') AS h
              FROM (SELECT ROW(v.tour_id, v.photo_id, v.path, v.place_label, v.destination_id, v.width, v.height,
                               v.match_source, v.updated_at,
                               CASE WHEN count(*) OVER (PARTITION BY v.tour_id, p.match_source = 'manual',
                                                        p.file_name) = 1 THEN v.position END)::text AS r
                      FROM shared.v_tour_photos v JOIN shared.place_photo p ON p.id = v.photo_id) x
            UNION ALL
            SELECT 'place', count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '')
              FROM (SELECT ROW(v.destination_id, v.photo_id, v.path, v.place_label, v.tour_id, v.width, v.height,
                               v.match_source, v.updated_at,
                               CASE WHEN count(*) OVER (PARTITION BY v.destination_id, p.match_source = 'manual',
                                                        p.file_name) = 1 THEN v.position END)::text AS r
                      FROM shared.v_destination_photos v JOIN shared.place_photo p ON p.id = v.photo_id) x) g;
    IF v IS DISTINCT FROM current_setting('aa.m566_shared', true) THEN
        RAISE EXCEPTION 'migration 566: a shared photo view changed (% -> %)', current_setting('aa.m566_shared', true), v;
    END IF;
    IF (SELECT public_host FROM shared.v_photo_public_host) = 'cis_api' AND EXISTS (
        SELECT 1 FROM (SELECT path, url_large, url_medium, url_small FROM shared.v_tour_photos
                       UNION ALL
                       SELECT path, url_large, url_medium, url_small FROM shared.v_destination_photos) p
         WHERE (p.url_large, p.url_medium, p.url_small) IS DISTINCT FROM
               ('https://api-cis.lumiguides.it.com' || p.path || '?size=large',
                'https://api-cis.lumiguides.it.com' || p.path || '?size=medium',
                'https://api-cis.lumiguides.it.com' || p.path || '?size=small')) THEN
        RAISE EXCEPTION 'migration 566: a photo URL is not today''s CIS route URL';
    END IF;
END $$;

-- ── Part B: schema catalog ────────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF (SELECT count(*) FROM shared.schema_versions WHERE version IN ('253', '279', '359')) <> 3 THEN
        RAISE EXCEPTION 'migration 566: apply 253, 279 and 359 first';
    END IF;
    IF (SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'catalog') IS DISTINCT FROM 'cis_owner' THEN
        RAISE EXCEPTION 'migration 566: schema catalog is not owned by cis_owner (apply 245 first)';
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
    SELECT string_agg(g.n || ':' || g.h, ' ' ORDER BY g.n)
      INTO v
      FROM (SELECT 'v_tour' AS n, count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '') AS h
              FROM (SELECT (to_jsonb(t) - ARRAY['cover_photo_path', 'content_hash', 'cover_url_large', 'cover_url_medium', 'cover_url_small'])::text AS r
                      FROM catalog.v_tour t) x
            UNION ALL
            SELECT 'v_destination', count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '')
              FROM (SELECT (to_jsonb(t) - ARRAY['cover_photo_path', 'content_hash', 'cover_url_large', 'cover_url_medium', 'cover_url_small'])::text AS r
                      FROM catalog.v_destination t) x
            UNION ALL
            SELECT 'v_tour_photo', count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '')
              FROM (SELECT (to_jsonb(t) - ARRAY['position', 'url_large', 'url_medium', 'url_small'])::text AS r
                      FROM catalog.v_tour_photo t) x
            UNION ALL
            SELECT 'v_destination_photo', count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '')
              FROM (SELECT (to_jsonb(t) - ARRAY['position', 'url_large', 'url_medium', 'url_small'])::text AS r
                      FROM catalog.v_destination_photo t) x) g;
    PERFORM set_config('aa.m566_catalog', v, true);
    PERFORM set_config('app.tenant_id', '', true);
END $$;

-- ── 5a. Tours: 359's statement, the cover URLs appended ───────────────────────────────────────────────────────────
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
      LEFT JOIN shared.v_tour_photos cover ON cover.tour_id = l.tour_id AND cover.position = 1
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

-- ── 5b. Places: 279's statement, the cover URLs appended ──────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW catalog.v_destination WITH (security_barrier = true) AS
SELECT 'cis'::text      AS source_system,
       d.id::text       AS source_id,
       d.id             AS destination_id,
       d.name,
       d.country,
       d.lat,
       d.lng,
       photos.cover_path AS cover_photo_path,
       d.cover_image_url,
       COALESCE(photos.n, 0) AS photo_count,
       d.created_at,
       GREATEST(d.created_at, d.located_at, photos.last_update) AS updated_at,
       d.geo_status,
       d.located_by,
       d.geo_precision  AS precision,
       -- 256 (appended)
       s.kind           AS shape_kind,
       s.status         AS shape_status,
       s.source         AS shape_source,
       s.length_km::double precision AS length_km,
       COALESCE(s.min_lat, d.lat) AS min_lat,
       COALESCE(s.min_lng, d.lng) AS min_lng,
       COALESCE(s.max_lat, d.lat) AS max_lat,
       COALESCE(s.max_lng, d.lng) AS max_lng,
       s.geom_lo        AS shape_lo,
       -- 279 (appended)
       d.country_iso2,
       -- 566 (AA-1480), appended: the cover's final URLs. A cover a person typed by hand (any URL that is not the
       -- photo route the photo jobs store) is passed as is; else the position-1 photo, the choice of staff first (562).
       CASE WHEN strpos(d.cover_image_url, '/content/photos/') = 0 THEN d.cover_image_url
            ELSE photos.cover_url_large END AS cover_url_large,
       CASE WHEN strpos(d.cover_image_url, '/content/photos/') = 0 THEN d.cover_image_url
            ELSE photos.cover_url_medium END AS cover_url_medium,
       CASE WHEN strpos(d.cover_image_url, '/content/photos/') = 0 THEN d.cover_image_url
            ELSE photos.cover_url_small END AS cover_url_small
  FROM shared.destinations d
  LEFT JOIN geo.place_shape s ON s.destination_id = d.id AND d.geo_precision = 'line'
  LEFT JOIN LATERAL (
      SELECT count(*) AS n, max(p.updated_at) AS last_update,
             (array_agg(p.path) FILTER (WHERE p.position = 1))[1] AS cover_path,
             (array_agg(p.url_large) FILTER (WHERE p.position = 1))[1] AS cover_url_large,
             (array_agg(p.url_medium) FILTER (WHERE p.position = 1))[1] AS cover_url_medium,
             (array_agg(p.url_small) FILTER (WHERE p.position = 1))[1] AS cover_url_small
        FROM shared.v_destination_photos p
       WHERE p.destination_id = d.id
  ) photos ON true;

-- ── 5c. Photos: 253's and 225's statements, the URLs appended ─────────────────────────────────────────────────────
CREATE OR REPLACE VIEW catalog.v_tour_photo WITH (security_barrier = true) AS
SELECT 'cis'::text AS source_system, t.source_id, p.tour_id, p.photo_id, p.path, p.place_label, p.destination_id,
       p.width, p.height, p.position, p.updated_at, p.url_large, p.url_medium, p.url_small
  FROM catalog._live_tour t
  JOIN shared.v_tour_photos p ON p.tour_id = t.tour_id;

CREATE OR REPLACE VIEW catalog.v_destination_photo WITH (security_barrier = true) AS
SELECT p.destination_id, p.photo_id, p.path, p.place_label, p.tour_id, p.width, p.height,
       p.position, p.updated_at, p.url_large, p.url_medium, p.url_small
  FROM shared.v_destination_photos p;

-- ── Closing checks as catalog_owner ───────────────────────────────────────────────────────────────────────────────
DO $$
DECLARE
    v text;
BEGIN
    PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-000000000000', true);
    SELECT string_agg(g.n || ':' || g.h, ' ' ORDER BY g.n)
      INTO v
      FROM (SELECT 'v_tour' AS n, count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '') AS h
              FROM (SELECT (to_jsonb(t) - ARRAY['cover_photo_path', 'content_hash', 'cover_url_large', 'cover_url_medium', 'cover_url_small'])::text AS r
                      FROM catalog.v_tour t) x
            UNION ALL
            SELECT 'v_destination', count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '')
              FROM (SELECT (to_jsonb(t) - ARRAY['cover_photo_path', 'content_hash', 'cover_url_large', 'cover_url_medium', 'cover_url_small'])::text AS r
                      FROM catalog.v_destination t) x
            UNION ALL
            SELECT 'v_tour_photo', count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '')
              FROM (SELECT (to_jsonb(t) - ARRAY['position', 'url_large', 'url_medium', 'url_small'])::text AS r
                      FROM catalog.v_tour_photo t) x
            UNION ALL
            SELECT 'v_destination_photo', count(*)::text || ':' || coalesce(md5(string_agg(x.r, ',' ORDER BY x.r)), '')
              FROM (SELECT (to_jsonb(t) - ARRAY['position', 'url_large', 'url_medium', 'url_small'])::text AS r
                      FROM catalog.v_destination_photo t) x) g;
    IF v IS DISTINCT FROM current_setting('aa.m566_catalog') THEN
        RAISE EXCEPTION 'migration 566: an existing column of a catalog view changed (% -> %)',
            current_setting('aa.m566_catalog'), v;
    END IF;
    PERFORM set_config('app.tenant_id', '', true);
    SELECT string_agg(x.rel || ':' || x.cols, ' ' ORDER BY x.rel) INTO v
      FROM (SELECT c.relname::text AS rel,
                   string_agg(a.attname, ',' ORDER BY a.attnum) FILTER (WHERE a.attnum > c.relnatts - 4) AS cols
              FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
             WHERE c.oid IN ('catalog.v_tour'::regclass, 'catalog.v_destination'::regclass,
                             'catalog.v_tour_photo'::regclass, 'catalog.v_destination_photo'::regclass)
             GROUP BY c.relname) x;
    IF v IS DISTINCT FROM 'v_destination:country_iso2,cover_url_large,cover_url_medium,cover_url_small '
                          'v_destination_photo:updated_at,url_large,url_medium,url_small '
                          'v_tour:text_updated_at,cover_url_large,cover_url_medium,cover_url_small '
                          'v_tour_photo:updated_at,url_large,url_medium,url_small' THEN
        RAISE EXCEPTION 'migration 566: unexpected last columns: %', v;
    END IF;
END $$;

SET LOCAL ROLE cis_owner;
REVOKE CREATE ON SCHEMA catalog FROM catalog_owner;

-- ── Closing checks as cis_owner: owner, barrier, exact consumer grants, the function callable by each consumer ────
DO $$
DECLARE
    bad text;
BEGIN
    SELECT string_agg(c.relname, ', ') INTO bad
      FROM pg_class c
     WHERE c.oid IN ('catalog.v_tour'::regclass, 'catalog.v_destination'::regclass,
                     'catalog.v_tour_photo'::regclass, 'catalog.v_destination_photo'::regclass)
       AND (pg_get_userbyid(c.relowner) <> 'catalog_owner'
            OR NOT COALESCE(c.reloptions, '{}') @> ARRAY['security_barrier=true']
            OR (SELECT string_agg(CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END || ':'
                                  || a.privilege_type, ', ' ORDER BY a.grantee::regrole::text, a.privilege_type)
                  FROM aclexplode(c.relacl) a WHERE a.grantee <> c.relowner)
               IS DISTINCT FROM 'aa_app_user:SELECT, booking:SELECT, tripplanner:SELECT');
    IF bad IS NOT NULL THEN
        RAISE EXCEPTION 'migration 566: owner, security_barrier or grants of % are not as before', bad;
    END IF;
    SELECT string_agg(r, ', ') INTO bad FROM unnest(ARRAY['aa_app_user', 'booking', 'tripplanner', 'cis_app']) r
     WHERE NOT has_function_privilege(r, 'shared.photo_public_url(uuid, text, text, text, text, text, text)', 'EXECUTE');
    IF bad IS NOT NULL THEN
        RAISE EXCEPTION 'migration 566: % cannot run shared.photo_public_url, so its photo reads would fail', bad;
    END IF;
    IF has_schema_privilege('catalog_owner', 'catalog', 'CREATE') THEN
        RAISE EXCEPTION 'migration 566: catalog_owner still has CREATE on schema catalog';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('566', now(), 'AA-1480: shared.photo_public_url, url_* / cover_url_* columns of the photo and catalog views, setting '
                      'cis.photos.public_host (seeded cis_api)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
