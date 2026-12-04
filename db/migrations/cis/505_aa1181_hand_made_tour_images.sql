-- Migration 505: AA-1181 (S299, slice f) — images on hand-made tours: the photos staff pick from the photo library for
-- a hand-made tour (a cover and a gallery per day) join the tour photo read view every consumer already reads, and three
-- settings of the picker.
--
-- Why. A hand-made tour (CIS 478, raw_tours.entry_origin 'manual') had no image: the photo sync (AA-708) matches Drive
-- folders to sheet tours, so a tour typed in the content workspace showed TripPlanner's placeholder, an agency pool card
-- without a cover and a Booking trip without photos. Staff now pick images for it from the photo library CIS already
-- holds (shared.place_photo: the synced AA photos, their S3 renditions behind the photos CDN, their credit), so no
-- upload, no new bucket and no new IAM. The picks are facts of the tour, stored in raw_tours.manual_facts beside the
-- day cards (the content workspace saves them with the facts: autosave, the reason of a live change, the two-person
-- rule, the history row and the audit row apply unchanged):
--     manual_facts.cover_photo          a shared.place_photo id (absent when no cover)
--     manual_facts.days[i].photos       a list of shared.place_photo ids (absent when none)
-- This file makes the read side serve them in the published shape the pipeline tours use.
--
-- What:
--   1. Index raw_tours_manual_idx on silver_aa_internal.raw_tours (tour_id) WHERE entry_origin = 'manual': the view
--      reads the hand-made rows only (a few dozen of ~1k), by index instead of a scan of the table.
--   2. shared.v_tour_photos (CIS 200 / 290; owner cis_owner): same columns, names, types and order. A second branch
--      lists the picks of every hand-made tour (the cover first, then day 1's photos in their order, then day 2's...),
--      restricted like the first branch to matched photos with their renditions (a photo rejected on the Photos page
--      leaves the tour too). Picks are deduplicated by file: two picked rows of the same file (sha256) count once, at
--      the first place, under the canonical id of the file (290's rule: the earliest matched, served row of the same
--      sha256). Its match_source is 'manual' (a person chose it); path is that canonical /content/photos/<id>, so a
--      library photo keeps one URL across the tours that show it. The Drive branch is unchanged except that a Drive
--      photo of the same tour whose file is also picked is listed once (as the pick); Drive copies of one file within
--      a sheet tour stay as 290 lists them. Positions: the picks first (cover = position 1), then the tour's own Drive
--      photos in 290's order; for every tour without picks the rows and positions are exactly 290's.
--      The catalog views (catalog.v_tour cover_photo_path / photo_count, catalog.v_tour_photo, catalog.v_tenant_tour_v1
--      through v_tour), the pool cover chain (services/photos/covers.py level 1), the quality report and the data
--      coverage page read this view, so a published hand-made tour shows its images in TripPlanner, the agency pool and
--      Booking with no consumer change. A pick id that is not a well-formed UUID is ignored (CASE before the cast), so a
--      malformed manual_facts can never fail a catalog read.
--      The ids are read from the form by shared.manual_tour_photo_ids(jsonb) (SQL, IMMUTABLE, PARALLEL SAFE, ROWS 8, SET
--      search_path = pg_catalog), not inline: the inline jsonb functions carry the planner's default of 100 rows each,
--      so it hashed the whole photo table for a few picks; at ROWS 8 it looks each pick up by place_photo_pkey. The
--      canonical lookup runs in each branch, so the Drive branch keeps 290's memoized plan. The picks CTE is
--      MATERIALIZED (read once, by the Append and by the Drive branch's anti join): the catalog views join this view
--      (no tour key reaches it), so the whole-view read is the one that counts. Measured on a replayed database with
--      1,000 sheet tours and 3,200 photos (EXPLAIN ANALYZE, ms; 290 whole view about 2): 5 hand-made tours with ~20
--      picks each, whole view 3.0 MATERIALIZED vs 3.7 NOT MATERIALIZED, one tour 0.5 vs 0.4; 40 hand-made tours,
--      whole view 6.9 vs 10.1, one tour 3.4 vs 0.5. Inline extraction without the function was 5.4 / 8.6 for the whole
--      view. Details in docs/implementation-notes/AA-1181.md (slice f, second pass).
--   3. Function shared.manual_tour_photo_ids(jsonb) (above).
--   4. Three rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in the code PR), app cis, area content, scope platform, impact low,
--      single approval, no evidence, no env override, enforced (services/content_workspace/policy.py names them):
--        cis.content.manual_tour.cover_required      bool, default false (a missing cover is a hint in "Before you
--                                                    publish"; true makes it a required item)
--        cis.content.manual_tour.max_day_photos      int photos, 1-20, default 6 (photos one day card may hold)
--        cis.content.manual_tour.photo_search_limit  int photos, 6-60, default 24 (photos one library search lists)
--      Their plain labels and EN + VI operator guides ship on the seed rows (CIS 416 rule).
--   5. Register 505.
--
-- Guard. Before the view change the file hashes every row of the view that does not belong to a hand-made tour, as
-- ROW(tour_id, photo_id, path, place_label, destination_id, match_source, position)::text (explicit NULLs), and refuses
-- to commit when the same rows read differently afterwards, positions included, so a reordered pipeline gallery or a
-- different cover_photo_path cannot pass. The position of a row is left out (NULL) only where 290's own order is not
-- defined: rows of one tour that tie on (match_source = 'manual', file_name), which 290 numbers in any order. Hand-made
-- tours are left out because the code PR may ship first and staff may pick before the file is applied (their rows are
-- meant to change). Precondition: CIS 478's raw_tours.entry_origin and manual_facts exist.
--
-- PII (DM-6.1). None: photo ids and positions. DM-7.1: no new table (the picks live in raw_tours.manual_facts, whose
-- retention is raw_tours'), so no retention row.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a view definition change and config rows.
-- Migration-only PR (MIG-4), then the code PR. Applied on Dev by Infra Migration Apply when the job tables are idle
-- (ADR 0017a).
--
-- Behaviour on apply. None for running code until the code PR ships: no hand-made tour holds a pick yet, so the view
-- answers exactly 290's rows; the settings have no value row, the reader serves the compiled defaults.
--
-- Contract. catalog.tour.v1 / catalog.v_tour_photo keep their columns; hand-made tours gain photo rows (more rows, same
-- shape), noted in root docs/contracts (the cover of a hand-made tour can now be set).
--
-- Number. 505 = CIS main max (504, on main since S299) + 1. If the owner main max + 1 differs at merge, renumber:
-- git grep '505_' and "'505'" (this file, tests/integration/test_aa1181_hand_made_images_pg.py,
-- shared/settings/compiled_defaults.json's _generated line, docs/implementation-notes/AA-1181.md,
-- services/content_workspace/policy.py).
--
-- Runner. Like 290 (lesson S253): no SET ROLE; DB Migrate runs cis/ files as cis_owner, the owner of schema shared and
-- of the view. raw_tours has FORCE RLS; its policy raw_tours_cis_owner_all lets the view owner read every row, as the
-- catalog views already rely on for catalog_owner.
--
-- Locks. One CREATE FUNCTION (new); one CREATE INDEX on raw_tours (SHARE lock: writes to raw_tours wait while ~1k rows
-- are indexed, milliseconds; CONCURRENTLY cannot run in this transaction, and the table is small); one CREATE OR REPLACE
-- VIEW (ACCESS EXCLUSIVE on shared.v_tour_photos until COMMIT; catalog reads wait milliseconds); one INSERT ... ON
-- CONFLICT of three rows. lock_timeout 10s: fail fast, re-run when idle. Idempotent (IF NOT EXISTS, CREATE OR REPLACE
-- with the same statement, ON CONFLICT DO NOTHING), one transaction, self-registering.
--
-- Rollback (a new forward migration, after the code PR is reverted): CREATE OR REPLACE shared.v_tour_photos with 290's
-- statement; DROP FUNCTION shared.manual_tour_photo_ids(jsonb); DROP INDEX silver_aa_internal.raw_tours_manual_idx;
-- DELETE the three keys' value rows, then the keys. The picks stay in manual_facts, unread.

BEGIN;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'silver_aa_internal'
                      AND table_name = 'raw_tours' AND column_name = 'manual_facts')
       OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'silver_aa_internal'
                         AND table_name = 'raw_tours' AND column_name = 'entry_origin') THEN
        RAISE EXCEPTION 'migration 505: raw_tours.manual_facts / entry_origin missing (apply 478 first)';
    END IF;
    IF to_regclass('shared.v_tour_photos') IS NULL OR to_regclass('shared.place_photo') IS NULL THEN
        RAISE EXCEPTION 'migration 505: shared.v_tour_photos / shared.place_photo missing (apply 200 / 290 first)';
    END IF;
END $$;

-- ── Guard, before: the rows of every tour that is not hand-made ───────────────────────────────────────────────────
DO $$
BEGIN
    PERFORM set_config('aa.m505_before', (
        SELECT count(*)::text || ':' || coalesce(md5(string_agg(g.r, ',' ORDER BY g.r)), '')
          FROM (SELECT ROW(v.tour_id, v.photo_id, v.path, v.place_label, v.destination_id, v.match_source,
                           CASE WHEN count(*) OVER (PARTITION BY v.tour_id, p.match_source = 'manual', p.file_name) = 1
                                THEN v.position END)::text AS r
                  FROM shared.v_tour_photos v
                  JOIN shared.place_photo p ON p.id = v.photo_id
                 WHERE NOT EXISTS (SELECT 1 FROM silver_aa_internal.raw_tours rt
                                    WHERE rt.tour_id = v.tour_id AND rt.entry_origin = 'manual')) g), true);
END $$;

-- ── 1. The hand-made rows of raw_tours, by index ──────────────────────────────────────────────────────────────────
CREATE INDEX IF NOT EXISTS raw_tours_manual_idx ON silver_aa_internal.raw_tours (tour_id) WHERE entry_origin = 'manual';

-- ── 2. The picks of a hand-made tour form, one row per photo id ───────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION shared.manual_tour_photo_ids(facts jsonb)
    RETURNS TABLE (photo_id uuid, day_n bigint, photo_n bigint)
    LANGUAGE sql IMMUTABLE PARALLEL SAFE ROWS 8 SET search_path = pg_catalog
AS $fn$
    SELECT CASE WHEN x.id_text ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                THEN x.id_text::uuid END, x.day_n, x.photo_n
      FROM (SELECT facts ->> 'cover_photo' AS id_text, 0::bigint AS day_n, 0::bigint AS photo_n
            UNION ALL
            SELECT ph.id_text, d.day_n, ph.photo_n
              FROM jsonb_array_elements(CASE WHEN jsonb_typeof(facts -> 'days') = 'array' THEN facts -> 'days'
                                             ELSE '[]'::jsonb END) WITH ORDINALITY AS d(day, day_n)
             CROSS JOIN LATERAL jsonb_array_elements_text(
                   CASE WHEN jsonb_typeof(d.day -> 'photos') = 'array' THEN d.day -> 'photos'
                        ELSE '[]'::jsonb END) WITH ORDINALITY AS ph(id_text, photo_n)) x
$fn$;

COMMENT ON FUNCTION shared.manual_tour_photo_ids(jsonb) IS
    'AA-1181 (CIS 505): the photo library ids a hand-made tour picked (raw_tours.manual_facts cover_photo as day 0, '
    'then days[].photos with their day and position), malformed ids skipped. Read by shared.v_tour_photos; ROWS 8 so '
    'the planner looks each pick up by place_photo''s key.';

-- ── 3. The tour photo read view with the picks of hand-made tours ─────────────────────────────────────────────────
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
           k.height, 'manual'::text AS match_source, k.updated_at, k.file_name, 0 AS grp, k.day_n, k.photo_n
      FROM picks k
      LEFT JOIN LATERAL (
            SELECT q.id FROM shared.place_photo q
             WHERE q.sha256 = k.sha256 AND q.status = 'matched' AND q.s3_key_large IS NOT NULL
             ORDER BY q.created_at, q.id LIMIT 1) c ON k.sha256 IS NOT NULL
    UNION ALL
    SELECT p.tour_id, p.id, COALESCE(c.id, p.id), p.place_label, p.destination_id, p.width, p.height, p.match_source,
           p.updated_at, p.file_name, 1, NULL::bigint, NULL::bigint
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
                          ORDER BY r.grp, r.day_n, r.photo_n, (r.match_source = 'manual') DESC, r.file_name)
           AS position
  FROM photo_rows r;

COMMENT ON VIEW shared.v_tour_photos IS 'AA-708 — matched AA photos per tour (read contract for TripPlanner / portal / '
    'AA-Booking). AA-995 (290): path names the canonical row of the same file (sha256). AA-1181 (505): a hand-made '
    'tour also lists the library photos staff picked for it (raw_tours.manual_facts cover_photo, then days[].photos), '
    'first, once per file, with match_source manual.';

-- ── Guard, after: the same rows read the same, positions included ─────────────────────────────────────────────────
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
             WHERE NOT EXISTS (SELECT 1 FROM silver_aa_internal.raw_tours rt
                                WHERE rt.tour_id = v.tour_id AND rt.entry_origin = 'manual')) g;
    IF v_after IS DISTINCT FROM current_setting('aa.m505_before', true) THEN
        RAISE EXCEPTION 'migration 505: shared.v_tour_photos changed for tours that are not hand-made (% -> %)',
            current_setting('aa.m505_before', true), v_after;
    END IF;
END $$;

-- ── 4. Settings ───────────────────────────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.content.manual_tour.cover_required", "app": "cis", "area": "content", "label": "Hand-made tour: cover image required", "description": "When on, a hand-made tour of the content workspace (/admin/content-workspace) cannot be published without a cover image picked from the photo library: \"Choose a cover image\" is a required item of \"Before you publish\". When off, a missing cover is a hint only and the tour shows the placeholder image wherever it appears. Read by services/content_workspace/policy.py.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": false, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether a hand-made tour needs a cover image before it can be published.", "raise": "Turn on: every published hand-made tour has its own picture on TripPlanner, agency catalogues and Booking, but a tour waits when the photo library has no fitting picture yet.", "lower": "Turn off: a tour can be published without a picture (a hint reminds staff); it shows the placeholder until a cover is picked.", "when": "Turn it on once the photo library covers the countries AA sells hand-made tours in; keep it off while staff still wait for photos from suppliers.", "example": "With the default (off): a tour without a cover is published and \"Before you publish\" shows the hint \"Choose a cover image\"."}, "vi": {"what": "Tour tạo tay có cần ảnh bìa mới được xuất bản hay không.", "raise": "Bật: mọi tour tạo tay đã xuất bản đều có ảnh riêng trên TripPlanner, danh mục của đại lý và Booking, nhưng tour phải chờ khi thư viện ảnh chưa có ảnh phù hợp.", "lower": "Tắt: tour xuất bản được khi chưa có ảnh (một gợi ý nhắc nhân viên); tour hiện ảnh mặc định cho tới khi chọn ảnh bìa.", "when": "Bật khi thư viện ảnh đã đủ cho các nước AA bán tour tạo tay; giữ tắt khi nhân viên còn chờ ảnh từ nhà cung cấp.", "example": "Với mặc định (tắt): tour chưa có ảnh bìa vẫn xuất bản được và mục \"Trước khi xuất bản\" hiện gợi ý \"Chọn ảnh bìa\"."}}},
{"key": "cis.content.manual_tour.max_day_photos", "app": "cis", "area": "content", "label": "Hand-made tour: photos per day", "description": "The most photos from the photo library one day card of a hand-made tour may hold in the content workspace (/admin/content-workspace). The day photos follow the cover in the tour's gallery on TripPlanner, agency catalogues and Booking. A save with more photos on a day is refused. Read by services/content_workspace/policy.py.", "value_type": "int", "unit": "photos", "min_value": 1, "max_value": 20, "allowed_values": null, "default_value": 6, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many photos staff may add to one day of a hand-made tour.", "raise": "Higher: richer galleries for long or varied days, but a longer gallery to scroll and more pictures to check for each tour.", "lower": "Lower: short, chosen galleries; staff pick the best few pictures of each day.", "when": "Raise it if staff often run out of room on a day with several sights; lower it if galleries get repetitive.", "example": "With the default of 6: a day card offers \"Add photos\" until it holds 6 photos."}, "vi": {"what": "Nhân viên được thêm tối đa bao nhiêu ảnh cho một ngày của tour tạo tay.", "raise": "Cao hơn: bộ ảnh phong phú cho ngày dài hoặc nhiều điểm, nhưng bộ ảnh dài hơn và mỗi tour có nhiều ảnh cần kiểm hơn.", "lower": "Thấp hơn: bộ ảnh ngắn, chọn lọc; nhân viên chọn vài ảnh đẹp nhất của mỗi ngày.", "when": "Tăng nếu nhân viên hay hết chỗ cho ngày có nhiều điểm tham quan; giảm nếu bộ ảnh bị lặp.", "example": "Với mặc định 6: thẻ ngày cho \"Thêm ảnh\" tới khi có 6 ảnh."}}},
{"key": "cis.content.manual_tour.photo_search_limit", "app": "cis", "area": "content", "label": "Hand-made tour: photos listed per library search", "description": "The most photos one search of the photo library lists in the image picker of a hand-made tour (content workspace, /admin/content-workspace). Photos of the day's places come first, then of the tour's country. Read by services/content_workspace/policy.py.", "value_type": "int", "unit": "photos", "min_value": 6, "max_value": 60, "allowed_values": null, "default_value": 24, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many photos the image picker shows for one search of the photo library.", "raise": "Higher: more pictures to choose from at once, but a slower page on a phone (every thumbnail loads).", "lower": "Lower: a fast, short grid; staff type a place name to narrow the search.", "when": "Raise it if staff often do not find a fitting picture without several searches; lower it if the picker is slow on a phone.", "example": "With the default of 24: opening the picker of a day in Hoi An shows at most 24 photos, those of Hoi An first."}, "vi": {"what": "Ô chọn ảnh hiện tối đa bao nhiêu ảnh cho một lần tìm trong thư viện ảnh.", "raise": "Cao hơn: nhiều ảnh để chọn cùng lúc, nhưng trang chậm hơn trên điện thoại (mỗi ảnh thu nhỏ đều phải tải).", "lower": "Thấp hơn: lưới ảnh ngắn, nhanh; nhân viên gõ tên địa điểm để thu hẹp.", "when": "Tăng nếu nhân viên hay phải tìm nhiều lần mới thấy ảnh phù hợp; giảm nếu ô chọn ảnh chậm trên điện thoại.", "example": "Với mặc định 24: mở ô chọn ảnh của một ngày ở Hội An hiện tối đa 24 ảnh, ảnh Hội An trước."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('505', now(), 'AA-1181: hand-made tour images (library picks in raw_tours.manual_facts) join '
                      'shared.v_tour_photos; cover required / photos per day / photos per search settings')
ON CONFLICT (version) DO NOTHING;

COMMIT;
