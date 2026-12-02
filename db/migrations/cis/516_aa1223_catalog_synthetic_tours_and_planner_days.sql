-- Migration 516: AA-1223 (S300 audits: ecosystem N11, UI/UX P0-13 / Q2 / B2-1) — keep synthetic test tours out of
-- every catalog read, and the TripPlanner planner's trip-length range as two platform settings.
--
-- Why. A Dev test tour named "SYNTHETIC S300 … Taiwan old towns …" was the first card of the public TripPlanner home
-- (the home lists getTours sort featured). Test data on Dev is named by a workspace rule: its name starts with
-- "SYNTHETIC" or "E2E" (or carries the word synthetic). Nothing in the catalog views looked at that, so any test tour
-- published to the AA master tenant reached travellers, agencies (catalog.http.v1, the CRM proposal builder) and
-- Booking. The planner's day field and the home search clamp to 2-30 days, a code constant in four places of
-- TripPlanner; the tech lead's rule (S279) is that a policy value is a setting on Platform > Settings.
--
-- What:
--   1. Two rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app tripplanner, area planner, scope platform, impact low,
--      single approval, no evidence, no env override, enforced (read by AA-TripPlanner-Web through
--      catalog.v_app_settings_v1, CIS 415; its code defaults equal these seeds, backend/tests/test_s279_settings.py):
--        tripplanner.planner.days_min   int days, 1..7,   default 2   (the shortest trip the planner asks for)
--        tripplanner.planner.days_max   int days, 14..60, default 30  (the longest)
--      The bounds do not overlap, so any pair of values keeps days_min < days_max. Each row carries its plain label
--      and its EN + VI operator guide (CIS 416 rule).
--   2. catalog._live_tour (the live-tour rule every tour-keyed catalog view reads: v_tour, _tour_day_text, v_tour_day,
--      v_tour_place, v_tour_place_name, v_tour_photo, v_tour_component, _live_stop, v_tour_stop, v_tour_leg,
--      v_tour_junction, v_tour_day_route, v_tour_price_reference_v1 / v2, and v_tenant_tour_v1 through v_tour): 273's
--      statement with one more condition, NOT a synthetic test tour. A tour is synthetic when its Master name
--      (published_tours.aa_name) or its source name (raw_tours.src_name)
--        - contains the word "synthetic" (any case, a whole word), or
--        - starts with the word "E2E" (any case, after leading spaces).
--      Same columns, same order and types; the rows are the rows before minus the synthetic ones (closing check).
--      The tour itself is untouched: the CIS admin, the Writing Lab, gold liveness and catalog.v_tour_retired keep
--      it. A test that needs its tour on a public page names it without the prefix and retires it after, or uses the
--      signed preview link (catalog.tour.preview).
--   3. Register 516.
--
-- Behaviour on apply. Every synthetic tour on Dev leaves the catalog views at once: TripPlanner's home, lists, tour
-- pages and planner routes, catalog.http.v1, Booking's reads of v_tour. Its TripPlanner tour page answers 404 (it was
-- never retired, so it is not on the 410 list). The settings change nothing until TripPlanner's code reads them; then
-- the defaults are today's 2 and 30.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table
-- and a view definition change under the catalog.* recipe (role switch, GRANT / REVOKE CREATE). MIG-4: a
-- migration-only PR, applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a), then the
-- TripPlanner code PR (no readiness raise: its reader falls back to its code defaults). DM-6.1: no personal data.
-- DM-7.1: no new table.
--
-- Contract: catalog.tour.v1 keeps its shape; its row set loses test data only (root docs/contracts/README.md: the
-- live-tour rule is CIS's to define). No consumer reads _live_tour (it is not granted to them).
--
-- Guards (RAISE rolls the whole file back): before — 273 and 359 registered, schema catalog owned by cis_owner,
-- catalog._live_tour catalog_owner's with 273's 20 columns. After, as catalog_owner — the same 20 columns; the rows
-- are exactly the non-synthetic rows of before (count and an md5 of the (tour_id, source_id) set); no row left
-- matches the rule; v_tour has as many rows as _live_tour. After, as cis_owner — owner catalog_owner, catalog_owner
-- has no CREATE, no consumer role holds a privilege on _live_tour.
--
-- Recipe. The X1 S22 catalog recipe (as 253 / 273 / 359): GRANT CREATE ON SCHEMA catalog TO catalog_owner; SET LOCAL
-- ROLE catalog_owner; the view DDL; SET LOCAL ROLE cis_owner; REVOKE CREATE. DB Migrate runs the file as cis_owner
-- (login db_migrator). Never RESET ROLE, no SECURITY DEFINER, no role DDL, no dynamic SQL. The conftest replay runs
-- only the settings-seed block of this file (tests/integration/_replay_parts.py);
-- tests/integration/test_aa1223_migration_516.py applies 253 ... 289 + 359 + 516 the DB Migrate way in one
-- transaction and rolls back.
--
-- Number. 516 = owner main max (515) + 1 (first drafted as 518, renumbered in S301 when 515 reached main). If the owner
-- main max + 1 differs at merge, renumber: git grep '516_' and "'516'" (this file,
-- tests/integration/test_aa1223_migration_516.py, tests/integration/_replay_parts.py,
-- tests/integration/test_aa1096_migration_414.py, tests/integration/test_aa1096_migration_415.py,
-- tests/unit/test_aa1096_tp_settings_seed.py and compiled_defaults.json; AA-TripPlanner-Web names CIS 516 in
-- backend/config.py, backend/shared/settings.py and backend/tests/test_s279_settings.py).
--
-- Locks. One INSERT of two rows (the definition guard trigger allows the file's role, cis_owner); one CREATE OR
-- REPLACE VIEW (ACCESS EXCLUSIVE on catalog._live_tour until COMMIT; catalog reads wait milliseconds). lock_timeout
-- 10s: fail fast, re-run when idle. Idempotent (ON CONFLICT DO NOTHING, CREATE OR REPLACE with the same statement),
-- one transaction, self-registering.
--
-- Rollback (a new forward migration under the same recipe): CREATE OR REPLACE VIEW catalog._live_tour with 273's
-- statement (the synthetic tours come back); the settings: revert the TripPlanner code PR first, then DELETE the keys'
-- value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '10s';

-- ── Preconditions (as the file's role: cis_owner on Dev) ─────────────────────────────────────────────────────────
DO $$
DECLARE
    cols text;
BEGIN
    IF (SELECT count(*) FROM shared.schema_versions WHERE version IN ('273', '359')) <> 2 THEN
        RAISE EXCEPTION 'migration 516: apply 273 and 359 first';
    END IF;
    IF (SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'catalog') IS DISTINCT FROM 'cis_owner' THEN
        RAISE EXCEPTION 'migration 516: schema catalog is not owned by cis_owner (apply 245 first)';
    END IF;
    IF to_regclass('catalog._live_tour') IS NULL
       OR (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = to_regclass('catalog._live_tour'))
          <> 'catalog_owner' THEN
        RAISE EXCEPTION 'migration 516: catalog._live_tour is missing or not catalog_owner''s';
    END IF;
    SELECT string_agg(a.attname, ',' ORDER BY a.attnum) INTO cols
      FROM pg_attribute a WHERE a.attrelid = 'catalog._live_tour'::regclass AND a.attnum > 0 AND NOT a.attisdropped;
    IF cols IS DISTINCT FROM 'tour_id,source_id,source_version,sku,country,duration,inclusions,exclusions,activities,'
                             'best_time_to_go,group_size,lifecycle_stage,aa_name,aa_subtitle,aa_summary,'
                             'aa_description,aa_highlights,aa_itineraries,published_at,master_updated_at' THEN
        RAISE EXCEPTION 'migration 516: catalog._live_tour has unexpected columns: %', cols;
    END IF;
END $$;

-- ── 1. The planner's trip-length range (settings) ────────────────────────────────────────────────────────────────
-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "tripplanner.planner.days_min", "app": "tripplanner", "area": "planner", "label": "TripPlanner: shortest trip length a traveller can ask for (days)", "description": "The smallest number of days the TripPlanner home search, the planner's route finder and a /plan link accept. A shorter number typed by a traveller is raised to this value, with a message that says the allowed range; the route finder never asks for routes shorter than this. Together with tripplanner.planner.days_max it is the range shown as \"Choose 2-30 days\". Read by AA-TripPlanner-Web (backend/browse/handler.py, GET /browse/planner-settings for its pages) through catalog.v_app_settings_v1.", "value_type": "int", "unit": "days", "min_value": 1, "max_value": 7, "allowed_values": null, "default_value": 2, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The shortest trip, in days, that a traveller can ask the trip planner for (home search, route finder, planner links).", "raise": "Higher: travellers can no longer ask for very short trips; the route finder skips short routes.", "lower": "Lower: day trips and two-day breaks can be asked for, but few catalogue tours are that short, so more searches find no route.", "when": "Change it when the catalogue gains or loses short tours, or when agencies want to offer only longer trips.", "example": "With the default 2, typing 1 in the days field shows \"Choose 2-30 days\" and the search uses 2 days."}, "vi": {"what": "Số ngày ngắn nhất của một chuyến mà khách có thể yêu cầu trong trip planner (ô tìm kiếm trang chủ, bộ tìm tuyến, link planner).", "raise": "Cao hơn: khách không yêu cầu được chuyến rất ngắn nữa; bộ tìm tuyến bỏ qua các tuyến ngắn.", "lower": "Thấp hơn: khách yêu cầu được chuyến trong ngày hoặc hai ngày, nhưng catalogue có ít tour ngắn như vậy nên nhiều lượt tìm không ra tuyến.", "when": "Đổi khi catalogue có thêm hoặc bớt tour ngắn, hoặc khi đại lý chỉ muốn bán chuyến dài hơn.", "example": "Với mặc định 2, gõ 1 vào ô số ngày sẽ hiện \"Choose 2-30 days\" và lượt tìm dùng 2 ngày."}}},
{"key": "tripplanner.planner.days_max", "app": "tripplanner", "area": "planner", "label": "TripPlanner: longest trip length a traveller can ask for (days)", "description": "The largest number of days the TripPlanner home search, the planner's route finder and a /plan link accept. A longer number typed by a traveller is lowered to this value, with a message that says the allowed range; a tour page opens the planner with at most this many days. Together with tripplanner.planner.days_min it is the range shown as \"Choose 2-30 days\". Read by AA-TripPlanner-Web (backend/browse/handler.py, GET /browse/planner-settings for its pages) through catalog.v_app_settings_v1.", "value_type": "int", "unit": "days", "min_value": 14, "max_value": 60, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The longest trip, in days, that a traveller can ask the trip planner for (home search, route finder, planner links).", "raise": "Higher: travellers can plan longer journeys; the route finder looks for longer routes (two tours chained), which are slower to find and fewer.", "lower": "Lower: very long requests are cut to this length; tour pages of longer tours open the planner at this length.", "when": "Raise it when the catalogue sells many tours longer than 30 days; lower it if long searches find no route.", "example": "With the default 30, typing 45 shows \"Choose 2-30 days\" and the search uses 30 days."}, "vi": {"what": "Số ngày dài nhất của một chuyến mà khách có thể yêu cầu trong trip planner (ô tìm kiếm trang chủ, bộ tìm tuyến, link planner).", "raise": "Cao hơn: khách lên kế hoạch được hành trình dài hơn; bộ tìm tuyến tìm tuyến dài hơn (nối hai tour), chậm hơn và ít kết quả hơn.", "lower": "Thấp hơn: yêu cầu quá dài bị cắt về độ dài này; trang của tour dài hơn mở planner ở độ dài này.", "when": "Tăng khi catalogue bán nhiều tour dài hơn 30 ngày; giảm nếu các lượt tìm dài không ra tuyến.", "example": "Với mặc định 30, gõ 45 sẽ hiện \"Choose 2-30 days\" và lượt tìm dùng 30 ngày."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

GRANT CREATE ON SCHEMA catalog TO catalog_owner;
SET LOCAL ROLE catalog_owner;

-- ── What the closing check compares with (as catalog_owner: only its RLS policy admits rows) ─────────────────────
-- The rule below is written twice (here and in the view); test_aa1223_migration_516 checks both copies are equal.
DO $$
BEGIN
    PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-000000000000', true);
    PERFORM set_config('aa1223.live_tour_cols',
                       (SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', '
                                          ORDER BY a.attnum)
                          FROM pg_attribute a
                         WHERE a.attrelid = 'catalog._live_tour'::regclass AND a.attnum > 0 AND NOT a.attisdropped),
                       true);
    PERFORM set_config('aa1223.synthetic',
                       (SELECT count(*) FROM catalog._live_tour l
                          JOIN silver_aa_internal.raw_tours rt ON rt.tour_id = l.tour_id
                         WHERE (COALESCE(l.aa_name, '') || E'\n' || COALESCE(rt.src_name, ''))
                               ~* '\msynthetic\M|(^|\n)\s*e2e\M')::text,
                       true);
    PERFORM set_config('aa1223.kept_md5',
                       (SELECT md5(COALESCE(string_agg(l.tour_id::text || '/' || l.source_id, '|'
                                                       ORDER BY l.tour_id), ''))
                          FROM catalog._live_tour l
                          JOIN silver_aa_internal.raw_tours rt ON rt.tour_id = l.tour_id
                         WHERE NOT (COALESCE(l.aa_name, '') || E'\n' || COALESCE(rt.src_name, ''))
                                   ~* '\msynthetic\M|(^|\n)\s*e2e\M'),
                       true);
    PERFORM set_config('aa1223.expected_live',
                       ((SELECT count(*) FROM catalog._live_tour)
                        - current_setting('aa1223.synthetic')::bigint)::text,
                       true);
    PERFORM set_config('app.tenant_id', '', true);
END $$;

-- ── 2. Live tours (internal): 273's statement, synthetic test tours left out ─────────────────────────────────────
CREATE OR REPLACE VIEW catalog._live_tour AS
SELECT rt.tour_id,
       rt.source_key AS source_id,
       rt.source_version, rt.sku, rt.country, rt.duration, rt.inclusions, rt.exclusions,
       rt.activities, rt.best_time_to_go, rt.group_size, rt.lifecycle_stage,
       pt.aa_name, pt.aa_subtitle, pt.aa_summary, pt.aa_description, pt.aa_highlights,
       pt.aa_itineraries, pt.published_at,
       pt.updated_at AS master_updated_at
  FROM gold_aa_internal.published_tours pt
  JOIN silver_aa_internal.raw_tours rt ON rt.tour_id = pt.tour_id
 WHERE pt.tenant_id = '00000000-0000-0000-0000-000000000001'::uuid
   AND pt.master_status = 'active'
   AND pt.deleted_at IS NULL
   AND rt.source_status = 'active'
   AND rt.deleted_at IS NULL
   -- 516 (AA-1223): a synthetic test tour (Dev naming rule) is never served
   AND NOT (COALESCE(pt.aa_name, '') || E'\n' || COALESCE(rt.src_name, '')) ~* '\msynthetic\M|(^|\n)\s*e2e\M';

COMMENT ON VIEW catalog._live_tour IS
    'AA-847 — INTERNAL: the live-tour rule of the catalog (AA master tenant, Master Content active and not deleted, '
    'source active and not deleted, and (516, AA-1223) not a synthetic test tour: neither the Master name nor the '
    'source name has the word synthetic or starts with E2E), with the source columns v_tour shows. source_id is '
    'raw_tours.source_key (258: a stored column, so the join is an index condition under FORCE RLS). '
    'master_updated_at (273) is the Master row''s last change. Not security_barrier so the views that join it can '
    'flatten it; not granted to consumers; may change without notice.';

-- ── Closing check as catalog_owner: same columns, the non-synthetic rows of before ───────────────────────────────
DO $$
DECLARE
    cols text;
    n    bigint;
BEGIN
    PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-000000000000', true);
    SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' ORDER BY a.attnum) INTO cols
      FROM pg_attribute a WHERE a.attrelid = 'catalog._live_tour'::regclass AND a.attnum > 0 AND NOT a.attisdropped;
    IF cols IS DISTINCT FROM current_setting('aa1223.live_tour_cols') THEN
        RAISE EXCEPTION 'migration 516: catalog._live_tour columns changed: %', cols;
    END IF;
    SELECT count(*) INTO n FROM catalog._live_tour;
    IF n <> current_setting('aa1223.expected_live')::bigint THEN
        RAISE EXCEPTION 'migration 516: catalog._live_tour has % rows, expected % (before less % synthetic)', n,
            current_setting('aa1223.expected_live'), current_setting('aa1223.synthetic');
    END IF;
    IF (SELECT md5(COALESCE(string_agg(l.tour_id::text || '/' || l.source_id, '|' ORDER BY l.tour_id), ''))
          FROM catalog._live_tour l) IS DISTINCT FROM current_setting('aa1223.kept_md5') THEN
        RAISE EXCEPTION 'migration 516: catalog._live_tour is not the non-synthetic tours of before';
    END IF;
    IF EXISTS (SELECT 1 FROM catalog._live_tour l
                WHERE COALESCE(l.aa_name, '') ~* '\msynthetic\M|^\s*e2e\M') THEN
        RAISE EXCEPTION 'migration 516: a synthetic tour is still live';
    END IF;
    IF (SELECT count(*) FROM catalog.v_tour) <> n THEN
        RAISE EXCEPTION 'migration 516: catalog.v_tour and catalog._live_tour disagree';
    END IF;
    RAISE NOTICE 'migration 516: as catalog_owner, % live tours, % synthetic left out', n,
        current_setting('aa1223.synthetic');
    PERFORM set_config('app.tenant_id', '', true);
END $$;

SET LOCAL ROLE cis_owner;
REVOKE CREATE ON SCHEMA catalog FROM catalog_owner;

-- ── Ownership and grants (as cis_owner) ──────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'catalog._live_tour'::regclass)
       <> 'catalog_owner' THEN
        RAISE EXCEPTION 'migration 516: catalog._live_tour is not catalog_owner''s';
    END IF;
    IF has_schema_privilege('catalog_owner', 'catalog', 'CREATE') THEN
        RAISE EXCEPTION 'migration 516: catalog_owner still has CREATE on schema catalog';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles r
                WHERE r.rolname IN ('tripplanner', 'booking', 'aa_app_user', 'cis_app')
                  AND has_table_privilege(r.rolname, 'catalog._live_tour', 'SELECT')) THEN
        RAISE EXCEPTION 'migration 516: a consumer role can read catalog._live_tour';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('516', now(), 'AA-1223: synthetic test tours out of catalog._live_tour (every catalog tour view); TripPlanner '
                      'planner trip-length range settings (tripplanner.planner.days_min, days_max)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
